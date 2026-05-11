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

  date_values <- if (inherits(daily_master$date, "Date")) {
    daily_master$date
  } else {
    as.Date(daily_master$date)
  }

  monthly <- data.frame(
    cluster_id = daily_master$cluster_id,
    month = format(date_values, "%Y-%m"),
    variable_name = daily_master$variable_name,
    value = daily_master$value
  )

  out <- aggregate(
    value ~ cluster_id + month + variable_name,
    data = monthly,
    FUN = function(x) {
      if (all(is.na(x))) {
        return(c(mean_value = NA_real_, min_value = NA_real_, max_value = NA_real_, n_observations = 0))
      }
      c(
        mean_value = mean(x, na.rm = TRUE),
        min_value = min(x, na.rm = TRUE),
        max_value = max(x, na.rm = TRUE),
        n_observations = sum(!is.na(x))
      )
    }
  )

  stats <- do.call(rbind, out$value)
  expected_stats <- c("mean_value", "min_value", "max_value", "n_observations")
  if (!is.matrix(stats) || !all(expected_stats %in% colnames(stats))) {
    found_stats <- if (is.null(colnames(stats))) "none" else paste(colnames(stats), collapse = ", ")
    stop(
      sprintf(
        "Monthly aggregation expected stats [%s] but found [%s].",
        paste(expected_stats, collapse = ", "),
        found_stats
      ),
      call. = FALSE
    )
  }
  stats_df <- as.data.frame(stats)
  stats_df[] <- lapply(stats_df, as.numeric)
  out$value <- NULL
  out <- cbind(out, stats_df)

  out[, c("cluster_id", "month", "variable_name", expected_stats)]
}
