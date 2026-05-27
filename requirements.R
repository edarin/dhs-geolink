packages <- c(
  "tidyverse",
  "rdhs",
  "readstata13",
  "duckdb",
  "arrow",
  "sf",
  "here"
)

install_if_missing <- function(pkg) {
  if (!requireNamespace(pkg, quietly = TRUE)) {
    install.packages(pkg)
  }
}

load_packages <- function(pkgs) {
  invisible(lapply(pkgs, install_if_missing))
  invisible(lapply(pkgs, library, character.only = TRUE))
}

load_packages(packages)
