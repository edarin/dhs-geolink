source(here::here("R/setup.R"))
load_env()


# ── DHS points ────────────────────────────────────────────────────────────────

dhs <- read_parquet(
  file.path(
    Sys.getenv("DATA_OUT_FOLDER"),
    "dhs_geolink_db",
    "psu_metadata.parquet"
  )
)

message(
  nrow(dhs),
  " valid DHS clusters across ",
  n_distinct(dhs$DHS_CountryCode),
  " countries"
)

# ── LGHAP files ───────────────────────────────────────────────────────────────

lghap_files <- list.files(
  file.path(Sys.getenv("DATA_IN_FOLDER"), "LGHAP", "extracted"),
  pattern = "\\.nc$",
  full.names = TRUE,
  recursive = TRUE
)

message(length(lghap_files), " daily LGHAP files found")


# ── Output directory ──────────────────────────────────────────────────────────
# Structure: lghap_var/{DHS_CountryCode}.parquet

# ── Per-country extraction ────────────────────────────────────────────────────

for (country in sort(unique(dhs$CountryName))) {
  # country = countries[2] # for testing
  tryCatch(
    {
      dhs_country <- dhs |> filter(CountryName == country)
      dhs_country <- st_as_sf(
        dhs_country,
        coords = c("LONGNUM", "LATNUM"),
        crs = 4326
      )

      for (var in c("AOD", "PM25")) {
        message("    Processing variable: ", var)

        out_dir <- file.path(
          Sys.getenv("DATA_OUT_FOLDER"),
          "dhs_geolink_db",
          paste0("lghap_", var)
        )
        dir.create(out_dir, showWarnings = FALSE, recursive = TRUE)

        out_file <- file.path(out_dir, paste0(country, ".parquet"))

        lghap_var_files <- lghap_files[grepl(var, lghap_files)]

        psu_buffered <- buffer_psu(dhs_country, country)

        day_results <- lapply(
          lghap_var_files,
          function(nc_file) {
            date_str <- regmatches(
              basename(nc_file),
              regexpr("A\\d{8}", basename(nc_file))
            )
            date <- as.Date(sub("A", "", date_str), format = "%Y%m%d")
            df <- extract_day(
              nc_file = nc_file,
              psu = psu_buffered,
              date = date
            )
            return(df)
          }
        ) |>
          bind_rows() |>
          mutate(variable = var, country = country) |>
          select(country, DHSID, file_source, date, variable, stat, value)

        write_parquet(day_results, out_file)
        message(
          "      Saved: ",
          var,
          "/",
          country,
          ".parquet (",
          nrow(day_results),
          " rows)"
        )
      }
    },
    error = function(e) {
      message("  ERROR in ", country, ": ", conditionMessage(e))
    }
  )
}

message("Done. Output in: ", out_dir)

# ERA5

era5_csv_files <- list.files(
  file.path(Sys.getenv("DATA_IN_FOLDER"), "ERA5", "extracted"),
  pattern = "\\.csv$",
  full.names = TRUE,
  recursive = TRUE
)

parse_latlon_key <- function(path) {
  # folder name: era5_40.9_19.8 or era5_m40.9_m19.8 (m = negative)
  folder <- basename(dirname(path))
  parts <- strsplit(folder, "_")[[1]][-1] # drop "era5" prefix
  as.numeric(gsub("^m", "-", parts))
}

process_csv <- function(csv_file) {
  df <- fread(csv_file)
  type <- names(df)[2]
  setnames(df, c("time", "value", "lat", "lon"))
  df[, date := as.Date(time)]
  df <- df[,
    .(
      mean = mean(value, na.rm = TRUE),
      min = min(value, na.rm = TRUE),
      max = max(value, na.rm = TRUE)
    ),
    by = date
  ]
  df <- melt(df, id.vars = "date", variable.name = "stat", value.name = "value")
  df[, variable := paste0("era5_", type)]
  df
}

# group csv files by lat/lon key (multiple variables share the same folder)
csv_by_latlon <- split(
  era5_csv_files,
  sapply(era5_csv_files, function(f) paste(parse_latlon_key(f), collapse = "_"))
)

# for each lat/lon, process all variable files and combine into one table
era5_results <- lapply(csv_by_latlon, function(files) {
  rbindlist(lapply(files, process_csv))
})

# Load cluster-to-gridpoint mapping
cluster_grid_map <- as.data.table(read_parquet(
  file.path(
    Sys.getenv("DATA_OUT_FOLDER"),
    "dhs_geolink_db",
    "psu_era5_gridpoint_map.parquet"
  )
))
cluster_grid_map[, latlon_key := paste(lat_snap, lon_snap, sep = "_")]

missing_keys <- setdiff(
  unique(cluster_grid_map$latlon_key),
  names(era5_results)
)
if (length(missing_keys) > 0) {
  log_file <- file.path(
    Sys.getenv("DATA_OUT_FOLDER"),
    "ERA5",
    "era5_missing_gridpoints.txt"
  )
  create_log_dir <- function(path) {
    dir <- dirname(path)
    if (!dir.exists(dir)) {
      dir.create(dir, recursive = TRUE)
    }
  }
  create_log_dir(log_file)
  writeLines(
    c(
      sprintf("Missing ERA5 grid points (%d):", length(missing_keys)),
      missing_keys
    ),
    log_file
  )
  warning(length(missing_keys), " ERA5 grid points missing — see ", log_file)
}

dhs_dt <- as.data.table(dhs)[, .(DHSID, CountryName, file_source)]
setkey(cluster_grid_map, DHSID)

countries <- sort(unique(dhs_dt$CountryName))

for (country in countries) {
  # country = countries[1] # for testing
  message("Processing: ", country)
  country_dhsids <- dhs_dt[CountryName == country, DHSID]
  country_map <- cluster_grid_map[country_dhsids, nomatch = NULL]

  country_data <- rbindlist(lapply(country_dhsids, function(id) {
    pts <- country_map[DHSID == id]
    if (nrow(pts) == 0) {
      return(NULL)
    }
    grid_data <- rbindlist(
      mapply(
        function(key, w) {
          dt <- era5_results[[key]]
          if (is.null(dt)) {
            return(NULL)
          }
          dt <- copy(dt)
          dt[, weight := w]
          dt
        },
        pts$latlon_key,
        pts$weight,
        SIMPLIFY = FALSE
      ),
      use.names = TRUE
    )
    if (nrow(grid_data) == 0) {
      return(NULL)
    }
    grid_data[,
      .(DHSID = id, value = sum(value * weight) / sum(weight)),
      by = .(date, variable, stat)
    ]
  }))

  for (var in unique(country_data$variable)) {
    out_dir <- file.path(Sys.getenv("DATA_OUT_FOLDER"), "dhs_geolink_db", var)
    dir.create(out_dir, showWarnings = FALSE, recursive = TRUE)
    out_file <- file.path(out_dir, paste0(country, ".parquet"))
    write_parquet(country_data[variable == var], out_file)
    message("  Saved: ", var, "/", country, ".parquet")
  }
}

message(
  "ERA5 done. Output in: ",
  file.path(Sys.getenv("DATA_OUT_FOLDER"), "dhs_geolink_db")
)
