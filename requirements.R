packages <- c(
  "remotes",
  "devtools",
  "tidyverse",
  "dbplyr",
  "rdhs",
  "readstata13",
  "duckdb",
  "arrow",
  "sf",
  "terra",
  "rnaturalearth",
  "rnaturalearthdata",
  "here",
  "jsonlite",
  "yaml",
  "filelock",
  "geodata",
  "ncdf4",
  "zen4R",
  "exactextractr",
  "ecmwfr",
  "data.table",
  "devtools",
  "future",
  "future.apply",
  "furrr"
)

install_if_missing <- function(pkg) {
  if (!requireNamespace(pkg, quietly = TRUE)) {
    if (pkg %in% c("rnaturalearthhires")) {
      devtools::install_github("ropensci/rnaturalearthhires")
    } else {
      install.packages(pkg)
    }
  }
}

load_packages <- function(pkgs) {
  invisible(lapply(pkgs, install_if_missing))
  invisible(lapply(pkgs, library, character.only = TRUE))
}

load_packages(packages)
