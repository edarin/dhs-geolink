message(sprintf("START %s", Sys.time()))
source(here::here("scripts/R/setup.R"))
source(here::here("scripts/R/url_download.R"))
source(here::here("scripts/R/koppen_geiger.R"))
load_env()

# Downloads the Beck et al. (2023) 1-km Koppen-Geiger maps (v2, 1901-2099)
# from figshare (DOI 10.6084/m9.figshare.21789074) and unzips the layers
# needed. Cluster-level classification is built by
# scripts/02_build_master_parquet/05_insert_koppen_geiger.R.
#
# Output: <DATA_IN_FOLDER>/Koppen-Geiger/
#   koppen_geiger_tif.zip                 (MD5-verified against figshare)
#   extracted/legend.txt
#   extracted/<period>/koppen_geiger_<res>.tif           (historical)
#   extracted/<period>/<ssp>/koppen_geiger_<res>.tif     (future, if requested)

download <- TRUE
extract <- TRUE

# Layers to extract - keep in sync with 05_insert_koppen_geiger.R.
# "historical" = 1901-1930, 1931-1960, 1961-1990, 1991-2020. Add SSPs (e.g.
# "ssp245") for the 2041-2070 / 2071-2099 projections.
scenarios <- "historical"
resolution <- "0p00833333" # ~1 km, see kg_resolutions

kg_dir <- file.path(Sys.getenv("DATA_IN_FOLDER"), "Koppen-Geiger")
zip_path <- file.path(kg_dir, kg_zip_name)

print_data_paths(
  Downloads = zip_path,
  Writes = c("maps and legend" = file.path(kg_dir, "extracted"))
)

if (download) {
  kg_download(kg_dir)
} else {
  message("Skipping download. Set download=TRUE to enable.")
}

if (extract) {
  layers <- kg_unzip(
    zip_path,
    exdir = file.path(kg_dir, "extracted"),
    layers = kg_layers(scenarios, resolution)
  )
  message(sprintf("%d Koppen-Geiger layers ready:", nrow(layers)))
  message(paste0("  ", layers$path, collapse = "\n"))
} else {
  message("Skipping extraction. Set extract=TRUE to enable.")
}

message(sprintf("END %s", Sys.time()))
