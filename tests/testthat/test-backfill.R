# tests/testthat/test-backfill.R
# Tests for binance_backfill_klines() with mocked HTTP.

# -- Input Validation --

test_that("backfill rejects NULL symbols", {
  expect_error(
    binance_backfill_klines(symbols = NULL, timeframes = "1d"),
    "non-empty"
  )
})

test_that("backfill rejects empty symbols", {
  expect_error(
    binance_backfill_klines(symbols = character(0), timeframes = "1d"),
    "non-empty"
  )
})

# -- Successful Backfill --

test_that("backfill writes CSV and returns file path", {
  outfile <- tempfile(fileext = ".csv")
  on.exit(unlink(outfile), add = TRUE)

  # Mock the HTTP layer
  kline_data <- mock_klines_data()
  resp <- mock_response(kline_data)
  httr2::local_mocked_responses(function(req) resp)

  result <- binance_backfill_klines(
    symbols = "BTCUSDT",
    timeframes = "1d",
    from = lubridate::as_datetime("2024-10-16", tz = "UTC"),
    to = lubridate::as_datetime("2024-10-17", tz = "UTC"),
    file = outfile,
    sleep = 0,
    verbose = FALSE
  )

  expect_equal(result, outfile)
  expect_true(file.exists(outfile))

  dt <- data.table::fread(outfile)
  expect_true(nrow(dt) > 0L)
  expect_true("symbol" %in% names(dt))
  expect_true("timeframe" %in% names(dt))
  expect_true("datetime" %in% names(dt))
  expect_equal(unique(dt$symbol), "BTCUSDT")
  expect_equal(unique(dt$timeframe), "1d")
})

# -- Resume Support --

test_that("backfill skips completed combos on resume", {
  outfile <- tempfile(fileext = ".csv")
  on.exit(unlink(outfile), add = TRUE)

  # Write a pre-existing CSV with data up to `to`
  existing <- data.table::data.table(
    datetime = "2024-10-17T00:00:00",
    open = 67000,
    high = 67100,
    low = 66900,
    close = 67050,
    volume = 100,
    close_time = "2024-10-17T23:59:59",
    quote_volume = 6700000,
    trades = 500L,
    taker_buy_base_volume = 50,
    taker_buy_quote_volume = 3350000,
    ignore = "0",
    symbol = "BTCUSDT",
    timeframe = "1d"
  )
  data.table::fwrite(existing, outfile)

  captured_urls <- character()
  resp <- mock_response(mock_klines_data())
  httr2::local_mocked_responses(function(req) {
    captured_urls <<- c(captured_urls, req$url)
    return(resp)
  })

  binance_backfill_klines(
    symbols = "BTCUSDT",
    timeframes = "1d",
    from = lubridate::as_datetime("2024-10-16", tz = "UTC"),
    to = lubridate::as_datetime("2024-10-17", tz = "UTC"),
    file = outfile,
    sleep = 0,
    verbose = FALSE
  )

  # Should have been skipped (already up to date), so no HTTP requests
  expect_equal(length(captured_urls), 0L)
})

# -- Resume point: supplied by the caller (no file read) --

# A synthetic kline CSV in the exact shape binance_backfill_klines() writes: one
# row per (symbol, timeframe, datetime). `rows` is a data.table of those three.
write_klines_csv <- function(file, rows) {
  dt <- data.table::data.table(
    datetime = lubridate::as_datetime(rows$datetime, tz = "UTC"),
    open = 100,
    high = 110,
    low = 90,
    close = 105,
    volume = 1000,
    close_time = lubridate::as_datetime(rows$datetime, tz = "UTC") + 86399.999,
    quote_volume = 105000,
    trades = 500L,
    taker_buy_base_volume = 600,
    taker_buy_quote_volume = 63000,
    ignore = "0",
    symbol = rows$symbol,
    timeframe = rows$timeframe
  )
  data.table::fwrite(dt, file)
  return(invisible(file))
}

resume_table <- function(symbol, timeframe, last_dt) {
  return(data.table::data.table(
    symbol = symbol,
    timeframe = timeframe,
    last_dt = lubridate::as_datetime(last_dt, tz = "UTC")
  ))
}

