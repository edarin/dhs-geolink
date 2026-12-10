# Ethiopia and Nepal DHS surveys record child date of birth (b3 month/year,
# b17 day) using local calendars rather than the Gregorian calendar assumed
# everywhere else in the pipeline (see DATE '1899-12-31' + b18 in
# scripts/03_extract_summarise/insert_br_dob_exposure.R). b18, as delivered
# by DHS, is computed straight from the raw b3/b17 digits using the
# standard (Gregorian) Century Day Code arithmetic, so for these two
# countries it is NOT a valid Gregorian day count. These functions
# reconstruct the true Gregorian birth_date from b3 + b17 so a corrected
# b18 (true CDC, day 1 = 1900-01-01) can be substituted before the rest of
# the pipeline ever sees it.
#
# Findings behind this (verified against cached raw BR files for
# ET2016DHS/ET2019DHS/ET2024DHS and NP2016DHS/NP2022DHS, cross-checked
# against each survey's own fieldwork dates via v008, see conversation/PR
# for the full derivation):
#
# Ethiopia: b3/b17 encode the day of birth with the month and day already
# in Gregorian terms (max day-of-month per raw month bucket matches the
# real Gregorian month-length table exactly - Feb tops out at 29, Apr/Jun
# /Sep/Nov at 30, the rest at 31), but the year is the Ethiopian calendar
# year. Empirically (checked against v008-derived interview dates, zero
# out-of-bounds births across ET2016DHS/ET2019DHS), true_year = b3_year + 7
# for the overwhelming majority of records - i.e. this is NOT a full
# Ethiopian<->Gregorian calendar conversion (a month-dependent +7/+8 split
# around the September new year produced hundreds of after-the-fact births
# when tried); it is a fixed 7-year label shift, with one narrow exception:
# 29 Feb only exists when (b3_year + 7) happens to be a leap year, so some
# genuine leap-day births need +8 instead (see convert_ethiopian_cdc()).
# A newer survey (ET2024DHS) already reports true Gregorian dates and must
# NOT have this shift applied - see needs_ethiopian_correction().
#
# Nepal: b3/b17 are genuine Bikram Sambat (BS) calendar values (day goes up
# to 32, impossible in any Gregorian month, and matches known irregular BS
# month lengths), so they need a real calendar conversion, not a constant
# offset. BS month lengths are set by Nepal's calendar authority and don't
# follow a formula, so this uses the same year -> 12 month-lengths lookup
# table used by widely-used open-source BS<->AD converters, e.g.
# https://github.com/sbmdkl/nepali-date-converter (src/config.ts, BS 1978
# -2099, epoch 1978-01-01 BS = 1921-04-13 AD). Validated with zero
# out-of-bounds births and zero conversion failures across
# NP2016DHS/NP2022DHS.

cdc_epoch <- as.Date("1899-12-31")

date_to_cdc <- function(date) {
  as.integer(date - cdc_epoch)
}

#' Convert a Date into a DHS Century Month Code
cmc_from_date <- function(date) {
  (as.integer(format(date, "%Y")) - 1900) * 12 + as.integer(format(date, "%m"))
}

#' Decode a DHS Century Month Code into year/month
#'
#' @param cmc Numeric vector of CMC values (e.g. b3).
#' @return A list with integer vectors `year` (1900 + ...) and `month` (1-12).
decode_cmc <- function(cmc) {
  year <- 1900 + (cmc - 1) %/% 12
  month <- cmc - (year - 1900) * 12
  list(year = year, month = month)
}

#' Does this survey need the Ethiopian calendar-year correction?
#'
#' Ethiopian DHS surveys up to and including 2019 label b3's year using the
#' Ethiopian calendar (~7-8 years behind Gregorian); ET2024DHS switched to
#' reporting true Gregorian dates. Detect this per survey rather than
#' hardcoding a survey list, by comparing the year b3 decodes to against
#' the survey's own (Gregorian) SurveyYear: if it's off by more than a
#' couple of years, it's Ethiopian-calendar-labelled and needs correction.
#'
#' @param b3 Numeric vector of child DOB CMCs for one SurveyId.
#' @param survey_year Integer scalar, the survey's Gregorian SurveyYear.
needs_ethiopian_correction <- function(b3, survey_year) {
  yr <- decode_cmc(b3)$year
  (survey_year - max(yr, na.rm = TRUE)) > 3
}

# Ethiopian-year b3 labels are 7 (Gregorian) years behind - see
# ethiopian_hybrid_to_date() - so a month-only CMC correction (no day
# available, e.g. every pre-2016 ET survey) is just this many months.
ethiopian_cmc_shift <- 7L * 12L

