# Record the tables already in dhs_geolink_db in the segment manifest
# (dhs_geolink_db/_segments.csv, see scripts/R/segments.R).
#
# Run once, so that scripts/plan.R knows what is already built. It only reads
# the parquet files (the unit, cluster/birth and date columns) and writes the
# manifest: no table is changed.
#
#   Rscript scripts/register_existing_segments.R                 # every table
#   Rscript scripts/register_existing_segments.R --tables psu_era5_t2m,br_dhs
#   Rscript scripts/register_existing_segments.R --countries KE,UG --dry-run
#
# Options:
#   --tables a,b      only these tables (names as in pipeline_tables())
#   --countries KE,UG only these countries
#   --threads N       DuckDB threads (default 2: it shares the disk with
#                     whatever else is running)
#   --rescan          scan files already in the manifest again
#   --dry-run         print what would be recorded, write nothing
#
# Takes about an hour for the whole warehouse (the three ERA5 tables are
# 60 GB each). Resumable: the manifest is written after each table, and
# files already recorded are skipped unless --rescan.
#
# Birth tables: a survey that is in the birth source (br_dhs or br_dhs_dob)
# but has no row in the country's output file is recorded with n = 0 ("built,
# no birth qualified"). That assumes the existing birth tables were built for
# every survey in their source, which is true after a complete
# rerun_birth_tables.sh. Birth tables are skipped while an insert_br_* script
# is running, since their files are then incomplete.

source(here::here("scripts/R/setup.R"))
source(here::here("scripts/R/segments.R"))
load_env()

# --- Arguments ---------------------------------------------------------------

args <- commandArgs(trailingOnly = TRUE)
arg_value <- function(name, default = NULL) {
  i <- match(name, args)
  if (is.na(i)) {
    return(default)
  }
  if (i == length(args)) stop(name, " needs a value", call. = FALSE)
  args[i + 1]
}
split_arg <- function(x) if (is.null(x) || x == "") NULL else strsplit(x, ",")[[1]]

only_tables <- split_arg(arg_value("--tables"))
only_countries <- split_arg(toupper(arg_value("--countries", "")))
if (length(only_countries) == 0) only_countries <- NULL
threads <- as.integer(arg_value("--threads", "2"))
rescan <- "--rescan" %in% args
dry_run <- "--dry-run" %in% args

db <- db_dir()
tables <- pipeline_tables()
if (!is.null(only_tables)) {
  unknown <- setdiff(only_tables, tables$table)
  if (length(unknown) > 0) {
    stop("Unknown table(s): ", paste(unknown, collapse = ", "), call. = FALSE)
  }
  tables <- tables[tables$table %in% only_tables, ]
}

# A birth table whose script is running right now is being rewritten: skip
# it (e.g. "insert_br_dob_bins.R t2m" -> br_dob_t2m_bins).
running <- suppressWarnings(system2("ps", c("-eo", "args"), stdout = TRUE))
running <- grep("insert_br_.*\\.R", running, value = TRUE)
being_built <- vapply(seq_len(nrow(tables)), function(i) {
  if (tables$kind[i] != "births") {
    return(FALSE)
  }
  call <- strsplit(tables$script[i], " ")[[1]]
  any(vapply(running, function(cmd) {
    words <- strsplit(cmd, " +")[[1]]
    any(endsWith(words, call[1])) &&
      (length(call) == 1 || call[2] %in% words) &&
      (length(call) > 1 || !any(c("t2m", "utci") %in% words))
  }, logical(1)))
}, logical(1))
if (any(being_built)) {
  message(
    "Being rebuilt right now, skipped: ",
    paste(tables$table[being_built], collapse = ", "),
    ". Register once that script has finished."
  )
  tables <- tables[!being_built, ]
}

con <- DBI::dbConnect(duckdb::duckdb(), dbdir = ":memory:")
on.exit(DBI::dbDisconnect(con, shutdown = TRUE), add = TRUE)
DBI::dbExecute(con, sprintf("SET threads = %d", threads))
DBI::dbExecute(con, "SET memory_limit = '8GB'")

segments <- read_segments(db)

# --- Scan --------------------------------------------------------------------

