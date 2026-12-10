# DHS-GeoLink

Project name: **DHS-GeoLink**.\
R package identifier: **dhsgeolink**.

*Last updated 2026-12-10*

**Project page for data users: <https://edarin.github.io/dhs-geolink/>**. It gives an overview of the database, its coverage and how to access it.

Developed within SEXRATIO, an ERC Consolidator Grant project.

## Aim

Develop linkage between DHS clusters and ERA5, LGHAP (air pollutants), UTCI data, and Köppen-Geiger classification.

## Package structure

The repository holds two things:

- **The `dhsgeolink` R package** (`DESCRIPTION`, `R/`, `man/`, `tests/`, `inst/`): for data users. It downloads the data from Zenodo (`dhs_geolink_download()`) and queries it with DuckDB (`connect_dhs_geolink_db()`). Install with `remotes::install_github("edarin/dhs-geolink")`.
- **The pipeline** (`scripts/`): rebuilds the data from the sources. Its helpers are in `scripts/R/`; each script starts with `source(here::here("scripts/R/setup.R"))`, which attaches the packages in `requirements.R` and loads the package from this repo with `devtools::load_all()`.

## Data availability

The data come in three tiers: open cluster-level files on Zenodo, derived tables you compute yourself with the package, and birth-level tables available from the project on request. All of them hold DHS cluster identifiers but no coordinates and no survey responses. To link them to individuals or households you need DHS recode data, which The DHS Program releases to [registered users](https://dhsprogram.com/data/new-user-registration.cfm).

> **Status:** the Zenodo records are still being prepared and are not public yet. `dhs_geolink_download()` will work once they are published.

### 1. Open on Zenodo

The cluster-level tables are published openly under CC BY 4.0 in the [`dhs-geolink` Zenodo community](https://zenodo.org/communities/dhs-geolink), one record per table. Download them with `dhs_geolink_download()` and query them with `connect_dhs_geolink_db()`. `dhs_geolink_records()` lists the records.

| Record | Table | Contents |
|---|---|---|
| `psu_index` | `psu_index` | One row per cluster: `DHSID`, `SurveyId`, `file_source`, `DHSCLUST`. Always download it: you need it to join DHS recode data (`SurveyId` + `v001 = DHSCLUST`). |
| `era5_t2m` | `psu_era5_t2m` | Daily 2 m air temperature (mean/min/max), ERA5-Land, 1980–2025, Kelvin |
| `era5_tp` | `psu_era5_tp` | Daily total precipitation (mean/min/max of hourly values), ERA5-Land, 1980–2025, metres |
| `era5_utci` | `psu_era5_utci` | Daily Universal Thermal Climate Index (mean/min/max), 1980–2025, Kelvin |
| `lghap_pm25` | `psu_lghap_pm25` | Daily PM2.5, LGHAP, 2000–2021, µg/m³ |
| `lghap_aod` | `psu_lghap_aod` | Daily aerosol optical depth, LGHAP, 2000–2024 |
| `koppen_geiger` | `psu_koppenGeiger` | Köppen-Geiger class per cluster and 30-year period, 1901–2020, plus `koppenGeiger_metadata` (class names and colours) |

The time series records hold one parquet file per DHS country code (`<VAR>_<CC>.parquet`, 62 countries), so you can download only the countries you need (`countries = c("KE", "UG")`); the full set is about 135 GB. The Zenodo files match the warehouse tables described below, except that `value` is stored as 32-bit float and `date` as `DATE`, sorted by `DHSID`, `stat`, `date` (see [scripts/04_export/zenodo_export.R](scripts/04_export/zenodo_export.R)).

``` r
remotes::install_github("edarin/dhs-geolink")
library(dhsgeolink)

dhs_geolink_download(c("psu_index", "era5_t2m"),
                     dest = "~/data/dhs-geolink", countries = c("KE", "UG"))
con <- connect_dhs_geolink_db("~/data/dhs-geolink")
dplyr::tbl(con, "psu_era5_t2m")
```

### 2. Compute with the `dhsgeolink` package

These tables are not on Zenodo because you can derive them from the open files:

- **Cluster climatologies** (`psu_t2m_climatology`, `psu_utci_climatology`): each cluster's 1980–2010 decile thresholds, from the daily T2M and UTCI tables.
- **Birth-level exposure** (`br_mob_<var>`, `br_dob_<var>`) and **binned exposure** (`br_{dob,mob}_t2m_bins`, `br_{dob,mob}_utci_bins`): from the daily tables plus your own copy of the DHS birth recode (BR), linked to clusters through `psu_index`. Monthly windows use the month of birth (`b3`); weekly windows use the exact date of birth (`b18`), recorded only in recent surveys. The absolute bin cutoffs are exported as `bin_variables`.

Functions that compute these from a Zenodo download are being added to the package. They will run the same queries as the pipeline, so the results match the project's tables. Until then, the method is in [scripts/03_extract_summarise/](scripts/03_extract_summarise/) and described in the birth exposure sections below.

### 3. On request from the project

The birth-level tables built by the project (`br_mob_<var>`, `br_dob_<var>`, `br_{dob,mob}_t2m_bins`, `br_{dob,mob}_utci_bins`, with the week 0 / month 0 and eligibility rules described below) are derived from DHS birth-history microdata, so they are not released openly. Researchers who are registered with The DHS Program and authorised to use the recode and GPS datasets of the surveys they need can request them: [open an issue](https://github.com/edarin/dhs-geolink/issues) giving your DHS project title and the countries, variables and tables (weekly/monthly, mean/binned) you need.

### Not distributed

- `psu_metadata` (cluster coordinates, urban/rural, admin codes) and the grid-point maps: these contain DHS GPS coordinates, which only The DHS Program can distribute. Get the GPS datasets from DHS directly.
- `br_dhs`, `br_dhs_dob`: copies of DHS birth recode data.
- `survey_metadata`: the DHS GPS file listing, public through the DHS API and not needed to join (`psu_index` has `SurveyId` and `file_source`).
- `psu_koppenGeiger_frac` and the UTCI grid coverage diagnostics: internal checks.

## Workflow structure

Three script layers aligned to the workflow: download source data, build it into the `dhs_geolink_db` parquet warehouse, then extract/summarise from that warehouse.

``` text
dhs-geolink/
├── .env.example
├── scripts/
│   ├── 01_download/                  # see scripts/01_download/README.md
│   │   ├── DHS.R                     # DHS survey metadata + GPS clusters (run first)
│   │   ├── ECMWF.R                   # ERA5-Land temperature/precipitation, per grid point
│   │   ├── LGHAP.R                   # PM2.5/AOD, per country per month
│   │   └── KoppenGeiger.R            # Köppen-Geiger 1-km maps (figshare)
│   ├── 02_build_master_parquet/      # see scripts/02_build_master_parquet/README.md
│   │   ├── 01_write_dhs_parquet.R    # psu_metadata.parquet, survey_metadata.parquet
│   │   ├── 02_insert_era5.R          # joins ECMWF.R output -> psu_era5_t2m/, psu_era5_tp/
│   │   ├── 03_insert_lghap.R         # joins LGHAP.R output -> psu_lghap_pm25/, psu_lghap_aod/
│   │   └── 05_insert_koppen_geiger.R # classifies clusters -> psu_koppenGeiger/, psu_koppenGeiger_frac/
│   ├── 03_extract_summarise/         # see scripts/03_extract_summarise/README.md
│   │   └── example_query_db.R        # dbplyr query examples against dhs_geolink_db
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
│       ├── sort_parquet.R            # sort_parquet_by_bucket()
│       └── zenodo_upload.R           # draft Zenodo records from the export
├── R/                                # the dhsgeolink package
│   ├── connect.R                     # connect_dhs_geolink_db(), dhs_geolink_dir()
│   ├── download.R                    # dhs_geolink_download(), dhs_geolink_records()
│   └── bins.R                        # bin_variables (shared with the pipeline)
└── dhs_geolink_db/                   # output parquet warehouse, under DATA_OUT_FOLDER
    ├── psu_metadata.parquet
    ├── survey_metadata.parquet
    ├── psu_era5_t2m/, psu_era5_tp/           # one parquet per DHS country code
    ├── psu_lghap_pm25/, psu_lghap_aod/       # one parquet per DHS country code
    ├── psu_koppenGeiger/, psu_koppenGeiger_frac/  # one parquet per DHS country code
    └── koppenGeiger_metadata.parquet
```

### `.env` convention

- Set `DATA_IN_FOLDER` (raw downloads/staging) and `DATA_OUT_FOLDER` (parquet warehouse root), see `.env.example`. For researchers having access to NDPH network, set up `DATA_OUT_FOLDER` as `K:\SEXRATIO\data\out`, drive that you should have mounted first to your Windows session.
- `02_build_master_parquet/` writes one parquet per DHS country code under `DATA_OUT_FOLDER/dhs_geolink_db/<table>/<VAR>_<CC>.parquet`.
- `03_extract_summarise/` reads only from `DATA_OUT_FOLDER/dhs_geolink_db` via `connect_dhs_geolink_db()` (R/connect.R), which registers each table as a duckdb/dbplyr view.

## Database: `dhs_geolink_db`

`dhs_geolink_db` is a folder of parquet files. duckdb queries the files directly, and `connect_dhs_geolink_db()` (R/connect.R) registers each one as a SQL view so it can be queried with dbplyr (see [example_query_db.R](scripts/03_extract_summarise/example_query_db.R)). This section describes the project's full warehouse; only part of it is on Zenodo (see [Data availability](#data-availability)).

**Three kinds of tables:** - DHS metadata: `psu_metadata`: one row per DHS cluster (join key: `DHSID` + `SurveyId`). Has cluster coordinates, urban/rural classification, and admin codes. `survey_metadata`: one row per DHS survey (join key: `SurveyId`). - Cluster-level exposure tables (`psu_era5_t2m`, `psu_era5_tp`, `psu_era5_utci`, `psu_lghap_pm25`, `psu_lghap_aod`): long format, one row per cluster x day x stat (`mean`/`min`/`max`), joined to clusters on `DHSID`. Each is stored as one parquet file per DHS country code (e.g. `psu_era5_t2m/T2M_AL.parquet`). Alongside them sit the static/derived cluster tables `psu_koppenGeiger`, `psu_koppenGeiger_frac` (Köppen-Geiger class, see below) and `psu_t2m_climatology`, `psu_utci_climatology` (1980-2010 decile thresholds per cluster x stat). - Birth-level exposure tables, one row per birth (`SurveyId` + `caseid` + `bord`, plus `DHSID`) x pre-birth period x stat, stored as one parquet file per DHS country code: - `br_dob_<var>` (`pm25`, `t2m`, `tp`, `utci`): 52 weekly means before the exact date of birth (`b18`), plus week 0 (the birth week), for births in `br_dhs_dob` only. See [Birth exposure linkage by week](#birth-exposure-linkage-by-week-br_dob_variable). - `br_mob_<var>` (`pm25`, `t2m`, `tp`, `utci`): 12 monthly means before the month of birth (`b3`), plus month 0 (the birth month), for all births in `br_dhs`. See [Birth exposure linkage by month](#birth-exposure-linkage-by-month-br_mob_variable). - `br_{dob,mob}_t2m_bins`, `br_{dob,mob}_utci_bins`: number of days per week/month falling in each absolute or relative temperature bin. See [Binned temperature exposure linkage](#binned-temperature-exposure-linkage-br_dobmob_t2m_bins-br_dobmob_utci_bins).

## Cluster-level exposure tables (`psu_<variable>`)

**How a cluster's exposure value is computed:** every DHS cluster is buffered (2 km for urban, 10 km for rural, mirroring DHS's own displacement radius) and the raw raster/timeseries values that intersect the buffer are aggregated to a daily mean/min/max per cluster, weighted by area of overlap. That per-cluster-per-day aggregation is done in `scripts/01_download/`; `scripts/02_build_master_parquet/` only joins/concatenates the results into the tables above.

**Variables processed:** T2M, TP, UTCI, AOD and PM2.5, and Köppen-Geiger class are built for all 62 DHS countries in the inventory below.

| Variable | Table | Unit | Date range | Source |
|---------------|---------------|---------------|---------------|---------------|
| 2m temperature | `psu_era5_t2m` | Kelvin (K) | 1980–2025 | [ERA5-Land timeseries (CDS)](https://cds.climate.copernicus.eu/datasets/reanalysis-era5-land-timeseries) |
| Total precipitation | `psu_era5_tp` | metres/hour (m) | 1980–2025 | [ERA5-Land timeseries (CDS)](https://cds.climate.copernicus.eu/datasets/reanalysis-era5-land-timeseries) |
| AOD | `psu_lghap_aod` | unitless (optical depth) | 2000–2024 | [LGHAP (Zenodo, `ecnu_lghap` community)](https://zenodo.org/communities/ecnu_lghap) |
| PM2.5 | `psu_lghap_pm25` | µg/m³ | 2000–2021 | [LGHAP (Zenodo, `ecnu_lghap` community)](https://zenodo.org/communities/ecnu_lghap) |
| UTCI | `psu_era5_utci` | Kelvin (K) | 1980–2025 | [Thermal comfort indices derived from ERA5 (CDS)](https://cds.climate.copernicus.eu/datasets/derived-utci-historical) |
| Köppen-Geiger class | `psu_koppenGeiger`, `psu_koppenGeiger_frac` | class code 1–30 (see `koppenGeiger_metadata`) | 1901–2020, 30-year periods | [Beck et al. 2023 (figshare)](https://doi.org/10.6084/m9.figshare.21789074) |

**Temperature units:** T2M and UTCI are stored in Kelvin, as delivered by CDS. Subtract 273.15 to get °C (e.g. `value - 273.15`). This carries through to the derived tables: - `br_dob_t2m` / `br_mob_t2m` / `br_dob_utci` / `br_mob_utci`: `value` is in Kelvin (weekly/monthly mean of the daily stat). - `psu_t2m_climatology` / `psu_utci_climatology`: `threshold_k` is in Kelvin. - `br_{dob,mob}_t2m_bins` / `br_{dob,mob}_utci_bins`: `absolute` bin cutoffs are in °C (values are converted before binning); `relative` bins compare Kelvin values against Kelvin thresholds.

### Missing exposure values

#### ERA5

The CDS point timeseries are not complete, and missing values come up in two ways. Both are handled in [ECMWF.R](scripts/01_download/ECMWF.R) (check step) and [02_insert_era5.R](scripts/02_build_master_parquet/02_insert_era5.R).

**1. Grid points with no data at all (ERA5-Land T2M/TP).** ERA5-Land is a land-only product, so grid points that fall on sea or large lakes come back entirely blank. The check step flags them and they are removed from the cluster-to-gridpoint map. The remaining grid points' weights are rescaled to sum to 1: - 11,081 of 180,164 clusters lost some grid points but kept at least one. Their values come from the land part of the buffer only. - 2,436 clusters (141 surveys, 39 countries) lost all their grid points and are absent from every T2M/TP-derived table. These are mostly coastal or island clusters. 

**2. Blank hours within otherwise valid grid points (mainly UTCI).** Two causes were reported on the ECMWF forum ([Blank data point](https://forum.ecmwf.int/t/blank-data-point/15461)): - 1988-09-30 is blank for every grid point. The underlying global NetCDF is complete; the gap came from the CDS conversion to Zarr. - Short blank stretches (1-57 hours) where UTCI is outside its validity range. The UTCI polynomial is only fitted for 10 m wind of 0.5-17 m/s, and the CDS product leaves hours outside it blank. These hours line up with tropical cyclones (e.g. Madagascar, January-March) and also recur at some high-altitude points.

Each cluster-hour is the weighted mean over the grid points that have a value that hour, with weights rescaled to sum to 1, so a single blank grid point does not pull the cluster value towards 0 K. A day with no data at all is kept with `value = NULL`.

In the final tables, T2M and TP have no `NULL` values. UTCI has 542,292 `NULL` cluster-day-stat values (0.006%), about one per cluster. In most countries the only blank day is 1988-09-30; a few countries (e.g. PH, CO) also have a handful of cyclone-related days, each affecting a small group of clusters. 

#### LGHAP

- **472 of 180,164 clusters have no LGHAP cells with data in their buffer**, for both PM2.5 and AOD. 
- **PM2.5 only:** 13 of these clusters (Philippines) have a value on 1-2 days out of 8,036, and are otherwise empty. AOD has no such partial clusters.

In total, PM2.5 has 11.4M `NULL` values (0.26% of rows) and AOD 12.9M (0.26%), all in these clusters (mean, min and max are `NULL` on the same cluster-days).

#### Downstream

- **Birth linkage tables (`br_dob_*`, `br_mob_*`, `*_bins`).** These drop `NULL` days. A week or month's value is therefore the mean over the days that do have data (e.g. 6 days for the week containing 1988-09-30 for UTCI), and bin `n_days` counts can add up to fewer than 7 or than the month length. `SUM(n_days)` over the bins of a (birth, week/month, stat, `bin_type`) gives the number of days with data. In the current UTCI bins this affects 14,930 of 3.5M births in `br_dob_utci_bins` (at most 2 weeks, 1-2 days missing each) and 163,110 of 9.2M births in `br_mob_utci_bins`.
*Counts checked on 2026-12-03.*

### Köppen-Geiger climate classification

Static (non-daily) classification from the 1-km maps of [Beck et al. (2023), *Scientific Data* 10, 724](https://doi.org/10.1038/s41597-023-02549-6) ([figshare](https://doi.org/10.6084/m9.figshare.21789074)), for the four historical 30-year periods (`1901_1930`, `1931_1960`, `1961_1990`, `1991_2020` which are based on ground observations; modelled future SSP periods can be added via `scenarios` in the two scripts). Classes are categorical, so instead of mean/min/max each cluster buffer (2 km urban / 10 km rural) gets:

| Table | Grain | Key columns |
|------------------------|------------------------|------------------------|
| `psu_koppenGeiger` | cluster x period | `kg_point` (class at the DHS coordinate), `kg_majority` (class covering most of the buffer's land), `kg_majority_frac`, `kg_n_classes`, `kg_valid_frac` (land share of the buffer), plus `*_class` codes such as `"Aw"` |
| `psu_koppenGeiger_frac` | cluster x period x class | `kg_code`, `kg_class`, `kg_class_frac` (share of the buffer's land area in that class) |
| `koppenGeiger_metadata` | class | `kg_code` (1-30), `kg_class`, `kg_main` (A-E), `kg_main_name`, `kg_description`, `kg_colour` |

`kg_point` is NA for clusters whose coordinate falls on water (coastal clusters), while `kg_majority` is still defined from the buffer's land. Join on `DHSID` + `file_source`; pick the period matching your analysis (e.g. `1991_2020` for recent surveys).

**Imputation for clusters with no land in their buffer.** A few clusters sit on small islands or atolls that the 1-km land mask treats as sea, so their whole buffer is NA. Only for these, `kg_majority` is set to the class of the nearest land cell within 100 km, flagged by `kg_majority_source = "nearest_land"` (otherwise `"buffer"`) with the distance in `kg_nearest_land_km`; `kg_point`, `kg_majority_frac` and `psu_koppenGeiger_frac` stay empty for them. On coastal DHS clusters, the class at a given distance matches the origin's class \~94% of the time at 5 km, \~87% at 25 km, \~81% at 50 km and \~67% at 100 km (main group A-E: 99%, 98%, 96%, 91%), so filter on `kg_nearest_land_km` for a stricter rule. The list below is regenerated by [05_insert_koppen_geiger.R](scripts/02_build_master_parquet/05_insert_koppen_geiger.R):

<!-- koppenGeiger_imputation:start -->

*12 of 180164 clusters (0.007%) have no land in their buffer; 12 were imputed from the nearest land within 100 km, 0 have no land within that radius and stay NA.*

| Survey | Clusters | DHSID | Nearest land (km) |
|------------------|-------------------:|------------------|------------------|
| IA2020DHS | 7 | IA202000058701, IA202000058703, IA202000058708, IA202000058713, IA202000058715, IA202000058720, IA202000058736 | 31.5, 31.5, 31.5, 58.0, 31.5, 31.4, 31.6 |
| NG2008DHS | 1 | NG200800000773 | 10.5 |
| PH2008DHS | 4 | PH200800000244, PH200800000455, PH200800000456, PH200800000647 | 2.5, 2.6, 3.5, 3.4 |

<!-- koppenGeiger_imputation:end -->

## DHS BR date-of-birth (DOB) coverage with GPS coordinates (`br_dhs_dob`)

Some DHS Birth History (BR) surveys record child date of birth (`b18`) and have GPS coordinates; those surveys are written to `dhs_geolink_db/br_dhs_dob` in addition to the standard `dhs_geolink_db/br_dhs` files (see `survey_ids_dob` in [scripts/01_download/DHS_br.R](scripts/01_download/DHS_br.R)).

The country-level overview below is generated directly from [dob_overview_table.md](dob_overview_table.md) by [scripts/01_download/DHS_br.R](scripts/01_download/DHS_br.R).

<!-- dob_overview_table:start -->

| Country | Code | Surveys with DOB | Total surveys with GPS | Years with DOB |
|---------------|---------------|--------------:|--------------:|---------------|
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

## Birth exposure linkage by week (`br_dob_<variable>`) {#birth-exposure-linkage-by-week-br_dob_variable}

For each variable, [scripts/03_extract_summarise/insert_br_dob_exposure.R](scripts/03_extract_summarise/insert_br_dob_exposure.R) links births in `dhs_geolink_db/br_dhs_dob` (see DOB coverage above) to their cluster's weekly exposure history, keeping only births whose full 364-day pre-birth window fits inside that variable's exposure date coverage. The table below counts, per variable, how many clusters and births made it into `dhs_geolink_db/br_dob_<variable>/` across all countries processed so far.

**Weeks:** `week` 0-52. Week 0 = the day of birth (`b18`) and the 6 days after it. Weeks 1-52 count back from the date of birth: week 1 = the 7 days just before birth, week 52 = days 358-364 before. `value` is the mean of the daily `stat` over the week.

**Week 0 is complete or absent.** It is kept only when the exposure data covers all 7 of its days; otherwise that birth has no week-0 rows (typically births in the last week of coverage). Week 0 does not change which births are included. Filter `week >= 1` to get the pre-birth window only, i.e. the table as it was before week 0 was added.

The table below is generated directly from [br_dob_exposure_overview_table.md](br_dob_exposure_overview_table.md) by [scripts/03_extract_summarise/insert_br_dob_exposure.R](scripts/03_extract_summarise/insert_br_dob_exposure.R). AOD has been deliberately not processed as deemed not relevant for the research.

<!-- br_dob_exposure_overview_table:start -->
| Variable | Countries | Clusters | Births |
| --- | ---: | ---: | ---: |
| PM25 | 41 | 64,924 | 2,773,884 |
| AOD | 0 | 0 | 0 |
| T2M | 41 | 64,265 | 3,515,804 |
| TP | 41 | 64,265 | 3,515,804 |
| UTCI | 41 | 64,994 | 3,545,068 |
<!-- br_dob_exposure_overview_table:end -->

## Birth exposure linkage by month (`br_mob_<variable>`) {#birth-exposure-linkage-by-month-br_mob_variable}

For each variable, [scripts/03_extract_summarise/insert_br_mob_exposure.R](scripts/03_extract_summarise/insert_br_mob_exposure.R) links births in `dhs_geolink_db/br_dhs` (using `b3`, the Century Month Code of birth, which unlike `b18` is populated for essentially every BR record) to their cluster's monthly exposure history, keeping only births whose full 12-month pre-birth window fits inside that variable's exposure date coverage. The table below counts, per variable, how many clusters and births made it into `dhs_geolink_db/br_mob_<variable>/` across all countries processed so far.

**Months:** `month` 0-12. Month 0 = the birth month (`b3`). Months 1-12 count back from it: month 1 = the calendar month before the birth month, month 12 = twelve months before. `value` is the mean of the daily `stat` over the calendar month.

**Month 0 is complete or absent.** It is kept only when the exposure data covers every day of the birth month; otherwise that birth has no month-0 rows (typically births in the last month of coverage). Month 0 does not change which births are included. Filter `month >= 1` to get the pre-birth window only, i.e. the table as it was before month 0 was added.

The table below is generated directly from [br_mob_exposure_overview_table.md](br_mob_exposure_overview_table.md) by [scripts/03_extract_summarise/insert_br_mob_exposure.R](scripts/03_extract_summarise/insert_br_mob_exposure.R).

<!-- br_mob_exposure_overview_table:start -->
| Variable | Countries | Clusters | Births |
| --- | ---: | ---: | ---: |
| PM25 | 59 | 155,093 | 5,188,812 |
| AOD | 0 | 0 | 0 |
| T2M | 61 | 166,003 | 9,119,535 |
| TP | 61 | 166,003 | 9,119,535 |
| UTCI | 61 | 168,248 | 9,204,821 |
<!-- br_mob_exposure_overview_table:end -->

**Empty country files in `br_mob_pm25`.** Two country files exist but have no rows, so PM25 has data for only 59 countries (the table counts only countries with non-missing exposure values):

- **Central African Republic (CF):** its only GPS survey is from 1994-95, and PM2.5 coverage starts in 2000. No birth has a full 12-month pre-birth window inside the coverage, so all 16,936 births are dropped as not eligible.
- **Comoros (KM):** the source PM2.5 data is entirely `NULL` (see [LGHAP](#lghap)). All 6,696 eligible births have no exposure rows, so all are dropped.


## Binned temperature exposure linkage (`br_{dob,mob}_t2m_bins`, `br_{dob,mob}_utci_bins`) {#binned-temperature-exposure-linkage-br_dobmob_t2m_bins-br_dobmob_utci_bins}

For T2M and UTCI, [scripts/03_extract_summarise/insert_br_dob_bins.R](scripts/03_extract_summarise/insert_br_dob_bins.R) and [insert_br_mob_bins.R](scripts/03_extract_summarise/insert_br_mob_bins.R) are companions to `insert_br_dob_exposure.R`/`insert_br_mob_exposure.R` above: instead of the mean of the daily stat per period, they count how many days in each weekly/monthly window fall into a temperature bin, per `stat` (mean/min/max). They run for one variable per call - T2M by default, or `Rscript insert_br_dob_bins.R utci` (run `04_insert_climatology.R utci` first). Per-variable settings (source table, absolute cutoffs, labels) live in [R/bin_config.R](R/bin_config.R). Two kinds of bin, distinguished by `bin_type`:

- `absolute`: fixed cutoffs in °C, lower-inclusive (a value on an edge goes to the bin above).

  - T2M: 5°C-wide (`<0`, `0-5`, `5-10`, ..., `35-40`, `>=40`).
  - UTCI: the thermal-stress categories - `extreme_cold` (\< -40), `very_strong_cold` (-40 to -27), `strong_cold` (-27 to -13), `moderate_cold` (-13 to 0), `slight_cold` (0 to 9), `no_thermal_stress` (9 to 26), `moderate_heat` (26 to 32), `strong_heat` (32 to 38), `very_strong_heat` (38 to 46), `extreme_heat` (\> 46).

- `relative`: decile bins (`p0-10`, `p10-20`, ..., `p90-100`) defined by each cluster's own 1980-2010 climatology (`psu_t2m_climatology` / `psu_utci_climatology`, see [scripts/03_extract_summarise/README.md](scripts/03_extract_summarise/README.md)) — a day is judged against the local normal for that cluster/stat.

  **Assumption:** the climatology thresholds are computed by pooling *all* days of the year across 1980-2010 - they are not stratified by month or day-of-year.

Output is long format, one row per `(birth, period, stat, bin_type, bin)`, in `dhs_geolink_db/br_dob_<var>_bins/` (`week` 0-52, matching `br_dob_<var>`) and `dhs_geolink_db/br_mob_<var>_bins/` (`month` 0-12, matching `br_mob_<var>`), with an `n_days` count column. `n_days` is densified to 0, so every `(birth, period, stat)` has a complete set of bins to pivot on. Same eligibility rule as the mean-based tables: births whose full pre-birth window doesn't fit inside the source table's (`psu_era5_t2m` / `psu_era5_utci`) date coverage are dropped entirely. Week 0 / month 0 follow the same complete-or-absent rule, and `week >= 1` / `month >= 1` gives the pre-birth window only.

## DHS GPS survey inventory

This repo also keeps an inventory of DHS surveys that have GPS cluster data.

- In memory, the survey metadata is stored in `gps_datasets`.
- The same inventory is written to `gps_datasets_metadata.csv` during the DHS download step.
- The file is saved under `data/out/DHS/gps_datasets_metadata.csv`.

The country-level overview below is generated directly from [country_overview_table.md](country_overview_table.md) by [scripts/01_download/DHS.R](scripts/01_download/DHS.R).

<!-- country_overview_table:start -->

| Country | Code | Survey types | Available years | Surveys | Clusters |
|------------|------------|------------|------------|-----------:|-----------:|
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

Some GPS observations do not have a DHS cluster ID or geographic coordinates. Those cases are collected in [gps_missing_cluster.csv.csv](data/out/DHS/gps_missing_cluster.csv) for follow-up.

Some GPS observations are falling outside of their country boundaries. Those cases are collected in [gps_out_of_bounds.gpkg](data/out/DHS/gps_out_of_bounds.gpkg) for follow-up.

For more information about the errors during the processing please refer to the logfile at [dhs_processing_log.txt](data/out/DHS/dhs_processing_log.txt).
