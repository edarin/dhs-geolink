# A Zenodo-like folder: two countries, two clusters each, daily values from
# 2013-01-01 to 2014-12-31 that vary by day (270..309 K, i.e. -3..36 C).
local_birth_db <- function() {
  dir <- withr::local_tempdir(.local_envir = parent.frame())
  write_parquet_sql(
    "SELECT cc || '2014000000' || c AS DHSID, cc || '2014DHS' AS SurveyId,
            cc || 'GE00FL' AS file_source, c::INTEGER AS DHSCLUST
     FROM (VALUES ('AL'), ('AM')) t(cc), range(1, 3) u(c)",
    file.path(dir, "psu_index", "psu_index.parquet")
  )
  for (cc in c("AL", "AM")) {
    sql <- sub("CAST(280 + d AS FLOAT)", "CAST(270 + (d % 40) + c AS FLOAT)",
               exposure_sql(cc, n_clusters = 2, days = 730), fixed = TRUE)
    sql <- sub("DATE '2014-01-01'", "DATE '2013-01-01'", sql, fixed = TRUE)
    write_parquet_sql(sql, file.path(dir, "era5_t2m", sprintf("T2M_%s.parquet", cc)))
  }
  dir
}

cdc <- function(d) as.integer(as.Date(d) - as.Date("1899-12-31"))
cmc <- function(d) {
  d <- as.POSIXlt(as.Date(d))
  as.integer(d$year * 12 + d$mon + 1)
}

test_births <- function() {
  dates <- c("2014-06-15", "2014-09-03", "2013-03-01", "2014-12-30")
  data.frame(
    SurveyId = c("AL2014DHS", "AL2014DHS", "AL2014DHS", "AM2014DHS"),
    caseid = c("a", "b", "c", "d"),
    bord = 1L,
    DHSCLUST = c(1L, 2L, 1L, 2L),
    b18 = cdc(dates),
    b3 = cmc(dates)
  )
}

test_that("weekly means match the daily data and follow the window rules", {
  con <- suppressMessages(connect_dhs_geolink_db(local_birth_db()))
  on.exit(DBI::dbDisconnect(con, shutdown = TRUE))
  res <- birth_exposure_weekly(test_births(), "t2m", con = con)

  # 2013-03-01 has no full 364-day window: dropped.
  expect_setequal(unique(res$caseid), c("a", "b", "d"))
  a <- res[res$caseid == "a" & res$stat == "mean", ]
  expect_equal(sort(a$week), 0:52)

  daily <- DBI::dbGetQuery(con, "SELECT date::DATE AS date, value FROM psu_era5_t2m
                                 WHERE DHSID = 'AL20140000001' AND stat = 'mean'")
  mean_between <- function(from, to) {
    mean(daily$value[daily$date >= as.Date(from) & daily$date <= as.Date(to)])
  }
  expect_equal(a$value[a$week == 1], mean_between("2014-06-08", "2014-06-14"), tolerance = 1e-6)
  expect_equal(a$value[a$week == 0], mean_between("2014-06-15", "2014-06-21"), tolerance = 1e-6)
  expect_equal(a$value[a$week == 52], mean_between("2013-06-16", "2013-06-22"), tolerance = 1e-6)

  # Born 2014-12-30: week 0 would run past the last day of data.
  expect_false(0 %in% res$week[res$caseid == "d"])
  expect_equal(unique(res$DHSID[res$caseid == "d"]), "AM20140000002")
})

test_that("monthly means cover months 0-12", {
  con <- suppressMessages(connect_dhs_geolink_db(local_birth_db()))
  on.exit(DBI::dbDisconnect(con, shutdown = TRUE))
  res <- birth_exposure_monthly(test_births(), "T2M", con = con)
  a <- res[res$caseid == "a" & res$stat == "max", ]
  expect_equal(sort(a$month), 0:12)
  expect_equal(unique(res$variable), "T2M")
})

test_that("batch_years gives the same result", {
  con <- suppressMessages(connect_dhs_geolink_db(local_birth_db()))
  on.exit(DBI::dbDisconnect(con, shutdown = TRUE))
  key <- function(x) x[do.call(order, x), , drop = FALSE] |> `rownames<-`(NULL)
  b <- test_births()
  expect_equal(
    key(birth_exposure_weekly(b, "T2M", batch_years = 0.2, con = con)),
    key(birth_exposure_weekly(b, "T2M", con = con))
  )
  expect_equal(
    key(birth_exposure_monthly(b, "T2M", batch_years = 0.2, con = con)),
    key(birth_exposure_monthly(b, "T2M", con = con))
  )
  bins <- birth_exposure_bins(b, "T2M", period = "month", climatology = FALSE, con = con)
  bins_batched <- birth_exposure_bins(b, "T2M", period = "month", climatology = FALSE,
                                      batch_years = 0.2, con = con)
  expect_equal(key(bins_batched), key(bins))
})

test_that("bins partition the days, relative bins need a climatology", {
  con <- suppressMessages(connect_dhs_geolink_db(local_birth_db()))
  on.exit(DBI::dbDisconnect(con, shutdown = TRUE))
  b <- test_births()

  res <- birth_exposure_bins(b, "T2M", period = "week", climatology = FALSE, con = con)
  expect_equal(unique(res$bin_type), "absolute")
  # Default without a climatology table: computed over 1980-2010, which the
  # test data (2013-2014) doesn't cover, so no relative bins either.
  expect_message(
    res_default <- birth_exposure_bins(b, "T2M", period = "week", con = con),
    "Computing the 1980-2010 T2M climatology for AL"
  )
  expect_equal(res_default, res)
  per_week <- aggregate(n_days ~ caseid + week + stat, res, sum)
  expect_true(all(per_week$n_days == 7))
  # Dense: every absolute bin has a row.
  expect_true(all(table(res$caseid, res$week)[c("a", "b", "d"), "1"] ==
                    3 * length(bin_variables$T2M$abs_labels)))

  clim <- cluster_climatology("T2M", "2013-01-01", "2013-12-31", countries = c("al", "AM"), con = con)
  expect_equal(nrow(clim), 4 * 3 * 9)
  expect_equal(sort(unique(clim$percentile)), seq(10, 90, 10))

  res <- birth_exposure_bins(b, "T2M", climatology = clim, con = con)
  rel <- res[res$bin_type == "relative", ]
  expect_setequal(unique(rel$caseid), c("a", "b", "d"))
  per_week <- aggregate(n_days ~ caseid + week + stat, rel, sum)
  expect_true(all(per_week$n_days == 7))
})

test_that("births are checked", {
  con <- suppressMessages(connect_dhs_geolink_db(local_birth_db()))
  on.exit(DBI::dbDisconnect(con, shutdown = TRUE))
  b <- test_births()
  expect_error(birth_exposure_weekly(b[c("SurveyId", "caseid")], "T2M", con = con), "missing column")
  expect_error(birth_exposure_weekly(b, "NO2", con = con), "should be one of")
  expect_error(birth_exposure_weekly(b, "PM25", con = con), "psu_lghap_pm25 is not available")
  # Temporary tables are cleaned up.
  expect_false(any(grepl("dhsgeolink_tmp", DBI::dbListTables(con))))
})
