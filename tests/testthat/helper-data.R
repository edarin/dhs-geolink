# Write a small parquet file with DuckDB from a SQL SELECT.
write_parquet_sql <- function(select_sql, path) {
  dir.create(dirname(path), showWarnings = FALSE, recursive = TRUE)
  con <- DBI::dbConnect(duckdb::duckdb())
  on.exit(DBI::dbDisconnect(con, shutdown = TRUE))
  DBI::dbExecute(con, sprintf("COPY (%s) TO '%s' (FORMAT PARQUET)", select_sql, path))
  invisible(path)
}

# Daily long-format exposure rows for one country, as in the Zenodo files.
exposure_sql <- function(cc, n_clusters = 2, days = 3) {
  sprintf(
    "SELECT '%s' AS country,
            '%s2014000000' || c AS DHSID,
            '%sGE00FL' AS file_source,
            DATE '2014-01-01' + d::INTEGER AS date,
            s AS stat,
            CAST(280 + d AS FLOAT) AS value
     FROM range(1, %d) t(c), range(0, %d) u(d), (VALUES ('mean'), ('min'), ('max')) v(s)",
    cc, cc, cc, n_clusters + 1, days
  )
}
