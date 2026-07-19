# dhs_geolink

Project name: **dhs_geolink**.  
R package identifier: **dhsgeolink**.

## Aim

Develop linkage between DHS clusters and ACLED, UPCD, ERA5, LGHAP (air pollutants), and UTCI data, Köppen-Geiger classification.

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

## Workflow structure

Three script layers aligned to the workflow: download source data, build it into the
`dhs_geolink_db` parquet warehouse, then extract/summarise from that warehouse.

```text
dhs-geolink/
├── .env.example
├── scripts/
│   ├── 01_download/                  # see scripts/01_download/README.md
│   │   ├── DHS.R                     # DHS survey metadata + GPS clusters (run first)
│   │   ├── ECMWF.R                   # ERA5-Land temperature/precipitation, per grid point
│   │   └── LGHAP.R                   # PM2.5/AOD, per country per month
│   ├── 02_build_master_parquet/      # see scripts/02_build_master_parquet/README.md
│   │   ├── 01_write_dhs_parquet.R    # psu_metadata.parquet, survey_metadata.parquet
│   │   ├── 02_insert_era5.R          # joins ECMWF.R output -> era5_t2m/, era5_tp/
│   │   └── 03_insert_lghap.R         # joins LGHAP.R output -> lghap_pm25/, lghap_aod/
│   └── 03_extract_summarise/         # see scripts/03_extract_summarise/README.md
│       └── example_query_db.R        # dbplyr query examples against dhs_geolink_db
├── R/
│   ├── setup.R                       # load_env(), connect_dhs_geolink_db(), zip helpers
│   ├── daily_master_template.R       # buffer_psu(), extract_day()
│   ├── ecmw_download.R               # ECMWF.R helpers
│   └── lghap_download.R              # LGHAP.R helpers
└── dhs_geolink_db/                   # output parquet warehouse, under DATA_OUT_FOLDER
    ├── psu_metadata.parquet
    ├── survey_metadata.parquet
    ├── era5_t2m/, era5_tp/           # one parquet per DHS country code
    └── lghap_pm25/, lghap_aod/       # one parquet per DHS country code
```

### `.env` convention

- Set `DATA_IN_FOLDER` (raw downloads/staging) and `DATA_OUT_FOLDER` (parquet warehouse root),
  see `.env.example`.
- `02_build_master_parquet/` writes one parquet per DHS country code under
  `DATA_OUT_FOLDER/dhs_geolink_db/<table>/<VAR>_<CC>.parquet`.
- `03_extract_summarise/` reads only from `DATA_OUT_FOLDER/dhs_geolink_db` via
  `connect_dhs_geolink_db()` (R/setup.R), which registers each table as a duckdb/dbplyr view.

## Database: `dhs_geolink_db`

`dhs_geolink_db` is a folder of parquet files, not a live database server. duckdb queries the
files directly, and `connect_dhs_geolink_db()` (R/setup.R) registers each one as a SQL view so it
can be queried with dbplyr instead of hand-written SQL (see
[example_query_db.R](scripts/03_extract_summarise/example_query_db.R)).

**Two kinds of tables:**
- `psu_metadata`: one row per DHS cluster (join key: `DHSID` + `SurveyId`). Has cluster
  coordinates, urban/rural classification, and admin codes.
- `survey_metadata`: one row per DHS survey (join key: `SurveyId`).
- Gridded exposure tables (`era5_t2m`, `era5_tp`, `lghap_pm25`, `lghap_aod`): long format, one
  row per cluster x day x stat (`mean`/`min`/`max`), joined to clusters on `DHSID`. Each is
  stored as one parquet file per DHS country code (e.g. `era5_t2m/T2M_AL.parquet`), which
  `connect_dhs_geolink_db()` unions into a single view per table.

**How a cluster's exposure value is computed:** every DHS cluster is buffered (2 km for urban,
10 km for rural, mirroring DHS's own displacement radius) and the raw raster/timeseries values that intersect the buffer are aggregated to a daily mean/min/max per cluster, weighted by area of overlap for gridded ERA5-Land points. That per-cluster-per-day aggregation is done in
`scripts/01_download/`; `scripts/02_build_master_parquet/` only joins/concatenates the results
into the tables above.

