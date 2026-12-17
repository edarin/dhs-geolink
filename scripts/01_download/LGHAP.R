# LGHAP Data Download and Climate Extraction
#
# Extracts daily LGHAP PM2.5 / AOD values (mean, min, max over each cluster's
# buffer) for the work items of psu_lghap_pm25 / psu_lghap_aod in
# logs/plan.json (run scripts/plan.R first). Each item gets one file per
# month in DATA_IN_FOLDER/LGHAP/monthly/lghap_<VAR>/:
#   <CountryName>_<YYYYMM>.parquet              a country's first file
#   <CountryName>_<YYYYMM>_<SurveyId>.parquet   a survey added later
#   <CountryName>_<YYYYMM>_y<year>.parquet      a year added later
# scripts/02_build_master_parquet/03_insert_lghap.R joins an item's monthly
# files into one segment of the table and records it in the manifest.
#
# Work is done one zip (one variable-month) at a time, in parallel:
#   1. find the month's daily .nc files: the extracted folder if complete,
#      else unzip, else download the zip first
#   2. read each day's raster once and extract it for every item that needs
#      the month
#   3. write one monthly file per item (temporary name, then moved into
#      place, so an existing file is always complete)
# A run that stops halfway can be run again: (month, item) pairs whose
# monthly file exists are skipped.
#
# Optional CLI arguments: variable (PM25, AOD or all) and comma-separated
# DHS country codes, e.g. Rscript LGHAP.R PM25 GN,KE

source(here::here("scripts/R/setup.R"))
source(here::here("scripts/R/lghap_download.R"))
source(here::here("scripts/R/daily_master_template.R"))
source(here::here("scripts/R/segments.R"))

load_env()

# Never delete zips or extracted .nc files (TRUE on the SEXRATIO drive, where
# they are kept for re-extraction). FALSE deletes a month's .nc files, and
# its zip, once every item of the month is written.
keep_sources <- TRUE

lghap_tables <- c(PM25 = "psu_lghap_pm25", AOD = "psu_lghap_aod")

cli_args <- commandArgs(trailingOnly = TRUE)
vars <- if (length(cli_args) >= 1 && toupper(cli_args[1]) != "ALL") {
  toupper(cli_args[1])
} else {
  names(lghap_tables)
}
stopifnot(all(vars %in% names(lghap_tables)))

lghap_dir <- file.path(Sys.getenv("DATA_IN_FOLDER"), "LGHAP")
monthly_base <- file.path(lghap_dir, "monthly")
logs_dir <- file.path(lghap_dir, "logs", "plan")

print_data_paths(
  Reads = c(
    "planned work" = here::here("logs", "plan.json"),
    "clusters" = file.path(db_dir(), "psu_metadata.parquet")
  ),
  Downloads = c(
    "monthly zips" = lghap_dir,
    "unzipped daily .nc files" = file.path(lghap_dir, "extracted")
  ),
  Writes = setNames(
    file.path(monthly_base, paste0("lghap_", vars)),
    rep("cluster values, one file per month", length(vars))
  ),
  Logs = logs_dir
)

# ── Planned work ──────────────────────────────────────────────────────────────

work <- bind_rows(lapply(vars, function(v) {
  w <- pending_work(lghap_tables[[v]])
  w$var <- rep(v, nrow(w))
  w
}))
if (length(cli_args) >= 2) {
  only_countries <- toupper(strsplit(cli_args[2], ",")[[1]])
  work <- work[work$country %in% only_countries, ]
}

dhs <- read_parquet(file.path(db_dir(), "psu_metadata.parquet"))

# Monthly files are named by country name, the warehouse by DHS code.
work$CountryName <- vapply(seq_len(nrow(work)), function(i) {
  nm <- unique(dhs$CountryName[dhs$file_source %in% work$units[[i]]])
  if (length(nm) != 1) {
    stop(sprintf(
      "%s: expected one country name for units %s, found %d",
      work$file[i],
      paste(work$units[[i]], collapse = ", "),
      length(nm)
    ))
  }
  nm
}, "")
work$key <- paste(work$var, work$country, work$tag, sep = "|")

message(sprintf(
  "%d file(s) to build: %s",
  nrow(work),
  paste(basename(work$file), collapse = ", ")
))

