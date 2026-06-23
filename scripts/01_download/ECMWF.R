message(sprintf("START %s", Sys.time()))
source("R/setup.R")
source("R/ecmw_download.R")
load_env()

# ERA5-Land timeseries: 2m temperature and total precipitation at DHS cluster
# locations. The CDS timeseries API returns the nearest 0.1-degree grid point
# for each coordinate — one request per unique grid point (single location only).
#
# Buffer logic (mirrors buffer_psu from R/daily_master_template.R):
#   Urban clusters -> 2 km buffer  -> typically 1 ERA5-Land grid point
#   Rural clusters -> 10 km buffer -> typically 1-5 ERA5-Land grid points
# All grid points within the buffer are requested; their time series are averaged
# in the extraction step.
#
# Strategy:
#   1. Load cluster coordinates + urban/rural classification from parquet
#   2. For each cluster, find all 0.1-degree ERA5-Land grid points within its buffer
#      using an area-intersection check over a local 5x5 candidate grid
#   3. Deduplicate grid points across all clusters
#   4. One CDS request per unique grid point (full 1985-2024 daily range)
#   5. Submit as a batch of up to 20 concurrent jobs via wf_request_batch()
#
# Output: ERA5/timeseries/era5_{lat}_{lon}.csv  (one file per unique grid point)
# Join back to clusters via cluster_era5_gridpoint_map.parquet (many-to-many)

create_map_cluster_grid <- F
download <- TRUE
extract <- F

# --- Configuration -----------------------------------------------------------

date_start <- "1980-01-01"
date_end <- "2025-12-31"

expected_rows <- as.integer(difftime(
  as.POSIXct(paste(date_end, "23:00:00"), tz = "UTC"),
  as.POSIXct(paste(date_start, "00:00:00"), tz = "UTC"),
  units = "hours"
)) +
  1L

variables <- c("2m_temperature", "total_precipitation")

output_dir <- file.path(Sys.getenv("DATA_IN_FOLDER"), "ERA5")
dir.create(output_dir, showWarnings = FALSE, recursive = TRUE)

# CDS credentials — store UIDs and API tokens in your .env as
#   ECMWF_USER_1/2/3 (numeric CDS UIDs) and ECMWF_API_KEY_1/2/3
users <- c(
  Sys.getenv("ECMWF_USER_1"),
  Sys.getenv("ECMWF_USER_2"),
  Sys.getenv("ECMWF_USER_3"),
  Sys.getenv("ECMWF_USER_4")
)

keys <- c(
  Sys.getenv("ECMWF_API_KEY_1"),
  Sys.getenv("ECMWF_API_KEY_2"),
  Sys.getenv("ECMWF_API_KEY_3"),
  Sys.getenv("ECMWF_API_KEY_4")
)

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

if (create_map_cluster_grid) {
  message("Building cluster-to-gridpoint mapping...")
  cluster_grid_map <- build_cluster_grid_map(clusters)
  write_parquet(
    cluster_grid_map,
    file.path(
      Sys.getenv("DATA_OUT_FOLDER"),
      "dhs_geolink_db",
      "psu_era5_gridpoint_map.parquet"
    )
  )
} else {
  message("Loading existing cluster-to-gridpoint mapping from parquet...")
  cluster_grid_map <- read_parquet(
    file.path(
      Sys.getenv("DATA_OUT_FOLDER"),
      "dhs_geolink_db",
      "psu_era5_gridpoint_map.parquet"
    )
  )
}


# --- Build batch request list ------------------------------------------------

cluster_grid_map_dedup <- cluster_grid_map |>
  distinct(lat_snap, lon_snap)

message(sprintf(
  "%d unique grid points to request from CDS compared to %d total points across all clusters (avg %.1f grid points/cluster).",
  nrow(cluster_grid_map_dedup),
  nrow(cluster_grid_map),
  nrow(cluster_grid_map_dedup) / nrow(clusters)
))

base_request <- list(
  dataset_short_name = "reanalysis-era5-land-timeseries",
  variable = variables,
  location = list(latitude = 0, longitude = 0), # dynamic
  date = sprintf("%s/%s", date_start, date_end),
  data_format = "csv",
  target = "placeholder.csv"
)

era5_request <- wf_archetype(
  base_request,
  dynamic_fields = c("location", "target")
)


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
  existing <- list.files(output_dir, pattern = "^era5_.*\\.zip$")
  existing <- sub("\\.zip$", ".csv", existing)
  pending <- cluster_grid_map_dedup |>
    mutate(target_file = lat_lon_to_name(lat_snap, lon_snap)) |>
    filter(!(target_file %in% existing))
  message(sprintf(
    "%d requests to submit (%d already on disk).",
    nrow(pending),
    nrow(cluster_grid_map_dedup) - nrow(pending)
  ))
  df <- Map(
    function(lat, lon, target_file) {
      era5_request(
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
  n_keys <- length(keys)
  plan(multisession, workers = n_keys)
  pending <- build_pending_requests()
  if (length(pending) == 0) {
    message("All grid points already on disk — nothing to download.")
  } else {
    chunk_size <- 200
    chunks <- split(pending, ceiling(seq_along(pending) / chunk_size + 1))
    log_dir <- here::here("logs", "ecmwf_download")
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
        remaining <- filter_remaining_requests(chunks[[i]], output_dir)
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
        if (attempt > 150L) {
          wlog(
            "Chunk %d: exceeded 150 attempts (%d/%d requests still pending), skipping chunk.",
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

extract_dir <- file.path(Sys.getenv("DATA_IN_FOLDER"), "ERA5", "extracted")
daily_dir <- file.path(Sys.getenv("DATA_IN_FOLDER"), "ERA5", "daily")

if (extract) {
  era5_zip_files <- list.files(
    output_dir,
    pattern = "^era5_.*\\.zip$",
    full.names = TRUE
  )
  extract_log_dir <- here::here("logs", "ecmwf_extract")
  message(sprintf("Extracting %d zip files...", length(era5_zip_files)))

  future_lapply(era5_zip_files, function(zip_path) {
    process_era5_zip(
      zip_path = zip_path,
      extract_dir = extract_dir,
      daily_dir = daily_dir,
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

message(sprintf("END %s", Sys.time()))
