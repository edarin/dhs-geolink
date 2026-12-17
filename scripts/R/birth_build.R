# Builds the birth exposure tables: br_{dob,mob}_<var> and
# br_{dob,mob}_<var>_bins. Shared by the four
# scripts/03_extract_summarise/insert_br_*.R scripts, which say what their
# tables hold. Needs scripts/R/setup.R, segments.R and sort_parquet.R.
#
# What to build comes from logs/plan.json (scripts/plan.R). Each item is one
# file: <prefix>_<CC>[_<tag>].parquet, of type
#   country  a country's first file, all its surveys (no tag)
#   survey   a survey added later (tag GN2024DHS)
#   topup    the exposure table now ends later (tag y2026): births that were
#            not eligible before, and the week 0 / month 0 that births near the
#            old end could not have. Only (birth, week/month) pairs that no
#            file holds yet are written.
#
# The queries are in R/birth_sql.R (package). Output is written to a temporary
# name, checked, moved into place and recorded in the manifest. An item that
# fails a check is not kept.

# Differences between the weekly and the monthly tables. `birth_date` and
# `lookback` repeat the eligibility rule of R/birth_sql.R, for the checks.
birth_periods <- list(
  week = list(
    column = "week", last = 52L, max_days = 7L,
    birth_date = "DATE '1899-12-30' + b.b18",
    lookback = "INTERVAL 364 DAY",
    threads = 8L
  ),
  month = list(
    column = "month", last = 12L, max_days = 31L,
    birth_date = "MAKE_DATE(1900 + (b.b3 - 1) // 12, ((b.b3 - 1) % 12) + 1, 1)",
    lookback = "INTERVAL 12 MONTH",
    threads = 4L
  )
)

# Bins are built in batches of births, by date of birth. A birth recode covers
# a mother's whole birth history (often 40+ years back), so a single query has
# to hash the country's whole exposure history against all its births at once.
# For India (1.27M births, 1.4B exposure rows) that ran 12h and spilled 700GB+
# without finishing. With fixed date windows, the exposure scan is limited to
# each window's own ~4 years, whatever the size of the country.
batch_width_days <- 1095 # ~3 calendar years

#' Table expression reading several parquet files
sql_files <- function(paths) {
  stopifnot(length(paths) > 0)
  sprintf("read_parquet([%s])", paste0("'", paths, "'", collapse = ", "))
}

#' Recorded files of one table and country, as absolute paths
country_files <- function(table, country, db = db_dir()) {
  segs <- read_segments(db)
  file.path(
    db, unique(segs$file[segs$table == table & segs$country == country])
  )
}

#' Births of a work item, as a table expression
#'
#' @param from Earliest b3 to keep (top-ups), or NULL for every birth.
sql_item_births <- function(tbl, item, from = NULL) {
  sprintf(
    "(SELECT * FROM %s WHERE SurveyId IN (%s)%s)",
    sql_files(country_files(tbl$births_from, item$country)),
    paste0("'", item$units[[1]], "'", collapse = ", "),
    if (is.null(from)) "" else sprintf(" AND b3 >= %d", from)
  )
}

#' DuckDB connection for one item
#'
#' India's exposure tables run to ~1.4 billion rows. Without a cap, DuckDB
#' takes all memory and cores, and gets killed by the kernel without an R
#' error. Capping threads matters as much as memory_limit: each thread's join
#' buffers are not fully counted against it. What does not fit spills to disk.
connect_item <- function(spill_dir, threads, keep_order) {
  dir.create(spill_dir, showWarnings = FALSE, recursive = TRUE)
  con <- DBI::dbConnect(duckdb::duckdb(), dbdir = ":memory:")
  DBI::dbExecute(con, "SET memory_limit='64GB'")
  DBI::dbExecute(con, sprintf("SET threads=%d", threads))
  DBI::dbExecute(con, sprintf("SET temp_directory='%s'", spill_dir))
  if (!keep_order) {
    DBI::dbExecute(con, "SET preserve_insertion_order=false")
  }
  con
}

