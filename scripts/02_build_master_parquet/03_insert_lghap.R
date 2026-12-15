# Builds the lghap_pm25 / lghap_aod master parquet tables (one file per DHS
# country code) by concatenating the monthly per-country files produced by
# scripts/01_download/LGHAP.R.
#
# Each monthly file (e.g. "Albania_202001.parquet") is already one row per
# cluster x date x stat, so no aggregation is needed here — just concatenate
# every month for a country into a single file, sorted by date. Output
# follows the same scheme as era5_t2m: one parquet per DHS country code (the
# 2-letter prefix of DHSID), named "<VAR>_<CC>.parquet" under
# out/dhs_geolink_db/lghap_<var>.
#
# Processed one country at a time (not a single COPY ... PARTITION_BY across
# all countries) for two reasons, both confirmed by a smoke test before this
# was wired in:
#   1. PARTITION_BY reshuffles rows across partitions during the write, so
#      an ORDER BY on the combined query does NOT carry through to sorted
#      per-country output files — only a plain COPY to a single file
#      respects ORDER BY.
#   2. It keeps each country's failure isolated (see tryCatch below) instead
#      of one bad file taking down the whole variable's join.
#
# Sorted by date, not DHSID: DHSID is only ever used as a join key in this
# codebase (see example_query_db.R), which DuckDB does as a hash join that
# doesn't benefit from sort order. date is what's actually filtered on
# (`filter(year == 2020)`), so it's what benefits from row-group pruning.

source(here::here("scripts/R/setup.R"))
load_env()


sexratio_drive <- T
countries_filter <- "Ethiopia"
# Restrict to some variables ("PM25", "AOD"); NULL = all.
vars_filter <- "PM25"

if (sexratio_drive) {
  Sys.setenv(DATA_IN_FOLDER = "/mnt/ndph/SEXRATIO/data/in")
}

monthly_base <- file.path(Sys.getenv("DATA_IN_FOLDER"), "LGHAP", "monthly")
out_base <- file.path(Sys.getenv("DATA_OUT_FOLDER"), "dhs_geolink_db")

message("Joining monthly LGHAP files into per-country outputs...")

# A failed country writes a log here and the loop moves on to the next
# one, rather than a single COPY error (disk full, a malformed monthly
# file, etc.) taking down the whole join and leaving an open connection
# or a half-written temp file behind.
join_log_dir <- here::here("logs", "lghap_join")
dir.create(
  file.path(join_log_dir, "failed"),
  showWarnings = FALSE,
  recursive = TRUE
)

lghap_vars <- sub(
  "^lghap_",
  "",
  list.dirs(monthly_base, full.names = FALSE, recursive = FALSE)
)
if (!is.null(vars_filter)) {
  lghap_vars <- intersect(lghap_vars, vars_filter)
}

