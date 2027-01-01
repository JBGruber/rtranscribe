# Offline tests for the chunking helpers behind transcribe_long()

noise_with_silence <- function(seconds, silent, sr = 16000) {
  set.seed(1)
  pcm <- stats::runif(seconds * sr, -0.5, 0.5)
  for (s in silent) {
    pcm[(round(s[[1]] * sr) + 1):round(s[[2]] * sr)] <- 0
  }
  pcm
}

seg_tbl <- function(start, end, text, speaker_id = NA_integer_) {
  n <- length(start)
  tibble::tibble(
    start = start,
    end = end,
    text = text,
    speaker_id = rep_len(as.integer(speaker_id), n),
    first_word = 0L,
    n_words = 0L,
    first_token = 0L,
    n_tokens = 0L
  )
}

word_tbl <- function(start, end, text, segment) {
  tibble::tibble(
    start = start,
    end = end,
    text = text,
    segment = as.integer(segment),
    first_token = 0L,
    n_tokens = 0L
  )
}

tok_tbl <- function(start, end, text, segment, word) {
  tibble::tibble(
    id = seq_along(start),
    p = NA_real_,
    start = start,
    end = end,
    text = text,
    segment = as.integer(segment),
    word = as.integer(word)
  )
}

test_that("cuts snap to the silence before each target", {
  pcm <- noise_with_silence(90, list(c(22, 22.6), c(51.3, 51.9)))
  plan <- plan_cuts(pcm, chunk_seconds = 30, overlap_seconds = 5)

  expect_s3_class(plan, "tbl_df")
  expect_named(plan, c("from", "cut", "to"))
  expect_equal(nrow(plan), 3L)
  expect_true(plan$cut[[1]] >= 22 && plan$cut[[1]] <= 22.6)
  expect_true(plan$cut[[2]] >= 51.3 && plan$cut[[2]] <= 51.9)
  expect_equal(plan$from, c(0, plan$cut[1:2]))
  expect_equal(plan$cut[[3]], 90)
  expect_equal(plan$to, pmin(plan$cut + 5, 90))
})

test_that("cuts are evenly spaced when the audio gives no reason to move", {
  plan <- plan_cuts(numeric(100 * 16000), chunk_seconds = 30)
  # ceiling(100 / 30) = 4 chunks of 25 s, not three of 30 and a 10 s tail
  expect_equal(nrow(plan), 4L)
  expect_true(all(abs(plan$cut[1:3] - c(25, 50, 75)) <= 0.5))
})

test_that("a cut never moves more than half a chunk", {
  # Silence just after a target, and a shorter chunk than the 30 s search:
  # the cut must stay in the half chunk before the target.
  pcm <- noise_with_silence(12, list(c(4.2, 5)))
  plan <- plan_cuts(pcm, chunk_seconds = 4)
  expect_equal(nrow(plan), 3L)
  expect_true(all(plan$cut[1:2] > c(2, 6) & plan$cut[1:2] <= c(4, 8)))
})

test_that("a recording shorter than a chunk is one chunk", {
  plan <- plan_cuts(numeric(16000 * 5), chunk_seconds = 600, overlap_seconds = 30)
  expect_equal(nrow(plan), 1L)
  expect_equal(unlist(plan[1, ]), c(from = 0, cut = 5, to = 5))
})

test_that("quietest_point breaks ties towards the preferred time", {
  pcm <- numeric(16000 * 10)
  expect_equal(quietest_point(pcm, 2, 8, prefer = 5.05), 5.05)
  expect_equal(quietest_point(pcm, 2, 8, prefer = 8), 7.75)
})

