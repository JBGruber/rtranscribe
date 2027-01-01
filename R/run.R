# Running transcription -------------------------------------------------------

#' Assemble the run-params list handed to the C layer
#' @noRd
build_run_opts <- function(
  task = "transcribe",
  language = NULL,
  target_language = NULL,
  timestamps = "auto",
  pnc = NULL,
  itn = NULL,
  diarize = NULL,
  vocabulary = NULL,
  prompt = NULL,
  transcript_style = NULL,
  keep_special_tags = FALSE,
  spec_k_drafts = NULL,
  family = NULL
) {
  if (!is.null(family) && !inherits(family, "transcribe_family_options")) {
    cli::cli_abort(c(
      "{.arg family} must be created by one of the family option helpers.",
      "i" = "See {.fn whisper_options}, {.fn parakeet_stream_options}, {.fn moonshine_streaming_options}."
    ))
  }
  task <- match_opt(task, c("transcribe", "translate", "instruct"))
  if (
    !is.null(vocabulary) &&
      (!is.character(vocabulary) || anyNA(vocabulary) || !all(nzchar(vocabulary)))
  ) {
    cli::cli_abort(
      "{.arg vocabulary} must be a character vector of non-empty terms, not {.obj_type_friendly {vocabulary}}."
    )
  }
  if (!is.null(prompt) && (!is.character(prompt) || length(prompt) != 1L || is.na(prompt))) {
    cli::cli_abort("{.arg prompt} must be a single string, not {.obj_type_friendly {prompt}}.")
  }
  if (identical(task, "instruct") && (is.null(prompt) || !nzchar(prompt))) {
    cli::cli_abort(c(
      "{.code task = \"instruct\"} needs an instruction in {.arg prompt}.",
      "i" = "For example {.code prompt = \"Summarise the recording.\"}."
    ))
  }
  list(
    task = task,
    language = language,
    target_language = target_language,
    timestamps = match_opt(
      timestamps,
      c("none", "auto", "segment", "word", "token")
    ),
    pnc = as_tristate(pnc, "pnc"),
    itn = as_tristate(itn, "itn"),
    diarize = as_tristate(diarize, "diarize"),
    vocabulary = if (length(vocabulary)) vocabulary,
    prompt = prompt,
    transcript_style = match_opt(
      transcript_style %||% "default",
      c("default", "verbatim", "clean"),
      "transcript_style"
    ),
    keep_special_tags = isTRUE(keep_special_tags),
    spec_k_drafts = check_scalar_int(spec_k_drafts) %||% -1L,
    family = family
  )
}

