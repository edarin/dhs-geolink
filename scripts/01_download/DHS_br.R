#
# Authors:     UG,
# Maintainers: UG, ED

# Downloads DHS birth recodes (BR) and writes the births of each survey, with
# the variables of interest, to
#   br_dhs/BR_<CC>[_<SurveyId>].parquet      every birth
#   br_dhs_dob/BR_<CC>[_<SurveyId>].parquet  births of the surveys that record
#                                            the exact date of birth (b18)
# no survey in the name for a country's first file.
#
# What to build comes from logs/plan.json: run scripts/plan.R first, without
# --offline, since new birth recodes are only known from the DHS website. Each
# planned file is one segment of br_dhs (see scripts/R/segments.R), recorded in
# dhs_geolink_db/_segments.csv once complete. An item's br_dhs_dob file is
# written and recorded before its br_dhs file, so a survey recorded in br_dhs
# but not in br_dhs_dob has no exact dates of birth.
#
# Ethiopia and Nepal record births in local calendars: b3 and b18 are converted
# to Gregorian dates, see scripts/R/dhs_calendar_conversion.R.
#
# Resumable: items already recorded are skipped. Optional CLI argument:
# comma-separated country codes to restrict the run to, e.g.
#   Rscript scripts/01_download/DHS_br.R GN,NP

source(here::here("scripts/R/setup.R"))
source(here::here("scripts/R/dhs_calendar_conversion.R"))
source(here::here("scripts/R/segments.R"))
load_env()

cli_args <- commandArgs(trailingOnly = TRUE)
only_countries <- if (length(cli_args) >= 1) {
  toupper(strsplit(cli_args[1], ",")[[1]])
} else {
  NULL
}

db_base <- db_dir()
tables <- pipeline_tables()
br_tbl <- tables[tables$table == "br_dhs", ]
dob_tbl <- tables[tables$table == "br_dhs_dob", ]

print_data_paths(
  Reads = c(
    "plan" = here::here("logs", "plan.json"),
    "survey names" = file.path(db_base, "survey_metadata.parquet")
  ),
  Downloads = c(
    "DHS birth recodes" = file.path(Sys.getenv("DATA_IN_FOLDER"), "rdhs_cache", "datasets")
  ),
  Writes = c(
    "all births" = file.path(db_base, br_tbl$dir),
    "surveys with an exact date of birth" = file.path(db_base, dob_tbl$dir),
    "manifest" = segments_path(db_base),
    "date of birth overview table" = here::here("README.md")
  )
)

# Define variables of interest from BR

# Respondent / survey identifiers
# caseid = Unique maternal respondent identifier
# v001   = Cluster (PSU) number
# v002   = Household number
# v003   = Mother's line number within household
# v000   = DHS survey identifier

# Geography
# v101   = Region (first administrative level)
# v025   = Urban/rural residence

# Maternal characteristics
# v011   = Mother's date of birth (Century Month Code, CMC)
# v012   = Mother's age at interview (years)
# v106   = Mother's highest educational level
# v190   = Household wealth quintile (SES)
# v501   = Current marital status
# v130   = Religion
# v714   = Currently working
# v005   = Sampling weight (divide by 1,000,000)

# Child characteristics
# b3     = Child's date of birth (CMC)
# b4     = Child's sex (1 = male, 2 = female)
# bord   = Birth order
# b11    = Previous birth interval (months)
# b0     = Multiple birth indicator
# b18    = Child's date of birth (CDC)
#          0 = singleton
#          >0 = multiple birth (twins, triplets, etc.)
# b17    = Child's day of birth - only pulled in to recompute b18 for
#          Ethiopia/Nepal (see correct_birth_calendar()); dropped again
#          before writing the parquet files.

variables_of_interest <- c(
  # IDs
  "caseid",
  "v001",
  "v002",
  "v003",
  # "v000",

  # Geography
  # "v101",
  # "v025",

  # Maternal
  "v011",
  "v012",
  "v106",
  "v190",
  "v501",
  "v130",
  "v714",
  "v005",

  # Child
  "b3",
  "b4",
  "b11",
  'b17',
  'b18',
  "bord",
  "b0"
)