test_that("stitching keeps a straddling segment whole and drops its duplicate", {
  # Cut at 10 s, overlap to 13 s.
  c1 <- list(
    segments = seg_tbl(
      c(0, 4.5, 9.5, 12),
      c(4, 9, 11.5, 13),
      c("a", "b", "c", "d (overlap)"),
      speaker_id = c(1, 2, 1, 2)
    ),
    words = word_tbl(
      c(0, 2, 4.5, 9.5, 10.5, 12),
      c(2, 4, 9, 10.5, 11.5, 13),
      c("a1", "a2", "b1", "c1", "c2", "d1"),
      c(1, 1, 2, 3, 3, 4)
    ),
    tokens = tok_tbl(
      c(0, 2, 4.5, 9.5, 10.5, 12),
      c(2, 4, 9, 10.5, 11.5, 13),
      c("a1", "a2", "b1", "c1", "c2", "d1"),
      c(1, 1, 2, 3, 3, 4),
      1:6
    ),
    speakers = tibble::tibble(
      start = c(0, 4.5, 9.5, 12),
      end = c(4, 9, 11.5, 13),
      speaker_id = c(1L, 2L, 1L, 2L),
      p = NA_real_
    )
  )
  c2 <- list(
    segments = seg_tbl(
      c(10, 11.6, 13.5),
      c(11.4, 13, 15),
      c("c (duplicate)", "d", "e"),
      speaker_id = c(1, 2, 1)
    ),
    words = word_tbl(
      c(10, 11.6, 13.5, 14),
      c(11.4, 13, 14, 15),
      c("c2", "d1", "e1", "e2"),
      c(1, 2, 3, 3)
    ),
    tokens = tok_tbl(
      c(10, 11.6, 13.5, 14),
      c(11.4, 13, 14, 15),
      c("c2", "d1", "e1", "e2"),
      c(1, 2, 3, 3),
      1:4
    ),
    speakers = tibble::tibble(
      start = c(10, 11.6, 13.5),
      end = c(11.4, 13, 15),
      speaker_id = c(1L, 2L, 1L),
      p = NA_real_
    )
  )

  out <- stitch_chunks(list(c1, c2), cuts = 10)

  expect_equal(out$segments$text, c("a", "b", "c", "d", "e"))
  expect_equal(out$segments$chunk, c(1L, 1L, 1L, 2L, 2L))
  expect_equal(out$segments$chunk_speaker, c(1L, 2L, 1L, 2L, 1L))
  expect_equal(out$words$text, c("a1", "a2", "b1", "c1", "c2", "d1", "e1", "e2"))
  expect_equal(out$words$segment, c(1L, 1L, 2L, 3L, 3L, 4L, 5L, 5L))
  expect_equal(out$segments$first_word, c(0L, 2L, 3L, 5L, 6L))
  expect_equal(out$segments$n_words, c(2L, 1L, 2L, 1L, 2L))
  expect_equal(out$tokens$segment, out$words$segment)
  expect_equal(out$tokens$word, 1:8)
  expect_equal(out$words$first_token, 0:7)
  expect_equal(out$words$n_tokens, rep(1L, 8))
  expect_equal(out$segments$first_token, c(0L, 2L, 3L, 5L, 6L))
  # The speakers table is split at the cut, not by segment ends.
  expect_equal(out$speakers$start, c(0, 4.5, 9.5, 10, 11.6, 13.5))
  expect_equal(out$speakers$chunk, c(1L, 1L, 1L, 2L, 2L, 2L))
})

test_that("without a straddling segment the next chunk starts at the cut", {
  c1 <- list(segments = seg_tbl(c(0, 5), c(4, 9), c("a", "b")))
  c2 <- list(segments = seg_tbl(c(10, 12), c(11, 13), c("c", "d")))
  out <- stitch_chunks(list(c1, c2), cuts = 10)
  expect_equal(out$segments$text, c("a", "b", "c", "d"))
  expect_equal(nrow(out$words), 0L)
})

test_that("a next-chunk segment reaching well past the straddler is kept", {
  # The first chunk's last segment crosses the cut at 3 s; the second
  # chunk's first segment starts inside it but is mostly new speech.
  c1 <- list(segments = seg_tbl(c(0), c(3.8), c("and so my fellow americans ask")))
  c2 <- list(segments = seg_tbl(c(3, 7.6), c(7.6, 10), c("ask not what your country", "can do")))
  out <- stitch_chunks(list(c1, c2), cuts = 3)
  expect_equal(
    out$segments$text,
    c("and so my fellow americans ask", "ask not what your country", "can do")
  )
})