#' Transcribe audio with an existing session
#'
#' The low-level run entry point. Use this when you want to reuse one loaded
#' model and session across many calls; see [transcribe()] for the one-call
#' convenience wrapper.
#'
#' @param session A `transcribe_session` from [transcribe_session()].
#' @param audio A numeric vector of 16 kHz mono PCM samples in `[-1, 1]`, or a
#'   path to an audio file (decoded with [transcribe_read_audio()], which needs
#'   the `av` package).
#' @param task `"transcribe"` (default), `"translate"` or `"instruct"`.
#'   Translation requires a model whose capabilities declare support for it.
#'   `"instruct"` answers the instruction in `prompt` about the audio, and
#'   needs `transcribe_supports(model, "instruct")`; only `text` and
#'   `raw_text` are guaranteed in its result.
#' @param language Source-language hint as a short code such as `"en"` or
#'   `"de"`. `NULL` (default) autodetects when the model supports it.
#' @param target_language Target language for `task = "translate"`.
#' @param timestamps Requested granularity: `"auto"` (default, the finest the
#'   model supports), `"none"`, `"segment"`, `"word"` or `"token"`. Asking for
#'   a granularity finer than the model can produce is an error; check
#'   [transcribe_capabilities()]`$max_timestamp_kind` first.
#' @param diarize Speaker attribution. `TRUE`/`FALSE`, or `NULL` (default) for
#'   the model's own default. Only meaningful for models where
#'   `transcribe_supports(model, "diarization")` is `TRUE`.
#' @param pnc,itn Punctuation/capitalisation and inverse text normalisation
#'   toggles. `TRUE`/`FALSE`, or `NULL` (default) for the family default.
#' @param vocabulary A character vector of custom terms (names, jargon) to
#'   bias recognition towards, most important first. Ignored with a warning
#'   unless `transcribe_supports(model, "vocabulary")`.
#' @param prompt Context text that conditions the transcript, for models where
#'   `transcribe_supports(model, "context_prompt")`; under
#'   `task = "instruct"`, the instruction itself.
#' @param transcript_style `"verbatim"` keeps fillers, repetitions and false
#'   starts; `"clean"` removes them. `NULL` (default) is the model's own
#'   default. Only models where `transcribe_supports(model,
#'   "transcript_style")` act on it.
#' @param keep_special_tags Keep special vocabulary tags such as `<|...|>` in
#'   the returned text. Defaults to `FALSE`; the unprocessed decode is always
#'   available as `result$raw_text`.
#' @param spec_k_drafts Speculative-decoding draft length. `NULL` (default)
#'   uses the family's tuned value; `0` disables it.
#' @param family Family-specific options from [whisper_options()] and friends.
#' @param interruptible Whether <kbd>Ctrl</kbd>+<kbd>C</kbd> should cancel a
#'   running transcription. Defaults to `TRUE`. The key is noticed at the same
#'   points the status line updates, so not while the model is still encoding;
#'   see Details.
#' @param progress Whether to show a live status line while the run is in
#'   flight. `NULL` (default) enables it in interactive sessions outside knitr.
#'   It is a spinner with an elapsed-time counter rather than a percentage
#'   bar: transcribe.cpp exposes no way to ask a run how far through the audio
#'   it is, so any percentage would be invented. The line appears as soon as
#'   the call starts but only moves once the model begins decoding, which on
#'   long audio can be many minutes later. See Details.
#' @param verbose Emit the library's own diagnostics as the run produces them,
#'   rather than only after it returns. Raises the native log threshold to
#'   `"info"` for the duration of the call and restores it afterwards.
#'
#' @details
#' # Why there is no percentage or ETA
#'
#' The C API has no progress callback, and no accessor reports a run's
#' position through the audio. The only hook that fires mid-run is the abort
#' callback used for <kbd>Ctrl</kbd>+<kbd>C</kbd>, which carries no position
#' information -- so `progress = TRUE` can honestly report that work is
#' happening and how long it has taken, but not how much is left.
#'
#' For a real progress bar, [transcribe_stream_all()] reports genuine
#' per-chunk progress on models that support streaming, because there R drives
#' the chunk loop.
#'
#' # Why the status line can sit on "encoding"
#'
#' The line is drawn when the call starts and reads "encoding" until the first
#' poll of that abort callback. The library polls between decode steps (and,
#' for some models, between chunks), never inside the encoder or inside the
#' pass that feeds the encoded audio to a language-model decoder. How long
#' that takes depends on the model:
#'
#' * Whisper encodes one 30-second window before its first decode step, so
#'   the line starts moving after the first window.
#' * Models that encode the whole recording and then prefill all of it in a
#'   single pass, such as MOSS-Transcribe-Diarize, stay on "encoding" for a
#'   time that grows with the length of the audio: many minutes for a
#'   recording of half an hour or more on CPU.
#'
#' <kbd>Ctrl</kbd>+<kbd>C</kbd> goes through the same poll, so it is not
#' noticed during that stretch either. Once the line moves, the elapsed time
#' counts from the start of the call, silent stretch included.
#'
#' # Long recordings
#'
#' One run over a long recording can run out of memory, take hours, or stop
#' before the end. [transcribe_long()] transcribes in chunks instead. To point
#' at it when it would help:
#'
#' * Before a run over more than 20 minutes of audio with a model that has a
#'   hard length limit (a finite `effective_max_audio` in
#'   [transcribe_session_limits()]), a message says so, once per R session.
#' * When a run stops with status `OUTPUT_TRUNCATED` or `OUTPUT_REPETITION`,
#'   a warning says the transcript is partial.
#' * When a run over more than 20 minutes fails with "out of memory" or
#'   `INPUT_TOO_LONG`, the error says so.
#' * When a run ends with status OK but its last segment ends more than 3
#'   minutes (and more than 5%) before the audio does, a warning gives where
#'   the transcript ends. The library cannot tell a model that stopped early
#'   from one that reached the end, so this is the only sign of it; trailing
#'   silence sets it off too.
#'
#' @return A [transcribe_result] object.
#'
#' @examplesIf FALSE
#' m <- transcribe_load_model("model.gguf")
#' s <- transcribe_session(m)
#' pcm <- transcribe_read_audio("speech.wav")
#' res <- transcribe_run(s, pcm, timestamps = "word")
#' res$segments
#'
#' @seealso [transcribe()], [transcribe_run_batch()]
#' @export
transcribe_run <- function(
  session,
  audio,
  task = "transcribe",
  language = NULL,
  target_language = NULL,
  timestamps = "auto",
  diarize = NULL,
  pnc = NULL,
  itn = NULL,
  vocabulary = NULL,
  prompt = NULL,
  transcript_style = NULL,
  keep_special_tags = FALSE,
  spec_k_drafts = NULL,
  family = NULL,
  interruptible = TRUE,
  progress = NULL,
  verbose = FALSE
) {
  ptr <- session_ptr(session)
  pcm <- as_pcm(audio)

  opts <- build_run_opts(
    task = task,
    language = language,
    target_language = target_language,
    timestamps = timestamps,
    pnc = pnc,
    itn = itn,
    diarize = diarize,
    vocabulary = vocabulary,
    prompt = prompt,
    transcript_style = transcript_style,
    keep_special_tags = keep_special_tags,
    spec_k_drafts = spec_k_drafts,
    family = family
  )

  # Registered before the run so the restore happens after with_native_log()
  # has drained whatever the higher threshold produced.
  if (isTRUE(verbose)) {
    old_verbosity <- transcribe_set_verbosity("info")
    on.exit(transcribe_set_verbosity(old_verbosity), add = TRUE)
  }
  secs <- length(pcm) / 16000
  # transcribe_long() runs chunks through here, and handles all of this itself.
  hints <- !isTRUE(the$in_long)
  if (hints && secs > long_audio_seconds) {
    max_audio <- tryCatch(
      transcribe_session_limits(session)$effective_max_audio,
      error = function(e) Inf
    )
    inform_long_audio(secs, max_audio)
  }

  tick <- maybe_ticker(
    progress,
    verbose,
    secs,
    envir = environment()
  )

  run_env <- environment()
  raw <- tryCatch(
    with_native_log(
      cpp_run(ptr, pcm, opts, isTRUE(interruptible), tick, tick_interval())
    ),
    error = function(e) {
      if (hints) abort_with_long_hint(e, secs, call = run_env)
      stop(e)
    }
  )
  res <- new_transcribe_result(raw, audio_seconds = secs)
  if (hints) {
    warn_partial(res)
    warn_coverage(res)
  }
  res
}

