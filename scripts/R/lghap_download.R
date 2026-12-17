#' Discover LGHAP records in the Zenodo community
#'
#' Queries the Zenodo REST API (`GET /api/records/?communities=ecnu_lghap`)
#' and returns a named character vector mapping year to the record files base
#' URL. Use this to refresh the hardcoded fallback lookup when new years are
#' added upstream.
#'
#' @param community Zenodo community identifier.
#' @param token Optional Zenodo personal access token. Without a token the API
#'   caps `size` at 25; with a token it allows up to 100.
#' @return Named character vector: names are 4-digit year strings, values are
#'   `"https://zenodo.org/records/{id}/files"` URLs, sorted by year.
#' @export
discover_lghap_records <- function(
  community = "ecnu_lghap",
  token = NULL
) {
  if (!requireNamespace("jsonlite", quietly = TRUE)) {
    stop(
      "Package 'jsonlite' is required: install.packages('jsonlite')",
      call. = FALSE
    )
  }

  page_size <- if (is.null(token)) 25L else 100L
  all_records <- list()
  page <- 1L

  repeat {
    url <- sprintf(
      "https://zenodo.org/api/records/?communities=%s&size=%d&page=%d",
      community,
      page_size,
      page
    )
    resp <- tryCatch(
      jsonlite::fromJSON(url, simplifyVector = FALSE),
      error = function(e) {
        stop("Zenodo API request failed: ", e$message, call. = FALSE)
      }
    )

    hits <- resp$hits$hits
    if (length(hits) == 0L) {
      break
    }
    all_records <- c(all_records, hits)
    if (length(all_records) >= resp$hits$total) {
      break
    }
    page <- page + 1L
  }

  if (length(all_records) == 0L) {
    message("No records found in Zenodo community: ", community)
    return(setNames(character(0L), character(0L)))
  }

  parsed <- lapply(all_records, function(rec) {
    title <- rec$metadata$title
    if (is.null(title)) {
      return(NULL)
    }
    m <- regmatches(title, regexpr("\\b(20[0-2][0-9])\\b", title))
    if (length(m) == 0L) {
      return(NULL)
    }
    type <- if (grepl("AOD", title, ignore.case = TRUE)) {
      "AOD"
    } else if (grepl("PM25|PM2.5", title, ignore.case = TRUE)) {
      "PM25"
    } else {
      "Unknown"
    }
    tempres <- if (grepl("daily", title, ignore.case = TRUE)) {
      "daily"
    } else if (grepl("monthly", title, ignore.case = TRUE)) {
      "monthly"
    } else {
      "unknown"
    }
    global <- if (grepl("global", title, ignore.case = TRUE)) {
      TRUE
    } else {
      F
    }

    list(
      year = m,
      id = as.character(rec$id),
      title = title,
      type = type,
      tempres = tempres,
      global = global
    )
  })
  parsed <- Filter(Negate(is.null), parsed)

  if (length(parsed) == 0L) {
    warning(
      "Could not extract year from any record title in community: ",
      community
    )
    return(setNames(character(0L), character(0L)))
  }

  result <- tibble::tibble(
    year = vapply(parsed, `[[`, character(1L), "year"),
    id = vapply(parsed, `[[`, character(1L), "id"),
    type = vapply(parsed, `[[`, character(1L), "type"),
    title = vapply(parsed, `[[`, character(1L), "title"),
    tempres = vapply(parsed, `[[`, character(1L), "tempres"),
    global = vapply(parsed, `[[`, logical(1L), "global")
  ) %>%
    mutate(
      url = sprintf("https://zenodo.org/records/%s/files", id)
    ) %>%
    arrange(year)
}

