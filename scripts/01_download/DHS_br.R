#
# Authors:     UG,
# Maintainers: UG, ED

#
# One-off re-run scope for countries needing reprocessing without redoing the
# full BR pull (e.g. the ET/NP calendar-correction fix below). NULL processes
# every country as usual.
countries_filter <- c("ET", "NP")

#

source(here::here("scripts/R/setup.R"))
source(here::here("scripts/R/dhs_calendar_conversion.R"))
load_env()

print_data_paths(
  Reads = c(
    "survey inventory" =
      file.path(Sys.getenv("DATA_OUT_FOLDER"), "DHS", "gps_datasets_metadata.csv")
  ),
  Downloads = c(
    "DHS birth recodes" = file.path(Sys.getenv("DATA_IN_FOLDER"), "rdhs_cache", "datasets")
  ),
  Writes = c(
    "all births" = file.path(Sys.getenv("DATA_OUT_FOLDER"), "dhs_geolink_db", "br_dhs"),
    "surveys with an exact date of birth" =
      file.path(Sys.getenv("DATA_OUT_FOLDER"), "dhs_geolink_db", "br_dhs_dob"),
    "date of birth overview table" = here::here("README.md")
  )
)

# Configure rdhs
update_rdhs_config <- FALSE

# set_rdhs_config() reads the DHS password from the RDHS_USER_PASS env var
# (prompting interactively if it's unset), not from .env's DHS_PASSWORD - so
# without this line it silently falls back to an interactive prompt, which
# in a non-interactive run leaves password = NULL cached in rdhs.json
# forever (since the block below only runs once, when the file is missing).
Sys.setenv(RDHS_USER_PASS = Sys.getenv("DHS_PASSWORD"))

if (!file.exists("rdhs.json") | update_rdhs_config) {
  set_rdhs_config(
    email = Sys.getenv("DHS_EMAIL"),
    project = Sys.getenv("DHS_PROJECT"),
    config_path = "rdhs.json",
    cache_path = file.path(Sys.getenv("DATA_IN_FOLDER"), "rdhs_cache"),
    global = FALSE
  )
}


# Set environment variables for rdhs
Sys.setenv("rdhs_RENVIRON_PERMISSION" = 1)
Sys.setenv(rdhs_DATA_TABLE = "TRUE")
Sys.setenv(rdhs_LOUD_DOWNLOAD = TRUE)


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
#          Ethiopia/Nepal (see calendar-correction block below); dropped
#          again before writing the per-country parquet files.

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


# Retrieve metadata for BR and GE datasets
dat_br <- as.data.table(dhs_datasets(
  fileType = "BR",
  fileFormat = "flat",
  countryIds = countries_filter
))

# Keep only surveys up to and including 2024
dat_br <- dat_br[SurveyYear <= 2024]

# Download BR datasets
dat_br[, path := unlist(get_datasets(FileName))]


# Initialize lists to store results
br_subset <- list()

# Loop through each BR survey
for (survid in dat_br$SurveyId) {
  message(paste("Processing SurveyId:", survid))

  # Load BR dataset
  dat <- tryCatch(
    {
      readRDS(dat_br[SurveyId == survid, path][1])
    },
    error = function(e) {
      message(paste("Error loading BR dataset for SurveyId:", survid))
      message("Error: ", e$message)
      return(NULL)
    }
  )

  # Skip if loading failed
  if (is.null(dat)) {
    next
  }

  # Ensure the dataset is a data.table
  dat <- as.data.table(dat)

  # Check for missing variables and handle them
  missing_vars <- setdiff(variables_of_interest, names(dat))
  if (length(missing_vars) > 0) {
    message(paste(
      "Missing variables in SurveyId:",
      survid,
      "-",
      paste(missing_vars, collapse = ", ")
    ))
    dat[, (missing_vars) := NA]
  }

  # Subset to variables of interest
  dat_subset <- dat[, ..variables_of_interest]

  # Add metadata to the subset. SurveyYear comes back from dhs_datasets() as
  # character, not numeric - coerced here so downstream numeric comparisons
  # (needs_ethiopian_correction(), needs_nepal_century_adjustment()) don't
  # silently error on it.
  dat_subset[, `:=`(
    SurveyId = survid,
    CountryName = dat_br[SurveyId == survid, CountryName][1],
    SurveyYear = as.numeric(dat_br[SurveyId == survid, SurveyYear][1])
  )]

  br_subset[[survid]] <- dat_subset
}

