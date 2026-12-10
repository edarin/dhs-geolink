#' Default location of the dhs-geolink data
#'
#' Where [connect_dhs_geolink_db()] and [dhs_geolink_download()] look when no
#' folder is given. In order:
#' 1. the `DHSGEOLINK_DIR` environment variable, if set (e.g. in
#'    `~/.Renviron`: `DHSGEOLINK_DIR=/path/to/dhs-geolink-data`);
#' 2. `DATA_OUT_FOLDER/dhs_geolink_db`, the pipeline's own warehouse (set in
#'    the repository's `.env`).
#'
#' @return A path (character scalar). Errors if neither variable is set.
#' @examples
#' \dontrun{
#' Sys.setenv(DHSGEOLINK_DIR = "~/data/dhs-geolink")
#' dhs_geolink_dir()
#' }
#' @export
dhs_geolink_dir <- function() {
  dir <- Sys.getenv("DHSGEOLINK_DIR")
  if (nzchar(dir)) {
    return(path.expand(dir))
  }
  out <- Sys.getenv("DATA_OUT_FOLDER")
  if (nzchar(out)) {
    return(file.path(out, "dhs_geolink_db"))
  }
  stop(
    "No data folder given. Pass `db_dir`, or set DHSGEOLINK_DIR ",
    "(e.g. in ~/.Renviron) to the folder holding the dhs-geolink files.",
    call. = FALSE
  )
}

