# dhs_geolink

Project name: **dhs_geolink**.  
R package identifier: **dhsgeolink**.

## Aim

Develop linkage between DHS clusters and ACLED, UPCD, ERA5, LGHAP (air pollutants), and UTCI data.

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