#' Leave out the (birth, week/month) pairs that earlier files already hold
sql_only_new <- function(select_sql, existing, period) {
  sprintf(
    "SELECT n.* FROM (%s) n
     ANTI JOIN (SELECT DISTINCT SurveyId, caseid, bord, %2$s FROM %3$s) o
       ON n.SurveyId = o.SurveyId AND n.caseid = o.caseid
      AND n.bord = o.bord AND n.%2$s = o.%2$s",
    select_sql, period, existing
  )
}

#' Write the bins of one item to `out`
#'
#' Batches are kept in `<table>/_batches_tmp/<label>` until the item is done,
#' so an interrupted run resumes. They are reused only if the queries and
#' their input files are the same as when they were written.
write_bins <- function(con, out, period, inputs, variable, existing, work_dirs) {
  bounds <- DBI::dbGetQuery(con, sql_bins_bounds(
    period,
    births = inputs$births, clusters = inputs$clusters,
    exposure = inputs$exposure
  ))
  # No eligible birth: one empty window, so that the file still gets the
  # table's columns.
  if (is.na(bounds$n) || bounds$n == 0) {
    first <- last <- as.Date("1900-01-01")
  } else {
    first <- as.Date(bounds$min_bd)
    last <- as.Date(bounds$max_bd)
  }
  # Last date with data: weeks 0 / months 0 that run past it are left out
  max_date <- as.Date(bounds[[paste0(period, "0_max_date")]])
  if (is.na(max_date)) max_date <- as.Date("1900-01-01")

  starts <- seq(first, last, by = batch_width_days)
  ends <- c(starts[-1], last + 1)
  queries <- vapply(seq_along(starts), function(i) {
    sql <- sql_birth_bins(
      period,
      births = inputs$births, clusters = inputs$clusters,
      exposure = inputs$exposure, climatology = inputs$climatology,
      variable = variable, window_start = starts[i], window_end = ends[i],
      max_date = max_date
    )
    if (is.null(existing)) sql else sql_only_new(sql, existing, period)
  }, "")

  signature <- rlang::hash(list(queries, file.info(inputs$files)[c("size", "mtime")]))
  signature_file <- file.path(work_dirs[["batches"]], "_signature")
  if (!file.exists(signature_file) ||
    !identical(readLines(signature_file, warn = FALSE), signature)) {
    unlink(work_dirs, recursive = TRUE)
    dir.create(work_dirs[["batches"]], recursive = TRUE, showWarnings = FALSE)
    writeLines(signature, signature_file)
  }

  for (i in seq_along(queries)) {
    batch <- file.path(work_dirs[["batches"]], sprintf("batch_%04d.parquet", i))
    if (file.exists(batch)) next
    DBI::dbExecute(con, sql_copy(queries[i], paste0(batch, ".part")))
    move_into_place(paste0(batch, ".part"), batch)
    message(sprintf(
      "    batch %d/%d (%s to %s) done", i, length(queries), starts[i], ends[i]
    ))
  }

  # Each birth is complete within its batch, so the batches only need
  # stacking. Sorting by bucket of women keeps a birth's rows together, which
  # compresses ~20x better than hash-join order (India: 16GB vs ~0.7GB); a
  # global ORDER BY would spill over 1TB for India.
  batches <- file.path(work_dirs[["batches"]], "batch_*.parquet")
  n <- DBI::dbGetQuery(con, sprintf(
    "SELECT count(*) AS n FROM read_parquet('%s')", batches
  ))$n
  if (n == 0) {
    DBI::dbExecute(
      con, sql_copy(sprintf("SELECT * FROM read_parquet('%s')", batches), out)
    )
  } else {
    sort_parquet_by_bucket(
      con,
      src = batches, out_path = out,
      sort_key = sprintf(
        "SurveyId, caseid, bord, stat, bin_type, %s, bin", period
      ),
      tmp_dir = work_dirs[["sort"]]
    )
  }
}

