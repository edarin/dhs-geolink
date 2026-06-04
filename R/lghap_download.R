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
  data_in_folder <- get_data_in_folder()
  lghap_dir <- file.path(data_in_folder, "LGHAP")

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
