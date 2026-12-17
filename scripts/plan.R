# What is left to build: compares the scope (scripts/config/scope.yml) and
# the DHS inventory with what dhs_geolink_db already holds (the segment
# manifest, dhs_geolink_db/_segments.csv).
#
#   Rscript scripts/plan.R            # also asks the DHS API for new surveys
#   Rscript scripts/plan.R --offline  # warehouse only
#   Rscript scripts/plan.R --scope my_scope.yml  # try another scope
#
# Prints the plan and writes it to logs/plan.json. It changes no data.
#
# Reports, per table:
#   - missing surveys: in scope, but in no segment yet;
#   - missing dates (daily tables): dates in scope that a covered survey
#     lacks, e.g. a year added to scope.yml;
#   - birth top-ups (birth tables): surveys built when the exposure table
#     ended earlier than it does now, with births near or after the old end:
#     they may now qualify, or gain their week 0 / month 0;
#   - waiting (birth tables): surveys whose births are there, but whose
#     exposure (every date in scope) or climatology is not built yet;
#   - partial surveys: fewer clusters than in psu_metadata. Usually expected
#     (clusters without usable grid points); listed, not counted as work;
#   - files on disk that are not in the manifest.
# New DHS surveys only show up per table after DHS_gps.R and
# 01_write_dhs_parquet.R have added them to psu_metadata: run plan.R again
# then.

source(here::here("scripts/R/setup.R"))
source(here::here("scripts/R/segments.R"))
load_env()

args <- commandArgs(trailingOnly = TRUE)
offline <- "--offline" %in% args
scope_arg <- match("--scope", args)

db <- db_dir()
print_data_paths(
  Reads = c(
    "what to cover" = if (is.na(scope_arg)) {
      here::here("scripts/config/scope.yml")
    } else {
      args[scope_arg + 1]
    },
    "what is built" = db
  ),
  Writes = c("the plan" = here::here("logs", "plan.json"))
)

scope <- if (is.na(scope_arg)) read_scope() else read_scope(args[scope_arg + 1])
tables <- pipeline_tables()
segments <- read_segments(db)

if (nrow(segments) == 0) {
  message(
    "No segment manifest at ", segments_path(db), ": tables with files on ",
    "disk are not planned (run scripts/register_existing_segments.R), empty ",
    "tables are planned from scratch."
  )
}

# --- Surveys in scope ----------------------------------------------------------

survey_meta <- arrow::read_parquet(file.path(db, "survey_metadata.parquet")) |>
  dplyr::distinct(SurveyId, SurveyType, SurveyYear = as.integer(SurveyYear))

in_scope <- function(type, year) {
  !(type %in% scope$surveys$exclude_types) & year <= scope$surveys$max_year
}

# One row per GPS file (= survey): the unit of cluster tables.
units <- arrow::read_parquet(
  file.path(db, "psu_metadata.parquet"),
  col_select = c("file_source", "SurveyId", "DHSID")
) |>
  dplyr::count(
    file_source,
    SurveyId,
    country = substr(DHSID, 1, 2),
    name = "n_clusters"
  ) |>
  dplyr::left_join(survey_meta, by = "SurveyId") |>
  dplyr::mutate(in_scope = in_scope(SurveyType, SurveyYear))

scoped_units <- units[units$in_scope, ]

# Country of a unit (file_source or SurveyId)
unit_country <- function(u) {
  ifelse(
    u %in% units$file_source,
    units$country[match(u, units$file_source)],
    substr(u, 1, 2)
  )
}

# Countries with a file of `table` on disk that is not in the manifest: what
# they hold is unknown, so their surveys are not reported as missing.
unregistered_countries <- function(table) {
  tbl <- tables[tables$table == table, ]
  f <- table_files(tbl, db)
  unique(f$country[!(f$file %in% segments$file)])
}

# --- New surveys on the DHS website ------------------------------------------

