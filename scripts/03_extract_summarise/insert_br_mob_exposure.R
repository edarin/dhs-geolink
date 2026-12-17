message(sprintf("START %s", Sys.time()))
source(here::here("scripts/R/setup.R"))
source(here::here("scripts/R/segments.R"))
source(here::here("scripts/R/sort_parquet.R"))
source(here::here("scripts/R/birth_build.R"))
load_env()

# Links every birth in br_dhs (b3, the Century Month Code of birth - present
# for essentially all BR records, unlike b18 which only exists for the
# subset in br_dhs_dob) to its cluster's exposure history in one of the
# long-format dhs_geolink_db tables (lghap_pm25, lghap_aod, era5_t2m,
# era5_tp, ...) and collapses the 12 calendar months before the birth month
# into 12 monthly stats, plus month 0 (the birth month itself).
#
# All countries in br_dhs are processed for a given variable, intersected
# with whatever countries that exposure table covers (b3 has no missingness
# in br_dhs - see scripts/01_download/DHS_br.R).
#
# Per birth:
#   birth_month_date = first day of the Gregorian month encoded by b3
#                       (DHS Century Month Code: month 1 = 1900-01)
#   month 0  = the birth month itself (birth_month_date .. end of that month)
#   month 1  = the calendar month immediately before birth_month_date
#   month 12 = the most distant month in the window (12 months before)
# Months 1-12 are the original pre-birth window: filtering month >= 1 gives
# exactly the pre-month-0 output.
# Each month's value is the mean of the daily stat (mean/min/max) already
# computed in the source table - i.e. monthly mean-of-daily-mean,
# mean-of-daily-max, mean-of-daily-min. Births whose full 12-month window
# doesn't fit inside the source table's date coverage are dropped entirely
# (see eligible_births below) rather than kept with a truncated history.
# Month 0 does NOT affect eligibility: it is complete-or-absent - included
# only if the whole birth month falls inside the source table's coverage
# (has_month0), otherwise that birth simply has no month-0 rows (typically
# births in the last month of coverage).
#
# bord (birth order number) is carried through as the birth-level id
# alongside caseid: caseid alone is not unique within a mother's birth
# history (one row per child), but (SurveyId, caseid, bord) is.
#
# What to build comes from logs/plan.json: run scripts/plan.R first. One file
# per new survey (tag GN2024DHS), or per exposure year added (tag y2026); see
# scripts/R/birth_build.R, shared by the four insert_br_* scripts.
# Resumable: files already recorded are skipped. Optional CLI argument:
# comma-separated country codes, e.g.
#   Rscript scripts/03_extract_summarise/insert_br_mob_exposure.R GN,AL

# Exposure variables: each needs an entry in exposure_sources
# (R/birth_exposure.R, package) and in pipeline_tables() (scripts/R/segments.R).
vars_to_process <- c("PM25", "T2M", "TP", "UTCI")
table_names <- paste0("br_mob_", tolower(vars_to_process))

print_birth_paths(table_names, readme = TRUE)
result <- build_birth_tables(table_names, countries = countries_from_args(1))
if (length(result$built) > 0) {
  message("Updating the README overview table...")
  update_birth_overview("mob")
}

stop_if_failed(result)
message(sprintf("END %s", Sys.time()))
