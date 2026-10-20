# dhs_geolink

Project name: **dhs_geolink**.  
R package identifier: **dhsgeolink**.

## Aim

Develop linkage between DHS clusters and ACLED, UPCD, ERA5, LGHAP (air pollutants), and UTCI data, Köppen-Geiger classification.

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
  see `.env.example`. For researchers having access to NDPH network, set up `DATA_OUT_FOLDER` as `K:\SEXRATIO\data\out`, drive that you should have mounted first to your Windows session.
- `02_build_master_parquet/` writes one parquet per DHS country code under
  `DATA_OUT_FOLDER/dhs_geolink_db/<table>/<VAR>_<CC>.parquet`.
- `03_extract_summarise/` reads only from `DATA_OUT_FOLDER/dhs_geolink_db` via
  `connect_dhs_geolink_db()` (R/setup.R), which registers each table as a duckdb/dbplyr view.

## Database: `dhs_geolink_db`

`dhs_geolink_db` is a folder of parquet files. duckdb queries the
files directly, and `connect_dhs_geolink_db()` (R/setup.R) registers each one as a SQL view so it
can be queried with dbplyr (see
[example_query_db.R](scripts/03_extract_summarise/example_query_db.R)).

**Two kinds of tables:**
- DHS metadata: `psu_metadata`: one row per DHS cluster (join key: `DHSID` + `SurveyId`). Has cluster
  coordinates, urban/rural classification, and admin codes. `survey_metadata`: one row per DHS survey (join key: `SurveyId`).
- Gridded exposure tables (`era5_t2m`, `era5_tp`, `lghap_pm25`, `lghap_aod`): long format, one
  row per cluster x day x stat (`mean`/`min`/`max`), joined to clusters on `DHSID`. Each is
  stored as one parquet file per DHS country code (e.g. `era5_t2m/T2M_AL.parquet`).


**How a cluster's exposure value is computed:** every DHS cluster is buffered (2 km for urban,
10 km for rural, mirroring DHS's own displacement radius) and the raw raster/timeseries values that intersect the buffer are aggregated to a daily mean/min/max per cluster, weighted by area of overlap. That per-cluster-per-day aggregation is done in
`scripts/01_download/`; `scripts/02_build_master_parquet/` only joins/concatenates the results
into the tables above.

**Variables processed:** T2M, TP, UTCI, AOD and PM2.5 are built for all 62 DHS countries in the
inventory below.

