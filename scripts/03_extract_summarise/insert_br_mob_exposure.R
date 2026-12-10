message(sprintf("START %s", Sys.time()))
source(here::here("R/setup.R"))
load_env()

# Links every birth in br_dhs (b3, the Century Month Code of birth - present
# for essentially all BR records, unlike b18 which only exists for the
# subset in br_dhs_dob) to its cluster's exposure history in one of the
# long-format dhs_geolink_db tables (lghap_pm25, lghap_aod, era5_t2m,
# era5_tp, ...) and collapses the 12 calendar months before the birth month
# into 12 monthly stats, plus month 0 (the birth month itself).
#
# All countries in br_dhs are processed for a given variable, intersected
# with whatever countries that exposure table covers (b3 has no missingness
# in br_dhs - see scripts/01_download/DHS_br.R).
#
# Per birth:
#   birth_month_date = first day of the Gregorian month encoded by b3
#                       (DHS Century Month Code: month 1 = 1900-01)
#   month 0  = the birth month itself (birth_month_date .. end of that month)
#   month 1  = the calendar month immediately before birth_month_date
#   month 12 = the most distant month in the window (12 months before)
# Months 1-12 are the original pre-birth window: filtering month >= 1 gives
# exactly the pre-month-0 output.
# Each month's value is the mean of the daily stat (mean/min/max) already
# computed in the source table - i.e. monthly mean-of-daily-mean,
# mean-of-daily-max, mean-of-daily-min. Births whose full 12-month window
# doesn't fit inside the source table's date coverage are dropped entirely
# (see eligible_births below) rather than kept with a truncated history.
# Month 0 does NOT affect eligibility: it is complete-or-absent - included
# only if the whole birth month falls inside the source table's coverage
# (has_month0), otherwise that birth simply has no month-0 rows (typically
# births in the last month of coverage).
#
# bord (birth order number) is carried through as the birth-level id
# alongside caseid: caseid alone is not unique within a mother's birth
# history (one row per child), but (SurveyId, caseid, bord) is.

# Variable -> source folder under dhs_geolink_db. Add an entry here to link
# br_dhs against another long-format exposure table.
exposure_sources <- list(
  PM25 = "psu_lghap_pm25",
  AOD = "psu_lghap_aod",
  T2M = "psu_era5_t2m",
  TP = "psu_era5_tp",
  UTCI = "psu_era5_utci"
)

# Which variables to process this run.
vars_to_process <- c("PM25", "T2M", "TP", "UTCI")

db_base <- file.path(Sys.getenv("DATA_OUT_FOLDER"), "dhs_geolink_db")
br_dir <- file.path(db_base, "br_dhs")
psu_metadata_path <- file.path(db_base, "psu_metadata.parquet")

mob_countries <- gsub(
  "^BR_|\\.parquet$",
  "",
  list.files(br_dir, pattern = "\\.parquet$")
)

