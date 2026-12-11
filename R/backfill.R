# File: R/backfill.R
# Batch backfill of kline (OHLCV) data across multiple symbols and timeframes,
# with CSV-based resume support. The resume point (the last stored candle per
# symbol and timeframe) is either read from the CSV by binance_read_klines_resume()
# or supplied by the caller through the `resume` argument, which skips that read.

#' Read the Resume Point of a Kline CSV
#'
#' Reads a kline CSV written by [binance_backfill_klines()] and returns, for
#' every `(symbol, timeframe)` pair in it, the open time of the last stored
#' candle: the point a backfill resumes from. This is the read
#' [binance_backfill_klines()] performs when it is not handed a `resume` table,
#' exposed so a caller that keeps its own record of the resume point can fall
#' back to the authoritative answer and compare the two.
#'
#' The read is strict. A file that is empty, whose last line was cut short (it
#' does not end with a newline), that `data.table::fread()` cannot read in full
#' (a malformed line, or two lines glued together by an append onto a cut-short
#' one), or whose datetimes do not parse raises a `binance_resume_error` instead
#' of returning a short answer. A short answer would make a backfill believe
#' history was missing and fetch and append it again as duplicates.
#'
#' @param file (scalar<character>) path to a CSV written by
#'   [binance_backfill_klines()].
#'
#' @return (data.table) one row per `(symbol, timeframe)` pair found in the file,
#'   zero rows when the file holds a header only, with columns:
#'   - symbol (character) trading pair symbol.
#'   - timeframe (character) candle timeframe.
#'   - last_dt (POSIXct) open time, in UTC, of the last stored candle.
#'
#' @importFrom lubridate as_datetime
#' @export
#'
#' @examples
#' \dontrun{
#' binance_read_klines_resume("my_klines.csv")
#' }
binance_read_klines_resume <- function(file) {
  assert_args_binance_read_klines_resume(file)
  if (!file.exists(file)) {
    return(abort_binance_resume_error(
      sprintf("Kline CSV '%s' does not exist.", file),
      file = file,
      reason = "missing_file"
    ))
  }
  size <- file.size(file)
  if (size == 0) {
    return(abort_binance_resume_error(
      sprintf("Kline CSV '%s' is empty (zero bytes): not even a header line was written.", file),
      file = file,
      reason = "empty_file"
    ))
  }
  if (!klines_file_ends_with_newline(file, size)) {
    return(abort_binance_resume_error(
      sprintf(
        paste0(
          "Kline CSV '%s' does not end with a newline: its last line was cut short. ",
          "Appending to it would glue the next row onto the fragment."
        ),
        file
      ),
      file = file,
      reason = "torn_final_line"
    ))
  }

  # Both an error and a warning are refused: data.table::fread() reports a glued
  # or malformed line only as a warning ("Stopped early on line ...") and then
  # returns every row before it, which is a short answer that looks complete.
  #
  # A warning is RECORDED and MUFFLED, then raised once fread() has returned. It
  # must not be turned into an error from inside the handler: that unwinds out of
  # fread()'s C code before it has released its memory-mapped file, and every later
  # fread() in the same R session then reads the wrong bytes. A sweep that
  # quarantines one bad file and carries on would feed garbage to the next symbol.
  fread_warnings <- character(0)
  existing <- tryCatch(
    withCallingHandlers(
      data.table::fread(file, select = c("symbol", "timeframe", "datetime")),
      warning = function(w) {
        fread_warnings <<- c(fread_warnings, conditionMessage(w))
        invokeRestart("muffleWarning")
      }
    ),
    error = function(e) {
      return(abort_binance_resume_error(
        sprintf("Kline CSV '%s' could not be read: %s", file, conditionMessage(e)),
        file = file,
        reason = "unreadable"
      ))
    }
  )
  if (length(fread_warnings) > 0L) {
    return(abort_binance_resume_error(
      sprintf("Kline CSV '%s' could not be read in full: %s", file, paste(fread_warnings, collapse = " | ")),
      file = file,
      reason = "unreadable"
    ))
  }

  resume <- empty_dt_klines_resume()
  if (nrow(existing) > 0L) {
    if (!is.character(existing$symbol) || !is.character(existing$timeframe)) {
      return(abort_binance_resume_error(
        sprintf("Kline CSV '%s' has a symbol or timeframe column that is not text.", file),
        file = file,
        reason = "schema_drift"
      ))
    }
    if (anyNA(existing$symbol) || anyNA(existing$timeframe) || !inherits(existing$datetime, "POSIXct")) {
      return(abort_binance_resume_error(
        sprintf("Kline CSV '%s' has a blank symbol or timeframe, or a datetime that does not parse.", file),
        file = file,
        reason = "datetime_unparsed"
      ))
    }
    if (anyNA(existing$datetime)) {
      return(abort_binance_resume_error(
        sprintf("Kline CSV '%s' has a blank datetime.", file),
        file = file,
        reason = "datetime_unparsed"
      ))
    }
    existing[, datetime := lubridate::as_datetime(datetime, tz = "UTC")]
    resume <- existing[, .(last_dt = max(datetime)), by = .(symbol, timeframe)]
  }
  return(assert_return_binance_read_klines_resume(resume[]))
}

