message(sprintf("START %s", Sys.time()))
source(here::here("scripts/R/setup.R"))
source(here::here("scripts/R/sort_parquet.R"))
load_env()

# Writes a Zenodo-ready copy of the PSU-level tables of dhs_geolink_db to a
# separate staging folder. dhs_geolink_db itself is only read, never written:
# the analysis pipeline (climatologies, br_* bins) keeps its float64 values.
#
# Changes vs the warehouse, applied to the exported copy only:
#   - `value` stored as FLOAT (float32) instead of DOUBLE. ERA5-Land is single
#     precision at source; the rounding is <= 1.5e-5 K for t2m/utci and ~6e-8
#     relative everywhere (PM2.5 is integer-valued, unchanged).
#   - `date` stored as DATE instead of VARCHAR (ERA5 tables; LGHAP already DATE).
#   - rows sorted by DHSID, stat, date within each file (better compression,
#     cluster time series contiguous for readers).
# Together ~1/3 smaller (T2M_AL: 397 MB -> 264 MB).
#
# Deliberately NOT exported:
#   - psu_metadata.parquet (only its ID columns, as psu_index.parquet) and
#     psu_*_gridpoint_map*.parquet: DHS GPS
#     coordinates (or grid-snapped coordinates), not redistributable.
#   - psu_t2m_climatology / psu_utci_climatology: derivable from the daily
#     tables.
#   - br_*: birth-level tables built from DHS microdata.
#   - psu_era5_utci/era5_utci_coverage: per-day grid coverage diagnostics.
#   - psu_koppenGeiger_frac: per-class buffer shares (not needed for release).
#   - survey_metadata.parquet: DHS GPS file listing, public via the DHS API
#     and not needed to join (psu_index has SurveyId + file_source).
#
# Output: one folder per planned Zenodo record, flat (Zenodo has no folders;
# file names are already unique), plus manifest.csv with row counts/sizes.
# Zenodo allows at most 100 files and 50 GB per record, hence one record per
# variable (62 country files each) and the Koppen-Geiger countries merged:
#   <ZENODO_EXPORT_FOLDER>/era5_t2m/T2M_<CC>.parquet
#   <ZENODO_EXPORT_FOLDER>/era5_tp/TP_<CC>.parquet
#   <ZENODO_EXPORT_FOLDER>/era5_utci/UTCI_<CC>.parquet
#   <ZENODO_EXPORT_FOLDER>/lghap_pm25/PM25_<CC>.parquet
#   <ZENODO_EXPORT_FOLDER>/lghap_aod/AOD_<CC>.parquet
#   <ZENODO_EXPORT_FOLDER>/psu_index/psu_index.parquet
#   <ZENODO_EXPORT_FOLDER>/koppen_geiger/psu_koppenGeiger.parquet, koppenGeiger_metadata.parquet
#
# ZENODO_EXPORT_FOLDER defaults to DATA_OUT_FOLDER/dhs_geolink_zenodo.
# Resumable: files already exported with the right row count are skipped.
# Pass record names to export only those:
#   Rscript scripts/04_export/zenodo_export.R era5_t2m lghap_pm25
# Set ZENODO_EXPORT_COUNTRIES=AL,AM to export only some countries (testing).
#
# Upload (scripts/R/zenodo_upload.R; metadata in scripts/04_export/zenodo_metadata.json):
#   --dry-run  export, then list what would change on Zenodo (read-only)
#   --upload   export, then create/update one DRAFT record per folder.
#              Never publishes: review and publish in the Zenodo web page.
# Goes to sandbox.zenodo.org unless ZENODO_SANDBOX=false. Tokens:
# ZENODO_SANDBOX_TOKEN / ZENODO_TOKEN in .env. Records are "restricted" (files
# available upon request), see access_conditions in the metadata JSON.
#   Rscript scripts/04_export/zenodo_export.R psu_index --dry-run