# --- Work to do --------------------------------------------------------------

build_plan <- read_plan()
if (length(build_plan$dhs) == 0) {
  stop(
    "The plan was made without checking the DHS website, so it cannot list new ",
    "birth recodes. Run Rscript scripts/plan.R again without --offline.",
    call. = FALSE
  )
}
work <- pending_work(br_tbl$table, build_plan)
if (!is.null(only_countries)) {
  work <- work[work$country %in% only_countries, ]
}
message(sprintf(
  "Birth recodes: %d file(s) to build, %d survey(s).",
  nrow(work), length(unlist(work$units))
))

# --- Build -------------------------------------------------------------------

# One survey's births: the variables of interest, all whole numbers except
# caseid, with Gregorian dates.
read_births <- function(survey_id, country, datasets) {
  message("Processing ", survey_id)
  d <- datasets[datasets$SurveyId == survey_id, ]
  if (nrow(d) != 1) {
    stop(survey_id, ": expected one birth recode file, found ", nrow(d))
  }
  # get_datasets() returns a message instead of a path when it cannot download
  path <- unlist(get_datasets(d$FileName))
  if (length(path) != 1 || !file.exists(path)) {
    stop(survey_id, ": not downloaded (", paste(path, collapse = " "), ")")
  }
  dat <- as.data.table(readRDS(path))

  missing_vars <- setdiff(variables_of_interest, names(dat))
  if (length(missing_vars) > 0) {
    message("  not in this survey: ", paste(missing_vars, collapse = ", "))
    dat[, (missing_vars) := NA_integer_]
  }
  br <- dat[, ..variables_of_interest]

  # Plain integers: arrow cannot store labelled columns, and every file of a
  # table must have the same column types, also where a variable is all missing.
  for (v in setdiff(variables_of_interest, "caseid")) {
    x <- as.vector(haven::zap_labels(br[[v]]))
    int <- suppressWarnings(as.integer(x))
    if (!identical(is.na(x), is.na(int)) || any(int != x, na.rm = TRUE)) {
      stop(survey_id, ": ", v, " has values that are not whole numbers")
    }
    set(br, j = v, value = int)
  }
  br[, caseid := as.character(caseid)]

  br <- correct_birth_calendar(br, country, as.numeric(d$SurveyYear))
  check_birth_dates(br, country)
  br[, SurveyId := survey_id]
  br[, b17 := NULL]
  setnames(br, "v001", "DHSCLUST")
  br
}

# Write a file to a temporary name, check that it holds the births it should,
# move it into place and record it.
write_segment <- function(df, tbl, country, file, n_expected) {
  path <- file.path(db_base, file)
  dir.create(dirname(path), showWarnings = FALSE, recursive = TRUE)
  tmp <- file.path(dirname(path), paste0(".tmp_", basename(path)))
  on.exit(unlink(tmp), add = TRUE)
  write_parquet(df, tmp)

  written <- read_parquet(tmp, col_select = "SurveyId") |>
    count(unit = SurveyId)
  if (!setequal(written$unit, names(n_expected)) ||
    any(written$n != n_expected[written$unit])) {
    stop(file, ": surveys or number of births differ from the birth recodes")
  }
  move_into_place(tmp, path)
  record_segment(tbl$table, file, country, written)
  message(sprintf(
    "  wrote %s (%s births)", file, format(nrow(df), big.mark = ",")
  ))
}

