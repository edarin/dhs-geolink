# 02_build_master_parquet

Builds `dhs_geolink_db`, the parquet warehouse queried in
[03_extract_summarise](../03_extract_summarise/). Run in order:

1. **01_write_dhs_parquet.R**: writes `psu_metadata.parquet` (DHS clusters) and
   `survey_metadata.parquet` from the cleaned DHS GPS/survey files.
2. **02_insert_era5.R**: joins the per-gridpoint ERA5-Land timeseries downloaded by
   [`scripts/01_download/ECMWF.R`](../01_download/ECMWF.R) to DHS clusters and writes
   `psu_era5_t2m/T2M_<CC>.parquet` and `psu_era5_tp/TP_<CC>.parquet` (daily mean/min/max per cluster).
3. **03_insert_lghap.R**: concatenates the monthly files produced by
   [`scripts/01_download/LGHAP.R`](../01_download/LGHAP.R) for each planned item into
   `psu_lghap_pm25/PM25_<CC>[_<tag>].parquet` and `psu_lghap_aod/AOD_<CC>[_<tag>].parquet`,
   and records each file in `_segments.csv`.
4. **04_insert_climatology.R**: for one variable (T2M by default, or
   `Rscript 04_insert_climatology.R utci`; see `bin_variables` in [`R/bins.R`](../../R/bins.R)) reads
   `era5_<var>/<VAR>_<CC>.parquet` (must already exist, from step 2) and writes
   `<var>_climatology/<VAR>_climatology_<CC>.parquet`: per cluster
   (`DHSID`+`file_source`) and per `stat` (mean/min/max), the 9 decile cutoffs (p10..p90) of the
   daily-value distribution over a fixed 1980-2010 reference period. Feeds the "relative bin"
   metric in `scripts/03_extract_summarise/insert_br_dob_bins.R` and
   `insert_br_mob_bins.R`.

5. **05_insert_koppen_geiger.R**: classifies every cluster in `psu_metadata` with the
   Köppen-Geiger maps from [`scripts/01_download/KoppenGeiger.R`](../01_download/KoppenGeiger.R).
   Being a static categorical raster, it is extracted here directly (no per-date staging): per
   cluster buffer and period, the class at the point, the majority class, and every class's land
   area share. Writes `psu_koppenGeiger/KG_<CC>.parquet`, `psu_koppenGeiger_frac/KG_FRAC_<CC>.parquet`
   and `koppenGeiger_metadata.parquet`. Pass country codes to rebuild only those
   (`Rscript 05_insert_koppen_geiger.R AL,NG`); set `overwrite <- TRUE` after adding clusters.
   The extraction logic is generic for any categorical raster
   ([`scripts/R/extract_categorical.R`](../R/extract_categorical.R)).

Scripts 02-04 only join/aggregate: they don't download or extract source data; run the matching
script in `01_download/` first (04 only needs 02's output). All are resumable: they check what's
already written per country/date and skip work that's done, so re-running after a partial or
failed run is safe.