test_that("a supplied resume table is used and the file is not read", {
  outfile <- tempfile(fileext = ".csv")
  on.exit(unlink(outfile), add = TRUE)
  # A file that binance_read_klines_resume() would refuse: reading it raises. The
  # call succeeding with no request sent proves the supplied table replaced the read.
  writeLines("this is not a kline csv", outfile)

  captured_urls <- character()
  httr2::local_mocked_responses(function(req) {
    captured_urls <<- c(captured_urls, req$url)
    return(mock_response(mock_klines_data()))
  })

  expect_no_error(
    binance_backfill_klines(
      symbols = "BTCUSDT",
      timeframes = "1d",
      from = lubridate::as_datetime("2024-10-16", tz = "UTC"),
      to = lubridate::as_datetime("2024-10-17", tz = "UTC"),
      file = outfile,
      sleep = 0,
      verbose = FALSE,
      resume = resume_table("BTCUSDT", "1d", "2024-10-17")
    )
  )
  expect_length(captured_urls, 0L)
})

test_that("a supplied resume table sets where each combination resumes from", {
  outfile <- tempfile(fileext = ".csv")
  on.exit(unlink(outfile), add = TRUE)

  captured_urls <- character()
  httr2::local_mocked_responses(function(req) {
    captured_urls <<- c(captured_urls, req$url)
    return(mock_response(list()))
  })

  binance_backfill_klines(
    symbols = "BTCUSDT",
    timeframes = c("1d", "1h"),
    from = lubridate::as_datetime("2024-01-01", tz = "UTC"),
    to = lubridate::as_datetime("2024-10-17", tz = "UTC"),
    file = outfile,
    sleep = 0,
    verbose = FALSE,
    resume = resume_table("BTCUSDT", "1d", "2024-10-10 00:00:00")
  )

  # 1d resumes one second after the stored candle; 1h has no entry and starts at `from`.
  start_ms <- function(url) {
    return(as.numeric(sub(".*startTime=([0-9]+).*", "\\1", url)))
  }
  d1 <- captured_urls[grepl("interval=1d", captured_urls, fixed = TRUE)]
  h1 <- captured_urls[grepl("interval=1h", captured_urls, fixed = TRUE)]
  expect_equal(start_ms(d1[[1L]]), as.numeric(lubridate::as_datetime("2024-10-10 00:00:01", tz = "UTC")) * 1000)
  expect_equal(start_ms(h1[[1L]]), as.numeric(lubridate::as_datetime("2024-01-01", tz = "UTC")) * 1000)
})

test_that("a supplied resume table with two rows for one pair is refused", {
  outfile <- tempfile(fileext = ".csv")
  dup <- resume_table(c("BTCUSDT", "BTCUSDT"), c("1d", "1d"), c("2024-10-10", "2024-10-11"))
  expect_error(
    binance_backfill_klines(
      symbols = "BTCUSDT",
      timeframes = "1d",
      from = lubridate::as_datetime("2024-10-16", tz = "UTC"),
      to = lubridate::as_datetime("2024-10-17", tz = "UTC"),
      file = outfile,
      sleep = 0,
      verbose = FALSE,
      resume = dup
    ),
    class = "binance_validation_error"
  )
})

test_that("a supplied resume table with a text last_dt is refused by the contract", {
  bad <- data.table::data.table(symbol = "BTCUSDT", timeframe = "1d", last_dt = "2024-10-10")
  expect_error(
    binance_backfill_klines(
      symbols = "BTCUSDT",
      timeframes = "1d",
      file = tempfile(fileext = ".csv"),
      sleep = 0,
      verbose = FALSE,
      resume = bad
    )
  )
})

test_that("a supplied resume table is equivalent to the file read it replaces", {
  outfile <- tempfile(fileext = ".csv")
  on.exit(unlink(outfile), add = TRUE)
  write_klines_csv(
    outfile,
    data.table::data.table(
      datetime = c("2024-10-15", "2024-10-16", "2024-10-16"),
      symbol = "BTCUSDT",
      timeframe = c("1d", "1d", "1h")
    )
  )
  from_file <- binance_read_klines_resume(outfile)
  expect_equal(from_file[order(timeframe)]$last_dt, lubridate::as_datetime(c("2024-10-16", "2024-10-16"), tz = "UTC"))

  seen <- function(resume) {
    captured_urls <- character()
    httr2::local_mocked_responses(function(req) {
      captured_urls <<- c(captured_urls, req$url)
      return(mock_response(list()))
    })
    binance_backfill_klines(
      symbols = "BTCUSDT",
      timeframes = c("1d", "1h", "4h"),
      from = lubridate::as_datetime("2024-01-01", tz = "UTC"),
      to = lubridate::as_datetime("2024-10-17", tz = "UTC"),
      file = outfile,
      sleep = 0,
      verbose = FALSE,
      resume = resume
    )
    return(captured_urls)
  }
  expect_identical(seen(NULL), seen(from_file))
})

