source(here::here("scripts/R/setup.R"))
load_env()
db_path <- file.path(Sys.getenv("DATA_OUT_FOLDER"), "dhs_geolink_db")
dir.create(db_path, showWarnings = FALSE, recursive = TRUE)

print_data_paths(
  Reads = file.path(
    Sys.getenv("DATA_OUT_FOLDER"),
    "DHS",
    c("gps_datasets_metadata.csv", "dhs_gps_cleaned.rds")
  ),
  Writes = file.path(db_path, c("survey_metadata.parquet", "psu_metadata.parquet"))
)

# Insert survey metadata
survey_metada <- read.csv(
  file.path(
    Sys.getenv("DATA_OUT_FOLDER"),
    "DHS",
    "gps_datasets_metadata.csv"
  )
)

write_parquet(
  survey_metada,
  file.path(
    Sys.getenv("DATA_OUT_FOLDER"),
    "dhs_geolink_db",
    "survey_metadata.parquet"
  ),
)

# Insert cleaned GPS data
gps_data_clean <- readRDS(
  file.path(Sys.getenv("DATA_OUT_FOLDER"), "DHS", "dhs_gps_cleaned.rds")
)


write_parquet(
  gps_data_clean,
  file.path(
    Sys.getenv("DATA_OUT_FOLDER"),
    "dhs_geolink_db",
    "psu_metadata.parquet"
  )
)
