#' Exposure tables linked to births
#'
#' Source table for each variable the birth-level functions accept. The
#' pipeline scripts use the same list.
#' @keywords internal
#' @noRd
exposure_sources <- list(
  PM25 = "psu_lghap_pm25",
  AOD = "psu_lghap_aod",
  T2M = "psu_era5_t2m",
  TP = "psu_era5_tp",
  UTCI = "psu_era5_utci"
)

#' Mean exposure in the weeks or months before each birth
#'
#' Links your own DHS birth records to the daily exposure data and averages
#' it by week or month before each birth. These are the queries that build
#' the `br_dob_<var>` and `br_mob_<var>` tables of the dhs-geolink pipeline.
#'
#' - `birth_exposure_weekly()` uses the exact date of birth (`b18`, Century
#'   Day Code). Week 1 is the 7 days before the birth date, up to week 52
#'   (364 days before). Week 0 is the birth date and the 6 days after it.
#' - `birth_exposure_monthly()` uses the month of birth (`b3`, Century Month
#'   Code). Month 1 is the calendar month before the birth month, up to
#'   month 12. Month 0 is the birth month.
#'
#' A birth is kept only if its whole 52-week (or 12-month) window lies inside
#' the dates covered by the exposure data of its country. Week 0 (month 0) is
#' given only when all its days are covered; it never affects which births
#' are kept. Days with missing data are left out of the mean.
#'
#' @param births A data frame of births with columns `SurveyId` (e.g.
#'   `"KE2014DHS"`), `caseid`, `bord`, `DHSCLUST` (the cluster number, `v001`
#'   in the DHS recode) and `b18` (weekly) or `b3` (monthly). Build it from a
#'   DHS births recode (BR file): keep `caseid`, `bord`, `v001` renamed to
#'   `DHSCLUST`, `b3`, `b18`, and add the survey's `SurveyId`.
#' @param variable Exposure variable: `"T2M"` (2 m air temperature, Kelvin),
#'   `"TP"` (total precipitation, m), `"UTCI"` (Universal Thermal Climate
#'   Index, Kelvin), `"PM25"` (ug/m3) or `"AOD"`. Case is ignored.
#' @param batch_years Optional. Split each country's births into groups of
#'   this many years by date of birth and run one query per group, to limit
#'   memory use on very large inputs. The result is the same.
#' @param con A connection from [connect_dhs_geolink_db()]. If `NULL`, one is
#'   opened on [dhs_geolink_dir()] and closed at the end.
#' @return A data frame with one row per birth, period and statistic:
#'   `SurveyId`, `caseid`, `bord`, `DHSID`, `week` or `month`, `variable`,
#'   `stat` (`mean`, `min` or `max` of the hourly values in a day, as in the
#'   daily tables) and `value`, the mean of the daily values in that period.
#' @seealso [birth_exposure_bins()] for days per temperature bin.
#' @examples
#' \dontrun{
#' births <- data.frame(
#'   SurveyId = "KE2014DHS", caseid = "        1  1  2", bord = 1L,
#'   DHSCLUST = 1L, b3 = 1371L, b18 = 41730L
#' )
#' birth_exposure_weekly(births, "T2M")
#' birth_exposure_monthly(births, "PM25")
#' }
#' @export
birth_exposure_weekly <- function(births, variable, batch_years = NULL,
                                  con = NULL) {
  birth_exposure_mean(births, variable, "week", batch_years, con)
}

#' @rdname birth_exposure_weekly
#' @export
birth_exposure_monthly <- function(births, variable, batch_years = NULL,
                                   con = NULL) {
  birth_exposure_mean(births, variable, "month", batch_years, con)
}

