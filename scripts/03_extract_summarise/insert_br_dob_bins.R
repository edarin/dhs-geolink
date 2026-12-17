message(sprintf("START %s", Sys.time()))
source(here::here("scripts/R/setup.R"))
source(here::here("scripts/R/sort_parquet.R"))
source(here::here("scripts/R/bin_args.R"))
load_env()

# Companion to insert_br_dob_exposure.R: for the same 52 weekly windows
# before each birth's exact birth_date (b18), plus week 0 (birth_date and
# the 6 days after it), counts how many of a week's 7
# days fall into each of two kinds of temperature bin, separately per stat
# (mean/min/max):
#   - absolute: fixed cutoffs in C (T2M: 5C-wide, <0 ... >=40; UTCI: the
#     10 thermal-stress categories) - see R/bins.R
#   - relative: decile bins (p0-10, p10-20, ..., p90-100) defined by each
#     cluster's own 1980-2010 climatology (see 04_insert_climatology.R
#     under scripts/02_build_master_parquet/) - a day is compared against
#     the LOCAL normal for that cluster/stat, not a global cutoff.
#
# Runs for one variable per call - T2M (default) or UTCI, passed as the
# first CLI argument (Rscript insert_br_dob_bins.R utci). Each variable's
# source table, absolute cutoffs and labels live in R/bins.R; for
# UTCI the absolute bins are the thermal-stress categories rather than 5C
# steps, and relative bins use utci_climatology. Output is long format, one row
# per (birth, week, stat, bin_type, bin), densified so every bin gets a row
# (n_days = 0 where nothing fell in it) - absolute bins are always dense
# since they don't depend on climatology; relative bins are only produced
# (and densified) for (birth, week, stat) combos whose cluster/file_source/
# stat has climatology coverage, so missing climatology shows up as absent
# rows rather than a misleading run of zeros.
#
# Same eligibility rule as insert_br_dob_exposure.R: births whose full
# 364-day window doesn't fit inside the source table's date coverage are dropped
# entirely. Same week-0 rule too: week 0 is complete-or-absent, kept only if
# birth_date+6 falls inside the coverage (last non-NULL date of the source
# table), and never affects eligibility. Filtering week >= 1 gives exactly the
# pre-week-0 output.

db_base <- file.path(Sys.getenv("DATA_OUT_FOLDER"), "dhs_geolink_db")
br_dob_dir <- file.path(db_base, "br_dhs_dob")
psu_metadata_path <- file.path(db_base, "psu_metadata.parquet")
var <- bin_variable_from_args()
cfg <- bin_variables[[var]]
exposure_dir <- file.path(db_base, cfg$source)
climatology_dir <- file.path(db_base, sprintf("psu_%s_climatology", tolower(var)))
out_dir <- file.path(db_base, sprintf("br_dob_%s_bins", tolower(var)))
dir.create(out_dir, showWarnings = FALSE, recursive = TRUE)

print_data_paths(
  Reads = c(
    "births" = br_dob_dir,
    "clusters" = psu_metadata_path,
    "daily exposure" = exposure_dir,
    "decile cutoffs" = climatology_dir
  ),
  Writes = out_dir,
  "Temporary files" = c(
    "batches" = file.path(out_dir, "_batches_tmp"),
    "sorting" = file.path(out_dir, "_sort_tmp"),
    "DuckDB" = file.path(
      Sys.getenv("SPILL_DIR"),
      "duckdb_spill",
      sprintf("br_dob_%s_bins", tolower(var))
    )
  )
)

dob_countries <- gsub(
  "^BR_|\\.parquet$",
  "",
  list.files(br_dob_dir, pattern = "\\.parquet$")
)

countries <- intersect(
  dob_countries,
  gsub(sprintf("^%s_|\\.parquet$", var), "", list.files(exposure_dir, pattern = "\\.parquet$"))
)
message(sprintf(
  "%s bins (dob/weekly): linking %d countries (br_dhs_dob x %s x psu_%s_climatology)",
  var,
  length(countries),
  cfg$source,
  tolower(var)
))

# Bin CASE expressions (absolute from bin_variables, relative deciles
# against each cluster's climatology) are built in R/birth_sql.R.

