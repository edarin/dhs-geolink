test_that("connect reads the Zenodo layout", {
  dir <- withr::local_tempdir()
  write_parquet_sql(
    "SELECT 'AL2014000001' AS DHSID, 'AL2014DHS' AS SurveyId,
            'ALGE00FL' AS file_source, 1 AS DHSCLUST",
    file.path(dir, "psu_index", "psu_index.parquet")
  )
  write_parquet_sql(exposure_sql("AL"), file.path(dir, "era5_t2m", "T2M_AL.parquet"))
  write_parquet_sql(exposure_sql("AM"), file.path(dir, "era5_t2m", "T2M_AM.parquet"))

  expect_message(con <- connect_dhs_geolink_db(dir), "Not available")
  on.exit(DBI::dbDisconnect(con, shutdown = TRUE))

  expect_setequal(DBI::dbListTables(con), c("psu_index", "psu_era5_t2m"))
  n <- DBI::dbGetQuery(con, "SELECT country, COUNT(*) AS n FROM psu_era5_t2m GROUP BY 1 ORDER BY 1")
  expect_equal(n$country, c("AL", "AM"))
  expect_equal(n$n, c(18, 18))
})

test_that("connect reads the warehouse layout and does not mix tables", {
  dir <- withr::local_tempdir()
  write_parquet_sql(exposure_sql("AL"), file.path(dir, "psu_era5_t2m", "T2M_AL.parquet"))
  # Must not be picked up as psu_era5_t2m.
  write_parquet_sql(exposure_sql("AL"), file.path(dir, "br_dob_t2m", "br_dob_T2M_AL.parquet"))

  con <- suppressMessages(connect_dhs_geolink_db(dir))
  on.exit(DBI::dbDisconnect(con, shutdown = TRUE))

  expect_true(all(c("psu_era5_t2m", "br_dob_t2m") %in% DBI::dbListTables(con)))
  expect_equal(DBI::dbGetQuery(con, "SELECT COUNT(*) AS n FROM psu_era5_t2m")$n, 18)
})

test_that("a file still being written is left out of its view", {
  dir <- withr::local_tempdir()
  write_parquet_sql(exposure_sql("AL"), file.path(dir, "psu_era5_t2m", "T2M_AL.parquet"))
  writeBin(charToRaw("PAR1 not finished"), file.path(dir, "psu_era5_t2m", "T2M_AM.parquet"))

  expect_message(
    con <- connect_dhs_geolink_db(dir),
    "Excluding unreadable file\\(s\\) from 'psu_era5_t2m': T2M_AM.parquet"
  )
  on.exit(DBI::dbDisconnect(con, shutdown = TRUE))
  expect_equal(DBI::dbGetQuery(con, "SELECT COUNT(*) AS n FROM psu_era5_t2m")$n, 18)
})

test_that("connect errors on a missing folder", {
  expect_error(connect_dhs_geolink_db(file.path(tempdir(), "nope")), "Folder not found")
})

test_that("dhs_geolink_dir prefers DHSGEOLINK_DIR, then DATA_OUT_FOLDER", {
  withr::local_envvar(DHSGEOLINK_DIR = "/a", DATA_OUT_FOLDER = "/b")
  expect_equal(dhs_geolink_dir(), "/a")
  withr::local_envvar(DHSGEOLINK_DIR = "")
  expect_equal(dhs_geolink_dir(), file.path("/b", "dhs_geolink_db"))
  withr::local_envvar(DATA_OUT_FOLDER = "")
  expect_error(dhs_geolink_dir(), "DHSGEOLINK_DIR")
})
