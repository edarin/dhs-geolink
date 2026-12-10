test_that("absolute bins are lower-inclusive and cover every value", {
  con <- DBI::dbConnect(duckdb::duckdb())
  on.exit(DBI::dbDisconnect(con, shutdown = TRUE))
  cfg <- bin_variables$T2M
  # Kelvin values: -10C, exactly 0C, 4.9C, exactly 40C, 50C
  k <- c(-10, 0, 4.9, 40, 50) + 273.15
  sql <- sprintf(
    "SELECT %s AS bin FROM (SELECT unnest([%s]) AS v) t",
    dhsgeolink:::abs_bin_case_sql(cfg, "t.v"),
    paste(k, collapse = ", ")
  )
  expect_equal(DBI::dbGetQuery(con, sql)$bin, c("<0", "0-5", "0-5", ">=40", ">=40"))
})

test_that("every bin variable has one label per bin", {
  for (cfg in bin_variables) {
    expect_length(cfg$abs_labels, length(cfg$abs_breaks_c) + 1)
  }
})
