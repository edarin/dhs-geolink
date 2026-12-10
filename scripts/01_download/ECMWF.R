message(sprintf("START %s", Sys.time()))
source(here::here("scripts/R/setup.R"))
source(here::here("scripts/R/ecmw_download.R"))
load_env()

create_map_cluster_grid <- F
download <- T
extract <- T
check <- T

# Which CDS timeseries dataset to pull: "era5" (2m temperature + total
# precipitation, 0.1° grid) or "utci" (universal thermal climate index,
# 0.25° grid). Both datasets are queried via the same CDS Toolbox "timeseries"
# backend (point query -> nearest native grid point), so this script is
# shared; only the config block below differs by dataset. Run the whole
# script once per dataset by flipping this switch.
#
# ERA5-Land timeseries: 2m temperature and total precipitation at DHS cluster
# locations. The CDS timeseries API returns the nearest 0.1-degree grid point
# for each coordinate — one request per unique grid point (single location only).
#
# UTCI timeseries: universal thermal climate index, derived from ERA5 on a
# 0.25-degree grid, at DHS cluster locations. Same request shape as ERA5-Land
# timeseries, just a different dataset_short_name/variable/grid resolution.
#
# Buffer logic (mirrors buffer_psu from scripts/R/daily_master_template.R):
#   Urban clusters -> 2 km buffer  -> typically 1 grid point
#   Rural clusters -> 10 km buffer -> typically 1-5 grid points
# All grid points within the buffer are requested; their time series are averaged
# in the extraction step.
#
# Strategy:
#   1. Load cluster coordinates + urban/rural classification from parquet
#   2. For each cluster, find all native-grid points within its buffer
#      using an area-intersection check over a local 5x5 candidate grid
#   3. Deduplicate grid points across all clusters
#   4. One CDS request per unique grid point (full date_start-date_end range)
#   5. Submit as a batch of up to 20 concurrent jobs via wf_request_batch()
#
# Output: <output_dir>/<prefix>_{lat}_{lon}.csv  (one file per unique grid point)
# Join back to clusters via psu_<prefix>_gridpoint_map.parquet (many-to-many)
#
# This script only downloads, extracts and validates the per-gridpoint
# timeseries. Joining them to DHS clusters into master parquet tables is
# scripts/02_build_master_parquet/02_insert_era5.R (and its UTCI analog).

# --- Configuration -----------------------------------------------------------

dataset <- "utci" # "era5" or "utci"

date_start <- "1980-01-01"
date_end <- "2025-12-31"

expected_rows <- as.integer(difftime(
  as.POSIXct(paste(date_end, "23:00:00"), tz = "UTC"),
  as.POSIXct(paste(date_start, "00:00:00"), tz = "UTC"),
  units = "hours"
)) +
  1L

# Per-dataset config: CDS dataset name, variables, native grid resolution,
# output filename prefix/precision, and loose sanity-check ranges (Kelvin for
# temperature-like variables) used in the `check` step below. A variable with
# no entry in valid_ranges is still checked for all-NA but not range-checked.
dataset_config <- list(
  era5 = list(
    dataset_short_name = "reanalysis-era5-land-timeseries",
    variables = c("2m_temperature", "total_precipitation"),
    grid_resolution = 0.1,
    file_prefix = "era5",
    name_digits = 1,
    valid_ranges = list(t2m = c(100, 400), tp = c(-1, 1)),
    # CDS bundles results into a zip when a request produces more than one
    # output file (one CSV per variable here). UTCI requests a single
    # variable, so CDS returns the CSV directly — no zip wrapper.
    raw_ext = "zip"
  ),
  utci = list(
    dataset_short_name = "derived-utci-historical-timeseries",
    variables = c("universal_thermal_climate_index"),
    grid_resolution = 0.25,
    file_prefix = "utci",
    name_digits = 2,
    valid_ranges = list(utci = c(150, 400)),
    raw_ext = "csv"
  )
)[[dataset]]

dataset_short_name <- dataset_config$dataset_short_name
variables <- dataset_config$variables
grid_resolution <- dataset_config$grid_resolution
file_prefix <- dataset_config$file_prefix
name_digits <- dataset_config$name_digits
valid_ranges <- dataset_config$valid_ranges
raw_ext <- dataset_config$raw_ext

output_dir <- file.path(Sys.getenv("DATA_IN_FOLDER"), toupper(file_prefix))
output_dir <- file.path("../dhs-geolink_data/in", toupper(file_prefix))
dir.create(output_dir, showWarnings = FALSE, recursive = TRUE)

