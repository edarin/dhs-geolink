message(sprintf("START %s", Sys.time()))
source(here::here("scripts/R/setup.R"))
source(here::here("scripts/R/ecmw_download.R"))
source(here::here("scripts/R/segments.R"))
load_env()

# Builds the <prefix>_<variable> master parquet tables (one file per DHS
# country code) from the per-grid-point timeseries downloaded and validated
# by scripts/01_download/ECMWF.R. Shared across CDS timeseries datasets
# (ERA5-Land: t2m/tp; UTCI: utci) — only the `dataset` switch below differs;
# the DuckDB SQL builds its per-variable clauses from `variables` dynamically.
#
# What to build comes from logs/plan.json (run scripts/plan.R first). Each
# planned file is one segment of a table (see scripts/R/segments.R):
#   T2M_GN.parquet            a country's first file
#   T2M_GN_GN2024DHS.parquet  a survey added later, all dates
#   T2M_GN_y2026.parquet      a year added later, all covered surveys
# Each file is recorded in dhs_geolink_db/_segments.csv once written.
#
# Strategy (DuckDB in-memory, per planned file):
#   1. Add a string join key (file_stem = lat_lon filename stem) to the
#      cluster-to-gridpoint map so the join avoids floating-point comparisons.
#   2. For each planned file, pass only the grid point files of its clusters
#      and dates to DuckDB (the base file and/or yearly files, see
#      point_chunks()) — no need to scan all grid points on disk.
#   3. DuckDB computes: weighted avg across grid points per cluster-hour
#      (renormalised over grid points with a non-NULL value), then daily
#      mean/min/max across the 24 hourly values.
#   4. Pivot to long format and write one parquet per variable x country;
#      days with no data at all are kept as value = NULL.
#   5. Write one coverage table per variable x planned file
#      (<prefix>_<variable>/<prefix>_<variable>_coverage/<VARIABLE>_coverage_<country>[_<tag>].parquet)
#      listing cluster-days that were not fully covered.
#
# Requires scripts/01_download/ECMWF.R (with the matching `dataset` switch)
# to have already produced:
#   - dhs_geolink_db/psu_<prefix>_gridpoint_map.parquet (cluster -> gridpoint map)
#   - DATA_IN_FOLDER/<PREFIX>/parquet_points/*.parquet   (per-gridpoint timeseries)
#   - logs/<prefix>_check/failed/*.log                   (gridpoints to exclude, if check was run)

# --- Configuration -----------------------------------------------------------

# "era5" or "utci" — must match scripts/01_download/ECMWF.R. Optionally passed
# as the first CLI argument: Rscript 02_insert_era5.R utci
cli_args <- commandArgs(trailingOnly = TRUE)
dataset <- if (length(cli_args) >= 1) cli_args[1] else "era5"
stopifnot(dataset %in% c("era5", "utci"))

scope_src <- read_scope()$sources[[dataset]]
date_start <- scope_src$date_start
base_date_end <- scope_src$base_date_end

# variables must be the exact value-column names written into the
# per-gridpoint parquet by scripts/01_download/ECMWF.R (i.e. whatever the CDS
# CSV headers use) — they drive the dynamic SQL below. They must not contain
# underscores, since "<variable>_mean"/"_min"/"_max" is split back apart by
# suffix downstream.
# master_prefix namespaces the output subfolders in dhs_geolink_db/ and is
# always "era5" — both datasets are ERA5(-derived) reanalysis products, so
# the master DB keeps a single "era5_<variable>" namespace regardless of
# which CDS dataset (file_prefix) actually produced the data.
dataset_config <- list(
  era5 = list(
    variables = c("t2m", "tp"),
    file_prefix = "era5",
    master_prefix = "era5",
    name_digits = 1
  ),
  utci = list(
    variables = c("utci"),
    file_prefix = "utci",
    master_prefix = "era5",
    name_digits = 2
  )
)[[dataset]]

