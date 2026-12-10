# 03_extract_summarise

Scripts to extract subsets and produce summary outputs from partitioned parquet files.

See [example_query_db.R](example_query_db.R) for how to connect and query these tables with
dbplyr. `connect_dhs_geolink_db()` (in `R/connect.R`) registers each one as a duckdb view.

## Tables available

Snapshot taken 2026-07-19. `dhs_geolink_db` is built incrementally (see
[02_build_master_parquet](../02_build_master_parquet/)), so row counts, date ranges and country
coverage for the gridded exposure tables will grow as processing continues — re-run the queries
in `example_query_db.R` for current numbers.

| Table             | Columns                                                                 | Rows          | Date range              | Clusters | Countries |
| ------------------ | ------------------------------------------------------------------------ | ------------- | ------------------------ | -------- | --------- |
| `psu_metadata`     | CCFIPS, file_source, DHSID, DHS_CountryCode, SOURCE, LATNUM, LONGNUM, DATUM, DHSYEAR, DHSCLUST, URBAN_RURA, ADM1FIPS, ADM1FIPSNA, ADM1SALBNA, ADM1SALBCO, ADM1DHS, ALT_GPS, ALT_DEM, SurveyId, CountryName | 179,367       | —                        | 179,367  | 62        |
| `survey_metadata`  | SurveyId, SurveyType, CountryName, DHS_CountryCode, SurveyYear, SurveyYearLabel, FileName, FileFormat, FileSize, DatasetType, FileDateLastModified | 241           | 1986–2024 (SurveyYear)   | —        | 62        |
| `psu_era5_t2m`         | country, DHSID, file_source, date, variable, stat, value                 | 8,918,383,986 | 1980-01-01 to 2025-12-31 | 175,548  | 62        |
| `psu_era5_tp`          | country, DHSID, file_source, date, variable, stat, value                 | 8,918,383,986 | 1980-01-01 to 2025-12-31 | 175,548  | 62        |
| `psu_lghap_pm25`       | country, DHSID, file_source, date, variable, stat, value                 | 30,520,728    | 2000-01-01 to 2021-12-31 | 1,266    | 1         |
| `psu_lghap_aod`        | country, DHSID, file_source, date, variable, stat, value                 | 1,366,896,024 | 2000-01-01 to 2024-12-31 | 49,894   | 28        |
| `psu_t2m_climatology`  | DHSID, file_source, stat, percentile, threshold_k                        | —             | 1980-2010 reference period | —      | —         |
| `psu_utci_climatology` | DHSID, file_source, stat, percentile, threshold_k                        | —             | 1980-2010 reference period | —      | —         |

Notes:
- `psu_era5_t2m`/`psu_era5_tp` cover all 62 countries in `psu_metadata`; the LGHAP tables (PM2.5, AOD)
  are still being built out — `psu_lghap_pm25` currently has only 1 country processed (Côte
  d'Ivoire) and `psu_lghap_aod` has 28 of 62. Check `logs/lghap_join/failed/` for countries that
  errored out during extraction.
- `stat` is one of `mean`, `min`, `max`, computed per cluster per day from the buffered PSU
  polygon (2 km urban / 10 km rural).
- `psu_t2m_climatology` / `psu_utci_climatology` (built by
  [`scripts/02_build_master_parquet/04_insert_climatology.R`](../02_build_master_parquet/04_insert_climatology.R))
  hold, per `(DHSID, file_source, stat)`, the 9 decile cutoffs (`percentile` 10..90,
  `threshold_k` in Kelvin) of that cluster/stat's daily `psu_era5_t2m` / `psu_era5_utci` distribution
  over 1980-2010. They're reference tables, not exposure timeseries — used to define the
  "relative bin" metric in `br_{dob,mob}_t2m_bins` / `br_{dob,mob}_utci_bins` (see root
  [README.md](../../README.md)).
