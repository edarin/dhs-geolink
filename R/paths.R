#' Get parquet directory from environment
#'
#' Returns the parquet root directory specified via `.env`/environment variable.
#'
#' @return Character scalar path to parquet root.
#' @export
get_parquet_dir <- function() {
  parquet_dir <- Sys.getenv("DHS_GEOLINK_PARQUET_DIR", unset = "")
  if (identical(parquet_dir, "")) {
    stop("Set DHS_GEOLINK_PARQUET_DIR in your .env/environment before running parquet workflows.", call. = FALSE)
  }
  parquet_dir
}
