# transcribe_run() pointing at transcribe_long(), offline

fake_result <- function(status = 0L, end = 10, audio = 11, kind = "segment") {
  list(
    status = status,
    timestamp_kind = kind,
    segments = tibble::tibble(start = 0, end = end, text = "x"),
    audio_seconds = audio
  )
}

test_that("a long run on a length-limited model mentions transcribe_long() once", {
  rlang::reset_message_verbosity("rtranscribe_long_audio")
  expect_message(inform_long_audio(3600, 9845), "transcribe_long")
  expect_no_message(inform_long_audio(3600, 9845))
  rlang::reset_message_verbosity("rtranscribe_long_audio")
  expect_no_message(inform_long_audio(3600, Inf))
  expect_no_message(inform_long_audio(600, 9845))
})

test_that("out of memory on long audio points at transcribe_long()", {
  oom <- simpleError("transcription failed: out of memory (status 7)")
  expect_error(
    abort_with_long_hint(oom, 3600, call = NULL),
    "transcribe_long"
  )
  too_long <- simpleError("transcription failed: input audio too long for model context (status 17)")
  expect_error(abort_with_long_hint(too_long, 3600, call = NULL), "fit the model")
  # Short audio, or an error chunking does not fix: left alone.
  expect_null(abort_with_long_hint(oom, 600, call = NULL))
  other <- simpleError("transcription failed: unsupported task (status 11)")
  expect_null(abort_with_long_hint(other, 3600, call = NULL))
})

test_that("a partial status warns", {
  expect_warning(warn_partial(fake_result(18L)), "partial")
  expect_warning(warn_partial(fake_result(19L)), "repeating")
  expect_no_warning(warn_partial(fake_result(0L)))
})

test_that("a transcript that ends long before the audio warns", {
  expect_warning(
    warn_coverage(fake_result(end = 2480, audio = 3637.93)),
    "ends at 41:20 of 60:38",
    fixed = TRUE
  )
  # Within max(3 min, 5 %) of the end.
  expect_no_warning(warn_coverage(fake_result(end = 3500, audio = 3637.93)))
  # Short clips never trip the 3-minute floor.
  expect_no_warning(warn_coverage(fake_result(end = 1, audio = 150)))
  # Only an OK run with times is judged.
  expect_no_warning(warn_coverage(fake_result(18L, end = 100, audio = 3600)))
  expect_no_warning(warn_coverage(fake_result(end = 0, audio = 3600, kind = "none")))
})

test_that("format_mmss() lets minutes run past 59", {
  expect_equal(format_mmss(c(0, 59.6, 2480, 3637.93)), c("0:00", "1:00", "41:20", "60:38"))
})
