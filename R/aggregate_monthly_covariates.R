#' Aggregate monthly covariates
#'
#' Aggregate daily linked covariates to month level.
#'
#' @param daily_master A data frame that includes at least `cluster_id`, `date`,
#'   `variable_name`, and `value` columns.
#'
#' @return A data frame with month-level summary statistics by cluster and
#'   variable.
#' @export
aggregate_monthly_covariates <- function(daily_master) {
  required_cols <- c("cluster_id", "date", "variable_name", "value")
  missing_cols <- setdiff(required_cols, names(daily_master))

  if (length(missing_cols) > 0) {
    stop(
      sprintf("Missing required columns: %s", paste(missing_cols, collapse = ", ")),
      call. = FALSE
    )
  }

  month <- format(as.Date(daily_master$date), "%Y-%m")
  key <- paste(daily_master$cluster_id, month, daily_master$variable_name, sep = "||")
  groups <- split(daily_master$value, key)

  out <- data.frame(
    key = names(groups),
    mean_value = as.numeric(vapply(groups, mean, numeric(1), na.rm = TRUE)),
    min_value = as.numeric(vapply(groups, min, numeric(1), na.rm = TRUE)),
    max_value = as.numeric(vapply(groups, max, numeric(1), na.rm = TRUE)),
    n_days = as.integer(vapply(groups, function(x) sum(!is.na(x)), integer(1))),
    stringsAsFactors = FALSE
  )

  split_key <- strsplit(out$key, "\\|\\|")
  out$cluster_id <- vapply(split_key, `[`, character(1), 1)
  out$month <- vapply(split_key, `[`, character(1), 2)
  out$variable_name <- vapply(split_key, `[`, character(1), 3)
  out$key <- NULL

  out[, c("cluster_id", "month", "variable_name", "mean_value", "min_value", "max_value", "n_days")]
}
