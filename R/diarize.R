# Speaker diarization (the DIARIZE role) -------------------------------------

#' Who spoke when
#'
#' Runs a speaker-diarization model over a whole recording and returns its
#' speaker turns. A diarization model produces no text: pair its turns with
#' a transcript by time.
#'
#' This is a different thing from `transcribe_run(diarize = TRUE)`, which asks
#' a transcription model that can attribute speakers (MOSS-Transcribe-Diarize,
#' for one) to label its own segments. A diarization model keeps speaker ids
#' stable across a whole meeting, where a transcription model's ids only hold
#' within one run. [transcribe_long()] uses one that way, to give a chunked
#' transcript speaker ids that hold from start to end.
#'
#' Models that serve this role report `"diarize"` in `model$roles`. Two are in
#' [transcribe_models()]: `"Nemotron-3-Diarization"` (up to 8 speakers, 109 MB)
#' and `"diar_streaming_sortformer_4spk-v2.1"` (up to 4 speakers, 139 MB).
#' Memory use does not grow with the length of the recording.
#'
#' @param audio A numeric vector of 16 kHz mono PCM, or a path to an audio
#'   file.
#' @param model A diarization model: a path to a `.gguf` file, a name from
#'   [transcribe_models()] (downloaded on demand, after asking), or a
#'   `transcribe_model` from [transcribe_load_model()].
#' @param n_threads Number of CPU threads. `NULL` lets the library decide.
#' @inheritParams transcribe_run
#' @param progress Whether to show a live status line while the model runs.
#'   `NULL` (default) enables it in interactive sessions outside knitr. As
#'   with [transcribe_run()], it shows elapsed time, not a percentage.
#'
#' @return A tibble with one row per speaker turn, ordered by time: `start`
#'   and `end` in seconds, `speaker_id` (numbered from 1 in order of first
#'   appearance) and `p` (the model's confidence, `NA` when it reports none).
#'   Turns of different speakers may overlap. The stage timings are attached as
#'   the `"timings"` attribute.
#'
#' @examplesIf FALSE
#' turns <- transcribe_diarize("meeting.mp4", "Nemotron-3-Diarization")
#' turns
#' table(turns$speaker_id)
#'
#' @seealso [transcribe_long()] to attach these speakers to a transcript.
#' @export
transcribe_diarize <- function(
  audio,
  model,
  n_threads = NULL,
  interruptible = TRUE,
  progress = NULL,
  verbose = FALSE
) {
  model <- as_diarize_model(model)
  pcm <- as_pcm(audio)
  n_threads <- check_scalar_int(n_threads) %||% 0L

  sptr <- with_native_log(cpp_diarize_session_init(model$ptr, n_threads))

  if (isTRUE(verbose)) {
    old_verbosity <- transcribe_set_verbosity("info")
    on.exit(transcribe_set_verbosity(old_verbosity), add = TRUE)
  }
  tick <- maybe_ticker(
    progress,
    verbose,
    length(pcm) / 16000,
    label = "Diarizing",
    envir = environment()
  )

  raw <- with_native_log(
    cpp_diarize_run(sptr, pcm, isTRUE(interruptible), tick, tick_interval())
  )
  turns <- as_result_tbl(raw$segments)
  turns <- turns[order(turns$start, turns$end, turns$speaker_id), , drop = FALSE]
  attr(turns, "timings") <- raw$timings
  turns
}

#' Coerce a path / name / model into a model that serves the DIARIZE role
#' @noRd
as_diarize_model <- function(model, arg = "model") {
  if (is.character(model) && length(model) == 1L) {
    model <- transcribe_load_model(model)
  }
  if (!inherits(model, "transcribe_model")) {
    cli::cli_abort(
      "{.arg {arg}} must be a path, a model name or a {.cls transcribe_model}, not {.obj_type_friendly {model}}."
    )
  }
  if (!"diarize" %in% model$roles) {
    cli::cli_abort(c(
      "{.file {basename(model$path)}} is not a diarization model.",
      "i" = "It serves the {.val {model$roles}} role{?s}.",
      "i" = "Diarization models include {.val Nemotron-3-Diarization}; see {.fn transcribe_models}."
    ))
  }
  model
}
