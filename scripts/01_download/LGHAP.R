# LGHAP Data Download and Climate Extraction
# Downloads LGHAP monthly archives, processes them one zip at a time:
#   1. verify file count matches days in month
#   2. extract nc files
#   3. extract daily values for all DHS countries
#   4. delete nc files to free storage
#   5. log progress
# Writes one parquet per country per month to DATA_IN_FOLDER/LGHAP/monthly.
# Joining those monthly files into the lghap_pm25/lghap_aod master parquet
# tables is scripts/02_build_master_parquet/03_insert_lghap.R.

source(here::here("scripts/R/setup.R"))
source(here::here("scripts/R/lghap_download.R"))
source(here::here("scripts/R/daily_master_template.R"))

load_env()

download <- FALSE
sexratio_drive <- T

# One-off re-run for countries that gained a new survey after the original
# full extraction (e.g. Ethiopia's 2024/2025 survey, DHSID prefix ET2024).
# NULL processes every country as usual, using the normal log-based skip.
# When set, the "already done" check below instead looks at whether the
# country's existing monthly file already contains new_survey_prefix, since
# every zip is already logged as "processed" from the original full run
# and would otherwise be skipped entirely.
countries_filter <- "Ethiopia"
new_survey_prefix <- "ET2024"

if (sexratio_drive) {
  Sys.setenv(DATA_IN_FOLDER = "/mnt/ndph/SEXRATIO/data/in")
}

# ── Zip files ─────────────────────────────────────────────────────────────────

if (download) {
  lghap_metadata <- discover_lghap_records()
  lghap_download_meta <- lghap_metadata |>
    filter(tempres == "daily" & global == TRUE)

  download_result <- lapply(seq_len(nrow(lghap_download_meta)), function(i) {
    rec <- lghap_download_meta[i, ]
    message(sprintf(
      "Processing record %d/%d: %s",
      i,
      nrow(lghap_download_meta),
      rec$title
    ))
    download_lghap_files(base_url = rec$url, type = rec$type, year = rec$year)
  })
  zip_files <- unlist(lapply(download_result, `[[`, "downloaded"))
} else {
  message("Skipping download. Set download=TRUE to enable.")
  zip_files <- list.files(
    file.path(Sys.getenv("DATA_IN_FOLDER"), "LGHAP"),
    pattern = "^LGHAP\\.Global_(AOD|PM25)\\.D001\\.M[0-9]{6}\\.zip$",
    full.names = TRUE
  )
}

message("Zip files to process: ", length(zip_files))

# ── DHS points ────────────────────────────────────────────────────────────────

dhs <- read_parquet(
  file.path(
    Sys.getenv("DATA_OUT_FOLDER"),
    "dhs_geolink_db",
    "psu_metadata.parquet"
  )
)
message(
  nrow(dhs),
  " DHS clusters across ",
  n_distinct(dhs$DHS_CountryCode),
  " countries"
)

countries <- sort(unique(dhs$CountryName))

if (!is.null(countries_filter)) {
  countries <- intersect(countries, countries_filter)
}

# Precompute buffered PSUs for all countries once (expensive, do it once)
message("Buffering PSUs for ", length(countries), " countries...")
psu_buffered_list <- lapply(countries, function(country) {
  dhs_country <- dhs |> filter(CountryName == country)
  dhs_sf <- st_as_sf(dhs_country, coords = c("LONGNUM", "LATNUM"), crs = 4326)
  buffer_psu(dhs_sf, country)
})
names(psu_buffered_list) <- countries

# ── Progress log ──────────────────────────────────────────────────────────────

# Each worker writes a per-zip plain-text log file here when it finishes.
# Inspect this directory any time during the run to see what has completed.
logs_dir <- file.path(
  Sys.getenv("DATA_IN_FOLDER"),
  "LGHAP",
  "logs",
  "processed"
)

monthly_base <- file.path(Sys.getenv("DATA_IN_FOLDER"), "LGHAP", "monthly")