# CDS credentials — set ECMWF_USER (CDS user ID) and ECMWF_API_KEY (personal
# access token) in your .env, see .env.example. To spread downloads over
# several CDS accounts, add numbered pairs ECMWF_USER_1/ECMWF_API_KEY_1,
# ECMWF_USER_2/ECMWF_API_KEY_2, ...: one download worker runs per account.
env_all <- Sys.getenv()
user_vars <- grep("^ECMWF_USER(_[0-9]+)?$", names(env_all), value = TRUE)
key_vars <- sub("^ECMWF_USER", "ECMWF_API_KEY", user_vars)
has_pair <- nzchar(env_all[user_vars]) & nzchar(Sys.getenv(key_vars))
users <- as.character(env_all[user_vars[has_pair]])
keys <- as.character(Sys.getenv(key_vars[has_pair]))
if (length(keys) == 0) {
  stop("Set ECMWF_USER and ECMWF_API_KEY in .env (see .env.example).", call. = FALSE)
}
rm(env_all, user_vars, key_vars, has_pair)

# --- Load cluster coordinates and find buffer grid points -------------------

clusters <- read_parquet(
  file.path(
    Sys.getenv("DATA_OUT_FOLDER"),
    "dhs_geolink_db",
    "psu_metadata.parquet"
  )
) |>
  select(file_source, DHSID, LATNUM, LONGNUM, URBAN_RURA) |>
  mutate(buffer_m = ifelse(URBAN_RURA == "U", 2000, 10000))

#--- Build cluster-to-gridpoint mapping ------------------------------------------------

grid_map_path <- file.path(
  Sys.getenv("DATA_OUT_FOLDER"),
  "dhs_geolink_db",
  sprintf("psu_%s_gridpoint_map.parquet", file_prefix)
)

if (create_map_cluster_grid) {
  message("Building cluster-to-gridpoint mapping...")
  cluster_grid_map <- build_cluster_grid_map(
    clusters,
    grid_resolution = grid_resolution
  )
  write_parquet(cluster_grid_map, grid_map_path)
} else {
  message("Loading existing cluster-to-gridpoint mapping from parquet...")
  cluster_grid_map <- read_parquet(grid_map_path)
}

parquet_points_dir <- file.path(output_dir, "parquet_points")
# --- Build batch request list ------------------------------------------------

cluster_grid_map_dedup <- cluster_grid_map |>
  distinct(lat_snap, lon_snap)

message(sprintf(
  "%d unique grid points to request from CDS compared to %d total points across all clusters (avg %.1f grid points/cluster).",
  nrow(cluster_grid_map_dedup),
  nrow(cluster_grid_map),
  nrow(cluster_grid_map_dedup) / nrow(clusters)
))


# plot the grid points to request (optional)
# cluster_grid_map_sf <- st_as_sf(
#   cluster_grid_map_dedup,
#   coords = c("lon_snap", "lat_snap"),
#   crs = 4326
# )

# tm_shape(cluster_grid_map_sf) +
#   tm_dots(size = 0.1, col = "blue") +
#   tm_layout(main.title = "ERA5-Land grid points to request", main.title.size = 0.8)

# --- Download ----------------------------------------------------------------

build_pending_requests <- function() {
  existing <- list.files(
    output_dir,
    pattern = paste0("^", file_prefix, "_.*\\.", raw_ext, "$")
  )
  existing <- sub(paste0("\\.", raw_ext, "$"), ".csv", existing)
  pending <- cluster_grid_map_dedup |>
    mutate(
      target_file = lat_lon_to_name(
        lat_snap,
        lon_snap,
        prefix = file_prefix,
        digits = name_digits
      )
    ) |>
    filter(!(target_file %in% existing))
  message(sprintf(
    "%d requests to submit (%d already on disk).",
    nrow(pending),
    nrow(cluster_grid_map_dedup) - nrow(pending)
  ))
  df <- Map(
    function(lat, lon, target_file) {
      cds_request(
        location = list(latitude = lat, longitude = lon),
        target = target_file
      )
    },
    pending$lat_snap,
    pending$lon_snap,
    pending$target_file
  )
  return(df)
}

