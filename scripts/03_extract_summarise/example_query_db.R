# Example: querying dhs_geolink_db with dbplyr
#
# dhs_geolink_db is a folder of parquet files (built by scripts in
# 02_build_master_parquet/), not a live database server. duckdb can query
# those parquet files directly, including gridded exposure tables that are
# stored as one file per country (e.g. era5_t2m/<Country>.parquet). Each
# view is exposed as a lazy dplyr tbl via dbplyr, so it can be queried with
# ordinary dplyr verbs instead of hand-written SQL.
#
# Tables used here:
#   - psu_metadata:    one row per DHS cluster (join key: DHSID, SurveyId)
#   - survey_metadata: one row per DHS survey  (join key: SurveyId)
#   - era5_t2m:        daily temperature stats per cluster (join key: DHSID)
#   - era5_tp:         daily precipitation stats per cluster (join key: DHSID)
#   - lghap_PM25:      daily PM2.5 stats per cluster        (join key: DHSID)
#   - lghap_AOD:       daily AOD stats per cluster           (join key: DHSID)

source(here::here("R/setup.R"))
load_env()
library(duckdb)
library(DBI)
library(dbplyr)

# connect_dhs_geolink_db() (defined in R/setup.R) opens a duckdb connection
# and registers every table below as a SQL view in one go.
con <- connect_dhs_geolink_db(
  db_dir = file.path(Sys.getenv("DATA_OUT_FOLDER"), "dhs_geolink_db")
)

available <- dbListTables(con)
available

# ── Table schemas: columns, types, row counts ───────────────────────────────

for (name in available) {
  tb <- tbl(con, name)
  nrows <- tb |> summarise(n = n()) |> pull(n)
  # head(0) pulls zero rows but keeps R's column classes, so this reads the
  # schema without collecting any real data.
  types <- tb |> head(0) |> collect() |> sapply(class)
  cat("\n---", name, "(", nrows, "rows) ---\n")
  print(data.frame(column_name = names(types), column_type = unname(types)))
}

# ── Preview: first rows of every registered table ──────────────────────────

for (name in available) {
  cat("\n---", name, "---\n")
  print(tbl(con, name) |> head(5) |> collect())
}

# ── dbplyr handles to the views ─────────────────────────────────────────────
# tbl(con, name) is a lazy tibble: dplyr verbs build up a query, and nothing
# is pulled into R until collect() (or head()/collect()) runs it.

psu_metadata <- tbl(con, "psu_metadata")
survey_metadata <- tbl(con, "survey_metadata")

# ── 1. Survey-level overview ────────────────────────────────────────────────

survey_metadata |>
  select(CountryName, SurveyId, SurveyType, SurveyYear, SurveyYearLabel) |>
  arrange(CountryName, SurveyYear) |>
  select(-SurveyYear) |>
  head(10) |>
  collect()

# ── 2. Cluster counts by country/urban-rural, joining psu_metadata to ──────
#      survey_metadata on SurveyId ──────────────────────────────────────────

psu_metadata |>
  inner_join(
    survey_metadata |> select(SurveyId, SurveyType),
    by = "SurveyId"
  ) |>
  count(CountryName, SurveyType, URBAN_RURA, name = "n_clusters") |>
  arrange(CountryName) |>
  collect()

# ── 3. Climate summary for one country's clusters ──────────────────────────
#      joining era5_t2m to psu_metadata on DHSID ────────────────────────────

country <- "Albania"


era5_t2m <- tbl(con, "era5_t2m")


era5_t2m |>
  mutate(year = year(as.Date(date))) |>
  filter(stat == "mean" & country == 'AL' & year == 2020) |>
  inner_join(psu_metadata, by = c("DHSID", "file_source")) |>
  # group_by(DHSID, URBAN_RURA, year) |>
  # summarise(mean_t2m = mean(value - 273.15, na.rm = TRUE), .groups = "drop") |>
  arrange(DHSID, year) |>
  head(10) |>
  collect()

# ── 4. Combine temperature and precipitation for one cluster ───────────────

if (all(c("era5_t2m", "era5_tp") %in% available)) {
  era5_tp <- tbl(con, "era5_tp")

  t2m_mean <- era5_t2m |>
    filter(stat == "mean") |>
    select(DHSID, date, mean_t2m = value)

  tp_mean <- era5_tp |>
    filter(stat == "mean") |>
    select(DHSID, date, total_tp = value)

  t2m_mean |>
    inner_join(tp_mean, by = c("DHSID", "date")) |>
    inner_join(psu_metadata, by = "DHSID") |>
    filter(CountryName == country) |>
    select(DHSID, date, mean_t2m, total_tp) |>
    arrange(DHSID, date) |>
    head(10) |>
    collect()
}

# ── 5. PM2.5 summary for one country's clusters ─────────────────────────────
#      joining lghap_pm25 to psu_metadata on DHSID ──────────────────────────

if ("lghap_pm25" %in% available) {
  lghap_pm25 <- tbl(con, "lghap_pm25")

  lghap_pm25 |>
    mutate(year = year(as.Date(date))) |>
    filter(stat == "mean" & country == 'AL' & year == 2020) |>
    inner_join(psu_metadata, by = c("DHSID", "file_source")) |>
    arrange(DHSID, date) |>
    head(10) |>
    collect()
}

# ── 6. AOD summary for one country's clusters ───────────────────────────────
#      joining lghap_aod to psu_metadata on DHSID ───────────────────────────

if ("lghap_aod" %in% available) {
  lghap_aod <- tbl(con, "lghap_aod")

  lghap_aod |>
    mutate(year = year(as.Date(date))) |>
    filter(stat == "mean" & country == 'AL' & year == 2020) |>
    inner_join(psu_metadata, by = c("DHSID", "file_source")) |>
    arrange(DHSID, date) |>
    head(10) |>
    collect()
}

# ── 7. Combine PM2.5 and AOD for one cluster ────────────────────────────────

if (all(c("lghap_pm25", "lghap_aod") %in% available)) {
  pm25_mean <- lghap_pm25 |>
    filter(stat == "mean") |>
    select(DHSID, date, mean_pm25 = value)

  aod_mean <- lghap_aod |>
    filter(stat == "mean") |>
    select(DHSID, date, mean_aod = value)

  pm25_mean |>
    inner_join(aod_mean, by = c("DHSID", "date")) |>
    inner_join(psu_metadata, by = "DHSID") |>
    filter(CountryName == country) |>
    select(DHSID, date, mean_pm25, mean_aod) |>
    arrange(DHSID, date) |>
    head(10) |>
    collect()
}

dbDisconnect(con, shutdown = TRUE)