if (!is.null(countries_filter)) {
  # Every zip is already logged as "processed" from the original full run,
  # so the log-based skip below would exclude everything. Instead, check
  # the filtered country's own monthly output: a zip still needs (re)work
  # if that file is missing or doesn't yet contain new_survey_prefix.
  message(sprintf(
    "countries_filter active (%s) — checking existing monthly files for %s",
    paste(countries_filter, collapse = ", "),
    new_survey_prefix
  ))
  needs_rerun <- vapply(zip_files, function(zip_path) {
    parsed <- parse_lghap_zip_name(basename(zip_path))
    out_file <- file.path(
      monthly_base,
      paste0("lghap_", parsed$var),
      paste0(countries_filter[1], "_", parsed$year_month, ".parquet")
    )
    if (!file.exists(out_file)) {
      return(TRUE)
    }
    d <- tryCatch(
      arrow::read_parquet(out_file, col_select = "DHSID"),
      error = function(e) NULL
    )
    is.null(d) || !any(substr(d$DHSID, 1, 6) == new_survey_prefix)
  }, logical(1))
  to_process <- zip_files[needs_rerun]
} else {
  files_processed <- list.files(
    logs_dir,
    pattern = "^LGHAP\\.Global_(AOD|PM25)\\.D001\\.M[0-9]{6}\\.log$",
    full.names = TRUE
  )

  files_processed <- sapply(files_processed, function(f) {
    f_ <- sub("\\.log$", ".zip", basename(f))
    f_ <- file.path(dirname(zip_files[1]), f_)
    return(f_)
  })
  # Pre-filter: exclude zips whose log file already records "status: processed"
  to_process <- zip_files[
    !zip_files %in% files_processed
  ]
}

message(
  "Already done: ",
  length(zip_files) - length(to_process),
  "/",
  length(zip_files),
  " — queuing ",
  length(to_process),
  " zips"
)

# ── Process zip files in parallel ─────────────────────────────────────────────

