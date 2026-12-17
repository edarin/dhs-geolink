#' Build a cluster-to-grid-point mapping for a CDS timeseries dataset
#'
#' @param clusters Data frame with columns DHSID, file_source, LATNUM, LONGNUM,
#'   and buffer_m (buffer radius in metres, e.g. 2000 for urban, 10000 for rural).
#' @param grid_resolution Grid spacing in degrees (0.1 for ERA5-Land, 0.25 for
#'   the UTCI timeseries dataset).
#' @return Tibble with columns file_source, DHSID, pt_id, lat_snap, lon_snap, weight.
build_cluster_grid_map <- function(clusters, grid_resolution = 0.1) {
  # Build all buffer polygons at once (vectorised st_buffer, no per-cluster loop)
  buffer_polys <- st_as_sf(
    clusters,
    coords = c("LONGNUM", "LATNUM"),
    crs = 4326
  ) |>
    st_transform(3857) |>
    st_buffer(clusters$buffer_m) |>
    st_transform(4326)

  # Raster template aligned to the target grid. Cell boundaries are offset by
  # half a cell so cell *centres* land on the dataset's native grid points.
  margin <- 2 * grid_resolution
  half <- grid_resolution / 2
  lon_min <- floor(min(clusters$LONGNUM) / grid_resolution) *
    grid_resolution -
    margin
  lon_max <- ceiling(max(clusters$LONGNUM) / grid_resolution) *
    grid_resolution +
    margin
  lat_min <- floor(min(clusters$LATNUM) / grid_resolution) *
    grid_resolution -
    margin
  lat_max <- ceiling(max(clusters$LATNUM) / grid_resolution) *
    grid_resolution +
    margin

  grid_template <- rast(
    xmin = lon_min - half,
    xmax = lon_max + half,
    ymin = lat_min - half,
    ymax = lat_max + half,
    resolution = grid_resolution,
    crs = "EPSG:4326"
  )
  values(grid_template) <- 1

  # exact_extract processes all clusters at once in C++ — no per-cluster R loop.
  # coverage_fraction is intersection_area(buffer, cell) / cell_area; normalising
  # per cluster gives weights equivalent to the original area-weighted approach
  # (cells within a 10 km buffer span <0.2° lat, so area variation is <0.3%).
  extracted <- exact_extract(
    grid_template,
    buffer_polys,
    include_xy = TRUE,
    progress = TRUE,
    include_cols = c("DHSID", "file_source")
  )

  cluster_grid_map <- bind_rows(extracted) |>
    filter(coverage_fraction > 0) |>
    mutate(
      lat_snap = round(y / grid_resolution) * grid_resolution,
      lon_snap = round(x / grid_resolution) * grid_resolution,
    ) |>
    group_by(file_source, DHSID) |>
    mutate(
      weight = coverage_fraction / sum(coverage_fraction),
      pt_id = paste0(DHSID, "_", row_number())
    ) |>
    ungroup() |>
    select(file_source, DHSID, pt_id, lat_snap, lon_snap, weight)

  message(sprintf(
    "%d clusters -> %d grid points at %.2f° resolution (avg %.1f points/cluster).",
    nrow(clusters),
    nrow(cluster_grid_map),
    grid_resolution,
    nrow(cluster_grid_map) / nrow(clusters)
  ))

  cluster_grid_map
}

#' Encode lat/lon as a CDS timeseries filename, replacing "-" with "m" for
#' negatives (e.g. lat=-5.0, lon=12.3, prefix="era5" -> "era5_m5.0_12.3.csv")
#'
#' @param digits Decimal places to format lat/lon to. Use enough to keep grid
#'   points distinct: 1 is fine for a 0.1° grid, use 2 for a 0.25° grid.
#' @param year NA (default) for the base file (date_start to base_date_end in
#'   scope.yml), or a year for a file holding that calendar year only
#'   ("era5_m5.0_12.3_2026.csv").
lat_lon_to_name <- function(lat, lon, prefix = "era5", digits = 1, year = NA) {
  fmt <- function(x) gsub("-", "m", sprintf(paste0("%.", digits, "f"), x))
  suffix <- ifelse(is.na(year), "", paste0("_", year))
  paste0(prefix, "_", fmt(lat), "_", fmt(lon), suffix, ".csv")
}

