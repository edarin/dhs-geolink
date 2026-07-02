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
download <- F
extract <- F
check <- F
join <- T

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

extract_dir <- file.path(Sys.getenv("DATA_IN_FOLDER"), "ERA5", "extracted")
parquet_points_dir <- file.path(
  Sys.getenv("DATA_IN_FOLDER"),
  "ERA5",
  "parquet_points"
)

if (extract) {
  era5_zip_files <- list.files(
    output_dir,
    pattern = "^era5_.*\\.zip$",
    full.names = TRUE
  )
  extract_log_dir <- here::here("logs", "ecmwf_extract")
  message(sprintf("Extracting %d zip files...", length(era5_zip_files)))
  plan(multisession, workers = 5)

  future_lapply(era5_zip_files, function(zip_path) {
    process_era5_zip(
      zip_path = zip_path,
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
    file_stem = sub("\\.csv$", "", lat_lon_to_name(lat_snap, lon_snap)),
    country = substr(DHSID, 1, 2)
  )

# --- Check: verify all parquet point files exist and have valid schema --------

if (check) {
  message("Checking parquet point files...")
  check_log_dir <- here::here("logs", "ecmwf_check")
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

  # t2m: 2m air temperature in Kelvin — valid range 150–340 K
  # tp:  total precipitation in metres per hour — valid range 0–0.08 m/hr (~80 mm/hr)
  T2M_MIN <- 100
  T2M_MAX <- 400
  TP_MIN <- -1
  TP_MAX <- 1

  plan(multisession, workers = 4)

  future_lapply(unique_stems, function(stem) {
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
        # Sample 500 rows spread across the file to check value ranges
        d <- arrow::read_parquet(path) |>
          dplyr::summarise(
            t2m_min = min(t2m, na.rm = TRUE),
            t2m_max = max(t2m, na.rm = TRUE),
            tp_min = min(tp, na.rm = TRUE),
            tp_max = max(tp, na.rm = TRUE),
            n_na_t2m = sum(is.na(t2m)),
            n_na_tp = sum(is.na(tp)),
            n = dplyr::n()
          )

        issues <- c()
        if (d$n_na_t2m == d$n) {
          issues <- c(issues, "t2m: all NA")
        }
        if (d$n_na_tp == d$n) {
          issues <- c(issues, "tp: all NA")
        }
        if (
          !is.infinite(d$t2m_min) &&
            (d$t2m_min < T2M_MIN || d$t2m_max > T2M_MAX)
        ) {
          issues <- c(
            issues,
            sprintf("t2m out of range [%.1f, %.1f]", d$t2m_min, d$t2m_max)
          )
        }
        if (
          !is.infinite(d$tp_min) && (d$tp_min < TP_MIN || d$tp_max > TP_MAX)
        ) {
          issues <- c(
            issues,
            sprintf("tp out of range [%.5f, %.5f]", d$tp_min, d$tp_max)
          )
        }

        if (length(issues) > 0) {
          fail(
            "status: bad_values",
            paste0("issues: ", paste(issues, collapse = "; "))
          )
        } else {
          writeLines(
            c(paste0("stem: ", stem), "status: ok", paste0("timestamp: ", ts)),
            file.path(check_log_dir, "processed", paste0(stem, ".log"))
          )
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
  writeLines(bad_stems, here::here("logs", "ecmwf_check", "bad_stems.txt"))
  cluster_grid_map_db_failed <- cluster_grid_map_db |>
    filter(file_stem %in% bad_stems)
  tmap_mode('view')
  tm_shape(st_as_sf(
    cluster_grid_map_db_failed,
    coords = c("lon_snap", "lat_snap"),
    crs = 4326
  )) +
    tm_dots(size = 0.1, col = "red") +
    tm_layout(main.title = "ERA5-Land grid points with bad parquet schema")
} else {
  message("Skipping check. Set check=TRUE to enable.")
}


# --- Join grid point timeseries to clusters and aggregate to daily stats ------
#
# Strategy (DuckDB in-memory, per country):
#   1. Add a string join key (file_stem = lat_lon filename stem) to cluster_grid_map
#      so the join avoids floating-point comparisons.
#   2. For each country, pass only the relevant parquet files to DuckDB —
#      no need to scan all grid points on disk.
#   3. DuckDB computes: weighted avg across grid points per cluster-hour, then
#      daily mean/min/max across the 24 hourly values.
#   4. Pivot to long format and write one parquet per variable × country.

if (join) {
  message(
    "Joining ERA5 parquet points to clusters and computing daily stats..."
  )

  out_base <- file.path(Sys.getenv("DATA_OUT_FOLDER"), "dhs_geolink_db")

  dir.create(
    file.path(out_base, "era5_t2m"),
    showWarnings = FALSE,
    recursive = TRUE
  )
  dir.create(
    file.path(out_base, "era5_tp"),
    showWarnings = FALSE,
    recursive = TRUE
  )

  # Load bad stems identified by the check section (if available) and exclude
  # them from all batch file lists so they never contaminate DuckDB schema inference.
  bad_stems <- sub(
    "\\.log$",
    "",
    list.files(file.path(check_log_dir, "failed"))
  )
  cluster_grid_map_db_clean <- cluster_grid_map_db |>
    filter(!(file_stem %in% bad_stems)) |>
    group_by(file_source, DHSID) |>
    mutate(weight = weight / sum(weight)) |>
    ungroup()

  countries <- sort(unique(cluster_grid_map_db_clean$country))
  message(sprintf("Processing %d countries...", length(countries)))

  join_log_dir <- here::here("logs", "ecmwf_join")
  dir.create(
    file.path(join_log_dir, "processed"),
    showWarnings = FALSE,
    recursive = TRUE
  )
  dir.create(
    file.path(join_log_dir, "failed"),
    showWarnings = FALSE,
    recursive = TRUE
  )

  # DHSID batch size: limits how many parquet files DuckDB scans per query.
  dhsid_batch_size <- 100
  # One DuckDB connection per worker — connections are not thread-safe.
  # Reduce workers if RAM is tight: each worker peaks at ~4 GB for large countries.
  n_join_workers <- 4
  plan(multisession, workers = n_join_workers)

  future_lapply(countries, function(ctry) {
    con <- DBI::dbConnect(duckdb::duckdb(), dbdir = ":memory:")
    on.exit(DBI::dbDisconnect(con, shutdown = TRUE), add = TRUE)
    DBI::dbExecute(con, "SET memory_limit='4GB'")
    DBI::dbExecute(
      con,
      sprintf(
        "SET temp_directory='%s'",
        file.path(Sys.getenv("DATA_IN_FOLDER"), "ERA5", "duckdb_spill", ctry)
      )
    )

    message(sprintf("  Country %s", ctry))

    ctry_map <- cluster_grid_map_db |> filter(country == ctry)

    # Check for missing parquet files before processing
    ctry_files_check <- ctry_map |>
      distinct(file_stem) |>
      mutate(
        path = file.path(parquet_points_dir, paste0(file_stem, ".parquet")),
        file_exists = file.exists(path)
      )

    n_missing <- sum(!ctry_files_check$file_exists)
    if (n_missing > 0) {
      message(sprintf(
        "    Warning: %d parquet files missing for %s.",
        n_missing,
        ctry
      ))
      writeLines(
        c(
          paste0("country: ", ctry),
          paste0(
            "missing_files: ",
            paste(
              ctry_files_check$path[!ctry_files_check$file_exists],
              collapse = ", "
            )
          ),
          paste0("timestamp: ", format(Sys.time(), "%Y-%m-%d %H:%M:%S")),
          "---"
        ),
        file.path(join_log_dir, "failed", paste0(ctry, "_missing_files.log"))
      )
      return(invisible(NULL))
    }

    ctry_dhsids <- ctry_map |> distinct(DHSID) |> pull(DHSID)
    n_batches <- ceiling(length(ctry_dhsids) / dhsid_batch_size)

    # Temp dir for per-batch parquet fragments; merged into final output at end
    ctry_tmp_dir <- file.path(
      Sys.getenv("DATA_IN_FOLDER"),
      "ERA5",
      "join_tmp",
      ctry
    )
    dir.create(ctry_tmp_dir, showWarnings = FALSE, recursive = TRUE)

    for (b in seq_len(n_batches)) {
      batch_dhsids <- ctry_dhsids[
        ((b - 1) * dhsid_batch_size + 1):min(
          b * dhsid_batch_size,
          length(ctry_dhsids)
        )
      ]

      batch_map <- ctry_map |> filter(DHSID %in% batch_dhsids)
      batch_files <- batch_map |>
        distinct(file_stem) |>
        filter(!(file_stem %in% bad_stems)) |>
        mutate(
          path = file.path(parquet_points_dir, paste0(file_stem, ".parquet"))
        ) |>
        filter(file.exists(path)) |>
        pull(path)

      if (length(batch_files) == 0) {
        next
      }

      files_sql <- paste0("'", batch_files, "'", collapse = ", ")
      tryCatch(
        duckdb::duckdb_unregister(con, "batch_map"),
        error = function(e) NULL
      )
      duckdb::duckdb_register(con, "batch_map", batch_map)

      DBI::dbExecute(
        con,
        sprintf(
          "CREATE OR REPLACE TEMP VIEW pts AS
           SELECT
             replace(regexp_extract(filename, '[^/]+$'), '.parquet', '') AS file_stem,
             left(valid_time, 10) AS date,
             valid_time           AS ts,
             t2m::DOUBLE AS t2m,
             tp::DOUBLE  AS tp
           FROM read_parquet([%s], filename = true)",
          files_sql
        )
      )

      # Write batch result directly from DuckDB to a temp parquet — no collect()
      batch_out <- file.path(ctry_tmp_dir, sprintf("batch_%04d.parquet", b))
      DBI::dbExecute(
        con,
        sprintf(
          "COPY (
             SELECT country, DHSID, file_source, date,
               avg(t2m) AS t2m_mean, min(t2m) AS t2m_min, max(t2m) AS t2m_max,
               avg(tp)  AS tp_mean,  min(tp)  AS tp_min,  max(tp)  AS tp_max
             FROM (
               SELECT p.file_stem, m.country, m.DHSID, m.file_source, p.date,
                 sum(p.t2m * m.weight::DOUBLE) AS t2m,
                 sum(p.tp  * m.weight::DOUBLE) AS tp
               FROM pts p
               INNER JOIN batch_map m USING (file_stem)
               GROUP BY p.file_stem, m.country, m.DHSID, m.file_source, p.date, p.ts
             )
             GROUP BY country, DHSID, file_source, date
             ORDER BY DHSID, date
           ) TO '%s' (FORMAT PARQUET, COMPRESSION 'zstd')",
          batch_out
        )
      )

      duckdb::duckdb_unregister(con, "batch_map")
      if (b %% 100 == 0) {
        message(sprintf("    Batch %d/%d done", b, n_batches))
        gc()
      }
    }

    # Merge all batch parquets for this country into final output files
    batch_files_glob <- file.path(ctry_tmp_dir, "batch_*.parquet")
    if (
      length(list.files(ctry_tmp_dir, pattern = "^batch_.*\\.parquet$")) == 0
    ) {
      message(sprintf("    No data produced for %s.", ctry))
      return(invisible(NULL))
    }

    for (var in c("t2m", "tp")) {
      out_path <- file.path(
        out_base,
        paste0("era5_", var),
        sprintf("%s_%s.parquet", toupper(var), ctry)
      )
      DBI::dbExecute(
        con,
        sprintf(
          "COPY (
             SELECT country, DHSID, file_source, date,
               '%s'  AS variable,
               'mean' AS stat, %s_mean AS value
             FROM read_parquet('%s')
             UNION ALL
             SELECT country, DHSID, file_source, date, '%s', 'min', %s_min
             FROM read_parquet('%s')
             UNION ALL
             SELECT country, DHSID, file_source, date, '%s', 'max', %s_max
             FROM read_parquet('%s')
             ORDER BY DHSID, date
           ) TO '%s' (FORMAT PARQUET, COMPRESSION 'zstd')",
          var,
          var,
          batch_files_glob,
          var,
          var,
          batch_files_glob,
          var,
          var,
          batch_files_glob,
          out_path
        )
      )
    }

    unlink(ctry_tmp_dir, recursive = TRUE)
    message(sprintf("    Written T2M_%s.parquet and TP_%s.parquet", ctry, ctry))
  })

  message("Join and aggregation complete.")
} else {
  message("Skipping join. Set join=TRUE to enable.")
}

message(sprintf("END %s", Sys.time()))
