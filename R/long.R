# Long recordings: chunk, stitch and attribute speakers ----------------------
#
# The helpers here take plain vectors and tibbles, so every step of
# transcribe_long() can be tested without a model.

#' Transcribe a long recording in chunks
#'
#' Cuts a recording into chunks at quiet points, transcribes them one after
#' the other with one session, and stitches the pieces back into a single
#' result. Use it for recordings of more than about 20 minutes with models
#' that have a hard cap on input length, such as MOSS-Transcribe-Diarize:
#' there one pass over an hour runs out of GPU memory, or takes hours on the
#' CPU, while ten-minute chunks take minutes. With `diarizer`, speaker ids
#' come from one diarization of the whole recording, so they hold from start
#' to end.
#'
#' @section Chunks:
#' The recording is split into `ceiling(duration / chunk_seconds)` chunks of
#' equal target length. Each cut is moved to the quietest half second in the
#' 30 seconds before its target. Each chunk is transcribed together with the
#' first `overlap_seconds` of the next one, and the overlap is removed again
#' when stitching: a chunk keeps the segments that start before its cut, a
#' segment that straddles the cut is kept whole, and the next chunk drops its
#' segments that lie mostly (by their midpoint) before that segment ends. A
#' segment of the next chunk that reaches well past it is kept, so a word or
#' two at a cut can appear twice rather than a sentence going missing.
#'
#' A chunk that ends with status `OUTPUT_REPETITION` or `OUTPUT_TRUNCATED` is
#' run again as two halves, split at its quietest point; the model may not
#' loop on different audio. A half that stops the same way is split again, down
#' to an eighth of a chunk. If that still fails, its partial transcript is kept
#' and the status says so.
#'
#' Models without a hard length limit (`effective_max_audio` is `Inf` in
#' [transcribe_session_limits()]), such as Whisper and Parakeet, window long
#' audio internally. For them the recording is transcribed in one run unless
#' `chunk_seconds` is given explicitly, and `diarizer` still applies. If
#' `chunk_seconds` is more than a third of a session's limit, it is lowered to
#' that, with a message.
#'
#' With `timestamps = "none"` there are no times to deduplicate by, so the
#' overlap is set to 0 and the chunks are joined end to end.
#'
#' @section Speakers:
#' * With `diarizer`, the whole recording is diarized once with
#'   [transcribe_diarize()], before transcription starts. Each segment goes to
#'   the speaker with the largest total overlap, summed over all of that
#'   speaker's turns; a segment that overlaps no turn goes to the nearest one.
#'   When the model returns word timestamps, words are attributed one by one
#'   and a segment is split where the speaker changes. This works with models
#'   that cannot diarize themselves, such as Parakeet.
#' * Without `diarizer`, a model that labels speakers (MOSS with
#'   `diarize = TRUE`, say) does so per chunk, and its labels mean nothing
#'   across chunks. They are linked through the overlaps instead: labels that
#'   speak at the same time in an overlap are matched, and a label that
#'   cannot be matched, such as someone who is silent during an overlap, gets
#'   a new id. This can split one person into several ids (on a meeting with
#'   8 people, 24 ids), so a warning says so. The model's own labels are kept
#'   in `segments$chunk_speaker`.
#' * With neither, speaker columns stay `NA`.
#'
#' A diarizer is never downloaded unless you name one.
#'
#' @section Checkpoints:
#' With `checkpoint`, the state is saved to that `.rds` file after the
#' diarization and after every chunk. Calling `transcribe_long()` again with
#' the same recording, settings and `checkpoint` skips what is done, so an
#' interrupted run (<kbd>Ctrl</kbd>+<kbd>C</kbd>, a crash) picks up where it
#' stopped. The file is kept afterwards: delete it yourself. A checkpoint
#' written for a different recording or different settings is an error
#' rather than being overwritten.
#'
#' @inheritParams transcribe
#' @param model A transcription model: a path to a `.gguf` file, a name from
#'   [transcribe_models()], a `transcribe_model`, or a `transcribe_session`.
#' @param chunk_seconds Target length of a chunk in seconds. The default, 10
#'   minutes, was verified on hour-long meetings with MOSS. Shorter chunks run
#'   faster but give the model less context.
#' @param overlap_seconds Seconds of the next chunk each chunk also
#'   transcribes, at most half of `chunk_seconds`. The overlap is what lets
#'   the pieces be joined without cutting a sentence in half.
#' @param diarizer A diarization model for speaker ids: a path, a name such
#'   as `"Nemotron-3-Diarization"` (downloaded on demand, after asking), or a
#'   `transcribe_model`. `NULL` (default) uses none.
#' @param diarize Passed to [transcribe_run()]: whether the transcription
#'   model labels speakers itself.
#' @param ... Further arguments to [transcribe_run()], such as `language`,
#'   `timestamps`, `vocabulary` or `family`.
#' @param n_threads Number of CPU threads, for the transcription model (unless
#'   `model` is already a session) and the diarizer. `NULL` lets the library
#'   decide.
#' @param progress Whether to show a progress bar over the chunks, with an
#'   estimate of the time left. `NULL` (default) enables it in interactive
#'   sessions outside knitr. A recording that runs in one piece shows the
#'   status line of [transcribe_run()] instead.
#' @param checkpoint Path to an `.rds` file to keep finished chunks in, or
#'   `NULL` (default). See the Checkpoints section.
#'
#' @return A [transcribe_result], with these differences:
#'   * `segments` has two more columns: `chunk`, the chunk a segment comes
#'     from, and `chunk_speaker`, the transcription model's own speaker label
#'     within that chunk.
#'   * `speakers` holds the diarizer's turns when there is a diarizer.
#'   * `raw_text` has one element per chunk, overlap included.
#'   * `timings` are summed over chunks, plus `diarize`, the seconds the
#'     diarizer took.
#'   * `status` is the first chunk status that is not OK, and `truncated` is
#'     `TRUE` if any chunk was truncated.
#'   * `chunks` is a tibble with one row per chunk: `from` and `cut` delimit
#'     the stretch it is kept for, `to` is where its audio ended, and
#'     `status`, `status_message`, `truncated` and `elapsed` (seconds) describe
#'     its run.
#'
#' @examplesIf FALSE
#' res <- transcribe_long(
#'   "meeting.mp4",
#'   "MOSS-Transcribe-Diarize",
#'   diarizer = "Nemotron-3-Diarization",
#'   checkpoint = "meeting-progress.rds"
#' )
#' res$chunks
#' as.data.frame(res)
#'
#' # Word times and speaker ids from a model that cannot diarize itself.
#' transcribe_long("meeting.mp4", "parakeet-tdt-0.6b-v3",
#'                 diarizer = "Nemotron-3-Diarization", timestamps = "word")
#'
#' @seealso [transcribe()] for recordings that fit one run,
#'   [transcribe_diarize()] for speaker turns alone.
#' @export
transcribe_long <- function(
  audio,
  model,
  chunk_seconds = 600,
  overlap_seconds = 30,
  diarizer = NULL,
  diarize = NULL,
  ...,
  n_threads = NULL,
  progress = NULL,
  checkpoint = NULL
) {
  sample_rate <- 16000
  chunk_set <- !missing(chunk_seconds)
  check_seconds(chunk_seconds, "chunk_seconds", positive = TRUE)
  check_seconds(overlap_seconds, "overlap_seconds")
  if (overlap_seconds > chunk_seconds / 2) {
    cli::cli_abort(c(
      "{.arg overlap_seconds} must be at most half of {.arg chunk_seconds}.",
      "x" = "You gave {overlap_seconds} and {chunk_seconds}."
    ))
  }
  if (
    !is.null(checkpoint) &&
      (!is.character(checkpoint) || length(checkpoint) != 1L || is.na(checkpoint))
  ) {
    cli::cli_abort("{.arg checkpoint} must be a single file path or {.code NULL}.")
  }
  dots <- check_long_dots(list(...), diarize)
  progress <- progress %||%
    (interactive() && !isTRUE(getOption("knitr.in.progress")))
  interruptible <- dots$interruptible %||% TRUE

  if (!is.null(diarizer)) {
    diarizer <- as_diarize_model(diarizer, arg = "diarizer")
  }
  session <- as_session(model, n_threads = n_threads)
  pcm <- as_pcm(audio)
  duration <- length(pcm) / sample_rate

  caps <- if (!is.null(session$model)) transcribe_capabilities(session$model)
  by_time <- !identical(dots$timestamps, "none") &&
    !identical(caps$max_timestamp_kind, "none")
  if (!by_time) {
    overlap_seconds <- 0
  }

  max_audio <- transcribe_session_limits(session)$effective_max_audio
  if (is.finite(max_audio) || chunk_set) {
    if (is.finite(max_audio) && chunk_seconds > max_audio / 3) {
      chunk_seconds <- floor(max_audio / 3)
      overlap_seconds <- min(overlap_seconds, chunk_seconds / 2)
      cli::cli_inform(
        "Lowering {.arg chunk_seconds} to {chunk_seconds}: this session takes at most {round(max_audio)} seconds of audio per run."
      )
    }
    plan <- plan_cuts(pcm, chunk_seconds, overlap_seconds, sample_rate)
  } else {
    plan <- chunk_table(0, duration, 0, duration)
  }
  plan$depth <- rep(0L, nrow(plan))

  key <- list(
    samples = length(pcm),
    probe = sum(pcm[seq.int(1L, length(pcm), by = 7919L)]),
    model = basename(session$model$path %||% ""),
    chunk_seconds = chunk_seconds,
    overlap_seconds = overlap_seconds,
    diarize = diarize,
    diarizer = if (!is.null(diarizer)) basename(diarizer$path),
    options = dots[setdiff(names(dots), c("interruptible", "verbose"))]
  )
  state <- list(
    key = key,
    plan = plan,
    pieces = list(),
    elapsed = numeric(0),
    turns = NULL,
    diarize_seconds = NA_real_
  )
  if (!is.null(checkpoint) && file.exists(checkpoint)) {
    old <- readRDS(checkpoint)
    if (!identical(old$key, key)) {
      cli::cli_abort(c(
        "{.file {checkpoint}} is a checkpoint for a different recording or different settings.",
        "i" = "Delete it, or pass another {.arg checkpoint} path."
      ))
    }
    state <- old
    cli::cli_inform(
      "Resuming from {.file {checkpoint}}: {length(state$pieces)} of {nrow(state$plan)} chunk{?s} done."
    )
  }
  save_state <- function() {
    if (!is.null(checkpoint)) {
      tmp <- paste0(checkpoint, ".tmp")
      saveRDS(state, tmp)
      file.rename(tmp, checkpoint)
    }
  }

  if (!is.null(diarizer) && is.null(state$turns)) {
    t0 <- Sys.time()
    state$turns <- transcribe_diarize(
      pcm,
      diarizer,
      n_threads = n_threads,
      interruptible = interruptible,
      progress = progress
    )
    state$diarize_seconds <- as.numeric(difftime(Sys.time(), t0, units = "secs"))
    save_state()
  }

  # transcribe_run() would otherwise point each chunk at transcribe_long().
  old_in_long <- the$in_long
  the$in_long <- TRUE
  on.exit(the$in_long <- old_in_long, add = TRUE)

  i <- length(state$pieces) + 1L
  bar <- NULL
  if (isTRUE(progress) && nrow(state$plan) > 1L) {
    bar <- cli::cli_progress_bar(
      format = "Transcribing {cli::pb_bar} {cli::pb_current}/{cli::pb_total} chunks | ETA {cli::pb_eta}",
      total = nrow(state$plan),
      .envir = environment()
    )
    cli::cli_progress_update(id = bar, set = i - 1L, force = TRUE, .envir = environment())
  }
  inner_progress <- isTRUE(progress) && is.null(bar)
  split_told <- FALSE

  while (i <= nrow(state$plan)) {
    row <- state$plan[i, ]
    slice <- pcm[(round(row$from * sample_rate) + 1L):round(row$to * sample_rate)]
    t0 <- Sys.time()
    res <- transcribe_run(
      session,
      slice,
      diarize = diarize,
      progress = inner_progress,
      ...
    )
    secs <- as.numeric(difftime(Sys.time(), t0, units = "secs"))
    rm(slice)

    # 18 is OUTPUT_TRUNCATED, 19 OUTPUT_REPETITION. Once is not always
    # enough: on a 60-minute meeting a half looped again where its quarters
    # did not.
    if (res$status %in% c(18L, 19L) && row$depth < max_split_depth) {
      halves <- split_chunk(pcm, row, overlap_seconds, sample_rate)
      if (!is.null(halves)) {
        inform_split(res$status, row$from, row$to, first = !split_told)
        split_told <- TRUE
        state$plan <- rbind(
          state$plan[seq_len(i - 1L), ],
          halves,
          state$plan[-seq_len(i), ]
        )
        if (!is.null(bar)) {
          cli::cli_progress_update(id = bar, total = nrow(state$plan), .envir = environment())
        }
        next
      }
    }

    state$pieces[[i]] <- shift_times(res, row$from)
    state$elapsed[[i]] <- secs
    save_state()
    if (!is.null(bar)) {
      cli::cli_progress_update(id = bar, set = i, .envir = environment())
    }
    i <- i + 1L
  }
  if (!is.null(bar)) {
    cli::cli_progress_done(id = bar, .envir = environment())
  }

  long_result(state, by_time, duration)
}

