# An existing but invalid file, for exercising argument checks that must fire
# before the native loader is reached.
dummy_gguf <- function() {
  p <- tempfile(fileext = ".gguf")
  writeBin(as.raw(0), p)
  p
}

# Integration tests need a real model, which is far too large to ship. Point
# RTRANSCRIBE_TEST_MODEL at a .gguf to enable them:
#
#   Sys.setenv(RTRANSCRIBE_TEST_MODEL = "~/models/whisper-tiny-Q8_0.gguf")
#
# or let the suite download the smallest registered model by setting
# RTRANSCRIBE_TEST_DOWNLOAD=1.
test_model_path <- function() {
  p <- Sys.getenv("RTRANSCRIBE_TEST_MODEL", "")
  if (nzchar(p) && file.exists(path.expand(p))) {
    return(path.expand(p))
  }
  if (identical(Sys.getenv("RTRANSCRIBE_TEST_DOWNLOAD"), "1")) {
    return(transcribe_download_model("whisper-tiny", quiet = TRUE))
  }
  ""
}

skip_without_model <- function() {
  p <- test_model_path()
  testthat::skip_if(
    !nzchar(p),
    "no test model; set RTRANSCRIBE_TEST_MODEL or RTRANSCRIBE_TEST_DOWNLOAD=1"
  )
  p
}

# Most small models cannot stream, so the streaming tests take a second model.
# Point RTRANSCRIBE_TEST_STREAM_MODEL at e.g. moonshine-streaming-tiny.
stream_model_path <- function() {
  p <- Sys.getenv("RTRANSCRIBE_TEST_STREAM_MODEL", "")
  if (nzchar(p) && file.exists(path.expand(p))) {
    return(path.expand(p))
  }
  if (identical(Sys.getenv("RTRANSCRIBE_TEST_DOWNLOAD"), "1")) {
    return(transcribe_download_model("moonshine-streaming-tiny", quiet = TRUE))
  }
  ""
}

skip_without_stream_model <- function() {
  p <- stream_model_path()
  testthat::skip_if(
    !nzchar(p),
    "no streaming test model; set RTRANSCRIBE_TEST_STREAM_MODEL"
  )
  p
}

# Long-form diarization needs a model over 1 GB and a recording of most of an
# hour, neither of which can ship, so the test takes both from the
# environment:
#
#   RTRANSCRIBE_TEST_DIARIZE_MODEL  a model that can diarize, e.g.
#                                   MOSS-Transcribe-Diarize-Q8_0.gguf
#   RTRANSCRIBE_TEST_LONG_AUDIO     a recording of a conversation, at least
#                                   45 min, at least two speakers, talking
#                                   throughout (a meeting, not a lecture with
#                                   long breaks)
#   RTRANSCRIBE_TEST_BACKEND        optional, default "cpu"
#   RTRANSCRIBE_TEST_THREADS        optional, default: the library's choice
#                                   (8 on a 16-core machine, which makes an
#                                   hour of audio take a long time)
#   RTRANSCRIBE_TEST_LONG_KEEP      optional .rds path to keep the result, as
#                                   a run takes long enough to be worth
#                                   inspecting after a failure (the chunked
#                                   test writes to the same name with
#                                   "-chunked" added)
#   RTRANSCRIBE_TEST_LONG_SPEAKERS  optional, how many people speak in the
#                                   recording; the chunked test with a
#                                   diarizer allows two ids more (default:
#                                   at most 10 ids)
#
# The chunked test also uses RTRANSCRIBE_TEST_DIARIZER (see diarizer_path())
# when it is set, for speaker ids that hold across chunks.
long_diarize_inputs <- function() {
  model <- path.expand(Sys.getenv("RTRANSCRIBE_TEST_DIARIZE_MODEL", ""))
  audio <- path.expand(Sys.getenv("RTRANSCRIBE_TEST_LONG_AUDIO", ""))
  testthat::skip_if(
    !nzchar(model) || !file.exists(model),
    "no diarization model; set RTRANSCRIBE_TEST_DIARIZE_MODEL"
  )
  testthat::skip_if(
    !nzchar(audio) || !file.exists(audio),
    "no long recording; set RTRANSCRIBE_TEST_LONG_AUDIO"
  )
  testthat::skip_if_not_installed("av")
  list(
    model = model,
    audio = audio,
    backend = Sys.getenv("RTRANSCRIBE_TEST_BACKEND", "cpu"),
    threads = if (nzchar(Sys.getenv("RTRANSCRIBE_TEST_THREADS"))) {
      as.integer(Sys.getenv("RTRANSCRIBE_TEST_THREADS"))
    },
    keep = Sys.getenv("RTRANSCRIBE_TEST_LONG_KEEP", ""),
    speakers = if (nzchar(Sys.getenv("RTRANSCRIBE_TEST_LONG_SPEAKERS"))) {
      as.integer(Sys.getenv("RTRANSCRIBE_TEST_LONG_SPEAKERS"))
    }
  )
}

