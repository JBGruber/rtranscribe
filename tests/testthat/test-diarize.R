# The DIARIZE role: speaker turns from a model that produces no text.

test_that("a diarize session handle is tagged like the others", {
  expect_error(
    rtranscribe:::cpp_diarize_run(1L, numeric(160), FALSE, NULL, 0.1),
    "diarize session handle"
  )
  ptr <- methods::new("externalptr")
  expect_error(
    rtranscribe:::cpp_diarize_run(ptr, numeric(160), FALSE, NULL, 0.1),
    "diarize session handle"
  )
})

test_that("only a diarization model is accepted by transcribe_diarize()", {
  expect_error(transcribe_diarize(numeric(160), list()), "must be a path")
  expect_error(
    transcribe_diarize(numeric(160), fake_model("asr", "whisper-tiny.gguf")),
    "not a diarization model"
  )
})

test_that("ASR entry points refuse a model that does not transcribe", {
  diar <- fake_model("diarize", "Nemotron-3-Diarization-Q8_0.gguf")
  expect_error(transcribe_session(diar), "does not transcribe")
  expect_error(transcribe_session(diar), "transcribe_diarize")
  expect_error(transcribe_capabilities(diar), "does not transcribe")
})

test_that("the diarizers are in the registry with their role", {
  reg <- rtranscribe:::transcribe_registry
  diar <- reg[reg$role == "diarize", ]
  expect_true("Nemotron-3-Diarization" %in% diar$name)
  expect_true("diar_streaming_sortformer_4spk-v2.1" %in% diar$name)
  expect_equal(
    rtranscribe:::model_entry("Nemotron-3-Diarization")$file,
    "Nemotron-3-Diarization-Q8_0.gguf"
  )
})

test_that("a diarization model reports its role and finds speaker turns", {
  path <- skip_without_diarizer()
  pcm <- sample_audio()

  m <- transcribe_load_model(path)
  expect_true("diarize" %in% m$roles)
  expect_false("asr" %in% m$roles)
  expect_match(paste(cli::cli_fmt(print(m)), collapse = " "), "speakers")
  expect_error(transcribe(pcm, path), "not a transcription model")

  turns <- transcribe_diarize(pcm, m, progress = FALSE)
  expect_s3_class(turns, "tbl_df")
  expect_named(turns, c("start", "end", "speaker_id", "p"))
  expect_gt(nrow(turns), 0)
  expect_false(is.unsorted(turns$start))
  expect_true(all(turns$end > turns$start))
  expect_true(all(turns$start >= 0 & turns$end <= length(pcm) / 16000 + 0.1))
  # jfk.wav has one speaker, numbered from 1 in order of appearance.
  expect_equal(turns$speaker_id[[1]], 1L)
  expect_type(attr(turns, "timings")$encode, "double")
})