#' Assemble the stitched result of transcribe_long()
#' @noRd
long_result <- function(state, by_time, duration) {
  pieces <- state$pieces
  plan <- state$plan
  n <- nrow(plan)
  status <- vapply(pieces, function(p) as.integer(p$status), integer(1))
  out <- stitch_chunks(
    pieces,
    cuts = plan$cut[-n],
    by_time = by_time,
    partial = status != 0L
  )
  seg <- out$segments

  if (!is.null(state$turns)) {
    turns <- state$turns
    attr(turns, "timings") <- NULL
    a <- assign_speakers(seg, turns, words = out$words, tokens = out$tokens)
    seg <- a$segments
    out$words <- a$words
    out$tokens <- a$tokens
    out$speakers <- turns
  } else if (n > 1L && by_time && any(!is.na(seg$chunk_speaker))) {
    turns <- bind_tbls(lapply(seq_len(n), function(k) {
      s <- pieces[[k]]$segments
      tibble::tibble(
        chunk = rep(k, nrow(s)),
        start = s$start,
        end = s$end,
        speaker_id = s$speaker_id
      )
    }))
    map <- link_speakers(
      turns,
      tibble::tibble(from = plan$from[-1L], to = plan$to[-n])
    )
    map_key <- paste(map$chunk, map$chunk_speaker)
    seg$speaker_id <- map$speaker_id[match(paste(seg$chunk, seg$chunk_speaker), map_key)]
    if (nrow(out$speakers) > 0L) {
      out$speakers$speaker_id <- map$speaker_id[
        match(paste(out$speakers$chunk, out$speakers$speaker_id), map_key)
      ]
    }
    cli::cli_warn(c(
      "Speaker ids were linked across {n} chunks through their overlaps, and may split one person into several.",
      "i" = "For ids that hold across the whole recording, pass {.code diarizer = \"Nemotron-3-Diarization\"}.",
      "i" = "The model's own labels within each chunk are in {.code segments$chunk_speaker}."
    ))
  }

  chunk_text <- vapply(pieces, function(p) p$text, character(1))
  seg_text <- trimws(seg$text %||% character(0))
  text <- if (by_time && length(seg_text) > 0L) {
    paste(seg_text[nzchar(seg_text)], collapse = " ")
  } else {
    paste(trimws(chunk_text[nzchar(trimws(chunk_text))]), collapse = " ")
  }

  messages <- vapply(pieces, function(p) p$status_message, character(1))
  first_bad <- which(status != 0L)[1L]
  pick <- if (is.na(first_bad)) 1L else first_bad
  truncated <- vapply(pieces, function(p) isTRUE(p$truncated), logical(1))
  langs <- vapply(pieces, function(p) p$language, character(1))

  timing_names <- names(pieces[[1L]]$timings)
  timings <- lapply(stats::setNames(nm = timing_names), function(nm) {
    v <- vapply(pieces, function(p) as.numeric(p$timings[[nm]] %||% NA), numeric(1))
    if (all(is.na(v))) NA_real_ else sum(v, na.rm = TRUE)
  })
  if (!is.null(state$turns)) {
    timings$diarize <- state$diarize_seconds
  }

  x <- list(
    text = text,
    raw_text = vapply(pieces, function(p) p$raw_text, character(1)),
    language = c(langs[nzchar(langs)], "")[[1L]],
    timestamp_kind = pieces[[1L]]$timestamp_kind,
    segments = seg,
    words = out$words,
    tokens = out$tokens,
    speakers = out$speakers,
    timings = timings,
    status = status[[pick]],
    status_message = messages[[pick]],
    aborted = any(vapply(pieces, function(p) isTRUE(p$aborted), logical(1))),
    truncated = any(truncated),
    chunks = tibble::tibble(
      from = plan$from,
      cut = plan$cut,
      to = plan$to,
      status = status,
      status_message = messages,
      truncated = truncated,
      elapsed = state$elapsed
    )
  )
  new_transcribe_result(x, audio_seconds = duration)
}

