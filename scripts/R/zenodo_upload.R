#' Upload the Zenodo export (scripts/04_export/zenodo_export.R) as draft records
#'
#' One Zenodo deposition per export folder (record). Drafts only: nothing is
#' ever published from here - review each draft in the Zenodo web page and
#' press Publish there. Uses the legacy deposit API + bucket API
#' (https://developers.zenodo.org/).
#'
#' Environment:
#'   ZENODO_SANDBOX        "true" (default) -> sandbox.zenodo.org, test DOIs.
#'                         "false" -> zenodo.org.
#'   ZENODO_SANDBOX_TOKEN  personal token for sandbox.zenodo.org
#'   ZENODO_TOKEN          personal token for zenodo.org
#'   Tokens need the deposit:write scope (deposit:actions too, only to create
#'   new versions of already published records).
#'   The metadata JSON's communities are used on both sites: create the same
#'   community slug on sandbox.zenodo.org before testing there.
#'   ZENODO_MAX_RECORD_GB  per-record size cap to enforce (default 50, Zenodo's
#'                         default quota; raise only if Zenodo granted more).
#'
#' Re-runnable: deposition ids are kept in <export_base>/zenodo_<host>.json.
#' Files already in the draft with the same MD5 are skipped, changed ones are
#' replaced, and draft files with no local counterpart are removed, so the
#' draft mirrors the export folder. A record that is already published gets a
#' new-version draft, but only if its files changed.

zenodo_host <- function(sandbox) if (sandbox) "sandbox.zenodo.org" else "zenodo.org"

zenodo_token <- function(sandbox) {
  var <- if (sandbox) "ZENODO_SANDBOX_TOKEN" else "ZENODO_TOKEN"
  token <- Sys.getenv(var)
  if (!nzchar(token)) stop("Set ", var, " in .env (token from ", zenodo_host(sandbox), " > Applications)")
  token
}

#' JSON API call. `path` is relative to /api, or a full URL from `links`.
zenodo_req <- function(ctx, path, method = "GET", body = NULL) {
  url <- if (startsWith(path, "http")) path else paste0("https://", ctx$host, "/api", path)
  req <- httr2::request(url) |>
    httr2::req_method(method) |>
    httr2::req_auth_bearer_token(ctx$token) |>
    httr2::req_user_agent("dhsgeolink-zenodo-upload") |>
    httr2::req_retry(
      max_tries = 5,
      is_transient = function(resp) httr2::resp_status(resp) %in% c(429, 500, 502, 503, 504)
    ) |>
    httr2::req_error(body = function(resp) {
      tryCatch(httr2::resp_body_string(resp), error = function(e) "")
    })
  if (!is.null(body)) {
    req <- httr2::req_body_json(req, body, auto_unbox = TRUE, null = "null")
  }
  resp <- httr2::req_perform(req)
  if (length(resp$body) == 0) {
    return(invisible(NULL))
  }
  httr2::resp_body_json(resp)
}

#' HTTP status of a GET, without raising on 4xx (used for existence checks).
zenodo_status <- function(ctx, path) {
  url <- paste0("https://", ctx$host, "/api", path)
  resp <- httr2::request(url) |>
    httr2::req_auth_bearer_token(ctx$token) |>
    httr2::req_user_agent("dhsgeolink-zenodo-upload") |>
    httr2::req_error(is_error = function(resp) FALSE) |>
    httr2::req_perform()
  httr2::resp_status(resp)
}

#' Is a deposition id from the state file gone (draft discarded or record
#' deleted in the web UI)? The legacy deposit API keeps returning deleted
#' records, so a published one is checked against /api/records/<id> too.
zenodo_deposition_gone <- function(ctx, id) {
  st <- zenodo_status(ctx, sprintf("/deposit/depositions/%s", id))
  if (st %in% c(404, 410)) return(TRUE)
  if (st >= 400) stop("deposition ", id, ": HTTP ", st)
  dep <- zenodo_req(ctx, sprintf("/deposit/depositions/%s", id))
  isTRUE(dep$submitted) && zenodo_status(ctx, sprintf("/records/%s", id)) %in% c(404, 410)
}

#' Stream one file into a deposition bucket (PUT, no full read into memory).
zenodo_put_file <- function(ctx, bucket_url, path) {
  con <- file(path, "rb")
  on.exit(close(con))
  h <- curl::new_handle()
  curl::handle_setopt(
    h,
    upload = TRUE,
    infilesize_large = file.size(path),
    readfunction = function(n) readBin(con, raw(), n),
    useragent = "dhsgeolink-zenodo-upload",
    connecttimeout = 60
  )
  curl::handle_setheaders(
    h,
    Authorization = paste("Bearer", ctx$token),
    `Content-Type` = "application/octet-stream"
  )
  url <- paste0(bucket_url, "/", utils::URLencode(basename(path), reserved = TRUE))
  res <- curl::curl_fetch_memory(url, handle = h)
  if (res$status_code >= 300) {
    stop(sprintf("upload of %s failed (HTTP %d): %s", basename(path), res$status_code, rawToChar(res$content)))
  }
  jsonlite::fromJSON(rawToChar(res$content))
}