variables <- dataset_config$variables
file_prefix <- dataset_config$file_prefix
master_prefix <- dataset_config$master_prefix
name_digits <- dataset_config$name_digits

# Per-variable output subfolder name, e.g. "psu_era5_t2m" / "psu_era5_tp" / "psu_era5_utci".
variable_subfolder <- function(var) sprintf("psu_%s_%s", master_prefix, var)

# Per-variable SQL fragments for the DuckDB batch queries below, built once
# since `variables` is fixed for the whole run. `variable`/`stat` are pulled
# back apart from "<variable>_mean" etc. by regex (not split_part on "_")
# so this still works if a future variable name itself contains an underscore.
pts_view_cols_sql <- paste(
  sprintf("%s::DOUBLE AS %s", variables, variables),
  collapse = ",\n               "
)
# The CDS timeseries CSVs contain blank (-> NULL) hourly values at some grid
# points (e.g. all of 1988-09-30 for UTCI, and recurring hours at some
# high-altitude points). sum() skips NULLs, so a plain weighted sum over a
# cluster's grid points would silently use weights that no longer add to 1
# (values biased towards 0 K). Instead each hour is the weighted mean over
# the grid points that DO have a value, and NULL only when none does.
# <var>__w is the share of the cluster's weight that had a value that hour
# (0-1); it is averaged over the day into the separate coverage table below.
weighted_sum_cols_sql <- paste(
  sprintf(
    "sum(p.%1$s * m.weight::DOUBLE) /
       nullif(sum(m.weight::DOUBLE) FILTER (WHERE p.%1$s IS NOT NULL), 0) AS %1$s,
     coalesce(sum(m.weight::DOUBLE) FILTER (WHERE p.%1$s IS NOT NULL), 0) /
       sum(m.weight::DOUBLE) AS %1$s__w",
    variables
  ),
  collapse = ",\n                   "
)
agg_cols_sql <- paste(
  unlist(lapply(variables, function(v) {
    sprintf(
      "avg(%1$s) AS %1$s_mean, min(%1$s) AS %1$s_min, max(%1$s) AS %1$s_max,
       avg(%1$s__w) AS %1$s__coverage",
      v
    )
  })),
  collapse = ",\n                   "
)
unpivot_cols_sql <- paste(
  unlist(lapply(
    variables,
    function(v) sprintf("%s_mean, %s_min, %s_max", v, v, v)
  )),
  collapse = ", "
)
# Coverage rows are written for each variable only where the day was not
# fully covered (coverage < 1), so the table stays small: a cluster-day that
# is absent from it had data at every grid point for all 24 hours.
coverage_union_sql <- paste(
  sprintf(
    "SELECT country, DHSID, file_source, date, '%1$s' AS variable,
       %1$s__coverage AS coverage
     FROM batch_agg WHERE %1$s__coverage < 1",
    variables
  ),
  collapse = "\n             UNION ALL\n             "
)

out_base <- file.path(Sys.getenv("DATA_OUT_FOLDER"), "dhs_geolink_db")
check_log_dir <- here::here("logs", sprintf("%s_check", file_prefix))

parquet_points_dir <- file.path(
  Sys.getenv("DATA_IN_FOLDER"),
  toupper(file_prefix),
  "parquet_points"
)

# Coverage tables, one per variable x country, in a subfolder of the
# variable's own folder:
# dhs_geolink_db/<prefix>_<variable>/<prefix>_<variable>_coverage/<VARIABLE>_<country>.parquet
# Readers of the main tables list/glob that folder non-recursively
# (list.files(), '<dir>/*.parquet'), so the subfolder is never picked up.
coverage_out_path <- function(var, ctry, tag = NA) {
  file.path(
    out_base,
    variable_subfolder(var),
    paste0(variable_subfolder(var), "_coverage"),
    sprintf(
      "%s_coverage_%s%s.parquet",
      toupper(var),
      ctry,
      ifelse(is.na(tag), "", paste0("_", tag))
    )
  )
}
for (v in variables) {
  dir.create(
    dirname(coverage_out_path(v, "XX")),
    showWarnings = FALSE,
    recursive = TRUE
  )
}

