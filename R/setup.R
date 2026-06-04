source("requirements.R")


#' Get parquet directory from environment
#'
#' Returns the parquet root directory specified via `.env`/environment variable.
#'
#' @return Character scalar path to parquet root.
#' @export
get_parquet_dir <- function() {
  parquet_dir <- Sys.getenv("DHS_GEOLINK_PARQUET_DIR", unset = "")
  if (identical(parquet_dir, "")) {
    stop(
      "Set DHS_GEOLINK_PARQUET_DIR in your .env/environment before running parquet workflows.",
      call. = FALSE
    )
  }
  parquet_dir
}

#' Load environment variables from .env file
#' Reads key-value pairs from a .env file and sets them as environment variables.
#' The .env file should be in the working directory and contain lines in the format KEY=VALUE. Lines starting with # are treated as comments and ignored.
#' @return NULL. Environment variables are set as a side effect.
#' @export
#' @examples
#' # Assuming .env file contains:
#' #' # DATA_IN_FOLDER=/path/to/data
#' load_env()
#' #' # After running load_env(), you can access the environment variable:
#' data_in_folder <- Sys.getenv("DATA_IN_FOLDER")
#' print(data_in_folder) # Should print the value set in .env
#' #' # If .env file is missing, load_env() will throw an error:
#' # load_env() # Error: No .env file found. Please create one with DATA_IN_FOLDER defined.

#' Load environment variables
#' Reads the .env file and sets environment variables. Must be called before any other function that relies on environment variables.
#' @return NULL. Environment variables are set as a side effect.
load_env <- function() {
  env_file <- ".env"
  if (file.exists(env_file)) {
    lines <- readLines(env_file)
    for (line in lines) {
      # line=lines[1]
      # Skip empty lines and comments
      if (nzchar(line) && !startsWith(line, "#")) {
        # Parse key=value
        parts <- strsplit(line, "=", fixed = TRUE)[[1]] #
        if (length(parts) == 2) {
          key <- trimws(parts[1])
          value <- trimws(parts[2])
          # Remove quotes if present
          value <- gsub("^['\"]|['\"]$", "", value)
          print(paste("Setting environment variable:", key, "=", value))
          .Internal(Sys.setenv(key, value))
        }
      }
    }
  } else {
    stop(
      "No .env file found. Please create one with DATA_IN_FOLDER defined.",
      call. = FALSE
    )
  }
}

#' Extract LGHAP and ERA5-Land archives
#'
#' Unzips LGHAP (AOD, PM2.5) and/or ERA5-Land archives. When `exdir = NULL`
#' each archive is extracted into an `extracted/` subdirectory next to its
#' source file (`LGHAP/extracted/` or `ERA5/extracted/`).
#'
#' @param zip_files Character vector of zip file paths to extract.
#' @param exdir Directory where extracted contents should be written. If `NULL`
#'   (default), uses `extracted/` next to each source file.
#' @param overwrite Logical, whether to re-extract into existing folders.
#' @return A named list with `extracted`, `skipped`, and `failed` archive paths.
#' @export
extract_zip_files <- function(
  zip_files,
  exdir = NULL,
  overwrite = FALSE
) {
  extracted <- character()
  skipped <- character()
  failed <- character()

  for (zip_file in zip_files) {
    if (!file.exists(zip_file)) {
      message("✗ Missing zip file: ", zip_file)
      failed <- c(failed, zip_file)
      next
    }

    out_dir <- if (!is.null(exdir)) {
      exdir
    } else {
      file.path(dirname(zip_file), "extracted")
    }
    if (!dir.exists(out_dir)) {
      dir.create(out_dir, recursive = TRUE, showWarnings = FALSE)
      message("Created directory: ", out_dir)
    }

    archive_name <- tools::file_path_sans_ext(basename(zip_file))
    target_dir <- file.path(out_dir, archive_name)

    unzip_info <- tryCatch(
      utils::unzip(zip_file, list = TRUE),
      error = function(e) {
        message("✗ Failed to read zip contents: ", e$message)
        NULL
      }
    )

    if (
      dir.exists(target_dir) &&
        !is.null(unzip_info) &&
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

    message("Extracting: ", basename(zip_file), " -> ", target_dir)

    ok <- tryCatch(
      {
        if (Sys.info()["sysname"] == "Windows") {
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
        message("  Falling back to R's unzip: ", e$message)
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

  invisible(list(extracted = extracted, skipped = skipped, failed = failed))
}