#' Days per temperature bin in the weeks or months before each birth
#'
#' Counts, for each week or month before each birth, how many days fall in
#' each temperature bin. These are the queries that build the
#' `br_dob_<var>_bins` and `br_mob_<var>_bins` tables of the dhs-geolink
#' pipeline. Weeks, months, week 0, month 0 and the choice of births follow
#' [birth_exposure_weekly()].
#'
#' Two kinds of bins are given (`bin_type`):
#' - `absolute`: fixed cutoffs in degrees C, see [bin_variables];
#' - `relative`: deciles of the cluster's own daily values over a reference
#'   period (`p0-10` to `p90-100`), compared separately for each `stat`.
#'
#' Every bin gets a row, with `n_days = 0` when no day fell in it. Relative
#' bins are given only for clusters that have a climatology; otherwise they
#' are absent, not zero.
#'
#' @inheritParams birth_exposure_weekly
#' @param variable `"T2M"` or `"UTCI"`, a name of [bin_variables].
#' @param period `"week"` (uses `b18`) or `"month"` (uses `b3`).
#' @param climatology Deciles for the relative bins. `NULL` (default) uses
#'   the 1980-2010 climatology of the project: the `psu_t2m_climatology` or
#'   `psu_utci_climatology` table when `con` has it, otherwise it is computed
#'   from the daily data for the countries in `births` (as
#'   [cluster_climatology()] does, which reads 31 years of daily values per
#'   country). Or a data frame from [cluster_climatology()], to use another
#'   reference period. `FALSE` gives absolute bins only.
#' @return A data frame: `SurveyId`, `caseid`, `bord`, `DHSID`, `week` or
#'   `month`, `variable`, `stat`, `bin_type`, `bin`, `n_days`.
#' @examples
#' \dontrun{
#' birth_exposure_bins(births, "T2M", period = "week")
#'
#' # Relative bins against 1991-2020 instead of 1980-2010
#' clim <- cluster_climatology("T2M", "1991-01-01", "2020-12-31",
#'                             countries = "KE")
#' birth_exposure_bins(births, "T2M", climatology = clim)
#' }
#' @export
birth_exposure_bins <- function(births, variable = c("T2M", "UTCI"),
                                period = c("week", "month"),
                                climatology = NULL, batch_years = NULL,
                                con = NULL) {
  variable <- match.arg(toupper(variable), names(bin_variables))
  period <- match.arg(period)
  if (is.null(con)) {
    con <- connect_dhs_geolink_db()
    on.exit(DBI::dbDisconnect(con, shutdown = TRUE), add = TRUE)
  }
  on.exit(drop_tmp_tables(con), add = TRUE, after = FALSE)

  births <- check_births(births, period)
  clusters <- clusters_table(con)
  source_table <- require_table(con, bin_variables[[variable]]$source)

  clim_table <- NULL
  compute_clim <- FALSE
  if (is.data.frame(climatology)) {
    need <- c("DHSID", "file_source", "stat", "percentile", "threshold_k")
    check_columns(climatology, need, "climatology")
    duckdb::duckdb_register(con, tmp_name("climatology_all"), climatology[need])
    clim_table <- tmp_name("climatology_all")
  } else if (is.null(climatology)) {
    published <- sprintf("psu_%s_climatology", tolower(variable))
    if (published %in% DBI::dbListTables(con)) {
      clim_table <- published
    } else {
      compute_clim <- TRUE
    }
  } else if (!isFALSE(climatology)) {
    stop("`climatology` must be NULL, FALSE or a data frame.", call. = FALSE)
  }

  batch_days <- if (is.null(batch_years)) NULL else round(batch_years * 365)
  out <- list()
  for (cc in sort(unique(substr(births$SurveyId, 1, 2)))) {
    register_births(con, births[substr(births$SurveyId, 1, 2) == cc, ])
    exposure <- country_view(con, "exposure", source_table, cc)
    clim <- if (!is.null(clim_table)) {
      country_view(con, "climatology", clim_table, cc)
    } else if (compute_clim) {
      message("Computing the 1980-2010 ", variable, " climatology for ", cc, "...")
      DBI::dbExecute(con, sprintf(
        "CREATE OR REPLACE TEMP TABLE %s AS %s",
        tmp_name("climatology_calc"),
        sql_cluster_climatology(exposure, "1980-01-01", "2010-12-31")
      ))
      tmp_name("climatology_calc")
    }

    bounds <- DBI::dbGetQuery(
      con,
      sql_bins_bounds(period, tmp_name("births"), clusters, exposure)
    )
    if (is.na(bounds$n) || bounds$n == 0) next
    min_bd <- as.Date(bounds$min_bd)
    max_bd <- as.Date(bounds$max_bd)
    max_date <- bounds[[paste0(period, "0_max_date")]]
    max_date <- if (is.na(max_date)) as.Date("1900-01-01") else as.Date(max_date)

    starts <- if (is.null(batch_days)) min_bd else seq(min_bd, max_bd, by = batch_days)
    ends <- c(starts[-1], max_bd + 1)
    for (i in seq_along(starts)) {
      out[[length(out) + 1]] <- DBI::dbGetQuery(
        con,
        sql_birth_bins(
          period,
          births = tmp_name("births"),
          clusters = clusters,
          exposure = exposure,
          climatology = clim,
          variable = variable,
          window_start = starts[i],
          window_end = ends[i],
          max_date = max_date
        )
      )
    }
  }
  res <- bind_results(out)
  if (nrow(res) > 0) {
    res <- res[order(
      res$SurveyId, res$caseid, res$bord, res$stat, res$bin_type,
      res[[period]], res$bin
    ), ]
    rownames(res) <- NULL
  }
  res
}

