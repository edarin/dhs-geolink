#' Write parquet input to one file, sorted bucket by bucket
#'
#' Long-format outputs (one row per birth x period x stat x bin) compress
#' ~20-40x worse when rows are in hash-join order than when each birth's rows
#' sit together (IA br_dob_t2m_bins: 16GB unsorted vs ~0.7GB sorted). A global
#' ORDER BY over India-scale data spills >1TB, but compression only needs
#' LOCAL order, so this splits the input into buckets of births by
#' hash(bucket_cols), sorts each bucket on its own (sized to fit in memory, so
#' it shouldn't spill), and stacks the sorted buckets into `out_path`.
#'
#' Steps 1-2 are resumable: bucket files and sorted parts live under `tmp_dir`
#' and are skipped on a re-run. `tmp_dir` is deleted on success.
#'
#' @param con DuckDB connection (its memory_limit / temp_directory apply).
#' @param src Parquet path or glob to read.
#' @param out_path Final parquet file.
#' @param sort_key SQL ORDER BY list, e.g. "SurveyId, caseid, bord, week".
#' @param tmp_dir Scratch directory for buckets and sorted parts.
#' @param bucket_cols SQL column list hashed to assign buckets - should keep
#'   every row of a birth (or woman) in the same bucket.
#' @param rows_per_bucket Target rows per bucket (~50M sorts in well under
#'   48GB).
#' @return Number of rows written, invisibly.
sort_parquet_by_bucket <- function(
  con,
  src,
  out_path,
  sort_key,
  tmp_dir,
  bucket_cols = "SurveyId, caseid",
  rows_per_bucket = 5e7
) {
  bucket_dir <- file.path(tmp_dir, "buckets")
  sorted_dir <- file.path(tmp_dir, "sorted")
  dir.create(bucket_dir, showWarnings = FALSE, recursive = TRUE)
  dir.create(sorted_dir, showWarnings = FALSE, recursive = TRUE)

  n_rows <- DBI::dbGetQuery(
    con,
    sprintf("SELECT COUNT(*)::BIGINT AS n FROM read_parquet('%s')", src)
  )$n
  n_buckets <- max(1, ceiling(n_rows / rows_per_bucket))

  # 1. partition: one streaming pass, no sort. PARTITION_BY doesn't write the
  # bucket column into the files themselves.
  done_flag <- file.path(bucket_dir, "_DONE")
  if (!file.exists(done_flag)) {
    unlink(file.path(bucket_dir, "bucket=*"), recursive = TRUE)
    DBI::dbExecute(con, "SET preserve_insertion_order=false")
    DBI::dbExecute(
      con,
      sprintf(
        "COPY (SELECT *, hash(%s) %% %d AS bucket FROM read_parquet('%s'))
         TO '%s' (FORMAT PARQUET, COMPRESSION 'zstd', PARTITION_BY (bucket))",
        bucket_cols, n_buckets, src, bucket_dir
      )
    )
    file.create(done_flag)
  }

  # 2. sort each bucket on its own; .tmp + rename so a crash never leaves a
  # half-written part that the skip check would trust.
  for (b in seq(0, n_buckets - 1)) {
    part <- file.path(sorted_dir, sprintf("part_%04d.parquet", b))
    bucket_glob <- file.path(bucket_dir, sprintf("bucket=%d", b), "*.parquet")
    if (file.exists(part) || length(Sys.glob(bucket_glob)) == 0) {
      next
    }
    DBI::dbExecute(
      con,
      sprintf(
        "COPY (SELECT * FROM read_parquet('%s', hive_partitioning = false) ORDER BY %s)
         TO '%s.tmp' (FORMAT PARQUET, COMPRESSION 'zstd')",
        bucket_glob, sort_key, part
      )
    )
    file.rename(paste0(part, ".tmp"), part)
  }

  # 3. stack the sorted parts; insertion order must be preserved here or the
  # parallel reader interleaves parts and undoes the sort.
  DBI::dbExecute(con, "SET preserve_insertion_order=true")
  DBI::dbExecute(
    con,
    sprintf(
      "COPY (SELECT * FROM read_parquet('%s')) TO '%s' (FORMAT PARQUET, COMPRESSION 'zstd')",
      file.path(sorted_dir, "part_*.parquet"), out_path
    )
  )
  DBI::dbExecute(con, "SET preserve_insertion_order=false")

  n_out <- DBI::dbGetQuery(
    con,
    sprintf("SELECT COUNT(*)::BIGINT AS n FROM read_parquet('%s')", out_path)
  )$n
  if (n_out != n_rows) {
    stop(sprintf("sort_parquet_by_bucket: wrote %s rows, expected %s", n_out, n_rows))
  }
  unlink(tmp_dir, recursive = TRUE)
  invisible(n_out)
}