#' Validate what transcribe_long() passes on to transcribe_run()
#'
#' Done before anything is loaded or run, so a typo fails in a second rather
#' than after a diarization.
#' @noRd
check_long_dots <- function(dots, diarize, call = rlang::caller_env()) {
  nm <- names(dots) %||% rep("", length(dots))
  if (any(!nzchar(nm))) {
    cli::cli_abort("Arguments in {.arg ...} must be named.", call = call)
  }
  allowed <- setdiff(
    names(formals(transcribe_run)),
    c("session", "audio", "diarize", "progress")
  )
  bad <- setdiff(nm, allowed)
  if (length(bad)) {
    cli::cli_abort(
      c(
        "{.arg {bad}} {?is not an argument/are not arguments} of {.fn transcribe_run}.",
        "i" = "{.fn transcribe_long} passes {.arg ...} on to it."
      ),
      call = call
    )
  }
  if (identical(dots$task, "instruct")) {
    cli::cli_abort(
      c(
        "{.fn transcribe_long} does not take {.code task = \"instruct\"}.",
        "i" = "An instruction is answered per run, so each chunk would get its own answer."
      ),
      call = call
    )
  }
  run_args <- intersect(nm, names(formals(build_run_opts)))
  do.call(build_run_opts, c(dots[run_args], list(diarize = diarize)))
  dots
}

