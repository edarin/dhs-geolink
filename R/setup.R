source("requirements.R")

#' Get parquet directory from environment
#'
#' Returns the parquet root directory specified via `.env`/environment variable.
#'
#' @return Character scalar path to parquet root.
#' @export
get_parquet_dir <- function() {
  parquet_dir <- Sys.getenv("DHS_GEOLINK_PARQUET_DIR", unset = "")
  if (identical(parquet_dir, "")) {
    stop(
      "Set DHS_GEOLINK_PARQUET_DIR in your .env/environment before running parquet workflows.",
      call. = FALSE
    )
  }
  parquet_dir
}

#' Load environment variables from .env file
#' Reads key-value pairs from a .env file and sets them as environment variables.
#' The .env file should be in the working directory and contain lines in the format KEY=VALUE. Lines starting with # are treated as comments and ignored.
#' @return NULL. Environment variables are set as a side effect.
#' @export
#' @examples
#' # Assuming .env file contains:
#' #' # DATA_IN_FOLDER=/path/to/data
#' load_env()
#' #' # After running load_env(), you can access the environment variable:
#' data_in_folder <- Sys.getenv("DATA_IN_FOLDER")
#' print(data_in_folder) # Should print the value set in .env
#' #' # If .env file is missing, load_env() will throw an error:
#' # load_env() # Error: No .env file found. Please create one with DATA_IN_FOLDER defined.

#' Load environment variables
#' Reads the .env file and sets environment variables. Must be called before any other function that relies on environment variables.
#' @return NULL. Environment variables are set as a side effect.
load_env <- function() {
  env_file <- ".env"
  if (file.exists(env_file)) {
    lines <- readLines(env_file)
    for (line in lines) {
      # line=lines[1]
      # Skip empty lines and comments
      if (nzchar(line) && !startsWith(line, "#")) {
        # Parse key=value
        parts <- strsplit(line, "=", fixed = TRUE)[[1]] #
        if (length(parts) == 2) {
          key <- trimws(parts[1])
          value <- trimws(parts[2])
          # Remove quotes if present
          value <- gsub("^['\"]|['\"]$", "", value)
          print(paste("Setting environment variable:", key, "=", value))
          .Internal(Sys.setenv(key, value))
        }
      }
    }
  } else {
    stop(
      "No .env file found. Please create one with DATA_IN_FOLDER defined.",
      call. = FALSE
    )
  }
}
