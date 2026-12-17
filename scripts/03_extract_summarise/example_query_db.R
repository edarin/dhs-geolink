# Example: querying dhs_geolink_db with dbplyr
#
# dhs_geolink_db is a folder of parquet files (built by scripts in
# 02_build_master_parquet/), not a live database server. duckdb can query
# those parquet files directly, including gridded exposure tables that are
# stored as one file per country (e.g. psu_era5_t2m/<Country>.parquet). Each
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
#   - br_dob:          one row per birth with an exact date of birth (b18),
#                        the maternal/child covariates from BR              (join key: SurveyId, caseid, bord; DHSCLUST -> psu_metadata)
#   - br_dob_pm25:     52 pre-birth weekly PM2.5 stats per birth, plus
#                        week 0 (birth day + 6 days after; absent when the
#                        data doesn't cover all 7 days - week >= 1 gives the
#                        pre-birth window only)
#                        (join key: SurveyId, caseid, bord -> birth;
#                         DHSID -> cluster/psu_metadata)
#   - br_dob_t2m:      52 pre-birth weekly temperature stats per birth,
#                        plus week 0 (same rule and join keys as br_dob_pm25)

source(here::here("scripts/R/setup.R"))
load_env()
library(duckdb)
library(DBI)
library(dbplyr)

print_data_paths(Reads = file.path(Sys.getenv("DATA_OUT_FOLDER"), "dhs_geolink_db"))

# connect_dhs_geolink_db() (R/connect.R) opens a duckdb connection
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


era5_t2m <- tbl(con, "psu_era5_t2m")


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

if (all(c("psu_era5_t2m", "psu_era5_tp") %in% available)) {
  era5_tp <- tbl(con, "psu_era5_tp")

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

if ("psu_lghap_pm25" %in% available) {
  lghap_pm25 <- tbl(con, "psu_lghap_pm25")

  lghap_pm25 |>
    # mutate(year = year(as.Date(date))) |>
    # filter(stat == "mean" & country == 'AL' & year == 2020) |>
    # inner_join(psu_metadata, by = c("DHSID", "file_source")) |>
    # arrange(DHSID, date) |>
    # head(10) |>
    collect()
}

# ── 6. AOD summary for one country's clusters ───────────────────────────────
#      joining lghap_aod to psu_metadata on DHSID ───────────────────────────

if ("psu_lghap_aod" %in% available) {
  lghap_aod <- tbl(con, "psu_lghap_aod")

  lghap_aod |>
    mutate(year = year(as.Date(date))) |>
    filter(stat == "mean" & country == 'AL' & year == 2020) |>
    inner_join(psu_metadata, by = c("DHSID", "file_source")) |>
    arrange(DHSID, date) |>
    head(10) |>
    collect()
}

# ── 7. Combine PM2.5 and AOD for one cluster ────────────────────────────────

if (all(c("psu_lghap_pm25", "psu_lghap_aod") %in% available)) {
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

# ── 8. Pre-birth weekly PM2.5 exposure for one survey's births ──────────────
#      br_dob_pm25 is already long (one row per birth x week x stat, week
#      0-52, where week 0 is the birth week and 1-52 precede birth) - no
#      join needed to see it, but note it only covers births with an exact
#      Century Day Code of birth (b18), i.e. the countries/surveys listed in
#      br_dhs_dob (see scripts/01_download/DHS_br.R and
#      scripts/03_extract_summarise/insert_br_dob_exposure.R) ────────────────

if ("br_dob_pm25" %in% available) {
  br_dob_pm25 <- tbl(con, "br_dob_pm25")

  a <- br_dob_pm25 |>
    filter(stat == "mean") |>
    #arrange(caseid, bord, week, stat) |>
    #head(15) |>
    collect()
}

# ── 9. Wide per-birth-week shape (mean/min/max as columns) ──────────────────
#      The long format is convenient for storage, but analysis usually wants
#      one row per birth-week with a column per stat - pivot_wider() does
#      that after collect()ing (dbplyr can't push PIVOT through duckdb here).

if ("br_dob_pm25" %in% available) {
  br_dob_pm25 |>
    filter(SurveyId == "AL2017DHS") |>
    collect() |>
    tidyr::pivot_wider(
      id_cols = c(SurveyId, caseid, bord, DHSID, week),
      names_from = stat,
      names_prefix = "pm25_",
      values_from = value
    ) |>
    arrange(caseid, bord, week) |>
    head(10)
}

# ── 10. Join a birth's exposure history back to cluster geography ──────────
#       (join key: DHSID -> psu_metadata) ───────────────────────────────────

if (all(c("br_dob_pm25", "psu_metadata") %in% available)) {
  br_dob_pm25 |>
    filter(SurveyId == "AL2017DHS", stat == "mean", week == 1) |>
    inner_join(psu_metadata, by = c("SurveyId", "DHSID")) |>
    select(caseid, bord, DHSID, URBAN_RURA, ADM1FIPSNA, value) |>
    arrange(caseid, bord) |>
    head(10) |>
    collect()
}

# ── 11. Combine PM2.5 and temperature exposure for the same births ─────────
#       (join key: SurveyId, caseid, bord, DHSID, week) ─────────────────────

if (all(c("br_dob_pm25", "br_dob_t2m") %in% available)) {
  br_dob_t2m <- tbl(con, "br_dob_t2m")

  pm25_weekly_mean <- br_dob_pm25 |>
    filter(stat == "mean") |>
    select(SurveyId, caseid, bord, DHSID, week, mean_pm25 = value)

  t2m_weekly_mean <- br_dob_t2m |>
    filter(stat == "mean") |>
    select(SurveyId, caseid, bord, DHSID, week, mean_t2m = value)

  pm25_weekly_mean |>
    inner_join(
      t2m_weekly_mean,
      by = c("SurveyId", "caseid", "bord", "DHSID", "week")
    ) |>
    filter(SurveyId == "AL2017DHS") |>
    arrange(caseid, bord, week) |>
    head(10) |>
    collect()
}

# ── 12. Join a birth's exposure history back to its own covariates ─────────
#       (join key: SurveyId, caseid, bord) - e.g. mean PM2.5 in the week
#       right before birth (week 1) by child's sex (b4: 1 = male, 2 = female)

if (all(c("br_dob_pm25", "br_dhs_dob") %in% available)) {
  br_dob <- tbl(con, "br_dhs_dob")

  br_dob_pm25 |>
    filter(stat == "mean", week == 1) |>
    inner_join(br_dob, by = c("SurveyId", "caseid", "bord")) |>
    filter(SurveyId == "AL2017DHS") |>
    group_by(b4) |>
    summarise(
      mean_pm25_week1 = mean(value, na.rm = TRUE),
      n = n(),
      .groups = "drop"
    ) |>
    collect()
}

# ── 13. Köppen-Geiger climate class of each cluster (static, per period) ───
#       (join key: DHSID, file_source) - kg_majority is the class covering
#       most of the buffer's land; join the legend for names/colours

if (all(c("psu_koppenGeiger", "koppenGeiger_metadata") %in% available)) {
  tbl(con, "psu_koppenGeiger") |>
    filter(period == "1991_2020") |>
    inner_join(
      tbl(con, "psu_metadata") |> select(DHSID, file_source, SurveyId),
      by = c("DHSID", "file_source")
    ) |>
    filter(SurveyId == "AL2017DHS") |>
    left_join(
      tbl(con, "koppenGeiger_metadata"),
      by = c("kg_majority" = "kg_code")
    ) |>
    count(kg_majority_class, kg_description, sort = TRUE) |>
    collect()
}

dbDisconnect(con, shutdown = TRUE)
