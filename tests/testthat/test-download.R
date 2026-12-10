files_df <- function(keys) {
  data.frame(key = keys, size = 1, md5 = "", url = "", stringsAsFactors = FALSE)
}

test_that("country selection keeps non-country files", {
  f <- files_df(c("T2M_AL.parquet", "T2M_KE.parquet", "psu_koppenGeiger.parquet",
                  "koppenGeiger_metadata.parquet"))
  expect_equal(select_country_files(f, NULL)$key, f$key)
  expect_equal(
    select_country_files(f, "KE")$key,
    c("T2M_KE.parquet", "psu_koppenGeiger.parquet", "koppenGeiger_metadata.parquet")
  )
})

test_that("unknown and unpublished records give clear errors", {
  expect_error(dhs_geolink_download("nope", dest = tempdir()), "Unknown record")
  expect_error(dhs_geolink_download("era5_t2m", dest = tempdir()), "not published yet")
})

test_that("download fetches the latest version, checks MD5 and resumes", {
  dest <- withr::local_tempdir()
  content <- charToRaw("parquet bytes")
  md5 <- unname(tools::md5sum(local({
    p <- tempfile(); writeBin(content, p); p
  })))
  local_mocked_bindings(dhs_geolink_records = function() {
    data.frame(record = "era5_t2m", table = "psu_era5_t2m", description = "",
               zenodo_id = "100", sandbox_id = NA)
  })
  calls <- character()
  httr2::local_mocked_responses(function(req) {
    calls <<- c(calls, req$url)
    json <- function(x) {
      httr2::response(
        headers = list(`Content-Type` = "application/json"),
        body = charToRaw(jsonlite::toJSON(x, auto_unbox = TRUE))
      )
    }
    if (grepl("versions/latest$", req$url)) {
      json(list(id = "105", metadata = list(version = "1.0.0")))
    } else if (grepl("/records/105/files$", req$url)) {
      json(list(entries = lapply(c("AL", "KE"), function(cc) list(
        key = sprintf("T2M_%s.parquet", cc),
        size = length(content),
        checksum = paste0("md5:", md5),
        links = list(content = sprintf("https://zenodo.org/api/records/105/files/T2M_%s.parquet/content", cc))
      ))))
    } else {
      stop("unexpected request: ", req$url)
    }
  })
  fetched <- character()
  local_mocked_bindings(fetch_file = function(url, path, timeout) {
    fetched <<- c(fetched, url)
    writeBin(content, path)
  })

  res <- suppressMessages(dhs_geolink_download("era5_t2m", dest, countries = "ke"))
  expect_equal(res$file, "T2M_KE.parquet")
  expect_equal(res$status, "downloaded")
  expect_equal(readBin(file.path(dest, "era5_t2m", "T2M_KE.parquet"), raw(), 100), content)
  expect_false(file.exists(file.path(dest, "era5_t2m", "T2M_AL.parquet")))
  expect_true(any(grepl("/records/100/versions/latest$", calls)))
  expect_equal(fetched, "https://zenodo.org/api/records/105/files/T2M_KE.parquet/content")

  res <- suppressMessages(dhs_geolink_download("era5_t2m", dest, countries = "KE"))
  expect_equal(res$status, "present")
  expect_length(fetched, 1)
})

test_that("a corrupted download is rejected and not kept", {
  dest <- withr::local_tempdir()
  local_mocked_bindings(
    dhs_geolink_records = function() {
      data.frame(record = "psu_index", table = "psu_index", description = "",
                 zenodo_id = "1", sandbox_id = NA)
    },
    zenodo_get_json = function(url) {
      if (grepl("latest$", url)) return(list(id = "2", metadata = list()))
      list(entries = list(list(key = "psu_index.parquet", size = 3,
                               checksum = "md5:00000000000000000000000000000000",
                               links = list(content = "u"))))
    },
    fetch_file = function(url, path, timeout) writeBin(charToRaw("bad"), path)
  )
  expect_error(suppressMessages(dhs_geolink_download("psu_index", dest)), "checksum mismatch")
  expect_length(list.files(file.path(dest, "psu_index")), 0)
})