#' Download LGHAP monthly archives
#'
#' Downloads the monthly LGHAP Global AOD archives from Zenodo into the
#' `LGHAP` subdirectory under `DATA_IN_FOLDER`.
#'
#' @param years Integer vector of years to download.
#' @param months Integer vector of months to download.
#' @param base_url Base Zenodo file URL.
#' @param timeout Download timeout in seconds.
#' @param max_retries Maximum number of retry attempts per file.
#' @return A named list with `downloaded`, `skipped`, and `failed` file paths.
#' @export
download_lghap_files <- function(
  base_url = NULL,
  type = NULL,
  year = NULL,
  months = 1:12,
  timeout = 1800,
  max_retries = 3
) {
  lghap_dir <- file.path(Sys.getenv("DATA_IN_FOLDER"), "LGHAP")

  if (!dir.exists(lghap_dir)) {
    dir.create(lghap_dir, recursive = TRUE, showWarnings = FALSE)
    message("Created directory: ", lghap_dir)
  }

  old_timeout <- getOption("timeout")
  on.exit(options(timeout = old_timeout), add = TRUE)
  options(timeout = timeout)

  month_ids <- as.vector(outer(year, sprintf("%02d", months), paste0))
  downloaded <- character()
  skipped <- character()
  failed <- character()

  for (month_id in month_ids) {
    filename <- paste0("LGHAP.Global_", type, ".D001.M", month_id, ".zip")
    url <- sprintf("%s/%s?download=1", base_url, filename)
    filepath <- file.path(lghap_dir, filename)

    if (file.exists(filepath)) {
      message("✓ Already downloaded: ", filename)
      skipped <- c(skipped, filepath)
      next
    }

    message(
      "Downloading: ",
      filename,
      " (large archive; may take a while - around 10 minutes)"
    )

    success <- FALSE
    for (retry_count in seq_len(max_retries)) {
      result <- tryCatch(
        {
          download.file(
            url = url,
            destfile = filepath,
            mode = "wb",
            quiet = FALSE,
            method = "libcurl"
          )
          TRUE
        },
        error = function(e) {
          message(
            "✗ Error downloading ",
            filename,
            " (attempt ",
            retry_count,
            "/",
            max_retries,
            "): ",
            e$message
          )
          FALSE
        }
      )

      if (isTRUE(result)) {
        message("✓ Successfully downloaded: ", filename)
        downloaded <- c(downloaded, filepath)
        success <- TRUE
        break
      }

      if (retry_count < max_retries) {
        message("Retrying in 10 seconds...")
        Sys.sleep(10)
      }
    }

    if (!success) {
      message(
        "✗ Failed to download ",
        filename,
        " after ",
        max_retries,
        " attempts"
      )
      if (file.exists(filepath)) {
        file.remove(filepath)
        message("  Removed partial download: ", filename)
      }
      failed <- c(failed, filepath)
    }
  }

  invisible(list(
    downloaded = downloaded,
    skipped = skipped,
    failed = failed,
    download_dir = lghap_dir
  ))
}

#' Parse variable, year, and month from an LGHAP zip filename
#'
#' @param zip_name Filename like "LGHAP.Global_AOD.D001.M202301.zip"
#' @return Named list with `var`, `year`, `month`, `year_month`
#' @export
parse_lghap_zip_name <- function(zip_name) {
  var <- regmatches(zip_name, regexpr("(AOD|PM25)", zip_name))
  ym <- sub("^M", "", regmatches(zip_name, regexpr("M\\d{6}", zip_name)))
  list(
    var = var,
    year = substr(ym, 1, 4),
    month = substr(ym, 5, 6),
    year_month = ym
  )
}

#' Verify an LGHAP zip contains the expected number of daily NetCDF files
#'
#' Reads only the zip central directory (fast, no decompression) and checks
#' that the number of `.nc` entries matches the days in the archive's month.
#'
#' @param zip_path Path to the zip file.
#' @return Logical TRUE if count matches, FALSE otherwise.
#' @export
verify_lghap_zip_count <- function(zip_path) {
  parsed <- parse_lghap_zip_name(basename(zip_path))
  expected <- as.integer(
    days_in_month(as.Date(paste0(parsed$year, "-", parsed$month, "-01")))
  )

  zip_info <- tryCatch(
    utils::unzip(zip_path, list = TRUE),
    error = function(e) {
      message("  Cannot read zip: ", e$message)
      NULL
    }
  )
  if (is.null(zip_info)) {
    return(FALSE)
  }

  nc_count <- sum(grepl("\\.nc$", zip_info$Name, ignore.case = TRUE))

  if (nc_count == expected) {
    message(sprintf(
      "  Verified: %s — %d/%d daily files",
      basename(zip_path),
      nc_count,
      expected
    ))
    TRUE
  } else {
    message(sprintf(
      "  WARNING: %s — expected %d files, found %d",
      basename(zip_path),
      expected,
      nc_count
    ))
    FALSE
  }
}

#' Extract a single LGHAP zip into a directory
#'
#' @param zip_path  Path to the zip file.
#' @param extract_dir Directory to extract into (created if absent).
#' @return Logical TRUE on success, FALSE on failure.
#' @export
extract_single_lghap_zip <- function(zip_path, extract_dir) {
  if (!dir.exists(extract_dir)) {
    dir.create(extract_dir, recursive = TRUE, showWarnings = FALSE)
  }

  message("  Extracting: ", basename(zip_path))

  ok <- tryCatch(
    {
      if (Sys.info()["sysname"] == "Windows") {
        res <- system2(
          "powershell",
          args = sprintf(
            "-NoProfile -Command \"Expand-Archive -Path '%s' -DestinationPath '%s' -Force\"",
            zip_path,
            extract_dir
          ),
          stdout = FALSE,
          stderr = FALSE
        )
        res == 0
      } else {
        res <- system2(
          "unzip",
          args = c("-q", "-o", shQuote(zip_path), "-d", shQuote(extract_dir)),
          stdout = FALSE,
          stderr = FALSE
        )
        res == 0
      }
    },
    error = function(e) {
      message("  Falling back to R unzip: ", e$message)
      tryCatch(
        {
          utils::unzip(zip_path, exdir = extract_dir)
          TRUE
        },
        error = function(e2) {
          message("  Failed: ", e2$message)
          FALSE
        }
      )
    }
  )

  if (isTRUE(ok)) {
    message("  Extracted to: ", extract_dir)
  } else {
    message("  Failed to extract: ", basename(zip_path))
  }
  isTRUE(ok)
}

