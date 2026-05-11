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
