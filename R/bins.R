#' Bin settings for binned temperature exposure
#'
#' Per-variable settings for the absolute bins in the `br_{dob,mob}_*_bins`
#' tables. The pipeline (climatology and bins scripts) uses the same
#' definitions, so a variable's source table and cutoffs are defined once.
#'
#' Each entry is a list with:
#' - `source`: long-format exposure table in `dhs_geolink_db` (values in
#'   Kelvin: both T2M and UTCI are delivered in K by the Copernicus Climate
#'   Data Store).
#' - `abs_breaks_c`: absolute bin edges in degrees C. Bins are
#'   lower-inclusive: a value exactly on an edge goes to the bin above it.
#' - `abs_labels`: one label per bin, low to high
#'   (`length(abs_breaks_c) + 1` labels).
#'
#' UTCI bins are the standard thermal-stress categories (Bröde et al. 2012),
#' in degrees C: below -40 extreme cold, -40 to -27 very strong cold, -27 to
#' -13 strong cold, -13 to 0 moderate cold, 0 to 9 slight cold, 9 to 26 no
#' thermal stress, 26 to 32 moderate heat, 32 to 38 strong heat, 38 to 46
#' very strong heat, above 46 extreme heat.
#'
#' @format A named list (`T2M`, `UTCI`) of lists.
#' @references Bröde P, et al. (2012). Deriving the operational procedure for
#'   the Universal Thermal Climate Index (UTCI). *International Journal of
#'   Biometeorology*, 56, 481-494. \doi{10.1007/s00484-011-0454-1}
#' @examples
#' bin_variables$UTCI$abs_labels
#' @export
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

#' SQL CASE mapping a Kelvin value to its absolute bin label
#'
#' @param cfg One entry of [bin_variables].
#' @param value_col SQL expression holding the value in Kelvin.
#' @return A character scalar of SQL.
#' @keywords internal
#' @noRd
abs_bin_case_sql <- function(cfg, value_col = "exposure.value") {
  stopifnot(length(cfg$abs_labels) == length(cfg$abs_breaks_c) + 1)
  whens <- sprintf(
    "    WHEN (%s - 273.15) < %s THEN '%s'",
    value_col,
    cfg$abs_breaks_c,
    utils::head(cfg$abs_labels, -1)
  )
  sprintf(
    "\n  CASE\n%s\n    ELSE '%s'\n  END",
    paste(whens, collapse = "\n"),
    utils::tail(cfg$abs_labels, 1)
  )
}

#' SQL VALUES list of absolute bin labels, for densifying output
#'
#' @param cfg One entry of [bin_variables].
#' @return A character scalar of SQL.
#' @keywords internal
#' @noRd
abs_bin_values_sql <- function(cfg) {
  paste(sprintf("('%s')", cfg$abs_labels), collapse = ", ")
}