#' Connect to the dhs-geolink data
#'
#' Opens a DuckDB connection and registers every table found in `db_dir` as
#' a SQL view, ready to be queried with dplyr/dbplyr (`dplyr::tbl(con,
#' "psu_era5_t2m")`) or SQL (`DBI::dbGetQuery()`). Nothing is loaded into
#' memory: DuckDB reads the parquet files when a query runs. Tables whose
#' files aren't present are skipped and listed in a message; use
#' `DBI::dbListTables(con)` to see what is available.
#'
#' Works with two layouts:
#' - the Zenodo download ([dhs_geolink_download()]): one folder per record,
#'   e.g. `era5_t2m/T2M_<CC>.parquet`, or all files in one folder;
#' - the full warehouse built by the pipeline (`psu_era5_t2m/T2M_<CC>.parquet`,
#'   plus `psu_metadata`, climatologies and the `br_*` birth tables).
#'
#' Each table is looked up in its warehouse location first. If nothing is
#' there, `db_dir` is searched recursively for the table's file names (e.g.
#' `T2M_<CC>.parquet` for `psu_era5_t2m`, which never matches `br_dob_T2M_*`
#' or `T2M_climatology_*`).
#'
#' The Zenodo copy has no `psu_metadata` (DHS cluster coordinates). Use
#' `psu_index` (`DHSID`, `SurveyId`, `file_source`, `DHSCLUST`) to join DHS
#' recode data on `SurveyId` and `v001 = DHSCLUST`.
#'
#' A file that is still being written (no parquet footer yet) is left out of
#' its view with a message, rather than breaking the whole table.
#'
#' @param db_dir Folder holding the data. Defaults to [dhs_geolink_dir()].
#' @return An open DuckDB connection (a `DBIConnection`). Close it with
#'   `DBI::dbDisconnect(con, shutdown = TRUE)`.
#' @examples
#' \dontrun{
#' con <- connect_dhs_geolink_db("~/data/dhs-geolink")
#' DBI::dbListTables(con)
#' dplyr::tbl(con, "psu_era5_t2m") |>
#'   dplyr::filter(DHSID == "KE201400000001", stat == "max")
#' DBI::dbDisconnect(con, shutdown = TRUE)
#' }
#' @export
connect_dhs_geolink_db <- function(db_dir = dhs_geolink_dir()) {
  if (!dir.exists(db_dir)) {
    stop("Folder not found: ", db_dir, call. = FALSE)
  }
  con <- DBI::dbConnect(duckdb::duckdb())

  missing <- character(0)
  for (name in names(dhs_geolink_tables)) {
    path <- file.path(db_dir, dhs_geolink_tables[[name]][1])
    file_regex <- dhs_geolink_tables[[name]][2]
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

# Known tables: name = c(warehouse path relative to db_dir, file-name regex
# used when the warehouse path has no files; NA = warehouse layout only).
cc_suffix <- "_[A-Z]{2}\\.parquet$"
dhs_geolink_tables <- list(
  psu_metadata = c("psu_metadata.parquet", "^psu_metadata\\.parquet$"),
  psu_index = c("psu_index.parquet", "^psu_index\\.parquet$"),
  survey_metadata = c("survey_metadata.parquet", "^survey_metadata\\.parquet$"),
  psu_era5_t2m = c("psu_era5_t2m/*.parquet", paste0("^T2M", cc_suffix)),
  psu_era5_tp = c("psu_era5_tp/*.parquet", paste0("^TP", cc_suffix)),
  psu_era5_utci = c("psu_era5_utci/*.parquet", paste0("^UTCI", cc_suffix)),
  psu_lghap_pm25 = c("psu_lghap_pm25/*.parquet", paste0("^PM25", cc_suffix)),
  psu_lghap_aod = c("psu_lghap_aod/*.parquet", paste0("^AOD", cc_suffix)),
  psu_t2m_climatology = c("psu_t2m_climatology/*.parquet", paste0("^T2M_climatology", cc_suffix)),
  psu_utci_climatology = c("psu_utci_climatology/*.parquet", paste0("^UTCI_climatology", cc_suffix)),
  # Zenodo ships the countries merged into psu_koppenGeiger.parquet.
  psu_koppenGeiger = c(
    "psu_koppenGeiger/*.parquet",
    paste0("^(KG", cc_suffix, "|psu_koppenGeiger\\.parquet$)")
  ),
  psu_koppenGeiger_frac = c("psu_koppenGeiger_frac/*.parquet", paste0("^KG_FRAC", cc_suffix)),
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

#' Register parquet files as one DuckDB view
#'
#' A single file becomes a view directly; several files (a glob or a vector
#' of paths) are unioned by column name. Files without a readable parquet
#' footer (e.g. still being written by a pipeline script) are left out.
#'
#' @param con A DuckDB connection.
#' @param name View name to create.
#' @param path A file path, a glob (containing `*`), or a vector of paths.
#' @return Invisibly, `TRUE` if the view was created, `FALSE` if no readable
#'   files were found.
#' @keywords internal
#' @noRd
register_view <- function(con, name, path) {
  is_glob <- length(path) == 1 && grepl("\\*", path)
  files <- if (is_glob) Sys.glob(path) else path[file.exists(path)]
  if (length(files) == 0) {
    message("Skipping '", name, "': no files found at ", path)
    return(invisible(FALSE))
  }

  valid <- vapply(files, function(f) parquet_readable(con, f), logical(1))
  if (any(!valid)) {
    message(
      "Excluding unreadable file(s) from '", name, "': ",
      paste(basename(files[!valid]), collapse = ", ")
    )
  }
  files <- files[valid]
  if (length(files) == 0) {
    message("Skipping '", name, "': no readable files found at ", path)
    return(invisible(FALSE))
  }

  DBI::dbExecute(
    con,
    sprintf(
      "CREATE OR REPLACE VIEW %s AS SELECT * FROM read_parquet([%s], union_by_name = true)",
      DBI::dbQuoteIdentifier(con, name),
      paste(DBI::dbQuoteString(con, files), collapse = ", ")
    )
  )
  invisible(TRUE)
}

# TRUE if DuckDB can read the parquet footer of `path`.
parquet_readable <- function(con, path) {
  sql <- sprintf(
    "SELECT num_rows FROM parquet_file_metadata(%s)",
    DBI::dbQuoteString(con, path)
  )
  !inherits(tryCatch(DBI::dbGetQuery(con, sql), error = function(e) e), "error")
}