if (download) {
  # The UTCI timeseries endpoint expects `date` as a single-element array
  # (confirmed from its CDS API code sample); the ERA5-Land timeseries
  # endpoint expects it as a plain string. Both accept the same shape for
  # everything else (location/variable/data_format/target).
  date_field <- sprintf("%s/%s", date_start, date_end)
  if (dataset == "utci") {
    date_field <- list(date_field)
  }

  base_request <- list(
    dataset_short_name = dataset_short_name,
    variable = variables,
    location = list(latitude = 0, longitude = 0), # dynamic
    date = date_field,
    data_format = "csv",
    target = "placeholder.csv"
  )

  cds_request <- wf_archetype(
    base_request,
    dynamic_fields = c("location", "target")
  )
  n_keys <- length(keys)
  plan(multisession, workers = n_keys)
  pending <- build_pending_requests()
  if (length(pending) == 0) {
    message("All grid points already on disk — nothing to download.")
  } else {
    chunk_size <- 200
    chunks <- split(pending, ceiling(seq_along(pending) / chunk_size + 1))
    log_dir <- here::here("logs", sprintf("%s_download", file_prefix))
    dir.create(log_dir, showWarnings = FALSE, recursive = TRUE)
    future_lapply(seq_along(chunks), function(i) {
      key_idx <- (i - 1) %% n_keys + 1
      Sys.setenv(ecmwfr_PAT = keys[key_idx])
      chunk_log <- file.path(log_dir, sprintf("ecmwf_chunk_%02d.log", i))
      wlog <- function(...) {
        cat(
          format(Sys.time(), "[%Y-%m-%d %H:%M:%S]"),
          sprintf(...),
          "\n",
          file = chunk_log,
          append = TRUE
        )
      }
      attempt <- 0L
      repeat {
        attempt <- attempt + 1L
        # Re-check disk before every attempt: a prior attempt may have failed
        # only partway through the chunk, so don't re-request grid points
        # that already downloaded successfully.
        remaining <- filter_remaining_requests(
          chunks[[i]],
          output_dir,
          prefix = file_prefix,
          raw_ext = raw_ext
        )
        if (length(remaining) == 0) {
          wlog(
            "Chunk %d: all %d requests already on disk, done after attempt %d.",
            i,
            length(chunks[[i]]),
            attempt - 1L
          )
          break
        }
        if (attempt > 1L && length(remaining) < length(chunks[[i]])) {
          wlog(
            "Chunk %d attempt %d: %d/%d requests still pending (rest already on disk).",
            i,
            attempt,
            length(remaining),
            length(chunks[[i]])
          )
        }
        if (attempt > 50) {
          wlog(
            "Chunk %d: exceeded 50 attempts (%d/%d requests still pending), skipping chunk.",
            i,
            length(remaining),
            length(chunks[[i]])
          )
          break
        }
        tryCatch(
          {
            wf_request_batch(
              request_list = remaining,
              path = output_dir,
              workers = 10,
              user = users[[key_idx]]
            )
            wlog("Chunk %d attempt %d succeeded.", i, attempt)
            Sys.sleep(100)
            break # success — exit repeat
          },
          error = function(e) {
            is_rate_limit <- grepl(
              "429|rate limit",
              conditionMessage(e),
              ignore.case = TRUE
            )
            wait_s <- if (is_rate_limit) 300L else 60L
            wlog(
              "Chunk %d attempt %d failed (%s), retrying in %ds... %s",
              i,
              attempt,
              if (is_rate_limit) "rate limit" else "error",
              wait_s,
              conditionMessage(e)
            )
            Sys.sleep(wait_s)
          }
        )
      }
    })
  }
} else if (!download) {
  message("Skipping download. Set download=TRUE to enable.")
} else {
  message("All grid points already on disk — nothing to download.")
}


# -- Extract zip files and write long-format parquet to /daily/ ---------------

extract_dir <- file.path(output_dir, "extracted")


if (extract) {
  raw_files <- list.files(
    output_dir,
    pattern = paste0("^", file_prefix, "_.*\\.", raw_ext, "$"),
    full.names = TRUE
  )
  extract_log_dir <- here::here("logs", sprintf("%s_extract", file_prefix))
  message(sprintf("Extracting %d %s files...", length(raw_files), raw_ext))
  plan(multisession, workers = 5)

  future_lapply(raw_files, function(raw_path) {
    process_gridpoint_file(
      raw_path = raw_path,
      raw_ext = raw_ext,
      extract_dir = extract_dir,
      parquet_points_dir = parquet_points_dir,
      log_dir = extract_log_dir,
      overwrite = FALSE,
      expected_rows = expected_rows
    )
  })

  n_ok <- length(list.files(file.path(extract_log_dir, "processed")))
  n_fail <- length(list.files(file.path(extract_log_dir, "failed")))
  message(sprintf("Extraction done: %d processed, %d failed.", n_ok, n_fail))
} else {
  message("Skipping extraction. Set extract=TRUE to enable.")
}

# --- Shared: cluster-to-gridpoint map with string join key and country code ---

cluster_grid_map_db <- cluster_grid_map |>
  mutate(
    file_stem = sub(
      "\\.csv$",
      "",
      lat_lon_to_name(
        lat_snap,
        lon_snap,
        prefix = file_prefix,
        digits = name_digits
      )
    ),
    country = substr(DHSID, 1, 2)
  )

# --- Check: verify all parquet point files exist and have valid schema --------