#' Climatology deciles of daily values, per cluster
#'
#' Computes, for each cluster and daily statistic (`mean`, `min`, `max`), the
#' 10th to 90th percentiles of the daily values over a reference period. The
#' dhs-geolink pipeline builds `psu_t2m_climatology` and
#' `psu_utci_climatology` this way over 1980-2010. Use it to get relative
#' bins against another period with [birth_exposure_bins()].
#'
#' @inheritParams birth_exposure_weekly
#' @param variable `"T2M"` or `"UTCI"`, a name of [bin_variables].
#' @param start,end First and last day of the reference period,
#'   `"YYYY-MM-DD"`. Both are included.
#' @param countries Two-letter DHS country codes (e.g. `"KE"`). `NULL`
#'   (default) means every country in the data, which reads all the daily
#'   values and takes a while.
#' @return A data frame: `DHSID`, `file_source`, `stat`, `percentile` (10,
#'   20, ..., 90) and `threshold_k` (the value, in Kelvin).
#' @examples
#' \dontrun{
#' cluster_climatology("T2M", "1991-01-01", "2020-12-31", countries = "KE")
#' }
#' @export
cluster_climatology <- function(variable = c("T2M", "UTCI"),
                                start = "1980-01-01", end = "2010-12-31",
                                countries = NULL, con = NULL) {
  variable <- match.arg(toupper(variable), names(bin_variables))
  start <- format(as.Date(start))
  end <- format(as.Date(end))
  if (is.null(con)) {
    con <- connect_dhs_geolink_db()
    on.exit(DBI::dbDisconnect(con, shutdown = TRUE), add = TRUE)
  }
  on.exit(drop_tmp_tables(con), add = TRUE, after = FALSE)
  source_table <- require_table(con, bin_variables[[variable]]$source)
  if (is.null(countries)) {
    countries <- DBI::dbGetQuery(
      con,
      sprintf("SELECT DISTINCT left(DHSID, 2) AS cc FROM %s", clusters_table(con))
    )$cc
  }
  out <- lapply(sort(unique(toupper(countries))), function(cc) {
    DBI::dbGetQuery(
      con,
      sql_cluster_climatology(country_view(con, "exposure", source_table, cc), start, end)
    )
  })
  bind_results(out)
}

# Helpers -----------------------------------------------------------------

#' Shared body of birth_exposure_weekly() and birth_exposure_monthly()
#' @noRd
birth_exposure_mean <- function(births, variable, period, batch_years, con) {
  variable <- match.arg(toupper(variable), names(exposure_sources))
  if (is.null(con)) {
    con <- connect_dhs_geolink_db()
    on.exit(DBI::dbDisconnect(con, shutdown = TRUE), add = TRUE)
  }
  on.exit(drop_tmp_tables(con), add = TRUE, after = FALSE)

  births <- check_births(births, period)
  clusters <- clusters_table(con)
  source_table <- require_table(con, exposure_sources[[variable]])
  # Batches split births on their own date code: b18 counts days, b3 months.
  date_col <- birth_date_column(period)
  batch_width <- if (!is.null(batch_years)) {
    if (period == "week") round(batch_years * 365) else round(batch_years * 12)
  }

  out <- list()
  for (cc in sort(unique(substr(births$SurveyId, 1, 2)))) {
    b_cc <- births[substr(births$SurveyId, 1, 2) == cc, ]
    exposure <- country_view(con, "exposure", source_table, cc)
    batch <- if (is.null(batch_width)) {
      rep(1L, nrow(b_cc))
    } else {
      (b_cc[[date_col]] - min(b_cc[[date_col]], na.rm = TRUE)) %/% batch_width
    }
    for (b in sort(unique(batch))) {
      register_births(con, b_cc[batch %in% b, ])
      out[[length(out) + 1]] <- DBI::dbGetQuery(
        con,
        sql_birth_exposure(period, tmp_name("births"), clusters, exposure, variable)
      )
    }
  }
  bind_results(out)
}