#' Compare an item's output with its births
#'
#' Prints the number of clusters and births: in the input, eligible (their
#' whole window inside the exposure dates) and in the output. Fewer births in
#' the output than eligible means clusters without data on those dates, which
#' is expected. What the queries can never give is returned as problems.
check_item <- function(con, out, period, inputs, units, bins) {
  p <- birth_periods[[period]]
  checks <- DBI::dbGetQuery(con, paste0(
    "WITH births AS (
       SELECT b.SurveyId, b.caseid, b.bord, p.DHSID, ", p$birth_date, " AS birth_date
       FROM ", inputs$births, " b
       INNER JOIN ", inputs$clusters, " p
         ON b.SurveyId = p.SurveyId AND b.DHSCLUST = p.DHSCLUST
     ),
     coverage AS (
       SELECT min(date::DATE) AS min_date, max(date::DATE) AS max_date
       FROM ", inputs$exposure, "
     ),
     eligible AS (
       SELECT births.* FROM births, coverage
       WHERE birth_date - ", p$lookback, " >= min_date
         AND birth_date - INTERVAL 1 DAY <= max_date
     ),
     output AS (SELECT * FROM read_parquet('", out, "')),
     output_births AS (
       SELECT SurveyId, caseid, bord, DHSID,
              min(", period, ") AS first, max(", period, ") AS last
       FROM output GROUP BY ALL
     )
     SELECT
       (SELECT count(DISTINCT DHSID) FROM births) AS clusters_in,
       (SELECT count(DISTINCT DHSID) FROM eligible) AS clusters_eligible,
       (SELECT count(DISTINCT DHSID) FROM output_births) AS clusters_out,
       (SELECT count(DISTINCT (SurveyId, caseid, bord)) FROM births) AS births_in,
       (SELECT count(DISTINCT (SurveyId, caseid, bord)) FROM eligible) AS births_eligible,
       (SELECT count(DISTINCT (SurveyId, caseid, bord)) FROM output_births) AS births_out,
       (SELECT count(*) FROM output_births WHERE first < 0 OR last > ", p$last, ") AS bad_periods,
       (SELECT count(*) FROM output_births WHERE first > 0) AS no_period0"
  ))
  message(sprintf(
    "    clusters %d input -> %d eligible -> %d output | births %d input -> %d eligible -> %d output, %d without %s 0",
    checks$clusters_in, checks$clusters_eligible, checks$clusters_out,
    checks$births_in, checks$births_eligible, checks$births_out,
    checks$no_period0, period
  ))
  coverage <- DBI::dbGetQuery(con, sprintf(
    "SELECT SurveyId AS unit, count(DISTINCT (caseid, bord)) AS n
     FROM read_parquet('%s') GROUP BY 1", out
  ))

  problems <- c(
    if (checks$clusters_out > checks$clusters_eligible) "more clusters than eligible",
    if (checks$births_out > checks$births_eligible) "more births than eligible",
    if (checks$bad_periods > 0) {
      sprintf("births with a %s outside 0-%d", period, p$last)
    },
    if (!all(coverage$unit %in% units)) "surveys that are not in the plan"
  )
  if (bins) {
    # Bins split the days of a week or month: their sum cannot exceed it
    b <- DBI::dbGetQuery(con, sprintf(
      "SELECT count(*) FILTER (days > %d) AS too_many,
              count(*) FILTER (bin_type = 'absolute') AS absolute,
              count(*) FILTER (bin_type = 'relative') AS relative,
              count(*) FILTER (bin_type NOT IN ('absolute', 'relative')) AS other
       FROM (SELECT bin_type, sum(n_days) AS days FROM read_parquet('%s')
             GROUP BY SurveyId, caseid, bord, DHSID, %s, stat, bin_type)",
      p$max_days, out, period
    ))
    problems <- c(
      problems,
      if (b$too_many > 0) sprintf("%ss with more than %d days", period, p$max_days),
      if (b$other > 0) "unknown bin types",
      if (b$absolute > 0 && b$relative == 0) "no relative bins"
    )
  }
  list(problems = problems, coverage = coverage)
}