# -- Resume point: the read from the file is strict and loud --

test_that("binance_read_klines_resume returns the last candle per symbol and timeframe", {
  outfile <- tempfile(fileext = ".csv")
  on.exit(unlink(outfile), add = TRUE)
  write_klines_csv(
    outfile,
    data.table::data.table(
      datetime = c("2024-10-14", "2024-10-16", "2024-10-15", "2024-10-17"),
      symbol = c("BTCUSDT", "BTCUSDT", "BTCUSDT", "ETHUSDT"),
      timeframe = c("1d", "1d", "1h", "1d")
    )
  )
  got <- binance_read_klines_resume(outfile)
  data.table::setorder(got, symbol, timeframe)
  expect_identical(names(got), c("symbol", "timeframe", "last_dt"))
  expect_identical(got$symbol, c("BTCUSDT", "BTCUSDT", "ETHUSDT"))
  expect_identical(got$timeframe, c("1d", "1h", "1d"))
  expect_equal(
    got$last_dt,
    lubridate::as_datetime(c("2024-10-16", "2024-10-15", "2024-10-17"), tz = "UTC")
  )
})

test_that("binance_read_klines_resume returns a typed zero-row table for a header-only file", {
  outfile <- tempfile(fileext = ".csv")
  on.exit(unlink(outfile), add = TRUE)
  writeLines(
    paste0(
      "datetime,open,high,low,close,volume,close_time,quote_volume,trades,",
      "taker_buy_base_volume,taker_buy_quote_volume,ignore,symbol,timeframe"
    ),
    outfile
  )
  got <- binance_read_klines_resume(outfile)
  expect_identical(nrow(got), 0L)
  expect_identical(names(got), c("symbol", "timeframe", "last_dt"))
  expect_s3_class(got$last_dt, "POSIXct")
})

# One case per way the file can be untrustworthy. Each must raise a classed
# condition naming the reason; none may degrade to "no resume".
resume_read_failures <- list(
  empty_file = function(f) {
    file.create(f)
    return(invisible(f))
  },
  torn_final_line = function(f) {
    write_klines_csv(f, data.table::data.table(datetime = "2024-10-16", symbol = "BTCUSDT", timeframe = "1d"))
    cat("2024-10-17T00:00:00Z,100,110,90,105,1000,2024-10-17T23:59:59.999Z,10", file = f, append = TRUE)
    return(invisible(f))
  },
  unreadable_glued = function(f) {
    write_klines_csv(f, data.table::data.table(datetime = "2024-10-16", symbol = "BTCUSDT", timeframe = "1d"))
    # A fragment with no newline, then a later append that glued onto it.
    cat("2024-10-17T00:00:00Z,100,110", file = f, append = TRUE)
    cat(
      "2024-10-18T00:00:00Z,100,110,90,105,1000,2024-10-18T23:59:59.999Z,1,2,3,4,0,BTCUSDT,1d\n",
      file = f,
      append = TRUE
    )
    return(invisible(f))
  },
  unreadable_garbage = function(f) {
    writeLines(c("a,b,c", "1,2,3"), f)
    return(invisible(f))
  }
)

for (case in names(resume_read_failures)) {
  test_that(sprintf("an untrustworthy file (%s) raises binance_resume_error rather than meaning no resume", case), {
    outfile <- tempfile(fileext = ".csv")
    on.exit(unlink(outfile), add = TRUE)
    resume_read_failures[[case]](outfile)
    bytes_before <- file.size(outfile)

    err <- tryCatch(binance_read_klines_resume(outfile), error = function(e) e)
    expect_s3_class(err, "binance_resume_error")
    expect_s3_class(err, "binance_error")
    expect_identical(err[["file"]], outfile)
    expect_true(is.character(err[["reason"]]) && nzchar(err[["reason"]]))

    # And the backfill stops before sending a request or appending a byte.
    captured_urls <- character()
    httr2::local_mocked_responses(function(req) {
      captured_urls <<- c(captured_urls, req$url)
      return(mock_response(mock_klines_data()))
    })
    expect_error(
      binance_backfill_klines(
        symbols = "BTCUSDT",
        timeframes = "1d",
        from = lubridate::as_datetime("2024-10-16", tz = "UTC"),
        to = lubridate::as_datetime("2024-10-20", tz = "UTC"),
        file = outfile,
        sleep = 0,
        verbose = FALSE
      ),
      class = "binance_resume_error"
    )
    expect_length(captured_urls, 0L)
    expect_identical(file.size(outfile), bytes_before)
  })
}