#' @noRd
check_seconds <- function(x, arg, positive = FALSE, call = rlang::caller_env()) {
  ok <- is.numeric(x) && length(x) == 1L && is.finite(x) &&
    (if (positive) x > 0 else x >= 0)
  if (!ok) {
    cli::cli_abort(
      "{.arg {arg}} must be a single {if (positive) 'positive' else 'non-negative'} number of seconds.",
      call = call
    )
  }
  invisible(x)
}

#' How many times a failing chunk is halved: down to an eighth
#' @noRd
max_split_depth <- 3L

#' Say that a stretch is being transcribed again in two pieces
#'
#' Named by its times: chunk numbers shift when a chunk is split, so a second
#' split of the same stretch would otherwise carry the same number.
#' @noRd
inform_split <- function(status, from, to, first = FALSE) {
  # 18 is OUTPUT_TRUNCATED, 19 OUTPUT_REPETITION.
  why <- if (identical(status, 18L)) {
    "ran out of room for output"
  } else {
    "got stuck repeating itself"
  }
  msg <- c(
    "i" = "The model {why} between {format_mmss(from)} and {format_mmss(to)}.",
    " " = "Transcribing that stretch again as two shorter pieces."
  )
  if (first) {
    msg <- c(
      msg,
      "i" = "Nothing to do: this is handled automatically, and the result's {.code chunks} table shows how each piece ended."
    )
  }
  cli::cli_inform(msg)
}

