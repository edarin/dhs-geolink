#' Download a file from a URL, optionally verified by MD5
#'
#' Generic, resumable-friendly downloader used by the source-specific helpers
#' (e.g. [kg_download()]). Skips the download when `dest` already
#' exists (and, if `md5` is given, its checksum matches). The file is written
#' to `<dest>.part` and only renamed into place once complete and verified, so
#' an interrupted download never leaves a truncated file that looks finished.
#'
#' @param url URL to download.
#' @param dest Local destination path (its directory is created if missing).
#' @param md5 Expected MD5 checksum, or `NULL` to skip verification.
#' @param overwrite Re-download even if a (valid) copy is already on disk.
#' @param timeout Download timeout in seconds (R's default of 60 s is too
#'   short for large archives).
#' @return `dest`, invisibly.
#' @examples
#' \dontrun{
#' url_download("https://example.org/data.zip", "in/data.zip")
#' }
url_download <- function(
  url,
  dest,
  md5 = NULL,
  overwrite = FALSE,
  timeout = 3600
) {
  dir.create(dirname(dest), showWarnings = FALSE, recursive = TRUE)

  if (file.exists(dest) && !overwrite) {
    if (is.null(md5)) {
      message(sprintf("%s already on disk - skipping.", basename(dest)))
      return(invisible(dest))
    }
    if (unname(tools::md5sum(dest)) == md5) {
      message(sprintf("%s already on disk (MD5 OK) - skipping.", basename(dest)))
      return(invisible(dest))
    }
    message(sprintf(
      "%s on disk but MD5 mismatch - re-downloading.",
      basename(dest)
    ))
  }

  tmp <- paste0(dest, ".part")
  on.exit(unlink(tmp), add = TRUE)
  old <- options(timeout = max(timeout, getOption("timeout")))
  on.exit(options(old), add = TRUE)

  message(sprintf("Downloading %s ...", url))
  utils::download.file(url, tmp, mode = "wb", quiet = TRUE)

  if (!is.null(md5)) {
    got_md5 <- unname(tools::md5sum(tmp))
    if (got_md5 != md5) {
      stop(sprintf(
        "MD5 mismatch for %s: expected %s, got %s.",
        basename(dest),
        md5,
        got_md5
      ))
    }
  }
  file.rename(tmp, dest)
  message(sprintf(
    "Downloaded%s %s.",
    if (is.null(md5)) "" else " and verified",
    dest
  ))
  invisible(dest)
}

#' List the files attached to a figshare article
#'
#' Queries the public figshare API (no authentication needed for public
#' articles) for the files of one article, latest version.
#'
#' @param article_id Numeric figshare article id, i.e. the trailing number of
#'   the DOI `10.6084/m9.figshare.<article_id>`.
#' @return A data frame with one row per file: `id`, `name`, `size` (bytes),
#'   `download_url`, `md5` (as supplied by figshare).
#' @examples
#' \dontrun{
#' figshare_files(21789074) # Beck et al. (2023) Koppen-Geiger maps
#' }
figshare_files <- function(article_id) {
  url <- sprintf(
    "https://api.figshare.com/v2/articles/%s/files?page_size=1000",
    article_id
  )
  files <- jsonlite::fromJSON(url)
  if (length(files) == 0 || nrow(files) == 0) {
    stop(sprintf("figshare article %s has no files.", article_id))
  }
  data.frame(
    id = files$id,
    name = files$name,
    size = files$size,
    download_url = files$download_url,
    md5 = files$supplied_md5,
    stringsAsFactors = FALSE
  )
}