#' Reconstruct the true Gregorian date behind Ethiopia's hybrid (Ethiopian
#' year / Gregorian month+day) b3+b17 encoding.
#'
#' The +7 label shift is correct for ~99.9% of records, but 29 February
#' only exists when (b3_year + 7) happens to be a leap year - and roughly
#' 1 in 2,000 births falls on 29 Feb, so a nontrivial number of genuine
#' leap-day births land on a b3_year where +7 is NOT a leap year and +8 is
#' (this happens because the actual Ethiopian leap day precedes the
#' Gregorian one it aligns with, effectively shifting which Gregorian year
#' a late-in-year Ethiopian date falls in). Confirmed against real data:
#' of 46 such 29-Feb rows across ET2016DHS/ET2019DHS that +7 alone
#' couldn't place, +8 recovered 45 of them (valid leap year AND before
#' that respondent's own interview date) - these are recoverable, not
#' misreports. So: try +7 first, fall back to +8 only when +7 yields an
#' invalid date; if neither is a valid calendar date, return NA (genuinely
#' rare - 1 record out of ~64,000 in validation, an actual data quality
#' issue rather than a gap in this logic).
#'
#' @param b3 Numeric vector, child DOB CMC (Ethiopian-year-labelled).
#' @param b17 Numeric vector, day of birth (already a true Gregorian day).
#' @return Date vector (NA where neither +7 nor +8 produces a valid date).
ethiopian_hybrid_to_date <- function(b3, b17) {
  decoded <- decode_cmc(b3)
  make_date <- function(year_shift) {
    as.Date(sprintf("%04d-%02d-%02d", decoded$year + year_shift, decoded$month, b17))
  }
  date <- make_date(7)
  fallback <- is.na(date)
  if (any(fallback)) date[fallback] <- make_date(8)[fallback]
  date
}

#' Convert Ethiopia's hybrid b3+b17 into a true Gregorian Century Day Code.
#' See ethiopian_hybrid_to_date() for the derivation and the +7/+8 fallback.
convert_ethiopian_cdc <- function(b3, b17) {
  date_to_cdc(ethiopian_hybrid_to_date(b3, b17))
}

