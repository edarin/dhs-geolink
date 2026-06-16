#' Build a cluster-to-ERA5-grid-point mapping
#'
#' @param clusters Data frame with columns DHSID, file_source, LATNUM, LONGNUM,
#'   and buffer_m (buffer radius in metres, e.g. 2000 for urban, 10000 for rural).
#' @return Tibble with columns file_source, DHSID, pt_id, lat_snap, lon_snap, weight.
build_cluster_grid_map <- function(clusters) {
  # Build all buffer polygons at once (vectorised st_buffer, no per-cluster loop)
  buffer_polys <- st_as_sf(
    clusters,
    coords = c("LONGNUM", "LATNUM"),
    crs = 4326
  ) |>
    st_transform(3857) |>
    st_buffer(clusters$buffer_m) |>
    st_transform(4326)

  # ERA5-Land raster template aligned to the 0.1-degree grid.
  # Cell boundaries are offset by 0.05° so cell *centres* land on ERA5 grid points.
  lon_min <- floor(min(clusters$LONGNUM) / 0.1) * 0.1 - 0.2
  lon_max <- ceiling(max(clusters$LONGNUM) / 0.1) * 0.1 + 0.2
  lat_min <- floor(min(clusters$LATNUM) / 0.1) * 0.1 - 0.2
  lat_max <- ceiling(max(clusters$LATNUM) / 0.1) * 0.1 + 0.2

  era5_template <- rast(
    xmin = lon_min - 0.05,
    xmax = lon_max + 0.05,
    ymin = lat_min - 0.05,
    ymax = lat_max + 0.05,
    resolution = 0.1,
    crs = "EPSG:4326"
  )
  values(era5_template) <- 1

  # exact_extract processes all clusters at once in C++ — no per-cluster R loop.
  # coverage_fraction is intersection_area(buffer, cell) / cell_area; normalising
  # per cluster gives weights equivalent to the original area-weighted approach
  # (cells within a 10 km buffer span <0.2° lat, so area variation is <0.3%).
  extracted <- exact_extract(
    era5_template,
    buffer_polys,
    include_xy = TRUE,
    progress = TRUE,
    include_cols = c("DHSID", "file_source")
  )

  cluster_grid_map <- bind_rows(extracted) |>
    filter(coverage_fraction > 0) |>
    mutate(
      lat_snap = round(y / 0.1) * 0.1,
      lon_snap = round(x / 0.1) * 0.1,
    ) |>
    group_by(file_source, DHSID) |>
    mutate(
      weight = coverage_fraction / sum(coverage_fraction),
      pt_id = paste0(DHSID, "_", row_number())
    ) |>
    ungroup() |>
    select(file_source, DHSID, pt_id, lat_snap, lon_snap, weight)

  message(sprintf(
    "%d clusters -> %d ERA5-Land grid points (avg %.1f points/cluster).",
    nrow(clusters),
    nrow(cluster_grid_map),
    nrow(cluster_grid_map) / nrow(clusters)
  ))

  cluster_grid_map
}

#' Encode lat/lon as an ERA5 filename, replacing "-" with "m" for negatives
#' (e.g. lat=-5.0, lon=12.3 -> "era5_m5.0_12.3.csv")
lat_lon_to_name <- function(lat, lon) {
  fmt <- function(x) gsub("-", "m", sprintf("%.1f", x))
  paste0("era5_", fmt(lat), "_", fmt(lon), ".csv")
}

#' Drop requests whose target file is already on disk
#'
#' Used to re-check a chunk's request list against `output_dir` before each
#' retry attempt, so a retry after a partial failure only re-submits the
#' grid points that are genuinely still missing instead of re-requesting the
#' whole chunk (including ones that already downloaded successfully earlier
#' in the same chunk).
#'
#' @param request_list List of ecmwfr request objects, each with a `target`
#'   field (the intended .csv filename).
#' @param output_dir Directory containing downloaded `era5_*.zip` files.
#' @return Subset of `request_list` whose target is not yet on disk.
filter_remaining_requests <- function(request_list, output_dir) {
  if (length(request_list) == 0) {
    return(request_list)
  }
  existing <- list.files(output_dir, pattern = "^era5_.*\\.zip$")
  existing_csv <- sub("\\.zip$", ".csv", existing)
  targets <- vapply(request_list, function(r) r$target, character(1))
  request_list[!(targets %in% existing_csv)]
}
