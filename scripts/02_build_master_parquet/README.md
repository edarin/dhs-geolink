# 02_build_master_parquet

Builds `dhs_geolink_db`, the parquet warehouse queried in
[03_extract_summarise](../03_extract_summarise/). Run in order:

1. **01_write_dhs_parquet.R** — writes `psu_metadata.parquet` (DHS clusters) and
   `survey_metadata.parquet` from the cleaned DHS GPS/survey files.
2. **02_insert_era5.R** — joins the per-gridpoint ERA5-Land timeseries downloaded by
   [`scripts/01_download/ECMWF.R`](../01_download/ECMWF.R) to DHS clusters and writes
   `era5_t2m/T2M_<CC>.parquet` and `era5_tp/TP_<CC>.parquet` (daily mean/min/max per cluster).
3. **03_insert_lghap.R** — concatenates the monthly per-country files produced by
   [`scripts/01_download/LGHAP.R`](../01_download/LGHAP.R) into
   `lghap_pm25/PM25_<CC>.parquet` and `lghap_aod/AOD_<CC>.parquet`.
4. **04_insert_t2m_climatology.R** — reads `era5_t2m/T2M_<CC>.parquet` (must already exist, from
   step 2) and writes `t2m_climatology/T2M_climatology_<CC>.parquet`: per cluster
   (`DHSID`+`file_source`) and per `stat` (mean/min/max), the 9 decile cutoffs (p10..p90) of the
   daily-value distribution over a fixed 1980-2010 reference period. Feeds the "relative bin"
   metric in `scripts/03_extract_summarise/insert_br_dob_t2m_bins.R` and
   `insert_br_mob_t2m_bins.R`.

Scripts 02-04 only join/aggregate — they don't download or extract source data; run the matching
script in `01_download/` first (04 only needs 02's output). All are resumable: they check what's
already written per country/date and skip work that's done, so re-running after a partial or
failed run is safe.