test_that("a glued line is reported by the strict read as a read failure naming the line", {
  outfile <- tempfile(fileext = ".csv")
  on.exit(unlink(outfile), add = TRUE)
  writeLines(
    c(
      "datetime,open,symbol,timeframe",
      "2024-10-16T00:00:00Z,1,BTCUSDT,1d",
      "2024-10-17T00:00:00Z,1,BTCUSDT,1d2024-10-18T00:00:00Z,1,BTCUSDT,1d",
      "2024-10-19T00:00:00Z,1,BTCUSDT,1d"
    ),
    outfile
  )
  err <- tryCatch(binance_read_klines_resume(outfile), error = function(e) e)
  expect_s3_class(err, "binance_resume_error")
  expect_identical(err[["reason"]], "unreadable")
  expect_match(conditionMessage(err), "Stopped early on line 3", fixed = TRUE)
})

test_that("a refused read leaves later reads of good files intact", {
  # fread() must be allowed to return before the warning becomes a condition. Turning
  # the warning into an error from inside its handler unwinds out of fread()'s C code
  # and every later fread() in the session then returns the wrong bytes.
  bad <- tempfile(fileext = ".csv")
  good <- tempfile(fileext = ".csv")
  on.exit(unlink(c(bad, good)), add = TRUE)
  writeLines(
    c(
      "datetime,open,symbol,timeframe",
      "2024-10-16T00:00:00Z,1,BTCUSDT,1d",
      "2024-10-17T00:00:00Z,1,BTCUSDT,1d2024-10-18T00:00:00Z,1,BTCUSDT,1d",
      "2024-10-19T00:00:00Z,1,BTCUSDT,1d"
    ),
    bad
  )
  write_klines_csv(good, data.table::data.table(datetime = "2024-10-16", symbol = "ETHUSDT", timeframe = "1h"))
  for (i in 1:3) {
    expect_error(binance_read_klines_resume(bad), class = "binance_resume_error")
    after <- binance_read_klines_resume(good)
    expect_identical(after$symbol, "ETHUSDT")
    expect_identical(after$timeframe, "1h")
    expect_equal(after$last_dt, lubridate::as_datetime("2024-10-16", tz = "UTC"))
    # The plain reader is intact as well, not only this function's own call.
    expect_identical(names(data.table::fread(good))[[1L]], "datetime")
  }
})

test_that("a missing file is refused by the strict read", {
  err <- tryCatch(binance_read_klines_resume(tempfile(fileext = ".csv")), error = function(e) e)
  expect_s3_class(err, "binance_resume_error")
  expect_identical(err[["reason"]], "missing_file")
})

# -- Closed-candle-only persistence --

test_that("backfill drops the still-forming candle at the live edge", {
  outfile <- tempfile(fileext = ".csv")
  on.exit(unlink(outfile), add = TRUE)

  # One closed candle (close_time in the past) and one still forming (close_time
  # in the future). Only the closed one should be written.
  now_ms <- floor(as.numeric(lubridate::now("UTC")) * 1000)
  day_ms <- 86400 * 1000
  closed_open_ms <- now_ms - 3 * day_ms
  closed_close_ms <- now_ms - 2 * day_ms
  forming_open_ms <- now_ms - 1 * day_ms
  forming_close_ms <- now_ms + 1 * day_ms # not yet closed

  kline_data <- list(
    list(
      closed_open_ms,
      "100.0",
      "110.0",
      "90.0",
      "105.0",
      "1000.0",
      closed_close_ms,
      "105000.0",
      500L,
      "600.0",
      "63000.0",
      "0"
    ),
    list(
      forming_open_ms,
      "105.0",
      "115.0",
      "95.0",
      "108.0",
      "800.0",
      forming_close_ms,
      "86400.0",
      400L,
      "500.0",
      "54000.0",
      "0"
    )
  )
  resp <- mock_response(kline_data)
  httr2::local_mocked_responses(function(req) resp)

  binance_backfill_klines(
    symbols = "BTCUSDT",
    timeframes = "1d",
    from = lubridate::as_datetime(closed_open_ms / 1000, tz = "UTC"),
    to = lubridate::now("UTC"),
    file = outfile,
    sleep = 0,
    verbose = FALSE
  )

  dt <- data.table::fread(outfile)
  dt[, close_time := lubridate::as_datetime(close_time, tz = "UTC")]
  expect_equal(nrow(dt), 1L)
  expect_true(all(dt$close_time <= lubridate::now("UTC")))
  expect_equal(dt$close, 105.0)
})

