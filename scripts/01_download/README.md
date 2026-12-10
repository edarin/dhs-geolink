# 01_download

Scripts to download source inputs into local staging files (`DATA_IN_FOLDER`/`DATA_OUT_FOLDER`).

- **DHS_gps.R** — downloads DHS survey metadata and GPS datasets via `rdhs`, cleans them into
  `DHS/dhs_gps_cleaned.rds` and `DHS/gps_datasets_metadata.csv`. Run this first — everything
  else joins to DHS cluster locations or the survey/country metadata it produces, which
  [`02_build_master_parquet/01_write_dhs_parquet.R`](../02_build_master_parquet/01_write_dhs_parquet.R)
  turns into `psu_metadata.parquet` and `survey_metadata.parquet`.
- **DHS_br.R** — downloads Birth Recode (BR) datasets via `rdhs`, subsets each survey to a fixed
  set of maternal/child variables of interest, and saves the combined list to
  `DHS/br_files_all.rds`. Also writes one parquet per country directly to
  `dhs_geolink_db/br_dhs/BR_<CC>.parquet` (`v001` renamed to `DHSCLUST`), using
  `DHS_CountryCode` joined from `gps_datasets_metadata.csv` — so **DHS_gps.R must run first**.
  SPA surveys are excluded from the parquet output.
- **ECMWF.R** — downloads ERA5-Land temperature/precipitation timeseries per grid point from the
  CDS API, extracts the zips, and validates the resulting per-gridpoint parquet files. Doesn't
  join to clusters itself — that's
  [`02_build_master_parquet/02_insert_era5.R`](../02_build_master_parquet/02_insert_era5.R).
- **LGHAP.R** — downloads LGHAP PM2.5/AOD monthly archives and extracts daily cluster-level
  stats to one parquet per country per month. Joining those into per-country master files is
  [`02_build_master_parquet/03_insert_lghap.R`](../02_build_master_parquet/03_insert_lghap.R).

- **KoppenGeiger.R** — downloads the Beck et al. (2023) 1-km Köppen-Geiger maps
  (`koppen_geiger_tif.zip`) from figshare, verifying its MD5 against the checksum figshare
  publishes, and unzips the requested layers (historical periods by default) plus `legend.txt`
  into `Koppen-Geiger/extracted/`. Cluster classification is
  [`02_build_master_parquet/05_insert_koppen_geiger.R`](../02_build_master_parquet/05_insert_koppen_geiger.R).
  The download helpers are generic ([`scripts/R/url_download.R`](../R/url_download.R):
  `url_download()`, `figshare_files()`).

Each script gates its stages behind boolean flags near the top (`download`, `extract`, `check`,
etc.) so re-running only does the work that hasn't completed yet.
