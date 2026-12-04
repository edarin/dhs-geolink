source(here::here("requirements.R"))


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

#' Load environment variables from the project's .env file
#'
#' Sets the variables in `.env` (repo root, see `.env.example`) with
#' [readRenviron()]. Must be called before anything that reads
#' `DATA_IN_FOLDER`, `DATA_OUT_FOLDER` or credentials. Values are not printed,
#' so secrets stay out of logs.
#'
#' @param path Path to the .env file. Defaults to `.env` at the repo root.
#' @return `TRUE` invisibly. Environment variables are set as a side effect.
#' @export
load_env <- function(path = here::here(".env")) {
  if (!file.exists(path)) {
    stop(
      "No .env file found at ", path, ". Copy .env.example to .env and fill it in.",
      call. = FALSE
    )
  }
  readRenviron(path)
  message("Loaded environment variables from ", path)
  invisible(TRUE)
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
#' @param path A file path, a glob (containing `*`) matching multiple files,
#'   or a character vector of file paths.
#' @return Invisibly, `TRUE` if the view was created and `FALSE` if no
#'   readable files were found.
register_view <- function(con, name, path) {
  is_glob <- length(path) == 1 && grepl("\\*", path)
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
#' Works with both the full warehouse layout (`psu_era5_t2m/T2M_<CC>.parquet`)
#' and the Zenodo download (`scripts/04_export/zenodo_export.R`: per-record
#' folders such as `era5_t2m/T2M_<CC>.parquet`, or every file in one folder).
#' Each table is looked up in its warehouse location first; if nothing is
#' there, `db_dir` is searched recursively for its file-name pattern. File
#' names are unique per table (e.g. `^T2M_[A-Z]{2}` never matches
#' `br_dob_T2M_*` or `T2M_climatology_*`). The Zenodo copy has no
#' `psu_metadata` (DHS coordinates); use `psu_index` (DHSID, SurveyId,
#' file_source, DHSCLUST) to join to DHS recodes on SurveyId + v001.
#'
#' @param db_dir Path to the dhs_geolink_db folder, or to the folder holding
#'   the Zenodo download. Defaults to `DATA_OUT_FOLDER/dhs_geolink_db`.
#' @return An open duckdb connection with all available views registered.
#' @export
connect_dhs_geolink_db <- function(
  db_dir = file.path(Sys.getenv("DATA_OUT_FOLDER"), "dhs_geolink_db")
) {
  con <- DBI::dbConnect(duckdb::duckdb())

  # name = c(warehouse path relative to db_dir, file-name regex used when the
  # warehouse path has no files; NA = warehouse layout only).
  cc <- "_[A-Z]{2}\\.parquet$"
  tables <- list(
    psu_metadata = c("psu_metadata.parquet", "^psu_metadata\\.parquet$"),
    psu_index = c("psu_index.parquet", "^psu_index\\.parquet$"),
    survey_metadata = c("survey_metadata.parquet", "^survey_metadata\\.parquet$"),
    psu_era5_t2m = c("psu_era5_t2m/*.parquet", paste0("^T2M", cc)),
    psu_era5_tp = c("psu_era5_tp/*.parquet", paste0("^TP", cc)),
    psu_era5_utci = c("psu_era5_utci/*.parquet", paste0("^UTCI", cc)),
    psu_lghap_pm25 = c("psu_lghap_pm25/*.parquet", paste0("^PM25", cc)),
    psu_lghap_aod = c("psu_lghap_aod/*.parquet", paste0("^AOD", cc)),
    psu_t2m_climatology = c("psu_t2m_climatology/*.parquet", paste0("^T2M_climatology", cc)),
    psu_utci_climatology = c("psu_utci_climatology/*.parquet", paste0("^UTCI_climatology", cc)),
    # Zenodo ships the countries merged into psu_koppenGeiger.parquet.
    psu_koppenGeiger = c("psu_koppenGeiger/*.parquet", paste0("^(KG", cc, "|psu_koppenGeiger\\.parquet$)")),
    psu_koppenGeiger_frac = c("psu_koppenGeiger_frac/*.parquet", paste0("^KG_FRAC", cc)),
    koppenGeiger_metadata = c("koppenGeiger_metadata.parquet", "^koppenGeiger_metadata\\.parquet$"),
    br_dhs_dob = c("br_dhs_dob/*.parquet", NA),
    br_dob_pm25 = c("br_dob_pm25/*.parquet", NA),
    br_dob_t2m = c("br_dob_t2m/*.parquet", NA),
    br_dob_t2m_bins = c("br_dob_t2m_bins/*.parquet", NA),
    br_mob_t2m_bins = c("br_mob_t2m_bins/*.parquet", NA),
    br_dob_utci = c("br_dob_utci/*.parquet", NA),
    br_mob_utci = c("br_mob_utci/*.parquet", NA),
    br_dob_utci_bins = c("br_dob_utci_bins/*.parquet", NA),
    br_mob_utci_bins = c("br_mob_utci_bins/*.parquet", NA)
  )

  missing <- character(0)
  for (name in names(tables)) {
    path <- file.path(db_dir, tables[[name]][1])
    file_regex <- tables[[name]][2]
    found <- if (grepl("\\*", path)) Sys.glob(path) else path[file.exists(path)]
    if (length(found) == 0 && !is.na(file_regex)) {
      found <- list.files(db_dir, pattern = file_regex, recursive = TRUE, full.names = TRUE)
      if (length(found) > 0) path <- sort(found)
    }
    if (length(found) == 0) {
      missing <- c(missing, name)
      next
    }
    register_view(con, name, path)
  }
  if (length(missing) > 0) {
    message("Not available in ", db_dir, ": ", paste(missing, collapse = ", "))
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