# Nepal (Bikram Sambat) month-length table: BS[[as.character(year)]] is a
# length-12 vector of days in each BS month (Baisakh..Chaitra). Source:
# https://github.com/sbmdkl/nepali-date-converter src/config.ts, BS 1978
# (AD 1921-04-13) - BS 2099. Covers every Nepal DHS survey year with room
# to spare for future surveys.
bs_month_lengths <- list(
  `1978` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 29, 30, 30),
  `1979` = c(31, 31, 32, 32, 31, 30, 30, 29, 30, 29, 30, 30),
  `1980` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 29, 30, 31),
  `1981` = c(31, 31, 31, 32, 31, 31, 29, 30, 30, 29, 30, 30),
  `1982` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 29, 30, 30),
  `1983` = c(31, 31, 32, 32, 31, 30, 30, 29, 30, 29, 30, 30),
  `1984` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 29, 30, 31),
  `1985` = c(31, 31, 31, 32, 31, 31, 29, 30, 30, 29, 30, 30),
  `1986` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 29, 30, 30),
  `1987` = c(31, 32, 31, 32, 31, 30, 30, 29, 30, 29, 30, 30),
  `1988` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 29, 30, 31),
  `1989` = c(31, 31, 31, 32, 31, 31, 30, 29, 30, 29, 30, 30),
  `1990` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 29, 30, 30),
  `1991` = c(31, 32, 31, 32, 31, 30, 30, 29, 30, 29, 30, 30),
  `1992` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 30, 29, 31),
  `1993` = c(31, 31, 31, 32, 31, 31, 30, 29, 30, 29, 30, 30),
  `1994` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 29, 30, 30),
  `1995` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 29, 30, 30),
  `1996` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 30, 29, 31),
  `1997` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 29, 30, 30),
  `1998` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 29, 30, 30),
  `1999` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 29, 30, 31),
  `2000` = c(30, 32, 31, 32, 31, 30, 30, 30, 29, 30, 29, 31),
  `2001` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 29, 30, 30),
  `2002` = c(31, 31, 32, 32, 31, 30, 30, 29, 30, 29, 30, 30),
  `2003` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 29, 30, 31),
  `2004` = c(30, 32, 31, 32, 31, 30, 30, 30, 29, 30, 29, 31),
  `2005` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 29, 30, 30),
  `2006` = c(31, 31, 32, 32, 31, 30, 30, 29, 30, 29, 30, 30),
  `2007` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 29, 30, 31),
  `2008` = c(31, 31, 31, 32, 31, 31, 29, 30, 30, 29, 29, 31),
  `2009` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 29, 30, 30),
  `2010` = c(31, 31, 32, 32, 31, 30, 30, 29, 30, 29, 30, 30),
  `2011` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 29, 30, 31),
  `2012` = c(31, 31, 31, 32, 31, 31, 29, 30, 30, 29, 30, 30),
  `2013` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 29, 30, 30),
  `2014` = c(31, 31, 32, 32, 31, 30, 30, 29, 30, 29, 30, 30),
  `2015` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 29, 30, 31),
  `2016` = c(31, 31, 31, 32, 31, 31, 29, 30, 30, 29, 30, 30),
  `2017` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 29, 30, 30),
  `2018` = c(31, 32, 31, 32, 31, 30, 30, 29, 30, 29, 30, 30),
  `2019` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 30, 29, 31),
  `2020` = c(31, 31, 31, 32, 31, 31, 30, 29, 30, 29, 30, 30),
  `2021` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 29, 30, 30),
  `2022` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 29, 30, 30),
  `2023` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 30, 29, 31),
  `2024` = c(31, 31, 31, 32, 31, 31, 30, 29, 30, 29, 30, 30),
  `2025` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 29, 30, 30),
  `2026` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 29, 30, 31),
  `2027` = c(30, 32, 31, 32, 31, 30, 30, 30, 29, 30, 29, 31),
  `2028` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 29, 30, 30),
  `2029` = c(31, 31, 32, 31, 32, 30, 30, 29, 30, 29, 30, 30),
  `2030` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 29, 30, 31),
  `2031` = c(30, 32, 31, 32, 31, 30, 30, 30, 29, 30, 29, 31),
  `2032` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 29, 30, 30),
  `2033` = c(31, 31, 32, 32, 31, 30, 30, 29, 30, 29, 30, 30),
  `2034` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 29, 30, 31),
  `2035` = c(30, 32, 31, 32, 31, 31, 29, 30, 30, 29, 29, 31),
  `2036` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 29, 30, 30),
  `2037` = c(31, 31, 32, 32, 31, 30, 30, 29, 30, 29, 30, 30),
  `2038` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 29, 30, 31),
  `2039` = c(31, 31, 31, 32, 31, 31, 29, 30, 30, 29, 30, 30),
  `2040` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 29, 30, 30),
  `2041` = c(31, 31, 32, 32, 31, 30, 30, 29, 30, 29, 30, 30),
  `2042` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 29, 30, 31),
  `2043` = c(31, 31, 31, 32, 31, 31, 29, 30, 30, 29, 30, 30),
  `2044` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 29, 30, 30),
  `2045` = c(31, 32, 31, 32, 31, 30, 30, 29, 30, 29, 30, 30),
  `2046` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 29, 30, 31),
  `2047` = c(31, 31, 31, 32, 31, 31, 30, 29, 30, 29, 30, 30),
  `2048` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 29, 30, 30),
  `2049` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 29, 30, 30),
  `2050` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 30, 29, 31),
  `2051` = c(31, 31, 31, 32, 31, 31, 30, 29, 30, 29, 30, 30),
  `2052` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 29, 30, 30),
  `2053` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 29, 30, 30),
  `2054` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 30, 29, 31),
  `2055` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 29, 30, 30),
  `2056` = c(31, 31, 32, 31, 32, 30, 30, 29, 30, 29, 30, 30),
  `2057` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 29, 30, 31),
  `2058` = c(30, 32, 31, 32, 31, 30, 30, 30, 29, 30, 29, 31),
  `2059` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 29, 30, 30),
  `2060` = c(31, 31, 32, 32, 31, 30, 30, 29, 30, 29, 30, 30),
  `2061` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 29, 30, 31),
  `2062` = c(30, 32, 31, 32, 31, 31, 29, 30, 29, 30, 29, 31),
  `2063` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 29, 30, 30),
  `2064` = c(31, 31, 32, 32, 31, 30, 30, 29, 30, 29, 30, 30),
  `2065` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 29, 30, 31),
  `2066` = c(31, 31, 31, 32, 31, 31, 29, 30, 30, 29, 29, 31),
  `2067` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 29, 30, 30),
  `2068` = c(31, 31, 32, 32, 31, 30, 30, 29, 30, 29, 30, 30),
  `2069` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 29, 30, 31),
  `2070` = c(31, 31, 31, 32, 31, 31, 29, 30, 30, 29, 30, 30),
  `2071` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 29, 30, 30),
  `2072` = c(31, 32, 31, 32, 31, 30, 30, 29, 30, 29, 30, 30),
  `2073` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 29, 30, 31),
  `2074` = c(31, 31, 31, 32, 31, 31, 30, 29, 30, 29, 30, 30),
  `2075` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 29, 30, 30),
  `2076` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 29, 30, 30),
  `2077` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 30, 29, 31),
  `2078` = c(31, 31, 31, 32, 31, 31, 30, 29, 30, 29, 30, 30),
  `2079` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 29, 30, 30),
  `2080` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 29, 30, 30),
  `2081` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 30, 29, 31),
  `2082` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 29, 30, 30),
  `2083` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 29, 30, 30),
  `2084` = c(31, 31, 32, 31, 31, 30, 30, 30, 29, 30, 30, 30),
  `2085` = c(31, 32, 31, 32, 30, 31, 30, 30, 29, 30, 30, 30),
  `2086` = c(30, 32, 31, 32, 31, 30, 30, 30, 29, 30, 30, 30),
  `2087` = c(31, 31, 32, 31, 31, 31, 30, 30, 29, 30, 30, 30),
  `2088` = c(30, 31, 32, 32, 30, 31, 30, 30, 29, 30, 30, 30),
  `2089` = c(30, 32, 31, 32, 31, 30, 30, 30, 29, 30, 30, 30),
  `2090` = c(30, 32, 31, 32, 31, 30, 30, 30, 29, 30, 30, 30),
  `2091` = c(31, 31, 32, 31, 31, 31, 30, 30, 29, 30, 30, 30),
  `2092` = c(30, 31, 32, 32, 31, 30, 30, 30, 29, 30, 30, 30),
  `2093` = c(30, 32, 31, 32, 31, 30, 30, 30, 29, 30, 30, 30),
  `2094` = c(31, 31, 32, 31, 31, 30, 30, 30, 29, 30, 30, 30),
  `2095` = c(31, 31, 32, 31, 31, 31, 30, 29, 30, 30, 30, 30),
  `2096` = c(30, 31, 32, 32, 31, 30, 30, 29, 30, 29, 30, 30),
  `2097` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 30, 30, 30),
  `2098` = c(31, 31, 32, 31, 31, 31, 29, 30, 29, 30, 29, 31),
  `2099` = c(31, 32, 31, 32, 31, 30, 30, 30, 29, 29, 30, 31)
)

