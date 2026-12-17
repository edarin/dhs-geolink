message(sprintf("START %s", Sys.time()))
source(here::here("scripts/R/setup.R"))
source(here::here("scripts/R/daily_master_template.R"))
source(here::here("scripts/R/extract_categorical.R"))
source(here::here("scripts/R/koppen_geiger.R"))
source(here::here("scripts/R/segments.R"))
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
# What to build comes from logs/plan.json (run scripts/plan.R first). Each
# planned file is one segment of the table (see scripts/R/segments.R), and
# holds only the item's clusters (each cluster is classified on its own):
#   psu_koppenGeiger/KG_<CC>[_<tag>].parquet            one row per cluster x period
#   psu_koppenGeiger_frac/KG_FRAC_<CC>[_<tag>].parquet  one row per cluster x period x class
# no tag for a country's first file, the survey (GN2024DHS) for later ones.
# Both files of an item are written, then recorded in
# dhs_geolink_db/_segments.csv. Also written, every run:
#   koppenGeiger_metadata.parquet               class code -> name/colour lookup
#
# Resumable: items already recorded are skipped. Optional CLI argument:
# comma-separated country codes to restrict the run to, e.g.
#   Rscript scripts/02_build_master_parquet/05_insert_koppen_geiger.R AL,NG

# Must match the layers extracted by scripts/01_download/KoppenGeiger.R.
scenarios <- "historical"
resolution <- "0p00833333"
# Clusters whose buffer has no land (small islands) take the class of the
# nearest land cell within this radius - see kg_classify_clusters().
max_nearest_km <- 100
workers <- 4 # items processed in parallel

cli_args <- commandArgs(trailingOnly = TRUE)
only_countries <- if (length(cli_args) >= 1) {
  toupper(strsplit(cli_args[1], ",")[[1]])
} else {
  NULL
}

kg_dir <- file.path(Sys.getenv("DATA_IN_FOLDER"), "Koppen-Geiger")
exdir <- file.path(kg_dir, "extracted")
db_base <- db_dir()
tables <- pipeline_tables()
kg_tbl <- tables[tables$table == "psu_koppenGeiger", ]
frac_tbl <- tables[tables$table == "psu_koppenGeiger_frac", ]
out_dir <- file.path(db_base, kg_tbl$dir)
frac_dir <- file.path(db_base, frac_tbl$dir)
dir.create(out_dir, showWarnings = FALSE, recursive = TRUE)
dir.create(frac_dir, showWarnings = FALSE, recursive = TRUE)

print_data_paths(
  Reads = c(
    "maps" = kg_dir,
    "clusters" = file.path(db_base, "psu_metadata.parquet"),
    "plan" = here::here("logs", "plan.json")
  ),
  Writes = c(
    "class per cluster" = out_dir,
    "share of each class" = frac_dir,
    "class names" = file.path(db_base, "koppenGeiger_metadata.parquet"),
    "imputation table" = here::here("README.md"),
    "manifest" = segments_path(db_base)
  ),
  Logs = here::here("logs", "koppen_geiger")
)

layers <- kg_unzip(
  file.path(kg_dir, kg_zip_name),
  exdir = exdir,
  layers = kg_layers(scenarios, resolution)
)
legend <- kg_read_legend(file.path(exdir, "legend.txt"))
write_parquet(legend, file.path(db_base, "koppenGeiger_metadata.parquet"))

psu <- read_parquet(file.path(db_base, "psu_metadata.parquet")) |>
  select(DHSID, file_source, LATNUM, LONGNUM, URBAN_RURA) |>
  mutate(country = substr(DHSID, 1, 2))

# One item per (country, tag), with the tables that still need it: e.g. if a
# run recorded KG_GN_GN2024DHS but failed on KG_FRAC_GN_GN2024DHS, only the
# FRAC file is written again (a recorded segment is never rewritten).
work <- bind_rows(pending_work(kg_tbl$table), pending_work(frac_tbl$table))
if (!is.null(only_countries)) {
  work <- work[work$country %in% only_countries, ]
}
if (nrow(work) > 0) {
  work <- work |>
    group_by(country, tag) |>
    summarise(units = units[1], tables = list(table), .groups = "drop")
}
message(sprintf(
  "Koppen-Geiger: %d layers x %d item(s) to build.",
  nrow(layers),
  nrow(work)
))

log_dir <- here::here("logs", "koppen_geiger")
dir.create(file.path(log_dir, "failed"), showWarnings = FALSE, recursive = TRUE)

# Write to a temporary name in the table folder, then move into place: the
# real path never holds a partial file.
write_atomic <- function(df, path) {
  tmp <- file.path(dirname(path), paste0(".tmp_", basename(path)))
  write_parquet(df, tmp)
  move_into_place(tmp, path)
}

work_items <- split(work, seq_len(nrow(work)))

plan(multisession, workers = workers)
status <- future_lapply(
  work_items,
  function(item) {
    cc <- item$country
    tag <- item$tag
    units <- item$units[[1]]
    label <- paste0(cc, ifelse(is.na(tag), "", paste0("_", tag)))
    tryCatch(
      {
        item_psu <- filter(psu, country == cc, file_source %in% units)
        res <- kg_classify_clusters(
          psu = item_psu,
          layers = layers,
          legend = legend,
          country = cc,
          max_nearest_km = max_nearest_km
        )
        # One summary row per cluster x layer, for exactly the item's units
        n_clusters <- item_psu |>
          distinct(DHSID, file_source) |>
          count(unit = file_source)
        if (nrow(res$summary) != sum(n_clusters$n) * nrow(layers)) {
          stop(sprintf(
            "%d summary rows, expected %d clusters x %d layers",
            nrow(res$summary),
            sum(n_clusters$n),
            nrow(layers)
          ))
        }
        if (!setequal(n_clusters$unit, units)) {
          stop("clusters of the item's units not all in psu_metadata")
        }
        outputs <- list(
          list(tbl = kg_tbl, df = res$summary),
          list(tbl = frac_tbl, df = res$fractions)
        )
        for (t in outputs) {
          if (!(t$tbl$table %in% item$tables[[1]])) {
            next
          }
          rel_path <- work_file(t$tbl, cc, tag)
          write_atomic(arrange(t$df, period, DHSID), file.path(db_base, rel_path))
          record_segment(
            table = t$tbl$table,
            file = rel_path,
            country = cc,
            coverage = n_clusters
          )
        }
        unlink(file.path(log_dir, "failed", paste0(label, ".log")))
        "ok"
      },
      error = function(e) {
        writeLines(
          c(
            paste0("item: ", label),
            paste0("error: ", conditionMessage(e)),
            paste0("timestamp: ", Sys.time())
          ),
          file.path(log_dir, "failed", paste0(label, ".log"))
        )
        "failed"
      }
    )
  },
  future.seed = TRUE
)
plan(sequential)

status <- unlist(status)
labels <- paste0(work$country, ifelse(is.na(work$tag), "", paste0("_", work$tag)))
message(sprintf(
  "Koppen-Geiger done: %d OK, %d failed%s.",
  sum(status == "ok"),
  sum(status == "failed"),
  if (any(status == "failed")) {
    sprintf(
      " (%s - see %s)",
      paste(labels[status == "failed"], collapse = ", "),
      file.path(log_dir, "failed")
    )
  } else {
    ""
  }
))
# --- Document the nearest-land imputation in README.md ----------------------
# Summarised over every segment of the table (not just this run), so the
# README describes the whole table.

kg_all <- open_dataset(table_files(kg_tbl, db_base)$path) |>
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
    read_parquet(file.path(db_base, "psu_metadata.parquet")) |>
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