link_birth_month_exposure <- function(var) {
  source_dir <- file.path(db_base, exposure_sources[[var]])
  out_dir <- file.path(db_base, sprintf("br_mob_%s", tolower(var)))
  dir.create(out_dir, showWarnings = FALSE, recursive = TRUE)

  countries <- intersect(
    mob_countries,
    gsub(
      "^.*_|\\.parquet$",
      "",
      list.files(source_dir, pattern = "\\.parquet$")
    )
  )
  message(sprintf(
    "%s: linking %d countries (br_dhs x %s)",
    var,
    length(countries),
    exposure_sources[[var]]
  ))

  for (cc in sort(countries)) {
    out_path <- file.path(out_dir, sprintf("br_mob_%s_%s.parquet", var, cc))

    # A 0-byte file means a previous run's COPY started but was interrupted
    # (session teardown, OOM, etc.) before finishing - file.exists() alone
    # would treat that as "done" forever and silently skip it every time.
    if (file.exists(out_path) && file.size(out_path) > 0) {
      message(sprintf("  %s/%s: already done, skipping", var, cc))
      next
    }

    message(sprintf("  %s/%s", var, cc))

    con <- DBI::dbConnect(duckdb::duckdb(), dbdir = ":memory:")

    # India's exposure tables run to ~1.4 billion rows (vs. tens of millions
    # for every other country) - without a cap, DuckDB's default is "use all
    # available RAM" and all available cores. A SIGKILL from the kernel
    # bypasses tryCatch entirely, which is why a run can die on IA without
    # ever logging an "ERROR processing" line - confirmed in practice: on a
    # 125GB/28-core box, memory_limit=100GB with no thread cap still got
    # OOM-killed on IA (the COPY itself finished; the post-COPY sanity checks
    # below, which re-scan the raw source, pushed it over). Capping threads
    # matters as much as memory_limit - each thread's local hash join/
    # aggregate buffers aren't fully counted against memory_limit, so fewer
    # threads means less overshoot (same fix as 02_insert_era5.R). temp_
    # directory lets whatever doesn't fit in memory_limit spill to disk.
    spill_dir <- file.path(
      Sys.getenv("ERA5_SPILL_DIR"),
      "duckdb_spill",
      "br_mob_exposure",
      sprintf("%s_%s", var, cc)
    )
    dir.create(spill_dir, showWarnings = FALSE, recursive = TRUE)
    DBI::dbExecute(con, "SET memory_limit='64GB'")
    DBI::dbExecute(con, "SET threads=4")
    DBI::dbExecute(con, "SET preserve_insertion_order=false")
    DBI::dbExecute(con, sprintf("SET temp_directory='%s'", spill_dir))

    tryCatch(
      {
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
             ) TO '%s' (FORMAT PARQUET, COMPRESSION 'zstd')",
            file.path(br_dir, sprintf("BR_%s.parquet", cc)),
            psu_metadata_path,
            file.path(
              source_dir,
              list.files(
                source_dir,
                pattern = sprintf("_%s\\.parquet$", cc)
              )
            ),
            var,
            out_path
          )
        )

        # Sanity-check the written output against the birth-level input, at
        # two levels:
        # - input -> eligible: births/clusters dropped by the eligible_births
        #   coverage-window filter are EXPECTED (see header comment) and just
        #   logged for visibility.
        # - eligible -> output: this drop should ideally be ~0, since every
        #   eligible birth's window sits inside the exposure table's overall
        #   date range - any further loss here comes from day-level gaps in
        #   that specific cluster's data (e.g. cloud-gap days in AOD), not the
        #   coverage-window filter, and is worth watching. Output must never
        #   exceed eligible, which would signal a join fanning out rows.
        # - month must always be in [0, 12] (guaranteed by the query's WHERE
        #   clause, checked here as a belt-and-braces regression check).
        # - births in the output without month 0 are logged as a NOTE: either
        #   the birth month runs past the coverage end (expected) or that
        #   cluster has no data for that month.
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
             output AS (SELECT * FROM read_parquet('%s'))
             SELECT
               (SELECT COUNT(DISTINCT DHSID) FROM births) AS n_clusters_input,
               (SELECT COUNT(DISTINCT DHSID) FROM eligible_births) AS n_clusters_eligible,
               (SELECT COUNT(DISTINCT DHSID) FROM output) AS n_clusters_output,
               (SELECT COUNT(DISTINCT (SurveyId, caseid, bord)) FROM births) AS n_births_input,
               (SELECT COUNT(DISTINCT (SurveyId, caseid, bord)) FROM eligible_births) AS n_births_eligible,
               (SELECT COUNT(DISTINCT (SurveyId, caseid, bord)) FROM output) AS n_births_output,
               (SELECT COUNT(*) FROM output WHERE month < 0 OR month > 12) AS n_bad_months,
               (SELECT COUNT(DISTINCT (SurveyId, caseid, bord)) FROM output)
                 - (SELECT COUNT(DISTINCT (SurveyId, caseid, bord)) FROM output WHERE month = 0)
                 AS n_births_no_month0",
            file.path(br_dir, sprintf("BR_%s.parquet", cc)),
            psu_metadata_path,
            file.path(
              source_dir,
              list.files(
                source_dir,
                pattern = sprintf("_%s\\.parquet$", cc)
              )
            ),
            out_path
          )
        )

        message(sprintf(
          "    checks: clusters %d input -> %d eligible -> %d output | births %d input -> %d eligible -> %d output | bad months %d",
          checks$n_clusters_input,
          checks$n_clusters_eligible,
          checks$n_clusters_output,
          checks$n_births_input,
          checks$n_births_eligible,
          checks$n_births_output,
          checks$n_bad_months
        ))
        if (checks$n_clusters_output > checks$n_clusters_eligible) {
          message(sprintf(
            "    WARNING: %s/%s has MORE clusters in output (%d) than eligible (%d)",
            var,
            cc,
            checks$n_clusters_output,
            checks$n_clusters_eligible
          ))
        }
        if (checks$n_births_output > checks$n_births_eligible) {
          message(sprintf(
            "    WARNING: %s/%s has MORE births in output (%d) than eligible (%d)",
            var,
            cc,
            checks$n_births_output,
            checks$n_births_eligible
          ))
        }
        if (checks$n_births_output < checks$n_births_eligible) {
          message(sprintf(
            "    NOTE: %s/%s dropped %d eligible births with no exposure rows in their window (data gaps, not coverage filter)",
            var,
            cc,
            checks$n_births_eligible - checks$n_births_output
          ))
        }
        if (checks$n_births_no_month0 > 0) {
          message(sprintf(
            "    NOTE: %s/%s has %d output births without month 0 (birth month runs past coverage end, or no data that month)",
            var,
            cc,
            checks$n_births_no_month0
          ))
        }
        if (checks$n_bad_months > 0) {
          message(sprintf(
            "    WARNING: %s/%s has %d rows with month outside [0, 12]",
            var,
            cc,
            checks$n_bad_months
          ))
        }
      },
      error = function(e) {
        message(sprintf(
          "    ERROR processing %s/%s: %s",
          var,
          cc,
          conditionMessage(e)
        ))
      },
      finally = {
        DBI::dbDisconnect(con, shutdown = TRUE)
        unlink(spill_dir, recursive = TRUE)
      }
    )
  }
}