test_that("a piece that stopped early does not hide the next one", {
  # The first piece looped: its last segment was closed at the end of its
  # audio (13 s), past the cut at 10 s, though it says little.
  c1 <- list(segments = seg_tbl(c(0, 8), c(7, 13), c("a", "b b b")))
  c2 <- list(segments = seg_tbl(c(10, 11), c(11, 14), c("c", "d")))
  out <- stitch_chunks(list(c1, c2), cuts = 10, partial = c(TRUE, FALSE))
  expect_equal(out$segments$text, c("a", "b b b", "c", "d"))
  expect_equal(out$segments$end, c(7, 10, 11, 14))

  # Without the flag, the long segment hides both.
  out <- stitch_chunks(list(c1, c2), cuts = 10)
  expect_equal(out$segments$text, c("a", "b b b"))
})

test_that("stitching without timestamps concatenates", {
  c1 <- list(segments = seg_tbl(0, 0, "first part"))
  c2 <- list(segments = seg_tbl(0, 0, "second part"))
  out <- stitch_chunks(list(c1, c2), cuts = 10, by_time = FALSE)
  expect_equal(out$segments$text, c("first part", "second part"))
  expect_equal(out$segments$chunk, 1:2)
})

test_that("shift_times moves every table by the chunk start", {
  x <- list(
    segments = seg_tbl(1, 2, "a"),
    words = word_tbl(1, 2, "a", 1),
    tokens = tibble::tibble(),
    speakers = tibble::tibble(start = 1, end = 2, speaker_id = 1L, p = NA_real_)
  )
  y <- shift_times(x, 600)
  expect_equal(y$segments$start, 601)
  expect_equal(y$words$end, 602)
  expect_equal(y$speakers$start, 601)
  expect_equal(nrow(y$tokens), 0L)
})

test_that("speakers are linked through the overlaps", {
  # Chunk 1: A = 1, B = 2. Chunk 2 numbers them the other way round and
  # adds C. Chunk 3: C continues through the overlap, A comes back only after
  # it and so gets a fresh id.
  turns <- tibble::tibble(
    chunk = c(1L, 1L, 1L, 1L, 2L, 2L, 2L, 3L, 3L),
    start = c(0, 5, 10, 11.5, 10, 11.6, 15, 20, 24),
    end = c(5, 10, 11.5, 13, 11.4, 13, 23, 23, 26),
    speaker_id = c(1L, 2L, 1L, 2L, 2L, 1L, 3L, 1L, 2L)
  )
  windows <- tibble::tibble(from = c(10, 20), to = c(13, 23))
  map <- link_speakers(turns, windows)

  expect_named(map, c("chunk", "chunk_speaker", "speaker_id"))
  lookup <- function(k, s) map$speaker_id[map$chunk == k & map$chunk_speaker == s]
  expect_equal(lookup(1, 1), 1L)
  expect_equal(lookup(1, 2), 2L)
  expect_equal(lookup(2, 2), 1L)
  expect_equal(lookup(2, 1), 2L)
  expect_equal(lookup(2, 3), 3L)
  expect_equal(lookup(3, 1), 3L)
  # A speaker absent from the overlap cannot be linked: a new id.
  expect_equal(lookup(3, 2), 4L)
})

test_that("linking never gives one global id to two labels of a chunk", {
  turns <- tibble::tibble(
    chunk = c(1L, 2L, 2L),
    start = c(10, 10, 11),
    end = c(13, 11, 13),
    speaker_id = c(1L, 1L, 2L)
  )
  map <- link_speakers(turns, tibble::tibble(from = 10, to = 13))
  chunk2 <- map[map$chunk == 2L, ]
  expect_equal(anyDuplicated(chunk2$speaker_id), 0L)
  expect_equal(chunk2$speaker_id[chunk2$chunk_speaker == 2L], 1L)
})

