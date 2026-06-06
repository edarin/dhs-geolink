# LGHAP Data Download Script
# Downloads LGHAP monthly archives and extracts them into month-specific folders.

source("R/setup.R")
source("R/lghap_download.R")

load_env()


download <- F


if (download) {
  lghap_metadata <- discover_lghap_records()

  lghap_download <- lghap_metadata |>
    filter(tempres == 'daily' & global == TRUE)

  download_result <- lapply(
    seq_len(nrow(lghap_download)),
    function(i) {
      rec <- lghap_download[i, ]
      message(sprintf(
        "Processing record %d/%d: %s",
        i,
        nrow(lghap_download),
        rec$title
      ))
      download_lghap_files(
        base_url = rec$url,
        type = rec$type,
        year = rec$year
      )
    }
  )
  zip_files <- unlist(lapply(download_result, `[[`, "downloaded"))
} else {
  message("Skipping download. Set download=TRUE to enable.")
  zip_files <- list.files(
    file.path(Sys.getenv("DATA_IN_FOLDER"), "LGHAP"),
    pattern = "^LGHAP\\.Global_(AOD|PM25)\\.D001\\.M[0-9]{6}\\.zip$",
    full.names = TRUE
  )
}

message(paste("Files to extract:", length(zip_files)))
plan(multisession, workers = 4)
extract_result <- future_lapply(
  zip_files,
  extract_zip_files,
  exdir = file.path(Sys.getenv("DATA_IN_FOLDER"), "LGHAP", "extracted"),
  overwrite = FALSE
)
message("Extraction completed.")