dhs <- list(checked = FALSE)
if (!offline) {
  dhs <- tryCatch(
    {
      suppressMessages({
        ge <- rdhs::dhs_datasets(fileType = "GE")
        br <- rdhs::dhs_datasets(fileType = "BR")
      })
      br <- br[br$FileFormat == "Stata dataset (.dta)", ]
      ge <- ge |>
        dplyr::distinct(
          SurveyId,
          SurveyType,
          SurveyYear = as.integer(SurveyYear),
          FileName
        )
      br <- br |>
        dplyr::distinct(
          SurveyId,
          SurveyType,
          SurveyYear = as.integer(SurveyYear)
        )
      ge_new <- ge[!(ge$SurveyId %in% survey_meta$SurveyId), ]
      br_have <- unique(segments$unit[segments$table == "br_dhs"])
      br_new <- br[
        in_scope(br$SurveyType, br$SurveyYear) &
          br$SurveyId %in% c(scoped_units$SurveyId, ge_new$SurveyId) &
          !(br$SurveyId %in% br_have) &
          !(substr(br$SurveyId, 1, 2) %in% unregistered_countries("br_dhs")),
      ]
      list(
        checked = TRUE,
        new_gps = ge_new[in_scope(ge_new$SurveyType, ge_new$SurveyYear), ],
        out_of_scope = ge_new[
          !in_scope(ge_new$SurveyType, ge_new$SurveyYear) &
            !(ge_new$SurveyType %in% scope$surveys$exclude_types),
        ],
        new_br = br_new
      )
    },
    error = function(e) {
      warning(
        "DHS API not reachable (",
        conditionMessage(e),
        "): new surveys not checked",
        call. = FALSE
      )
      list(checked = FALSE)
    }
  )
}

# --- Per-table coverage ------------------------------------------------------

# Merge a unit's covered date intervals and return what is missing from
# [start, end], as a data frame of from/to.
date_gaps <- function(from, to, start, end) {
  o <- order(from)
  from <- from[o]
  to <- to[o]
  gaps <- list()
  cursor <- start
  for (k in seq_along(from)) {
    if (from[k] > cursor) {
      gaps[[length(gaps) + 1]] <- c(cursor, min(from[k] - 1, end))
    }
    cursor <- max(cursor, to[k] + 1)
    if (cursor > end) break
  }
  if (cursor <= end) {
    gaps[[length(gaps) + 1]] <- c(cursor, end)
  }
  if (length(gaps) == 0) {
    return(data.frame(from = as.Date(character()), to = as.Date(character())))
  }
  data.frame(
    from = as.Date(vapply(gaps, `[`, numeric(1), 1)),
    to = as.Date(vapply(gaps, `[`, numeric(1), 2))
  )
}

covered_units <- function(table) unique(segments$unit[segments$table == table])

# file_source <-> SurveyId, for birth tables (unit SurveyId) whose inputs
# are cluster tables (unit file_source)
surveys_covered_in <- function(table) {
  unique(units$SurveyId[units$file_source %in% covered_units(table)])
}

# --- Work items ----------------------------------------------------------------

# One output file the build scripts write next (see pending_work() in
# scripts/R/segments.R).
work_item <- function(tbl, country, tag, type, units, date_from, date_to) {
  list(
    country = country,
    tag = tag,
    type = type,
    units = as.list(sort(units)),
    date_from = if (is.null(date_from)) NA else format(date_from),
    date_to = if (is.null(date_to)) NA else format(date_to),
    file = work_file(tbl, country, tag)
  )
}

# Work items for missing surveys:
#   - country: the country has no file of this table yet, all its missing
#     surveys go into its untagged first file;
#   - survey: a survey added to a country that has files, tagged by SurveyId.
# The units of an item are file_source for cluster tables, SurveyId for br_dhs.
survey_work <- function(tbl, p, segs, src = NULL) {
  items <- list()
  miss <- scoped_units[scoped_units[[tbl$unit]] %in% p$missing_units, ]
  for (cc in sort(unique(miss$country))) {
    m <- miss[miss$country == cc, ]
    if (!any(segs$country == cc)) {
      items[[length(items) + 1]] <- work_item(
        tbl, cc, NA, "country", unique(m[[tbl$unit]]),
        src$date_start, src$date_end
      )
      next
    }
    for (sid in sort(unique(m$SurveyId))) {
      items[[length(items) + 1]] <- work_item(
        tbl, cc, sid, "survey", unique(m[[tbl$unit]][m$SurveyId == sid]),
        src$date_start, src$date_end
      )
    }
  }
  items
}