#' Grid point files needed to cover a date range
#'
#' Each grid point has a base file (date_start to base_date_end) and one file
#' per later calendar year.
#'
#' @return A tibble with `year` (NA = base file), `from`, `to`.
point_chunks <- function(date_from, date_to, date_start, base_date_end) {
  date_from <- as.Date(date_from)
  date_to <- as.Date(date_to)
  out <- tibble::tibble(
    year = integer(),
    from = as.Date(character()),
    to = as.Date(character())
  )
  if (date_from <= base_date_end) {
    out <- tibble::add_row(
      out,
      year = NA_integer_, from = as.Date(date_start), to = as.Date(base_date_end)
    )
  }
  if (date_to > base_date_end) {
    years <- seq(
      as.integer(format(max(date_from, base_date_end + 1), "%Y")),
      as.integer(format(date_to, "%Y"))
    )
    out <- tibble::add_row(
      out,
      year = years,
      from = as.Date(sprintf("%d-01-01", years)),
      to = as.Date(sprintf("%d-12-31", years))
    )
  }
  out
}

#' Dates held by a grid point file, from its name
#'
#' @param stem File name without extension, e.g. "era5_m5.0_12.3" or
#'   "era5_m5.0_12.3_2026".
#' @return A list with `from` and `to` (Dates), vectorised over `stem`.
point_file_dates <- function(stem, date_start, base_date_end) {
  year <- suppressWarnings(as.integer(sub("^.*_([0-9]{4})$", "\\1", stem)))
  year[!grepl("_[0-9]{4}$", stem)] <- NA
  list(
    from = as.Date(ifelse(is.na(year), format(as.Date(date_start)), sprintf("%d-01-01", year))),
    to = as.Date(ifelse(is.na(year), format(as.Date(base_date_end)), sprintf("%d-12-31", year)))
  )
}

#' Hourly rows expected in a grid point file
expected_point_rows <- function(from, to) {
  as.integer(as.Date(to) - as.Date(from) + 1L) * 24L
}

#' Write a parquet file through a temporary name
write_parquet_atomic <- function(df, path) {
  tmp <- paste0(path, ".tmp")
  arrow::write_parquet(df, tmp)
  if (!file.rename(tmp, path)) {
    stop("Could not replace ", path, call. = FALSE)
  }
  invisible(path)
}

