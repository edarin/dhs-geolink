# Rebuilding the data: the pipeline

These scripts rebuild the DHS-GeoLink tables from the sources: DHS, the Copernicus Climate Data Store, LGHAP and the Köppen-Geiger maps. Most data users don't need them: the cluster-level tables are on Zenodo and are read with the `dhsgeolink` package (see the [main README](../README.md)). The tables themselves are documented in the main README.

Running the full pipeline takes days and needs DHS and Copernicus accounts, tens of GB of scratch space and a multi-core machine.

## Steps

The scripts run in order, one layer at a time. Each layer has its own README:

1. **[01_download/](01_download/README.md)**: download the source data. Run `DHS_gps.R` first (DHS survey inventory and GPS clusters), then `DHS_br.R` (birth recodes), `ECMWF.R` (ERA5-Land and UTCI, per grid point), `LGHAP.R` (PM2.5/AOD) and `KoppenGeiger.R`. The per-cluster, per-day aggregation over each cluster's buffer happens here.
2. **[02_build_master_parquet/](02_build_master_parquet/README.md)**: join and concatenate the downloads into the `dhs_geolink_db` parquet warehouse, then compute the climatologies (`04_insert_climatology.R`, once per variable: `Rscript 04_insert_climatology.R utci`).
3. **[03_extract_summarise/](03_extract_summarise/README.md)**: build the birth-level tables from the warehouse (`insert_br_{dob,mob}_exposure.R`, then `insert_br_{dob,mob}_bins.R` for T2M by default or `Rscript insert_br_dob_bins.R utci`). The scripts skip output files that already exist, so move or delete old outputs before a rerun.
4. **04_export/**: write the Zenodo copy of the cluster-level tables (`zenodo_export.R`) and draft the Zenodo records (`--dry-run`, `--upload`; metadata in `zenodo_metadata.json`). See the header of [zenodo_export.R](04_export/zenodo_export.R).

Each script starts with `source(here::here("scripts/R/setup.R"))`, which attaches the packages in `requirements.R`, and loads the `dhsgeolink` package from this repository with `devtools::load_all()`; scripts then call `load_env()` to read `.env`. Run them from the repository root.

## Updating the data

To add surveys or years, the warehouse grows by new files ("segments") instead of rewriting the existing ones. A table folder can hold several files per country, e.g. `psu_era5_t2m/T2M_KE.parquet` (first build), `T2M_KE_KE2025DHS.parquet` (a survey added later, all dates) and `T2M_KE_y2026.parquet` (a year added later, all clusters). Each cluster-day is in exactly one of them. `zenodo_export.R` will merge them back into one file per country.

- [config/scope.yml](config/scope.yml) says what the warehouse should cover: the latest survey year, and the date range of each source.
- `dhs_geolink_db/_segments.csv` (the manifest) records what each file covers, per survey: clusters or births, and dates. See [R/segments.R](R/segments.R).
- [plan.R](plan.R) compares the two, and the DHS website, and lists what is missing per table and which scripts to run. It changes no data and writes `logs/plan.json`.

``` bash
# edit scripts/config/scope.yml (date_end, max_year), or nothing to pick up new DHS surveys
Rscript scripts/plan.R                 # --offline to skip the DHS website
```

Work in progress: the build scripts do not read the plan or write segments yet, so for now the plan is a to-do list. [register_existing_segments.R](register_existing_segments.R) records the files built before the manifest existed (run once; about an hour for the whole warehouse).

## Layout

``` text
dhs-geolink/
├── .env.example
├── R/                                # the dhsgeolink package
│   ├── connect.R                     # connect_dhs_geolink_db(), dhs_geolink_dir()
│   ├── download.R                    # dhs_geolink_download(), dhs_geolink_records()
│   ├── bins.R                        # bin_variables (shared with the pipeline)
│   ├── birth_exposure.R              # birth_exposure_weekly/monthly/bins(), cluster_climatology()
│   └── birth_sql.R                   # SQL of the br_* and climatology tables (shared with the pipeline)
├── scripts/
│   ├── plan.R                        # what is left to build (reads config/scope.yml and the manifest)
│   ├── register_existing_segments.R  # one-off: record existing files in the manifest
│   ├── config/scope.yml              # what the warehouse should cover
│   ├── 01_download/
│   │   ├── DHS_gps.R                 # DHS survey inventory + GPS clusters (run first)
│   │   ├── DHS_br.R                  # DHS birth recodes (br_dhs, br_dhs_dob)
│   │   ├── ECMWF.R                   # ERA5-Land T2M/TP and UTCI, per grid point
│   │   ├── LGHAP.R                   # PM2.5/AOD, per country per month
│   │   └── KoppenGeiger.R            # Köppen-Geiger 1-km maps (figshare)
│   ├── 02_build_master_parquet/
│   │   ├── 01_write_dhs_parquet.R    # psu_metadata.parquet, survey_metadata.parquet
│   │   ├── 02_insert_era5.R          # joins ECMWF.R output -> psu_era5_t2m/, psu_era5_tp/, psu_era5_utci/
│   │   ├── 03_insert_lghap.R         # joins LGHAP.R output -> psu_lghap_pm25/, psu_lghap_aod/
│   │   ├── 04_insert_climatology.R   # psu_t2m_climatology/, psu_utci_climatology/
│   │   └── 05_insert_koppen_geiger.R # classifies clusters -> psu_koppenGeiger/, psu_koppenGeiger_frac/
│   ├── 03_extract_summarise/
│   │   ├── insert_br_dob_exposure.R  # br_dob_<var>/
│   │   ├── insert_br_mob_exposure.R  # br_mob_<var>/
│   │   ├── insert_br_dob_bins.R      # br_dob_<var>_bins/
│   │   ├── insert_br_mob_bins.R      # br_mob_<var>_bins/
│   │   └── example_query_db.R        # dbplyr query examples against dhs_geolink_db
│   ├── 04_export/
│   │   ├── zenodo_export.R           # Zenodo copy of the cluster-level tables
│   │   └── zenodo_metadata.json      # Zenodo record metadata
│   └── R/                            # pipeline-only helpers
│       ├── setup.R                   # attaches packages, load_all(), load_env(), zip/README helpers
│       ├── bin_args.R                # bin_variable_from_args()
│       ├── daily_master_template.R   # buffer_psu(), extract_day()
│       ├── dhs_calendar_conversion.R # DHS century day/month codes, Ethiopian/Nepali calendars
│       ├── ecmw_download.R           # ECMWF.R helpers
│       ├── lghap_download.R          # LGHAP.R helpers
│       ├── url_download.R            # url_download(), figshare_files()
│       ├── extract_categorical.R     # class fractions/majority of categorical rasters in buffers
│       ├── koppen_geiger.R           # Köppen-Geiger layers, legend, cluster classification
│       ├── segments.R                # table list, segment manifest, scope.yml
│       ├── sort_parquet.R            # sort_parquet_by_bucket()
│       └── zenodo_upload.R           # draft Zenodo records from the export
└── dhs_geolink_db/                   # output parquet warehouse, under DATA_OUT_FOLDER
    ├── _segments.csv                 # manifest: what each file covers
    ├── psu_metadata.parquet, survey_metadata.parquet, koppenGeiger_metadata.parquet
    ├── psu_era5_t2m/, psu_era5_tp/, psu_era5_utci/   # one parquet per DHS country code
    ├── psu_lghap_pm25/, psu_lghap_aod/
    ├── psu_koppenGeiger/, psu_koppenGeiger_frac/
    ├── psu_t2m_climatology/, psu_utci_climatology/
    ├── br_dhs/, br_dhs_dob/
    └── br_dob_<var>/, br_mob_<var>/, br_{dob,mob}_<var>_bins/
```

## `.env` convention

Copy [.env.example](../.env.example) to `.env` at the repository root and fill it in. It documents every variable; the essentials:

- `DATA_IN_FOLDER` (raw downloads and staging) and `DATA_OUT_FOLDER` (warehouse root). For researchers with access to the NDPH network, set `DATA_OUT_FOLDER` to `K:/SEXRATIO/data/out` (forward slashes), a drive you should have mounted first in your Windows session.
- DHS credentials (`DHS_EMAIL`, `DHS_PASSWORD`, `DHS_PROJECT`) and Copernicus CDS credentials (`ECMWF_USER`, `ECMWF_API_KEY`).
- `02_build_master_parquet/` writes one parquet per DHS country code under `DATA_OUT_FOLDER/dhs_geolink_db/<table>/<VAR>_<CC>.parquet`.
- `03_extract_summarise/` reads only from `DATA_OUT_FOLDER/dhs_geolink_db` via `connect_dhs_geolink_db()`, which registers each table as a duckdb/dbplyr view.

## Generated README tables

Several scripts rewrite tables in the main README between `<!-- <name>:start -->` and `<!-- <name>:end -->` markers (with `update_readme_section()` in [R/setup.R](R/setup.R), or inline). Keep those markers when editing the README:

| Marker | Written by |
|---|---|
| `country_overview_table` | [01_download/DHS_gps.R](01_download/DHS_gps.R) |
| `dob_overview_table` | [01_download/DHS_br.R](01_download/DHS_br.R) |
| `koppenGeiger_imputation` | [02_build_master_parquet/05_insert_koppen_geiger.R](02_build_master_parquet/05_insert_koppen_geiger.R) |
| `br_dob_exposure_overview_table` | [03_extract_summarise/insert_br_dob_exposure.R](03_extract_summarise/insert_br_dob_exposure.R) |
| `br_mob_exposure_overview_table` | [03_extract_summarise/insert_br_mob_exposure.R](03_extract_summarise/insert_br_mob_exposure.R) |

## DHS GPS survey inventory: processing outputs

The DHS download step keeps an inventory of DHS surveys that have GPS cluster data:

- In memory, the survey metadata is stored in `gps_datasets`.
- The same inventory is written to `gps_datasets_metadata.csv`, under `data/out/DHS/`.
- GPS observations without a DHS cluster ID or coordinates are collected in `data/out/DHS/gps_missing_cluster.csv` for follow-up.
- GPS observations falling outside their country boundaries are collected in `data/out/DHS/gps_out_of_bounds.gpkg`.
- Processing errors are logged in `data/out/DHS/dhs_processing_log.txt`.
