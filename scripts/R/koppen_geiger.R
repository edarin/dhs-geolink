#' Koppen-Geiger climate classification (Beck et al. 2023, v2)
#'
#' Helpers to download the Beck et al. (2023) 1-km Koppen-Geiger maps
#' (figshare DOI 10.6084/m9.figshare.21789074), unzip the layers needed, and
#' derive the cluster-level classification stored in `dhs_geolink_db`.
#'
#' Source: Beck, H. E. et al. High-resolution (1 km) Koppen-Geiger maps for
#' 1901-2099 based on constrained CMIP6 projections. Scientific Data 10, 724
#' (2023). Cite this when using the tables.
#'
#' Raster encoding: integer class codes 1-30 (see [kg_read_legend()]), NA over
#' water. Layers are one per 30-year period: four historical periods, and two
#' future periods under seven SSP scenarios.
#' @name koppen_geiger
NULL

#' figshare article id of the Beck et al. (2023) Koppen-Geiger maps.
kg_figshare_article_id <- 21789074

#' Archive (within the figshare article) holding the GeoTIFF maps.
kg_zip_name <- "koppen_geiger_tif.zip"

#' Historical periods available in the archive.
kg_historical_periods <- c("1901_1930", "1931_1960", "1961_1990", "1991_2020")

#' Future periods available in the archive (each under every SSP scenario).
kg_future_periods <- c("2041_2070", "2071_2099")

#' SSP scenarios available for the future periods.
kg_ssp_scenarios <- c(
  "ssp119",
  "ssp126",
  "ssp245",
  "ssp370",
  "ssp434",
  "ssp460",
  "ssp585"
)

#' Native resolutions available, as used in the archive file names.
#' `0p00833333` is ~1 km at the equator; coarser ones are 0.1/0.5/1 degree.
kg_resolutions <- c("0p00833333", "0p1", "0p5", "1p0")

#' Table of Koppen-Geiger layers to process
#'
#' @param scenarios Any of `"historical"` and the values of
#'   [kg_ssp_scenarios]. `"historical"` expands to all historical periods;
#'   each SSP expands to all future periods.
#' @param resolution One of [kg_resolutions].
#' @return A data frame with one row per layer: `scenario`, `period`,
#'   `period_start`, `period_end` (integer years), and `member` (path of the
#'   GeoTIFF inside the zip archive / relative to the extraction directory).
kg_layers <- function(scenarios = "historical", resolution = "0p00833333") {
  stopifnot(
    all(scenarios %in% c("historical", kg_ssp_scenarios)),
    resolution %in% kg_resolutions
  )
  tif <- sprintf("koppen_geiger_%s.tif", resolution)
  layers <- do.call(
    rbind,
    lapply(scenarios, function(s) {
      if (s == "historical") {
        data.frame(
          scenario = s,
          period = kg_historical_periods,
          member = file.path(kg_historical_periods, tif)
        )
      } else {
        data.frame(
          scenario = s,
          period = kg_future_periods,
          member = file.path(kg_future_periods, s, tif)
        )
      }
    })
  )
  layers$period_start <- as.integer(substr(layers$period, 1, 4))
  layers$period_end <- as.integer(substr(layers$period, 6, 9))
  layers[, c("scenario", "period", "period_start", "period_end", "member")]
}

#' Download the Koppen-Geiger GeoTIFF archive from figshare
#'
#' Looks up the archive's current download URL and MD5 via [figshare_files()]
#' and downloads it with [url_download()] (skipped if a verified copy exists).
#'
#' @param kg_dir Directory to store the archive in.
#' @param overwrite Re-download even if a verified copy exists.
#' @return Path to the zip archive, invisibly.
kg_download <- function(kg_dir, overwrite = FALSE) {
  files <- figshare_files(kg_figshare_article_id)
  meta <- files[files$name == kg_zip_name, ]
  stopifnot(nrow(meta) == 1)
  url_download(
    url = meta$download_url,
    dest = file.path(kg_dir, kg_zip_name),
    md5 = meta$md5,
    overwrite = overwrite
  )
}

