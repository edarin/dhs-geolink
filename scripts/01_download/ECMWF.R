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

# --- Configuration -----------------------------------------------------------

date_start <- "1980-01-01"
date_end <- "2025-12-31"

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
wf_set_key(
  user = users[1],
  key = Sys.getenv("ECMWF_API_KEY_1"),
  service = "cds"
)
wf_set_key(
  user = users[2],
  key = Sys.getenv("ECMWF_API_KEY_2"),
  service = "cds"
)
wf_set_key(
  user = users[3],
  key = Sys.getenv("ECMWF_API_KEY_3"),
  service = "cds"
)
wf_set_key(
  user = users[4],
  key = Sys.getenv("ECMWF_API_KEY_4"),
  service = "cds"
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

# Check which files already exist to avoid redundant downloads (e.g. from previous runs)
target_files <- lat_lon_to_name(
  cluster_grid_map_dedup$lat_snap,
  cluster_grid_map_dedup$lon_snap
)


# --- Download ----------------------------------------------------------------

build_pending_requests <- function() {
  existing <- list.files(output_dir, pattern = "^era5_.*\\.zip$")
  existing <- gsub("\\.zip$", "\\1.csv", existing)
  pending <- cluster_grid_map_dedup |>
    mutate(target_file = lat_lon_to_name(lat_snap, lon_snap)) |>
    filter(!(target_file %in% existing))
  message(sprintf(
    "%d requests to submit (%d already on disk).",
    nrow(pending),
    nrow(cluster_grid_map_dedup) - nrow(pending)
  ))
  Map(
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
}

if (download) {
  plan(multisession, workers = 4)
  retry_n <- 10
  for (attempt in seq_len(retry_n)) {
    pending <- build_pending_requests()
    if (length(pending) == 0) {
      message("All grid points already on disk — nothing to download.")
      break
    }
    message(sprintf("Attempt %d.", attempt))
    chunks <- split(pending, cut(seq_along(pending), 4, labels = FALSE))
    tryCatch(
      {
        future_walk(seq_along(chunks), function(i) {
          wf_request_batch(
            request_list = chunks[[i]],
            path = output_dir,
            workers = 20,
            user = users[[i]]
          )
        })
        break # success
      },
      error = function(e) {
        if (attempt < retry_n) {
          message(sprintf(
            "Attempt %d failed, retrying in 60s...\n%s",
            attempt,
            conditionMessage(e)
          ))
          Sys.sleep(60)
        } else {
          stop(e)
        }
      }
    )
  }
} else if (!download) {
  message("Skipping download. Set download=TRUE to enable.")
} else {
  message("All grid points already on disk — nothing to download.")
}

# -- Extract from zip files and join back to clusters in the extraction/summarisation step (see scripts/03_extract_summarise/example.R) --

era5_zip_files <- list.files(
  output_dir,
  pattern = "^era5_.*\\.zip$",
  full.names = TRUE
)
extract_result <- extract_zip_files(
  zip_files = era5_zip_files,
  exdir = file.path(Sys.getenv("DATA_IN_FOLDER"), "ERA5", "extracted"),
  overwrite = FALSE
)