for (var in vars_to_process) {
  link_birth_month_exposure(var)
}

# Update README.md with a clusters/births-by-variable overview table, counted
# across every country currently written under br_mob_<variable>/ (not just
# the variables processed in this run - so the table always reflects the
# full current state of the output, mirroring the br_dob_exposure overview
# table generated by insert_br_dob_exposure.R).
message("Updating README with br_mob exposure overview table...")

con <- DBI::dbConnect(duckdb::duckdb(), dbdir = ":memory:")

overview_rows <- lapply(names(exposure_sources), function(v) {
  dir_v <- file.path(db_base, sprintf("br_mob_%s", tolower(v)))
  files <- list.files(dir_v, pattern = "\\.parquet$", full.names = TRUE)
  # A country's output file can be a 0-byte stub if a previous run errored or
  # was interrupted mid-COPY; exclude those from the count rather than let
  # read_parquet() fail on the whole variable.
  # Countries/clusters/births are counted only where the exposure value is
  # non-missing, so the table reflects data actually available.
  empty <- files[file.size(files) == 0]
  if (length(empty) > 0) {
    message(sprintf(
      "  NOTE: excluding %d empty/corrupt output file(s) from %s overview: %s",
      length(empty),
      v,
      paste(basename(empty), collapse = ", ")
    ))
  }
  files <- files[file.size(files) > 0]
  if (length(files) == 0) {
    return(data.frame(
      variable = v,
      n_countries = 0L,
      n_clusters = 0L,
      n_births = 0L
    ))
  }
  stats <- DBI::dbGetQuery(
    con,
    sprintf(
      "SELECT
         COUNT(DISTINCT LEFT(SurveyId, 2)) AS n_countries,
         COUNT(DISTINCT DHSID) AS n_clusters,
         COUNT(DISTINCT (SurveyId, caseid, bord)) AS n_births
       FROM read_parquet([%s])
       WHERE value IS NOT NULL",
      paste(sprintf("'%s'", files), collapse = ", ")
    )
  )
  data.frame(
    variable = v,
    n_countries = stats$n_countries,
    n_clusters = stats$n_clusters,
    n_births = stats$n_births
  )
})

DBI::dbDisconnect(con, shutdown = TRUE)

overview <- do.call(rbind, overview_rows)

overview_lines <- c(
  "| Variable | Countries | Clusters | Births |",
  "| --- | ---: | ---: | ---: |"
)
for (i in seq_len(nrow(overview))) {
  row <- overview[i, ]
  overview_lines <- c(
    overview_lines,
    sprintf(
      "| %s | %d | %s | %s |",
      row$variable,
      row$n_countries,
      format(row$n_clusters, big.mark = ",", scientific = FALSE),
      format(row$n_births, big.mark = ",", scientific = FALSE)
    )
  )
}

writeLines(overview_lines, "br_mob_exposure_overview_table.md")

readme_path <- "README.md"
readme_lines <- readLines(readme_path, warn = FALSE)
table_start <- "<!-- br_mob_exposure_overview_table:start -->"
table_end <- "<!-- br_mob_exposure_overview_table:end -->"
start_idx <- match(table_start, readme_lines)
end_idx <- match(table_end, readme_lines)

if (!is.na(start_idx) && !is.na(end_idx) && end_idx > start_idx) {
  readme_lines <- c(
    readme_lines[seq_len(start_idx)],
    overview_lines,
    readme_lines[end_idx:length(readme_lines)]
  )
  writeLines(readme_lines, readme_path)
}

message("Done.")
message(sprintf("END %s", Sys.time()))
