#' Zenodo records of the dhs-geolink data
#'
#' The data are published on Zenodo as one record per variable, plus the
#' cluster index. Variable records hold one parquet file per DHS country
#' (`<VAR>_<CC>.parquet`).
#'
#' @return A data frame with one row per record: `record` (the name to pass
#'   to [dhs_geolink_download()]), `table` (the view name in
#'   [connect_dhs_geolink_db()]), `description`, and `zenodo_id`, the Zenodo
#'   concept record id. The concept id always resolves to the latest version.
#' @examples
#' dhs_geolink_records()
#' @export
dhs_geolink_records <- function() {
  path <- system.file("extdata", "zenodo_records.csv", package = "dhsgeolink")
  utils::read.csv(path, colClasses = "character", na.strings = "")
}

#' Download the dhs-geolink data from Zenodo
#'
#' Downloads the latest version of one or more Zenodo records into `dest`,
#' one sub-folder per record, which is the layout
#' [connect_dhs_geolink_db()] reads. Each file's MD5 checksum is verified.
#' Files already present with the right size are skipped, so an interrupted
#' download can be resumed by running the same call again.
#'
#' The full data set is large (about 135 GB), so use `countries` to fetch
#' only the countries you need. Always
#' include `"psu_index"`: it is needed to join DHS recode data.
#'
#' @param records Record names, see [dhs_geolink_records()]. E.g.
#'   `c("psu_index", "era5_t2m")`.
#' @param dest Folder to download into. Defaults to [dhs_geolink_dir()].
#' @param countries Optional DHS country codes (e.g. `c("KE", "NG")`). Only
#'   those countries' files are downloaded from per-country records; files
#'   that are not per country (`psu_index.parquet`, ...) are always
#'   downloaded.
#' @param overwrite Download again files that are already present.
#' @param sandbox Use sandbox.zenodo.org (for testing the upload) instead of
#'   zenodo.org.
#' @param timeout Maximum time per file, in seconds.
#' @return Invisibly, a data frame of the files: `record`, `file`, `path`,
#'   `size` (bytes), `status` (`"downloaded"` or `"present"`).
#' @examples
#' \dontrun{
#' dhs_geolink_download(
#'   c("psu_index", "era5_t2m"),
#'   dest = "~/data/dhs-geolink",
#'   countries = c("KE", "UG")
#' )
#' con <- connect_dhs_geolink_db("~/data/dhs-geolink")
#' }
#' @export
dhs_geolink_download <- function(
  records,
  dest = dhs_geolink_dir(),
  countries = NULL,
  overwrite = FALSE,
  sandbox = FALSE,
  timeout = 3600
) {
  known <- dhs_geolink_records()
  unknown <- setdiff(records, known$record)
  if (length(unknown) > 0) {
    stop(
      "Unknown record(s): ", paste(unknown, collapse = ", "),
      ". See dhs_geolink_records().",
      call. = FALSE
    )
  }
  id_col <- if (sandbox) "sandbox_id" else "zenodo_id"
  ids <- stats::setNames(known[[id_col]], known$record)[records]
  if (anyNA(ids)) {
    stop(
      "No Zenodo id yet for: ", paste(records[is.na(ids)], collapse = ", "),
      ". The records are not published yet.",
      call. = FALSE
    )
  }
  if (!is.null(countries)) countries <- toupper(countries)
  host <- if (sandbox) "https://sandbox.zenodo.org" else "https://zenodo.org"

  out <- list()
  for (record in records) {
    latest <- zenodo_get_json(sprintf("%s/api/records/%s/versions/latest", host, ids[[record]]))
    files <- zenodo_record_files(host, latest$id)
    files <- select_country_files(files, countries)
    record_dir <- file.path(dest, record)
    dir.create(record_dir, showWarnings = FALSE, recursive = TRUE)
    message(sprintf(
      "%s (version %s): %d file(s), %.2f GB",
      record,
      if (is.null(latest$metadata$version)) "?" else latest$metadata$version,
      nrow(files),
      sum(files$size) / 1e9
    ))
    for (i in seq_len(nrow(files))) {
      out[[length(out) + 1]] <- download_one(
        files[i, ], record, record_dir, overwrite, timeout
      )
    }
  }
  out <- do.call(rbind, out)
  invisible(out)
}

# GET a Zenodo API URL and parse the JSON body.
zenodo_get_json <- function(url) {
  httr2::request(url) |>
    httr2::req_user_agent("dhsgeolink R package") |>
    httr2::req_retry(max_tries = 3) |>
    httr2::req_perform() |>
    httr2::resp_body_json()
}

# Files of one record version: data frame with key, size, md5, url.
zenodo_record_files <- function(host, id) {
  body <- zenodo_get_json(sprintf("%s/api/records/%s/files", host, id))
  entries <- body$entries
  data.frame(
    key = vapply(entries, function(e) e$key, ""),
    size = vapply(entries, function(e) as.numeric(e$size), 0),
    md5 = vapply(entries, function(e) sub("^md5:", "", e$checksum), ""),
    url = vapply(
      entries,
      function(e) {
        if (!is.null(e$links$content)) {
          e$links$content
        } else {
          sprintf("%s/api/records/%s/files/%s/content", host, id, e$key)
        }
      },
      ""
    ),
    stringsAsFactors = FALSE
  )
}

# Keep files of the given countries (`<NAME>_<CC>.parquet`) and every file
# that isn't per country. countries = NULL keeps everything.
select_country_files <- function(files, countries) {
  if (is.null(countries)) {
    return(files)
  }
  per_country <- grepl("_[A-Z]{2}\\.parquet$", files$key)
  cc <- sub("^.*_([A-Z]{2})\\.parquet$", "\\1", files$key)
  files[!per_country | cc %in% countries, , drop = FALSE]
}

# Download one file to record_dir, via a .part file, and verify its MD5.
download_one <- function(file, record, record_dir, overwrite, timeout) {
  path <- file.path(record_dir, file$key)
  row <- data.frame(record = record, file = file$key, path = path, size = file$size)
  if (!overwrite && file.exists(path) && file.size(path) == file$size) {
    message("  present: ", file$key)
    row$status <- "present"
    return(row)
  }
  part <- paste0(path, ".part")
  on.exit(unlink(part), add = TRUE)
  message(sprintf("  downloading %s (%.0f MB)", file$key, file$size / 1e6))
  fetch_file(file$url, part, timeout)
  md5 <- unname(tools::md5sum(part))
  if (!identical(md5, file$md5)) {
    stop(
      file$key, ": checksum mismatch after download (", md5, " vs ", file$md5,
      "). Run the same call again to retry.",
      call. = FALSE
    )
  }
  file.rename(part, path)
  row$status <- "downloaded"
  row
}

# Stream a URL to a file on disk.
fetch_file <- function(url, path, timeout) {
  httr2::request(url) |>
    httr2::req_user_agent("dhsgeolink R package") |>
    httr2::req_retry(max_tries = 3) |>
    httr2::req_timeout(timeout) |>
    httr2::req_perform(path = path)
  invisible(path)
}