#' Unzip the requested Koppen-Geiger layers and the legend
#'
#' Extracts only the members listed in `layers` (plus `legend.txt`), skipping
#' those already extracted.
#'
#' @param zip_path Path to `koppen_geiger_tif.zip`.
#' @param exdir Extraction directory.
#' @param layers Output of [kg_layers()].
#' @return `layers` with an added `path` column (local GeoTIFF path).
kg_unzip <- function(zip_path, exdir, layers) {
  members <- c(layers$member, "legend.txt")
  missing <- members[!file.exists(file.path(exdir, members))]
  if (length(missing) > 0) {
    message(sprintf("Unzipping %d Koppen-Geiger files...", length(missing)))
    utils::unzip(zip_path, files = missing, exdir = exdir)
  }
  layers$path <- file.path(exdir, layers$member)
  stopifnot(all(file.exists(layers$path)))
  layers
}

#' Read the Koppen-Geiger legend
#'
#' Parses the `legend.txt` shipped in the archive into a lookup table.
#'
#' @param path Path to `legend.txt`.
#' @return A data frame with one row per class: `kg_code` (integer 1-30, as in
#'   the rasters), `kg_class` (e.g. `"Aw"`), `kg_main` (main group letter
#'   A-E), `kg_main_name` (Tropical/Arid/Temperate/Cold/Polar),
#'   `kg_description`, `kg_colour` (hex colour used in Beck et al. 2023).
kg_read_legend <- function(path) {
  lines <- readLines(path, warn = FALSE, encoding = "UTF-8")
  pattern <- "^\\s*(\\d+):\\s+(\\S+)\\s+(.+?)\\s+\\[(\\d+) (\\d+) (\\d+)\\]\\s*$"
  m <- regmatches(lines, regexec(pattern, lines))
  m <- do.call(rbind, m[lengths(m) == 7])
  legend <- data.frame(
    kg_code = as.integer(m[, 2]),
    kg_class = m[, 3],
    kg_main = substr(m[, 3], 1, 1),
    kg_main_name = sub(",.*$", "", m[, 4]),
    kg_description = m[, 4],
    kg_colour = grDevices::rgb(
      as.integer(m[, 5]),
      as.integer(m[, 6]),
      as.integer(m[, 7]),
      maxColorValue = 255
    ),
    stringsAsFactors = FALSE
  )
  stopifnot(nrow(legend) == 30, identical(legend$kg_code, 1:30))
  legend
}

