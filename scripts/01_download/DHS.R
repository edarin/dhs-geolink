source("R/setup.R")
## Set up your DHS credentials [password: Rostockin922!
load_env()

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

# Access DHS datasets metadata and filter for GPS datasets
datasets <- dhs_datasets()

gps_datasets <- datasets |>
  filter(FileType == "Geographic Data") |>
  mutate(BaseFile = toupper(gsub("\\.ZIP$", "", FileName))) |>
  dplyr::select(
    SurveyId,
    SurveyType,
    CountryName,
    DHS_CountryCode,
    SurveyYear,
    SurveyYearLabel,
    SurveyType,
    FileName,
    FileFormat,
    FileSize,
    DatasetType,
    FileDateLastModified
  )

# write metadata about the GPS datasets to a file for later used
dir.create(
  file.path(Sys.getenv("DATA_OUT_FOLDER"), "DHS"),
  showWarnings = FALSE,
  recursive = TRUE
)
write.csv(
  gps_datasets,
  file.path(
    Sys.getenv("DATA_OUT_FOLDER"),
    "DHS",
    "gps_datasets_metadata.csv"
  ),
  row.names = FALSE
)

# Generate a country overview table for the README

country_overview <- gps_datasets |>
  mutate(
    SurveyYearLabel = if_else(
      is.na(SurveyYearLabel) | SurveyYearLabel == "",
      SurveyYear,
      SurveyYearLabel
    )
  ) |>
  group_by(CountryName, DHS_CountryCode) |>
  summarise(
    survey_types = paste(sort(unique(SurveyType)), collapse = ", "),
    available_years = paste(sort(unique(SurveyYearLabel)), collapse = ", "),
    n_surveys = n_distinct(SurveyId),
    .groups = "drop"
  ) |>
  arrange(CountryName)

lines <- c(
  "| Country | Code | Survey types | Available years | Surveys |",
  "| --- | --- | --- | --- | ---: |"
)

for (i in seq_len(nrow(country_overview))) {
  row <- country_overview[i, ]
  lines <- c(
    lines,
    paste0(
      "| ",
      row$CountryName,
      " | ",
      row$DHS_CountryCode,
      " | ",
      row$survey_types,
      " | ",
      row$available_years,
      " | ",
      row$n_surveys,
      " |"
    )
  )
}

writeLines(lines, "./country_overview_table.md")

# Update README.md with the generated country overview table
readme_path <- "README.md"
readme_lines <- readLines(readme_path, warn = FALSE)
table_start <- "<!-- country_overview_table:start -->"
table_end <- "<!-- country_overview_table:end -->"
start_idx <- match(table_start, readme_lines)
end_idx <- match(table_end, readme_lines)

if (!is.na(start_idx) && !is.na(end_idx) && end_idx > start_idx) {
  generated_table <- readLines("./country_overview_table.md", warn = FALSE)
  readme_lines <- c(
    readme_lines[seq_len(start_idx)],
    generated_table,
    readme_lines[end_idx:length(readme_lines)]
  )
  writeLines(readme_lines, readme_path)
}

# Download GPS datasets with error handling and retry logic

failed_downloads <- list()

for (filename in gps_datasets$FileName) {
  # filename <- gps_datasets$FileName[1]
  if (
    file.exists(file.path(
      Sys.getenv("DATA_IN_FOLDER"),
      "rdhs_cache",
      "datasets",
      str_replace(filename, "ZIP$", "rds")
    ))
  ) {
    message("✓ Already downloaded: ", filename)
    next
  }
  tryCatch(
    {
      message("Downloading: ", filename)
      get_datasets(filename, overwrite = TRUE)
    },
    error = function(e) {
      warning("Failed to download: ", filename, " - ", e$message)
      failed_downloads <<- c(failed_downloads, filename)
    }
  )
}

# Print summary of failed downloads

writeLines(
  paste(
    "Failed to download the following GPS datasets:",
    failed_downloads
  ),
  con = file.path(
    Sys.getenv("DATA_IN_FOLDER"),
    'rdhs_cache',
    "failed_gps_downloads.txt"
  )
)
# check that we have the same number of downloaded GPS datasets as we have metadata entries (minus any failed downloads)
downloaded_files <- list.files(
  file.path(Sys.getenv("DATA_IN_FOLDER"), "rdhs_cache", "datasets"),
  pattern = "\\.rds$",
  full.names = TRUE
)

if (length(downloaded_files) != nrow(gps_datasets)) {
  warning(
    "Number of downloaded GPS datasets (",
    length(downloaded_files),
    ") does not match expected count (",
    nrow(gps_datasets) - length(failed_downloads),
    "). Check failed_gps_downloads.txt for details."
  )
} else {
  message("All GPS datasets downloaded successfully.")
}


# get gpd coordinates for all clusters in the downloaded GPS datasets

downloaded_gps_files <- list.files(
  file.path(Sys.getenv("DATA_IN_FOLDER"), "rdhs_cache", "datasets"),
  pattern = "\\.rds$",
  full.names = TRUE
)

# combine all the downloaded GPS datasets into a single data frame
gps_data <- do.call(
  bind_rows,
  lapply(downloaded_gps_files[1:10], function(file) {
    d <- readRDS(file)
    d$file_source <- str_split(basename(file), "\\.")[[1]][1]
    return(d)
  })
)

# Remove geometry column and prepare for database storage
gps_data_clean <- gps_data |>
  st_drop_geometry() |>
  select(
    file_source,
    DHS_CountryCode = DHSCC,
    ADM1NAME,
    SOURCE,
    LATNUM,
    LONGNUM,
    DATUM,
    DHSID,
    SurveyYear = DHSYEAR,
    DHSCLUST,
    CCFIPS,
    URBAN_RURA,
    DHSREGNA,
    DHSREGCO,
    ALT_GPS,
    ALT_DEM
  ) |>
  left_join(
    gps_datasets |>
      rowwise() |>
      mutate(file_source = str_split(FileName, "\\.")[[1]][1]) |>
      select(file_source, SurveyId, CountryName)
  )

missing_id <- gps_data_clean |>
  filter(is.na(DHSID)) |>
  distinct(file_source, DHS_CountryCode, ADM1NAME)

write.csv(
  missing_id,
  file.path(
    Sys.getenv("DATA_OUT_FOLDER"),
    "DHS",
    "gps_missing_dhs_clusterid.csv"
  ),
  row.names = FALSE
)

# include in the readme that some clusters are missing DHSID and that this is a known issue with the DHS GPS datasets, and that we will try to fill in the missing IDs in a later step using the cluster coordinates and other available metadata]

# Save for next step (database initialization)
saveRDS(
  gps_data_clean |> filter(!is.na(DHSID)),
  file.path(Sys.getenv("DATA_IN_FOLDER"), "dhs_gps_cleaned.rds")
)