# Work items of a cluster table (daily or static): those for missing surveys,
# and for daily tables
#   - dates: a missing year for the covered surveys of a country, tagged
#     y<year>. Only whole calendar years are planned.
skipped_gaps <- list()
cluster_work <- function(tbl, p, segs) {
  src <- if (tbl$kind == "daily") scope$sources[[tbl$source]] else NULL
  items <- survey_work(tbl, p, segs, src)

  for (g in p$date_gaps) {
    from <- as.Date(g$from)
    to <- as.Date(g$to)
    for (y in seq(as.integer(format(from, "%Y")), as.integer(format(to, "%Y")))) {
      y_from <- max(from, as.Date(sprintf("%d-01-01", y)))
      y_to <- min(to, as.Date(sprintf("%d-12-31", y)))
      if (format(y_from, "%m-%d") != "01-01" || format(y_to, "%m-%d") != "12-31") {
        skipped_gaps[[length(skipped_gaps) + 1]] <<- sprintf(
          "%s: %s..%s is not a whole year, not planned",
          tbl$table, y_from, y_to
        )
        next
      }
      cc_units <- split(g$units, unit_country(g$units))
      for (cc in sort(names(cc_units))) {
        items[[length(items) + 1]] <- work_item(
          tbl, cc, paste0("y", y), "dates", cc_units[[cc]], y_from, y_to
        )
      }
    }
  }
  items
}

# Work items of a birth exposure table: those for missing surveys, and
#   - topup: one per country, for the surveys in p$topup_units, tagged by the
#     year the exposure table now ends in.
birth_work <- function(tbl, p, segs, exposure_end) {
  items <- survey_work(tbl, p, segs)
  cc_units <- split(p$topup_units, unit_country(p$topup_units))
  for (cc in sort(names(cc_units))) {
    end <- exposure_end$exposure_to[exposure_end$country == cc]
    items[[length(items) + 1]] <- work_item(
      tbl, cc, paste0("y", format(end, "%Y")), "topup", cc_units[[cc]],
      NULL, NULL
    )
  }
  items
}

# Latest month of birth (b3) per survey. Only read when an exposure table has
# been extended.
last_births <- function(table) {
  files <- unique(segments$file[segments$table == table])
  con <- DBI::dbConnect(duckdb::duckdb(), dbdir = ":memory:")
  on.exit(DBI::dbDisconnect(con, shutdown = TRUE))
  DBI::dbGetQuery(con, sprintf(
    "SELECT SurveyId AS unit, max(b3) AS last_b3 FROM read_parquet([%s]) GROUP BY 1",
    paste0("'", file.path(db, files), "'", collapse = ", ")
  ))
}