#' @noRd
birth_date_column <- function(period) {
  switch(period, week = "b18", month = "b3")
}

#' Check the births data frame and keep the columns the queries use
#' @noRd
check_births <- function(births, period) {
  if (!is.data.frame(births)) {
    stop("`births` must be a data frame.", call. = FALSE)
  }
  need <- c("SurveyId", "caseid", "bord", "DHSCLUST", birth_date_column(period))
  check_columns(births, need, "births")
  if (nrow(births) == 0) {
    stop("`births` has no rows.", call. = FALSE)
  }
  # Plain types: haven::read_dta() gives labelled columns.
  out <- data.frame(
    SurveyId = as.character(births$SurveyId),
    caseid = as.character(births$caseid),
    bord = as.integer(births$bord),
    DHSCLUST = as.integer(births$DHSCLUST)
  )
  out[[need[5]]] <- as.integer(births[[need[5]]])
  out
}

#' @noRd
check_columns <- function(df, need, what) {
  missing <- setdiff(need, names(df))
  if (length(missing) > 0) {
    stop(
      "`", what, "` is missing column(s): ", paste(missing, collapse = ", "),
      call. = FALSE
    )
  }
}

#' Cluster table to join births on: psu_index (Zenodo) or psu_metadata
#' @noRd
clusters_table <- function(con) {
  tables <- DBI::dbListTables(con)
  for (t in c("psu_index", "psu_metadata")) {
    if (t %in% tables) return(t)
  }
  stop(
    "Neither psu_index nor psu_metadata is available: download the ",
    "psu_index record with dhs_geolink_download().",
    call. = FALSE
  )
}

#' @noRd
require_table <- function(con, table) {
  if (!table %in% DBI::dbListTables(con)) {
    stop(
      "Table ", table, " is not available: download it with ",
      "dhs_geolink_download().",
      call. = FALSE
    )
  }
  table
}

#' @noRd
tmp_name <- function(what) paste0("dhsgeolink_tmp_", what)

#' Register births as a DuckDB table, replacing the previous one
#' @noRd
register_births <- function(con, births) {
  name <- tmp_name("births")
  if (name %in% DBI::dbListTables(con)) duckdb::duckdb_unregister(con, name)
  duckdb::duckdb_register(con, name, births)
  name
}

#' View of one country's rows of a cluster-level table
#'
#' Selects on the DHSID prefix as a range (DHSIDs are the country code
#' followed by digits), so DuckDB can skip other countries' files from their
#' parquet statistics. The `country` column can't be used: it holds the
#' country name in the LGHAP tables.
#' @noRd
country_view <- function(con, what, table, cc) {
  stopifnot(grepl("^[A-Z]{2}$", cc))
  name <- tmp_name(what)
  DBI::dbExecute(con, sprintf(
    "CREATE OR REPLACE TEMP VIEW %s AS SELECT * FROM %s
     WHERE DHSID >= '%s' AND DHSID < '%s~'",
    name, table, cc, cc
  ))
  name
}

#' Remove the temporary views and registered tables
#' @noRd
drop_tmp_tables <- function(con) {
  if (!DBI::dbIsValid(con)) return(invisible())
  for (v in c("exposure", "climatology")) {
    DBI::dbExecute(con, sprintf("DROP VIEW IF EXISTS %s", tmp_name(v)))
  }
  DBI::dbExecute(con, sprintf("DROP TABLE IF EXISTS %s", tmp_name("climatology_calc")))
  for (t in c("births", "climatology_all")) {
    if (tmp_name(t) %in% DBI::dbListTables(con)) {
      duckdb::duckdb_unregister(con, tmp_name(t))
    }
  }
  invisible()
}

#' @noRd
bind_results <- function(out) {
  if (length(out) == 0) {
    stop("No births could be linked to the exposure data.", call. = FALSE)
  }
  res <- do.call(rbind, out)
  rownames(res) <- NULL
  res
}
