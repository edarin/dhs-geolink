# Builds the psu_lghap_pm25 / psu_lghap_aod tables from the monthly files
# written by scripts/01_download/LGHAP.R.
#
# What to build comes from logs/plan.json (run scripts/plan.R first). Each
# planned file is one segment of a table (see scripts/R/segments.R):
#   PM25_GN.parquet            a country's first file
#   PM25_GN_GN2024DHS.parquet  a survey added later, all dates
#   PM25_GN_y2026.parquet      a year added later, all covered surveys
# and is the concatenation of the item's monthly files
# (<CountryName>_<YYYYMM>[_<tag>].parquet, one row per cluster x date x
# stat), sorted by date. An item is built only once all its months are
# extracted. Each file is recorded in dhs_geolink_db/_segments.csv once
# written.
#
# Sorted by date, not DHSID: DHSID is only ever used as a join key in this
# codebase (see example_query_db.R), which DuckDB does as a hash join that
# doesn't benefit from sort order. date is what's actually filtered on
# (`filter(year == 2020)`), so it's what benefits from row-group pruning.
# One file per COPY (not PARTITION_BY), since PARTITION_BY does not keep the
# ORDER BY.
#
# Optional CLI arguments: variable (PM25, AOD or all) and comma-separated
# DHS country codes, e.g. Rscript 03_insert_lghap.R PM25 GN,KE

source(here::here("scripts/R/setup.R"))
source(here::here("scripts/R/lghap_download.R"))
source(here::here("scripts/R/segments.R"))
load_env()

lghap_tables <- c(PM25 = "psu_lghap_pm25", AOD = "psu_lghap_aod")

cli_args <- commandArgs(trailingOnly = TRUE)
vars <- if (length(cli_args) >= 1 && toupper(cli_args[1]) != "ALL") {
  toupper(cli_args[1])
} else {
  names(lghap_tables)
}
stopifnot(all(vars %in% names(lghap_tables)))
only_countries <- if (length(cli_args) >= 2) {
  toupper(strsplit(cli_args[2], ",")[[1]])
} else {
  NULL
}

monthly_base <- file.path(Sys.getenv("DATA_IN_FOLDER"), "LGHAP", "monthly")
out_base <- db_dir()
tables <- pipeline_tables()

dhs_names <- read_parquet(
  file.path(out_base, "psu_metadata.parquet"),
  col_select = c("file_source", "CountryName")
) |>
  distinct()

# DuckDB spills to local disk (SPILL_DIR in .env): spilling to the network
# drive corrupted a temp block on India's join (2026-12-15, "Corrupt
# temporary file: decompressed block is 0 bytes").
spill_root <- Sys.getenv(
  "SPILL_DIR",
  unset = file.path(Sys.getenv("DATA_IN_FOLDER"), "LGHAP", "duckdb_spill")
)

# A failed item writes a log here and the loop moves on to the next one.
join_log_dir <- here::here("logs", "lghap_join")

print_data_paths(
  Reads = c(
    "planned work" = here::here("logs", "plan.json"),
    "clusters" = file.path(out_base, "psu_metadata.parquet"),
    "cluster values, one file per month" = monthly_base
  ),
  Writes = c(
    file.path(out_base, lghap_tables[vars]),
    "manifest" = segments_path(out_base)
  ),
  "Temporary files" = c("DuckDB" = file.path(spill_root, "lghap")),
  Logs = join_log_dir
)

dir.create(
  file.path(join_log_dir, "failed"),
  showWarnings = FALSE,
  recursive = TRUE
)

sql_str <- function(x) paste0("'", gsub("'", "''", x, fixed = TRUE), "'")