#' Audio longer than this gets pointed at transcribe_long()
#' @noRd
long_audio_seconds <- 20 * 60

#' Before a long run on a model with a hard length limit: mention
#' transcribe_long(), once per R session
#' @noRd
inform_long_audio <- function(secs, max_audio) {
  if (!is.finite(max_audio) || secs <= long_audio_seconds) {
    return(invisible(FALSE))
  }
  cli::cli_inform(
    c(
      "i" = "This recording is {format_duration(secs)} long, and this model takes at most {format_duration(max_audio)} per run.",
      " " = "{.fn transcribe_long} transcribes it in chunks, which needs much less memory and is usually much faster than one pass."
    ),
    .frequency = "once",
    .frequency_id = "rtranscribe_long_audio"
  )
  invisible(TRUE)
}

#' Re-raise a run error on long audio with a pointer to transcribe_long()
#'
#' Only for the two errors chunking fixes: running out of memory (status 7,
#' or a backend that says so in its own words) and INPUT_TOO_LONG (17).
#' @noRd
abort_with_long_hint <- function(e, secs, call) {
  msg <- conditionMessage(e)
  oom <- grepl("(status 7)", msg, fixed = TRUE) ||
    grepl("out of memory", msg, ignore.case = TRUE)
  too_long <- grepl("(status 17)", msg, fixed = TRUE)
  if (secs <= long_audio_seconds || !(oom || too_long)) {
    return(invisible(NULL))
  }
  cli::cli_abort(
    c(
      "{msg}",
      "i" = if (oom) {
        "{.fn transcribe_long} transcribes {format_duration(secs)} of audio in chunks, each of which needs far less memory."
      } else {
        "{.fn transcribe_long} transcribes it in chunks that each fit the model's limit."
      }
    ),
    call = call
  )
}

#' Warn that a run stopped before the end of the audio, as the library says
#' @noRd
warn_partial <- function(res) {
  # 18 is OUTPUT_TRUNCATED, 19 OUTPUT_REPETITION.
  if (!res$status %in% c(18L, 19L)) {
    return(invisible(FALSE))
  }
  why <- if (identical(res$status, 18L)) {
    "The model ran out of room for output before the end of the audio."
  } else {
    "The model began repeating itself and was stopped."
  }
  cli::cli_warn(c(
    "The transcript is partial.",
    "x" = why,
    "i" = "{.fn transcribe_long} transcribes in shorter chunks, and runs a chunk that stops like this again as two halves."
  ))
  invisible(TRUE)
}