| Variable | Table | Unit | Date range | Source |
| --- | --- | --- | --- | --- |
| 2m temperature | `era5_t2m` | Kelvin (K) | 1980–2025 | [ERA5-Land timeseries (CDS)](https://cds.climate.copernicus.eu/datasets/reanalysis-era5-land-timeseries) |
| Total precipitation | `era5_tp` | metres/hour (m) | 1980–2025 | [ERA5-Land timeseries (CDS)](https://cds.climate.copernicus.eu/datasets/reanalysis-era5-land-timeseries) |
| AOD | `lghap_aod` | unitless (optical depth) | 2000–2024 | [LGHAP (Zenodo, `ecnu_lghap` community)](https://zenodo.org/communities/ecnu_lghap) |
| PM2.5 | `lghap_pm25` | µg/m³ | 2000–2021 | [LGHAP (Zenodo, `ecnu_lghap` community)](https://zenodo.org/communities/ecnu_lghap) |
| UTCI | `era5_utci` | Kelvin (K) | 1980–2025 | [Thermal comfort indices derived from ERA5 (CDS)](https://cds.climate.copernicus.eu/datasets/derived-utci-historical) |

**Temperature units:** T2M and UTCI are stored in Kelvin, as delivered by CDS. Subtract 273.15 to get °C
(e.g. `value - 273.15`). This carries through to the derived tables:
- `br_dob_t2m` / `br_mob_t2m`: `value` is in Kelvin (weekly/monthly mean of the daily stat).
- `t2m_climatology`: `threshold_k` is in Kelvin.
- `br_dob_t2m_bins` / `br_mob_t2m_bins`: `absolute` bin labels are in °C (values are converted
  before binning); `relative` bins compare Kelvin values against Kelvin thresholds.

Köppen-Geiger classification, ACLED, and UPCD are planned (see Aim above).

## DHS BR date-of-birth (DOB) coverage with GPS coordinates

Some DHS Birth History (BR) surveys record child date of birth (`b18`) and have GPS coordinates; those
surveys are written to `dhs_geolink_db/dhs_br_dob` in addition to the standard
`dhs_geolink_db/dhs_br` files (see `survey_ids_dob` in
[scripts/01_download/DHS_br.R](scripts/01_download/DHS_br.R)).

The country-level overview below is generated directly from [dob_overview_table.md](dob_overview_table.md) by [scripts/01_download/DHS_br.R](scripts/01_download/DHS_br.R).

<!-- dob_overview_table:start -->
| Country | Code | Surveys with DOB | Total surveys with GPS | Years with DOB |
| --- | --- | ---: | ---: | --- |
| Albania | AL | 1 | 2 | 2017 |
| Angola | AO | 2 | 3 | 2015, 2023 |
| Armenia | AM | 1 | 2 | 2016 |
| Bangladesh | BD | 2 | 7 | 2017, 2022 |
| Benin | BJ | 1 | 4 | 2017 |
| Burkina Faso | BF | 1 | 5 | 2021 |
| Burundi | BU | 1 | 2 | 2016 |
| Cambodia | KH | 1 | 5 | 2021 |
| Cameroon | CM | 1 | 4 | 2018 |
| Congo Democratic Republic | CD | 1 | 3 | 2023 |
| Cote d'Ivoire | CI | 1 | 4 | 2021 |
| Ethiopia | ET | 3 | 6 | 2016, 2019, 2024 |
| Gabon | GA | 1 | 2 | 2019 |
| Gambia | GM | 1 | 1 | 2019 |
| Ghana | GH | 1 | 6 | 2022 |
| Guinea | GN | 1 | 4 | 2018 |
| Haiti | HT | 1 | 4 | 2016 |
| India | IA | 1 | 2 | 2020 |
| Jordan | JO | 2 | 5 | 2017, 2023 |
| Kenya | KE | 1 | 4 | 2022 |
| Lesotho | LS | 1 | 4 | 2023 |
| Liberia | LB | 1 | 5 | 2019 |
| Madagascar | MD | 1 | 3 | 2021 |
| Malawi | MW | 2 | 5 | 2015, 2024 |
| Mali | ML | 2 | 6 | 2018, 2023 |
| Mauritania | MR | 1 | 1 | 2020 |
| Mozambique | MZ | 1 | 3 | 2022 |
| Nepal | NP | 2 | 5 | 2016, 2022 |
| Nigeria | NG | 2 | 7 | 2018, 2024 |
| Pakistan | PK | 1 | 2 | 2017 |
| Philippines | PH | 2 | 4 | 2017, 2022 |
| Rwanda | RW | 1 | 5 | 2019 |
| Senegal | SN | 4 | 13 | 2017, 2018, 2019, 2023 |
| Sierra Leone | SL | 1 | 3 | 2019 |
| South Africa | ZA | 1 | 1 | 2016 |
| Tajikistan | TJ | 2 | 3 | 2017, 2023 |
| Tanzania | TZ | 2 | 6 | 2015, 2022 |
| Timor-Leste | TL | 1 | 2 | 2016 |
| Uganda | UG | 1 | 5 | 2016 |
| Zambia | ZM | 2 | 4 | 2018, 2024 |
| Zimbabwe | ZW | 1 | 4 | 2015 |
<!-- dob_overview_table:end -->


## Birth exposure linkage by week (`br_dob_<variable>`)

For each variable, [scripts/03_extract_summarise/insert_br_dob_exposure.R](scripts/03_extract_summarise/insert_br_dob_exposure.R)
links births in `dhs_geolink_db/dhs_br_dob` (see DOB coverage above) to their cluster's weekly
exposure history, keeping only births whose full 364-day pre-birth window fits inside that
variable's exposure date coverage. The table below counts, per variable, how many clusters and
births made it into `dhs_geolink_db/br_dob_<variable>/` across all countries processed so far.

The table below is generated directly from [br_dob_exposure_overview_table.md](br_dob_exposure_overview_table.md) by [scripts/03_extract_summarise/insert_br_dob_exposure.R](scripts/03_extract_summarise/insert_br_dob_exposure.R). AOD has been deliberately not processed as deemed not relevant for the research.

<!-- br_dob_exposure_overview_table:start -->
| Variable | Countries processed | Clusters | Births |
| --- | ---: | ---: | ---: |
| PM25 | 41 | 64,986 | 2,775,487 |
| AOD | 0 | 0 | 0 |
| T2M | 41 | 64,265 | 3,515,804 |
| TP | 41 | 64,265 | 3,515,804 |
<!-- br_dob_exposure_overview_table:end -->

## Birth exposure linkage by month (`br_mob_<variable>`)

For each variable, [scripts/03_extract_summarise/insert_br_mob_exposure.R](scripts/03_extract_summarise/insert_br_mob_exposure.R)
links births in `dhs_geolink_db/dhs_br` (using `b3`, the Century Month Code of birth, which unlike
`b18` is populated for essentially every BR record) to their cluster's monthly exposure history,
keeping only births whose full 12-month pre-birth window fits inside that variable's exposure date
coverage. The table below counts, per variable, how many clusters and births made it into
`dhs_geolink_db/br_mob_<variable>/` across all countries processed so far.

The table below is generated directly from [br_mob_exposure_overview_table.md](br_mob_exposure_overview_table.md) by [scripts/03_extract_summarise/insert_br_mob_exposure.R](scripts/03_extract_summarise/insert_br_mob_exposure.R).

<!-- br_mob_exposure_overview_table:start -->
| Variable | Countries processed | Clusters | Births |
| --- | ---: | ---: | ---: |
| PM25 | 61 | 155,554 | 5,198,888 |
| AOD | 0 | 0 | 0 |
| T2M | 61 | 166,003 | 9,119,535 |
| TP | 61 | 166,003 | 9,119,535 |
<!-- br_mob_exposure_overview_table:end -->

## Binned temperature exposure linkage (`br_dob_t2m_bins`, `br_mob_t2m_bins`)

For T2M only, [scripts/03_extract_summarise/insert_br_dob_t2m_bins.R](scripts/03_extract_summarise/insert_br_dob_t2m_bins.R)
and [insert_br_mob_t2m_bins.R](scripts/03_extract_summarise/insert_br_mob_t2m_bins.R) are
companions to `insert_br_dob_exposure.R`/`insert_br_mob_exposure.R` above: instead of the mean of
the daily stat per period, they count how many days in each weekly/monthly window fall into a
temperature bin, per `stat` (mean/min/max). Two kinds of bin, distinguished by `bin_type`:

- `absolute`: fixed 5°C-wide cutoffs (`<0`, `0-5`, `5-10`, ..., `35-40`, `>=40`).
- `relative`: decile bins (`p0-10`, `p10-20`, ..., `p90-100`) defined by each cluster's own
  1980-2010 climatology (`t2m_climatology`, see
  [scripts/03_extract_summarise/README.md](scripts/03_extract_summarise/README.md)) — a day is
  judged against the local normal for that cluster/stat. 

  **Assumption:** the climatology thresholds are computed by pooling *all* days of
  the year across 1980-2010 -
  they are not stratified by month or day-of-year. 

Output is long format, one row per `(birth, period, stat, bin_type, bin)`, in
`dhs_geolink_db/br_dob_t2m_bins/` (`week` 1-52, matching `br_dob_t2m`) and
`dhs_geolink_db/br_mob_t2m_bins/` (`month` 1-12, matching `br_mob_t2m`), with an `n_days` count
column. `n_days` is densified to 0, so every `(birth, period, stat)` has a
complete set of bins to pivot on. Same eligibility rule as the mean-based tables: births whose full pre-birth window
doesn't fit inside `era5_t2m`'s date coverage are dropped entirely.

## DHS GPS survey inventory

This repo also keeps an inventory of DHS surveys that have GPS cluster data.

- In memory, the survey metadata is stored in `gps_datasets`.
- The same inventory is written to `gps_datasets_metadata.csv` during the DHS download step.
- The file is saved under `data/out/DHS/gps_datasets_metadata.csv`.

The country-level overview below is generated directly from [country_overview_table.md](country_overview_table.md) by [scripts/01_download/DHS.R](scripts/01_download/DHS.R).

<!-- country_overview_table:start -->
| Country | Code | Survey types | Available years | Surveys | Clusters |
| --- | --- | --- | --- | ---: | ---: |
| Albania | AL | DHS | 2008-09, 2017-18 | 2 | 1,165 |
| Angola | AO | DHS, MIS | 2006-07, 2011, 2015-16, 2023-24 | 4 | 1,600 |
| Armenia | AM | DHS | 2010, 2015-16 | 2 | 621 |
| Bangladesh | BD | DHS | 1999-00, 2004, 2007, 2011, 2014, 2017-18, 2022 | 7 | 3,606 |
| Benin | BJ | DHS | 1996, 2001, 2011-12, 2017-18 | 4 | 1,733 |
| Bolivia | BO | DHS | 2008 | 1 | 997 |
| Burkina Faso | BF | DHS, MIS | 1993, 1998-99, 2003, 2010, 2014, 2017-18, 2021 | 7 | 2,362 |
| Burundi | BU | DHS, MIS | 2010, 2012, 2016-17 | 3 | 1,128 |
| Cambodia | KH | DHS | 2000, 2005, 2010, 2014, 2021-22 | 5 | 2,942 |
| Cameroon | CM | DHS, MIS | 1991, 2004, 2011, 2018, 2022 | 5 | 2,063 |
| Central African Republic | CF | DHS | 1994-95 | 1 | 231 |
| Chad | TD | DHS | 2014-15 | 1 | 624 |
| Colombia | CO | DHS | 2010 | 1 | 4,868 |
| Comoros | KM | DHS | 2012 | 1 | 242 |
| Congo Democratic Republic | CD | DHS | 2007, 2013-14, 2023-24 | 3 | 1,563 |
| Cote d'Ivoire | CI | DHS | 1994, 1998-99, 2011-12, 2021 | 4 | 1,266 |
| Dominican Republic | DR | DHS, SPE | 2007, 2013 | 3 | 2,063 |
| Egypt | EG | DHS | 1992, 1995, 2000, 2003, 2005, 2008, 2014 | 7 | 7,769 |
| Eswatini | SZ | DHS | 2006-07 | 1 | 270 |
| Ethiopia | ET | DHS | 2000, 2005, 2011, 2016, 2019, 2024-25 | 6 | 3,358 |
| Gabon | GA | DHS | 2012, 2019-21 | 2 | 722 |
| Gambia | GM | DHS | 2019-20 | 1 | 280 |
| Ghana | GH | DHS, MIS, OTH | 1993, 1998, 2003, 2008, 2014, 2016, 2017, 2019, 2022 | 9 | 3,936 |
| Guatemala | GU | DHS | 2014-15 | 1 | 853 |
| Guinea | GN | DHS, MIS | 1999, 2005, 2012, 2018, 2021 | 5 | 1,454 |
| Guyana | GY | DHS | 2009 | 1 | 312 |
| Haiti | HT | DHS | 2000, 2005-06, 2012, 2016-17 | 4 | 1,535 |
| Honduras | HN | DHS | 2011-12 | 1 | 1,128 |
| India | IA | DHS | 2015-16, 2019-21 | 2 | 58,474 |
| Indonesia | ID | DHS | 2002-03 | 1 | 1,319 |
| Jordan | JO | DHS | 2002, 2007, 2012, 2017-18, 2023 | 5 | 4,166 |
| Kenya | KE | DHS, MIS | 2003, 2008-09, 2014, 2015, 2020, 2022 | 6 | 4,615 |
| Kyrgyz Republic | KY | DHS | 2012 | 1 | 314 |
| Lesotho | LS | DHS | 2004, 2009, 2014, 2023-24 | 4 | 1,575 |
| Liberia | LB | DHS, MIS | 1986, 2007, 2009, 2011, 2013, 2016, 2019-20, 2022 | 8 | 1,690 |
| Madagascar | MD | DHS, MIS | 1997, 2008-09, 2011, 2013, 2016, 2021 | 6 | 2,401 |
| Malawi | MW | DHS, MIS | 2000, 2004, 2010, 2012, 2014, 2015-16, 2017, 2024 | 8 | 3,978 |
| Mali | ML | DHS, MIS, OTH | 1995-96, 2001, 2006, 2010, 2012-13, 2015, 2018, 2021, 2023-24 | 9 | 2,751 |
| Mauritania | MR | DHS | 2019-21 | 1 | 1,198 |
| Moldova | MB | DHS | 2005 | 1 | 399 |
| Morocco | MA | DHS | 2003-04 | 1 | 480 |
| Mozambique | MZ | AIS, DHS, MIS | 2009, 2011, 2015, 2018, 2022-23 | 5 | 2,024 |
| Myanmar | MM | DHS | 2015-16 | 1 | 441 |
| Namibia | NM | DHS | 2000, 2006-07, 2013 | 3 | 1,301 |
| Nepal | NP | DHS | 2001, 2006, 2011, 2016, 2022 | 5 | 1,659 |
| Niger | NI | DHS, MIS | 1992, 1998, 2012, 2021 | 4 | 1,186 |
| Nigeria | NG | DHS, MIS | 1990, 2003, 2008, 2010, 2013, 2015, 2018, 2021, 2024 | 9 | 6,322 |
| Pakistan | PK | DHS | 2006-07, 2017-18 | 2 | 1,517 |
| Peru | PE | DHS | 2000, 2004-06, 2007-08, 2009 | 4 | 5,357 |
| Philippines | PH | DHS | 2003, 2008, 2017, 2022 | 4 | 4,066 |
| Rwanda | RW | DHS, MIS | 2005, 2007-08, 2010, 2014-15, 2019-20, 2023 | 6 | 2,356 |
| Senegal | SN | DHS, MIS | 1992-93, 1997, 2005, 2008-09, 2010-11, 2012-13, 2014, 2015, 2016, 2017, 2018, 2019, 2020-21, 2023 | 14 | 3,905 |
| Sierra Leone | SL | DHS, MIS | 2008, 2013, 2016, 2019 | 4 | 1,678 |
| South Africa | ZA | DHS | 2016 | 1 | 746 |
| Tajikistan | TJ | DHS | 2012, 2017, 2023 | 3 | 1,078 |
| Tanzania | TZ | AIS, DHS, MIS | 1999, 2003-04, 2007-08, 2010, 2011-12, 2015-16, 2017, 2022 | 8 | 3,687 |
| Timor-Leste | TL | DHS | 2009-10, 2016 | 2 | 909 |
| Togo | TG | DHS, MIS | 1988, 1998, 2013-14, 2017 | 4 | 941 |
| Uganda | UG | AIS, DHS, MIS | 2000-01, 2006, 2009, 2011, 2014-15, 2016, 2018-19, 2024-25 | 9 | 3,194 |
| Uzbekistan | UZ | OTH | 2002 | 1 | 218 |
| Zambia | ZM | DHS | 2007, 2013-14, 2018, 2024 | 4 | 2,118 |
| Zimbabwe | ZW | DHS | 1999, 2005-06, 2010-11, 2015 | 4 | 1,410 |
<!-- country_overview_table:end -->

Some GPS observations do not have a DHS cluster ID or geographic coordinates. Those cases are collected in  [gps_missing_cluster.csv.csv](data/out/DHS/gps_missing_cluster.csv) for follow-up.


Some GPS observations are falling outside of their country boundaries. Those cases are collected in [gps_out_of_bounds.gpkg](data/out/DHS/gps_out_of_bounds.gpkg) for follow-up.


For more information about the errors during the processing please refer to the logfile at [dhs_processing_log.txt](data/out/DHS/dhs_processing_log.txt).

