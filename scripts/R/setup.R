# Setup for the pipeline scripts (scripts/01_download .. 04_export).
#
# Every pipeline script starts with source(here::here("scripts/R/setup.R")).
# It:
#   1. attaches every package the pipeline uses (requirements.R; installs
#      missing ones),
#   2. loads the dhsgeolink package from this repo with devtools::load_all(),
#      internal helpers included (connect_dhs_geolink_db(), bin_variables, ...),
#   3. defines the pipeline-only helpers below.
# Other pipeline-only helpers live next to this file and are sourced by the
# scripts that need them. The package itself (R/) holds only what data users
# need.

source(here::here("requirements.R"))
devtools::load_all(here::here(), export_all = TRUE, helpers = FALSE, quiet = TRUE)

#' Load environment variables from the project's .env file
#'
#' Sets the variables in `.env` (repo root, see `.env.example`) with
#' [readRenviron()]. Must be called before anything that reads
#' `DATA_IN_FOLDER`, `DATA_OUT_FOLDER` or credentials. Values are not printed,
#' so secrets stay out of logs.
#'
#' @param path Path to the .env file. Defaults to `.env` at the repo root.
#' @return `TRUE` invisibly. Environment variables are set as a side effect.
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

#' Print where a script reads and writes its data
#'
#' Called near the top of every pipeline script, so the terminal (or log)
#' shows the actual folders of the run.
#'
#' @param ... Character vectors of paths, one argument per heading, e.g.
#'   `Reads = c("clusters" = "/path/a"), Writes = "/path/b"`. Names within a
#'   vector are shown as a description next to the path.
#' @return `NULL` invisibly.
print_data_paths <- function(...) {
  sections <- list(...)
  lines <- "Where the data is stored:"
  for (heading in names(sections)) {
    # DATA_IN_FOLDER may end with a slash: show a//b as a/b
    paths <- gsub("(?<=[^/:])/{2,}", "/", sections[[heading]], perl = TRUE)
    notes <- names(sections[[heading]])
    if (is.null(notes)) notes <- rep("", length(paths))
    lines <- c(
      lines,
      paste0("  ", heading, ":"),
      paste0("    ", paths, ifelse(nzchar(notes), paste0("  (", notes, ")"), ""))
    )
  }
  message(paste(lines, collapse = "\n"))
  invisible(NULL)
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
