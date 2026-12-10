#' Daily master template functions for buffering PSUs and extracting NetCDF values.

#' Create buffers around PSU points based on specified distance in meters.
#' @param pts An sf data frame containing point geometries for PSUs.
#' @param dist_m The distance in meters for the buffer (e.g., 2000 for 2 km).
#' @return An sf data frame with buffered geometries.
#' This function takes an sf data frame with point geometries, transforms it to a projected coordinate system (EPSG:3857) for accurate distance buffering, applies the specified buffer distance, and then transforms the geometries back to the original geographic coordinate system (EPSG:4326). The resulting sf data frame contains the buffered geometries that can be used for spatial analysis.
#' Example usage:
#' buffered_pts <- make_buffers(pts = dhs_country, dist_m = 2000)
#' This will return an sf data frame with geometries buffered by 2 km around the original points in `dhs_country`.
make_buffers <- function(pts, dist_m) {
  pts |>
    st_as_sf(coords = c("LONGNUM", "LATNUM"), crs = 4326) |>
    st_transform(3857) |>
    st_buffer(dist = dist_m) |>
    st_transform(4326)
}

#' Buffer PSUs based on urban/rural classification and print summary.
#' Urban PSUs get a 2 km buffer, rural PSUs get a 10 km buffer.
#' @param psu An sf data frame containing PSU points with an "URBAN_RURA" column.
#' @param country The name of the country (for summary printing).
#' @return An sf data frame with buffered geometries.
#' This function also prints a summary of the number of urban and rural PSUs and their respective buffer distances.
#' Example usage:
#' buffered_psu <- buffer_psu(dhs_country, country)
#' This will return an sf data frame with buffered geometries and print a summary like:
#' "CountryX: 150 urban (2 km) | 200 rural (10 km)"
#' Note: The function assumes that the input `psu` data frame has a column named "URBAN_RURA" with values "U" for urban and "R" for rural. It also assumes that the `psu` data frame contains columns for longitude and latitude named "LONGNUM" and "LATNUM", respectively.
buffer_psu <- function(psu, country = country) {
  message(
    "  ",
    country,
    ": ",
    sum(psu$URBAN_RURA == "U"),
    " urban (2 km) | ",
    sum(psu$URBAN_RURA == "R"),
    " rural (10 km)"
  )
  # 2 km buffers for urban, 10 km for rural
  buf_urban <- if (any(psu$URBAN_RURA == "U")) {
    make_buffers(filter(psu, URBAN_RURA == "U"), dist_m = 2000)
  } else {
    NULL
  }

  buf_rural <- if (any(psu$URBAN_RURA == "R")) {
    make_buffers(filter(psu, URBAN_RURA == "R"), dist_m = 10000)
  } else {
    NULL
  }

  return(bind_rows(buf_urban, buf_rural))
}

#' Extract values from a single NetCDF file for PSUs, returning a long-format data frame.
#' @param nc_file Path to the NetCDF file.
#' @param psu An sf data frame containing buffered PSU geometries and a "DHSID" column.
#' @param date The date corresponding to the NetCDF file (optional, for metadata).
#' @return A data frame with columns: country, DHSID, file_source, date, variable, stat, value.
#' This function reads the specified NetCDF file, crops it to the bounding box of the PSUs, and uses exact extraction to calculate the mean, min, and max values for each PSU. The results are returned in a long format with one row per PSU per statistic.
#' Example usage:
#' extracted_data <- extract_day(nc_file = "path/to/file.nc", psu = buffered_psu, date = as.Date("2024-01-01"))
#' This will return a data frame with columns for country, DHSID, file source, date, variable, statistic (mean/min/max), and the extracted value.
#' Note: The function assumes that the input `psu` data frame has a column named "DHSID" for identifying PSUs and that the NetCDF file contains a single variable of interest. The `file_source` column is expected to be present in the `psu` data frame for metadata purposes.
extract_day <- function(nc_file, psu, date = NA) {
  bbox <- ext(psu) + 0.5 # add small buffer to ensure coverage

  r <- crop(
    if (inherits(nc_file, "SpatRaster")) {
      nc_file
    } else {
      terra::rast(nc_file, drivers = "NETCDF", guessCRS = TRUE)
    },
    bbox
  )
  vals <- exactextractr::exact_extract(
    r,
    psu,
    fun = c("mean", "min", "max"),
    weights = "area",
    append_cols = c("DHSID", 'file_source'),
    progress = FALSE
  )
  vals <- vals |>
    pivot_longer(
      cols = c("mean", "min", "max"),
      names_to = "stat",
      values_to = "value"
    ) |>
    # exact_extract() returns NaN (not NA) for the mean of a buffer with no
    # valid cells, while min/max come back NA. Store all three as NA so a
    # no-data cluster-day is NULL in parquet, like every other missing value.
    mutate(value = if_else(is.nan(value), NA_real_, value), date = date)
  return(vals)
}