build_item <- function(item, datasets) {
  births <- lapply(item$units[[1]], read_births, item$country, datasets)
  names(births) <- item$units[[1]]
  empty <- names(births)[vapply(births, nrow, 1L) == 0]
  if (length(empty) > 0) {
    stop("no births in ", paste(empty, collapse = ", "))
  }
  n <- vapply(births, nrow, 1L)
  with_dob <- names(births)[vapply(births, function(b) any(!is.na(b$b18)), NA)]
  births <- rbindlist(births, use.names = TRUE)

  # br_dhs_dob first: see the top of this file
  dob_file <- work_file(dob_tbl, item$country, item$tag)
  if (length(with_dob) == 0) {
    message("  no exact dates of birth")
  } else if (!(dob_file %in% read_segments(db_base)$file)) {
    write_segment(
      births[SurveyId %in% with_dob], dob_tbl, item$country, dob_file,
      n[with_dob]
    )
  }
  write_segment(births[, !"b18"], br_tbl, item$country, item$file, n)
}

failed <- character()
if (nrow(work) > 0) {
  # set_rdhs_config() reads the DHS password from the RDHS_USER_PASS env var
  # (prompting interactively if it's unset), not from .env's DHS_PASSWORD - so
  # without this line it silently falls back to an interactive prompt, which
  # in a non-interactive run leaves password = NULL cached in rdhs.json
  # forever (since the block below only runs once, when the file is missing).
  Sys.setenv(RDHS_USER_PASS = Sys.getenv("DHS_PASSWORD"))
  Sys.setenv("rdhs_RENVIRON_PERMISSION" = 1)
  Sys.setenv(rdhs_DATA_TABLE = "TRUE")
  Sys.setenv(rdhs_LOUD_DOWNLOAD = TRUE)
  if (!file.exists("rdhs.json")) {
    set_rdhs_config(
      email = Sys.getenv("DHS_EMAIL"),
      project = Sys.getenv("DHS_PROJECT"),
      config_path = "rdhs.json",
      cache_path = file.path(Sys.getenv("DATA_IN_FOLDER"), "rdhs_cache"),
      global = FALSE
    )
  }
  datasets <- as.data.frame(dhs_datasets(fileType = "BR", fileFormat = "flat"))

  for (i in seq_len(nrow(work))) {
    tryCatch(
      build_item(work[i, ], datasets),
      error = function(e) {
        message("  FAILED ", work$file[i], ": ", conditionMessage(e))
        failed <<- c(failed, work$file[i])
      }
    )
  }
}

# --- README table ------------------------------------------------------------

# Surveys with exact dates of birth per country, from everything recorded in
# the manifest (not only this run).
segments <- read_segments(db_base)
surveys <- read_parquet(file.path(db_base, "survey_metadata.parquet")) |>
  distinct(SurveyId, CountryName, SurveyYear)
dob_overview <- segments |>
  filter(table == br_tbl$table) |>
  distinct(country, SurveyId = unit) |>
  left_join(surveys, by = "SurveyId") |>
  mutate(has_dob = SurveyId %in% segments$unit[segments$table == dob_tbl$table]) |>
  group_by(CountryName, country) |>
  summarise(
    n_surveys = n(),
    n_surveys_dob = sum(has_dob),
    years_with_dob = paste(sort(unique(SurveyYear[has_dob])), collapse = ", "),
    .groups = "drop"
  ) |>
  filter(n_surveys_dob > 0) |>
  arrange(CountryName)

dob_lines <- c(
  "| Country | Code | Surveys with DOB | Total surveys with GPS | Years with DOB |",
  "| --- | --- | ---: | ---: | --- |",
  sprintf(
    "| %s | %s | %d | %d | %s |",
    dob_overview$CountryName, dob_overview$country, dob_overview$n_surveys_dob,
    dob_overview$n_surveys, dob_overview$years_with_dob
  )
)
writeLines(dob_lines, here::here("dob_overview_table.md"))
update_readme_section("dob_overview_table", c("", dob_lines, ""))

message(sprintf(
  "Done: %d file(s) built, %d failed.", nrow(work) - length(failed), length(failed)
))
if (length(failed) > 0) {
  stop(
    "Not built: ", paste(failed, collapse = ", "),
    ". Run this script again to retry.", call. = FALSE
  )
}