#' Warn when a transcript with status OK ends long before the audio does
#'
#' The library cannot tell a model that emits end-of-stream early from one
#' that reached the end, so this is the only place an early stop shows up.
#' @noRd
warn_coverage <- function(res) {
  secs <- res$audio_seconds
  seg <- res$segments
  if (
    !identical(res$status, 0L) ||
      identical(res$timestamp_kind, "none") ||
      nrow(seg) == 0L ||
      is.na(secs)
  ) {
    return(invisible(FALSE))
  }
  last <- max(seg$end, na.rm = TRUE)
  if (!is.finite(last) || secs - last <= max(180, 0.05 * secs)) {
    return(invisible(FALSE))
  }
  cli::cli_warn(c(
    "The transcript ends at {format_mmss(last)} of {format_mmss(secs)}.",
    "i" = "Unless the rest is silence, the model stopped early without reporting it.",
    "i" = "{.fn transcribe_long} transcribes long recordings in chunks."
  ))
  invisible(TRUE)
}

#' Seconds as m:ss, minutes unbounded ("60:38")
#' @noRd
format_mmss <- function(seconds) {
  s <- as.integer(round(seconds))
  sprintf("%d:%02d", s %/% 60L, s %% 60L)
}

#' Transcribe several clips in one call
#'
#' Runs a batch of utterances through one session. Families with a batched
#' compute path process them in a single device dispatch; others fall back to
#' running each in turn, so every model accepts this call.
#'
#' Unlike [transcribe_run()], a malformed single utterance fails only that
#' utterance: the call succeeds and the failure is reported in that element's
#' `status`.
#'
#' @inheritParams transcribe_run
#' @param audios A list of numeric PCM vectors, or a character vector of file
#'   paths.
#' @param progress Whether to show progress. Defaults to `TRUE` in interactive
#'   sessions. Decoding the inputs is a real bar with a percentage; the
#'   transcription itself is one native call with no position reporting, so it
#'   falls back to the same spinner [transcribe_run()] uses, with the same wait
#'   before it first moves (see Details there).
#'
#' @return A list of [transcribe_result] objects, one per input.
#'
#' @examplesIf FALSE
#' res <- transcribe_run_batch(s, list(pcm1, pcm2))
#' vapply(res, function(r) r$text, character(1))
#'
#' @export
transcribe_run_batch <- function(
  session,
  audios,
  task = "transcribe",
  language = NULL,
  target_language = NULL,
  timestamps = "auto",
  diarize = NULL,
  pnc = NULL,
  itn = NULL,
  vocabulary = NULL,
  prompt = NULL,
  transcript_style = NULL,
  keep_special_tags = FALSE,
  spec_k_drafts = NULL,
  family = NULL,
  interruptible = TRUE,
  progress = NULL,
  verbose = FALSE
) {
  ptr <- session_ptr(session)

  if (is.character(audios)) {
    audios <- as.list(audios)
  }
  if (!is.list(audios) || length(audios) == 0L) {
    cli::cli_abort(
      "{.arg audios} must be a non-empty list of PCM vectors or file paths."
    )
  }

  progress <- progress %||% interactive()
  if (isTRUE(progress) && length(audios) > 1L) {
    id <- cli::cli_progress_bar(
      "Reading audio",
      total = length(audios),
      .envir = environment()
    )
    pcms <- vector("list", length(audios))
    for (i in seq_along(audios)) {
      pcms[[i]] <- as_pcm(audios[[i]])
      cli::cli_progress_update(id = id, .envir = environment())
    }
    cli::cli_progress_done(id = id)
  } else {
    pcms <- lapply(audios, as_pcm)
  }

  opts <- build_run_opts(
    task = task,
    language = language,
    target_language = target_language,
    timestamps = timestamps,
    pnc = pnc,
    itn = itn,
    diarize = diarize,
    vocabulary = vocabulary,
    prompt = prompt,
    transcript_style = transcript_style,
    keep_special_tags = keep_special_tags,
    spec_k_drafts = spec_k_drafts,
    family = family
  )

  if (isTRUE(verbose)) {
    old_verbosity <- transcribe_set_verbosity("info")
    on.exit(transcribe_set_verbosity(old_verbosity), add = TRUE)
  }
  total_seconds <- sum(vapply(pcms, length, numeric(1))) / 16000
  tick <- maybe_ticker(
    progress,
    verbose,
    total_seconds,
    label = paste0(
      "Transcribing ",
      length(pcms),
      " clip",
      if (length(pcms) != 1L) "s" else "",
      ","
    ),
    envir = environment()
  )

  raws <- with_native_log(
    cpp_run_batch(ptr, pcms, opts, isTRUE(interruptible), tick, tick_interval())
  )

  out <- vector("list", length(raws))
  for (i in seq_along(raws)) {
    secs <- if (i <= length(pcms)) length(pcms[[i]]) / 16000 else NA_real_
    out[[i]] <- new_transcribe_result(raws[[i]], audio_seconds = secs)
  }

  failed <- vapply(out, function(r) !identical(r$status, 0L), logical(1))
  if (any(failed)) {
    cli::cli_warn(c(
      "{sum(failed)} of {length(out)} utterance{?s} failed.",
      "i" = "Inspect {.code result[[i]]$status_message} for details."
    ))
  }
  out
}

