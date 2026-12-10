message(sprintf("START %s", Sys.time()))
source(here::here("scripts/R/setup.R"))
source(here::here("scripts/R/bin_args.R"))
load_env()

# Builds a per-cluster climatology reference table for one variable (T2M or
# UTCI, see bin_variables in R/bins.R): for every (DHSID, file_source, stat) in its
# source table (era5_t2m / era5_utci), the 9 decile cutoffs (p10..p90) of
# the daily-value distribution over a fixed 1980-2010 reference period.
# Variable is the first CLI argument (default T2M):
#   Rscript 04_insert_climatology.R utci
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
# comparisons.

climatology_start <- "1980-01-01"
climatology_end <- "2010-12-31"

var <- bin_variable_from_args()

db_base <- file.path(Sys.getenv("DATA_OUT_FOLDER"), "dhs_geolink_db")
source_dir <- file.path(db_base, bin_variables[[var]]$source)
out_dir <- file.path(db_base, sprintf("psu_%s_climatology", tolower(var)))
dir.create(out_dir, showWarnings = FALSE, recursive = TRUE)

countries <- gsub(
  sprintf("^%s_|\\.parquet$", var),
  "",
  list.files(source_dir, pattern = "\\.parquet$")
)

message(sprintf(
  "%s climatology: computing for %d countries over %s..%s",
  var,
  length(countries),
  climatology_start,
  climatology_end
))

for (cc in sort(countries)) {
  out_path <- file.path(out_dir, sprintf("%s_climatology_%s.parquet", var, cc))

  # A 0-byte file means a previous run's COPY started but was interrupted
  # (session teardown, OOM, etc.) before finishing - file.exists() alone
  # would treat that as "done" forever and silently skip it every time.
  if (file.exists(out_path) && file.size(out_path) > 0) {
    message(sprintf("  %s: already done, skipping", cc))
    next
  }

  message(sprintf("  %s", cc))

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
    Sys.getenv("ERA5_SPILL_DIR"),
    "duckdb_spill",
    sprintf("%s_climatology", tolower(var)),
    cc
  )
  dir.create(spill_dir, showWarnings = FALSE, recursive = TRUE)
  DBI::dbExecute(con, "SET memory_limit='64GB'")
  DBI::dbExecute(con, "SET threads=8")
  DBI::dbExecute(con, sprintf("SET temp_directory='%s'", spill_dir))

  tryCatch(
    {
      DBI::dbExecute(
        con,
        sprintf(
          "COPY (
             WITH filtered AS (
               SELECT DHSID, file_source, stat, value
               FROM read_parquet('%s')
               WHERE value IS NOT NULL
                 AND date::DATE BETWEEN DATE '%s' AND DATE '%s'
             ),
             agg AS (
               SELECT
                 DHSID,
                 file_source,
                 stat,
                 quantile_cont(
                   value,
                   [0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9]
                 ) AS thresholds
               FROM filtered
               GROUP BY DHSID, file_source, stat
             )
             SELECT
               DHSID,
               file_source,
               stat,
               unnest([10, 20, 30, 40, 50, 60, 70, 80, 90]) AS percentile,
               unnest(thresholds) AS threshold_k
             FROM agg
             ORDER BY DHSID, file_source, stat, percentile
           ) TO '%s' (FORMAT PARQUET, COMPRESSION 'zstd')",
          file.path(source_dir, sprintf("%s_%s.parquet", var, cc)),
          climatology_start,
          climatology_end,
          out_path
        )
      )

      checks <- DBI::dbGetQuery(
        con,
        sprintf(
          "SELECT
             COUNT(DISTINCT (DHSID, file_source, stat)) AS n_series,
             COUNT(*) AS n_rows,
             COUNT(*) FILTER (WHERE percentile < 10 OR percentile > 90) AS n_bad_percentile
           FROM read_parquet('%s')",
          out_path
        )
      )

      message(sprintf(
        "    checks: %d (cluster, file_source, stat) series | %d rows (expect 9x series) | %d bad percentiles",
        checks$n_series,
        checks$n_rows,
        checks$n_bad_percentile
      ))
      if (checks$n_rows != checks$n_series * 9L) {
        message(sprintf(
          "    WARNING: %s has %d rows, expected exactly 9 per series (%d series)",
          cc,
          checks$n_rows,
          checks$n_series
        ))
      }
      if (checks$n_bad_percentile > 0) {
        message(sprintf(
          "    WARNING: %s has %d rows with percentile outside [10, 90]",
          cc,
          checks$n_bad_percentile
        ))
      }
    },
    error = function(e) {
      message(sprintf("    ERROR processing %s: %s", cc, conditionMessage(e)))
    },
    finally = {
      DBI::dbDisconnect(con, shutdown = TRUE)
      unlink(spill_dir, recursive = TRUE)
    }
  )
}

message("Done.")
message(sprintf("END %s", Sys.time()))