#' Split a chunk in two at its quietest point, for a retry
#'
#' The split is searched in the middle half of the chunk's kept stretch, so
#' neither half is tiny. Returns `NULL` for a chunk too short to split.
#' @noRd
split_chunk <- function(pcm, row, overlap_seconds, sample_rate = 16000) {
  len <- row$cut - row$from
  if (len < 2) {
    return(NULL)
  }
  at <- quietest_point(
    pcm,
    row$from + len / 4,
    row$cut - len / 4,
    prefer = row$from + len / 2,
    sample_rate = sample_rate
  )
  tibble::tibble(
    from = c(row$from, at),
    cut = c(at, row$cut),
    to = c(min(at + overlap_seconds, row$to), row$to),
    depth = rep(row$depth + 1L, 2L)
  )
}

#' Centre of the quietest stretch of audio between two times
#'
#' Energy is the mean square over `frame_seconds` frames, summed over windows
#' of `quiet_seconds`. Ties (digital silence, typically) go to the window
#' whose centre is nearest `prefer`. Only the samples between `lo` and `hi`
#' are touched, so this is cheap on an hour of PCM.
#' @noRd
quietest_point <- function(
  pcm,
  lo,
  hi,
  prefer = hi,
  sample_rate = 16000,
  quiet_seconds = 0.5,
  frame_seconds = 0.1
) {
  flen <- max(1L, as.integer(round(frame_seconds * sample_rate)))
  k <- max(1L, as.integer(round(quiet_seconds / frame_seconds)))
  first <- max(0L, as.integer(ceiling(lo * sample_rate)))
  last <- min(length(pcm), as.integer(floor(hi * sample_rate)))
  nf <- (last - first) %/% flen
  if (nf < k) {
    return(round(prefer * sample_rate) / sample_rate)
  }
  x <- pcm[first + seq_len(nf * flen)]
  e <- colMeans(matrix(x * x, nrow = flen))
  cs <- c(0, cumsum(e))
  w <- cs[(k + 1L):(nf + 1L)] - cs[seq_len(nf - k + 1L)]
  centre <- (first + (seq_along(w) - 1L) * flen + k * flen / 2) / sample_rate
  ties <- which(w <= min(w) + 1e-10)
  centre[ties[which.min(abs(centre[ties] - prefer))]]
}

#' Plan the chunks of a long recording
#'
#' `ceiling(duration / chunk_seconds)` chunks of equal target length, so the
#' last one is not a short tail with little context. Each cut is moved to the
#' quietest half second in the `search_seconds` before its target (at most
#' half a chunk, so chunks stay between half and one and a half targets).
#'
#' @return A tibble with one row per chunk: `from` and `cut` delimit the part
#'   of the recording the chunk is kept for, `to` is where the audio handed to
#'   the model ends (`cut` plus the overlap, within the recording).
#' @noRd
plan_cuts <- function(
  pcm,
  chunk_seconds,
  overlap_seconds = 0,
  sample_rate = 16000,
  search_seconds = 30
) {
  duration <- length(pcm) / sample_rate
  n <- max(1L, as.integer(ceiling(duration / chunk_seconds)))
  cuts <- numeric(0)
  if (n > 1L) {
    len <- duration / n
    search <- min(search_seconds, len / 2)
    targets <- len * seq_len(n - 1L)
    cuts <- vapply(
      targets,
      function(t) {
        quietest_point(pcm, t - search, t, prefer = t, sample_rate = sample_rate)
      },
      numeric(1)
    )
  }
  chunk_table(c(0, cuts), c(cuts, duration), overlap_seconds, duration)
}

#' @noRd
chunk_table <- function(from, cut, overlap_seconds, duration) {
  tibble::tibble(
    from = from,
    cut = cut,
    to = pmin(cut + overlap_seconds, duration)
  )
}

