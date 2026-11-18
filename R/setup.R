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

#' Register a parquet file (or folder of per-country files) as a duckdb view
#'
#' A single file becomes a view directly; a folder of per-country files is
#' unioned together so it can be queried as one table. Per-country files can
#' be mid-write while an insert script is still running, so each file's
#' footer is checked before unioning - a partial file is excluded rather than
#' breaking the whole view.
#'
#' @param con A duckdb/DBI connection.
#' @param name View name to create.
#' @param path A file path, or a glob (containing `*`) matching multiple files.
#' @return Invisibly, `TRUE` if the view was created and `FALSE` if no
#'   readable files were found.
register_view <- function(con, name, path) {
  is_glob <- grepl("\\*", path)
  files <- if (is_glob) Sys.glob(path) else path[file.exists(path)]
  if (length(files) == 0) {
    message("Skipping '", name, "': no files found at ", path)
    return(invisible(FALSE))
  }

  valid <- vapply(
    files,
    function(f) {
      !inherits(
        tryCatch(
          arrow::read_parquet(f, as_data_frame = FALSE, col_select = character(0)),
          error = function(e) e
        ),
        "error"
      )
    },
    logical(1)
  )

  if (any(!valid)) {
    message(
      "Excluding unreadable file(s) from '",
      name,
      "': ",
      paste(basename(files[!valid]), collapse = ", ")
    )
  }
  files <- files[valid]
  if (length(files) == 0) {
    message("Skipping '", name, "': no readable files found at ", path)
    return(invisible(FALSE))
  }

  file_list <- paste0("'", files, "'", collapse = ", ")
  DBI::dbExecute(
    con,
    sprintf(
      "CREATE OR REPLACE VIEW %s AS SELECT * FROM read_parquet([%s], union_by_name = true)",
      name,
      file_list
    )
  )
  invisible(TRUE)
}

#' Connect to the dhs_geolink_db parquet warehouse
#'
#' Opens a duckdb connection and registers every known table in
#' `dhs_geolink_db` as a SQL view, ready to be queried with dbplyr
#' (`tbl(con, "psu_metadata")`, etc). Tables whose files aren't present yet
#' are silently skipped - check `dbListTables(con)` to see what's available.
#'
#' @param db_dir Path to the dhs_geolink_db folder. Defaults to
#'   `DATA_OUT_FOLDER/dhs_geolink_db`.
#' @return An open duckdb connection with all available views registered.
#' @export
connect_dhs_geolink_db <- function(
  db_dir = file.path(Sys.getenv("DATA_OUT_FOLDER"), "dhs_geolink_db")
) {
  con <- DBI::dbConnect(duckdb::duckdb())

  tables <- list(
    psu_metadata = file.path(db_dir, "psu_metadata.parquet"),
    survey_metadata = file.path(db_dir, "survey_metadata.parquet"),
    psu_era5_t2m = file.path(db_dir, "psu_era5_t2m", "*.parquet"),
    psu_era5_tp = file.path(db_dir, "psu_era5_tp", "*.parquet"),
    psu_lghap_pm25 = file.path(db_dir, "psu_lghap_pm25", "*.parquet"),
    psu_lghap_aod = file.path(db_dir, "psu_lghap_aod", "*.parquet"),
    br_dhs_dob = file.path(db_dir, "br_dhs_dob", "*.parquet"),
    br_dob_pm25 = file.path(db_dir, "br_dob_pm25", "*.parquet"),
    br_dob_t2m = file.path(db_dir, "br_dob_t2m", "*.parquet"),
    psu_t2m_climatology = file.path(db_dir, "psu_t2m_climatology", "*.parquet"),
    br_dob_t2m_bins = file.path(db_dir, "br_dob_t2m_bins", "*.parquet"),
    br_mob_t2m_bins = file.path(db_dir, "br_mob_t2m_bins", "*.parquet"),
    psu_era5_utci = file.path(db_dir, "psu_era5_utci", "*.parquet"),
    br_dob_utci = file.path(db_dir, "br_dob_utci", "*.parquet"),
    br_mob_utci = file.path(db_dir, "br_mob_utci", "*.parquet"),
    psu_utci_climatology = file.path(db_dir, "psu_utci_climatology", "*.parquet"),
    br_dob_utci_bins = file.path(db_dir, "br_dob_utci_bins", "*.parquet"),
    br_mob_utci_bins = file.path(db_dir, "br_mob_utci_bins", "*.parquet"),
    psu_koppenGeiger = file.path(db_dir, "psu_koppenGeiger", "*.parquet"),
    psu_koppenGeiger_frac = file.path(db_dir, "psu_koppenGeiger_frac", "*.parquet"),
    koppenGeiger_metadata = file.path(db_dir, "koppenGeiger_metadata.parquet")
  )

  for (name in names(tables)) {
    register_view(con, name, tables[[name]])
  }

  con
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

#' Replace a generated section of a markdown file
#'
#' Rewrites the lines between `<!-- <section>:start -->` and
#' `<!-- <section>:end -->` in `path` (typically README.md), so tables and
#' counts produced by a pipeline script stay in sync with the documentation.
#' Leaves the file untouched (with a warning) if the markers are missing.
#'
#' @param section Marker name, e.g. `"koppenGeiger_imputation"`.
#' @param lines Character vector of markdown lines to insert.
#' @param path File to update.
#' @return `TRUE` if the file was updated, invisibly.
update_readme_section <- function(section, lines, path = here::here("README.md")) {
  readme <- readLines(path, warn = FALSE, encoding = "UTF-8")
  start <- match(sprintf("<!-- %s:start -->", section), readme)
  end <- match(sprintf("<!-- %s:end -->", section), readme)
  if (is.na(start) || is.na(end) || end <= start) {
    warning(sprintf("Markers for '%s' not found in %s - not updated.", section, path))
    return(invisible(FALSE))
  }
  readme <- c(readme[seq_len(start)], lines, readme[end:length(readme)])
  writeLines(readme, path, useBytes = TRUE)
  invisible(TRUE)
}