for (v in variables) {
  dir.create(
    file.path(out_base, variable_subfolder(v)),
    showWarnings = FALSE,
    recursive = TRUE
  )
}

# --- Load cluster-to-gridpoint map and add a string join key -----------------

cluster_grid_map <- read_parquet(
  file.path(out_base, sprintf("psu_%s_gridpoint_map.parquet", file_prefix))
)

cluster_grid_map_db <- cluster_grid_map |>
  mutate(
    file_stem = sub(
      "\\.csv$",
      "",
      lat_lon_to_name(
        lat_snap,
        lon_snap,
        prefix = file_prefix,
        digits = name_digits
      )
    ),
    country = substr(DHSID, 1, 2)
  )

# --- Join grid point timeseries to clusters and aggregate to daily stats ------

message(sprintf(
  "Joining %s parquet points to clusters and computing daily stats...",
  dataset
))

# Load bad stems identified by ECMWF.R's check step (if available) and exclude
# them from all batch file lists so they never contaminate DuckDB schema inference.
bad_stems <- sub(
  "\\.log$",
  "",
  list.files(file.path(check_log_dir, "failed"))
)
clean_map_path <- file.path(
  out_base,
  sprintf("psu_%s_gridpoint_map_clean.parquet", file_prefix)
)

# Clusters whose base grid point file failed the check keep only their good
# grid points, with weights renormalised over them.
clean_map <- function(map) {
  map |>
    group_by(file_source, DHSID) |>
    mutate(n_grid = n()) |>
    filter(!(file_stem %in% bad_stems)) |>
    mutate(
      n_grid_missing = n_grid - n(),
      weight = weight / sum(weight)
    ) |>
    ungroup()
}
# Surveys added to the gridpoint map by ECMWF.R since the clean map was
# written are added to it here (after their grid points were checked).
cluster_grid_map_db_clean <- if (file.exists(clean_map_path)) {
  read_parquet(clean_map_path)
} else {
  NULL
}
new_units <- setdiff(
  cluster_grid_map_db$file_source,
  cluster_grid_map_db_clean$file_source
)
if (length(new_units) > 0) {
  cluster_grid_map_db_clean <- bind_rows(
    cluster_grid_map_db_clean,
    clean_map(filter(cluster_grid_map_db, file_source %in% new_units))
  )
  write_parquet_atomic(cluster_grid_map_db_clean, clean_map_path)
}

# --- Planned work ---------------------------------------------------------------

# One row per planned file (country + tag), with the variables whose table
# still needs it: e.g. if a run wrote T2M_GN_y2026 but stopped before
# TP_GN_y2026, only tp is redone.
tables <- pipeline_tables()
var_tables <- setNames(variable_subfolder(variables), variables)
work <- bind_rows(lapply(variables, function(v) {
  w <- pending_work(var_tables[[v]])
  w$variable <- rep(v, nrow(w))
  w
}))
if (nrow(work) > 0) {
  work <- work |>
    group_by(country, tag) |>
    summarise(
      type = first(type),
      units = units[1], # a list column: keep it a list
      date_from = first(date_from),
      date_to = first(date_to),
      vars = list(variable),
      .groups = "drop"
    )
}

# Optional second CLI argument: comma-separated country codes to restrict the
# run to, e.g. Rscript 02_insert_era5.R utci MD,HN
if (length(cli_args) >= 2) {
  only_countries <- toupper(strsplit(cli_args[2], ",")[[1]])
  work <- work[work$country %in% only_countries, ]
}

message(sprintf(
  "%d file(s) to build per variable (%s).",
  nrow(work),
  paste(variables, collapse = ", ")
))