#' MD5 of local files, cached by path + size + mtime (the export is ~135 GB).
local_md5 <- function(paths, cache_path) {
  cache <- if (file.exists(cache_path)) {
    utils::read.csv(cache_path, colClasses = "character")
  } else {
    data.frame(path = character(), size = character(), mtime = character(), md5 = character())
  }
  info <- file.info(paths)
  key_size <- sprintf("%.0f", info$size)
  key_mtime <- sprintf("%.3f", as.numeric(info$mtime))
  out <- character(length(paths))
  for (i in seq_along(paths)) {
    hit <- cache$path == paths[i] & cache$size == key_size[i] & cache$mtime == key_mtime[i]
    if (any(hit)) {
      out[i] <- cache$md5[which(hit)[1]]
    } else {
      out[i] <- unname(tools::md5sum(paths[i]))
      cache <- rbind(
        cache[cache$path != paths[i], ],
        data.frame(path = paths[i], size = key_size[i], mtime = key_mtime[i], md5 = out[i])
      )
    }
  }
  utils::write.csv(cache, cache_path, row.names = FALSE)
  out
}

#' Metadata for one record: common fields + the record's title/description.
zenodo_metadata <- function(meta, record) {
  rec <- meta$records[[record]]
  if (is.null(rec)) stop("no entry for '", record, "' in the metadata JSON")
  m <- meta$common
  m$title <- rec$title
  m$description <- if (isFALSE(rec$footer)) rec$description else paste0(rec$description, meta$description_footer)
  if (!is.null(rec$keywords)) m$keywords <- c(m$keywords, rec$keywords)
  if (!is.null(rec$related_identifiers)) {
    m$related_identifiers <- c(m$related_identifiers, rec$related_identifiers)
  }
  m$publication_date <- format(Sys.Date())
  if (any(grepl("TODO", unlist(m$creators)))) {
    stop("fill in creators in the metadata JSON (still has TODO)")
  }
  m
}

