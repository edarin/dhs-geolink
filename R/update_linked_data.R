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
  if (!setequal(names(daily_master), names(new_rows))) {
    stop("daily_master and new_rows must contain identical column names.", call. = FALSE)
  }

  new_rows <- new_rows[, names(daily_master), drop = FALSE]
  out <- rbind(daily_master, new_rows)
  rownames(out) <- NULL
  out
}