# Does the file end with a newline byte? Reads one byte, however large the file.
#' @param file (scalar<character>) path to a non-empty file.
#' @param size (scalar<numeric in [1, Inf[>) the file's size in bytes.
#' @return (scalar<logical>) `TRUE` when the last byte is a line feed.
#' @keywords internal
#' @noassert
#' @noRd
klines_file_ends_with_newline <- function(file, size) {
  con <- base::file(file, open = "rb")
  on.exit(close(con), add = TRUE)
  seek(con, where = size - 1, origin = "start", rw = "read")
  return(identical(readBin(con, what = "raw", n = 1L), as.raw(10L)))
}

# The typed zero-row resume table: the shape binance_read_klines_resume() returns
# for a file that holds a header only.
#' @keywords internal
#' @noRd
#' @noassert
empty_dt_klines_resume <- function() {
  return(data.table::data.table(
    symbol = character(0),
    timeframe = character(0),
    last_dt = lubridate::as_datetime(numeric(0), tz = "UTC")
  ))
}

#' Backfill Binance Kline Data to CSV
#'
#' Downloads historical OHLCV candlestick data for one or more trading pairs and
#' timeframes, writing results incrementally to a CSV file. Supports resuming
#' from a partially completed backfill by reading the existing file and skipping
#' symbol-timeframe combinations that are already up to date.
#'
#' Reading the existing file to find the resume point scans every byte of it,
#' which is costly for a large file visited often. A caller that already knows
#' the last stored candle per symbol and timeframe can pass it as `resume` and the
#' file is not read at all. Without `resume` the file is read with
#' [binance_read_klines_resume()], which raises a `binance_resume_error` for a
#' file it cannot trust (empty, cut short, malformed or glued lines) instead of
#' silently treating it as having no history, which used to re-fetch and append a
#' whole year as duplicates.
#'
#' Only **closed** candles are persisted: the candle still forming at the live
#' edge (one whose `close_time` is in the future) is dropped before writing, so
#' a half-built candle is never stored. Because resume advances past the last
#' stored candle, an unclosed candle written once would never be refreshed to
#' its final values — dropping it means the next run re-fetches and completes
#' it. Closed historical candles are unaffected.
#'
#' @param symbols (character) trading pair symbols (e.g.,
#'   `c("BTCUSDT", "ETHUSDT")`). Must not be NULL or empty.
#' @param timeframes (character) candle timeframes (e.g., `c("1d", "1h")`).
#'   Valid values: `"1s"`, `"1m"`, `"3m"`, `"5m"`, `"15m"`, `"30m"`, `"1h"`,
#'   `"2h"`, `"4h"`, `"6h"`, `"8h"`, `"12h"`, `"1d"`, `"3d"`, `"1w"`, `"1M"`.
#' @param from (scalar<POSIXct> | scalar<numeric>) start of the backfill window.
#'   Defaults to one year ago. Values before `"2017-07-01"` (or `-Inf`) are
#'   clamped to `"2017-07-01"` since Binance data does not exist before that date.
#' @param to (scalar<POSIXct> | scalar<numeric>) end of the backfill window.
#'   Defaults to current time. `Inf` is replaced with current time.
#' @param file (scalar<character>) path to the output CSV file. Data is appended
#'   incrementally so progress is saved even if the process is interrupted.
#' @param base_url (scalar<character>) Binance API base URL.
#' @param sleep (scalar<numeric in [0, Inf[>) seconds to sleep between each
#'   symbol-timeframe combination to respect rate limits.
#' @param verbose (scalar<logical>) if `TRUE`, prints progress messages via [rlang::inform()].
#' @param timeout (scalar<numeric in ]0, Inf[> | scalar<integer in [1, Inf[>)
#'   per-request timeout in seconds — a whole number or a decimal is accepted. A
#'   deep backfill issues hundreds of sequential page requests, so a single slow
#'   response should not abort the combo; this bounds each attempt before
#'   `max_tries` retries it. Default `30`.
#' @param max_tries (scalar<count in [1, Inf[>) retry each page request up to
#'   this many times with backoff on a transient failure (timeout, dropped
#'   connection, 5xx, 429). Without it, one timeout mid-history truncates the
#'   file. Backfill is an idempotent GET, so retrying is always safe. Default `5`.
#' @param resume (data.table | NULL) the last stored candle per symbol and
#'   timeframe, supplied by a caller that keeps its own record of it; when given,
#'   `file` is not read to find the resume point. `NULL` (default) reads `file`
#'   with [binance_read_klines_resume()], exactly as before. A combination absent
#'   from the table is fetched from `from`. Columns:
#'   - symbol (character) trading pair symbol.
#'   - timeframe (character) candle timeframe.
#'   - last_dt (POSIXct) open time of the last stored candle.
#' @noassert symbols
#'
#' @return (scalar<character>) the file path (invisibly).
#'
#'   Per-combo failures are surfaced as warnings during the run (one
#'   `rlang::warn()` per failed `(symbol, timeframe)` pair, with the
#'   underlying error message). After the loop, if any combinations
#'   failed, a final summary warning lists the count and the affected
#'   pairs. No failure data is hidden on the return value.
#'
#' @importFrom httr2 req_perform
#' @importFrom lubridate as_datetime now
#' @importFrom rlang abort inform warn
#' @export
#'
#' @examples
#' \dontrun{
#' binance_backfill_klines(
#'   symbols = c("BTCUSDT", "ETHUSDT"),
#'   timeframes = c("1d", "1h"),
#'   from = lubridate::as_datetime("2020-01-01"),
#'   file = "my_klines.csv"
#' )
#' }
binance_backfill_klines <- function(
  symbols,
  timeframes = "1d",
  from = lubridate::now("UTC") - lubridate::ddays(365),
  to = lubridate::now("UTC"),
  file = "binance_klines.csv",
  base_url = "https://api.binance.com",
  sleep = 0.3,
  verbose = TRUE,
  timeout = 30,
  max_tries = 5L,
  resume = NULL
) {
  # --- Input validation ---
  assert_args_binance_backfill_klines(
    timeframes,
    from,
    to,
    file,
    base_url,
    sleep,
    verbose,
    timeout,
    max_tries,
    resume
  )
  if (is.null(symbols) || length(symbols) == 0L) {
    abort_binance_validation_error("`symbols` must be a non-empty character vector of trading pairs.")
  }
  # The contract above checks the table's columns and types; two rows for one pair
  # would make the match below pick one of them arbitrarily, so refuse that here.
  if (!is.null(resume) && anyDuplicated(resume, by = c("symbol", "timeframe")) > 0L) {
    abort_binance_validation_error("`resume` must hold at most one row per `(symbol, timeframe)` pair.")
  }

  # Clamp from / to
  binance_epoch <- lubridate::as_datetime("2017-07-01", tz = "UTC")

  if (is.infinite(from) && from < 0) {
    from <- binance_epoch
  } else {
    from <- lubridate::as_datetime(from, tz = "UTC")
    if (from < binance_epoch) {
      from <- binance_epoch
    }
  }

  if (is.infinite(to) && to > 0) {
    to <- lubridate::now("UTC")
  } else {
    to <- lubridate::as_datetime(to, tz = "UTC")
  }

  # --- Resume support: the supplied table, else read the existing file ---
  # A read that cannot be trusted raises a binance_resume_error out of this call
  # (before any request is sent or any byte appended); it is never swallowed into
  # "no resume", which would re-fetch the whole window and append it as duplicates.
  if (is.null(resume) && file.exists(file)) {
    resume <- binance_read_klines_resume(file)
  }

  # --- Sync request function closure ---
  # Retry each page with backoff so a single transient timeout (common on the
  # 500+ page 1m fetches, especially through a VPN) does not truncate the file.
  sync_req_fn <- function(endpoint, method = "GET", query = list(), auth = FALSE, .parser = identity, ...) {
    return(binance_build_request(
      base_url = base_url,
      endpoint = endpoint,
      method = method,
      query = query,
      body = NULL,
      keys = NULL,
      .perform = httr2::req_perform,
      .parser = .parser,
      is_async = FALSE,
      timeout = timeout,
      max_tries = max_tries
    ))
  }

  # --- Build combo grid ---
  combos <- expand.grid(
    symbol = symbols,
    timeframe = timeframes,
    stringsAsFactors = FALSE
  )
  total <- nrow(combos)

  failures <- list()
  file_exists <- file.exists(file)

  for (i in seq_len(total)) {
    sym <- combos$symbol[i]
    intv <- combos$timeframe[i]

    # Determine effective from for this combo
    combo_from <- from
    resumed_from <- NULL

    if (!is.null(resume)) {
      match_row <- resume[symbol == sym & timeframe == intv]
      if (nrow(match_row) > 0L) {
        last_dt <- match_row$last_dt[1L]
        if (last_dt >= to) {
          if (verbose) {
            rlang::inform(sprintf("[%d/%d] %s %s: skipped (already up to date)", i, total, sym, intv))
          }
          next
        }
        combo_from <- last_dt + 1 # Offset by 1 second to avoid re-fetching the last candle
        resumed_from <- last_dt
      }
    }

    # Write each page as it arrives, so a crash loses at most one page and never
    # re-requests a completed page. Drop the candle still forming at the live edge
    # (close_time in the future): persisting it would store a half-built candle
    # that resume then skips over (resume advances past the last stored
    # datetime), so it would never be refreshed to its final values. Keeping only
    # closed candles means the next run re-fetches and completes it. Closed
    # historical candles are unaffected — including ones that straddle a past `to`.
    combo_rows <- 0L
    write_page <- function(page) {
      page <- page[close_time <= lubridate::now("UTC")]
      if (nrow(page) == 0L) {
        return(invisible(NULL))
      }
      page[, symbol := sym]
      page[, timeframe := intv]
      if (!file_exists) {
        data.table::fwrite(page, file, append = FALSE)
        file_exists <<- TRUE
      } else {
        data.table::fwrite(page, file, append = TRUE)
      }
      combo_rows <<- combo_rows + nrow(page)
      return(invisible(NULL))
    }

    ok <- tryCatch(
      {
        binance_fetch_klines(
          symbol = sym,
          timeframe = intv,
          from = combo_from,
          to = to,
          .req_fn = sync_req_fn,
          is_async = FALSE,
          on_page = write_page
        )
        TRUE
      },
      error = function(e) {
        failures[[length(failures) + 1L]] <<- data.table::data.table(
          symbol = sym,
          timeframe = intv,
          error = conditionMessage(e)
        )
        rlang::warn(sprintf("[%d/%d] %s %s: FAILED - %s", i, total, sym, intv, conditionMessage(e)))
        return(FALSE)
      }
    )

    if (isTRUE(ok) && verbose) {
      msg <- sprintf("[%d/%d] %s %s: %d rows", i, total, sym, intv, combo_rows)
      if (!is.null(resumed_from)) {
        msg <- paste0(msg, sprintf(" (resumed from %s)", format(resumed_from, "%Y-%m-%d")))
      }
      rlang::inform(msg)
    }

    if (i < total) {
      Sys.sleep(sleep)
    }
  }

  # --- Final summary warning if anything failed ---
  if (length(failures) > 0L) {
    failed_dt <- data.table::rbindlist(failures)
    pairs <- paste(
      sprintf("%s/%s", failed_dt$symbol, failed_dt$timeframe),
      collapse = ", "
    )
    rlang::warn(sprintf(
      "binance_backfill_klines: %d of %d (symbol, timeframe) combinations failed: %s",
      nrow(failed_dt),
      total,
      pairs
    ))
  }

  return(invisible(assert_return_binance_backfill_klines(file)))
}
