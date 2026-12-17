source(here::here("scripts/R/setup.R"))
# TODO: split this script into multiple smaller scripts for better readability and maintainability, e.g. one for downloading metadata, one for downloading datasets, one for processing GPS data, etc.
## Set up your DHS credentials
load_env()

download <- T

# Set up processing log (used whether or not we download)
dir.create(
  file.path(Sys.getenv("DATA_OUT_FOLDER"), "DHS"),
  showWarnings = FALSE,
  recursive = TRUE
)
dhs_log_path <- file.path(
  Sys.getenv("DATA_OUT_FOLDER"),
  "DHS",
  "dhs_processing_log.txt"
)

print_data_paths(
  Downloads = c(
    "DHS GPS datasets" = file.path(Sys.getenv("DATA_IN_FOLDER"), "rdhs_cache", "datasets"),
    "country borders" = file.path(Sys.getenv("DATA_IN_FOLDER"), "world_shapefile")
  ),
  Writes = c(
    "cleaned clusters, survey inventory, dropped clusters" =
      file.path(Sys.getenv("DATA_OUT_FOLDER"), "DHS"),
    "country overview table" = here::here("README.md")
  ),
  Log = dhs_log_path
)

writeLines(
  paste("DHS processing log —", format(Sys.time(), "%Y-%m-%d %H:%M:%S")),
  dhs_log_path
)

log_msg <- function(..., type = "INFO") {
  txt <- paste0("[", type, "] ", paste0(...))
  message(txt)
  write(c("", "", txt), dhs_log_path, append = TRUE)
}

if (download) {
  # Configure rdhs package with DHS credentials and cache path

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
    filter(SurveyType != 'SPA') |>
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
  write.csv(
    gps_datasets,
    file.path(
      Sys.getenv("DATA_OUT_FOLDER"),
      "DHS",
      "gps_datasets_metadata.csv"
    ),
    row.names = FALSE
  )
} else {
  gps_datasets <- read_csv(file.path(
    Sys.getenv("DATA_OUT_FOLDER"),
    "DHS",
    "gps_datasets_metadata.csv"
  ))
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
      str_replace(filename, "(?i)zip$", "rds")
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
      log_msg(
        paste0("Failed to download: ", filename, " - ", e$message),
        type = "ERROR"
      )
      failed_downloads <<- c(failed_downloads, filename)
    }
  )
}


# check that we have the same number of downloaded GPS datasets as we have metadata entries (minus any failed downloads)
downloaded_files <- list.files(
  file.path(Sys.getenv("DATA_IN_FOLDER"), "rdhs_cache", "datasets"),
  pattern = "\\.rds$",
  full.names = TRUE
)

if (length(downloaded_files) < nrow(gps_datasets)) {
  log_msg(
    paste0(
      "Number of downloaded GPS datasets (",
      length(downloaded_files),
      ") does not match expected count (",
      nrow(gps_datasets) - length(failed_downloads),
      "). Check failed_gps_downloads.txt for details."
    ),
    type = "ERROR"
  )
} else {
  log_msg("All GPS datasets downloaded successfully.")
}


# get gpd coordinates for all clusters in the downloaded GPS datasets

downloaded_gps_files <- list.files(
  file.path(Sys.getenv("DATA_IN_FOLDER"), "rdhs_cache", "datasets"),
  pattern = "\\.rds$",
  full.names = TRUE
)

gps_datasets <- read.csv(
  file.path(
    Sys.getenv("DATA_OUT_FOLDER"),
    "DHS",
    "gps_datasets_metadata.csv"
  )
)

downloaded_gps_files <- downloaded_gps_files[
  basename(downloaded_gps_files) %in%
    paste0(gps_datasets$FileName |> str_replace("ZIP$|zip$", "rds"))
]


