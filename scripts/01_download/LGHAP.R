# LGHAP Data Download Script
# Downloads LGHAP monthly archives and extracts them into month-specific folders.

source("R/setup.R")
source("R/lghap_download.R")

load_env()


download <- T


lghap_metadata <- discover_lghap_records()

lghap_download <- lghap_metadata |>
  filter(tempres == 'daily' & global == TRUE)


if (download) {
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
} else {
  message("Skipping download. Set download=TRUE to enable.")
  download_result <- list(
    downloaded = character(0),
    skipped = character(0),
    failed = character(0),
    download_dir = get_data_in_folder()
  )
  download_result$downloaded <- list.files(
    file.path(Sys.getenv("DATA_IN_FOLDER"), "LGHAP"),
    pattern = "^LGHAP\\.Global_*\\.D001\\.M[0-9]{6}\\.zip$",
    full.names = TRUE
  )
}

print(paste("Downloaded files:", length(download_result$downloaded)))

extract_result <- extract_lghap_files(
  zip_files = download_result$downloaded,
  overwrite = F
)

message(
  "\nDownload process completed. Files stored in: ",
  download_result$download_dir
)
message("Extraction completed. Files stored in: ", extract_result$extract_dir)