#' Koppen-Geiger classification of DHS clusters, for one country
#'
#' Buffers the clusters (2 km urban / 10 km rural, see [buffer_psu()]) and,
#' for each layer, records the class at the cluster point, the area share of
#' every class in the buffer, and the buffer's majority class.
#'
#' The point value is the class at the (displaced) DHS coordinate; the
#' majority class is more robust to DHS displacement and is the recommended
#' default. When the point falls on water (NA, coastal clusters) the majority
#' class is still defined from the buffer's land area. When the whole buffer
#' is water (small islands missing from the 1-km land mask), `kg_majority` is
#' the class of the nearest land cell within `max_nearest_km`, flagged by
#' `kg_majority_source = "nearest_land"` and `kg_nearest_land_km`.
#'
#' @param psu Rows of `psu_metadata` for one country (needs `DHSID`,
#'   `file_source`, `LATNUM`, `LONGNUM`, `URBAN_RURA`).
#' @param layers Output of [kg_unzip()] (needs a `path` column).
#' @param legend Output of [kg_read_legend()].
#' @param country Country code, used for messages and the `country` column.
#' @param max_nearest_km Search radius (km) for the nearest-land fallback.
#' @return A list of two data frames:
#'   * `summary`: one row per cluster x layer - `country`, `DHSID`,
#'     `file_source`, `scenario`, `period`, `period_start`, `period_end`,
#'     `kg_point`, `kg_point_class`, `kg_majority`, `kg_majority_class`,
#'     `kg_majority_frac`, `kg_majority_source` (`"buffer"`,
#'     `"nearest_land"` or NA), `kg_nearest_land_km`, `kg_n_classes`,
#'     `kg_valid_frac`.
#'   * `fractions`: one row per cluster x layer x class present - `country`,
#'     `DHSID`, `file_source`, `scenario`, `period`, `kg_code`, `kg_class`,
#'     `kg_class_frac` (share of the buffer's land area in that class; sums to 1 per cluster x layer).
kg_classify_clusters <- function(
  psu,
  layers,
  legend,
  country,
  max_nearest_km = 100
) {
  id_cols <- c("DHSID", "file_source")
  buffers <- buffer_psu(psu, country)
  class_of <- function(code) legend$kg_class[match(code, legend$kg_code)]

  res <- lapply(seq_len(nrow(layers)), function(i) {
    lay <- layers[i, ]
    r <- terra::rast(lay$path)

    fractions <- extract_class_fractions(r, buffers, id_cols)
    summary <- summarise_class_fractions(fractions, id_cols)

    point <- data.frame(
      DHSID = psu$DHSID,
      file_source = psu$file_source,
      kg_point = as.integer(extract_point_values(r, psu$LONGNUM, psu$LATNUM))
    )

    summary <- point |>
      dplyr::left_join(summary, by = id_cols) |>
      dplyr::mutate(
        majority_source = ifelse(is.na(.data$majority), NA, "buffer"),
        nearest_land_km = NA_real_
      )

    # Buffers with no land at all (small islands / atolls that the 1-km land
    # mask treats as sea): fall back to the nearest land cell within
    # max_nearest_km. Classes agree with their neighbours ~94% of the time at
    # 5 km, ~81% at 50 km and ~67% at 100 km (main group A-E: 99/96/91%),
    # measured on coastal DHS clusters - kg_nearest_land_km lets users
    # apply a stricter cutoff.
    no_land <- which(is.na(summary$majority))
    if (length(no_land) > 0) {
      nearest <- nearest_valid_value(
        r,
        lon = psu$LONGNUM[no_land],
        lat = psu$LATNUM[no_land],
        max_km = max_nearest_km
      )
      found <- !is.na(nearest$value)
      summary$majority[no_land[found]] <- as.integer(nearest$value[found])
      summary$majority_source[no_land[found]] <- "nearest_land"
      summary$nearest_land_km[no_land[found]] <- nearest$dist_km[found]
    }

    summary <- summary |>
      dplyr::transmute(
        country = country,
        DHSID = .data$DHSID,
        file_source = .data$file_source,
        scenario = lay$scenario,
        period = lay$period,
        period_start = lay$period_start,
        period_end = lay$period_end,
        kg_point = .data$kg_point,
        kg_point_class = class_of(.data$kg_point),
        kg_majority = .data$majority,
        kg_majority_class = class_of(.data$majority),
        kg_majority_frac = .data$majority_frac,
        kg_majority_source = .data$majority_source,
        kg_nearest_land_km = .data$nearest_land_km,
        kg_n_classes = .data$n_classes,
        kg_valid_frac = .data$valid_frac
      )

    fractions <- fractions |>
      dplyr::filter(!is.na(.data$value)) |>
      dplyr::transmute(
        country = country,
        DHSID = .data$DHSID,
        file_source = .data$file_source,
        scenario = lay$scenario,
        period = lay$period,
        kg_code = .data$value,
        kg_class = class_of(.data$value),
        kg_class_frac = .data$frac
      )

    list(summary = summary, fractions = fractions)
  })

  list(
    summary = dplyr::bind_rows(lapply(res, `[[`, "summary")),
    fractions = dplyr::bind_rows(lapply(res, `[[`, "fractions"))
  )
}