**Variables processed** 

| Variable | Table | Unit | Date range | Source |
| --- | --- | --- | --- | --- |
| 2m temperature | `era5_t2m` | Kelvin (K) | 1980–2025 | [ERA5-Land timeseries (CDS)](https://cds.climate.copernicus.eu/datasets/reanalysis-era5-land-timeseries) |
| Total precipitation | `era5_tp` | metres/hour (m) | 1980–2025 | [ERA5-Land timeseries (CDS)](https://cds.climate.copernicus.eu/datasets/reanalysis-era5-land-timeseries) |
| AOD | `lghap_aod` | unitless (optical depth) | 2000–2024 | [LGHAP (Zenodo, `ecnu_lghap` community)](https://zenodo.org/communities/ecnu_lghap) |
| PM2.5 | `lghap_pm25` | µg/m³ | 2000–2021 | [LGHAP (Zenodo, `ecnu_lghap` community)](https://zenodo.org/communities/ecnu_lghap) |

Köppen-Geiger classification, ACLED, UPCD, and UTCI are planned (see Aim above) but no download/build scripts exist for them
yet.

## DHS GPS survey inventory

This repo also keeps an inventory of DHS surveys that have GPS cluster data.

- In memory, the survey metadata is stored in `gps_datasets`.
- The same inventory is written to `gps_datasets_metadata.csv` during the DHS download step.
- The file is saved under `data/out/DHS/gps_datasets_metadata.csv`.

The country-level overview below is generated directly from [country_overview_table.md](country_overview_table.md) by [scripts/01_download/DHS.R](scripts/01_download/DHS.R).

<!-- country_overview_table:start -->
| Country | Code | Survey types | Available years | Surveys |
| --- | --- | --- | --- | ---: |
| Albania | AL | DHS | 2008-09, 2017-18 | 2 |
| Angola | AO | DHS, MIS | 2006-07, 2011, 2015-16, 2023-24 | 4 |
| Armenia | AM | DHS | 2010, 2015-16 | 2 |
| Bangladesh | BD | DHS | 1999-00, 2004, 2007, 2011, 2014, 2017-18, 2022 | 7 |
| Benin | BJ | DHS | 1996, 2001, 2011-12, 2017-18 | 4 |
| Bolivia | BO | DHS | 2008 | 1 |
| Burkina Faso | BF | DHS, MIS | 1993, 1998-99, 2003, 2010, 2014, 2017-18, 2021 | 7 |
| Burundi | BU | DHS, MIS | 2010, 2012, 2016-17 | 3 |
| Cambodia | KH | DHS | 2000, 2005, 2010, 2014, 2021-22 | 5 |
| Cameroon | CM | DHS, MIS | 1991, 2004, 2011, 2018, 2022 | 5 |
| Central African Republic | CF | DHS | 1994-95 | 1 |
| Chad | TD | DHS | 2014-15 | 1 |
| Colombia | CO | DHS | 2010 | 1 |
| Comoros | KM | DHS | 2012 | 1 |
| Congo Democratic Republic | CD | DHS | 2007, 2013-14, 2023-24 | 3 |
| Cote d'Ivoire | CI | DHS | 1994, 1998-99, 2011-12, 2021 | 4 |
| Dominican Republic | DR | DHS, SPE | 2007, 2013 | 3 |
| Egypt | EG | DHS | 1992, 1995, 2000, 2003, 2005, 2008, 2014 | 7 |
| Eswatini | SZ | DHS | 2006-07 | 1 |
| Ethiopia | ET | DHS | 2000, 2005, 2011, 2016, 2019 | 5 |
| Gabon | GA | DHS | 2012, 2019-21 | 2 |
| Gambia | GM | DHS | 2019-20 | 1 |
| Ghana | GH | DHS, MIS, OTH | 1993, 1998, 2003, 2008, 2014, 2016, 2017, 2019, 2022 | 9 |
| Guatemala | GU | DHS | 2014-15 | 1 |
| Guinea | GN | DHS, MIS | 1999, 2005, 2012, 2018, 2021 | 5 |
| Guyana | GY | DHS | 2009 | 1 |
| Haiti | HT | DHS | 2000, 2005-06, 2012, 2016-17 | 4 |
| Honduras | HN | DHS | 2011-12 | 1 |
| India | IA | DHS | 2015-16, 2019-21 | 2 |
| Indonesia | ID | DHS | 2002-03 | 1 |
| Jordan | JO | DHS | 2002, 2007, 2012, 2017-18, 2023 | 5 |
| Kenya | KE | DHS, MIS | 2003, 2008-09, 2014, 2015, 2020, 2022 | 6 |
| Kyrgyz Republic | KY | DHS | 2012 | 1 |
| Lesotho | LS | DHS | 2004, 2009, 2014, 2023-24 | 4 |
| Liberia | LB | DHS, MIS | 1986, 2007, 2009, 2011, 2013, 2016, 2019-20, 2022 | 8 |
| Madagascar | MD | DHS, MIS | 1997, 2008-09, 2011, 2013, 2016, 2021 | 6 |
| Malawi | MW | DHS, MIS | 2000, 2004, 2010, 2012, 2014, 2015-16, 2017, 2024 | 8 |
| Mali | ML | DHS, MIS, OTH | 1995-96, 2001, 2006, 2010, 2012-13, 2015, 2018, 2021, 2023-24 | 9 |
| Mauritania | MR | DHS | 2019-21 | 1 |
| Moldova | MB | DHS | 2005 | 1 |
| Morocco | MA | DHS | 2003-04 | 1 |
| Mozambique | MZ | AIS, DHS, MIS | 2009, 2011, 2015, 2018, 2022-23 | 5 |
| Myanmar | MM | DHS | 2015-16 | 1 |
| Namibia | NM | DHS | 2000, 2006-07, 2013 | 3 |
| Nepal | NP | DHS | 2001, 2006, 2011, 2016, 2022 | 5 |
| Niger | NI | DHS, MIS | 1992, 1998, 2012, 2021 | 4 |
| Nigeria | NG | DHS, MIS | 1990, 2003, 2008, 2010, 2013, 2015, 2018, 2021, 2024 | 9 |
| Pakistan | PK | DHS | 2006-07, 2017-18 | 2 |
| Peru | PE | DHS | 2000, 2004-06, 2007-08, 2009 | 4 |
| Philippines | PH | DHS | 2003, 2008, 2017, 2022 | 4 |
| Rwanda | RW | DHS, MIS | 2005, 2007-08, 2010, 2014-15, 2019-20, 2023 | 6 |
| Senegal | SN | DHS, MIS | 1992-93, 1997, 2005, 2008-09, 2010-11, 2012-13, 2014, 2015, 2016, 2017, 2018, 2019, 2020-21, 2023 | 14 |
| Sierra Leone | SL | DHS, MIS | 2008, 2013, 2016, 2019 | 4 |
| South Africa | ZA | DHS | 2016 | 1 |
| Tajikistan | TJ | DHS | 2012, 2017, 2023 | 3 |
| Tanzania | TZ | AIS, DHS, MIS | 1999, 2003-04, 2007-08, 2010, 2011-12, 2015-16, 2017, 2022 | 8 |
| Timor-Leste | TL | DHS | 2009-10, 2016 | 2 |
| Togo | TG | DHS, MIS | 1988, 1998, 2013-14, 2017 | 4 |
| Uganda | UG | AIS, DHS, MIS | 2000-01, 2006, 2009, 2011, 2014-15, 2016, 2018-19, 2024-25 | 9 |
| Uzbekistan | UZ | OTH | 2002 | 1 |
| Zambia | ZM | DHS | 2007, 2013-14, 2018, 2024 | 4 |
| Zimbabwe | ZW | DHS | 1999, 2005-06, 2010-11, 2015 | 4 |
<!-- country_overview_table:end -->

Some GPS observations do not have a DHS cluster ID or geographic coordinates. Those cases are collected in  [gps_missing_cluster.csv.csv](data/out/DHS/gps_missing_cluster.csv) for follow-up.


Some GPS observations are falling outside of their country boundaries. Those cases are collected in [gps_out_of_bounds.gpkg](data/out/DHS/gps_out_of_bounds.gpkg) for follow-up.


For more information about the errors during the processing please refer to the logfile at [dhs_processing_log.txt](data/out/DHS/dhs_processing_log.txt).