# How much of a recording a diarized transcript actually covers. Takes a bare
# segments table (start, end, text, speaker_id) rather than a result, so the
# same yardstick can score transcripts from other builds, such as
# transcribe-cli output parsed into a data frame.
#
# A transcript that "stops early" fails `tail_gap`; one that skips a stretch
# in the middle fails `max_gap` and `min_window_words`; one whose clock drifts
# or restarts fails `backwards`; a decode stuck in a loop fails `repeated`.
long_transcript_report <- function(segments, duration, window = 600) {
  seg <- segments[order(segments$start), , drop = FALSE]
  n <- nrow(seg)
  words <- lengths(strsplit(trimws(seg$text), "[[:space:]]+"))
  words[!nzchar(trimws(seg$text))] <- 0L

  # Words per window, by segment start. Only windows at least half full are
  # judged, so a short tail window does not fail on its length alone.
  breaks <- seq(0, duration + window, by = window)
  bin <- findInterval(seg$start, breaks, rightmost.closed = TRUE)
  per_window <- tabulate(bin, nbins = length(breaks) - 1L)
  per_window_words <- vapply(
    seq_along(per_window),
    function(i) sum(words[bin == i]),
    numeric(1)
  )
  win_len <- pmin(breaks[-1], duration) - breaks[-length(breaks)]
  judged <- win_len >= window / 2

  gaps <- if (n > 1) seg$start[-1] - cummax(seg$end)[-n] else numeric(0)
  spk <- unique(stats::na.omit(seg$speaker_id))
  txt <- trimws(tolower(seg$text))

  list(
    duration = duration,
    n_segments = n,
    n_words = sum(words),
    n_speakers = length(spk),
    first_start = if (n) min(seg$start) else NA_real_,
    last_end = if (n) max(seg$end) else NA_real_,
    tail_gap = if (n) duration - max(seg$end) else duration,
    max_gap = if (length(gaps)) max(gaps) else NA_real_,
    max_gap_at = if (length(gaps)) seg$end[which.max(gaps)] else NA_real_,
    window_words = per_window_words[judged],
    min_window_words = if (any(judged)) min(per_window_words[judged]) else 0,
    # In original order: a timestamp that runs backwards is a clock reset.
    backwards = sum(diff(segments$start) < -1),
    out_of_range = sum(segments$start < 0 | segments$end > duration + 1),
    repeated = if (n > 1) mean(txt[-1] == txt[-n] & nzchar(txt[-1])) else 0
  )
}

# Assertions on a long_transcript_report(). Thresholds are loose on purpose:
# the test is about whether a long recording gets transcribed to the end, not
# about accuracy, which the short-clip tests and the published WERs cover.
expect_long_transcript <- function(rep) {
  mmss <- function(s) sprintf("%d:%02d", s %/% 60, round(s %% 60))
  testthat::expect_gt(rep$n_segments, 0)
  testthat::expect_lte(
    rep$tail_gap,
    max(180, 0.05 * rep$duration),
    label = sprintf(
      "untranscribed tail (transcript ends at %s of %s)",
      mmss(rep$last_end),
      mmss(rep$duration)
    )
  )
  testthat::expect_lte(
    rep$max_gap,
    300,
    label = sprintf("longest gap between segments (from %s)", mmss(rep$max_gap_at))
  )
  testthat::expect_gte(
    rep$min_window_words,
    50,
    label = "fewest words in any 10-minute window"
  )
  testthat::expect_gte(rep$n_speakers, 2)
  testthat::expect_equal(rep$backwards, 0, label = "timestamps running backwards")
  testthat::expect_equal(rep$out_of_range, 0, label = "timestamps outside the audio")
  testthat::expect_lt(rep$repeated, 0.05, label = "share of segments repeating the previous one")
}

sample_audio <- function(name = "jfk.wav") {
  wav <- system.file("extdata", name, package = "rtranscribe")
  testthat::skip_if(wav == "", "bundled sample not installed")
  testthat::skip_if_not_installed("av")
  transcribe_read_audio(wav)
}

# The catalogue of known models is remembered both in the session environment
# and in the cache directory, so tests that touch it need a private copy of
# both -- otherwise they see (and write to) the user's real cache.
forget_registry <- function() {
  the <- rtranscribe:::the
  rm(
    list = intersect(c("registry", "refreshed"), ls(the)),
    envir = the
  )
}

local_model_cache <- function(env = parent.frame()) {
  dir <- withr::local_tempdir(.local_envir = env)
  withr::local_envvar(c(RTRANSCRIBE_CACHE = dir), .local_envir = env)
  forget_registry()
  withr::defer(forget_registry(), envir = env)
  dir
}

# A stand-in for the Hugging Face listing: one model already curated, one that
# only the full catalogue knows about.
fake_catalogue <- function() {
  tibble::tibble(
    name = c("whisper-tiny", "brand-new-model"),
    repo = c(
      "handy-computer/whisper-tiny-gguf",
      "handy-computer/brand-new-model-gguf"
    ),
    file = c("whisper-tiny-Q8_0.gguf", "brand-new-model-Q8_0.gguf"),
    family = NA_character_,
    size_mb = NA_real_,
    wer = NA_real_,
    note = NA_character_
  )
}

# A diarization model (the DIARIZE role), e.g. Nemotron-3-Diarization-Q8_0.gguf
# (109 MB). Point RTRANSCRIBE_TEST_DIARIZER at one, or let the suite download
# it with RTRANSCRIBE_TEST_DOWNLOAD=1.
diarizer_path <- function() {
  p <- Sys.getenv("RTRANSCRIBE_TEST_DIARIZER", "")
  if (nzchar(p) && file.exists(path.expand(p))) {
    return(path.expand(p))
  }
  if (identical(Sys.getenv("RTRANSCRIBE_TEST_DOWNLOAD"), "1")) {
    return(transcribe_download_model("Nemotron-3-Diarization", quiet = TRUE))
  }
  ""
}

skip_without_diarizer <- function() {
  p <- diarizer_path()
  testthat::skip_if(
    !nzchar(p),
    "no diarization model; set RTRANSCRIBE_TEST_DIARIZER"
  )
  p
}

# A model object with the given roles and no native handle behind it, for
# checks that must fire before anything reaches the native layer.
fake_model <- function(roles, path = "fake.gguf") {
  structure(
    list(ptr = NULL, path = path, arch = "fake", variant = "", backend = "cpu", roles = roles),
    class = "transcribe_model"
  )
}
