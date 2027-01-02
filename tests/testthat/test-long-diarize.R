# Long-form diarization: a recording of most of an hour, in one run and in
# chunks with transcribe_long(). See long_diarize_inputs() in
# helper-rtranscribe.R for the environment variables that enable it.
#
# Expect it to be slow, or to fail, in one pass. Measured with MOSS on a
# 60-minute meeting (plan.md): on CPU, 3.6 h at transcribe.cpp v0.6.0, and no
# result after almost 4 h at the vendored v0.1.3-4. On a Vulkan iGPU, out of
# memory in both versions, because the KV cache is a single 7.5 GB buffer.

test_that("a long multi-speaker recording is transcribed to the end", {
  inp <- long_diarize_inputs()

  pcm <- transcribe_read_audio(inp$audio)
  duration <- length(pcm) / 16000
  skip_if(duration < 45 * 60, "recording is shorter than 45 minutes")

  m <- transcribe_load_model(inp$model, backend = inp$backend)
  skip_if(!transcribe_supports(m, "diarization"), "model cannot diarize")
  s <- transcribe_session(m, n_threads = inp$threads)

  # The model's own declared limit. Audio past it is refused up front with
  # INPUT_TOO_LONG, which is a different failure from the one tested here.
  max_audio <- transcribe_session_limits(s)$effective_max_audio
  skip_if(
    is.finite(max_audio) && max_audio < duration,
    sprintf("recording exceeds the session's %.0f s limit", max_audio)
  )

  t0 <- proc.time()[["elapsed"]]
  res <- transcribe_run(s, pcm, diarize = TRUE, progress = FALSE)
  elapsed <- proc.time()[["elapsed"]] - t0

  rep <- long_transcript_report(res$segments, duration)
  rep$elapsed <- elapsed
  rep$status <- res$status
  rep$status_message <- res$status_message
  if (nzchar(inp$keep)) {
    saveRDS(list(result = res, report = rep), inp$keep)
  }

  # A partial status is the library saying the transcript is incomplete. It
  # is checked first so a failure says why, before the coverage numbers say
  # how much.
  expect_equal(res$status, 0L, label = paste("status:", res$status_message))
  expect_false(res$truncated)
  expect_false(res$aborted)
  expect_long_transcript(rep)
})

test_that("a long multi-speaker recording is transcribed to the end in chunks", {
  inp <- long_diarize_inputs()

  pcm <- transcribe_read_audio(inp$audio)
  duration <- length(pcm) / 16000
  skip_if(duration < 45 * 60, "recording is shorter than 45 minutes")

  diarizer <- diarizer_path()
  m <- transcribe_load_model(inp$model, backend = inp$backend)
  diarizes <- transcribe_supports(m, "diarization")
  skip_if(!diarizes && !nzchar(diarizer), "model cannot diarize, and no diarizer")
  s <- transcribe_session(m, n_threads = inp$threads)

  run <- function() {
    transcribe_long(
      pcm,
      s,
      diarizer = if (nzchar(diarizer)) diarizer,
      diarize = diarizes,
      n_threads = inp$threads,
      progress = FALSE
    )
  }
  t0 <- proc.time()[["elapsed"]]
  if (nzchar(diarizer)) {
    res <- run()
  } else {
    # Without a diarizer, ids are linked through the overlaps, with a warning.
    expect_warning(res <- run(), "linked across")
  }
  elapsed <- proc.time()[["elapsed"]] - t0

  rep <- long_transcript_report(res$segments, duration)
  rep$elapsed <- elapsed
  rep$status <- res$status
  rep$status_message <- res$status_message
  rep$chunks <- res$chunks
  if (nzchar(inp$keep)) {
    keep <- sub("(\\.rds)?$", "-chunked.rds", inp$keep)
    saveRDS(list(result = res, report = rep), keep)
  }

  expect_gt(nrow(res$chunks), 1L)
  expect_equal(res$status, 0L, label = paste("status:", res$status_message))
  expect_false(res$truncated)
  expect_false(res$aborted)
  expect_long_transcript(rep)

  # Speaker consistency across chunks. Linking through the overlaps
  # over-splits (24 ids for 8 people, measured), a whole-recording diarizer
  # should not.
  if (nzchar(diarizer)) {
    max_ids <- if (is.null(inp$speakers)) 10L else inp$speakers + 2L
    expect_lte(rep$n_speakers, max_ids, label = "speaker ids")
    expect_false(anyNA(res$segments$speaker_id))
  }
})

test_that("the long-transcript report catches a transcript that stops early", {
  # Offline check of the yardstick itself: 60 minutes of two alternating
  # speakers, then the same with everything after minute 40 dropped.
  start <- seq(0, 3590, by = 10)
  full <- tibble::tibble(
    start = start,
    end = start + 9,
    text = paste("turn", seq_along(start), "with some more words in it"),
    speaker_id = rep(1:2, length.out = length(start))
  )
  rep <- long_transcript_report(full, 3600)
  expect_equal(rep$tail_gap, 1)
  expect_equal(rep$n_speakers, 2)
  expect_equal(rep$backwards, 0)
  expect_gt(rep$min_window_words, 50)

  cut <- full[full$start < 2400, ]
  rep_cut <- long_transcript_report(cut, 3600)
  expect_gt(rep_cut$tail_gap, 1000)
  expect_equal(rep_cut$min_window_words, 0)

  # A clock that restarts at zero halfway through.
  reset <- full
  reset$start[200:360] <- reset$start[200:360] - 1990
  reset$end[200:360] <- reset$end[200:360] - 1990
  expect_gt(long_transcript_report(reset, 3600)$backwards, 0)
})