join_log_dir <- here::here("logs", sprintf("%s_join", file_prefix))
dir.create(
  file.path(join_log_dir, "processed"),
  showWarnings = FALSE,
  recursive = TRUE
)
dir.create(
  file.path(join_log_dir, "failed"),
  showWarnings = FALSE,
  recursive = TRUE
)

# DHSID batch size: limits how many parquet files DuckDB scans per query.
dhsid_batch_size <- 50
# One DuckDB connection per worker — connections are not thread-safe.
# Reduce workers if RAM is tight: each worker peaks at ~4 GB for large countries.
n_join_workers <- 3
plan(multisession, workers = n_join_workers)

# DuckDB defaults to using ALL available cores per connection. With
# n_join_workers connections running concurrently, that's n_join_workers-way
# oversubscription of the machine's cores — each worker's parallel sort/join
# operators then carry far more per-thread buffer memory than memory_limit
# alone accounts for, which is a much likelier cause of a full-RAM spill
# blowout than memory_limit being set too high. Split the machine's cores
# evenly across workers instead.
threads_per_worker <- max(1, floor(parallel::detectCores() / n_join_workers))
message(sprintf(
  "Using %d threads per join worker (%d cores / %d workers).",
  threads_per_worker,
  parallel::detectCores(),
  n_join_workers
))

# DuckDB spills to disk when memory_limit is exceeded. For countries with
# tens of thousands of clusters (e.g. India, ~57k) this can need tens of GB
# of scratch space. Point SPILL_DIR (shared by all datasets) at a volume
# with plenty of headroom in your .env if the default (under DATA_IN_FOLDER)
# fills up.
spill_root <- Sys.getenv(
  "SPILL_DIR",
  unset = file.path(
    Sys.getenv("DATA_IN_FOLDER"),
    toupper(file_prefix),
    "duckdb_spill"
  )
)

print_data_paths(
  Reads = c(
    "planned work" = here::here("logs", "plan.json"),
    "hourly values per grid point" = parquet_points_dir,
    "clusters to grid points" = clean_map_path
  ),
  Writes = c(
    file.path(out_base, var_tables),
    "manifest" = segments_path(out_base)
  ),
  "Temporary files" = c(
    "batches" = file.path(Sys.getenv("DATA_IN_FOLDER"), toupper(file_prefix), "join_tmp"),
    "DuckDB" = spill_root
  ),
  Logs = join_log_dir
)

work_items <- split(work, seq_len(nrow(work)))

