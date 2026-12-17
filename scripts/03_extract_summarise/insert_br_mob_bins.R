message(sprintf("START %s", Sys.time()))
source(here::here("scripts/R/setup.R"))
source(here::here("scripts/R/segments.R"))
source(here::here("scripts/R/sort_parquet.R"))
source(here::here("scripts/R/bin_args.R"))
source(here::here("scripts/R/birth_build.R"))
load_env()

# Companion to insert_br_mob_exposure.R: for the same 12 calendar-month
# windows before each birth's birth month (b3), plus month 0 (the birth month
# itself), counts how many days in
# that calendar month fall into each of two kinds of temperature bin,
# separately per stat (mean/min/max):
#   - absolute: fixed cutoffs in C (T2M: 5C-wide, <0 ... >=40; UTCI: the
#     10 thermal-stress categories) - see R/bins.R
#   - relative: decile bins (p0-10, p10-20, ..., p90-100) defined by each
#     cluster's own 1980-2010 climatology (see 04_insert_climatology.R
#     under scripts/02_build_master_parquet/) - a day is compared against
#     the LOCAL normal for that cluster/stat, not a global cutoff.
#
# Runs for one variable per call - T2M (default) or UTCI, passed as the
# first CLI argument (Rscript insert_br_mob_bins.R utci). Each variable's
# source table, absolute cutoffs and labels live in R/bins.R; for
# UTCI the absolute bins are the thermal-stress categories rather than 5C
# steps, and relative bins use utci_climatology. Output is long format, one row
# per (birth, month, stat, bin_type, bin), densified so every bin gets a
# row (n_days = 0 where nothing fell in it) - absolute bins are always
# dense since they don't depend on climatology; relative bins are only
# produced (and densified) for (birth, month, stat) combos whose cluster/
# file_source/stat has climatology coverage, so missing climatology shows
# up as absent rows rather than a misleading run of zeros.
#
# Unlike the weekly version, a calendar month's day count varies (28-31),
# so bin counts for a given (birth, month, stat, bin_type) sum to that
# month's actual length, not a fixed number.
#
# Same eligibility rule as insert_br_mob_exposure.R: births whose full
# 12-month window doesn't fit inside the source table's date coverage are dropped
# entirely. Same month-0 rule too: month 0 is complete-or-absent, kept only if
# the whole birth month falls inside the coverage (last non-NULL date of the
# source table), and never affects eligibility. Filtering month >= 1 gives
# exactly the pre-month-0 output.
#
# What to build comes from logs/plan.json: run scripts/plan.R first. One file
# per new survey (tag GN2024DHS), or per exposure year added (tag y2026); see
# scripts/R/birth_build.R, shared by the four insert_br_* scripts.
# Resumable: files already recorded are skipped. Optional second CLI
# argument: comma-separated country codes, e.g.
#   Rscript scripts/03_extract_summarise/insert_br_mob_bins.R t2m GN,AL

table_name <- sprintf("br_mob_%s_bins", tolower(bin_variable_from_args()))

print_birth_paths(table_name)
result <- build_birth_tables(table_name, countries = countries_from_args(2))

stop_if_failed(result)
message(sprintf("END %s", Sys.time()))
