message(sprintf("START %s", Sys.time()))
source(here::here("scripts/R/setup.R"))
source(here::here("scripts/R/daily_master_template.R"))
source(here::here("scripts/R/extract_categorical.R"))
source(here::here("scripts/R/koppen_geiger.R"))
load_env()

# Classifies every DHS cluster in psu_metadata with the Beck et al. (2023)
# Koppen-Geiger maps downloaded by scripts/01_download/KoppenGeiger.R.
#
# Unlike ERA5/LGHAP this is a static, categorical raster (one map per
# 30-year period), so values are not averaged: each cluster is buffered
# (2 km urban / 10 km rural, as for every other exposure) and we record
#   - kg_point:    class at the DHS coordinate itself,
#   - kg_majority: class covering the largest share of the buffer's land
#                  area (recommended - robust to DHS displacement),
#   - the area share of every class present in the buffer.
# Water cells are NA in the source and excluded from the shares
# (kg_valid_frac = share of the buffer that is land).
#
# Output, under DATA_OUT_FOLDER/dhs_geolink_db/:
#   psu_koppenGeiger/KG_<CC>.parquet            one row per cluster x period
#   psu_koppenGeiger_frac/KG_FRAC_<CC>.parquet  one row per cluster x period x class
#   psu_koppenGeiger_metadata.parquet             class code -> name/colour lookup
#
# Resumable: countries whose two output files already exist are skipped
# (set overwrite = TRUE to rebuild, e.g. after adding clusters or periods).
# Optional CLI argument: comma-separated country codes to rebuild only
# those (always overwritten), e.g. Rscript 05_insert_koppen_geiger.R AL,NG

# Must match the layers extracted by scripts/01_download/KoppenGeiger.R.
scenarios <- "historical"
resolution <- "0p00833333"
overwrite <- FALSE
# Clusters whose buffer has no land (small islands) take the class of the
# nearest land cell within this radius - see kg_classify_clusters().
max_nearest_km <- 100
workers <- 4 # countries processed in parallel

cli_args <- commandArgs(trailingOnly = TRUE)
countries_filter <- if (length(cli_args) >= 1) {
  strsplit(cli_args[1], ",")[[1]]
} else {
  NULL
}

kg_dir <- file.path(Sys.getenv("DATA_IN_FOLDER"), "Koppen-Geiger")
exdir <- file.path(kg_dir, "extracted")
db_dir <- file.path(Sys.getenv("DATA_OUT_FOLDER"), "dhs_geolink_db")
out_dir <- file.path(db_dir, "psu_koppenGeiger")
frac_dir <- file.path(db_dir, "psu_koppenGeiger_frac")
dir.create(out_dir, showWarnings = FALSE, recursive = TRUE)
dir.create(frac_dir, showWarnings = FALSE, recursive = TRUE)

layers <- kg_unzip(
  file.path(kg_dir, kg_zip_name),
  exdir = exdir,
  layers = kg_layers(scenarios, resolution)
)
legend <- kg_read_legend(file.path(exdir, "legend.txt"))
write_parquet(legend, file.path(db_dir, "koppenGeiger_metadata.parquet"))

psu <- read_parquet(file.path(db_dir, "psu_metadata.parquet")) |>
  select(DHSID, file_source, LATNUM, LONGNUM, URBAN_RURA) |>
  mutate(country = substr(DHSID, 1, 2))

countries <- sort(unique(psu$country))
if (!is.null(countries_filter)) {
  countries <- intersect(countries, countries_filter)
}

out_path <- function(cc) file.path(out_dir, sprintf("KG_%s.parquet", cc))
frac_path <- function(cc) file.path(frac_dir, sprintf("KG_FRAC_%s.parquet", cc))
is_done <- function(path) file.exists(path) && file.size(path) > 0

todo <- Filter(
  function(cc) overwrite || !is.null(countries_filter) || !(is_done(out_path(cc)) && is_done(frac_path(cc))),
  countries
)
message(sprintf(
  "Koppen-Geiger: %d layers x %d countries to build (%d already done).",
  nrow(layers),
  length(todo),
  length(countries) - length(todo)
))

log_dir <- here::here("logs", "koppen_geiger")
dir.create(file.path(log_dir, "failed"), showWarnings = FALSE, recursive = TRUE)

