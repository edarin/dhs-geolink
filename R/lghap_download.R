#' Get the data input directory from the environment
#'
#' Returns the data input root directory specified via `.env`/environment
#' variable `DATA_IN_FOLDER`.
#'
#' @return Character scalar path to the data input root.
#' @export
get_data_in_folder <- function() {
  data_in_folder <- Sys.getenv("DATA_IN_FOLDER", unset = "")
  if (identical(data_in_folder, "")) {
    stop(
      "Set DATA_IN_FOLDER in your .env/environment before running LGHAP workflows.",
      call. = FALSE
    )
  }
  data_in_folder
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
  years = 2024,
  months = 1:12,
  base_url = "https://zenodo.org/records/15880928/files",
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

  month_ids <- as.vector(outer(years, sprintf("%02d", months), paste0))
  downloaded <- character()
  skipped <- character()
  failed <- character()

  for (month_id in month_ids) {
    filename <- sprintf("LGHAP.Global_AOD.D001.M%s.zip", month_id)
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

#' Extract LGHAP monthly archives
#'
#' Unzips LGHAP archives into a month-specific directory inside `exdir`.
#'
#' @param zip_files Character vector of zip file paths. If `NULL`, all LGHAP
#'   archives in `DATA_IN_FOLDER/LGHAP` are used.
#' @param exdir Directory where extracted contents should be written.
#' @param overwrite Logical, whether to re-extract into existing folders.
#' @return A named list with `extracted`, `skipped`, and `failed` archive paths.
#' @export
extract_lghap_files <- function(
  zip_files = NULL,
  exdir = NULL,
  overwrite = FALSE
) {
  data_in_folder <- get_data_in_folder()
  lghap_dir <- file.path(data_in_folder, "LGHAP")

  if (is.null(zip_files)) {
    zip_files <- list.files(
      lghap_dir,
      pattern = "^LGHAP\\.Global_AOD\\.D001\\.M[0-9]{6}\\.zip$",
      full.names = TRUE
    )
  }

  if (is.null(exdir)) {
    exdir <- file.path(lghap_dir, "extracted")
  }

  if (!dir.exists(exdir)) {
    dir.create(exdir, recursive = TRUE, showWarnings = FALSE)
    message("Created directory: ", exdir)
  }

  extracted <- character()
  skipped <- character()
  failed <- character()

  for (zip_file in zip_files) {
    # zip_file <- zip_files[2]
    if (!file.exists(zip_file)) {
      message("✗ Missing zip file: ", zip_file)
      failed <- c(failed, zip_file)
      next
    }

    archive_name <- tools::file_path_sans_ext(basename(zip_file))
    target_dir <- file.path(exdir, archive_name)

    unzip_info <- tryCatch(
      {
        utils::unzip(zip_file, list = TRUE)
      },
      error = function(e) {
        message("✗ Failed to read zip contents: ", e$message)
        NULL
      }
    )

    if (
      dir.exists(target_dir) &&
        length(list.files(target_dir, all.files = TRUE, recursive = TRUE)) ==
          nrow(unzip_info) &&
        !overwrite
    ) {
      message("✓ Already extracted: ", basename(zip_file))
      skipped <- c(skipped, zip_file)
      next
    }

    if (!dir.exists(target_dir)) {
      dir.create(target_dir, recursive = TRUE, showWarnings = FALSE)
    }

    message(
      "Extracting: ",
      basename(zip_file),
      " -> ",
      target_dir,
      " (large archive; may take a while)"
    )

    ok <- tryCatch(
      {
        # Try system unzip first (faster for large files)
        if (Sys.info()["sysname"] == "Windows") {
          # PowerShell's Expand-Archive is more efficient on Windows
          result <- system2(
            "powershell",
            args = sprintf(
              "-NoProfile -Command \"Expand-Archive -Path '%s' -DestinationPath '%s' -Force\"",
              zip_file,
              target_dir
            ),
            stdout = FALSE,
            stderr = FALSE
          )
          result == 0
        } else {
          # Unix-like systems: use unzip command
          result <- system2(
            "unzip",
            args = c("-q", "-o", shQuote(zip_file), "-d", shQuote(target_dir)),
            stdout = FALSE,
            stderr = FALSE
          )
          result == 0
        }
      },
      error = function(e) {
        message(
          "  Falling back to R's unzip method: ",
          e$message
        )
        # Fallback to utils::unzip
        tryCatch(
          {
            utils::unzip(zip_file, exdir = target_dir)
            TRUE
          },
          error = function(e2) {
            message("✗ Failed to extract: ", e2$message)
            FALSE
          }
        )
      }
    )

    if (isTRUE(ok)) {
      message("✓ Successfully extracted: ", basename(zip_file))
      extracted <- c(extracted, zip_file)
    } else {
      failed <- c(failed, zip_file)
    }
  }

  invisible(list(
    extracted = extracted,
    skipped = skipped,
    failed = failed,
    extract_dir = exdir
  ))
}