if (check) {
  message("Checking parquet point files...")
  check_log_dir <- here::here("logs", sprintf("%s_check", file_prefix))
  dir.create(
    file.path(check_log_dir, "processed"),
    showWarnings = FALSE,
    recursive = TRUE
  )
  dir.create(
    file.path(check_log_dir, "failed"),
    showWarnings = FALSE,
    recursive = TRUE
  )

  unique_stems <- cluster_grid_map_db |> distinct(file_stem) |> pull(file_stem)
  message(sprintf(
    "Checking %d unique grid point files...",
    length(unique_stems)
  ))

  # valid_ranges (set in the dataset_config block above) gives loose sanity
  # bounds per value column, e.g. t2m: 100-400 K, tp: -1 to 1 m/hr. A column
  # with no entry is still checked for all-NA but not range-checked.
  plan(multisession, workers = 4)

  na_counts <- future_lapply(unique_stems, function(stem) {
    path <- file.path(parquet_points_dir, paste0(stem, ".parquet"))
    ts <- format(Sys.time(), "%Y-%m-%d %H:%M:%S")

    fail <- function(...) {
      writeLines(
        c(paste0("stem: ", stem), ..., paste0("timestamp: ", ts)),
        file.path(check_log_dir, "failed", paste0(stem, ".log"))
      )
    }

    if (!file.exists(path)) {
      fail("status: missing")
      return(invisible(NULL))
    }

    tryCatch(
      {
        d <- arrow::read_parquet(path)
        value_cols <- setdiff(names(d), "valid_time")

        issues <- c()
        na_by_col <- integer(0)
        for (col in value_cols) {
          vals <- d[[col]]
          n <- length(vals)
          n_na <- sum(is.na(vals))
          na_by_col[col] <- n_na
          if (n_na == n) {
            issues <- c(issues, sprintf("%s: all NA", col))
            next
          }
          vmin <- min(vals, na.rm = TRUE)
          vmax <- max(vals, na.rm = TRUE)
          bounds <- valid_ranges[[col]]
          if (!is.null(bounds) && (vmin < bounds[1] || vmax > bounds[2])) {
            issues <- c(
              issues,
              sprintf("%s out of range [%.5f, %.5f]", col, vmin, vmax)
            )
          }
        }

        if (length(issues) > 0) {
          fail(
            "status: bad_values",
            paste0("issues: ", paste(issues, collapse = "; "))
          )
        } else {
          # Partly blank columns are not a failure: the CDS CSVs themselves
          # contain blank hourly values (e.g. all of 1988-09-30 for UTCI),
          # which 02_insert_era5.R handles by renormalising weights. They are
          # logged here and summarised in partial_na.csv.
          writeLines(
            c(
              paste0("stem: ", stem),
              "status: ok",
              sprintf("n_na_%s: %d", names(na_by_col), na_by_col),
              paste0("timestamp: ", ts)
            ),
            file.path(check_log_dir, "processed", paste0(stem, ".log"))
          )
          if (any(na_by_col > 0)) {
            return(data.frame(
              file_stem = stem,
              variable = names(na_by_col),
              n_na = unname(na_by_col)
            ))
          }
        }
      },
      error = function(e) {
        fail("status: error", paste0("error: ", conditionMessage(e)))
      }
    )
  })

  bad_stems <- sub(
    "\\.log$",
    "",
    list.files(file.path(check_log_dir, "failed"))
  )
  n_ok <- length(list.files(file.path(check_log_dir, "processed")))
  n_fail <- length(bad_stems)
  message(sprintf(
    "Check done: %d OK, %d problematic out of %d.",
    n_ok,
    n_fail,
    length(unique_stems)
  ))
  na_counts <- do.call(rbind, Filter(is.data.frame, na_counts))
  if (!is.null(na_counts)) {
    na_counts <- na_counts[na_counts$n_na > 0, ]
    write.csv(
      na_counts,
      file.path(check_log_dir, "partial_na.csv"),
      row.names = FALSE
    )
    message(sprintf(
      "%d OK files contain blank (NA) hourly values (%d NA hours in total) - see partial_na.csv.",
      length(unique(na_counts$file_stem)),
      sum(na_counts$n_na)
    ))
  }
  writeLines(bad_stems, file.path(check_log_dir, "bad_stems.txt"))
  cluster_grid_map_db_failed <- cluster_grid_map_db |>
    filter(file_stem %in% bad_stems)
  # tmap_mode('view')
  # tm_shape(st_as_sf(
  #   cluster_grid_map_db_failed,
  #   coords = c("lon_snap", "lat_snap"),
  #   crs = 4326
  # )) +
  #   tm_dots(size = 1, col = "red") +
  #   tm_layout(main.title = "ERA5-Land grid points with bad parquet schema")
} else {
  message("Skipping check. Set check=TRUE to enable.")
}

message(sprintf(
  "Download/extract/check done for dataset '%s'. Join these grid points into the master parquet tables via scripts/02_build_master_parquet/02_insert_era5.R (or its analog).",
  dataset
))
message(sprintf("END %s", Sys.time()))
