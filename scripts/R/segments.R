# Segments: what the dhs_geolink_db warehouse already holds.
#
# A table folder may hold several parquet files ("segments") per country:
#   psu_era5_t2m/T2M_KE.parquet             first build (all clusters, all dates)
#   psu_era5_t2m/T2M_KE_KE2025DHS.parquet   a survey added later, all dates
#   psu_era5_t2m/T2M_KE_y2026.parquet       a year added later, all clusters
# Each (cluster, day) or (birth, window) lives in exactly one segment. New
# work is always written as a new segment: existing files are never rewritten.
#
# dhs_geolink_db/_segments.csv records what each segment covers, one row per
# (file, unit). A unit is what data is added by: a GPS file (`file_source`,
# one per survey) for cluster tables, a `SurveyId` for birth tables.
# Columns:
#   table, file          table name, file path relative to dhs_geolink_db
#   country              DHS country code
#   unit                 file_source or SurveyId
#   n                    clusters (cluster tables) or births (birth tables);
#                        0 = built, but no row qualified (birth tables only)
#   date_from, date_to   dates covered for this unit (daily tables only)
#   source_date_to       birth tables: last date of the exposure table when
#                        the segment was built; births whose window ends
#                        after it were not eligible then
#   built_at, git_commit when and from which commit; NA commit = registered
#                        after the fact by register_existing_segments.R
#   note
#
# Used by scripts/plan.R and scripts/register_existing_segments.R.

segment_cols <- c(
  "table", "file", "country", "unit", "n", "date_from", "date_to",
  "source_date_to", "built_at", "git_commit", "note"
)

#' Tables the pipeline builds, and how they depend on each other
#'
#' @return A tibble, one row per table, in build order:
#'   - `dir`, `prefix`: files are `<dir>/<prefix>_<CC>[_<tag>].parquet`
#'   - `kind`: `daily` (cluster x date), `static` (cluster only),
#'     `births_source` (DHS birth recode subsets) or `births` (birth-level
#'     exposure)
#'   - `unit`: the column coverage is tracked by
#'   - `source`: the scope.yml source of a daily table
#'   - `births_from`, `exposure`, `climatology`: inputs of birth tables
#'   - `script`: what (re)builds it, relative to scripts/
pipeline_tables <- function() {
  daily <- tibble::tribble(
    ~table,           ~prefix, ~source,      ~script,
    "psu_era5_t2m",   "T2M",   "era5",       "01_download/ECMWF.R (era5), 02_build_master_parquet/02_insert_era5.R era5",
    "psu_era5_tp",    "TP",    "era5",       "01_download/ECMWF.R (era5), 02_build_master_parquet/02_insert_era5.R era5",
    "psu_era5_utci",  "UTCI",  "utci",       "01_download/ECMWF.R (utci), 02_build_master_parquet/02_insert_era5.R utci",
    "psu_lghap_pm25", "PM25",  "lghap_pm25", "01_download/LGHAP.R, 02_build_master_parquet/03_insert_lghap.R",
    "psu_lghap_aod",  "AOD",   "lghap_aod",  "01_download/LGHAP.R, 02_build_master_parquet/03_insert_lghap.R"
  ) |>
    dplyr::mutate(kind = "daily", unit = "file_source")

  static <- tibble::tribble(
    ~table,                  ~prefix,            ~script,
    "psu_t2m_climatology",   "T2M_climatology",  "02_build_master_parquet/04_insert_climatology.R t2m",
    "psu_utci_climatology",  "UTCI_climatology", "02_build_master_parquet/04_insert_climatology.R utci",
    "psu_koppenGeiger",      "KG",               "02_build_master_parquet/05_insert_koppen_geiger.R",
    "psu_koppenGeiger_frac", "KG_FRAC",          "02_build_master_parquet/05_insert_koppen_geiger.R"
  ) |>
    dplyr::mutate(kind = "static", unit = "file_source")

  births_source <- tibble::tribble(
    ~table,       ~prefix, ~script,
    "br_dhs",     "BR",    "01_download/DHS_br.R",
    "br_dhs_dob", "BR",    "01_download/DHS_br.R"
  ) |>
    dplyr::mutate(kind = "births_source", unit = "SurveyId")

  exposure_of <- c(
    t2m = "psu_era5_t2m", tp = "psu_era5_tp", utci = "psu_era5_utci",
    pm25 = "psu_lghap_pm25"
  )
  births <- tidyr::expand_grid(
    window = c("dob", "mob"),
    var = names(exposure_of),
    bins = c(FALSE, TRUE)
  ) |>
    dplyr::filter(!bins | var %in% c("t2m", "utci")) |>
    dplyr::arrange(bins, window) |>
    dplyr::mutate(
      table = paste0("br_", window, "_", var, ifelse(bins, "_bins", "")),
      prefix = paste0("br_", window, "_", toupper(var), ifelse(bins, "_bins", "")),
      kind = "births",
      unit = "SurveyId",
      births_from = ifelse(window == "dob", "br_dhs_dob", "br_dhs"),
      exposure = unname(exposure_of[var]),
      climatology = ifelse(bins, paste0("psu_", var, "_climatology"), NA),
      script = sprintf(
        "03_extract_summarise/insert_br_%s_%s.R%s",
        window,
        ifelse(bins, "bins", "exposure"),
        ifelse(bins, paste0(" ", var), "")
      )
    ) |>
    dplyr::select(-window, -var, -bins)

  dplyr::bind_rows(daily, static, births_source, births) |>
    dplyr::mutate(dir = table) |>
    dplyr::select(
      table, dir, prefix, kind, unit, source, births_from, exposure,
      climatology, script
    )
}