#' Build one work item
build_birth_item <- function(tbl, item, period, variable) {
  db <- db_dir()
  bins <- !is.na(tbl$climatology)
  label <- paste0(item$country, if (!is.na(item$tag)) paste0("_", item$tag))
  units <- item$units[[1]]
  message("  ", item$file)

  segs <- read_segments(db)
  exposure_end <- max(
    segs$date_to[segs$table == tbl$exposure & segs$country == item$country]
  )
  from <- existing <- NULL
  if (item$type == "topup") {
    built_to <- segs |>
      dplyr::filter(table == tbl$table, unit %in% units) |>
      dplyr::summarise(to = max(source_date_to), .by = unit)
    from <- topup_from_cmc(min(built_to$to))
    existing <- sql_files(country_files(tbl$table, item$country))
  }
  files <- c(
    country_files(tbl$births_from, item$country),
    country_files(tbl$exposure, item$country),
    if (bins) country_files(tbl$climatology, item$country),
    file.path(db, "psu_metadata.parquet")
  )
  inputs <- list(
    files = files,
    births = sql_item_births(tbl, item, from),
    clusters = sql_files(file.path(db, "psu_metadata.parquet")),
    exposure = sql_files(country_files(tbl$exposure, item$country)),
    climatology = if (bins) {
      sql_files(country_files(tbl$climatology, item$country))
    }
  )

  out_dir <- file.path(db, tbl$dir)
  dir.create(out_dir, showWarnings = FALSE, recursive = TRUE)
  path <- file.path(db, item$file)
  tmp <- file.path(out_dir, paste0(".tmp_", basename(path)))
  work_dirs <- c(
    batches = file.path(out_dir, "_batches_tmp", label),
    sort = file.path(out_dir, "_sort_tmp", label)
  )
  spill_dir <- file.path(Sys.getenv("SPILL_DIR"), "duckdb_spill", tbl$table, label)
  con <- connect_item(
    spill_dir,
    threads = if (bins) 4L else birth_periods[[period]]$threads,
    keep_order = !bins && period == "week"
  )
  on.exit({
    DBI::dbDisconnect(con, shutdown = TRUE)
    unlink(c(spill_dir, tmp), recursive = TRUE)
  })

  if (bins) {
    write_bins(con, tmp, period, inputs, variable, existing, work_dirs)
  } else {
    sql <- sql_birth_exposure(
      period,
      births = inputs$births, clusters = inputs$clusters,
      exposure = inputs$exposure, variable = variable
    )
    if (!is.null(existing)) {
      sql <- paste(
        sql_only_new(sql, existing, period),
        sprintf("ORDER BY caseid, bord, %s, stat", period)
      )
    }
    DBI::dbExecute(con, sql_copy(sql, tmp))
  }

  checked <- check_item(con, tmp, period, inputs, units, bins)
  if (length(checked$problems) > 0) {
    unlink(work_dirs, recursive = TRUE)
    stop("rejected: ", paste(checked$problems, collapse = "; "))
  }
  # Surveys in which no birth qualifies are recorded with n = 0, or the plan
  # would list them again.
  none <- setdiff(units, checked$coverage$unit)
  coverage <- rbind(
    checked$coverage, data.frame(unit = none, n = rep(0L, length(none)))
  )
  move_into_place(tmp, path)
  record_segment(
    tbl$table, item$file, item$country, coverage,
    source_date_to = exposure_end
  )
  unlink(work_dirs, recursive = TRUE)
}

#' Build the planned files of some birth exposure tables
#'
#' Items already recorded are skipped. An item that fails does not stop the
#' others; see [stop_if_failed()].
#'
#' @param table_names Tables to build, e.g. `"br_dob_t2m"`.
#' @param countries DHS country codes to restrict the run to, or NULL.
#' @return A list with `built` and `failed`, file names.
build_birth_tables <- function(table_names, countries = NULL) {
  tables <- pipeline_tables()
  plan <- read_plan()
  built <- failed <- character()
  for (name in table_names) {
    tbl <- tables[tables$table == name, ]
    period <- if (startsWith(name, "br_dob_")) "week" else "month"
    variable <- names(exposure_sources)[exposure_sources == tbl$exposure]
    work <- pending_work(name, plan)
    if (!is.null(countries)) work <- work[work$country %in% countries, ]
    message(sprintf("%s: %d file(s) to build", name, nrow(work)))
    for (i in seq_len(nrow(work))) {
      ok <- tryCatch(
        {
          build_birth_item(tbl, work[i, ], period, variable)
          TRUE
        },
        error = function(e) {
          message("    FAILED ", work$file[i], ": ", conditionMessage(e))
          FALSE
        }
      )
      if (ok) built <- c(built, work$file[i]) else failed <- c(failed, work$file[i])
    }
  }
  message(sprintf("%d file(s) built, %d failed.", length(built), length(failed)))
  list(built = built, failed = failed)
}