test_that("segments go to the speaker with the most total overlap", {
  turns <- tibble::tibble(
    start = c(10, 14, 17.2, 26.5),
    end = c(14, 17, 20, 30),
    speaker_id = c(2L, 1L, 1L, 2L)
  )
  segs <- seg_tbl(c(10, 25), c(20, 26), c("long", "in a gap"))
  out <- assign_speakers(segs, turns)

  # Speaker 2 has the longest single turn (4 s), speaker 1 the most time
  # (5.8 s).
  expect_equal(out$segments$speaker_id[[1]], 1L)
  # No overlap: the nearest turn (0.5 s away), not the previous speaker.
  expect_equal(out$segments$speaker_id[[2]], 2L)
})

test_that("word timestamps split a segment where the speaker changes", {
  turns <- tibble::tibble(
    start = c(0, 5, 9),
    end = c(5, 8.5, 12),
    speaker_id = c(1L, 2L, 1L)
  )
  segs <- seg_tbl(c(0, 9), c(8, 11), c("one two three four five", "six"))
  words <- word_tbl(
    c(0, 1, 4, 5.2, 6, 9.5),
    c(1, 2, 4.8, 6, 7.5, 10.5),
    c("one", "two", "three", "four", "five", "six"),
    c(1, 1, 1, 1, 1, 2)
  )
  tokens <- tok_tbl(words$start, words$end, words$text, words$segment, 1:6)
  out <- assign_speakers(segs, turns, words = words, tokens = tokens)

  expect_equal(out$segments$text, c("one two three", "four five", "six"))
  expect_equal(out$segments$speaker_id, c(1L, 2L, 1L))
  expect_equal(out$segments$start, c(0, 5.2, 9))
  expect_equal(out$segments$end, c(4.8, 8, 11))
  expect_equal(out$words$segment, c(1L, 1L, 1L, 2L, 2L, 3L))
  expect_equal(out$segments$first_word, c(0L, 3L, 5L))
  expect_equal(out$segments$n_words, c(3L, 2L, 1L))
  expect_equal(out$tokens$segment, out$words$segment)
})

test_that("assign_speakers leaves speakers empty without turns", {
  segs <- seg_tbl(0, 1, "a")
  out <- assign_speakers(segs, tibble::tibble(start = numeric(), end = numeric(), speaker_id = integer()))
  expect_true(is.na(out$segments$speaker_id))
})

test_that("a retry splits a chunk at its quiet middle", {
  pcm <- noise_with_silence(20, list(c(9, 9.6)))
  row <- tibble::tibble(from = 0, cut = 20, to = 20, depth = 0L)
  halves <- split_chunk(pcm, row, overlap_seconds = 2)
  expect_equal(nrow(halves), 2L)
  expect_true(halves$cut[[1]] >= 9 && halves$cut[[1]] <= 9.6)
  expect_equal(halves$from, c(0, halves$cut[[1]]))
  expect_equal(halves$to, c(halves$cut[[1]] + 2, 20))
  expect_equal(halves$depth, c(1L, 1L))
  expect_null(split_chunk(pcm, tibble::tibble(from = 0, cut = 1, to = 1, depth = 0L), 0))
})

test_that("a retry names its stretch by time, and says once that nothing is needed", {
  expect_message(
    inform_split(19L, 3104.7, 3637.9, first = TRUE),
    "repeating itself between 51:45 and 60:38"
  )
  expect_message(inform_split(19L, 3104.7, 3510.6, first = TRUE), "Nothing to do")
  second <- tryCatch(inform_split(19L, 3104.7, 3510.6), message = conditionMessage)
  expect_match(second, "between 51:45 and 58:31")
  expect_no_match(second, "Nothing to do")
  expect_message(inform_split(18L, 0, 600), "ran out of room for output between 0:00 and 10:00")
})