# Write per-country BR parquet files to dhs_geolink_db/br_dhs. haven_labelled
# columns (from the underlying .dta files) are zapped to plain integers first
# since arrow can't round-trip the labelled class, and rbindlist() would
# otherwise error on the class mismatches between surveys that have a
# variable natively vs. ones where it was NA-filled above.
br_all <- rbindlist(
  lapply(br_subset, function(d) {
    d[] <- lapply(d, function(col) {
      if (inherits(col, "haven_labelled")) haven::zap_labels(col) else col
    })
    d
  }),
  use.names = TRUE,
  fill = TRUE
)

setnames(br_all, "v001", "DHSCLUST")

# DHS_CountryCode is the 2-letter code used to name per-country files
# throughout dhs_geolink_db (e.g. psu_era5_t2m/T2M_<CC>.parquet); join it in from
# the survey metadata written by DHS_gps.R rather than assuming SurveyId's
# first two letters always match it.
survey_cc <- unique(as.data.table(read.csv(
  file.path(Sys.getenv("DATA_OUT_FOLDER"), "DHS", "gps_datasets_metadata.csv")
))[, .(SurveyId, DHS_CountryCode)])

br_all <- br_all |> filter(!grepl('SPA', SurveyId))
br_all[survey_cc, DHS_CountryCode := i.DHS_CountryCode, on = "SurveyId"]

missing_cc <- unique(br_all[is.na(DHS_CountryCode), SurveyId])
if (length(missing_cc) > 0) {
  message(
    "Warning: no GPS found for SurveyId(s): ",
    paste(missing_cc, collapse = ", ")
  )
}

br_all <- br_all[!is.na(DHS_CountryCode), ]

# Ethiopia and Nepal DHS surveys record child date of birth using local
# calendars (Ethiopian, Bikram Sambat) rather than Gregorian, so both b3
# (month/year) and, where present, b18 (day) are labelled in the local
# calendar rather than Gregorian for every historical survey from these two
# countries - not just the (newest, per country) surveys that happen to
# also carry an exact day of birth. Recompute both using the
# calendar-specific conversions in scripts/R/dhs_calendar_conversion.R (see that
# file's header for how this was derived and validated). This is done
# per-survey rather than per-country since a country can have some surveys
# already in Gregorian (e.g. ET2024DHS) and older ones that aren't.
#
# Where b17 (exact day) is available, b3 and b18 are both derived from the
# same reconstructed date, so they can never disagree (this matters for
# Ethiopia's rare 29-Feb rows, which resolve to a different year than the
# rest of that survey - see ethiopian_hybrid_to_date()). Where b17 isn't
# available (every pre-2016/2016-ish survey), only b3 can be corrected, via
# a day-agnostic approximation (Ethiopia: a fixed 7-year shift, exact at
# month resolution; Nepal: the Gregorian month straddling the 1st of that
# BS month).
for (survid in unique(br_all[DHS_CountryCode == "ET", SurveyId])) {
  survey_rows <- br_all$SurveyId == survid
  if (!any(survey_rows)) {
    next
  }
  survey_year <- br_all[survey_rows, SurveyYear][1]
  if (!needs_ethiopian_correction(br_all[survey_rows, b3], survey_year)) {
    next
  }
  message(sprintf(
    "Applying Ethiopian calendar correction to b3/b18 for %s",
    survid
  ))

  day_rows <- survey_rows & !is.na(br_all$b17)
  if (any(day_rows)) {
    date <- ethiopian_hybrid_to_date(
      br_all[day_rows, b3],
      br_all[day_rows, b17]
    )
    br_all[day_rows, b18 := date_to_cdc(date)]
    br_all[day_rows, b3 := cmc_from_date(date)]
  }

  month_only_rows <- survey_rows & is.na(br_all$b17)
  br_all[month_only_rows, b3 := b3 + ethiopian_cmc_shift]
}

for (survid in unique(br_all[DHS_CountryCode == "NP", SurveyId])) {
  survey_rows <- br_all$SurveyId == survid
  if (!any(survey_rows)) {
    next
  }
  survey_year <- br_all[survey_rows, SurveyYear][1]
  century_shift <- if (
    needs_nepal_century_adjustment(br_all[survey_rows, b3], survey_year)
  ) {
    100L
  } else {
    0L
  }
  message(sprintf(
    "Applying Bikram Sambat calendar correction to b3/b18 for %s (century shift=%d)",
    survid,
    century_shift
  ))

  day_rows <- survey_rows & !is.na(br_all$b17)
  if (any(day_rows)) {
    decoded <- decode_cmc(br_all[day_rows, b3])
    date <- bikram_sambat_to_date(
      decoded$year + century_shift,
      decoded$month,
      br_all[day_rows, b17]
    )
    br_all[day_rows, b18 := date_to_cdc(date)]
    br_all[day_rows, b3 := cmc_from_date(date)]
  }

  month_only_rows <- survey_rows & is.na(br_all$b17)
  if (any(month_only_rows)) {
    decoded <- decode_cmc(br_all[month_only_rows, b3])
    date <- bikram_sambat_to_date(
      decoded$year + century_shift,
      decoded$month,
      1
    )
    br_all[month_only_rows, b3 := cmc_from_date(date)]
  }
}