#' @param export_base Export root (one sub-folder per record).
#' @param expected Named list: record -> file names the export should hold.
#' @param metadata_path JSON with `common`, `description_footer`, `records`.
#' @param check_cols function(path) -> column names (coordinate check).
#' @param forbidden_cols Column names that must not be uploaded.
#' @param partial TRUE if the export was limited to some countries.
#' @param dry_run Only read from Zenodo and print what would change.
zenodo_upload_records <- function(
  export_base,
  expected,
  metadata_path,
  check_cols,
  forbidden_cols,
  partial = FALSE,
  dry_run = FALSE
) {
  sandbox <- !identical(tolower(Sys.getenv("ZENODO_SANDBOX", "true")), "false")
  if (partial && !sandbox) {
    stop("ZENODO_EXPORT_COUNTRIES is set: a partial export can only go to the sandbox")
  }
  ctx <- list(host = zenodo_host(sandbox), token = zenodo_token(sandbox))
  max_bytes <- as.numeric(Sys.getenv("ZENODO_MAX_RECORD_GB", "50")) * 1e9
  meta <- jsonlite::read_json(metadata_path, simplifyVector = FALSE)
  state_path <- file.path(export_base, sprintf("zenodo_%s.json", if (sandbox) "sandbox" else "zenodo"))
  state <- if (file.exists(state_path)) jsonlite::read_json(state_path) else list()
  save_state <- function() {
    jsonlite::write_json(state, state_path, auto_unbox = TRUE, pretty = TRUE)
  }
  message(sprintf(
    "\n== Zenodo upload to %s%s (drafts only, nothing is published)",
    ctx$host, if (dry_run) " - DRY RUN" else ""
  ))

  for (record in names(expected)) {
    dir <- file.path(export_base, record)
    paths <- file.path(dir, expected[[record]])

    # --- checks before touching Zenodo
    missing <- paths[!file.exists(paths)]
    if (length(missing) > 0) {
      stop(record, ": export incomplete, missing ", paste(basename(missing), collapse = ", "))
    }
    extra <- setdiff(list.files(dir, pattern = "\\.parquet$"), expected[[record]])
    if (length(extra) > 0) {
      stop(record, ": unexpected file(s) in ", dir, ": ", paste(extra, collapse = ", "))
    }
    if (length(paths) > 100) stop(record, ": ", length(paths), " files, Zenodo allows 100 per record")
    total <- sum(file.size(paths))
    if (total > max_bytes) {
      stop(sprintf("%s: %.1f GB, above the %.0f GB per-record cap", record, total / 1e9, max_bytes / 1e9))
    }
    for (p in paths) {
      leaked <- intersect(check_cols(p), forbidden_cols)
      if (length(leaked) > 0) stop(p, " has coordinate column(s) ", paste(leaked, collapse = ", "))
    }
    message(sprintf("\n%s: %d files, %.2f GB", record, length(paths), total / 1e9))
    md5 <- local_md5(paths, file.path(export_base, "md5_cache.csv"))
    names(md5) <- basename(paths)

    # --- find or create the draft
    dep <- NULL
    dep_id <- state[[record]]
    if (!is.null(dep_id) && zenodo_deposition_gone(ctx, dep_id)) {
      message("  deposition ", dep_id, " was deleted on ", ctx$host, ": starting a new draft")
      dep_id <- NULL
      if (!dry_run) {
        state[[record]] <- NULL
        save_state()
      }
    }
    if (!is.null(dep_id)) {
      dep <- zenodo_req(ctx, sprintf("/deposit/depositions/%s", dep_id))
    }
    remote <- if (is.null(dep)) list() else zenodo_req(ctx, sprintf("/deposit/depositions/%s/files", dep$id))
    remote_md5 <- vapply(remote, `[[`, "", "checksum")
    names(remote_md5) <- vapply(remote, `[[`, "", "filename")
    to_upload <- names(md5)[is.na(remote_md5[names(md5)]) | remote_md5[names(md5)] != md5]
    to_delete <- setdiff(names(remote_md5), names(md5))
    message(sprintf(
      "  plan: %d to upload, %d to remove, %d unchanged",
      length(to_upload), length(to_delete), length(md5) - length(to_upload)
    ))

    if (!is.null(dep) && isTRUE(dep$submitted) && length(to_upload) + length(to_delete) == 0) {
      message("  published and up to date: ", dep$links$html)
      next
    }
    if (dry_run) {
      what <- if (is.null(dep)) "create a new draft" else if (isTRUE(dep$submitted)) "create a new-version draft" else "update draft"
      message("  would ", what, if (!is.null(dep)) paste0(" (", dep$links$html, ")"))
      if (length(to_upload) > 0) message("  upload: ", paste(utils::head(to_upload, 10), collapse = ", "), if (length(to_upload) > 10) ", ...")
      if (length(to_delete) > 0) message("  remove: ", paste(to_delete, collapse = ", "))
      next
    }

    if (is.null(dep)) {
      dep <- zenodo_req(ctx, "/deposit/depositions", "POST", list(metadata = list(prereserve_doi = TRUE)))
      state[[record]] <- dep$id
      save_state()
      message("  created draft ", dep$id)
    } else if (isTRUE(dep$submitted)) {
      nv <- zenodo_req(ctx, sprintf("/deposit/depositions/%s/actions/newversion", dep$id), "POST")
      dep <- zenodo_req(ctx, nv$links$latest_draft)
      state[[record]] <- dep$id
      save_state()
      message("  created new-version draft ", dep$id)
      # the new draft starts with copies of the published files
      remote <- zenodo_req(ctx, sprintf("/deposit/depositions/%s/files", dep$id))
      remote_md5 <- vapply(remote, `[[`, "", "checksum")
      names(remote_md5) <- vapply(remote, `[[`, "", "filename")
    }

    zenodo_req(
      ctx,
      sprintf("/deposit/depositions/%s", dep$id),
      "PUT",
      list(metadata = zenodo_metadata(meta, record))
    )

    # --- files: remove stale/changed, then upload
    remote_id <- vapply(remote, `[[`, "", "id")
    names(remote_id) <- names(remote_md5)
    for (f in union(to_delete, intersect(to_upload, names(remote_id)))) {
      zenodo_req(ctx, sprintf("/deposit/depositions/%s/files/%s", dep$id, remote_id[[f]]), "DELETE")
      message("  removed ", f)
    }
    for (f in to_upload) {
      t0 <- Sys.time()
      res <- zenodo_put_file(ctx, dep$links$bucket, file.path(dir, f))
      if (!identical(sub("^md5:", "", res$checksum), md5[[f]])) {
        stop(f, ": checksum mismatch after upload (", res$checksum, " vs md5:", md5[[f]], ") - rerun to retry")
      }
      message(sprintf(
        "  uploaded %s (%.0f MB, %.0f min)",
        f, file.size(file.path(dir, f)) / 1e6, as.numeric(difftime(Sys.time(), t0, units = "mins"))
      ))
    }
    message("  draft ready for review: ", dep$links$html)
  }
  invisible(state)
}