#' Delete extracted LGHAP NetCDF files and their directory
#'
#' @param extract_dir Path to the directory containing extracted nc files.
#' @export
cleanup_lghap_extracted <- function(extract_dir) {
  if (!dir.exists(extract_dir)) {
    return(invisible(NULL))
  }
  nc_files <- list.files(
    extract_dir,
    pattern = "\\.nc$",
    full.names = TRUE,
    recursive = TRUE
  )
  if (length(nc_files) > 0) {
    file.remove(nc_files)
    message(
      "  Deleted ",
      length(nc_files),
      " nc files from: ",
      basename(extract_dir)
    )
  }
  unlink(extract_dir, recursive = TRUE)
  message("  Removed directory: ", extract_dir)
  invisible(NULL)
}

#' Write a per-zip completion log file
#'
#' Called by each worker when it finishes. Writes a plain-text file to
#' `logs_dir/{zip_stem}.log` with a structured header followed by the
#' detailed trace lines. Because each zip has a unique filename there is
#' no write collision between parallel workers.
#'
#' @param logs_dir    Directory that holds per-zip log files.
#' @param zip_name    Zip filename (basename only).
#' @param var         Variable (AOD or PM25).
#' @param year_month  6-digit year-month string.
#' @param expected_days Expected number of daily files in the zip.
#' @param nc_found    Actual nc file count found in the zip.
#' @param status      One of: processed, failed_verify, failed_extract,
#'   failed_process.
#' @param n_rows      Total rows written across all countries (NA if failed).
#' @param log_lines   Character vector of trace lines collected during processing.
#' @return Invisibly, the path of the written log file.
#' @export
write_lghap_log <- function(
  logs_dir,
  zip_name,
  var,
  year_month,
  expected_days,
  nc_found,
  status,
  n_rows = NA_integer_,
  log_lines = character()
) {
  dir.create(logs_dir, showWarnings = FALSE, recursive = TRUE)
  log_path <- file.path(
    logs_dir,
    paste0(tools::file_path_sans_ext(zip_name), ".log")
  )
  header <- c(
    paste0("zip: ", zip_name),
    paste0("var: ", var),
    paste0("year_month: ", year_month),
    paste0("expected_days: ", expected_days),
    paste0("nc_found: ", nc_found),
    paste0("status: ", status),
    paste0("n_rows: ", if (is.na(n_rows)) "NA" else as.character(n_rows)),
    paste0("timestamp: ", format(Sys.time(), "%Y-%m-%d %H:%M:%S")),
    "---"
  )
  writeLines(c(header, log_lines), log_path)
  invisible(log_path)
}

#' Check whether an LGHAP zip has already been successfully processed
#'
#' Reads the per-zip log file written by `write_lghap_log` and checks
#' for `status: processed` in the header.
#'
#' @param logs_dir Directory that holds per-zip log files.
#' @param zip_name Zip filename (basename only).
#' @return Logical TRUE if the zip's log file exists and records "processed".
#' @export
is_lghap_zip_processed <- function(logs_dir, zip_name) {
  log_path <- file.path(
    logs_dir,
    paste0(tools::file_path_sans_ext(zip_name), ".log")
  )
  if (!file.exists(log_path)) {
    return(FALSE)
  }
  lines <- tryCatch(readLines(log_path, warn = FALSE), error = function(e) {
    character()
  })
  any(lines == "status: processed")
}

#' Months of a work item, as "YYYYMM"
#'
#' LGHAP is extracted by month, so an item must start on the 1st of a month
#' and end on the last day of a month.
#'
#' @param date_from,date_to Dates of a work item (see pending_work()).
lghap_item_months <- function(date_from, date_to) {
  date_from <- as.Date(date_from)
  date_to <- as.Date(date_to)
  if (
    format(date_from, "%d") != "01" ||
      format(date_to + 1, "%d") != "01"
  ) {
    stop(
      "LGHAP work items must cover whole months, got ",
      date_from, "..", date_to,
      call. = FALSE
    )
  }
  format(seq(date_from, date_to, by = "month"), "%Y%m")
}

#' Path of a monthly LGHAP extraction file
#'
#' `<monthly_base>/lghap_<VAR>/<CountryName>_<YYYYMM>[_<tag>].parquet`: no tag
#' for a country's first file (the original full extraction), the work
#' item's tag (`GN2024DHS`, `y2026`) for later ones.
lghap_monthly_file <- function(monthly_base, var, country_name, ym, tag = NA) {
  file.path(
    monthly_base,
    paste0("lghap_", var),
    paste0(
      country_name, "_", ym,
      ifelse(is.na(tag), "", paste0("_", tag)),
      ".parquet"
    )
  )
}
