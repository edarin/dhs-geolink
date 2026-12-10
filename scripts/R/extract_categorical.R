#' Area fraction of each class of a categorical raster within polygons
#'
#' Generic extractor for categorical (class-coded) rasters such as Koppen-Geiger
#' or land cover, where averaging values is meaningless. For every polygon
#' (typically a buffered DHS cluster from [buffer_psu()]) it returns the share
#' of the polygon's *valid* (non-NA) area covered by each class, using exact
#' cell-polygon intersection areas from `exactextractr` (so partially covered
#' edge cells count proportionally, and cell area shrinking with latitude is
#' accounted for).
#'
#' NA cells (e.g. ocean in Koppen-Geiger) are excluded from the denominator,
#' so fractions sum to 1 over land; `valid_frac` reports how much of the
#' polygon that land covers. Polygons with no valid cell at all are kept as a
#' single row with `value = NA`, `frac = NA`, `valid_frac = 0`.
#'
#' @param r A single-layer `terra::SpatRaster` of integer class codes.
#' @param polys An `sf` polygon data frame.
#' @param id_cols Columns of `polys` identifying each polygon, carried to the
#'   output (e.g. `c("DHSID", "file_source")`).
#' @param chunk_size Polygons processed per `exact_extract()` call - bounds
#'   memory, since the raw cell table has one row per polygon x cell.
#' @return A data frame: `id_cols`, `value` (class code), `frac` (share of
#'   valid area in that class), `valid_frac` (share of the polygon's area with
#'   a non-NA value).
extract_class_fractions <- function(r, polys, id_cols, chunk_size = 5000L) {
  stopifnot(inherits(r, "SpatRaster"), terra::nlyr(r) == 1)
  stopifnot(all(id_cols %in% names(polys)))

  idx <- seq_len(nrow(polys))
  chunks <- split(idx, ceiling(idx / chunk_size))

  out <- lapply(chunks, function(i) {
    p <- polys[i, ]
    bb <- sf::st_bbox(p)
    rc <- terra::crop(
      r,
      terra::ext(bb[["xmin"]], bb[["xmax"]], bb[["ymin"]], bb[["ymax"]]) +
        0.05,
      snap = "out"
    )
    cells <- exactextractr::exact_extract(
      rc,
      p,
      coverage_area = TRUE,
      include_cols = id_cols,
      progress = FALSE
    )
    cells <- dplyr::bind_rows(cells)

    totals <- cells |>
      dplyr::summarise(
        buffer_area = sum(.data$coverage_area),
        valid_area = sum(.data$coverage_area[!is.na(.data$value)]),
        .by = dplyr::all_of(id_cols)
      )

    cells |>
      dplyr::filter(!is.na(.data$value)) |>
      dplyr::summarise(
        area = sum(.data$coverage_area),
        .by = dplyr::all_of(c(id_cols, "value"))
      ) |>
      dplyr::full_join(totals, by = id_cols) |>
      dplyr::mutate(
        value = as.integer(.data$value),
        frac = .data$area / .data$valid_area,
        valid_frac = .data$valid_area / .data$buffer_area
      ) |>
      dplyr::select(dplyr::all_of(id_cols), "value", "frac", "valid_frac")
  })

  dplyr::bind_rows(out)
}

#' Majority class per polygon from class fractions
#'
#' Collapses the long output of [extract_class_fractions()] to one row per
#' polygon. Ties for the majority are broken by the lowest class code, so the
#' result is deterministic.
#'
#' @param fractions Output of [extract_class_fractions()].
#' @param id_cols Same `id_cols` passed to [extract_class_fractions()].
#' @return A data frame: `id_cols`, `majority` (class code with the largest
#'   area share), `majority_frac` (that share), `n_classes` (distinct classes
#'   present), `valid_frac`.
summarise_class_fractions <- function(fractions, id_cols) {
  fractions |>
    dplyr::arrange(dplyr::desc(.data$frac), .data$value) |>
    dplyr::summarise(
      majority = dplyr::first(.data$value),
      majority_frac = dplyr::first(.data$frac),
      n_classes = sum(!is.na(.data$value)),
      valid_frac = dplyr::first(.data$valid_frac),
      .by = dplyr::all_of(id_cols)
    )
}

#' Raster value at point locations
#'
#' @param r A single-layer `terra::SpatRaster`.
#' @param lon,lat Numeric vectors of WGS84 coordinates.
#' @return A vector of raster values, one per point (NA off-raster or on NA
#'   cells).
extract_point_values <- function(r, lon, lat) {
  terra::extract(r, cbind(lon, lat))[, 1]
}

#' Value and distance of the nearest non-NA raster cell
#'
#' Fallback for locations where a raster has no value in or around them, e.g.
#' DHS clusters on small islands that a land mask treats as sea. For each
#' point, searches non-NA cells within `max_km` and returns the value of the
#' closest one (great-circle distance between the point and cell centres).
#'
#' @param r A single-layer `terra::SpatRaster`.
#' @param lon,lat Numeric vectors of WGS84 coordinates.
#' @param max_km Search radius in km; points with no valid cell within it get
#'   `value = NA`.
#' @return A data frame with one row per point: `value`, `dist_km`.
nearest_valid_value <- function(r, lon, lat, max_km = 100) {
  haversine_km <- function(lon1, lat1, lon2, lat2) {
    rad <- pi / 180
    a <- sin((lat2 - lat1) * rad / 2)^2 +
      cos(lat1 * rad) * cos(lat2 * rad) * sin((lon2 - lon1) * rad / 2)^2
    6371 * 2 * asin(sqrt(a))
  }
  out <- lapply(seq_along(lon), function(i) {
    dlat <- max_km / 111.32
    dlon <- max_km / (111.32 * max(cos(lat[i] * pi / 180), 0.01))
    w <- terra::crop(
      r,
      terra::ext(lon[i] - dlon, lon[i] + dlon, lat[i] - dlat, lat[i] + dlat),
      snap = "out"
    )
    v <- terra::values(w, mat = FALSE)
    idx <- which(!is.na(v))
    if (length(idx) == 0) {
      return(data.frame(value = NA, dist_km = NA_real_))
    }
    xy <- terra::xyFromCell(w, idx)
    dist <- haversine_km(lon[i], lat[i], xy[, 1], xy[, 2])
    j <- which.min(dist)
    if (dist[j] > max_km) {
      return(data.frame(value = NA, dist_km = NA_real_))
    }
    data.frame(value = v[idx[j]], dist_km = dist[j])
  })
  do.call(rbind, out)
}
