message(sprintf("START %s", Sys.time()))
source(here::here("scripts/R/setup.R"))
source(here::here("scripts/R/bin_args.R"))
source(here::here("scripts/R/segments.R"))
load_env()

# Builds a per-cluster climatology reference table for one variable (T2M or
# UTCI, see bin_variables in R/bins.R): for every (DHSID, file_source, stat) in its
# source table (psu_era5_t2m / psu_era5_utci), the 9 decile cutoffs (p10..p90) of
# the daily-value distribution over a fixed 1980-2010 reference period.
# Variable is the first CLI argument (default T2M), optionally followed by
# comma-separated DHS country codes. Run from the repository root:
#   Rscript scripts/02_build_master_parquet/04_insert_climatology.R utci
#   Rscript scripts/02_build_master_parquet/04_insert_climatology.R t2m GN,KE
#
# This feeds the "relative bin" metric in insert_br_dob_bins.R and
# insert_br_mob_bins.R: a day's exposure is judged against these
# cluster-and-stat-specific thresholds rather than a fixed global cutoff, so
# e.g. a day in the local 90th-percentile-warm range is flagged the same way
# whether the cluster's climate is temperate or already hot. Thresholds are
# computed separately per stat (mean/min/max) since each has its own
# distribution - a day's daily-max value is only ever compared against
# max-based thresholds downstream, matching how era5_t2m itself keeps
# mean/min/max as separate long-format rows rather than wide columns.
#
# Fixed reference period (not tied to each birth's own date) - climatology
# for a fixed baseline is the standard approach for exposure-vs-normal
# comparisons. New years of exposure data therefore never change it: the
# table only gets new clusters.
#
# What to build comes from logs/plan.json (run scripts/plan.R first). Each
# planned file is one segment of the table (see scripts/R/segments.R):
#   T2M_climatology_GN.parquet            a country's first file
#   T2M_climatology_GN_GN2024DHS.parquet  a survey added later
# It is computed from the exposure segments that hold the item's surveys
# over the reference period, and recorded in dhs_geolink_db/_segments.csv
# once written. An item whose exposure is not built yet is skipped.

climatology_start <- as.Date("1980-01-01")
climatology_end <- as.Date("2010-12-31")

var <- bin_variable_from_args()
cli_args <- commandArgs(trailingOnly = TRUE)
only_countries <- if (length(cli_args) >= 2) {
  toupper(strsplit(cli_args[2], ",")[[1]])
} else {
  NULL
}

db_base <- db_dir()
source_table <- bin_variables[[var]]$source
tables <- pipeline_tables()
tbl <- tables[tables$table == sprintf("psu_%s_climatology", tolower(var)), ]
out_dir <- file.path(db_base, tbl$dir)
dir.create(out_dir, showWarnings = FALSE, recursive = TRUE)

print_data_paths(
  Reads = c(
    here::here("logs", "plan.json"),
    file.path(db_base, source_table),
    segments_path(db_base)
  ),
  Writes = c(out_dir, segments_path(db_base)),
  "Temporary files" = c(
    "DuckDB" = file.path(
      Sys.getenv("SPILL_DIR"),
      "duckdb_spill",
      sprintf("%s_climatology", tolower(var))
    )
  )
)

work <- pending_work(tbl$table)
if (!is.null(only_countries)) {
  work <- work[work$country %in% only_countries, ]
}

message(sprintf(
  "%s climatology: %d file(s) to build over %s..%s",
  var,
  nrow(work),
  climatology_start,
  climatology_end
))

# Exposure segments overlapping the reference period
exposure_segs <- read_segments(db_base) |>
  filter(
    table == source_table,
    date_from <= climatology_end,
    date_to >= climatology_start
  )

# TRUE if the date intervals [from, to] together cover [start, end]
covers <- function(from, to, start, end) {
  o <- order(from)
  cursor <- start
  for (k in o) {
    if (from[k] > cursor) {
      return(FALSE)
    }
    cursor <- max(cursor, to[k] + 1)
    if (cursor > end) {
      return(TRUE)
    }
  }
  FALSE
}

sql_str <- function(x) paste0("'", gsub("'", "''", x, fixed = TRUE), "'")