db_base <- file.path(Sys.getenv("DATA_OUT_FOLDER"), "dhs_geolink_db")
export_base <- Sys.getenv(
  "ZENODO_EXPORT_FOLDER",
  file.path(Sys.getenv("DATA_OUT_FOLDER"), "dhs_geolink_zenodo")
)
spill_dir <- file.path(
  Sys.getenv("SPILL_DIR", tempdir()),
  "zenodo_export_spill"
)
stopifnot(dir.exists(db_base))
if (normalizePath(export_base, mustWork = FALSE) == normalizePath(db_base)) {
  stop("ZENODO_EXPORT_FOLDER must not be dhs_geolink_db itself")
}

# kind: "timeseries" = cast value/date, then sort by DHSID, stat, date unless
# sort = FALSE; "copy" = byte copy, unchanged; "index" = psu_index (below);
# "concat" = all matching files merged into one `out_name` file.
sources <- list(
  # psu_index: coordinate-free cluster lookup from psu_metadata, so users can
  # attach DHSID to DHS recode data with SurveyId + v001 = DHSCLUST. DHSID
  # can't be rebuilt from recodes alone: its year is the GPS-file year (differs
  # from SurveyId for ~33.5k clusters), and for 6 clusters its numeric part
  # differs from DHSCLUST (GH1993 81/82 and UG2011 63/132 swapped, BO2008 2007,
  # UG2000 2001).
  list(
    record = "psu_index",
    dir = ".",
    pattern = "^psu_metadata\\.parquet$",
    kind = "index",
    out_name = "psu_index.parquet"
  ),
  list(
    record = "era5_t2m",
    dir = "psu_era5_t2m",
    pattern = "^T2M_.*\\.parquet$",
    kind = "timeseries"
  ),
  list(
    record = "era5_tp",
    dir = "psu_era5_tp",
    pattern = "^TP_.*\\.parquet$",
    kind = "timeseries"
  ),
  list(
    record = "era5_utci",
    dir = "psu_era5_utci",
    pattern = "^UTCI_.*\\.parquet$",
    kind = "timeseries"
  ),
  # LGHAP is already ordered by date at source, which compresses better than
  # re-sorting by cluster (AOD_AL: 85 MB source, 95 MB if sorted by DHSID).
  list(
    record = "lghap_pm25",
    dir = "psu_lghap_pm25",
    pattern = "^PM25_.*\\.parquet$",
    kind = "timeseries",
    sort = FALSE
  ),
  list(
    record = "lghap_aod",
    dir = "psu_lghap_aod",
    pattern = "^AOD_.*\\.parquet$",
    kind = "timeseries",
    sort = FALSE
  ),
  # 62 tiny per-country files (~7 MB in all) merged into one.
  list(
    record = "koppen_geiger",
    dir = "psu_koppenGeiger",
    pattern = "^KG_[A-Z]{2}\\.parquet$",
    kind = "concat",
    out_name = "psu_koppenGeiger.parquet"
  ),
  list(
    record = "koppen_geiger",
    dir = ".",
    pattern = "^koppenGeiger_metadata\\.parquet$",
    kind = "copy"
  )
)

all_args <- commandArgs(trailingOnly = TRUE)
flags <- all_args[startsWith(all_args, "--")]
args <- setdiff(all_args, flags)
bad_flags <- setdiff(flags, c("--upload", "--dry-run"))
if (length(bad_flags) > 0) {
  stop("unknown option(s): ", paste(bad_flags, collapse = ", "))
}
if (length(args) > 0) {
  unknown <- setdiff(args, vapply(sources, `[[`, "", "record"))
  if (length(unknown) > 0) {
    stop("unknown record(s): ", paste(unknown, collapse = ", "))
  }
  sources <- Filter(function(s) s$record %in% args, sources)
}

print_data_paths(
  Reads = db_base,
  Writes = file.path(export_base, unique(vapply(sources, `[[`, "", "record"))),
  "Temporary files" = c("DuckDB" = spill_dir)
)