#' End a script with an error if some items failed
stop_if_failed <- function(result) {
  if (length(result$failed) > 0) {
    stop(
      "Not built: ", paste(result$failed, collapse = ", "),
      ". Run this script again to retry.", call. = FALSE
    )
  }
}

#' Country codes given as a comma-separated CLI argument, or NULL for all
countries_from_args <- function(position) {
  cli_args <- commandArgs(trailingOnly = TRUE)
  if (length(cli_args) < position) {
    return(NULL)
  }
  toupper(strsplit(cli_args[position], ",")[[1]])
}

#' Print the folders a birth exposure script uses
print_birth_paths <- function(table_names, readme = FALSE) {
  tables <- pipeline_tables()
  tables <- tables[tables$table %in% table_names, ]
  db <- db_dir()
  out <- file.path(db, tables$dir)
  bins <- any(!is.na(tables$climatology))
  print_data_paths(
    Reads = c(
      "plan" = here::here("logs", "plan.json"),
      "births" = file.path(db, tables$births_from[1]),
      "clusters" = file.path(db, "psu_metadata.parquet"),
      stats::setNames(file.path(db, tables$exposure), rep("daily exposure", nrow(tables))),
      if (bins) c("decile cutoffs" = file.path(db, tables$climatology[1]))
    ),
    Writes = c(
      stats::setNames(out, rep("", length(out))),
      "manifest" = segments_path(db),
      if (readme) c("overview table" = here::here("README.md"))
    ),
    "Temporary files" = c(
      if (bins) c("batches" = file.path(out, "_batches_tmp"), "sorting" = file.path(out, "_sort_tmp")),
      "DuckDB" = file.path(Sys.getenv("SPILL_DIR"), "duckdb_spill")
    )
  )
}

#' Update the README table with the clusters and births per variable
#'
#' Counted over every recorded file of br_<window>_<var>, where the exposure
#' value is not missing.
#'
#' @param window "dob" or "mob".
update_birth_overview <- function(window) {
  db <- db_dir()
  segs <- read_segments(db)
  con <- DBI::dbConnect(duckdb::duckdb(), dbdir = ":memory:")
  on.exit(DBI::dbDisconnect(con, shutdown = TRUE))
  lines <- vapply(names(exposure_sources), function(v) {
    files <- unique(segs$file[segs$table == sprintf("br_%s_%s", window, tolower(v))])
    n <- if (length(files) == 0) {
      data.frame(countries = 0, clusters = 0, births = 0)
    } else {
      DBI::dbGetQuery(con, sprintf(
        "SELECT count(DISTINCT left(SurveyId, 2)) AS countries,
                count(DISTINCT DHSID) AS clusters,
                count(DISTINCT (SurveyId, caseid, bord)) AS births
         FROM %s WHERE value IS NOT NULL", sql_files(file.path(db, files))
      ))
    }
    sprintf(
      "| %s | %d | %s | %s |", v, as.integer(n$countries),
      format(n$clusters, big.mark = ",", scientific = FALSE),
      format(n$births, big.mark = ",", scientific = FALSE)
    )
  }, "")
  lines <- c(
    "| Variable | Countries | Clusters | Births |",
    "| --- | ---: | ---: | ---: |",
    unname(lines)
  )
  name <- sprintf("br_%s_exposure_overview_table", window)
  writeLines(lines, here::here(paste0(name, ".md")))
  update_readme_section(name, lines)
}
