#' Update linked data
#'
#' Append new linked observations to an existing daily master table.
#'
#' @param daily_master Existing daily master data frame.
#' @param new_rows New rows with the same column structure as `daily_master`.
#'
#' @return Updated daily master data frame.
#' @export
update_linked_data <- function(daily_master, new_rows) {
  missing_in_new <- setdiff(names(daily_master), names(new_rows))
  missing_in_master <- setdiff(names(new_rows), names(daily_master))

  if (length(missing_in_new) > 0 || length(missing_in_master) > 0) {
    stop("daily_master and new_rows must contain the same columns.", call. = FALSE)
  }

  new_rows <- new_rows[, names(daily_master), drop = FALSE]
  out <- rbind(daily_master, new_rows)
  rownames(out) <- NULL
  out
}