bs_epoch <- as.Date("1921-04-13") # = 1 Baisakh 1978 BS
bs_min_year <- 1978L

#' Does this Nepal survey need a +100 century adjustment before b3 decodes
#' to a real BS year?
#'
#' Most Nepal surveys label b3's year with the full 4-digit BS year (e.g.
#' 2078), which decode_cmc() reads back correctly. The oldest one
#' (NP1996DHS / NPBR31FL) instead truncated it to the last two digits
#' (v007 reads 52/53, not 2052/2053), so decode_cmc() silently returns a
#' year 100 too low (1953 instead of 2053). Detect this the same way as
#' needs_ethiopian_correction(): a genuine BS year runs ~56-57 years ahead
#' of the (Gregorian) SurveyYear; if the decoded year is way behind
#' SurveyYear instead, it's the truncated 2-digit case and needs +100.
#'
#' @param b3 Numeric vector of child DOB CMCs for one SurveyId.
#' @param survey_year Integer scalar, the survey's Gregorian SurveyYear.
needs_nepal_century_adjustment <- function(b3, survey_year) {
  yr <- decode_cmc(b3)$year
  (max(yr, na.rm = TRUE) - survey_year) < 30
}

#' Convert a Bikram Sambat (Nepal) date to a Gregorian Date.
#'
#' @param year,month,day Numeric vectors: the true (post any +100 century
#'   adjustment - see needs_nepal_century_adjustment()) BS year, decoded
#'   BS month, and day (from b17, or 1 when only b3's month is known).
#' @return Date vector (NA where the year falls outside the embedded
#'   lookup table, or the date is otherwise invalid).
bikram_sambat_to_date <- function(year, month, day) {
  n <- max(length(year), length(month), length(day))
  year <- rep_len(year, n)
  month <- rep_len(month, n)
  day <- rep_len(day, n)
  out <- as.Date(rep(NA_character_, n))
  for (i in seq_len(n)) {
    y <- year[i]
    m <- month[i]
    d <- day[i]
    if (is.na(y) || is.na(m) || is.na(d)) next
    key <- as.character(y)
    if (is.null(bs_month_lengths[[key]]) || m < 1 || m > 12) next
    month_lengths <- bs_month_lengths[[key]]
    if (d < 1 || d > month_lengths[m]) next
    full_years <- if (y > bs_min_year) bs_min_year:(y - 1) else integer(0)
    days_diff <- sum(vapply(full_years, function(yy) sum(bs_month_lengths[[as.character(yy)]]), numeric(1)))
    if (m > 1) days_diff <- days_diff + sum(month_lengths[1:(m - 1)])
    days_diff <- days_diff + (d - 1)
    out[i] <- bs_epoch + days_diff
  }
  out
}

#' Convert a Bikram Sambat (Nepal) date to a Gregorian Century Day Code.
#' See bikram_sambat_to_date() for parameters/derivation.
convert_bikram_sambat_cdc <- function(year, month, day) {
  date_to_cdc(bikram_sambat_to_date(year, month, day))
}