#' Shift every timestamp in a chunk's result by the chunk's start
#' @noRd
shift_times <- function(x, by) {
  for (tbl in c("segments", "words", "tokens", "speakers")) {
    if (!is.null(x[[tbl]]) && nrow(x[[tbl]]) > 0L) {
      x[[tbl]]$start <- x[[tbl]]$start + by
      x[[tbl]]$end <- x[[tbl]]$end + by
    }
  }
  x
}

#' Join chunk results into one set of tables
#'
#' `pieces` are chunk results already shifted to recording time, `cuts` the
#' `length(pieces) - 1` boundaries between them. Chunk k keeps the segments
#' that start before cut k. A segment that straddles the cut is kept whole,
#' and chunk k + 1 then drops its segments whose midpoint lies before that
#' segment ends, which is where the overlap is deduplicated. (Dropping every
#' segment that merely *starts* before it loses text whenever the models
#' segment the overlap differently: whisper on jfk.wav in 4 s chunks lost
#' "not what your country can do for you".) Words and tokens follow their
#' segment and are renumbered. With `by_time = FALSE` (no timestamps) the
#' pieces are simply concatenated.
#'
#' A `partial` piece (one that stopped before the end of its audio) closes its
#' last segment at the end of that audio, whatever it actually covers. Its
#' segment ends are therefore capped at its cut and do not hide the next
#' piece's segments.
#'
#' @return A list of `segments` (with `chunk` and `chunk_speaker` added),
#'   `words`, `tokens` and `speakers` (with `chunk` added).
#' @noRd
stitch_chunks <- function(pieces, cuts, by_time = TRUE, partial = NULL) {
  n <- length(pieces)
  partial <- partial %||% rep(FALSE, n)
  stopifnot(length(cuts) == max(0L, n - 1L))
  lo_cut <- c(-Inf, cuts)
  hi_cut <- c(cuts, Inf)
  prev_end <- -Inf
  n_seg <- 0L
  n_word <- 0L
  out <- list(segments = list(), words = list(), tokens = list(), speakers = list())

  for (k in seq_len(n)) {
    p <- pieces[[k]]
    seg <- p$segments
    words <- p$words %||% tibble::tibble()
    tokens <- p$tokens %||% tibble::tibble()
    speakers <- p$speakers %||% tibble::tibble()

    if (by_time) {
      mid <- (seg$start + seg$end) / 2
      keep <- seg$start >= lo_cut[[k]] & seg$start < hi_cut[[k]] &
        mid >= prev_end
      keep[is.na(keep)] <- FALSE
      if (partial[[k]]) {
        seg$end <- pmin(seg$end, hi_cut[[k]])
      }
      if (any(keep)) {
        prev_end <- max(prev_end, seg$end[keep], na.rm = TRUE)
      }
    } else {
      keep <- rep(TRUE, nrow(seg))
    }

    seg_map <- rep(NA_integer_, nrow(seg))
    seg_map[keep] <- n_seg + seq_len(sum(keep))
    seg <- seg[keep, , drop = FALSE]
    seg$chunk <- rep(k, nrow(seg))
    seg$chunk_speaker <- seg$speaker_id
    n_seg <- n_seg + nrow(seg)

    word_map <- integer(0)
    if (nrow(words) > 0L) {
      new_seg <- seg_map[pmax(words$segment, 1L)]
      new_seg[words$segment < 1L] <- NA_integer_
      kw <- !is.na(new_seg)
      word_map <- rep(NA_integer_, nrow(words))
      word_map[kw] <- n_word + seq_len(sum(kw))
      words <- words[kw, , drop = FALSE]
      words$segment <- new_seg[kw]
      n_word <- n_word + nrow(words)
    }

    if (nrow(tokens) > 0L) {
      new_seg <- seg_map[pmax(tokens$segment, 1L)]
      new_seg[tokens$segment < 1L] <- NA_integer_
      kt <- !is.na(new_seg)
      tokens <- tokens[kt, , drop = FALSE]
      tokens$segment <- new_seg[kt]
      if ("word" %in% names(tokens)) {
        has_word <- tokens$word >= 1L
        tokens$word[has_word] <- word_map[tokens$word[has_word]]
        tokens$word[is.na(tokens$word)] <- 0L
      }
    }

    if (ncol(speakers) > 0L) {
      if (by_time && nrow(speakers) > 0L) {
        ks <- speakers$start >= lo_cut[[k]] & speakers$start < hi_cut[[k]]
        speakers <- speakers[ks %in% TRUE, , drop = FALSE]
      }
      # Added to empty tables too, so the pieces bind by name.
      speakers$chunk <- rep(k, nrow(speakers))
    }

    out$segments[[k]] <- seg
    out$words[[k]] <- words
    out$tokens[[k]] <- tokens
    out$speakers[[k]] <- speakers
  }

  out <- lapply(out, bind_tbls)
  reindex_result(out)
}