dhs_br_dir <- file.path(
  Sys.getenv("DATA_OUT_FOLDER"),
  "dhs_geolink_db",
  "br_dhs"
)
dhs_br_dob_dir <- file.path(
  Sys.getenv("DATA_OUT_FOLDER"),
  "dhs_geolink_db",
  "br_dhs_dob"
)
dir.create(dhs_br_dir, showWarnings = FALSE, recursive = TRUE)
dir.create(dhs_br_dob_dir, showWarnings = FALSE, recursive = TRUE)
survey_ids_dob <- br_all[!is.na(b18), 'SurveyId'] |> unique()

# Generate a DOB (b18) coverage overview table for the README, mirroring the
# country_overview_table generated in DHS_gps.R.
dob_overview <- br_all |>
  distinct(SurveyId, CountryName, DHS_CountryCode, SurveyYear) |>
  mutate(has_dob = SurveyId %in% survey_ids_dob$SurveyId) |>
  group_by(CountryName, DHS_CountryCode) |>
  summarise(
    n_surveys = n_distinct(SurveyId),
    n_surveys_dob = n_distinct(SurveyId[has_dob]),
    years_with_dob = paste(sort(unique(SurveyYear[has_dob])), collapse = ", "),
    .groups = "drop"
  ) |>
  arrange(CountryName) |>
  filter(n_surveys_dob > 0)

dob_lines <- c(
  "| Country | Code | Surveys with DOB | Total surveys | Years with DOB |",
  "| --- | --- | ---: | ---: | --- |"
)

for (i in seq_len(nrow(dob_overview))) {
  row <- dob_overview[i, ]
  dob_lines <- c(
    dob_lines,
    paste0(
      "| ",
      row$CountryName,
      " | ",
      row$DHS_CountryCode,
      " | ",
      row$n_surveys_dob,
      " | ",
      row$n_surveys,
      " | ",
      row$years_with_dob,
      " |"
    )
  )
}

writeLines(dob_lines, "./dob_overview_table.md")

# Update README.md with the generated DOB overview table
readme_path <- "README.md"
readme_lines <- readLines(readme_path, warn = FALSE)
dob_table_start <- "<!-- dob_overview_table:start -->"
dob_table_end <- "<!-- dob_overview_table:end -->"
dob_start_idx <- match(dob_table_start, readme_lines)
dob_end_idx <- match(dob_table_end, readme_lines)

if (
  !is.na(dob_start_idx) && !is.na(dob_end_idx) && dob_end_idx > dob_start_idx
) {
  readme_lines <- c(
    readme_lines[seq_len(dob_start_idx)],
    dob_lines,
    readme_lines[dob_end_idx:length(readme_lines)]
  )
  writeLines(readme_lines, readme_path)
}
dhs_br_dir <- file.path(
  Sys.getenv("DATA_OUT_FOLDER"),
  "dhs_geolink_db",
  "br_dhs"
)
dhs_br_dob_dir <- file.path(
  Sys.getenv("DATA_OUT_FOLDER"),
  "dhs_geolink_db",
  "br_dhs_dob"
)
dir.create(dhs_br_dir, showWarnings = FALSE, recursive = TRUE)
dir.create(dhs_br_dob_dir, showWarnings = FALSE, recursive = TRUE)
for (cc in sort(unique(br_all$DHS_CountryCode))) {
  br_ctry <- br_all[DHS_CountryCode == cc]
  if (any(!is.na(br_ctry$b18))) {
    write_parquet(
      br_ctry[
        SurveyId %in% survey_ids_dob$SurveyId,
        -c(
          'CountryName',
          'SurveyYear',
          'DHS_CountryCode',
          'v101',
          'v000',
          'v025',
          'b17'
        )
      ],
      file.path(dhs_br_dob_dir, sprintf("BR_%s.parquet", cc))
    )
  }
  write_parquet(
    br_ctry[,
      -c(
        'CountryName',
        'SurveyYear',
        'DHS_CountryCode',
        'v101',
        'v000',
        'v025',
        'b17',
        'b18'
      )
    ],
    file.path(dhs_br_dir, sprintf("BR_%s.parquet", cc))
  )
}


message(sprintf(
  "Wrote %d per-country BR parquet file(s) to %s",
  length(unique(na.omit(br_all$DHS_CountryCode))),
  dhs_br_dir
))