test_that("backfill with only a forming candle writes nothing", {
  outfile <- tempfile(fileext = ".csv")
  on.exit(unlink(outfile), add = TRUE)

  now_ms <- floor(as.numeric(lubridate::now("UTC")) * 1000)
  day_ms <- 86400 * 1000
  kline_data <- list(
    list(
      now_ms - day_ms,
      "105.0",
      "115.0",
      "95.0",
      "108.0",
      "800.0",
      now_ms + day_ms, # close_time in the future
      "86400.0",
      400L,
      "500.0",
      "54000.0",
      "0"
    )
  )
  resp <- mock_response(kline_data)
  httr2::local_mocked_responses(function(req) resp)

  binance_backfill_klines(
    symbols = "BTCUSDT",
    timeframes = "1d",
    from = lubridate::as_datetime((now_ms - day_ms) / 1000, tz = "UTC"),
    to = lubridate::now("UTC"),
    file = outfile,
    sleep = 0,
    verbose = FALSE
  )

  # Nothing closed yet, so no file is created.
  expect_false(file.exists(outfile))
})

# -- from Clamping --

test_that("backfill clamps -Inf from to 2017-07-01", {
  outfile <- tempfile(fileext = ".csv")
  on.exit(unlink(outfile), add = TRUE)

  resp <- mock_response(mock_klines_data())
  httr2::local_mocked_responses(function(req) resp)

  # Should not error with -Inf from
  result <- binance_backfill_klines(
    symbols = "BTCUSDT",
    timeframes = "1d",
    from = -Inf,
    to = lubridate::as_datetime("2017-07-02", tz = "UTC"),
    file = outfile,
    sleep = 0,
    verbose = FALSE
  )

  expect_equal(result, outfile)
})

# -- Error Handling --

test_that("backfill warns per failure and emits a final summary warning", {
  outfile <- tempfile(fileext = ".csv")
  on.exit(unlink(outfile), add = TRUE)

  # Mock HTTP to return an error
  httr2::local_mocked_responses(function(req) {
    return(httr2::response(
      status_code = 500L,
      headers = list(`Content-Type` = "application/json"),
      body = charToRaw("{\"code\": -1000, \"msg\": \"Internal error\"}")
    ))
  })

  warnings_seen <- character(0)
  result <- withCallingHandlers(
    binance_backfill_klines(
      symbols = "BTCUSDT",
      timeframes = "1d",
      from = lubridate::as_datetime("2024-10-16", tz = "UTC"),
      to = lubridate::as_datetime("2024-10-17", tz = "UTC"),
      file = outfile,
      sleep = 0,
      verbose = FALSE
    ),
    warning = function(w) {
      warnings_seen <<- c(warnings_seen, conditionMessage(w))
      invokeRestart("muffleWarning")
    }
  )

  # Per-combo warning fires inside the tryCatch (line 160 of backfill.R)
  expect_true(any(grepl("BTCUSDT", warnings_seen) & grepl("FAILED", warnings_seen)))
  # Final summary warning lists the failure count + combo identifier.
  expect_true(any(grepl("1 of 1", warnings_seen) & grepl("BTCUSDT/1d", warnings_seen)))

  # No hidden state on the return value — it's just the file path.
  expect_type(result, "character")
  expect_null(attr(result, "failures"))
})

# -- Multiple Symbols/Timeframes --

test_that("backfill handles multiple symbol-timeframe combos", {
  outfile <- tempfile(fileext = ".csv")
  on.exit(unlink(outfile), add = TRUE)

  resp <- mock_response(mock_klines_data())
  httr2::local_mocked_responses(function(req) resp)

  result <- binance_backfill_klines(
    symbols = c("BTCUSDT", "ETHUSDT"),
    timeframes = c("1d"),
    from = lubridate::as_datetime("2024-10-16", tz = "UTC"),
    to = lubridate::as_datetime("2024-10-17", tz = "UTC"),
    file = outfile,
    sleep = 0,
    verbose = FALSE
  )

  dt <- data.table::fread(outfile)
  expect_true(nrow(dt) > 0L)
  expect_true("BTCUSDT" %in% dt$symbol)
  expect_true("ETHUSDT" %in% dt$symbol)
})