for (var in vars) {
  tbl <- tables[tables$table == lghap_tables[[var]], ]
  work <- pending_work(tbl$table)
  if (!is.null(only_countries)) {
    work <- work[work$country %in% only_countries, ]
  }
  dir.create(file.path(out_base, tbl$dir), showWarnings = FALSE)

  message(sprintf("%s: %d file(s) to build", var, nrow(work)))

  status <- vapply(seq_len(nrow(work)), function(i) {
    item <- work[i, ]
    units <- item$units[[1]]
    label <- paste0(
      var, "_", item$country,
      ifelse(is.na(item$tag), "", paste0("_", item$tag))
    )
    con <- NULL
    tmp_path <- NULL

    tryCatch(
      {
        country_name <- unique(
          dhs_names$CountryName[dhs_names$file_source %in% units]
        )
        if (length(country_name) != 1) {
          stop(sprintf(
            "expected one country name for the item's units, found %d",
            length(country_name)
          ))
        }

        files <- lghap_monthly_file(
          monthly_base,
          var,
          country_name,
          lghap_item_months(item$date_from, item$date_to),
          item$tag
        )
        missing <- files[!file.exists(files)]
        if (length(missing) > 0) {
          message(sprintf(
            "  %s: %d of %d months not extracted yet (e.g. %s), skipped. Run 01_download/LGHAP.R.",
            label,
            length(missing),
            length(files),
            basename(missing[1])
          ))
          return("skipped")
        }

        con <- DBI::dbConnect(duckdb::duckdb(), dbdir = ":memory:")
        spill_dir <- file.path(spill_root, "lghap", label)
        dir.create(spill_dir, showWarnings = FALSE, recursive = TRUE)
        DBI::dbExecute(con, "SET memory_limit='20GB'")
        DBI::dbExecute(con, sprintf("SET temp_directory=%s", sql_str(spill_dir)))

        files_sql <- paste(sql_str(files), collapse = ", ")
        out_path <- file.path(out_base, item$file)
        # Written under a temporary name and checked before it is moved into
        # place, so the real path never holds a partial or unchecked file.
        tmp_path <- file.path(dirname(out_path), paste0(".tmp_", basename(out_path)))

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
             ) TO %s (FORMAT PARQUET, COMPRESSION 'zstd', DICTIONARY_SIZE_LIMIT 1)",
            files_sql,
            sql_str(tmp_path)
          )
        )

        # The file must hold exactly the item's units, all of this country.
        coverage <- DBI::dbGetQuery(
          con,
          sprintf(
            "SELECT file_source AS unit, count(DISTINCT DHSID) AS n,
                    count(DISTINCT substr(DHSID, 1, 2)) AS n_cc,
                    min(substr(DHSID, 1, 2)) AS cc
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
        if (any(coverage$n_cc != 1) || any(coverage$cc != item$country)) {
          stop("DHSID country codes do not all match ", item$country)
        }

        # LGHAP values are never exactly 0 (NoData is 32767): a min = 0
        # cluster-day means a raster read silently returned zeros. Warn
        # rather than fail, so the table still gets built; re-extract the
        # listed months.
        min0 <- DBI::dbGetQuery(
          con,
          sprintf(
            "SELECT strftime(date, '%%Y%%m') AS ym, COUNT(*) AS n
             FROM read_parquet(%s)
             WHERE stat = 'min' AND value = 0
             GROUP BY 1 ORDER BY 1",
            sql_str(tmp_path)
          )
        )
        if (nrow(min0) > 0) {
          message(sprintf(
            "  WARNING %s: %d cluster-days with min = 0 (bad raster read?) in months %s",
            label,
            sum(min0$n),
            paste(min0$ym, collapse = ", ")
          ))
        }

        move_into_place(tmp_path, out_path)
        tmp_path <- NULL
        record_segment(
          table = tbl$table,
          file = item$file,
          country = item$country,
          coverage = data.frame(
            unit = coverage$unit,
            n = coverage$n,
            date_from = item$date_from,
            date_to = item$date_to
          )
        )
        message(sprintf("  %s: written and recorded %s", label, item$file))
        "joined"
      },
      error = function(e) {
        message(sprintf("  %s: JOIN FAILED, %s", label, conditionMessage(e)))
        writeLines(
          c(
            paste0("file: ", item$file),
            paste0("error: ", conditionMessage(e)),
            paste0("timestamp: ", format(Sys.time(), "%Y-%m-%d %H:%M:%S")),
            "---"
          ),
          file.path(join_log_dir, "failed", paste0(label, ".log"))
        )
        "failed"
      },
      finally = {
        # Runs on both the success and error paths, so a mid-COPY failure
        # never leaves an open DuckDB connection or a stale .tmp_ file.
        if (!is.null(con) && DBI::dbIsValid(con)) {
          DBI::dbDisconnect(con, shutdown = TRUE)
        }
        if (!is.null(tmp_path) && file.exists(tmp_path)) {
          unlink(tmp_path)
        }
      }
    )
  }, "")

  message(sprintf(
    "%s: %d joined, %d skipped, %d failed. Failure logs: %s",
    var,
    sum(status == "joined"),
    sum(status == "skipped"),
    sum(status == "failed"),
    file.path(join_log_dir, "failed")
  ))
}