#' Extract one downloaded CDS timeseries file and write a long-format parquet.
#'
#' CDS bundles results into a zip only when a request produces more than one
#' output file (e.g. ERA5-Land's two variables -> one CSV each). A
#' single-variable request (e.g. UTCI) gets its CSV back directly, with no
#' zip wrapper. `raw_ext` selects which case this file is: "zip" unzips and
#' merges the per-variable CSVs on (valid_time, latitude, longitude); "csv"
#' reads the file as-is. Writes a per-file log to log_dir/processed/ or
#' log_dir/failed/.
#'
#' @param raw_path      Path to a downloaded `<prefix>_*.<raw_ext>` file.
#' @param raw_ext       "zip" or "csv" — the format CDS actually returned.
#' @param extract_dir   Directory to unzip CSVs into (only used when raw_ext == "zip").
#' @param parquet_points_dir     Directory to write the output parquet into.
#' @param log_dir       Base log directory; sub-folders processed/ and failed/ are created as needed.
#' @param overwrite     If FALSE (default), skip if the parquet already exists.
#' @param expected_rows Expected number of rows; mismatch is logged as failed.
process_gridpoint_file <- function(
  raw_path,
  raw_ext = "zip",
  extract_dir,
  parquet_points_dir,
  log_dir,
  overwrite = FALSE,
  expected_rows = NULL
) {
  stem <- sub(paste0("\\.", raw_ext, "$"), "", basename(raw_path))
  out_path <- file.path(parquet_points_dir, paste0(stem, ".parquet"))
  if (is.function(expected_rows)) {
    expected_rows <- expected_rows(stem)
  }
  raw_name <- basename(raw_path)
  extract_dir <- file.path(extract_dir, stem)

  lines <- character(0)
  n_rows <- 0L
  status <- "failed"

  step <- function(...) {
    lines <<- c(lines, sprintf("[%s] %s", raw_name, sprintf(...)))
  }

  write_log <- function() {
    sub_dir <- file.path(
      log_dir,
      if (status == "processed") "processed" else "failed"
    )
    dir.create(sub_dir, showWarnings = FALSE, recursive = TRUE)
    log_path <- file.path(sub_dir, paste0(stem, ".log"))
    header <- paste0(
      "raw: ",
      raw_name,
      "\n",
      "expected_rows: ",
      if (is.null(expected_rows)) "NA" else expected_rows,
      "\n",
      "actual_rows: ",
      n_rows,
      "\n",
      "status: ",
      status,
      "\n",
      "timestamp: ",
      format(Sys.time(), "%Y-%m-%d %H:%M:%S"),
      "\n",
      "---"
    )
    writeLines(c(header, lines), log_path)
  }

  tryCatch(
    {
      if (!overwrite && file.exists(out_path)) {
        status <- "processed"
        step("already processed — skipping")
        write_log()
        return(invisible(NULL))
      }

      if (raw_ext == "zip") {
        unzip(raw_path, exdir = extract_dir, overwrite = FALSE)
        step("extracted CSVs")

        csv_files <- unzip(raw_path, list = TRUE)$Name
        csv_paths <- file.path(extract_dir, csv_files)
        dfs <- lapply(csv_paths, read.csv)
        merged <- Reduce(
          function(a, b) {
            merge(a, b, by = c("valid_time", "latitude", "longitude"))
          },
          dfs
        )
      } else {
        merged <- read.csv(raw_path)
        step("read CSV directly (not zipped)")
      }
      n_rows <- nrow(merged)

      if (!is.null(expected_rows) && n_rows != expected_rows) {
        step(
          "WARNING row count mismatch: expected %d but got %d",
          expected_rows,
          n_rows
        )
        write_log()
        return(invisible(NULL))
      }
      step("row check passed: %d rows", n_rows)

      value_cols <- setdiff(
        names(merged),
        c("valid_time", "latitude", "longitude")
      )

      dir.create(parquet_points_dir, showWarnings = FALSE, recursive = TRUE)
      write_parquet(
        merged[, c("valid_time", value_cols)],
        out_path,
        compression = "zstd"
      )
      step("parquet written: %s", basename(out_path))

      if (raw_ext == "zip") {
        unlink(extract_dir, recursive = TRUE)
      }
      file.remove(raw_path)
      step("deleted raw file%s", if (raw_ext == "zip") " and extracted csvs" else "")

      status <- "processed"
      step("processed — %d rows written", n_rows)
      write_log()
      invisible(out_path)
    },
    error = function(e) {
      step("ERROR: %s", conditionMessage(e))
      write_log()
      invisible(NULL)
    }
  )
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
#' @param output_dir Directory containing downloaded `<prefix>_*.<raw_ext>` files.
#' @param prefix Filename prefix used for the downloaded files (e.g. "era5", "utci").
#' @param raw_ext Actual extension CDS returns for this dataset: "zip" when a
#'   request bundles multiple output files (e.g. ERA5-Land's two variables),
#'   or "csv" when CDS returns the single result file directly (e.g. UTCI).
#' @return Subset of `request_list` whose target is not yet on disk.
filter_remaining_requests <- function(
  request_list,
  output_dir,
  prefix = "era5",
  raw_ext = "zip"
) {
  if (length(request_list) == 0) {
    return(request_list)
  }
  existing <- list.files(
    output_dir,
    pattern = paste0("^", prefix, "_.*\\.", raw_ext, "$")
  )
  existing_csv <- sub(paste0("\\.", raw_ext, "$"), ".csv", existing)
  targets <- vapply(request_list, function(r) r$target, character(1))
  request_list[!(targets %in% existing_csv)]
}