#' Path of the warehouse root
db_dir <- function() {
  file.path(Sys.getenv("DATA_OUT_FOLDER"), "dhs_geolink_db")
}

#' Segment files of one table on disk
#'
#' @param tbl One row of [pipeline_tables()].
#' @return A tibble with `file` (relative to `db`), `path` and `country`.
#'   Folders and files of other tables (e.g. `_batches_tmp/`) are left out.
table_files <- function(tbl, db = db_dir()) {
  pattern <- sprintf("^%s_([A-Z]{2})(_[A-Za-z0-9]+)?\\.parquet$", tbl$prefix)
  f <- list.files(file.path(db, tbl$dir), pattern = pattern)
  tibble::tibble(
    file = file.path(tbl$dir, f),
    path = file.path(db, tbl$dir, f),
    country = sub(pattern, "\\1", f)
  )
}

#' Segment name for new work, e.g. `T2M_KE_KE2025DHS.parquet`
#'
#' @param tag Survey (`KE2025DHS`) or year (`y2026`); letters and digits only.
segment_file <- function(tbl, country, tag) {
  stopifnot(grepl("^[A-Za-z0-9]+$", tag))
  file.path(tbl$dir, sprintf("%s_%s_%s.parquet", tbl$prefix, country, tag))
}

segments_path <- function(db = db_dir()) file.path(db, "_segments.csv")

empty_segments <- function() {
  tibble::tibble(
    table = character(), file = character(), country = character(),
    unit = character(), n = integer(), date_from = as.Date(character()),
    date_to = as.Date(character()), source_date_to = as.Date(character()),
    built_at = character(), git_commit = character(), note = character()
  )
}

#' Read the segment manifest (empty if there is none yet)
read_segments <- function(db = db_dir()) {
  path <- segments_path(db)
  if (!file.exists(path)) {
    return(empty_segments())
  }
  readr::read_csv(
    path,
    col_types = readr::cols(
      n = readr::col_integer(),
      date_from = readr::col_date(),
      date_to = readr::col_date(),
      source_date_to = readr::col_date(),
      .default = readr::col_character()
    ),
    na = "NA"
  )
}

#' Write the segment manifest, replacing it in one step
write_segments <- function(segments, db = db_dir()) {
  segments <- segments[, segment_cols] |>
    dplyr::arrange(table, country, file, unit)
  path <- segments_path(db)
  tmp <- paste0(path, ".tmp")
  readr::write_csv(segments, tmp, na = "NA")
  if (!file.rename(tmp, path)) {
    stop("Could not replace ", path, call. = FALSE)
  }
  invisible(segments)
}