future_lapply(work_items, function(item) {
  ctry <- item$country
  tag <- item$tag
  units <- item$units[[1]]
  item_vars <- item$vars[[1]]
  label <- paste0(ctry, ifelse(is.na(tag), "", paste0("_", tag)))
  tryCatch(
    {
      con <- DBI::dbConnect(duckdb::duckdb(), dbdir = ":memory:")
      on.exit(DBI::dbDisconnect(con, shutdown = TRUE), add = TRUE)
      DBI::dbExecute(con, "SET memory_limit='20GB'")
      DBI::dbExecute(con, sprintf("SET threads=%d", threads_per_worker))
      dir.create(
        file.path(spill_root, label),
        showWarnings = FALSE,
        recursive = TRUE
      )
      DBI::dbExecute(
        con,
        sprintf(
          "SET temp_directory='%s'",
          file.path(spill_root, label)
        )
      )

      message(sprintf("  %s (%s..%s)", label, item$date_from, item$date_to))

      ctry_map <- cluster_grid_map_db_clean |>
        filter(country == ctry, file_source %in% units)

      # Grid point files of this item: the base file and/or yearly files of
      # each grid point (see point_chunks()). file_stem stays the grid
      # point's base name, the join key with the map.
      chunks <- point_chunks(item$date_from, item$date_to, date_start, base_date_end)
      ctry_files_check <- tidyr::crossing(
        ctry_map |> distinct(file_stem),
        chunks |> select(year)
      ) |>
        mutate(
          point_file = ifelse(is.na(year), file_stem, paste0(file_stem, "_", year)),
          path = file.path(parquet_points_dir, paste0(point_file, ".parquet")),
          # A yearly file that failed the check has no fallback: the base
          # file's failures are already left out of the clean map.
          file_exists = file.exists(path) & !(point_file %in% bad_stems)
        )

      n_missing <- sum(!ctry_files_check$file_exists)
      if (n_missing > 0) {
        message(sprintf(
          "    Warning: %d parquet files missing or failed the check for %s.",
          n_missing,
          label
        ))
        writeLines(
          c(
            paste0("country: ", ctry),
            paste0(
              "missing_files: ",
              paste(
                ctry_files_check$path[!ctry_files_check$file_exists],
                collapse = ", "
              )
            ),
            paste0("timestamp: ", format(Sys.time(), "%Y-%m-%d %H:%M:%S")),
            "---"
          ),
          file.path(
            join_log_dir,
            "failed",
            paste0(label, "_missing_files.log")
          )
        )
        return(invisible(NULL))
      }

      # Sorted so each batch below covers a contiguous, non-overlapping
      # slice of DHSID space — batch parquet files end up with tight,
      # disjoint DHSID ranges instead of each spanning the country's whole
      # DHSID space, which is what makes the per-batch ORDER BY below
      # actually useful for row-group pruning on DHSID (see the final
      # merge step for why the sort itself lives here and not there).
      ctry_dhsids <- ctry_map |>
        distinct(DHSID) |>
        arrange(DHSID) |>
        pull(DHSID)
      n_batches <- ceiling(length(ctry_dhsids) / dhsid_batch_size)

      # Temp dir for per-batch parquet fragments; merged into final output at end
      ctry_tmp_dir <- file.path(
        Sys.getenv("DATA_IN_FOLDER"),
        toupper(file_prefix),
        "join_tmp",
        label
      )
      dir.create(ctry_tmp_dir, showWarnings = FALSE, recursive = TRUE)

      for (b in seq_len(n_batches)) {
        if (
          file.exists(file.path(
            ctry_tmp_dir,
            sprintf("batch_%04d.parquet", b)
          ))
        ) {
          next
        }

        batch_dhsids <- ctry_dhsids[
          ((b - 1) * dhsid_batch_size + 1):min(
            b * dhsid_batch_size,
            length(ctry_dhsids)
          )
        ]

        batch_map <- ctry_map |> filter(DHSID %in% batch_dhsids)
        batch_files <- ctry_files_check |>
          filter(file_stem %in% batch_map$file_stem) |>
          pull(path)

        if (length(batch_files) == 0) {
          next
        }

        files_sql <- paste0("'", batch_files, "'", collapse = ", ")
        tryCatch(
          duckdb::duckdb_unregister(con, "batch_map"),
          error = function(e) NULL
        )
        duckdb::duckdb_register(con, "batch_map", batch_map)

        DBI::dbExecute(
          con,
          sprintf(
            "CREATE OR REPLACE TEMP VIEW pts AS
             SELECT
               regexp_replace(
                 replace(regexp_extract(filename, '[^/]+$'), '.parquet', ''),
                 '_[0-9]{4}$', ''
               ) AS file_stem,
               left(valid_time, 10) AS date,
               valid_time           AS ts,
               %s
             FROM read_parquet([%s], filename = true)
             WHERE left(valid_time, 10) BETWEEN '%s' AND '%s'",
            pts_view_cols_sql,
            files_sql,
            format(item$date_from),
            format(item$date_to)
          )
        )

        # Write batch result directly from DuckDB to a temp parquet — no collect().
        # Aggregated wide stats are unpivoted to long format here, per batch
        # (cheap at batch scale), so the final per-country merge below only
        # needs one filtered scan per variable instead of re-scanning every
        # batch fragment 3x per variable to reshape wide -> long. Sorted by
        # DHSID, date here (small, in-memory, no spill risk) rather than at
        # the final country-wide merge (where the same sort spilled 150GB+
        # to disk for a mid-sized country) — combined with ctry_dhsids
        # being pre-sorted before slicing into batches above, this gives
        # every batch file a tight, non-overlapping DHSID range, so parquet
        # row-group pruning on DHSID still works downstream without paying
        # for a global sort.
        batch_out <- file.path(ctry_tmp_dir, sprintf("batch_%04d.parquet", b))
        coverage_out <- file.path(
          ctry_tmp_dir,
          sprintf("coverage_%04d.parquet", b)
        )
        # Daily stats + coverage materialised once (one batch: ~50 clusters x
        # ~17k days, small) and then written out twice: long-format stats
        # and the sparse coverage rows.
        DBI::dbExecute(
          con,
          sprintf(
            "CREATE OR REPLACE TEMP TABLE batch_agg AS
             SELECT country, DHSID, file_source, date,
               %s
             FROM (
               SELECT m.country, m.DHSID, m.file_source, p.date,
                 %s
               FROM pts p
               INNER JOIN batch_map m USING (file_stem)
               GROUP BY m.country, m.DHSID, m.file_source, p.date, p.ts
             )
             GROUP BY country, DHSID, file_source, date",
            agg_cols_sql,
            weighted_sum_cols_sql
          )
        )
        # Coverage is written before the batch file: the batch file's
        # existence is what marks a batch as done on resume.
        DBI::dbExecute(
          con,
          sprintf(
            "COPY (%s) TO '%s' (FORMAT PARQUET, COMPRESSION 'zstd')",
            coverage_union_sql,
            coverage_out
          )
        )
        # INCLUDE NULLS keeps days with no data at all (e.g. 1988-09-30 in
        # UTCI) as value = NULL rows, so every cluster has every date.
        DBI::dbExecute(
          con,
          sprintf(
            "COPY (
               SELECT country, DHSID, file_source, date,
                 regexp_replace(measure, '_(mean|min|max)$', '') AS variable,
                 regexp_extract(measure, '_(mean|min|max)$', 1) AS stat,
                 value
               FROM batch_agg
               UNPIVOT INCLUDE NULLS (value FOR measure IN (%s))
               ORDER BY DHSID, date
             ) TO '%s' (FORMAT PARQUET, COMPRESSION 'zstd')",
            unpivot_cols_sql,
            batch_out
          )
        )
        DBI::dbExecute(con, "DROP TABLE batch_agg")

        duckdb::duckdb_unregister(con, "batch_map")
        if (b %% 20 == 0 || b == n_batches) {
          message(sprintf("    Batch %d/%d done", b, n_batches))
          gc()
        }
      }

      # Merge all batch parquets for this country into final output files
      batch_files_glob <- file.path(ctry_tmp_dir, "batch_*.parquet")
      if (
        length(list.files(ctry_tmp_dir, pattern = "^batch_.*\\.parquet$")) == 0
      ) {
        message(sprintf("    No data produced for %s.", label))
        return(invisible(NULL))
      }

      # All variables are written together in a single partitioned COPY so
      # their fate is atomic: an error partway through (or a kill) leaves
      # every partition equally corrupted/unreadable, and nothing is moved
      # into place or recorded, so the file is redone on retry.
      # With separate sequential COPY statements per variable, the first
      # variable could finish and close out cleanly while later ones
      # inherited all the risk of anything going wrong afterward, so they
      # would systematically lag/fail more often even though nothing about
      # them individually was slower or more error-prone. (Originally
      # observed with ERA5's t2m/tp pair; the same reasoning applies to any
      # variable list.)
      partitioned_dir <- file.path(ctry_tmp_dir, "final_partitioned")
      unlink(partitioned_dir, recursive = TRUE)

      # Single-threaded for this write only (the batch loop above keeps
      # full parallelism) so PARTITION_BY writes exactly one file per
      # variable instead of splitting each partition across one file per
      # thread.
      # No ORDER BY here: nothing downstream requires pre-sorted output
      # (example_query_db.R sorts itself when it needs to), and a global
      # sort over a large country's full long-format output is expensive —
      # confirmed in practice: Egypt (7.5k clusters) alone spilled 150GB+
      # to disk sorting here, and India (58k clusters) would have made
      # this unrunnable on available disk.
      DBI::dbExecute(con, "SET threads=1")
      DBI::dbExecute(
        con,
        sprintf(
          "COPY (
             SELECT country, DHSID, file_source, date, stat, value, variable
             FROM read_parquet('%s')
           ) TO '%s' (FORMAT PARQUET, COMPRESSION 'zstd', PARTITION_BY (variable), OVERWRITE_OR_IGNORE true)",
          batch_files_glob,
          partitioned_dir
        )
      )

      # Each file goes to a temporary name in the table folder first, then
      # into place, then into the manifest: a file is recorded only once
      # complete. Coverage tables are written before, as they are not
      # tracked by the manifest.
      n_clusters <- ctry_map |>
        group_by(unit = file_source) |>
        summarise(n = n_distinct(DHSID), .groups = "drop") |>
        mutate(date_from = item$date_from, date_to = item$date_to)
      for (var in item_vars) {
        DBI::dbExecute(
          con,
          sprintf(
            "COPY (
               SELECT country, DHSID, file_source, date, coverage
               FROM read_parquet('%s')
               WHERE variable = '%s'
               ORDER BY DHSID, date
             ) TO '%s' (FORMAT PARQUET, COMPRESSION 'zstd')",
            file.path(ctry_tmp_dir, "coverage_*.parquet"),
            var,
            coverage_out_path(var, ctry, tag)
          )
        )

        tbl <- tables[tables$table == variable_subfolder(var), ]
        rel_path <- work_file(tbl, ctry, tag)
        out_path <- file.path(out_base, rel_path)
        part_files <- list.files(
          file.path(partitioned_dir, paste0("variable=", var)),
          full.names = TRUE
        )
        if (length(part_files) != 1) {
          stop(sprintf(
            "expected exactly 1 partition file for %s/%s, found %d",
            label,
            var,
            length(part_files)
          ))
        }
        tmp_out <- file.path(dirname(out_path), paste0(".tmp_", basename(out_path)))
        move_into_place(part_files[1], tmp_out)
        move_into_place(tmp_out, out_path)
        record_segment(
          table = tbl$table,
          file = rel_path,
          country = ctry,
          coverage = n_clusters
        )
      }

      unlink(ctry_tmp_dir, recursive = TRUE)
      message(sprintf(
        "    Written and recorded %s",
        paste(
          basename(work_file(
            tables[tables$table %in% variable_subfolder(item_vars), ],
            ctry,
            tag
          )),
          collapse = ", "
        )
      ))
    },
    error = function(e) {
      # A single country's failure (e.g. disk full during a large join)
      # must not take down the whole future_lapply run or other in-flight
      # workers - log it and move on, same as the missing-files case above.
      message(sprintf(
        "    ERROR processing %s: %s",
        label,
        conditionMessage(e)
      ))
      writeLines(
        c(
          paste0("file: ", label),
          paste0("error: ", conditionMessage(e)),
          paste0("timestamp: ", format(Sys.time(), "%Y-%m-%d %H:%M:%S")),
          "---"
        ),
        file.path(join_log_dir, "failed", paste0(label, "_error.log"))
      )
      invisible(NULL)
    }
  )
})

message("Join and aggregation complete.")
message(sprintf("END %s", Sys.time()))