# combine all the downloaded GPS datasets into a single data frame
gps_data <- do.call(
  bind_rows,
  lapply(downloaded_gps_files, function(file) {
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
    DHSID,
    DHSCC,
    SOURCE,
    LATNUM,
    LONGNUM,
    DATUM,
    DHSYEAR,
    DHSCLUST,
    CCFIPS,
    URBAN_RURA,
    ADM1FIPS,
    ADM1FIPSNA,
    ADM1SALBNA,
    ADM1SALBCO,
    ADM1DHS,
    ALT_GPS,
    ALT_DEM
  ) |>
  left_join(
    gps_datasets |>
      rowwise() |>
      mutate(file_source = str_split(FileName, "\\.")[[1]][1]) |>
      select(file_source, SurveyId, CountryName)
  ) |>
  # Country code from the DHSID prefix rather than DHSCC: in IAGE71FL the
  # Rajasthan clusters (DHSCLUST 290001-291736) carry DHSCC = "IN" (the FIPS
  # code) instead of "IA". DHSCC is kept only for rows without a DHSID.
  mutate(
    DHS_CountryCode = coalesce(substr(DHSID, 1, 2), DHSCC),
    .after = DHSID
  ) |>
  select(-DHSCC)

missing_gps_data <- gps_data_clean |>
  filter(
    is.na(DHSID) |
      is.na(LATNUM) |
      is.na(LONGNUM) |
      is.na(SurveyId) |
      LATNUM == 0 |
      LONGNUM == 0
  ) |>
  distinct(file_source, DHS_CountryCode, ADM1FIPSNA)

write.csv(
  missing_gps_data,
  file.path(
    Sys.getenv("DATA_OUT_FOLDER"),
    "DHS",
    "gps_missing_cluster.csv"
  ),
  row.names = FALSE
)

# Generate a missing ID/coords overview table for the README
missing_gps_overview <- gps_data_clean |>
  filter(
    is.na(DHSID) |
      is.na(LATNUM) |
      is.na(LONGNUM) |
      is.na(SurveyId) |
      LATNUM == 0 |
      LONGNUM == 0
  ) |>
  distinct(file_source, CountryName, ADM1FIPSNA) |>
  left_join(
    gps_datasets |>
      rowwise() |>
      mutate(file_source = str_split(FileName, "\\.")[[1]][1]) |>
      select(file_source, CountryName, SurveyId, SurveyType, SurveyYearLabel),
    by = c("file_source", "CountryName")
  ) |>
  mutate(
    SurveyYearLabel = if_else(
      is.na(SurveyYearLabel) | SurveyYearLabel == "",
      SurveyId,
      SurveyYearLabel
    )
  ) |>
  group_by(CountryName, SurveyId, SurveyType, SurveyYearLabel) |>
  summarise(
    missing_admin1 = paste(sort(unique(ADM1FIPSNA)), collapse = ", "),
    n_missing = n(),
    .groups = "drop"
  ) |>
  arrange(CountryName, SurveyId)

missing_gps_lines <- c(
  "| Country | Survey ID | Survey type | Year | Missing admin 1 areas | Missing IDs/GPS |",
  "| --- | --- | --- | --- | --- | ---: |"
)

for (i in seq_len(nrow(missing_gps_overview))) {
  row <- missing_gps_overview[i, ]
  missing_gps_lines <- c(
    missing_gps_lines,
    paste0(
      "| ",
      row$CountryName,
      " | ",
      row$SurveyId,
      " | ",
      row$SurveyType,
      " | ",
      row$SurveyYearLabel,
      " | ",
      row$missing_admin1,
      " | ",
      row$n_missing,
      " |"
    )
  )
}

log_msg(
  "Missing overview table generated with information on missing GPS/ID data for each survey",
  type = "INFO"
)
write(missing_gps_lines, dhs_log_path, append = TRUE)


# Validate: GPS points fall within their expected country (+10 km buffer for DHS displacement)
gps_data_clean <- gps_data_clean |>
  filter(
    !is.na(DHSID) &
      !is.na(LATNUM) &
      !is.na(LONGNUM) &
      !is.na(SurveyId) &
      LATNUM != 0 &
      LONGNUM != 0
  )


gps_data_clean <- gps_data_clean |>
  mutate(
    CCFIPS = ifelse(is.na(CCFIPS) & file_source == 'SNGE4BFL', 'SN', CCFIPS),
    CCFIPS = ifelse(CCFIPS == 'NG' & CountryName == 'Nigeria', 'NI', CCFIPS), # fix wrong CCFIPS code for Nigeria in SNGE4BFL dataset
    CCFIPS = ifelse(CountryName == 'Lesotho', 'LT', CCFIPS), # fix wrong CCFIPS code for Lesotho in multiple datasets
    CCFIPS = ifelse(file_source == 'GMGE81FL', 'GA', CCFIPS), # fix wrong CCFIPS code for Gambia in GMGE81FL dataset
    CCFIPS = ifelse(file_source == 'LBGE7AFL', 'LI', CCFIPS), # fix wrong CCFIPS code for Liberia in LBGE7AFL dataset
    CCFIPS = ifelse(file_source == 'PHGE71FL', 'RP', CCFIPS), # fix null CCFIPS code for Philippines in PHGE71FL dataset
    CCFIPS = ifelse(file_source == 'TGGE71FL', 'TO', CCFIPS), # fix null CCFIPS code for Togo in TGGE71FL dataset
    CCFIPS = ifelse(file_source == 'ZMGE71FL', 'ZA', CCFIPS), # fix wrong CCFIPS code for Zambia in ZMGE71FL dataset
    CCFIPS = ifelse(file_source == 'ZWGE72FL', 'ZI', CCFIPS), # fix wrong CCFIPS code for Zimbabwe in ZMGE72FL dataset
  )


# Flag points with missing CCFIPS code and save to a separate file for review, as they will be skipped in the country bounds check
missing_fips <- gps_data_clean |> filter(is.na(CCFIPS))

log_msg(
  nrow(missing_fips),
  " GPS points have missing CCFIPS code and will be skipped in country bounds check",
  type = "WARNING"
)
if (nrow(missing_fips) > 0) {
  write.csv(
    missing_fips |>
      st_drop_geometry() |>
      select(DHS_CountryCode, CountryName, ID, SurveyYear, LATNUM, LONGNUM) |>
      distinct(),
    file.path(Sys.getenv("DATA_OUT_FOLDER"), "DHS", "gps_missing_fips.csv"),
    row.names = FALSE
  )
}

gps_data_clean <- gps_data_clean |> filter(!is.na(CCFIPS))

# check if CountryName is filled
missing_country_name <- gps_data_clean |>
  filter(is.na(CountryName)) |>
  st_drop_geometry() |>
  distinct(file_source, DHS_CountryCode, CCFIPS, DHSID)
log_msg(
  paste(
    nrow(missing_country_name),
    "GPS points have missing CountryName and will need to be reviewed manually"
  ),
  type = "WARNING"
)

if (nrow(missing_country_name) > 0) {
  write.csv(
    missing_country_name,
    file.path(
      Sys.getenv("DATA_OUT_FOLDER"),
      "DHS",
      "gps_missing_country_name.csv"
    ),
    row.names = FALSE
  )
}

gps_data_clean <- gps_data_clean |> filter(!is.na(CountryName))

# check for duplicates
duplicates <- gps_data_clean |>
  group_by(DHS_CountryCode, CountryName, file_source, DHSID) |>
  filter(n() > 1) |>
  ungroup()

log_msg(
  paste(
    nrow(duplicates),
    " GPS points have duplicate DHSID within the same country and file source and will need to be reviewed manually"
  ),
  type = "WARNING"
)

if (nrow(duplicates) > 0) {
  write.csv(
    duplicates |>
      select(
        DHS_CountryCode,
        CountryName,
        DHSID,
        file_source
      ),
    file.path(Sys.getenv("DATA_OUT_FOLDER"), "DHS", "gps_duplicates.csv"),
    row.names = FALSE
  )
}

gps_data_clean <- gps_data_clean[
  !duplicated(
    gps_data_clean %>% select(DHS_CountryCode, CountryName, file_source, DHSID)
  ),
]

# Check if GPS inside country

# Load world shapefile for country bounds check
gps_pts <- gps_data_clean |>
  st_as_sf(coords = c("LONGNUM", "LATNUM"), crs = 4326, remove = FALSE)

world <- world(
  resolution = 1,
  path = file.path(Sys.getenv("DATA_IN_FOLDER"), "world_shapefile")
)
world <- st_as_sf(world)

dhs_countries_fips <- unique(gps_pts$CCFIPS)
world_code <- ne_countries(returnclass = "sf") |>
  st_drop_geometry() |>
  select(CCFIPS = fips_10, GID_0 = iso_a3) |>
  bind_rows(
    tibble(
      CCFIPS = c("CN"),
      GID_0 = c("COM")
    )
  ) |>
  filter(CCFIPS %in% dhs_countries_fips)

world <- world |>
  right_join(world_code)

check_in_country <- function(dhs_code, pts_subset) {
  poly <- world |> filter(CCFIPS == dhs_code)
  if (nrow(poly) == 0) {
    return(mutate(pts_subset, in_country = NA))
  }
  poly_buf <- poly |>
    st_transform(3857) |>
    st_buffer(50000) |> # 50 km buffer
    st_transform(4326)

  mutate(pts_subset, in_country = lengths(st_within(geometry, poly_buf)) > 0)
}

gps_flagged <- gps_pts |>
  group_by(CCFIPS) |>
  group_modify(~ check_in_country(.y$CCFIPS, .x)) |>
  ungroup()

gps_flagged <- st_as_sf(gps_flagged) |>
  mutate(
    in_country = case_when(
      in_country == F & CCFIPS == 'IN' ~ T, # ovveride for India which includes Lakshadweep islands  and Maldives which are not part of the country shapefile but are valid DHS clusters
      in_country == F & file_source == 'MAGE43FL' ~ T, # ovveride for Marocco which includes Western Sahara which is not part of the country shapefile but are valid DHS clusters
      TRUE ~ in_country
    )
  )

##
# library(tmap)
# tmap_mode('view')
# tm_shape(gps_flagged |> filter(in_country == F)) +
#   tm_dots()
###
n_bad <- sum(!gps_flagged$in_country, na.rm = TRUE)
n_unknown <- sum(is.na(gps_flagged$in_country))


log_msg(
  paste(
    n_bad,
    " GPS points fall outside their expected country (+10 km buffer)"
  ),
  type = "WARNING"
)
if (n_bad > 0) {
  gps_flagged |>
    filter(!in_country) |>
    st_write(
      file.path(Sys.getenv("DATA_OUT_FOLDER"), "DHS", "gps_out_of_bounds.gpkg"),
      driver = "GPKG",
      append = FALSE
    )
}


log_msg(
  paste(n_unknown, " GPS points could not be matched to a country shapefile"),
  type = "WARNING"
)
if (n_unknown > 0) {
  gps_flagged |>
    filter(is.na(in_country)) |>
    st_write(
      file.path(
        Sys.getenv("DATA_OUT_FOLDER"),
        "DHS",
        "gps_unmatched_fips.gpkg"
      ),
      driver = "GPKG",
      append = FALSE
    )
}

log_msg(
  paste(
    "Country bounds check: ",
    sum(gps_flagged$in_country, na.rm = TRUE),
    " OK | ",
    n_bad,
    " out of bounds | ",
    n_unknown,
    " unmatched"
  )
)


# Save for next step (database initialization)
gps_clean_final <- gps_flagged |>
  filter(in_country) |>
  st_drop_geometry() |>
  select(-in_country) |>
  st_drop_geometry()

saveRDS(
  gps_clean_final,
  file.path(Sys.getenv("DATA_OUT_FOLDER"), "DHS", "dhs_gps_cleaned.rds")
)

# Generate a country overview table for the README
# Cluster counts come from the final cleaned cluster set (gps_clean_final),
# not from gps_datasets - a survey can list clusters that get dropped during
# cleaning (missing DHSID, duplicates, outside country bounds), so counting
# from gps_datasets would overstate what actually ends up in psu_metadata.

n_clusters_by_country <- gps_clean_final |>
  group_by(CountryName) |>
  summarise(n_clusters = n(), .groups = "drop")

country_overview <- gps_datasets |>
  mutate(
    SurveyYearLabel = ifelse(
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
  left_join(n_clusters_by_country, by = "CountryName") |>
  mutate(n_clusters = coalesce(n_clusters, 0L)) |>
  arrange(CountryName)

lines <- c(
  "| Country | Code | Survey types | Available years | Surveys | Clusters |",
  "| --- | --- | --- | --- | ---: | ---: |"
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
      " | ",
      format(row$n_clusters, big.mark = ",", scientific = FALSE),
      " |"
    )
  )
}

writeLines(lines, "./country_overview_table.md")

log_msg(
  "Country overview table generated with information on available GPS datasets for each country",
  type = "INFO"
)
write(lines, dhs_log_path, append = TRUE)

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