#' Record a finished segment in the manifest
#'
#' To be called by a build step once a segment file is complete. Replaces any
#' rows already recorded for the same file.
#'
#' @param coverage Data frame with `unit`, `n` and, for daily tables,
#'   `date_from`, `date_to` (as returned by [scan_segment()]).
record_segment <- function(
  table, file, country, coverage,
  source_date_to = NA, note = NA, db = db_dir()
) {
  rows <- tibble::as_tibble(coverage) |>
    dplyr::mutate(
      table = table, file = file, country = country,
      n = as.integer(n),
      date_from = as.Date(if ("date_from" %in% names(coverage)) date_from else NA),
      date_to = as.Date(if ("date_to" %in% names(coverage)) date_to else NA),
      source_date_to = as.Date(source_date_to),
      built_at = format(Sys.time(), "%Y-%m-%d %H:%M:%S"),
      git_commit = git_commit(),
      note = as.character(note)
    )
  # Build steps record from parallel workers: one at a time. The lock file is
  # on local disk (logs/), where file locks work; all workers of a step run
  # on the same machine.
  dir.create(here::here("logs"), showWarnings = FALSE)
  lock <- filelock::lock(here::here("logs", ".segments.lock"), timeout = 60000)
  if (is.null(lock)) {
    stop("Could not lock the segment manifest", call. = FALSE)
  }
  on.exit(filelock::unlock(lock), add = TRUE)
  segs <- read_segments(db) |> dplyr::filter(.data$file != !!file)
  write_segments(dplyr::bind_rows(segs, rows), db)
}

#' Path of a work item's output file, relative to the warehouse root
#'
#' A country's first file of a table has no tag (`T2M_GN.parquet`); later
#' ones are tagged by survey or year (`T2M_GN_GN2024DHS.parquet`).
work_file <- function(tbl, country, tag = NA) {
  if (is.na(tag)) {
    file.path(tbl$dir, sprintf("%s_%s.parquet", tbl$prefix, country))
  } else {
    segment_file(tbl, country, tag)
  }
}

#' Births that a longer exposure table may add to
#'
#' When an exposure table is extended, births near its old end can gain their
#' week 0 or month 0, and later ones become eligible. Births up to a month
#' before the old end are included, in case its last days had no data.
#'
#' @param old_end Last date of the exposure table before.
#' @return The earliest month of birth to look at, as a DHS century month code
#'   (to compare with b3).
topup_from_cmc <- function(old_end) {
  as.integer(
    (as.integer(format(old_end, "%Y")) - 1900L) * 12L +
      as.integer(format(old_end, "%m")) - 1L
  )
}

#' Move a finished file into place
#'
#' Build steps write to a temporary name next to the target, then move it, so
#' that an interrupted run never leaves a partial file at the real path.
move_into_place <- function(from, to) {
  if (!suppressWarnings(file.rename(from, to))) {
    # file.rename() fails across file systems
    if (!file.copy(from, to, overwrite = TRUE)) {
      stop("Could not move ", from, " to ", to, call. = FALSE)
    }
    file.remove(from)
  }
  invisible(to)
}

#' Read logs/plan.json, written by scripts/plan.R
#'
#' Stops if the plan is older than scope.yml or psu_metadata.parquet: run
#' plan.R again then.
read_plan <- function(path = here::here("logs", "plan.json"), db = db_dir()) {
  if (!file.exists(path)) {
    stop("No plan at ", path, ". Run Rscript scripts/plan.R first.",
      call. = FALSE
    )
  }
  plan <- jsonlite::read_json(path, simplifyVector = FALSE)
  created <- as.POSIXct(plan$created, tz = "")
  inputs <- c(
    here::here("scripts/config/scope.yml"),
    file.path(db, "psu_metadata.parquet")
  )
  newer <- inputs[file.mtime(inputs) > created]
  if (length(newer) > 0) {
    stop(
      "The plan (", plan$created, ") is older than ",
      paste(basename(newer), collapse = " and "),
      ". Run Rscript scripts/plan.R again.",
      call. = FALSE
    )
  }
  plan
}

