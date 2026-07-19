# 01_download

Scripts to download source inputs into local staging files (`DATA_IN_FOLDER`/`DATA_OUT_FOLDER`).

- **DHS.R** — downloads DHS survey metadata and GPS datasets via `rdhs`, cleans them into
  `DHS/dhs_gps_cleaned.rds` and `DHS/gps_datasets_metadata.csv`. Run this first — everything
  else joins to DHS cluster locations, which
  [`02_build_master_parquet/01_write_dhs_parquet.R`](../02_build_master_parquet/01_write_dhs_parquet.R)
  turns into `psu_metadata.parquet`.
- **ECMWF.R** — downloads ERA5-Land temperature/precipitation timeseries per grid point from the
  CDS API, extracts the zips, and validates the resulting per-gridpoint parquet files. Doesn't
  join to clusters itself — that's
  [`02_build_master_parquet/02_insert_era5.R`](../02_build_master_parquet/02_insert_era5.R).
- **LGHAP.R** — downloads LGHAP PM2.5/AOD monthly archives and extracts daily cluster-level
  stats to one parquet per country per month. Joining those into per-country master files is
  [`02_build_master_parquet/03_insert_lghap.R`](../02_build_master_parquet/03_insert_lghap.R).

Each script gates its stages behind boolean flags near the top (`download`, `extract`, `check`,
etc.) so re-running only does the work that hasn't completed yet.