#' Row-bind tibbles, tolerating empty ones without columns
#' @noRd
bind_tbls <- function(x) {
  x <- Filter(function(t) !is.null(t) && ncol(t) > 0L, x)
  if (length(x) == 0L) {
    return(tibble::tibble())
  }
  tibble::as_tibble(do.call(rbind, lapply(x, as.data.frame)))
}

#' Recompute the 0-based first_* / n_* cross references after rows moved
#'
#' Segments point at their words and tokens, words at their tokens. The
#' counts follow `words$segment`, `tokens$segment` and `tokens$word`.
#' @noRd
reindex_result <- function(x) {
  seg <- x$segments
  words <- x$words
  tokens <- x$tokens
  ns <- nrow(seg)
  nw <- nrow(words)

  firsts <- function(ref, n) {
    counts <- tabulate(ref[ref >= 1L], nbins = n)
    first <- match(seq_len(n), ref) - 1L
    before <- c(0L, cumsum(counts))[seq_len(n)]
    first[is.na(first)] <- before[is.na(first)]
    list(first = as.integer(first), n = as.integer(counts))
  }

  if (ns > 0L && "n_words" %in% names(seg)) {
    f <- firsts(if (nw > 0L) words$segment else integer(0), ns)
    seg$first_word <- f$first
    seg$n_words <- f$n
  }
  tok_seg <- if (nrow(tokens) > 0L) tokens$segment else integer(0)
  if (ns > 0L && "n_tokens" %in% names(seg)) {
    f <- firsts(tok_seg, ns)
    seg$first_token <- f$first
    seg$n_tokens <- f$n
  }
  if (nw > 0L && "n_tokens" %in% names(words)) {
    tok_word <- if (nrow(tokens) > 0L && "word" %in% names(tokens)) tokens$word else integer(0)
    f <- firsts(tok_word, nw)
    words$first_token <- f$first
    words$n_tokens <- f$n
  }
  x$segments <- seg
  x$words <- words
  x
}

#' Link chunk-local speaker labels into recording-wide ids
#'
#' Consecutive chunks share an overlap window. In each window, the shared
#' speaking time between every label of chunk k (already global) and every
#' label of chunk k + 1 is summed, and pairs are matched greedily from the
#' largest shared time down. A label with no match, such as someone who is
#' silent during the overlap, gets a new id. So ids can split one person into
#' several, never merge two people the overlap tells apart.
#'
#' @param turns A tibble of `chunk`, `start`, `end`, `speaker_id` (the
#'   chunk-local label), in recording time.
#' @param windows A tibble of `from`, `to` with one row per boundary: the
#'   stretch both chunk k and chunk k + 1 transcribed.
#' @return A tibble of `chunk`, `chunk_speaker` and the global `speaker_id`,
#'   numbered from 1 in order of first appearance.
#' @noRd
link_speakers <- function(turns, windows) {
  turns <- turns[!is.na(turns$speaker_id), , drop = FALSE]
  n <- nrow(windows) + 1L
  next_id <- 0L
  maps <- vector("list", n)

  labels_in_order <- function(t) {
    t <- t[order(t$start, t$end), , drop = FALSE]
    unique(t$speaker_id)
  }

  for (k in seq_len(n)) {
    cur <- turns[turns$chunk == k, , drop = FALSE]
    local <- labels_in_order(cur)
    global <- rep(NA_integer_, length(local))

    if (k > 1L && length(local) > 0L) {
      prev <- turns[turns$chunk == k - 1L, , drop = FALSE]
      prev_map <- maps[[k - 1L]]
      prev$speaker_id <- prev_map$speaker_id[match(prev$speaker_id, prev_map$chunk_speaker)]
      shared <- shared_time(
        prev,
        cur,
        windows$from[[k - 1L]],
        windows$to[[k - 1L]]
      )
      # rows: global ids of chunk k - 1; cols: local labels of chunk k
      if (length(shared)) {
        col_of <- match(colnames(shared), as.character(local))
        while (any(shared > 0)) {
          best <- which(shared == max(shared), arr.ind = TRUE)[1L, ]
          global[[col_of[[best[[2L]]]]]] <- as.integer(rownames(shared)[[best[[1L]]]])
          shared[best[[1L]], ] <- 0
          shared[, best[[2L]]] <- 0
        }
      }
    }

    fresh <- is.na(global)
    global[fresh] <- next_id + seq_len(sum(fresh))
    next_id <- max(c(next_id, global))
    maps[[k]] <- tibble::tibble(
      chunk = rep(k, length(local)),
      chunk_speaker = as.integer(local),
      speaker_id = as.integer(global)
    )
  }
  bind_tbls(maps)
}