if (length(to_process) > 0) {
  plan(multisession, workers = 5)

  results <- future_lapply(
    to_process,
    function(zip_path) {
      zip_name <- basename(zip_path)
      parsed <- parse_lghap_zip_name(zip_name)
      var <- parsed$var
      year_month <- parsed$year_month

      # Collect log lines locally; message() is silently dropped in multisession.
      # The log file written at the end of each worker is immediately visible on
      # the filesystem — check logs_dir any time to see which zips have finished.
      log_lines <- character()
      log <- function(fmt, ...) log_lines <<- c(log_lines, sprintf(fmt, ...))

      capture_msgs <- function(expr) {
        withCallingHandlers(expr, message = function(m) {
          log_lines <<- c(
            log_lines,
            trimws(conditionMessage(m), which = "right")
          )
          invokeRestart("muffleMessage")
        })
      }

      # Verify file count
      expected_days <- as.integer(
        lubridate::days_in_month(as.Date(paste0(
          parsed$year,
          "-",
          parsed$month,
          "-01"
        )))
      )
      zip_info <- tryCatch(
        utils::unzip(zip_path, list = TRUE),
        error = function(e) {
          log("[%s] cannot read zip: %s", zip_name, e$message)
          NULL
        }
      )
      nc_found <- if (!is.null(zip_info)) {
        sum(grepl("\\.nc$", zip_info$Name, ignore.case = TRUE))
      } else {
        0L
      }

      if (is.null(zip_info) || nc_found != expected_days) {
        log(
          "[%s] verify FAIL: expected %d, found %d",
          zip_name,
          expected_days,
          nc_found
        )
        write_lghap_log(
          logs_dir,
          zip_name,
          var,
          year_month,
          expected_days,
          nc_found,
          "failed_verify",
          NA_integer_,
          log_lines
        )
        return(list(
          zip_name = zip_name,
          status = "failed_verify",
          n_rows = NA_integer_
        ))
      }
      log("[%s] verified %d/%d files", zip_name, nc_found, expected_days)

      # Extract zip to a per-zip temp dir (skip if already extracted)
      extract_dir <- file.path(
        dirname(zip_path),
        "extracted",
        tools::file_path_sans_ext(zip_name)
      )
      already_extracted <- dir.exists(extract_dir) &&
        length(list.files(extract_dir, pattern = "\\.nc$", recursive = TRUE)) ==
          nc_found

      if (already_extracted) {
        log("[%s] already extracted — skipping unzip", zip_name)
      } else {
        extract_ok <- capture_msgs(extract_single_lghap_zip(
          zip_path,
          extract_dir
        ))
        if (!extract_ok) {
          log("[%s] extraction failed", zip_name)
          write_lghap_log(
            logs_dir,
            zip_name,
            var,
            year_month,
            expected_days,
            nc_found,
            "failed_extract",
            NA_integer_,
            log_lines
          )
          return(list(
            zip_name = zip_name,
            status = "failed_extract",
            n_rows = NA_integer_
          ))
        }
      }

      nc_files <- list.files(
        extract_dir,
        pattern = "\\.nc$",
        full.names = TRUE,
        recursive = TRUE
      )
      log("[%s] found %d nc files to process", zip_name, length(nc_files))

      # Load each raster once, extract all countries from it, then discard it.
      #
      # Every warning raised while reading/extracting is promoted to an
      # error, failing the month. terra/GDAL reports an HDF5 chunk read
      # failure (e.g. a transient network-drive I/O error) only as a
      # warning and fills the unread area with 0, which silently corrupted
      # 12 PM2.5 country-months before this guard (see
      # fix_lghap_pm25_bad_reads.R). A clean read raises no warnings.
      total_rows <- 0L
      process_ok <- tryCatch(
        withCallingHandlers({
          country_days <- vector("list", length(countries))
          names(country_days) <- countries

          for (nc_file in nc_files) {
            date_str <- regmatches(
              basename(nc_file),
              regexpr("A\\d{8}", basename(nc_file))
            )
            date <- as.Date(sub("A", "", date_str), format = "%Y%m%d")
            r <- terra::rast(nc_file, drivers = "NETCDF", guessCRS = TRUE)

            for (country in countries) {
              country_days[[country]] <- c(
                country_days[[country]],
                list(extract_day(r, psu_buffered_list[[country]], date))
              )
            }
            rm(r)
          }

          # Write one parquet per country for this month
          monthly_dir <- file.path(monthly_base, paste0("lghap_", var))
          dir.create(monthly_dir, showWarnings = FALSE, recursive = TRUE)

          for (country in countries) {
            day_results <- dplyr::bind_rows(country_days[[country]]) |>
              dplyr::mutate(variable = var, country = country) |>
              dplyr::select(
                country,
                DHSID,
                file_source,
                date,
                variable,
                stat,
                value
              )

            # Second line of defence: LGHAP values are never exactly 0
            # (NoData is 32767), so a min = 0 cluster-day means part of the
            # buffer was read as zeros.
            n_min0 <- sum(day_results$stat == "min" & day_results$value %in% 0)
            if (n_min0 > 0) {
              stop(sprintf(
                "%s: %d cluster-days with min = 0 (bad raster read)",
                country,
                n_min0
              ))
            }

            arrow::write_parquet(
              day_results,
              file.path(
                monthly_dir,
                paste0(country, "_", year_month, ".parquet")
              )
            )
            total_rows <- total_rows + nrow(day_results)
          }

          TRUE
        }, warning = function(w) {
          stop("warning promoted to error: ", conditionMessage(w))
        }),
        error = function(e) {
          log("[%s] ERROR in raster/extract: %s", zip_name, conditionMessage(e))
          FALSE
        }
      )

      if (isTRUE(process_ok) && !sexratio_drive) {
        capture_msgs(cleanup_lghap_extracted(extract_dir))
        log("[%s] cleaned up extracted files", zip_name)
      } else {
        log("[%s] keeping extracted files for retry/inspection", zip_name)
      }
      expected_clusters <- sum(vapply(psu_buffered_list, nrow, integer(1L)))
      extract_ok <- ifelse(
        total_rows == expected_clusters * expected_days * 3,
        T,
        F
      )
      if (!extract_ok) {
        log(
          "[%s] WARNING: expected %d total rows, but wrote %d",
          zip_name,
          expected_clusters * expected_days * 3,
          total_rows
        )
      }

      status <- if (isTRUE(process_ok) & extract_ok) {
        if (!sexratio_drive) {
          file.remove(zip_path)
        }
        "processed"
      } else {
        "failed_process"
      }
      log("[%s] %s — %d rows written", zip_name, status, total_rows)
      dir.create(
        file.path(logs_dir, status),
        showWarnings = FALSE,
        recursive = TRUE
      )

      # Write log file — immediately visible on the filesystem

      write_lghap_log(
        file.path(logs_dir, status),
        zip_name,
        var,
        year_month,
        expected_days,
        nc_found,
        status,
        total_rows,
        log_lines
      )

      list(zip_name = zip_name, status = status, n_rows = total_rows)
    },
    future.globals = list(
      parse_lghap_zip_name = parse_lghap_zip_name,
      extract_single_lghap_zip = extract_single_lghap_zip,
      cleanup_lghap_extracted = cleanup_lghap_extracted,
      extract_day = extract_day,
      write_lghap_log = write_lghap_log,
      psu_buffered_list = psu_buffered_list,
      countries = countries,
      monthly_base = monthly_base,
      logs_dir = logs_dir,
      sexratio_drive = sexratio_drive
    ),
    future.packages = c(
      "arrow",
      "dplyr",
      "tidyr",
      "sf",
      "terra",
      "exactextractr",
      "lubridate"
    )
  )

  plan(sequential)

  n_ok <- sum(vapply(results, function(r) r$status == "processed", logical(1)))
  n_fail <- sum(vapply(
    results,
    function(r) r$status != "processed",
    logical(1)
  ))
  message(sprintf(
    "\nParallel done: %d processed, %d failed. Per-zip logs: %s",
    n_ok,
    n_fail,
    logs_dir
  ))
}

message(
  "Download/extract done. Run scripts/02_build_master_parquet/03_insert_lghap.R ",
  "to join the monthly per-country files into the lghap_pm25/lghap_aod master parquet tables."
)