# One task per (item, month) whose monthly file does not exist yet.
tasks <- bind_rows(lapply(seq_len(nrow(work)), function(i) {
  w <- work[i, ]
  ym <- lghap_item_months(w$date_from, w$date_to)
  tibble(
    key = w$key,
    var = w$var,
    CountryName = w$CountryName,
    ym = ym,
    zip_name = sprintf("LGHAP.Global_%s.D001.M%s.zip", w$var, ym),
    monthly_file = lghap_monthly_file(
      monthly_base, w$var, w$CountryName, ym, w$tag
    )
  )
}))
if (nrow(tasks) > 0) {
  tasks <- tasks[!file.exists(tasks$monthly_file), ]
}

message(sprintf(
  "%d monthly file(s) to extract, from %d zip(s)",
  nrow(tasks),
  n_distinct(tasks$zip_name)
))

if (nrow(tasks) > 0) {
  # ── Buffers ─────────────────────────────────────────────────────────────────

  # Each item's clusters, buffered once: 2 km urban, 10 km rural.
  todo <- work[work$key %in% tasks$key, ]
  message("Buffering PSUs for ", nrow(todo), " item(s)...")
  psu_buffered_list <- lapply(seq_len(nrow(todo)), function(i) {
    pts <- dhs |> filter(file_source %in% todo$units[[i]])
    dhs_sf <- st_as_sf(pts, coords = c("LONGNUM", "LATNUM"), crs = 4326)
    buffer_psu(dhs_sf, todo$CountryName[i])
  })
  names(psu_buffered_list) <- todo$key

  # ── Zips ────────────────────────────────────────────────────────────────────

  # A month is read from its extracted folder if complete, else from its
  # zip; when neither is there (e.g. a year added since the first run), the
  # zip is downloaded.
  zip_names <- sort(unique(tasks$zip_name))
  extract_dirs <- file.path(
    lghap_dir,
    "extracted",
    tools::file_path_sans_ext(zip_names)
  )
  has_source <- file.exists(file.path(lghap_dir, zip_names)) |
    dir.exists(extract_dirs)
  if (any(!has_source)) {
    missing <- lapply(zip_names[!has_source], parse_lghap_zip_name)
    message("Downloading ", length(missing), " missing zip(s)...")
    records <- discover_lghap_records() |>
      filter(tempres == "daily" & global == TRUE)
    for (m in missing) {
      rec <- records |> filter(type == m$var, year == m$year)
      if (nrow(rec) != 1) {
        stop(sprintf(
          "No LGHAP Zenodo record for %s %s (found %d)",
          m$var,
          m$year,
          nrow(rec)
        ))
      }
      download_lghap_files(
        base_url = rec$url,
        type = m$var,
        year = m$year,
        months = as.integer(m$month)
      )
    }
  }

  # ── Process zip files in parallel ───────────────────────────────────────────

  zip_tasks <- split(tasks, tasks$zip_name)

  plan(multisession, workers = 5)

  results <- future_lapply(
    zip_tasks,
    function(zt) {
      zip_name <- zt$zip_name[1]
      zip_path <- file.path(lghap_dir, zip_name)
      parsed <- parse_lghap_zip_name(zip_name)
      var <- parsed$var
      year_month <- parsed$year_month

      # Collect log lines locally; message() is silently dropped in multisession.
      log_lines <- c(sprintf("items: %s", paste(zt$key, collapse = ", ")))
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

      finish <- function(status, nc_found, n_rows) {
        log("[%s] %s, %s rows written", zip_name, status, n_rows)
        write_lghap_log(
          file.path(logs_dir, status),
          zip_name,
          var,
          year_month,
          expected_days,
          nc_found,
          status,
          n_rows,
          log_lines
        )
        list(zip_name = zip_name, status = status, n_rows = n_rows)
      }

      expected_days <- as.integer(
        lubridate::days_in_month(as.Date(paste0(
          parsed$year,
          "-",
          parsed$month,
          "-01"
        )))
      )

      extract_dir <- file.path(
        lghap_dir,
        "extracted",
        tools::file_path_sans_ext(zip_name)
      )
      n_extracted <- length(list.files(
        extract_dir,
        pattern = "\\.nc$",
        recursive = TRUE
      ))

      if (n_extracted == expected_days) {
        log("[%s] already extracted, skipping unzip", zip_name)
      } else {
        # Verify the zip's file count before unzipping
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
        if (nc_found != expected_days) {
          log(
            "[%s] verify FAIL: expected %d, found %d",
            zip_name,
            expected_days,
            nc_found
          )
          return(finish("failed_verify", nc_found, NA_integer_))
        }
        log("[%s] verified %d/%d files", zip_name, nc_found, expected_days)
        if (!capture_msgs(extract_single_lghap_zip(zip_path, extract_dir))) {
          log("[%s] extraction failed", zip_name)
          return(finish("failed_extract", nc_found, NA_integer_))
        }
      }

      nc_files <- list.files(
        extract_dir,
        pattern = "\\.nc$",
        full.names = TRUE,
        recursive = TRUE
      )
      log("[%s] found %d nc files to process", zip_name, length(nc_files))
      if (length(nc_files) != expected_days) {
        return(finish("failed_extract", length(nc_files), NA_integer_))
      }

      # Load each raster once, extract all items from it, then discard it.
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
          item_days <- setNames(vector("list", nrow(zt)), zt$key)

          for (nc_file in nc_files) {
            date_str <- regmatches(
              basename(nc_file),
              regexpr("A\\d{8}", basename(nc_file))
            )
            date <- as.Date(sub("A", "", date_str), format = "%Y%m%d")
            r <- terra::rast(nc_file, drivers = "NETCDF", guessCRS = TRUE)

            for (k in zt$key) {
              item_days[[k]] <- c(
                item_days[[k]],
                list(extract_day(r, psu_buffered_list[[k]], date))
              )
            }
            rm(r)
          }

          # Check every item before writing any, then write one monthly
          # file per item.
          out <- lapply(seq_len(nrow(zt)), function(i) {
            k <- zt$key[i]
            day_results <- dplyr::bind_rows(item_days[[k]]) |>
              dplyr::mutate(variable = var, country = zt$CountryName[i]) |>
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
                k,
                n_min0
              ))
            }
            # One row per cluster x day x stat
            expected_rows <- nrow(psu_buffered_list[[k]]) * expected_days * 3
            if (nrow(day_results) != expected_rows) {
              stop(sprintf(
                "%s: expected %d rows, got %d",
                k,
                expected_rows,
                nrow(day_results)
              ))
            }
            day_results
          })

          for (i in seq_len(nrow(zt))) {
            f <- zt$monthly_file[i]
            dir.create(dirname(f), showWarnings = FALSE, recursive = TRUE)
            tmp <- file.path(dirname(f), paste0(".tmp_", basename(f)))
            arrow::write_parquet(out[[i]], tmp)
            if (!file.rename(tmp, f)) {
              stop("could not move ", tmp, " into place")
            }
            log("[%s] wrote %s", zip_name, basename(f))
            total_rows <- total_rows + nrow(out[[i]])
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

      if (isTRUE(process_ok) && !keep_sources) {
        capture_msgs(cleanup_lghap_extracted(extract_dir))
        if (file.exists(zip_path)) {
          file.remove(zip_path)
        }
        log("[%s] cleaned up extracted files and zip", zip_name)
      }

      finish(
        if (isTRUE(process_ok)) "processed" else "failed_process",
        length(nc_files),
        total_rows
      )
    },
    future.seed = TRUE,
    future.globals = list(
      parse_lghap_zip_name = parse_lghap_zip_name,
      extract_single_lghap_zip = extract_single_lghap_zip,
      cleanup_lghap_extracted = cleanup_lghap_extracted,
      extract_day = extract_day,
      write_lghap_log = write_lghap_log,
      psu_buffered_list = psu_buffered_list,
      lghap_dir = lghap_dir,
      logs_dir = logs_dir,
      keep_sources = keep_sources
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

  status <- vapply(results, function(r) r$status, "")
  message(sprintf(
    "\nParallel done: %d zip(s) processed, %d failed. Per-zip logs: %s",
    sum(status == "processed"),
    sum(status != "processed"),
    logs_dir
  ))
  if (any(status != "processed")) {
    message("Failed: ", paste(names(status)[status != "processed"], collapse = ", "))
  }
}

message(
  "Run scripts/02_build_master_parquet/03_insert_lghap.R to join the monthly ",
  "files into psu_lghap_pm25 / psu_lghap_aod."
)
