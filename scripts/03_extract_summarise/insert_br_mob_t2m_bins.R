message(sprintf("START %s", Sys.time()))
source(here::here("R/setup.R"))
load_env()

# Companion to insert_br_mob_exposure.R: for the same 12 calendar-month
# windows before each birth's birth month (b3), counts how many days in
# that calendar month fall into each of two kinds of temperature bin,
# separately per stat (mean/min/max):
#   - absolute: fixed 5C-wide cutoffs (<0, 0-5, 5-10, ..., 35-40, >=40)
#   - relative: decile bins (p0-10, p10-20, ..., p90-100) defined by each
#     cluster's own 1980-2010 climatology (see 04_insert_t2m_climatology.R
#     under scripts/02_build_master_parquet/) - a day is compared against
#     the LOCAL normal for that cluster/stat, not a global cutoff.
#
# T2M only (scope of this metric for now). Output is long format, one row
# per (birth, month, stat, bin_type, bin), densified so every bin gets a
# row (n_days = 0 where nothing fell in it) - absolute bins are always
# dense since they don't depend on climatology; relative bins are only
# produced (and densified) for (birth, month, stat) combos whose cluster/
# file_source/stat has climatology coverage, so missing climatology shows
# up as absent rows rather than a misleading run of zeros.
#
# Unlike the weekly version, a calendar month's day count varies (28-31),
# so bin counts for a given (birth, month, stat, bin_type) sum to that
# month's actual length, not a fixed number.
#
# Same eligibility rule as insert_br_mob_exposure.R: births whose full
# 12-month window doesn't fit inside era5_t2m's date coverage are dropped
# entirely.

db_base <- file.path(Sys.getenv("DATA_OUT_FOLDER"), "dhs_geolink_db")
br_dir <- file.path(db_base, "dhs_br")
psu_metadata_path <- file.path(db_base, "psu_metadata.parquet")
t2m_dir <- file.path(db_base, "era5_t2m")
climatology_dir <- file.path(db_base, "t2m_climatology")
out_dir <- file.path(db_base, "br_mob_t2m_bins")
dir.create(out_dir, showWarnings = FALSE, recursive = TRUE)

mob_countries <- gsub(
  "^BR_|\\.parquet$",
  "",
  list.files(br_dir, pattern = "\\.parquet$")
)

countries <- intersect(
  mob_countries,
  gsub("^T2M_|\\.parquet$", "", list.files(t2m_dir, pattern = "\\.parquet$"))
)
message(sprintf(
  "T2M bins (mob/monthly): linking %d countries (dhs_br x era5_t2m x t2m_climatology)",
  length(countries)
))

# Shared bin-boundary CASE expressions (Kelvin in, label out). Absolute
# converts to Celsius first; relative compares directly in Kelvin against
# that row's own climatology thresholds (also stored in Kelvin), so no unit
# conversion is needed there.
abs_bin_case <- "
  CASE
    WHEN (exposure.value - 273.15) < 0 THEN '<0'
    WHEN (exposure.value - 273.15) < 5 THEN '0-5'
    WHEN (exposure.value - 273.15) < 10 THEN '5-10'
    WHEN (exposure.value - 273.15) < 15 THEN '10-15'
    WHEN (exposure.value - 273.15) < 20 THEN '15-20'
    WHEN (exposure.value - 273.15) < 25 THEN '20-25'
    WHEN (exposure.value - 273.15) < 30 THEN '25-30'
    WHEN (exposure.value - 273.15) < 35 THEN '30-35'
    WHEN (exposure.value - 273.15) < 40 THEN '35-40'
    ELSE '>=40'
  END"

rel_bin_case <- "
  CASE
    WHEN c.p10 IS NULL THEN NULL
    WHEN exposure.value < c.p10 THEN 'p0-10'
    WHEN exposure.value < c.p20 THEN 'p10-20'
    WHEN exposure.value < c.p30 THEN 'p20-30'
    WHEN exposure.value < c.p40 THEN 'p30-40'
    WHEN exposure.value < c.p50 THEN 'p40-50'
    WHEN exposure.value < c.p60 THEN 'p50-60'
    WHEN exposure.value < c.p70 THEN 'p60-70'
    WHEN exposure.value < c.p80 THEN 'p70-80'
    WHEN exposure.value < c.p90 THEN 'p80-90'
    ELSE 'p90-100'
  END"