#' Work left for one table, from the plan
#'
#' Items whose output file is already in the manifest are dropped, so a step
#' that stopped halfway can be run again and only does what is left.
#'
#' @param table Table name, e.g. `"psu_era5_t2m"`.
#' @return A tibble, one row per output file: `table`, `country`, `tag` (NA
#'   for a country's first file), `type` (`country`, `survey`, `dates` or
#'   `topup`),
#'   `units` (list of file_source / SurveyId), `date_from`, `date_to` (NA for
#'   static tables) and `file` (relative to the warehouse root).
pending_work <- function(table, plan = read_plan(), db = db_dir()) {
  p <- Filter(function(x) identical(x$table, table), plan$tables)
  items <- if (length(p) == 1) p[[1]]$work else list()
  if (length(items) == 0) {
    return(tibble::tibble(
      table = character(), country = character(), tag = character(),
      type = character(), units = list(), date_from = as.Date(character()),
      date_to = as.Date(character()), file = character()
    ))
  }
  out <- tibble::tibble(
    table = table,
    country = vapply(items, function(x) x$country, ""),
    tag = vapply(items, function(x) x$tag %||% NA_character_, ""),
    type = vapply(items, function(x) x$type, ""),
    units = lapply(items, function(x) unlist(x$units)),
    date_from = as.Date(vapply(items, function(x) x$date_from %||% NA_character_, "")),
    date_to = as.Date(vapply(items, function(x) x$date_to %||% NA_character_, "")),
    file = vapply(items, function(x) x$file, "")
  )
  out[!(out$file %in% read_segments(db)$file), ]
}

#' What one segment file covers, per unit
#'
#' Reads only the unit and cluster/birth key columns. For daily tables the
#' date range is the file's, from the parquet footer statistics, and is given
#' to every unit in the file: reading the date column itself is what makes a
#' scan slow (ERA5 stores it as text). This holds for files written by
#' 02_insert_era5.R and 03_insert_lghap.R, which keep every date for every
#' cluster (days without data as NULL values). Segments written later record
#' their own dates with record_segment() and are not scanned.
#'
#' @param con A DuckDB connection.
#' @param path Absolute path of the parquet file.
#' @param tbl One row of [pipeline_tables()].
#' @return A data frame with `unit`, `n`, and for daily tables `date_from`,
#'   `date_to`.
scan_segment <- function(con, path, tbl) {
  sql <- switch(
    tbl$kind,
    daily = "SELECT file_source AS unit, count(DISTINCT DHSID) AS n
             FROM read_parquet('%s') GROUP BY 1",
    static = "SELECT file_source AS unit, count(DISTINCT DHSID) AS n
              FROM read_parquet('%s') GROUP BY 1",
    births_source = "SELECT SurveyId AS unit, count(*) AS n
                     FROM read_parquet('%s') GROUP BY 1",
    births = "SELECT SurveyId AS unit, count(DISTINCT (caseid, bord)) AS n
              FROM read_parquet('%s') GROUP BY 1"
  )
  out <- DBI::dbGetQuery(con, sprintf(sql, path))
  out$n <- as.integer(out$n)
  if (tbl$kind == "daily") {
    dates <- DBI::dbGetQuery(con, sprintf(
      "SELECT min(stats_min) AS date_from, max(stats_max) AS date_to
       FROM parquet_metadata('%s') WHERE path_in_schema = 'date'",
      path
    ))
    out$date_from <- as.Date(dates$date_from)
    out$date_to <- as.Date(dates$date_to)
  }
  out
}

#' Current commit of the repository, or NA
git_commit <- function() {
  out <- tryCatch(
    system2(
      "git", c("-C", here::here(), "rev-parse", "--short", "HEAD"),
      stdout = TRUE, stderr = FALSE
    ),
    error = function(e) NA_character_,
    warning = function(w) NA_character_
  )
  if (length(out) == 1) out else NA_character_
}

#' Read scripts/config/scope.yml
read_scope <- function(path = here::here("scripts/config/scope.yml")) {
  scope <- yaml::read_yaml(path)
  for (s in names(scope$sources)) {
    for (f in intersect(
      c("date_start", "date_end", "base_date_end"),
      names(scope$sources[[s]])
    )) {
      scope$sources[[s]][[f]] <- as.Date(scope$sources[[s]][[f]])
    }
  }
  scope
}
