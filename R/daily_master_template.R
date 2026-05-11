#' Daily master template
#'
#' Build an empty daily master table with required linkage columns.
#'
#' @return A data frame with all required daily master columns.
#' @export
daily_master_template <- function() {
  data.frame(
    cluster_id = character(),
    survey_id = character(),
    country = character(),
    latitude = numeric(),
    longitude = numeric(),
    urban_rural = character(),
    buffer_size_km = numeric(),
    date = as.Date(character()),
    source_name = character(),
    variable_name = character(),
    variable_type = character(),
    value = numeric(),
    unit = character(),
    aggregation_method = character(),
    stringsAsFactors = FALSE
  )
}
