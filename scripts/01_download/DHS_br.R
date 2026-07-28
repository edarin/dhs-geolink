#
# Authors:     UG,
# Maintainers: UG, ED

source("R/setup.R")
load_env()

# Configure rdhs
update_rdhs_config <- FALSE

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
#          0 = singleton
#          >0 = multiple birth (twins, triplets, etc.)

variables_of_interest <- c(
  # IDs
  "caseid",
  "v001",
  "v002",
  "v003",
  "v000",

  # Geography
  "v101",
  "v025",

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
  "bord",
  "b0"
)

# Retrieve metadata for BR and GE datasets
dat_br <- as.data.table(dhs_datasets(fileType = "BR", fileFormat = "flat"))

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

  # Add metadata to the subset
  dat_subset[, `:=`(
    SurveyId = survid,
    CountryName = dat_br[SurveyId == survid, CountryName][1],
    SurveyYear = dat_br[SurveyId == survid, SurveyYear][1]
  )]

  br_subset[[survid]] <- dat_subset
}

# Write per-country BR parquet files to dhs_geolink_db/dhs_br. haven_labelled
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
# throughout dhs_geolink_db (e.g. era5_t2m/T2M_<CC>.parquet); join it in from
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
    "Warning: no DHS_CountryCode found for SurveyId(s): ",
    paste(missing_cc, collapse = ", ")
  )
}

dhs_br_dir <- file.path(
  Sys.getenv("DATA_OUT_FOLDER"),
  "dhs_geolink_db",
  "dhs_br"
)
dir.create(dhs_br_dir, showWarnings = FALSE, recursive = TRUE)

for (cc in sort(unique(na.omit(br_all$DHS_CountryCode)))) {
  write_parquet(
    br_all[DHS_CountryCode == cc][,
      -c('CountryName', 'SurveyYear', 'DHS_CountryCode', 'v101', 'v000', 'v025')
    ],
    file.path(dhs_br_dir, sprintf("BR_%s.parquet", cc))
  )
}

message(sprintf(
  "Wrote %d per-country BR parquet file(s) to %s",
  length(unique(na.omit(br_all$DHS_CountryCode))),
  dhs_br_dir
))