# Optional, for testing: ZENODO_EXPORT_COUNTRIES=AL,AM limits to those DHS codes.
countries <- strsplit(Sys.getenv("ZENODO_EXPORT_COUNTRIES"), ",")[[1]]

# Never let a coordinate column slip into the export.
forbidden_cols <- c(
  "LATNUM",
  "LONGNUM",
  "ALT_GPS",
  "lat_snap",
  "lon_snap",
  "latitude",
  "longitude"
)

con <- DBI::dbConnect(duckdb::duckdb())
on.exit(DBI::dbDisconnect(con, shutdown = TRUE), add = TRUE)
dir.create(spill_dir, showWarnings = FALSE, recursive = TRUE)
invisible(DBI::dbExecute(con, "SET memory_limit='48GB'"))
invisible(DBI::dbExecute(con, "SET threads=8"))
invisible(DBI::dbExecute(con, sprintf("SET temp_directory='%s'", spill_dir)))

# DuckDB list literal for one or several files.
sql_files <- function(path) {
  sprintf("[%s]", paste0("'", path, "'", collapse = ", "))
}
n_rows <- function(path) {
  DBI::dbGetQuery(
    con,
    sprintf(
      "SELECT COUNT(*)::BIGINT AS n FROM read_parquet(%s)",
      sql_files(path)
    )
  )$n
}
col_names <- function(path) {
  DBI::dbGetQuery(
    con,
    sprintf("DESCRIBE SELECT * FROM read_parquet('%s')", path)
  )$column_name
}

manifest <- list()
expected <- list() # record -> file names the export folder must hold