plan_table <- function(tbl) {
  segs <- segments[segments$table == tbl$table, ]
  on_disk <- table_files(tbl, db)
  out <- list(
    table = tbl$table,
    kind = tbl$kind,
    script = tbl$script,
    # An empty table (no file yet) is planned from scratch.
    registered = nrow(segs) > 0 || nrow(on_disk) == 0,
    unregistered_files = setdiff(on_disk$file, segs$file),
    missing_units = character(),
    date_gaps = list(),
    topup_units = character(),
    waiting_units = character(),
    partial_units = character()
  )

  if (tbl$kind %in% c("daily", "static")) {
    expected <- scoped_units$file_source
  } else if (tbl$table == "br_dhs") {
    # Known only from the DHS inventory: surveys with a BR file whose clusters
    # are in psu_metadata
    expected <- if (isTRUE(dhs$checked)) {
      c(
        covered_units("br_dhs"),
        intersect(dhs$new_br$SurveyId, scoped_units$SurveyId)
      )
    } else {
      covered_units("br_dhs")
    }
  } else if (tbl$table == "br_dhs_dob") {
    # The subset of br_dhs with exact dates of birth. DHS_br.R writes it along
    # with br_dhs, and records br_dhs last: a survey in br_dhs but not here has
    # no exact dates, so nothing is ever missing.
    expected <- covered_units("br_dhs_dob")
  } else {
    with_births <- intersect(
      covered_units(tbl$births_from), scoped_units$SurveyId
    )
    expected <- intersect(with_births, surveys_covered_in(tbl$exposure))
    if (!is.na(tbl$climatology)) {
      expected <- intersect(expected, surveys_covered_in(tbl$climatology))
    }
    # Which births are eligible depends on the first and last date of the
    # country's whole exposure table, so it has to be complete.
    gap_units <- unlist(lapply(
      table_plans[[tbl$exposure]]$date_gaps, function(g) g$units
    ))
    gap_countries <- if (length(gap_units) > 0) unique(unit_country(gap_units))
    expected <- expected[!(unit_country(expected) %in% gap_countries)]
    out$waiting_units <- sort(setdiff(with_births, c(expected, segs$unit)))
  }
  missing <- setdiff(expected, segs$unit)
  missing <- missing[
    !(unit_country(missing) %in% unregistered_countries(tbl$table))
  ]
  out$missing_units <- sort(missing)

  if (tbl$kind %in% c("daily", "static")) {
    n_have <- segs |>
      dplyr::group_by(unit) |>
      dplyr::summarise(n = sum(n), .groups = "drop") |>
      dplyr::inner_join(scoped_units, by = c("unit" = "file_source"))
    out$partial_units <- sort(n_have$unit[n_have$n < n_have$n_clusters])
  }

  if (tbl$kind == "daily" && nrow(segs) > 0) {
    src <- scope$sources[[tbl$source]]
    g <- segs[segs$unit %in% expected, ] |>
      dplyr::group_by(unit) |>
      dplyr::group_modify(
        ~ date_gaps(.x$date_from, .x$date_to, src$date_start, src$date_end)
      ) |>
      dplyr::ungroup()
    if (nrow(g) > 0) {
      out$date_gaps <- g |>
        dplyr::group_by(from, to) |>
        dplyr::summarise(units = list(sort(unit)), .groups = "drop") |>
        purrr::pmap(function(from, to, units) {
          list(from = format(from), to = format(to), units = units)
        })
    }
  }

  if (tbl$kind == "births") {
    exposure_end <- segments[segments$table == tbl$exposure, ] |>
      dplyr::group_by(country) |>
      dplyr::summarise(exposure_to = max(date_to), .groups = "drop")
    stale <- segs |>
      dplyr::filter(unit %in% expected) |>
      dplyr::summarise(
        source_date_to = max(source_date_to),
        .by = c(country, unit)
      ) |>
      dplyr::inner_join(exposure_end, by = "country") |>
      dplyr::filter(source_date_to < exposure_to)
    if (nrow(stale) > 0) {
      stale <- stale |>
        dplyr::inner_join(last_births(tbl$births_from), by = "unit") |>
        dplyr::filter(last_b3 >= topup_from_cmc(source_date_to))
    }
    out$topup_units <- sort(stale$unit)
  }

  out$work <- if (out$registered && tbl$kind %in% c("daily", "static")) {
    cluster_work(tbl, out, segs)
  } else if (out$registered && tbl$table == "br_dhs") {
    survey_work(tbl, out, segs)
  } else if (out$registered && tbl$kind == "births") {
    birth_work(tbl, out, segs, exposure_end)
  } else {
    list()
  }

  out$has_work <- out$registered &&
    (length(out$missing_units) > 0 ||
      length(out$date_gaps) > 0 ||
      length(out$topup_units) > 0)
  out
}

# In build order: the plan of a birth table looks at that of its exposure table.
table_plans <- list()
for (i in seq_len(nrow(tables))) {
  table_plans[[tables$table[i]]] <- plan_table(tables[i, ])
}

# --- Report ------------------------------------------------------------------

show_units <- function(x, max = 8) {
  if (length(x) <= max) {
    return(paste(x, collapse = ", "))
  }
  paste0(
    paste(x[seq_len(max)], collapse = ", "),
    sprintf(", ... (%d in all)", length(x))
  )
}

cat(sprintf(
  "Plan for %s (scope: surveys up to %d, %d in-scope surveys in psu_metadata)\n\n",
  db,
  scope$surveys$max_year,
  nrow(scoped_units)
))

cat("DHS website\n")
if (!isTRUE(dhs$checked)) {
  cat("  not checked\n")
} else {
  if (nrow(dhs$new_gps) == 0) {
    cat("  no new GPS survey\n")
  } else {
    cat(sprintf(
      "  %d new GPS survey(s): %s\n  -> run 01_download/DHS_gps.R and 02_build_master_parquet/01_write_dhs_parquet.R, then plan.R again\n",
      nrow(dhs$new_gps),
      show_units(sort(dhs$new_gps$SurveyId))
    ))
  }
  if (nrow(dhs$new_br) > 0) {
    cat(sprintf(
      "  %d new birth recode(s): %s\n  -> run 01_download/DHS_br.R\n",
      nrow(dhs$new_br),
      show_units(sort(dhs$new_br$SurveyId))
    ))
  }
  if (nrow(dhs$out_of_scope) > 0) {
    cat(sprintf(
      "  %d survey(s) after max_year %d, left out: %s\n",
      nrow(dhs$out_of_scope),
      scope$surveys$max_year,
      show_units(sort(dhs$out_of_scope$SurveyId))
    ))
  }
}
cat("\n")

