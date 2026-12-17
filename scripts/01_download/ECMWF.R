message(sprintf("START %s", Sys.time()))
source(here::here("scripts/R/setup.R"))
source(here::here("scripts/R/ecmw_download.R"))
load_env()

download <- T
extract <- T
check <- T

# Which CDS timeseries dataset to pull: "era5" (2m temperature + total
# precipitation, 0.1° grid) or "utci" (universal thermal climate index,
# 0.25° grid), as the first CLI argument (default era5):
#   Rscript scripts/01_download/ECMWF.R utci
# Both datasets are queried via the same CDS "timeseries" backend (point
# query -> nearest native grid point), so this script is shared; only the
# config block below differs by dataset.
#
# What to download comes from logs/plan.json (run scripts/plan.R first): the
# grid points of the clusters in a new survey or country, and every grid
# point of a country when a year is added to scope.yml.
#
# Buffer logic (mirrors buffer_psu from scripts/R/daily_master_template.R):
#   Urban clusters -> 2 km buffer  -> typically 1 grid point
#   Rural clusters -> 10 km buffer -> typically 1-5 grid points
# All grid points within the buffer are requested; their time series are averaged
# in the join step.
#
# Strategy:
#   1. Add the clusters of new surveys to the cluster-to-gridpoint map
#      (psu_<prefix>_gridpoint_map.parquet, many-to-many)
#   2. List the grid point files the planned work needs: per grid point, a
#      base file <prefix>_<lat>_<lon>.csv (date_start to base_date_end in
#      scope.yml) and one file per later year, <prefix>_<lat>_<lon>_<year>.csv
#   3. One CDS request per missing file, submitted in batches of up to 20
#      concurrent jobs via wf_request_batch()
#   4. Extract each download to <PREFIX>/parquet_points/<stem>.parquet and
#      check it
#
# Joining them to DHS clusters is scripts/02_build_master_parquet/02_insert_era5.R.

# --- Configuration -----------------------------------------------------------

cli_args <- commandArgs(trailingOnly = TRUE)
dataset <- if (length(cli_args) >= 1) cli_args[1] else "era5"
stopifnot(dataset %in% c("era5", "utci"))

source(here::here("scripts/R/segments.R"))
scope_src <- read_scope()$sources[[dataset]]
date_start <- scope_src$date_start
base_date_end <- scope_src$base_date_end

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

# Same folder as 02_insert_era5.R reads from.
output_dir <- file.path(Sys.getenv("DATA_IN_FOLDER"), toupper(file_prefix))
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

# --- Planned work -------------------------------------------------------------

work <- dplyr::bind_rows(lapply(scope_src$tables, pending_work)) |>
  dplyr::distinct(country, tag, .keep_all = TRUE)
message(sprintf(
  "%d output file(s) planned per variable (%s).",
  nrow(work),
  paste(scope_src$tables, collapse = ", ")
))

# --- Cluster-to-gridpoint map: add the clusters of new surveys ---------------

grid_map_path <- file.path(
  Sys.getenv("DATA_OUT_FOLDER"),
  "dhs_geolink_db",
  sprintf("psu_%s_gridpoint_map.parquet", file_prefix)
)

print_data_paths(
  Reads = c(
    "planned work" = here::here("logs", "plan.json"),
    "clusters" = file.path(dirname(grid_map_path), "psu_metadata.parquet")
  ),
  Downloads = setNames(output_dir, sprintf("one .%s per grid point file", raw_ext)),
  Writes = c(
    "hourly values per grid point" = file.path(output_dir, "parquet_points"),
    "clusters to grid points" = grid_map_path
  ),
  Logs = here::here("logs", paste0(file_prefix, c("_download", "_extract", "_check")))
)

cluster_grid_map <- if (file.exists(grid_map_path)) {
  read_parquet(grid_map_path)
} else {
  NULL
}

new_units <- setdiff(unique(unlist(work$units)), cluster_grid_map$file_source)
if (length(new_units) > 0) {
  clusters <- read_parquet(
    file.path(
      Sys.getenv("DATA_OUT_FOLDER"),
      "dhs_geolink_db",
      "psu_metadata.parquet"
    )
  ) |>
    select(file_source, DHSID, LATNUM, LONGNUM, URBAN_RURA) |>
    filter(file_source %in% new_units) |>
    mutate(buffer_m = ifelse(URBAN_RURA == "U", 2000, 10000))
  message(sprintf(
    "Adding %d clusters of %d survey(s) to the gridpoint map...",
    nrow(clusters),
    length(new_units)
  ))
  cluster_grid_map <- bind_rows(
    cluster_grid_map,
    build_cluster_grid_map(clusters, grid_resolution = grid_resolution)
  )
  write_parquet_atomic(cluster_grid_map, grid_map_path)
}

