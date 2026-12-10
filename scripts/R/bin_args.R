#' Pick the bin variable from the first CLI argument (default "T2M")
#'
#' e.g. `Rscript insert_br_dob_bins.R utci`. Valid variables are the names
#' of `bin_variables` (package, R/bins.R).
#' @return A variable name in `names(bin_variables)`, upper-case.
bin_variable_from_args <- function() {
  cli_args <- commandArgs(trailingOnly = TRUE)
  var <- if (length(cli_args) >= 1) toupper(cli_args[1]) else "T2M"
  stopifnot(var %in% names(bin_variables))
  var
}
