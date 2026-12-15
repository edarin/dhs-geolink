# SQL builders for the birth-level exposure tables
#
# One place for the queries behind the br_{dob,mob}_<var> and
# br_{dob,mob}_<var>_bins tables and the psu_<var>_climatology tables. The
# pipeline scripts (scripts/03_extract_summarise/insert_br_*.R,
# scripts/02_build_master_parquet/04_insert_climatology.R) wrap them in
# COPY ... TO parquet; the user-facing functions in R/birth_exposure.R run
# them on a connection. Each builder takes its inputs as SQL table
# expressions: the scripts pass read_parquet('<path>'), the user functions
# pass view names.
#
# The templates below are the scripts' query text moved here unchanged,
# indentation and comments included, so the SQL the scripts send is
# byte-identical to what it was before the move. Keep it that way when
# editing: a change here changes the published tables.

# Templates -----------------------------------------------------------------

tmpl_birth_exposure_week <- "
               WITH births AS (
                 SELECT
                   b.SurveyId,
                   b.caseid,
                   b.bord,
                   p.DHSID,
                   p.file_source,
                   DATE '1899-12-31' + b.b18 AS birth_date
                 FROM %s b
                 INNER JOIN %s p
                   ON b.SurveyId = p.SurveyId AND b.DHSCLUST = p.DHSCLUST
               ),
               exposure AS (
                 SELECT DHSID, file_source, date::DATE AS date, stat, value
                 FROM %s
                 -- Days with no source data are stored as value = NULL (see
                 -- 02_insert_era5.R); they carry no exposure, so drop them here.
                 WHERE value IS NOT NULL
               ),
               coverage AS (
                 SELECT MIN(date) AS min_date, MAX(date) AS max_date FROM exposure
               ),
               -- Only keep births whose full 364-day pre-birth window falls
               -- inside the exposure table's date coverage, so every output
               -- birth has a shot at all 52 weeks rather than a truncated,
               -- silently-partial history.
               -- Week 0 (birth_date .. birth_date+6) is not part of the
               -- eligibility rule: it is kept only when the source table
               -- covers all 7 of its days (has_week0), otherwise left out.
               eligible_births AS (
                 SELECT
                   births.*,
                   births.birth_date + INTERVAL 6 DAY <= coverage.max_date AS has_week0
                 FROM births, coverage
                 WHERE births.birth_date - INTERVAL 364 DAY >= coverage.min_date
                   AND births.birth_date - INTERVAL 1 DAY <= coverage.max_date
               ),
               joined AS (
                 SELECT
                   eligible_births.SurveyId,
                   eligible_births.caseid,
                   eligible_births.bord,
                   eligible_births.DHSID,
                   -- // (floor division), not / - DuckDB's / on integers does
                   -- float division and ::INTEGER rounds rather than
                   -- truncates, which silently shifted week boundaries (week
                   -- 1 got only 4 days, the 3 most distant days of the
                   -- 364-day window were dropped) until this was caught.
                   -- Week 0 needs its own branch: DuckDB's // truncates toward
                   -- zero, so (-1) // 7 = 0 and the days on/after birth would
                   -- otherwise land in week 1.
                   CASE
                     WHEN exposure.date >= eligible_births.birth_date THEN 0
                     ELSE ((eligible_births.birth_date - exposure.date - 1) // 7) + 1
                   END AS week,
                   exposure.stat,
                   exposure.value
                 FROM eligible_births
                 INNER JOIN exposure
                   ON eligible_births.DHSID = exposure.DHSID
                  AND eligible_births.file_source = exposure.file_source
                  AND exposure.date >= eligible_births.birth_date - INTERVAL 364 DAY
                  AND exposure.date < CASE
                        WHEN eligible_births.has_week0
                          THEN eligible_births.birth_date + INTERVAL 7 DAY
                        ELSE eligible_births.birth_date
                      END
               )
               SELECT
                 SurveyId,
                 caseid,
                 bord,
                 DHSID,
                 week,
                 '%s' AS variable,
                 stat,
                 avg(value) AS value
               FROM joined
               WHERE week BETWEEN 0 AND 52
               GROUP BY SurveyId, caseid, bord, DHSID, week, stat
               ORDER BY caseid, bord, week, stat
             "

tmpl_birth_exposure_month <- "
               WITH births AS (
                 SELECT
                   b.SurveyId,
                   b.caseid,
                   b.bord,
                   p.DHSID,
                   p.file_source,
                   MAKE_DATE(1900 + (b.b3 - 1) // 12, ((b.b3 - 1) %% 12) + 1, 1) AS birth_month_date
                 FROM %s b
                 INNER JOIN %s p
                   ON b.SurveyId = p.SurveyId AND b.DHSCLUST = p.DHSCLUST
               ),
               exposure AS (
                 SELECT DHSID, file_source, date::DATE AS date, stat, value
                 FROM %s
                 -- Days with no source data are stored as value = NULL (see
                 -- 02_insert_era5.R); they carry no exposure, so drop them here.
                 WHERE value IS NOT NULL
               ),
               coverage AS (
                 SELECT MIN(date) AS min_date, MAX(date) AS max_date FROM exposure
               ),
               -- Only keep births whose full 12-month pre-birth window falls
               -- inside the exposure table's date coverage, so every output
               -- birth has a shot at all 12 months rather than a truncated,
               -- silently-partial history.
               -- Month 0 (the birth month) is not part of the eligibility
               -- rule: it is kept only when the source table covers every day
               -- of that month (has_month0), otherwise left out.
               eligible_births AS (
                 SELECT
                   births.*,
                   births.birth_month_date + INTERVAL 1 MONTH - INTERVAL 1 DAY <= coverage.max_date AS has_month0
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
                   exposure.value
                 FROM eligible_births
                 INNER JOIN exposure
                   ON eligible_births.DHSID = exposure.DHSID
                  AND eligible_births.file_source = exposure.file_source
                  AND exposure.date >= eligible_births.birth_month_date - INTERVAL 12 MONTH
                  AND exposure.date < CASE
                        WHEN eligible_births.has_month0
                          THEN eligible_births.birth_month_date + INTERVAL 1 MONTH
                        ELSE eligible_births.birth_month_date
                      END
               )
               SELECT
                 SurveyId,
                 caseid,
                 bord,
                 DHSID,
                 month,
                 '%s' AS variable,
                 stat,
                 avg(value) AS value
               FROM joined
               WHERE month BETWEEN 0 AND 12
               GROUP BY SurveyId, caseid, bord, DHSID, month, stat
               ORDER BY caseid, bord, month, stat
             "

tmpl_bins_bounds_week <- "WITH births AS (
             SELECT DATE '1899-12-31' + b.b18 AS birth_date
             FROM %s b
             INNER JOIN %s p
               ON b.SurveyId = p.SurveyId AND b.DHSCLUST = p.DHSCLUST
           ),
           coverage AS (
             SELECT MIN(date::DATE) AS min_date, MAX(date::DATE) AS max_date FROM %s
           ),
           eligible AS (
             SELECT birth_date FROM births, coverage
             WHERE birth_date - INTERVAL 364 DAY >= coverage.min_date
               AND birth_date - INTERVAL 1 DAY <= coverage.max_date
           )
           SELECT
             MIN(birth_date) AS min_bd,
             MAX(birth_date) AS max_bd,
             COUNT(*) AS n,
             (SELECT MAX(date::DATE) FROM %s WHERE value IS NOT NULL) AS week0_max_date
           FROM eligible"

tmpl_bins_bounds_month <- "WITH births AS (
             SELECT MAKE_DATE(1900 + (b.b3 - 1) // 12, ((b.b3 - 1) %% 12) + 1, 1) AS birth_month_date
             FROM %s b
             INNER JOIN %s p
               ON b.SurveyId = p.SurveyId AND b.DHSCLUST = p.DHSCLUST
           ),
           coverage AS (
             SELECT MIN(date::DATE) AS min_date, MAX(date::DATE) AS max_date FROM %s
           ),
           eligible AS (
             SELECT birth_month_date FROM births, coverage
             WHERE birth_month_date - INTERVAL 12 MONTH >= coverage.min_date
               AND birth_month_date - INTERVAL 1 DAY <= coverage.max_date
           )
           SELECT
             MIN(birth_month_date) AS min_bd,
             MAX(birth_month_date) AS max_bd,
             COUNT(*) AS n,
             (SELECT MAX(date::DATE) FROM %s WHERE value IS NOT NULL) AS month0_max_date
           FROM eligible"

tmpl_birth_bins_week <- "
               WITH births AS (
                 SELECT
                   b.SurveyId,
                   b.caseid,
                   b.bord,
                   p.DHSID,
                   p.file_source,
                   DATE '1899-12-31' + b.b18 AS birth_date
                 FROM %s b
                 INNER JOIN %s p
                   ON b.SurveyId = p.SurveyId AND b.DHSCLUST = p.DHSCLUST
               ),
               eligible_births AS (
                 SELECT * FROM births
                 WHERE birth_date >= DATE '%s' AND birth_date < DATE '%s'
               ),
               -- Restricting the exposure scan to this batch's own date span
               -- (window width + 364-day lookback + 7 days for week 0) is what keeps the join's
               -- build side bounded no matter how large the country is - see
               -- the batch_width_days comment above the main loop.
               exposure AS (
                 SELECT DHSID, file_source, date::DATE AS date, stat, value
                 FROM %s
                 WHERE value IS NOT NULL -- no-data days (value = NULL) would otherwise fall into the CASE ELSE bin
                   AND date::DATE >= DATE '%s' - INTERVAL 364 DAY
                   AND date::DATE < DATE '%s' + INTERVAL 7 DAY
               ),
               climatology AS (%s),
               -- The exposure join matches on DHSID/file_source equality plus a
               -- date RANGE (364 days before each birth). DuckDB's hash join can
               -- only key on the equality columns - the date range is applied
               -- afterward as a residual filter against every exposure row
               -- sharing that cluster's (DHSID, file_source), i.e. that cluster's
               -- FULL history, not just the 364 days actually needed, and that
               -- candidate set gets built once per birth at that cluster.
               -- Generating the exact 364 dates each birth needs up front turns
               -- this into a pure equality join on (DHSID, file_source, date), so
               -- DuckDB hash-probes directly instead of building and discarding
               -- that fan-out (verified via EXPLAIN: the join's row estimate for
               -- this query drops from ~19.5B to ~159M on the batch-sized data).
               -- day_offset -6..0 is week 0 (birth_date .. birth_date+6),
               -- 1..364 is weeks 1-52.
               day_offsets AS (
                 SELECT UNNEST(generate_series(-6, 364)) AS day_offset
               ),
               births_days AS (
                 SELECT
                   eligible_births.SurveyId,
                   eligible_births.caseid,
                   eligible_births.bord,
                   eligible_births.DHSID,
                   eligible_births.file_source,
                   -- Explicit week-0 branch: DuckDB's // truncates toward
                   -- zero, so ((day_offset - 1) // 7) + 1 would put day_offset
                   -- -6..0 in week 1.
                   CASE
                     WHEN day_offset <= 0 THEN 0
                     ELSE ((day_offset - 1) // 7) + 1
                   END AS week,
                   eligible_births.birth_date - (day_offset * INTERVAL 1 DAY) AS exp_date
                 FROM eligible_births
                 CROSS JOIN day_offsets
                 -- Week 0 only when all 7 of its days are inside coverage.
                 WHERE day_offset >= 1
                    OR eligible_births.birth_date + INTERVAL 6 DAY <= DATE '%s'
               ),
               joined AS (
                 SELECT
                   births_days.SurveyId,
                   births_days.caseid,
                   births_days.bord,
                   births_days.DHSID,
                   births_days.week,
                   exposure.stat,
                   %s AS abs_bin,
                   %s AS rel_bin
                 FROM births_days
                 INNER JOIN exposure
                   ON births_days.DHSID = exposure.DHSID
                  AND births_days.file_source = exposure.file_source
                  AND births_days.exp_date = exposure.date
                 LEFT JOIN climatology c
                   ON births_days.DHSID = c.DHSID
                  AND births_days.file_source = c.file_source
                  AND exposure.stat = c.stat
               ),
               joined_f AS MATERIALIZED (SELECT * FROM joined WHERE week BETWEEN 0 AND 52),
               abs_bins(bin) AS (
                 VALUES %s
               ),
               rel_bins(bin) AS (
                 VALUES ('p0-10'), ('p10-20'), ('p20-30'), ('p30-40'), ('p40-50'),
                        ('p50-60'), ('p60-70'), ('p70-80'), ('p80-90'), ('p90-100')
               ),
               abs_counts AS (
                 SELECT SurveyId, caseid, bord, DHSID, week, stat, abs_bin AS bin, COUNT(*) AS n_days
                 FROM joined_f
                 GROUP BY SurveyId, caseid, bord, DHSID, week, stat, abs_bin
               ),
               rel_counts AS (
                 SELECT SurveyId, caseid, bord, DHSID, week, stat, rel_bin AS bin, COUNT(*) AS n_days
                 FROM joined_f
                 WHERE rel_bin IS NOT NULL
                 GROUP BY SurveyId, caseid, bord, DHSID, week, stat, rel_bin
               ),
               -- Same distinct (birth,week,stat) keys as scanning joined_f directly
               -- (every row has a non-null abs_bin / a rel_bin-not-null filter
               -- matches rel_counts exactly), but reads the already-aggregated,
               -- far smaller counts tables instead of re-scanning the exploded
               -- births x days join.
               period_stat AS (
                 SELECT DISTINCT SurveyId, caseid, bord, DHSID, week, stat FROM abs_counts
               ),
               period_stat_clim AS (
                 SELECT DISTINCT SurveyId, caseid, bord, DHSID, week, stat FROM rel_counts
               )
               SELECT
                 ps.SurveyId, ps.caseid, ps.bord, ps.DHSID, ps.week,
                 '%s' AS variable, ps.stat, 'absolute' AS bin_type, ab.bin,
                 COALESCE(ac.n_days, 0) AS n_days
               FROM period_stat ps
               CROSS JOIN abs_bins ab
               LEFT JOIN abs_counts ac
                 ON ac.SurveyId = ps.SurveyId AND ac.caseid = ps.caseid AND ac.bord = ps.bord
                AND ac.DHSID = ps.DHSID AND ac.week = ps.week AND ac.stat = ps.stat AND ac.bin = ab.bin
               UNION ALL
               SELECT
                 ps.SurveyId, ps.caseid, ps.bord, ps.DHSID, ps.week,
                 '%s' AS variable, ps.stat, 'relative' AS bin_type, rb.bin,
                 COALESCE(rc.n_days, 0) AS n_days
               FROM period_stat_clim ps
               CROSS JOIN rel_bins rb
               LEFT JOIN rel_counts rc
                 ON rc.SurveyId = ps.SurveyId AND rc.caseid = ps.caseid AND rc.bord = ps.bord
                AND rc.DHSID = ps.DHSID AND rc.week = ps.week AND rc.stat = ps.stat AND rc.bin = rb.bin
             "

tmpl_birth_bins_month <- "
               WITH births AS (
                 SELECT
                   b.SurveyId,
                   b.caseid,
                   b.bord,
                   p.DHSID,
                   p.file_source,
                   MAKE_DATE(1900 + (b.b3 - 1) // 12, ((b.b3 - 1) %% 12) + 1, 1) AS birth_month_date
                 FROM %s b
                 INNER JOIN %s p
                   ON b.SurveyId = p.SurveyId AND b.DHSCLUST = p.DHSCLUST
               ),
               eligible_births AS (
                 SELECT * FROM births
                 WHERE birth_month_date >= DATE '%s' AND birth_month_date < DATE '%s'
               ),
               -- Restricting the exposure scan to this batch's own date span
               -- (window width + 12-month lookback + 1 month for month 0) is what keeps the join's
               -- build side bounded no matter how large the country is - see
               -- the batch_width_days comment above the main loop.
               exposure AS (
                 SELECT DHSID, file_source, date::DATE AS date, stat, value
                 FROM %s
                 WHERE value IS NOT NULL -- no-data days (value = NULL) would otherwise fall into the CASE ELSE bin
                   AND date::DATE >= DATE '%s' - INTERVAL 12 MONTH
                   AND date::DATE < DATE '%s' + INTERVAL 1 MONTH
               ),
               climatology AS (%s),
               -- The exposure join matches on DHSID/file_source equality plus a
               -- date RANGE (12 months before each birth). DuckDB's hash join can
               -- only key on the equality columns - the date range is applied
               -- afterward as a residual filter against every exposure row
               -- sharing that cluster's (DHSID, file_source), i.e. that cluster's
               -- FULL history, not just the 12 months actually needed, and that
               -- candidate set gets built once per birth at that cluster.
               -- Generating the exact dates each birth needs up front turns this
               -- into a pure equality join on (DHSID, file_source, date). 366
               -- days safely covers any 12-calendar-month span (365 or 366
               -- depending on whether it includes a leap February); the real
               -- month number is recomputed below from exp_date, and the
               -- joined_f filter still drops any day that ends up outside
               -- months 0-12 (i.e. day_offset 365/366 when the window is
               -- shorter), so this doesn't change which days count.
               -- day_offset -30..0 covers month 0 (birth_month_date .. +30
               -- days); in months shorter than 31 days the extra days fall
               -- in the next month (month = -1) and joined_f drops them.
               day_offsets AS (
                 SELECT UNNEST(generate_series(-30, 366)) AS day_offset
               ),
               births_days AS (
                 SELECT
                   eligible_births.SurveyId,
                   eligible_births.caseid,
                   eligible_births.bord,
                   eligible_births.DHSID,
                   eligible_births.file_source,
                   eligible_births.birth_month_date,
                   eligible_births.birth_month_date - (day_offset * INTERVAL 1 DAY) AS exp_date
                 FROM eligible_births
                 CROSS JOIN day_offsets
                 -- Month 0 only when every day of the birth month is inside
                 -- coverage.
                 WHERE day_offset >= 1
                    OR eligible_births.birth_month_date + INTERVAL 1 MONTH - INTERVAL 1 DAY <= DATE '%s'
               ),
               joined AS (
                 SELECT
                   births_days.SurveyId,
                   births_days.caseid,
                   births_days.bord,
                   births_days.DHSID,
                   DATE_DIFF(
                     'month',
                     DATE_TRUNC('month', births_days.exp_date),
                     births_days.birth_month_date
                   ) AS month,
                   exposure.stat,
                   %s AS abs_bin,
                   %s AS rel_bin
                 FROM births_days
                 INNER JOIN exposure
                   ON births_days.DHSID = exposure.DHSID
                  AND births_days.file_source = exposure.file_source
                  AND births_days.exp_date = exposure.date
                 LEFT JOIN climatology c
                   ON births_days.DHSID = c.DHSID
                  AND births_days.file_source = c.file_source
                  AND exposure.stat = c.stat
               ),
               joined_f AS MATERIALIZED (SELECT * FROM joined WHERE month BETWEEN 0 AND 12),
               abs_bins(bin) AS (
                 VALUES %s
               ),
               rel_bins(bin) AS (
                 VALUES ('p0-10'), ('p10-20'), ('p20-30'), ('p30-40'), ('p40-50'),
                        ('p50-60'), ('p60-70'), ('p70-80'), ('p80-90'), ('p90-100')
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
               ),
               -- Same distinct (birth,month,stat) keys as scanning joined_f directly
               -- (every row has a non-null abs_bin / a rel_bin-not-null filter
               -- matches rel_counts exactly), but reads the already-aggregated,
               -- far smaller counts tables instead of re-scanning the exploded
               -- births x days join.
               period_stat AS (
                 SELECT DISTINCT SurveyId, caseid, bord, DHSID, month, stat FROM abs_counts
               ),
               period_stat_clim AS (
                 SELECT DISTINCT SurveyId, caseid, bord, DHSID, month, stat FROM rel_counts
               )
               SELECT
                 ps.SurveyId, ps.caseid, ps.bord, ps.DHSID, ps.month,
                 '%s' AS variable, ps.stat, 'absolute' AS bin_type, ab.bin,
                 COALESCE(ac.n_days, 0) AS n_days
               FROM period_stat ps
               CROSS JOIN abs_bins ab
               LEFT JOIN abs_counts ac
                 ON ac.SurveyId = ps.SurveyId AND ac.caseid = ps.caseid AND ac.bord = ps.bord
                AND ac.DHSID = ps.DHSID AND ac.month = ps.month AND ac.stat = ps.stat AND ac.bin = ab.bin
               UNION ALL
               SELECT
                 ps.SurveyId, ps.caseid, ps.bord, ps.DHSID, ps.month,
                 '%s' AS variable, ps.stat, 'relative' AS bin_type, rb.bin,
                 COALESCE(rc.n_days, 0) AS n_days
               FROM period_stat_clim ps
               CROSS JOIN rel_bins rb
               LEFT JOIN rel_counts rc
                 ON rc.SurveyId = ps.SurveyId AND rc.caseid = ps.caseid AND rc.bord = ps.bord
                AND rc.DHSID = ps.DHSID AND rc.month = ps.month AND rc.stat = ps.stat AND rc.bin = rb.bin
             "

tmpl_climatology_wide <- "SELECT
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
           FROM %s
           GROUP BY DHSID, file_source, stat"

tmpl_climatology_wide_empty <- "SELECT
           NULL::VARCHAR AS DHSID, NULL::VARCHAR AS file_source, NULL::VARCHAR AS stat,
           NULL::DOUBLE AS p10, NULL::DOUBLE AS p20, NULL::DOUBLE AS p30,
           NULL::DOUBLE AS p40, NULL::DOUBLE AS p50, NULL::DOUBLE AS p60,
           NULL::DOUBLE AS p70, NULL::DOUBLE AS p80, NULL::DOUBLE AS p90
         WHERE FALSE"

rel_bin_case_sql <- "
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

tmpl_cluster_climatology <- "
             WITH filtered AS (
               SELECT DHSID, file_source, stat, value
               FROM %s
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
           "

# Builders ------------------------------------------------------------------

#' Wrap a SELECT in COPY ... TO a zstd parquet file
#' @noRd
sql_copy <- function(select_sql, out_path) {
  sprintf(
    "COPY (%s) TO '%s' (FORMAT PARQUET, COMPRESSION 'zstd')",
    select_sql,
    out_path
  )
}

#' Table expression reading parquet file(s)
#' @noRd
sql_parquet <- function(path) {
  sprintf("read_parquet('%s')", path)
}

#' Mean exposure per week (0-52) or month (0-12) before each birth
#'
#' @param period "week" (births dated by b18, day of birth) or "month"
#'   (births dated by b3, month of birth).
#' @param births Table with SurveyId, caseid, bord, DHSCLUST and b18 (week)
#'   or b3 (month).
#' @param clusters Table with SurveyId, DHSCLUST, DHSID, file_source.
#' @param exposure Long-format daily exposure table (DHSID, file_source,
#'   date, stat, value) for one country.
#' @param variable Variable name written to the `variable` column.
#' @noRd
sql_birth_exposure <- function(period = c("week", "month"), births, clusters,
                               exposure, variable) {
  period <- match.arg(period)
  tmpl <- switch(period,
    week = tmpl_birth_exposure_week,
    month = tmpl_birth_exposure_month
  )
  sprintf(tmpl, births, clusters, exposure, variable)
}

#' Date range of eligible births and last date with data, for the bins query
#'
#' Returns one row: min_bd, max_bd (first/last eligible birth date or birth
#' month), n (eligible births) and week0_max_date / month0_max_date.
#' @inheritParams sql_birth_exposure
#' @noRd
sql_bins_bounds <- function(period = c("week", "month"), births, clusters,
                            exposure) {
  period <- match.arg(period)
  tmpl <- switch(period,
    week = tmpl_bins_bounds_week,
    month = tmpl_bins_bounds_month
  )
  sprintf(tmpl, births, clusters, exposure, exposure)
}

#' Climatology deciles in wide form (p10..p90), or an empty table
#'
#' @param climatology Long climatology table (DHSID, file_source, stat,
#'   percentile, threshold_k), or `NULL` for none: relative bins then come
#'   out empty.
#' @noRd
sql_climatology_wide <- function(climatology = NULL) {
  if (is.null(climatology)) {
    tmpl_climatology_wide_empty
  } else {
    sprintf(tmpl_climatology_wide, climatology)
  }
}

#' Days per absolute and relative bin, per week or month before each birth
#'
#' Covers the births whose birth date (week) or birth month (month) falls in
#' `[window_start, window_end)`; the exposure scan is limited to that window.
#' @inheritParams sql_birth_exposure
#' @inheritParams sql_climatology_wide
#' @param variable A name of `bin_variables`.
#' @param window_start,window_end Batch window (Date or "YYYY-MM-DD").
#' @param max_date Last date with non-missing exposure (week0_max_date /
#'   month0_max_date from `sql_bins_bounds()`).
#' @noRd
sql_birth_bins <- function(period = c("week", "month"), births, clusters,
                           exposure, climatology, variable, window_start,
                           window_end, max_date) {
  period <- match.arg(period)
  cfg <- bin_variables[[variable]]
  stopifnot(!is.null(cfg))
  tmpl <- switch(period,
    week = tmpl_birth_bins_week,
    month = tmpl_birth_bins_month
  )
  sprintf(
    tmpl,
    births,
    clusters,
    format(window_start),
    format(window_end),
    exposure,
    format(window_start),
    format(window_end),
    sql_climatology_wide(climatology),
    format(max_date),
    abs_bin_case_sql(cfg),
    rel_bin_case_sql,
    abs_bin_values_sql(cfg),
    variable,
    variable
  )
}

#' Per-cluster deciles of daily values over a reference period
#'
#' @param exposure Long-format daily exposure table.
#' @param start,end Reference period, "YYYY-MM-DD", both included.
#' @noRd
sql_cluster_climatology <- function(exposure, start, end) {
  sprintf(tmpl_cluster_climatology, exposure, start, end)
}