for (s in sources) {
  src_dir <- file.path(db_base, s$dir)
  out_dir <- file.path(export_base, s$record)
  dir.create(out_dir, showWarnings = FALSE, recursive = TRUE)
  files <- list.files(src_dir, pattern = s$pattern, full.names = TRUE)
  files <- files[!dir.exists(files)]
  if (length(countries) > 0) {
    # Country-coded files only; files without a _<CC> suffix are always kept.
    cc <- sub("^.*_([A-Z]{2})\\.parquet$", "\\1", basename(files))
    has_cc <- grepl("_[A-Z]{2}\\.parquet$", basename(files))
    files <- files[!has_cc | cc %in% countries]
  }
  message(sprintf(
    "%s <- %s: %d files (%s)",
    s$record,
    s$dir,
    length(files),
    s$kind
  ))
  if (length(files) == 0) {
    next
  }
  # concat: the whole file set is one source.
  srcs <- if (s$kind == "concat") list(files) else as.list(files)

  for (src in srcs) {
    out_path <- file.path(
      out_dir,
      if (is.null(s$out_name)) basename(src) else s$out_name
    )
    expected[[s$record]] <- c(expected[[s$record]], basename(out_path))
    n_src <- n_rows(src)

    if (file.exists(out_path) && n_rows(out_path) == n_src) {
      message(sprintf("  skip %s (done)", basename(out_path)))
    } else if (s$kind == "index") {
      DBI::dbExecute(
        con,
        sprintf(
          "COPY (
             SELECT DHSID, SurveyId, file_source, CAST(DHSCLUST AS INTEGER) AS DHSCLUST
             FROM read_parquet('%s')
             ORDER BY SurveyId, DHSCLUST
           ) TO '%s.tmp' (FORMAT PARQUET, COMPRESSION 'zstd')",
          src,
          out_path
        )
      )
      file.rename(paste0(out_path, ".tmp"), out_path)
    } else if (s$kind == "concat") {
      DBI::dbExecute(
        con,
        sprintf(
          "COPY (SELECT * FROM read_parquet(%s, union_by_name = true) ORDER BY DHSID, period)
           TO '%s.tmp' (FORMAT PARQUET, COMPRESSION 'zstd')",
          sql_files(src),
          out_path
        )
      )
      file.rename(paste0(out_path, ".tmp"), out_path)
    } else if (s$kind == "copy") {
      tmp_path <- paste0(out_path, ".tmp")
      file.copy(src, tmp_path, overwrite = TRUE)
      file.rename(tmp_path, out_path)
    } else {
      # 1. cast, in source order (streaming, no spill), 2. sort bucket by
      # bucket so India-sized files don't need a global sort.
      replace_sql <- "CAST(\"date\" AS DATE) AS \"date\", CAST(\"value\" AS FLOAT) AS \"value\""
      tmp_dir <- file.path(
        out_dir,
        paste0("_tmp_", tools::file_path_sans_ext(basename(src)))
      )
      dir.create(tmp_dir, showWarnings = FALSE, recursive = TRUE)
      cast_path <- file.path(tmp_dir, "cast.parquet")
      if (!file.exists(cast_path) || n_rows(cast_path) != n_src) {
        DBI::dbExecute(
          con,
          sprintf(
            "COPY (SELECT * REPLACE (%s) FROM read_parquet('%s'))
             TO '%s.tmp' (FORMAT PARQUET, COMPRESSION 'zstd')",
            replace_sql,
            src,
            cast_path
          )
        )
        file.rename(paste0(cast_path, ".tmp"), cast_path)
      }
      if (isFALSE(s$sort)) {
        file.rename(cast_path, out_path)
      } else {
        sorted_tmp <- paste0(out_path, ".tmp")
        sort_parquet_by_bucket(
          con,
          src = cast_path,
          out_path = sorted_tmp,
          sort_key = "DHSID, stat, \"date\"",
          tmp_dir = file.path(tmp_dir, "sort"),
          bucket_cols = "DHSID"
        )
        file.rename(sorted_tmp, out_path)
      }
      unlink(tmp_dir, recursive = TRUE)
    }

    leaked <- intersect(col_names(out_path), forbidden_cols)
    if (length(leaked) > 0) {
      unlink(out_path)
      stop(sprintf(
        "%s had coordinate column(s) %s - removed",
        out_path,
        paste(leaked, collapse = ", ")
      ))
    }
    n_out <- n_rows(out_path)
    if (n_out != n_src) {
      stop(sprintf("%s: wrote %s rows, expected %s", out_path, n_out, n_src))
    }
    manifest[[length(manifest) + 1]] <- data.frame(
      record = s$record,
      file = basename(out_path),
      source = if (length(src) > 1) {
        file.path(s$dir, s$pattern)
      } else {
        file.path(s$dir, basename(src))
      },
      rows = n_out,
      source_bytes = sum(file.size(src)),
      export_bytes = file.size(out_path)
    )
    message(sprintf(
      "  %s: %s rows, %.0f MB -> %.0f MB",
      basename(out_path),
      format(n_out, big.mark = ","),
      sum(file.size(src)) / 1e6,
      file.size(out_path) / 1e6
    ))
  }
}

manifest <- do.call(rbind, manifest)
manifest_path <- file.path(export_base, "manifest.csv")
if (file.exists(manifest_path) && length(args) > 0) {
  # Partial run: keep rows of records not re-exported this time.
  old <- utils::read.csv(manifest_path)
  manifest <- rbind(old[!old$record %in% manifest$record, ], manifest)
}
utils::write.csv(manifest, manifest_path, row.names = FALSE)

totals <- aggregate(
  cbind(
    n_files = 1,
    source_gb = source_bytes / 1e9,
    export_gb = export_bytes / 1e9
  ) ~ record,
  data = manifest,
  FUN = sum
)
print(totals, digits = 3)

if (length(flags) > 0) {
  source(here::here("scripts/R/zenodo_upload.R"))
  zenodo_upload_records(
    export_base,
    expected,
    metadata_path = here::here("scripts/04_export/zenodo_metadata.json"),
    check_cols = col_names,
    forbidden_cols = forbidden_cols,
    partial = length(countries) > 0,
    dry_run = "--dry-run" %in% flags || !("--upload" %in% flags)
  )
}
message(sprintf("END %s", Sys.time()))