# A DHS BR file's birth_date column covers a mother's full retrospective birth
# history (often 40+ years back from interview), spread fairly evenly across
# that span for every country, not just big ones. So even with the exposure
# join fixed to pure equality (see births_days/joined below), a single query
# still asks DuckDB to hash the country's WHOLE exposure history (up to ~16,400
# days x 3 stats) against ALL of that country's births at once. For most
# countries that's fine, but for India (1.27M births, 1.4B exposure rows) it
# ran 12h and spilled 700GB+ without finishing. Splitting eligible births into
# fixed calendar-date windows and restricting the exposure scan to each
# window's own ~4-year span (window width + 364-day lookback) keeps the
# join's build side bounded to roughly the scale that already runs cleanly in
# minutes (confirmed on Nigeria: ~318M exposure rows, ~52K births), no matter
# how large the country is.
batch_width_days <- 1095 # ~3 calendar years

for (cc in sort(countries)) {
  out_path <- file.path(out_dir, sprintf("br_dob_%s_bins_%s.parquet", var, cc))

  # A 0-byte file means a previous run's COPY started but was interrupted
  # (session teardown, OOM, etc.) before finishing - file.exists() alone
  # would treat that as "done" forever and silently skip it every time.
  if (file.exists(out_path) && file.size(out_path) > 0) {
    message(sprintf("  %s: already done, skipping", cc))
    next
  }

  message(sprintf("  %s", cc))

  con <- DBI::dbConnect(duckdb::duckdb(), dbdir = ":memory:")

  # India's exposure tables run to ~1.4 billion rows - without a cap,
  # DuckDB's default is "use all available RAM" and all available cores.
  # insert_br_dob_exposure.R got OOM-killed on IA on a 125GB/28-core box
  # with memory_limit=100GB and no thread cap (its COPY finished; the
  # post-COPY sanity checks, re-scanning the raw source, pushed it over) -
  # this script does more work per row (climatology join + 10x row count
  # from bin densification), so it's at least as exposed. Capping threads
  # matters as much as memory_limit - each thread's local hash join/
  # aggregate buffers aren't fully counted against memory_limit, so fewer
  # threads means less overshoot (same fix as 02_insert_era5.R). temp_
  # directory lets whatever doesn't fit in memory_limit spill to disk.
  spill_dir <- file.path(
    Sys.getenv("SPILL_DIR"),
    "duckdb_spill",
    sprintf("br_dob_%s_bins", tolower(var)),
    cc
  )
  dir.create(spill_dir, showWarnings = FALSE, recursive = TRUE)
  DBI::dbExecute(con, "SET memory_limit='64GB'")
  DBI::dbExecute(con, "SET threads=4")
  DBI::dbExecute(con, "SET preserve_insertion_order=false")
  DBI::dbExecute(con, sprintf("SET temp_directory='%s'", spill_dir))

  tryCatch(
    {
      exposure_path <- file.path(
        exposure_dir,
        list.files(exposure_dir, pattern = sprintf("_%s\\.parquet$", cc))
      )
      clim_path <- file.path(climatology_dir, sprintf("%s_climatology_%s.parquet", var, cc))
      has_climatology <- file.exists(clim_path) && file.size(clim_path) > 0

      # climatology can lag behind exposure table coverage (e.g. not yet run for
      # this country) - in that case every relative bin is simply absent
      # (rel_bin_case_sql's c.p10 IS NULL branch, R/birth_sql.R), never a hard error.
      if (!has_climatology) {
        message(sprintf(
          "    NOTE: no %s_climatology for %s - relative bins will be empty (run 04_insert_climatology.R %s first)",
          tolower(var),
          cc,
          tolower(var)
        ))
      }

      br_path <- file.path(br_dob_dir, sprintf("BR_%s.parquet", cc))

      # Cheap up front: BR/psu_metadata are small, and MIN/MAX on exposure's
      # date column is answered from parquet column statistics, not a full
      # decode. min_bd/max_bd bound the ELIGIBLE births only, so every batch
      # window below is guaranteed non-degenerate (any birth_date between them
      # already satisfies the coverage check, since that check is just a fixed
      # interval on birth_date). week0_max_date is the last date with a
      # non-NULL value - the same coverage end insert_br_dob_exposure.R uses
      # for its week-0 rule (this one needs a scan of date/value, not just
      # parquet statistics).
      bounds <- DBI::dbGetQuery(
        con,
        sql_bins_bounds(
          "week",
          births = sql_parquet(br_path),
          clusters = sql_parquet(psu_metadata_path),
          exposure = sql_parquet(exposure_path)
        )
      )

      # No eligible births: fall through with a single degenerate (empty)
      # window rather than a separate code path, so the batch query below
      # (and its guaranteed-matching output schema) stays the only place that
      # writes rows.
      if (is.na(bounds$n) || bounds$n == 0) {
        min_bd <- max_bd <- Sys.Date()
      } else {
        min_bd <- as.Date(bounds$min_bd)
        max_bd <- as.Date(bounds$max_bd)
      }
      # Empty source table: no birth can have week 0.
      week0_max_date <- if (is.na(bounds$week0_max_date)) {
        as.Date("1900-01-01")
      } else {
        as.Date(bounds$week0_max_date)
      }
      batch_starts <- seq(min_bd, max_bd, by = batch_width_days)
      batch_ends <- c(batch_starts[-1], max_bd + 1)

      # Batch fragments live under out_dir (not spill_dir, which is wiped
      # unconditionally in `finally` below) so a crash partway through a big
      # country like India leaves completed batches in place - the
      # file.exists()/file.size() skip below then resumes instead of
      # redoing them.
      batch_dir <- file.path(out_dir, "_batches_tmp", cc)
      dir.create(batch_dir, showWarnings = FALSE, recursive = TRUE)

      for (i in seq_along(batch_starts)) {
        batch_out <- file.path(batch_dir, sprintf("batch_%04d.parquet", i))
        if (file.exists(batch_out) && file.size(batch_out) > 0) {
          next
        }
        w_start <- batch_starts[i]
        w_end <- batch_ends[i]

        DBI::dbExecute(
          con,
          sql_copy(
            sql_birth_bins(
              "week",
              births = sql_parquet(br_path),
              clusters = sql_parquet(psu_metadata_path),
              exposure = sql_parquet(exposure_path),
              climatology = if (has_climatology) sql_parquet(clim_path),
              variable = var,
              window_start = w_start,
              window_end = w_end,
              max_date = week0_max_date
            ),
            batch_out
          )
        )
        message(sprintf(
          "    batch %d/%d (%s to %s) done",
          i,
          length(batch_starts),
          w_start,
          w_end
        ))
      }

      # Merging is not a re-aggregation: a birth's window (364 days + week 0) never
      # crosses a batch boundary (batches split on birth_date, and each batch
      # already produced the full densified bin shape for its own births), so
      # the fragments only need stacking. But stacking them as-is keeps
      # hash-join row order, which parquet compresses ~20x worse than rows
      # grouped by birth (IA: 16GB vs ~0.7GB). A global ORDER BY is not the fix
      # either - same trap 02_insert_era5.R documents: merging ~16GB of IA
      # batch fragments with ORDER BY spilled 1.1TB and was still growing.
      # sort_parquet_by_bucket() sorts per bucket of women instead (each
      # bucket fits in memory), which gives the same compression. The result
      # is grouped by birth, not globally sorted - a consumer that needs a
      # global order sorts it itself.
      sort_parquet_by_bucket(
        con,
        src = file.path(batch_dir, "batch_*.parquet"),
        out_path = out_path,
        sort_key = "SurveyId, caseid, bord, stat, bin_type, week, bin",
        tmp_dir = file.path(out_dir, "_sort_tmp", cc)
      )
      unlink(batch_dir, recursive = TRUE)

      # Sanity checks: clusters/births input -> eligible are the same
      # coverage-window drop as insert_br_dob_exposure.R (expected, just
      # logged). For the bin-specific invariant: for every (birth, week,
      # stat), SUM(n_days) for a given bin_type must equal the number of
      # daily exposure rows that contributed to that (birth, week, stat) -
      # i.e. bins partition the days, they don't lose or double-count any.
      # Births without week 0 are logged as a NOTE (see the header comment).
      checks <- DBI::dbGetQuery(
        con,
        sprintf(
          "WITH births AS (
             SELECT
               b.SurveyId, b.caseid, b.bord, p.DHSID,
               DATE '1899-12-31' + b.b18 AS birth_date
             FROM read_parquet('%s') b
             INNER JOIN read_parquet('%s') p
               ON b.SurveyId = p.SurveyId AND b.DHSCLUST = p.DHSCLUST
           ),
           coverage AS (
             SELECT MIN(date::DATE) AS min_date, MAX(date::DATE) AS max_date
             FROM read_parquet('%s')
           ),
           eligible_births AS (
             SELECT births.*
             FROM births, coverage
             WHERE births.birth_date - INTERVAL 364 DAY >= coverage.min_date
               AND births.birth_date - INTERVAL 1 DAY <= coverage.max_date
           ),
           output AS (SELECT * FROM read_parquet('%s')),
           per_period AS (
             SELECT SurveyId, caseid, bord, DHSID, week, stat, bin_type, SUM(n_days) AS total_days
             FROM output
             GROUP BY SurveyId, caseid, bord, DHSID, week, stat, bin_type
           )
           SELECT
             (SELECT COUNT(DISTINCT DHSID) FROM births) AS n_clusters_input,
             (SELECT COUNT(DISTINCT DHSID) FROM eligible_births) AS n_clusters_eligible,
             (SELECT COUNT(DISTINCT DHSID) FROM output) AS n_clusters_output,
             (SELECT COUNT(DISTINCT (SurveyId, caseid, bord)) FROM births) AS n_births_input,
             (SELECT COUNT(DISTINCT (SurveyId, caseid, bord)) FROM eligible_births) AS n_births_eligible,
             (SELECT COUNT(DISTINCT (SurveyId, caseid, bord)) FROM output) AS n_births_output,
             (SELECT COUNT(*) FROM output WHERE week < 0 OR week > 52) AS n_bad_weeks,
             (SELECT COUNT(DISTINCT (SurveyId, caseid, bord)) FROM output)
               - (SELECT COUNT(DISTINCT (SurveyId, caseid, bord)) FROM output WHERE week = 0)
               AS n_births_no_week0,
             (SELECT COUNT(*) FROM output WHERE bin_type NOT IN ('absolute', 'relative')) AS n_bad_bin_type,
             (SELECT COUNT(*) FROM per_period WHERE total_days > 7) AS n_period_over_7,
             (SELECT COUNT(*) FROM per_period WHERE bin_type = 'absolute') AS n_absolute_periods,
             (SELECT COUNT(*) FROM per_period WHERE bin_type = 'relative') AS n_relative_periods",
          file.path(br_dob_dir, sprintf("BR_%s.parquet", cc)),
          psu_metadata_path,
          exposure_path,
          out_path
        )
      )

      message(sprintf(
        "    checks: clusters %d input -> %d eligible -> %d output | births %d input -> %d eligible -> %d output | bad weeks %d | bad bin_type %d | (birth,week,stat) periods over 7 days %d | absolute periods %d | relative periods %d",
        checks$n_clusters_input,
        checks$n_clusters_eligible,
        checks$n_clusters_output,
        checks$n_births_input,
        checks$n_births_eligible,
        checks$n_births_output,
        checks$n_bad_weeks,
        checks$n_bad_bin_type,
        checks$n_period_over_7,
        checks$n_absolute_periods,
        checks$n_relative_periods
      ))
      if (checks$n_clusters_output > checks$n_clusters_eligible) {
        message(sprintf(
          "    WARNING: %s has MORE clusters in output (%d) than eligible (%d)",
          cc,
          checks$n_clusters_output,
          checks$n_clusters_eligible
        ))
      }
      if (checks$n_births_output > checks$n_births_eligible) {
        message(sprintf(
          "    WARNING: %s has MORE births in output (%d) than eligible (%d)",
          cc,
          checks$n_births_output,
          checks$n_births_eligible
        ))
      }
      if (checks$n_births_no_week0 > 0) {
        message(sprintf(
          "    NOTE: %s has %d output births without week 0 (birth_date+6 past coverage end, or no data that week)",
          cc,
          checks$n_births_no_week0
        ))
      }
      if (checks$n_bad_weeks > 0) {
        message(sprintf(
          "    WARNING: %s has %d rows with week outside [0, 52]",
          cc,
          checks$n_bad_weeks
        ))
      }
      if (checks$n_period_over_7 > 0) {
        message(sprintf(
          "    WARNING: %s has %d (birth,week,stat,bin_type) combos summing to more than 7 days",
          cc,
          checks$n_period_over_7
        ))
      }
      if (has_climatology && checks$n_relative_periods == 0) {
        message(sprintf(
          "    WARNING: %s has climatology but produced 0 relative-bin periods - check the climatology join",
          cc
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