for (i in seq_len(nrow(tables))) {
  tbl <- tables[i, ]
  files <- table_files(tbl, db)

  # Files that are gone from disk leave the manifest.
  gone <- segments$table == tbl$table & !(segments$file %in% files$file)
  if (any(gone)) {
    message(sprintf("%s: %d recorded file(s) no longer on disk, dropped",
                    tbl$table, length(unique(segments$file[gone]))))
    segments <- segments[!gone, ]
  }

  if (!is.null(only_countries)) {
    files <- files[files$country %in% only_countries, ]
  }
  if (!rescan) {
    files <- files[!(files$file %in% segments$file), ]
  }
  if (nrow(files) == 0) {
    message(sprintf("%s: nothing to scan", tbl$table))
    next
  }

  t0 <- Sys.time()
  message(sprintf("%s: scanning %d file(s)", tbl$table, nrow(files)))

  # Source surveys and exposure end dates, for birth tables
  if (tbl$kind == "births") {
    source_units <- segments[segments$table == tbl$births_from, c("country", "unit")]
    if (nrow(source_units) == 0) {
      warning(sprintf(
        "%s: %s is not registered, so surveys without births are not recorded",
        tbl$table, tbl$births_from
      ), call. = FALSE)
    }
    exposure_segs <- segments[segments$table == tbl$exposure, ]
    exposure_end <- if (nrow(exposure_segs) == 0) {
      tibble::tibble(country = character(), source_date_to = as.Date(character()))
    } else {
      exposure_segs |>
        dplyr::group_by(country) |>
        dplyr::summarise(source_date_to = max(date_to), .groups = "drop")
    }
    if (nrow(exposure_end) == 0) {
      warning(sprintf(
        "%s: %s is not registered, so source_date_to is left NA",
        tbl$table, tbl$exposure
      ), call. = FALSE)
    }
  }

  new_rows <- lapply(seq_len(nrow(files)), function(j) {
    f <- files[j, ]
    cov <- tryCatch(
      scan_segment(con, f$path, tbl),
      error = function(e) {
        warning(sprintf("%s: cannot read (%s), skipped",
                        f$file, conditionMessage(e)), call. = FALSE)
        NULL
      }
    )
    if (is.null(cov)) {
      return(NULL)
    }
    rows <- tibble::as_tibble(cov) |>
      dplyr::mutate(table = tbl$table, file = f$file, country = f$country)

    if (tbl$kind == "births") {
      # Only base files (no tag) are attributed the surveys without births.
      is_base <- grepl(sprintf("^%s_[A-Z]{2}\\.parquet$", tbl$prefix), basename(f$file))
      absent <- setdiff(
        source_units$unit[source_units$country == f$country],
        rows$unit
      )
      if (is_base && length(absent) > 0) {
        rows <- dplyr::bind_rows(rows, tibble::tibble(
          table = tbl$table, file = f$file, country = f$country,
          unit = absent, n = 0L, note = "registered; no birth qualified"
        ))
      }
      end <- exposure_end$source_date_to[exposure_end$country == f$country]
      rows$source_date_to <- if (length(end) == 1) end else as.Date(NA)
    }

    rows |>
      dplyr::mutate(
        built_at = format(file.mtime(f$path), "%Y-%m-%d %H:%M:%S"),
        git_commit = NA_character_,
        note = dplyr::coalesce(
          if ("note" %in% names(rows)) rows$note else NA_character_,
          "registered"
        )
      )
  })
  new_rows <- dplyr::bind_rows(new_rows)

  message(sprintf(
    "  %d file(s), %d unit(s), %s",
    length(unique(new_rows$file)), nrow(new_rows),
    format(round(difftime(Sys.time(), t0), 1))
  ))

  segments <- dplyr::bind_rows(
    segments[!(segments$file %in% new_rows$file), ],
    new_rows
  )
  for (col in setdiff(segment_cols, names(segments))) segments[[col]] <- NA
  if (dry_run) {
    print(new_rows, n = 20, width = Inf)
  } else {
    write_segments(segments, db)
  }
}

if (!dry_run) {
  message("Manifest: ", segments_path(db))
}