status <- vapply(seq_len(nrow(work)), function(i) {
  item <- work[i, ]
  cc <- item$country
  units <- item$units[[1]]
  rel_path <- item$file
  out_path <- file.path(db_base, rel_path)
  label <- basename(rel_path)

  # Every unit's exposure must cover the whole reference period.
  segs <- exposure_segs[exposure_segs$unit %in% units, ]
  not_ready <- units[!vapply(units, function(u) {
    s <- segs[segs$unit == u, ]
    nrow(s) > 0 &&
      covers(s$date_from, s$date_to, climatology_start, climatology_end)
  }, logical(1))]
  if (length(not_ready) > 0) {
    message(sprintf(
      "  %s: skipped, %s not built yet for %s. Build it, run plan.R, then this again.",
      label,
      source_table,
      paste(not_ready, collapse = ", ")
    ))
    return("skipped")
  }
  files <- file.path(db_base, unique(segs$file))
  if (!all(file.exists(files))) {
    message(sprintf(
      "  %s: skipped, exposure file(s) in the manifest but not on disk: %s",
      label,
      paste(basename(files[!file.exists(files)]), collapse = ", ")
    ))
    return("skipped")
  }

  message(sprintf("  %s (from %s)", label, paste(basename(files), collapse = ", ")))

  con <- DBI::dbConnect(duckdb::duckdb(), dbdir = ":memory:")

  # India's era5_t2m alone runs to hundreds of millions of rows - without a
  # cap, DuckDB's default is "use all available RAM" and all available
  # cores. insert_br_dob_exposure.R got OOM-killed on IA on a 125GB/28-core
  # box with memory_limit=100GB and no thread cap. Capping threads matters
  # as much as memory_limit - each thread's local hash aggregate buffers
  # (quantile_cont here) aren't fully counted against memory_limit, so
  # fewer threads means less overshoot (same fix as 02_insert_era5.R).
  # temp_directory lets whatever doesn't fit in memory_limit spill to disk.
  spill_dir <- file.path(
    Sys.getenv("SPILL_DIR"),
    "duckdb_spill",
    sprintf("%s_climatology", tolower(var)),
    sub("\\.parquet$", "", label)
  )
  dir.create(spill_dir, showWarnings = FALSE, recursive = TRUE)
  DBI::dbExecute(con, "SET memory_limit='64GB'")
  DBI::dbExecute(con, "SET threads=8")
  DBI::dbExecute(con, sprintf("SET temp_directory=%s", sql_str(spill_dir)))

  # Written under a temporary name and checked before it is moved into
  # place, so the real path never holds a partial or unchecked file.
  tmp_path <- file.path(dirname(out_path), paste0(".tmp_", basename(out_path)))

  tryCatch(
    {
      # Only the item's units: a country's first exposure file holds all
      # its earlier surveys.
      exposure <- sprintf(
        "(SELECT * FROM read_parquet([%s]) WHERE file_source IN (%s))",
        paste(sql_str(files), collapse = ", "),
        paste(sql_str(units), collapse = ", ")
      )
      DBI::dbExecute(
        con,
        sql_copy(
          sql_cluster_climatology(
            exposure,
            format(climatology_start),
            format(climatology_end)
          ),
          tmp_path
        )
      )

      checks <- DBI::dbGetQuery(
        con,
        sprintf(
          "SELECT
             COUNT(DISTINCT (DHSID, file_source, stat)) AS n_series,
             COUNT(*) AS n_rows,
             COUNT(*) FILTER (WHERE percentile < 10 OR percentile > 90) AS n_bad_percentile
           FROM read_parquet(%s)",
          sql_str(tmp_path)
        )
      )
      message(sprintf(
        "    checks: %d (cluster, file_source, stat) series | %d rows (expect 9x series) | %d bad percentiles",
        checks$n_series,
        checks$n_rows,
        checks$n_bad_percentile
      ))
      if (checks$n_rows != checks$n_series * 9L) {
        stop(sprintf(
          "%d rows, expected exactly 9 per series (%d series)",
          checks$n_rows,
          checks$n_series
        ))
      }
      if (checks$n_bad_percentile > 0) {
        stop(sprintf(
          "%d rows with percentile outside [10, 90]",
          checks$n_bad_percentile
        ))
      }

      coverage <- DBI::dbGetQuery(
        con,
        sprintf(
          "SELECT file_source AS unit, count(DISTINCT DHSID) AS n
           FROM read_parquet(%s) GROUP BY 1",
          sql_str(tmp_path)
        )
      )
      if (!setequal(coverage$unit, units)) {
        stop(sprintf(
          "file holds units %s, the plan expects %s",
          paste(sort(coverage$unit), collapse = ", "),
          paste(sort(units), collapse = ", ")
        ))
      }

      move_into_place(tmp_path, out_path)
      record_segment(
        table = tbl$table,
        file = rel_path,
        country = cc,
        coverage = coverage
      )
      message(sprintf("    written and recorded %s", rel_path))
      "done"
    },
    error = function(e) {
      message(sprintf("    ERROR processing %s: %s", label, conditionMessage(e)))
      "failed"
    },
    finally = {
      DBI::dbDisconnect(con, shutdown = TRUE)
      unlink(spill_dir, recursive = TRUE)
      if (file.exists(tmp_path)) {
        unlink(tmp_path)
      }
    }
  )
}, "")

message(sprintf(
  "%s climatology: %d done, %d skipped, %d failed.",
  var,
  sum(status == "done"),
  sum(status == "skipped"),
  sum(status == "failed")
))
message(sprintf("END %s", Sys.time()))