parquet_points_dir <- file.path(output_dir, "parquet_points")

# --- Grid point files the planned work needs ---------------------------------

needed <- purrr::pmap(work, function(units, date_from, date_to, ...) {
  tidyr::crossing(
    cluster_grid_map |>
      filter(file_source %in% units) |>
      distinct(lat_snap, lon_snap),
    point_chunks(date_from, date_to, date_start, base_date_end)
  )
}) |>
  bind_rows() |>
  distinct(lat_snap, lon_snap, year, .keep_all = TRUE)
if (nrow(needed) > 0) {
  needed <- needed |>
    mutate(
      target_file = lat_lon_to_name(
        lat_snap,
        lon_snap,
        prefix = file_prefix,
        digits = name_digits,
        year = year
      ),
      stem = sub("\\.csv$", "", target_file)
    )
} else {
  needed$stem <- character()
}
message(sprintf(
  "%d grid point file(s) needed (%d base, %d yearly).",
  nrow(needed),
  sum(is.na(needed$year)),
  sum(!is.na(needed$year))
))

# --- Download ----------------------------------------------------------------

# A file is done once its parquet point file exists, or downloaded but not
# yet extracted while its raw file exists.
build_pending_requests <- function() {
  if (nrow(needed) == 0) {
    return(list())
  }
  existing_raw <- sub(
    paste0("\\.", raw_ext, "$"),
    "",
    list.files(output_dir, pattern = paste0("^", file_prefix, "_.*\\.", raw_ext, "$"))
  )
  existing_pts <- sub("\\.parquet$", "", list.files(parquet_points_dir, pattern = "\\.parquet$"))
  pending <- needed |>
    filter(!(stem %in% c(existing_raw, existing_pts)))
  message(sprintf(
    "%d requests to submit (%d already on disk).",
    nrow(pending),
    nrow(needed) - nrow(pending)
  ))
  # The UTCI timeseries endpoint expects `date` as a single-element array
  # (confirmed from its CDS API code sample); the ERA5-Land timeseries
  # endpoint expects it as a plain string.
  Map(
    function(lat, lon, target_file, from, to) {
      date_field <- sprintf("%s/%s", from, to)
      cds_request(
        location = list(latitude = lat, longitude = lon),
        date = if (dataset == "utci") list(date_field) else date_field,
        target = target_file
      )
    },
    pending$lat_snap,
    pending$lon_snap,
    pending$target_file,
    format(pending$from),
    format(pending$to)
  )
}

if (download) {
  base_request <- list(
    dataset_short_name = dataset_short_name,
    variable = variables,
    location = list(latitude = 0, longitude = 0), # dynamic
    date = "placeholder", # dynamic: the file's date range
    data_format = "csv",
    target = "placeholder.csv"
  )

  cds_request <- wf_archetype(
    base_request,
    dynamic_fields = c("location", "date", "target")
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
  # Only the files the planned work needs; older raw files left in
  # output_dir are not touched.
  raw_files <- file.path(output_dir, paste0(needed$stem, ".", raw_ext))
  raw_files <- raw_files[file.exists(raw_files)]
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
      # 24 rows per day of the file's own date range (base or one year)
      expected_rows = function(stem) {
        d <- point_file_dates(stem, date_start, base_date_end)
        expected_point_rows(d$from, d$to)
      }
    )
  })

  n_ok <- length(list.files(file.path(extract_log_dir, "processed")))
  n_fail <- length(list.files(file.path(extract_log_dir, "failed")))
  message(sprintf("Extraction done: %d processed, %d failed.", n_ok, n_fail))
} else {
  message("Skipping extraction. Set extract=TRUE to enable.")
}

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

  unique_stems <- needed$stem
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
          unlink(file.path(check_log_dir, "failed", paste0(stem, ".log")))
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
} else {
  message("Skipping check. Set check=TRUE to enable.")
}

message(sprintf(
  "Download/extract/check done for dataset '%s'. Join these grid points into the master parquet tables via scripts/02_build_master_parquet/02_insert_era5.R (or its analog).",
  dataset
))
message(sprintf("END %s", Sys.time()))
