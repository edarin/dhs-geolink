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

countries <- sort(unique(dhs$CountryName))
message("Processing ", length(countries), " countries...")

for (country in countries) {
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
        out_file <- file.path(
          out_dir,
          paste0(var, "_", country, ".parquet")
        )
        message("    Processing variable: ", var)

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

        out_dir <- file.path(
          Sys.getenv("DATA_OUT_FOLDER"),
          "dhs_geolink_db",
          paste0("lghap_", var)
        )
        dir.create(out_dir, showWarnings = FALSE, recursive = TRUE)

        write_parquet(day_results, out_file)
        message(
          "      Saved: ",
          country,
          "_",
          var,
          ".parquet (",
          nrow(day_results),
          " rows)"
        )
      }
    },
    error = function(e) {
      message("  ERROR in ", country_code, ": ", conditionMessage(e))
    }
  )
}

message("Done. Output in: ", out_dir)