#' Seconds each pair of labels speaks at the same time inside a window
#' @noRd
shared_time <- function(a, b, from, to) {
  clip <- function(t) {
    t$start <- pmax(t$start, from)
    t$end <- pmin(t$end, to)
    t[t$end > t$start, , drop = FALSE]
  }
  a <- clip(a)
  b <- clip(b)
  if (nrow(a) == 0L || nrow(b) == 0L) {
    return(matrix(0, 0, 0))
  }
  ov <- pmax(outer(a$end, b$end, pmin) - outer(a$start, b$start, pmax), 0)
  ra <- sort(unique(a$speaker_id))
  rb <- sort(unique(b$speaker_id))
  ia <- outer(ra, a$speaker_id, "==") * 1
  ib <- outer(b$speaker_id, rb, "==") * 1
  m <- ia %*% ov %*% ib
  dimnames(m) <- list(as.character(ra), as.character(rb))
  m
}

#' Attribute segments (or words) to the speakers of a diarization
#'
#' Each segment goes to the speaker with the largest *total* overlap, summed
#' over all of that speaker's turns, so several short turns can outweigh one
#' long one. A segment that overlaps no turn goes to the nearest turn. When
#' word timestamps are given, words are attributed one by one and a segment
#' is split wherever the speaker changes.
#'
#' @param segments,words,tokens Result tables in recording time.
#' @param turns A tibble of `start`, `end`, `speaker_id`, as from
#'   [transcribe_diarize()].
#' @return A list of `segments`, `words` and `tokens`.
#' @noRd
assign_speakers <- function(segments, turns, words = NULL, tokens = NULL) {
  words <- words %||% tibble::tibble()
  tokens <- tokens %||% tibble::tibble()
  turns <- turns[!is.na(turns$speaker_id), , drop = FALSE]
  segments$speaker_id <- speaker_for(segments$start, segments$end, turns)

  if (nrow(words) == 0L || nrow(turns) == 0L) {
    return(list(segments = segments, words = words, tokens = tokens))
  }

  wspk <- speaker_for(words$start, words$end, turns)
  rows <- vector("list", nrow(segments))
  word_seg <- integer(nrow(words))
  first_new <- integer(nrow(segments))
  n_new <- 0L

  for (i in seq_len(nrow(segments))) {
    wi <- which(words$segment == i)
    seg <- segments[i, , drop = FALSE]
    if (length(wi) == 0L || length(unique(wspk[wi])) == 1L) {
      if (length(wi) > 0L) {
        seg$speaker_id <- wspk[wi[[1L]]]
      }
      rows[[i]] <- seg
      first_new[[i]] <- n_new + 1L
      word_seg[wi] <- n_new + 1L
      n_new <- n_new + 1L
      next
    }
    runs <- rle(wspk[wi])
    ends <- cumsum(runs$lengths)
    starts <- ends - runs$lengths + 1L
    parts <- seg[rep(1L, length(ends)), , drop = FALSE]
    for (r in seq_along(ends)) {
      w <- wi[starts[[r]]:ends[[r]]]
      parts$start[[r]] <- if (r == 1L) seg$start else words$start[[w[[1L]]]]
      parts$end[[r]] <- if (r == length(ends)) seg$end else words$end[[w[[length(w)]]]]
      parts$text[[r]] <- paste(trimws(words$text[w]), collapse = " ")
      parts$speaker_id[[r]] <- runs$values[[r]]
      word_seg[w] <- n_new + r
    }
    rows[[i]] <- parts
    first_new[[i]] <- n_new + 1L
    n_new <- n_new + length(ends)
  }

  out_seg <- bind_tbls(rows)
  words$segment <- word_seg
  if (nrow(tokens) > 0L) {
    via_word <- "word" %in% names(tokens) & tokens$word >= 1L
    new_seg <- first_new[pmax(tokens$segment, 1L)]
    new_seg[tokens$segment < 1L] <- 0L
    new_seg[via_word] <- word_seg[tokens$word[via_word]]
    tokens$segment <- new_seg
  }
  reindex_result(list(segments = out_seg, words = words, tokens = tokens))
}

#' The diarization speaker for each interval from `start` to `end`
#' @noRd
speaker_for <- function(start, end, turns) {
  n <- length(start)
  out <- rep(NA_integer_, n)
  if (n == 0L || nrow(turns) == 0L) {
    return(out)
  }
  ids <- sort(unique(turns$speaker_id))
  ind <- outer(turns$speaker_id, ids, "==") * 1
  ok <- which(!is.na(start) & !is.na(end))
  for (b in split(ok, ceiling(seq_along(ok) / 256))) {
    # pmax() keeps the dims of its first argument, so the matrix goes first
    ov <- pmax(
      outer(end[b], turns$end, pmin) - outer(start[b], turns$start, pmax),
      0
    )
    total <- ov %*% ind
    best <- ids[max.col(total, ties.method = "first")]
    none <- rowSums(total) <= 0
    if (any(none)) {
      gap <- pmax(
        outer(start[b][none], turns$end, "-"),
        -outer(end[b][none], turns$start, "-"),
        0
      )
      best[none] <- turns$speaker_id[max.col(-gap, ties.method = "first")]
    }
    out[b] <- as.integer(best)
  }
  out
}