for (p in table_plans) {
  status <- if (!p$registered) {
    "NOT REGISTERED"
  } else if (p$has_work) {
    "TO DO"
  } else if (length(p$waiting_units) > 0) {
    "waiting"
  } else {
    "up to date"
  }
  cat(sprintf("%-22s %s\n", p$table, status))
  if (!p$registered) {
    next
  }
  if (length(p$missing_units) > 0) {
    cat(sprintf(
      "  missing surveys (%d): %s\n",
      length(p$missing_units),
      show_units(p$missing_units)
    ))
  }
  for (g in p$date_gaps) {
    cat(sprintf(
      "  missing dates %s..%s for %d survey(s): %s\n",
      g$from,
      g$to,
      length(g$units),
      show_units(g$units, 4)
    ))
  }
  if (length(p$waiting_units) > 0) {
    tbl <- tables[tables$table == p$table, ]
    cat(sprintf(
      "  waiting for %s (%d): %s\n",
      paste(na.omit(c(tbl$exposure, tbl$climatology)), collapse = " and "),
      length(p$waiting_units),
      show_units(p$waiting_units)
    ))
  }
  if (length(p$topup_units) > 0) {
    cat(sprintf(
      "  birth top-up (exposure now ends later) for %d survey(s): %s\n",
      length(p$topup_units),
      show_units(p$topup_units, 4)
    ))
  }
  if (length(p$work) > 0) {
    cat(sprintf(
      "  files to write (%d): %s\n",
      length(p$work),
      show_units(basename(vapply(p$work, function(w) w$file, "")), 4)
    ))
  }
  if (length(p$partial_units) > 0) {
    cat(sprintf(
      "  info: %d survey(s) with fewer clusters than psu_metadata\n",
      length(p$partial_units)
    ))
  }
  if (length(p$unregistered_files) > 0) {
    cat(sprintf(
      "  warning: %d file(s) on disk not in the manifest: %s\n",
      length(p$unregistered_files),
      show_units(basename(p$unregistered_files), 3)
    ))
  }
}

for (msg in unique(unlist(skipped_gaps))) {
  cat("warning:", msg, "\n")
}

not_registered <- names(Filter(function(p) !p$registered, table_plans))
steps <- unique(tables$script[
  tables$table %in% names(Filter(function(p) p$has_work, table_plans))
])

cat("\nSteps\n")
if (isTRUE(dhs$checked) && nrow(dhs$new_gps) > 0) {
  cat(
    "  1. 01_download/DHS_gps.R, 02_build_master_parquet/01_write_dhs_parquet.R, then plan.R again\n"
  )
} else if (length(steps) == 0) {
  cat("  nothing to do\n")
} else {
  cat(paste0("  ", seq_along(steps), ". ", steps, collapse = "\n"), "\n")
}
if (length(not_registered) > 0) {
  cat(sprintf(
    "\nNot registered, so not planned: %s\n  -> Rscript scripts/register_existing_segments.R --tables %s\n",
    paste(not_registered, collapse = ", "),
    paste(not_registered, collapse = ",")
  ))
}

# --- plan.json ---------------------------------------------------------------

# Unit lists stay JSON arrays even with one element (auto_unbox would turn
# them into plain strings).
as_array <- function(x) as.list(as.character(x))
json_table <- function(p) {
  for (f in c("unregistered_files", "missing_units", "topup_units", "waiting_units", "partial_units")) {
    p[[f]] <- as_array(p[[f]])
  }
  p$date_gaps <- lapply(p$date_gaps, function(g) {
    g$units <- as_array(g$units)
    g
  })
  p
}

plan <- list(
  created = format(Sys.time(), "%Y-%m-%d %H:%M:%S"),
  git_commit = git_commit(),
  scope = scope,
  dhs = if (isTRUE(dhs$checked)) {
    list(
      new_gps_surveys = as_array(sort(dhs$new_gps$SurveyId)),
      new_br_surveys = as_array(sort(dhs$new_br$SurveyId)),
      out_of_scope = as_array(sort(dhs$out_of_scope$SurveyId))
    )
  } else {
    NULL
  },
  steps = as_array(steps),
  tables = lapply(unname(table_plans), json_table)
)
dir.create(here::here("logs"), showWarnings = FALSE)
plan_path <- here::here("logs", "plan.json")
jsonlite::write_json(plan, plan_path, auto_unbox = TRUE, pretty = TRUE)
cat("\nWritten to", plan_path, "\n")