for (var in lghap_vars) {
  monthly_dir <- file.path(monthly_base, paste0("lghap_", var))
  out_dir <- file.path(out_base, paste0("psu_lghap_", tolower(var)))
  dir.create(out_dir, showWarnings = FALSE, recursive = TRUE)

  monthly_files <- list.files(
    monthly_dir,
    pattern = "\\.parquet$",
    full.names = TRUE
  )
  base_names <- basename(monthly_files)
  var_countries <- sort(unique(sub("_[0-9]{6}\\.parquet$", "", base_names)))

  if (!is.null(countries_filter)) {
    var_countries <- intersect(var_countries, countries_filter)
  }

  message(sprintf(
    "  %s: joining %d countries (%d monthly files) from %s",
    var,
    length(var_countries),
    length(monthly_files),
    monthly_dir
  ))

  join_results <- lapply(var_countries, function(country) {
    con <- NULL
    tmp_path <- NULL

    status <- tryCatch(
      {
        # Match by literal filename prefix (not regex) so country names
        # with spaces/apostrophes (e.g. "Cote d'Ivoire") can't break
        # pattern matching.
        prefix <- paste0(country, "_")
        is_match <- startsWith(base_names, prefix) &
          grepl(
            "^[0-9]{6}\\.parquet$",
            substring(base_names, nchar(prefix) + 1)
          )
        files <- monthly_files[is_match]
        if (length(files) == 0) {
          stop("no monthly files matched")
        }

        con <- DBI::dbConnect(duckdb::duckdb(), dbdir = ":memory:")
        # Spill on local disk when LGHAP_SPILL_DIR is set: spilling to the
        # network drive corrupted a temp block on India's join (2026-12-15,
        # "Corrupt temporary file: decompressed block is 0 bytes").
        spill_dir <- file.path(
          Sys.getenv(
            "LGHAP_SPILL_DIR",
            file.path(Sys.getenv("DATA_IN_FOLDER"), "LGHAP", "duckdb_spill")
          ),
          country
        )
        dir.create(spill_dir, showWarnings = FALSE, recursive = TRUE)
        DBI::dbExecute(con, "SET memory_limit='20GB'")
        # Escaped for the same reason as files_sql below — a literal '
        # in a country name (e.g. "Cote d'Ivoire") ends up in spill_dir
        # too, which would otherwise break this string literal.
        DBI::dbExecute(
          con,
          sprintf(
            "SET temp_directory='%s'",
            gsub("'", "''", spill_dir, fixed = TRUE)
          )
        )

        # SQL-escape each path — a literal ' in a country name (e.g.
        # "Cote d'Ivoire") ends up in the file path too, which would
        # otherwise break the SQL string literal below.
        files_sql <- paste0(
          "'",
          gsub("'", "''", files, fixed = TRUE),
          "'",
          collapse = ", "
        )

        # stop()s if a country's files somehow carry more than one DHS
        # country code, rather than silently picking one.
        cc_check <- DBI::dbGetQuery(
          con,
          sprintf(
            "SELECT DISTINCT substr(DHSID, 1, 2) AS cc
             FROM read_parquet([%s], union_by_name = true)",
            files_sql
          )
        )
        if (nrow(cc_check) != 1) {
          stop(sprintf(
            "expected exactly one DHS country code, found %d: %s",
            nrow(cc_check),
            paste(cc_check$cc, collapse = ", ")
          ))
        }
        cc <- cc_check$cc[1]

        out_path <- file.path(
          out_dir,
          sprintf("%s_%s.parquet", toupper(var), cc)
        )
        # Write under a temp name first and rename into place, so a
        # process kill mid-COPY can never leave a truncated file at the
        # real output path.
        tmp_path <- file.path(
          out_dir,
          sprintf(".tmp_%s_%s.parquet", toupper(var), cc)
        )

        # Monthly files written before extract_day() converted NaN to NA
        # store the mean of an empty buffer (472 island/coastal clusters)
        # as NaN, which DuckDB doesn't treat as NULL - it would propagate
        # through avg() into the br_* tables. Normalise to NULL here too.
        #
        # DICTIONARY_SIZE_LIMIT 1 turns off parquet dictionary encoding
        # (forces PLAIN). Since DuckDB 1.5 the writer dictionary-encodes
        # DHSID; with rows sorted by date every row group holds nearly all
        # of a country's cluster IDs, so each of the ~thousands of row
        # groups repeats the full ID dictionary (Egypt AOD: DHSID 41MB ->
        # 229MB). PLAIN + zstd compresses the repeating IDs far better.
        DBI::dbExecute(
          con,
          sprintf(
            "COPY (
               SELECT country, DHSID, file_source, date, stat,
                      CASE WHEN isnan(value) THEN NULL ELSE value END AS value,
                      variable
               FROM read_parquet([%s], union_by_name = true)
               ORDER BY date
             ) TO '%s' (FORMAT PARQUET, COMPRESSION 'zstd', DICTIONARY_SIZE_LIMIT 1)",
            files_sql,
            tmp_path
          )
        )

        if (!file.rename(tmp_path, out_path)) {
          # Cross-device fallback: file.rename() fails if out_dir ends up
          # on a different filesystem than tmp_path.
          file.copy(tmp_path, out_path, overwrite = TRUE)
          file.remove(tmp_path)
        }
        tmp_path <- NULL

        # LGHAP values are never exactly 0 (NoData is 32767): a min = 0
        # cluster-day means a raster read silently returned zeros. Warn rather than
        # fail, so the table still gets built; re-extract the listed months.
        min0 <- DBI::dbGetQuery(
          con,
          sprintf(
            "SELECT strftime(date, '%%Y%%m') AS ym, COUNT(*) AS n
             FROM read_parquet('%s')
             WHERE stat = 'min' AND value = 0
             GROUP BY 1 ORDER BY 1",
            gsub("'", "''", out_path, fixed = TRUE)
          )
        )
        if (nrow(min0) > 0) {
          message(sprintf(
            "  WARNING %s/%s: %d cluster-days with min = 0 (bad raster read?) in months %s",
            var,
            country,
            sum(min0$n),
            paste(min0$ym, collapse = ", ")
          ))
        }

        "joined"
      },
      error = function(e) {
        message(sprintf(
          "  %s/%s: JOIN FAILED — %s",
          var,
          country,
          conditionMessage(e)
        ))
        writeLines(
          c(
            paste0("variable: ", var),
            paste0("country: ", country),
            paste0("error: ", conditionMessage(e)),
            paste0("timestamp: ", format(Sys.time(), "%Y-%m-%d %H:%M:%S")),
            "---"
          ),
          file.path(
            join_log_dir,
            "failed",
            paste0(var, "_", gsub("[^A-Za-z0-9]+", "_", country), ".log")
          )
        )
        "failed"
      },
      finally = {
        # Runs on both the success and error paths, so a mid-COPY failure
        # never leaves an open DuckDB connection or a stale .tmp_ file
        # for the next run to trip over.
        if (!is.null(con) && DBI::dbIsValid(con)) {
          DBI::dbDisconnect(con, shutdown = TRUE)
        }
        if (!is.null(tmp_path) && file.exists(tmp_path)) {
          unlink(tmp_path)
        }
      }
    )

    list(country = country, status = status)
  })

  n_ok <- sum(vapply(
    join_results,
    function(r) r$status == "joined",
    logical(1)
  ))
  message(sprintf(
    "  %s: %d/%d countries joined. Failure logs: %s",
    var,
    n_ok,
    length(join_results),
    file.path(join_log_dir, "failed")
  ))
}