#' Transcribe audio in one call
#'
#' The high-level entry point: loads the model if needed, transcribes, and
#' returns the result. For repeated transcription with one model, load it once
#' with [transcribe_load_model()] and pass the model object (or reuse a
#' [transcribe_session()]) so it is not re-read from disk each time.
#'
#' @inheritParams transcribe_run
#' @param audio A numeric vector of 16 kHz mono PCM, or a path to an audio file.
#' @param model A path to a `.gguf` file, the name of a model from
#'   [transcribe_models()] (downloaded on demand, see
#'   [transcribe_download_model()]), a `transcribe_model`, or a
#'   `transcribe_session`.
#' @param n_threads Number of CPU threads. `NULL` lets the library decide.
#'   Ignored when `model` is already a session.
#'
#' @return A [transcribe_result] object.
#'
#' @examplesIf FALSE
#' res <- transcribe("speech.wav", "model.gguf")
#' res$text
#' res$segments
#'
#' @seealso [transcribe_run()] for reusing a session
#' @export
transcribe <- function(
  audio,
  model,
  task = "transcribe",
  language = NULL,
  target_language = NULL,
  timestamps = "auto",
  diarize = NULL,
  pnc = NULL,
  itn = NULL,
  vocabulary = NULL,
  prompt = NULL,
  transcript_style = NULL,
  keep_special_tags = FALSE,
  spec_k_drafts = NULL,
  family = NULL,
  n_threads = NULL,
  interruptible = TRUE,
  progress = NULL,
  verbose = FALSE
) {
  session <- as_session(model, n_threads = n_threads)

  transcribe_run(
    session,
    audio,
    task = task,
    language = language,
    target_language = target_language,
    timestamps = timestamps,
    diarize = diarize,
    pnc = pnc,
    itn = itn,
    vocabulary = vocabulary,
    prompt = prompt,
    transcript_style = transcript_style,
    keep_special_tags = keep_special_tags,
    spec_k_drafts = spec_k_drafts,
    family = family,
    interruptible = interruptible,
    progress = progress,
    verbose = verbose
  )
}

#' Coerce a model path / model / session into a session
#' @noRd
as_session <- function(model, n_threads = NULL) {
  if (inherits(model, "transcribe_session")) {
    return(model)
  }
  if (inherits(model, "transcribe_model")) {
    return(transcribe_session(model, n_threads = n_threads))
  }
  if (is.character(model) && length(model) == 1L) {
    path <- resolve_model_path(model, arg = "model")
    # One-shot path: the native session owns the model it loads, so a single
    # finalizer frees both.
    n_threads <- check_scalar_int(n_threads) %||% 0L
    sptr <- tryCatch(
      with_native_log(cpp_open(path, "auto", 0L, n_threads, "auto", 0L)),
      error = function(e) {
        # 20 is TRANSCRIBE_ERR_UNSUPPORTED_ROLE: not a transcription model.
        if (grepl("(status 20)", conditionMessage(e), fixed = TRUE)) {
          cli::cli_abort(
            c(
              "{.file {basename(path)}} is not a transcription model.",
              "i" = "A diarization model goes to {.fn transcribe_diarize}."
            ),
            parent = e,
            call = NULL
          )
        }
        stop(e)
      }
    )
    mptr <- cpp_session_model(sptr)
    mdl <- if (is.null(mptr)) NULL else new_transcribe_model(mptr, path)
    return(new_transcribe_session(sptr, mdl))
  }
  cli::cli_abort(
    "{.arg model} must be a path to a {.file .gguf} file, a {.cls transcribe_model} or a {.cls transcribe_session}."
  )
}

#' Coerce audio input (vector or path) to a PCM vector
#' @noRd
as_pcm <- function(audio) {
  if (is.character(audio) && length(audio) == 1L) {
    return(transcribe_read_audio(audio))
  }
  check_pcm(audio)
}