for (cc in sort(countries)) {
  out_path <- file.path(out_dir, sprintf("br_mob_T2M_bins_%s.parquet", cc))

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
    Sys.getenv("ERA5_SPILL_DIR"),
    "duckdb_spill",
    "br_mob_t2m_bins",
    cc
  )
  dir.create(spill_dir, showWarnings = FALSE, recursive = TRUE)
  DBI::dbExecute(con, "SET memory_limit='64GB'")
  DBI::dbExecute(con, "SET threads=4")
  DBI::dbExecute(con, "SET preserve_insertion_order=false")
  DBI::dbExecute(con, sprintf("SET temp_directory='%s'", spill_dir))

  tryCatch(
    {
      t2m_path <- file.path(
        t2m_dir,
        list.files(t2m_dir, pattern = sprintf("_%s\\.parquet$", cc))
      )
      clim_path <- file.path(climatology_dir, sprintf("T2M_climatology_%s.parquet", cc))
      has_climatology <- file.exists(clim_path) && file.size(clim_path) > 0

      # climatology can lag behind era5_t2m coverage (e.g. not yet run for
      # this country) - in that case every relative bin is simply absent
      # (rel_bin_case's c.p10 IS NULL branch), never a hard error.
      climatology_sql <- if (has_climatology) {
        sprintf(
          "SELECT
             DHSID, file_source, stat,
             MAX(CASE WHEN percentile = 10 THEN threshold_k END) AS p10,
             MAX(CASE WHEN percentile = 20 THEN threshold_k END) AS p20,
             MAX(CASE WHEN percentile = 30 THEN threshold_k END) AS p30,
             MAX(CASE WHEN percentile = 40 THEN threshold_k END) AS p40,
             MAX(CASE WHEN percentile = 50 THEN threshold_k END) AS p50,
             MAX(CASE WHEN percentile = 60 THEN threshold_k END) AS p60,
             MAX(CASE WHEN percentile = 70 THEN threshold_k END) AS p70,
             MAX(CASE WHEN percentile = 80 THEN threshold_k END) AS p80,
             MAX(CASE WHEN percentile = 90 THEN threshold_k END) AS p90
           FROM read_parquet('%s')
           GROUP BY DHSID, file_source, stat",
          clim_path
        )
      } else {
        "SELECT
           NULL::VARCHAR AS DHSID, NULL::VARCHAR AS file_source, NULL::VARCHAR AS stat,
           NULL::DOUBLE AS p10, NULL::DOUBLE AS p20, NULL::DOUBLE AS p30,
           NULL::DOUBLE AS p40, NULL::DOUBLE AS p50, NULL::DOUBLE AS p60,
           NULL::DOUBLE AS p70, NULL::DOUBLE AS p80, NULL::DOUBLE AS p90
         WHERE FALSE"
      }
      if (!has_climatology) {
        message(sprintf(
          "    NOTE: no t2m_climatology for %s - relative bins will be empty (run 04_insert_t2m_climatology.R first)",
          cc
        ))
      }

      DBI::dbExecute(
        con,
        sprintf(
          "COPY (
             WITH births AS (
               SELECT
                 b.SurveyId,
                 b.caseid,
                 b.bord,
                 p.DHSID,
                 p.file_source,
                 MAKE_DATE(1900 + (b.b3 - 1) // 12, ((b.b3 - 1) %% 12) + 1, 1) AS birth_month_date
               FROM read_parquet('%s') b
               INNER JOIN read_parquet('%s') p
                 ON b.SurveyId = p.SurveyId AND b.DHSCLUST = p.DHSCLUST
             ),
             exposure AS (
               SELECT DHSID, file_source, date::DATE AS date, stat, value
               FROM read_parquet('%s')
             ),
             climatology AS (%s),
             coverage AS (
               SELECT MIN(date) AS min_date, MAX(date) AS max_date FROM exposure
             ),
             eligible_births AS (
               SELECT births.*
               FROM births, coverage
               WHERE births.birth_month_date - INTERVAL 12 MONTH >= coverage.min_date
                 AND births.birth_month_date - INTERVAL 1 DAY <= coverage.max_date
             ),
             joined AS (
               SELECT
                 eligible_births.SurveyId,
                 eligible_births.caseid,
                 eligible_births.bord,
                 eligible_births.DHSID,
                 DATE_DIFF(
                   'month',
                   DATE_TRUNC('month', exposure.date),
                   eligible_births.birth_month_date
                 ) AS month,
                 exposure.stat,
                 %s AS abs_bin,
                 %s AS rel_bin
               FROM eligible_births
               INNER JOIN exposure
                 ON eligible_births.DHSID = exposure.DHSID
                AND eligible_births.file_source = exposure.file_source
                AND exposure.date >= eligible_births.birth_month_date - INTERVAL 12 MONTH
                AND exposure.date < eligible_births.birth_month_date
               LEFT JOIN climatology c
                 ON eligible_births.DHSID = c.DHSID
                AND eligible_births.file_source = c.file_source
                AND exposure.stat = c.stat
             ),
             joined_f AS (SELECT * FROM joined WHERE month BETWEEN 1 AND 12),
             abs_bins(bin) AS (
               VALUES ('<0'), ('0-5'), ('5-10'), ('10-15'), ('15-20'),
                      ('20-25'), ('25-30'), ('30-35'), ('35-40'), ('>=40')
             ),
             rel_bins(bin) AS (
               VALUES ('p0-10'), ('p10-20'), ('p20-30'), ('p30-40'), ('p40-50'),
                      ('p50-60'), ('p60-70'), ('p70-80'), ('p80-90'), ('p90-100')
             ),
             period_stat AS (
               SELECT DISTINCT SurveyId, caseid, bord, DHSID, month, stat FROM joined_f
             ),
             period_stat_clim AS (
               SELECT DISTINCT SurveyId, caseid, bord, DHSID, month, stat
               FROM joined_f WHERE rel_bin IS NOT NULL
             ),
             abs_counts AS (
               SELECT SurveyId, caseid, bord, DHSID, month, stat, abs_bin AS bin, COUNT(*) AS n_days
               FROM joined_f
               GROUP BY SurveyId, caseid, bord, DHSID, month, stat, abs_bin
             ),
             rel_counts AS (
               SELECT SurveyId, caseid, bord, DHSID, month, stat, rel_bin AS bin, COUNT(*) AS n_days
               FROM joined_f
               WHERE rel_bin IS NOT NULL
               GROUP BY SurveyId, caseid, bord, DHSID, month, stat, rel_bin
             )
             SELECT
               ps.SurveyId, ps.caseid, ps.bord, ps.DHSID, ps.month,
               'T2M' AS variable, ps.stat, 'absolute' AS bin_type, ab.bin,
               COALESCE(ac.n_days, 0) AS n_days
             FROM period_stat ps
             CROSS JOIN abs_bins ab
             LEFT JOIN abs_counts ac
               ON ac.SurveyId = ps.SurveyId AND ac.caseid = ps.caseid AND ac.bord = ps.bord
              AND ac.DHSID = ps.DHSID AND ac.month = ps.month AND ac.stat = ps.stat AND ac.bin = ab.bin
             UNION ALL
             SELECT
               ps.SurveyId, ps.caseid, ps.bord, ps.DHSID, ps.month,
               'T2M' AS variable, ps.stat, 'relative' AS bin_type, rb.bin,
               COALESCE(rc.n_days, 0) AS n_days
             FROM period_stat_clim ps
             CROSS JOIN rel_bins rb
             LEFT JOIN rel_counts rc
               ON rc.SurveyId = ps.SurveyId AND rc.caseid = ps.caseid AND rc.bord = ps.bord
              AND rc.DHSID = ps.DHSID AND rc.month = ps.month AND rc.stat = ps.stat AND rc.bin = rb.bin
             ORDER BY caseid, bord, month, stat, bin_type, bin
           ) TO '%s' (FORMAT PARQUET, COMPRESSION 'zstd')",
          file.path(br_dir, sprintf("BR_%s.parquet", cc)),
          psu_metadata_path,
          t2m_path,
          climatology_sql,
          abs_bin_case,
          rel_bin_case,
          out_path
        )
      )

      # Sanity checks: clusters/births input -> eligible are the same
      # coverage-window drop as insert_br_mob_exposure.R (expected, just
      # logged). For the bin-specific invariant: for every (birth, month,
      # stat, bin_type), SUM(n_days) must never exceed 31 (loosest possible
      # calendar-month length) - a coarse belt-and-braces check, since exact
      # month length varies 28-31 and isn't worth recomputing per birth here.
      checks <- DBI::dbGetQuery(
        con,
        sprintf(
          "WITH births AS (
             SELECT
               b.SurveyId, b.caseid, b.bord, p.DHSID,
               MAKE_DATE(1900 + (b.b3 - 1) // 12, ((b.b3 - 1) %% 12) + 1, 1) AS birth_month_date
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
             WHERE births.birth_month_date - INTERVAL 12 MONTH >= coverage.min_date
               AND births.birth_month_date - INTERVAL 1 DAY <= coverage.max_date
           ),
           output AS (SELECT * FROM read_parquet('%s')),
           per_period AS (
             SELECT SurveyId, caseid, bord, DHSID, month, stat, bin_type, SUM(n_days) AS total_days
             FROM output
             GROUP BY SurveyId, caseid, bord, DHSID, month, stat, bin_type
           )
           SELECT
             (SELECT COUNT(DISTINCT DHSID) FROM births) AS n_clusters_input,
             (SELECT COUNT(DISTINCT DHSID) FROM eligible_births) AS n_clusters_eligible,
             (SELECT COUNT(DISTINCT DHSID) FROM output) AS n_clusters_output,
             (SELECT COUNT(DISTINCT (SurveyId, caseid, bord)) FROM births) AS n_births_input,
             (SELECT COUNT(DISTINCT (SurveyId, caseid, bord)) FROM eligible_births) AS n_births_eligible,
             (SELECT COUNT(DISTINCT (SurveyId, caseid, bord)) FROM output) AS n_births_output,
             (SELECT COUNT(*) FROM output WHERE month < 1 OR month > 12) AS n_bad_months,
             (SELECT COUNT(*) FROM output WHERE bin_type NOT IN ('absolute', 'relative')) AS n_bad_bin_type,
             (SELECT COUNT(*) FROM per_period WHERE total_days > 31) AS n_period_over_31,
             (SELECT COUNT(*) FROM per_period WHERE bin_type = 'absolute') AS n_absolute_periods,
             (SELECT COUNT(*) FROM per_period WHERE bin_type = 'relative') AS n_relative_periods",
          file.path(br_dir, sprintf("BR_%s.parquet", cc)),
          psu_metadata_path,
          t2m_path,
          out_path
        )
      )

      message(sprintf(
        "    checks: clusters %d input -> %d eligible -> %d output | births %d input -> %d eligible -> %d output | bad months %d | bad bin_type %d | (birth,month,stat) periods over 31 days %d | absolute periods %d | relative periods %d",
        checks$n_clusters_input,
        checks$n_clusters_eligible,
        checks$n_clusters_output,
        checks$n_births_input,
        checks$n_births_eligible,
        checks$n_births_output,
        checks$n_bad_months,
        checks$n_bad_bin_type,
        checks$n_period_over_31,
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
      if (checks$n_bad_months > 0) {
        message(sprintf(
          "    WARNING: %s has %d rows with month outside [1, 12]",
          cc,
          checks$n_bad_months
        ))
      }
      if (checks$n_period_over_31 > 0) {
        message(sprintf(
          "    WARNING: %s has %d (birth,month,stat,bin_type) combos summing to more than 31 days",
          cc,
          checks$n_period_over_31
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