test_that("transcribe_long() checks its arguments before loading anything", {
  gguf <- dummy_gguf()
  pcm <- numeric(16000)
  expect_error(
    transcribe_long(pcm, gguf, chunk_seconds = 10, overlap_seconds = 6),
    "at most half"
  )
  expect_error(transcribe_long(pcm, gguf, chunk_seconds = -1), "positive")
  expect_error(transcribe_long(pcm, gguf, langauge = "en"), "not an argument")
  expect_error(transcribe_long(pcm, gguf, "en"), "must be a single positive")
  expect_error(
    transcribe_long(pcm, gguf, task = "instruct", prompt = "Summarise."),
    "instruct"
  )
  expect_error(transcribe_long(pcm, gguf, timestamps = "sometimes"), "timestamps")
  expect_error(transcribe_long(pcm, gguf, checkpoint = 1), "checkpoint")
  expect_error(
    transcribe_long(pcm, gguf, diarizer = fake_model("asr")),
    "not a diarization model"
  )
})

test_that("transcribe_long() chunks a short clip and stitches it back", {
  path <- skip_without_model()
  pcm <- sample_audio()
  res <- transcribe_long(
    pcm,
    path,
    chunk_seconds = 4,
    overlap_seconds = 1,
    progress = FALSE
  )

  expect_s3_class(res, "transcribe_result")
  expect_equal(res$status, 0L)
  expect_named(
    res$chunks,
    c("from", "cut", "to", "status", "status_message", "truncated", "elapsed")
  )
  expect_equal(nrow(res$chunks), 3L)
  expect_equal(res$chunks$from[-1], res$chunks$cut[-3])
  expect_equal(res$chunks$cut[[3]], length(pcm) / 16000)
  expect_true(all(res$chunks$elapsed > 0))
  expect_length(res$raw_text, 3L)

  expect_true(all(c("chunk", "chunk_speaker") %in% names(res$segments)))
  expect_true(all(res$segments$chunk %in% 1:3))
  expect_false(is.unsorted(res$segments$start))
  expect_true(all(res$segments$end <= length(pcm) / 16000 + 0.5))
  expect_gt(max(res$segments$end), 8)
  expect_true(all(is.na(res$segments$speaker_id)))
  # The middle chunk's words survive the stitch at both cuts.
  expect_match(tolower(res$text), "not what your country", fixed = TRUE)
  expect_output(suppressMessages(print(res)), "country")
})

test_that("an unbounded model runs in one piece unless chunk_seconds is set", {
  path <- skip_without_model()
  pcm <- sample_audio()
  s <- transcribe_session(transcribe_load_model(path))
  skip_if(
    is.finite(transcribe_session_limits(s)$effective_max_audio),
    "model has a length limit"
  )
  res <- transcribe_long(pcm, s, progress = FALSE)
  expect_equal(nrow(res$chunks), 1L)
  expect_equal(res$text, transcribe_run(s, pcm, progress = FALSE)$text)
})

test_that("a checkpoint resumes a run and refuses other settings", {
  path <- skip_without_model()
  pcm <- sample_audio()
  ck <- withr::local_tempfile(fileext = ".rds")
  run <- function(...) {
    transcribe_long(pcm, path, overlap_seconds = 1, progress = FALSE, checkpoint = ck, ...)
  }

  a <- run(chunk_seconds = 4)
  expect_true(file.exists(ck))

  # Pretend the run stopped after the first chunk.
  st <- readRDS(ck)
  st$pieces <- st$pieces[1]
  st$elapsed <- st$elapsed[1]
  saveRDS(st, ck)
  expect_message(b <- run(chunk_seconds = 4), "1 of 3 chunks done")
  expect_equal(b$text, a$text)
  expect_equal(nrow(b$chunks), 3L)

  expect_error(run(chunk_seconds = 5), "different")
})

test_that("a diarizer gives every segment a speaker", {
  path <- skip_without_model()
  diar <- skip_without_diarizer()
  pcm <- sample_audio()
  res <- transcribe_long(
    pcm,
    path,
    chunk_seconds = 4,
    overlap_seconds = 1,
    diarizer = diar,
    progress = FALSE
  )
  expect_false(anyNA(res$segments$speaker_id))
  expect_named(res$speakers, c("start", "end", "speaker_id", "p"))
  expect_gt(res$timings$diarize, 0)
})
