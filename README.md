# dhs_geolink

Project name: **dhs_geolink**.  
R package identifier: **dhsgeolink**.

## Aim

Develop linkage between DHS clusters and ACLED, UPCD, ERA5, LGHAP (air pollutants), and UTCI data.

## Planned deliverables

1. Daily master linkage table between DHS clusters and daily observations for:
   - Temperature (mean, max, min)
   - Precipitation
   - Pollution
   - Conflict events
   - Spatial aggregation rules:
     - 10 km buffer for rural clusters
     - 2 km buffer for urban clusters
   - Master columns:
     - cluster_id, survey_id, country, latitude, longitude, urban_rural, buffer_size_km, date
     - source_name, variable_name, variable_type, value, unit, aggregation_method
   - Lookup tables:
     - cluster, survey, country, source, variable definitions
   - Country × variable extracts if daily master volume is too large
2. Monthly aggregation functions for:
   - mean_min, mean_max, mean_mean, min_min, max_max
   - count of days in 5 temperature bins
   - total values and totals by conflict type
3. Update functions to refresh linked data outputs.

## Package structure

- `DESCRIPTION`: package metadata
- `NAMESPACE`: exported functions
- `R/`: package functions
- `man/`: Rd documentation

## Proposed workflow structure

Use three script layers aligned to the workflow:

```text
dhs-geolink/
├── .env.example
├── scripts/
│   ├── 01_download/
│   │   ├── download_acled.R
│   │   ├── download_upcd.R
│   │   ├── download_era5.R
│   │   ├── download_lghap.R
│   │   └── download_utci.R
│   ├── 02_build_master_parquet/
│   │   ├── build_daily_master.R
│   │   ├── build_country_partitions.R
│   │   └── build_exposure_partitions.R
│   └── 03_extract_summarise/
│       ├── extract_country_subset.R
│       ├── summarise_monthly.R
│       └── summarise_conflict_types.R
├── R/
│   ├── daily_master_template.R
│   ├── aggregate_monthly_covariates.R
│   ├── update_linked_data.R
│   └── paths.R
└── output/
    └── parquet/   # local build dir from .env (not committed)
```

### `.env` convention

- Set local parquet root with `DHS_GEOLINK_PARQUET_DIR`.
- Scripts in `02_build_master_parquet/` should write partitioned parquet files under:
  - `country=<iso3>/`
  - `exposure=<domain>/`
- Scripts in `03_extract_summarise/` should read only from `DHS_GEOLINK_PARQUET_DIR`.
