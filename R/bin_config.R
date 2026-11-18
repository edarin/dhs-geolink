#' Per-variable settings for binned exposure
#'
#' Shared by scripts/02_build_master_parquet/04_insert_climatology.R and
#' scripts/03_extract_summarise/insert_br_{dob,mob}_bins.R, so a variable's
#' source table and absolute bin cutoffs are defined in one place.
#'
#' - `source`: long-format exposure folder under dhs_geolink_db (values in
#'   Kelvin - both T2M and UTCI are delivered in K by CDS).
#' - `abs_breaks_c`: absolute bin edges in degrees C. Bins are lower-inclusive,
#'   i.e. a value exactly on an edge goes to the bin above it.
#' - `abs_labels`: one label per bin, low to high (length(abs_breaks_c) + 1).
#'
#' UTCI bins are the standard thermal-stress categories (Brode et al. 2012):
#' <-40 extreme cold, -40..-27 very strong cold, -27..-13 strong cold,
#' -13..0 moderate cold, 0..9 slight cold, 9..26 no thermal stress,
#' 26..32 moderate heat, 32..38 strong heat, 38..46 very strong heat,
#' >46 extreme heat.
bin_variables <- list(
  T2M = list(
    source = "psu_era5_t2m",
    abs_breaks_c = seq(0, 40, by = 5),
    abs_labels = c(
      "<0", "0-5", "5-10", "10-15", "15-20",
      "20-25", "25-30", "30-35", "35-40", ">=40"
    )
  ),
  UTCI = list(
    source = "psu_era5_utci",
    abs_breaks_c = c(-40, -27, -13, 0, 9, 26, 32, 38, 46),
    abs_labels = c(
      "extreme_cold", "very_strong_cold", "strong_cold", "moderate_cold",
      "slight_cold", "no_thermal_stress", "moderate_heat", "strong_heat",
      "very_strong_heat", "extreme_heat"
    )
  )
)

#' Pick the bin variable from the first CLI argument (default "T2M")
#'
#' e.g. `Rscript insert_br_dob_bins.R utci`.
#' @return A variable name in `names(bin_variables)`, upper-case.
bin_variable_from_args <- function() {
  cli_args <- commandArgs(trailingOnly = TRUE)
  var <- if (length(cli_args) >= 1) toupper(cli_args[1]) else "T2M"
  stopifnot(var %in% names(bin_variables))
  var
}

#' SQL CASE mapping a Kelvin value to its absolute bin label
#'
#' @param cfg One entry of `bin_variables`.
#' @param value_col SQL expression holding the value in Kelvin.
abs_bin_case_sql <- function(cfg, value_col = "exposure.value") {
  stopifnot(length(cfg$abs_labels) == length(cfg$abs_breaks_c) + 1)
  whens <- sprintf(
    "    WHEN (%s - 273.15) < %s THEN '%s'",
    value_col,
    cfg$abs_breaks_c,
    head(cfg$abs_labels, -1)
  )
  sprintf(
    "\n  CASE\n%s\n    ELSE '%s'\n  END",
    paste(whens, collapse = "\n"),
    tail(cfg$abs_labels, 1)
  )
}

#' SQL VALUES list of absolute bin labels, for densifying output
#'
#' @param cfg One entry of `bin_variables`.
abs_bin_values_sql <- function(cfg) {
  paste(sprintf("('%s')", cfg$abs_labels), collapse = ", ")
}