# Write to a temporary name then rename, so an interrupted run never leaves
# a partial file that is_done() would treat as complete.
write_atomic <- function(df, path) {
  tmp <- paste0(path, ".tmp")
  write_parquet(df, tmp)
  file.rename(tmp, path)
}

plan(multisession, workers = workers)
status <- future_lapply(
  todo,
  function(cc) {
    tryCatch(
      {
        res <- kg_classify_clusters(
          psu = filter(psu, country == cc),
          layers = layers,
          legend = legend,
          country = cc,
          max_nearest_km = max_nearest_km
        )
        write_atomic(arrange(res$summary, period, DHSID), out_path(cc))
        write_atomic(arrange(res$fractions, period, DHSID), frac_path(cc))
        unlink(file.path(log_dir, "failed", paste0(cc, ".log")))
        "ok"
      },
      error = function(e) {
        writeLines(
          c(
            paste0("country: ", cc),
            paste0("error: ", conditionMessage(e)),
            paste0("timestamp: ", Sys.time())
          ),
          file.path(log_dir, "failed", paste0(cc, ".log"))
        )
        "failed"
      }
    )
  },
  future.seed = TRUE
)
plan(sequential)

status <- unlist(status)
message(sprintf(
  "Koppen-Geiger done: %d OK, %d failed%s.",
  sum(status == "ok"),
  sum(status == "failed"),
  if (any(status == "failed")) {
    sprintf(
      " (%s - see %s)",
      paste(todo[status == "failed"], collapse = ", "),
      file.path(log_dir, "failed")
    )
  } else {
    ""
  }
))
# --- Document the nearest-land imputation in README.md ----------------------
# Summarised over every country file on disk (not just this run), so a
# partial rebuild still leaves the README describing the whole table.

kg_all <- open_dataset(out_dir) |>
  select(
    DHSID,
    file_source,
    scenario,
    period,
    kg_majority_class,
    kg_majority_source,
    kg_nearest_land_km
  ) |>
  collect()

no_land <- kg_all |>
  filter(is.na(kg_majority_source) | kg_majority_source == "nearest_land") |>
  left_join(
    read_parquet(file.path(db_dir, "psu_metadata.parquet")) |>
      select(DHSID, file_source, SurveyId),
    by = c("DHSID", "file_source")
  ) |>
  mutate(
    layer = ifelse(scenario == "historical", period, paste(scenario, period)),
    kg_majority_class = coalesce(kg_majority_class, "NA")
  )

n_clusters <- n_distinct(paste(kg_all$DHSID, kg_all$file_source))
n_no_land <- n_distinct(paste(no_land$DHSID, no_land$file_source))
n_unfilled <- no_land |>
  filter(is.na(kg_majority_source)) |>
  distinct(DHSID, file_source) |>
  nrow()

imputation_lines <- sprintf(
  "_%d of %d clusters (%.3f%%) have no land in their buffer; %d were imputed from the nearest land within %d km, %d have no land within that radius and stay NA. Last updated %s._",
  n_no_land,
  n_clusters,
  100 * n_no_land / n_clusters,
  n_no_land - n_unfilled,
  max_nearest_km,
  n_unfilled,
  format(Sys.Date())
)

if (n_no_land > 0) {
  # One row per survey: its imputed DHSIDs and their distance to land, in the
  # same order (distance is the max over periods - the land mask is shared).
  by_survey <- no_land |>
    summarise(
      nearest_km = max(kg_nearest_land_km),
      .by = c(SurveyId, DHSID)
    ) |>
    arrange(SurveyId, DHSID) |>
    summarise(
      n = n(),
      dhsids = paste(DHSID, collapse = ", "),
      km = paste(
        ifelse(is.na(nearest_km), "-", sprintf("%.1f", nearest_km)),
        collapse = ", "
      ),
      .by = SurveyId
    )
  imputation_lines <- c(
    imputation_lines,
    "",
    "| Survey | Clusters | DHSID | Nearest land (km) |",
    "| --- | ---: | --- | --- |",
    sprintf(
      "| %s | %d | %s | %s |",
      by_survey$SurveyId,
      by_survey$n,
      by_survey$dhsids,
      by_survey$km
    )
  )
}

update_readme_section("koppenGeiger_imputation", imputation_lines)
message(sprintf(
  "README updated: %d clusters with no land in their buffer (%d left NA).",
  n_no_land,
  n_unfilled
))

message(sprintf("END %s", Sys.time()))
