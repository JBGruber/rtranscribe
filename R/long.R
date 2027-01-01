# Long recordings: chunk, stitch and attribute speakers ----------------------
#
# The helpers here take plain vectors and tibbles, so every step of
# transcribe_long() can be tested without a model.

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
#' and chunk k + 1 then drops its segments that start before that segment
#' ends, which is where the overlap is deduplicated. Words and tokens follow
#' their segment and are renumbered. With `by_time = FALSE` (no timestamps)
#' the pieces are simply concatenated.
#'
#' @return A list of `segments` (with `chunk` and `chunk_speaker` added),
#'   `words`, `tokens` and `speakers` (with `chunk` added).
#' @noRd
stitch_chunks <- function(pieces, cuts, by_time = TRUE) {
  n <- length(pieces)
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
      lo <- max(lo_cut[[k]], prev_end)
      keep <- seg$start >= lo & seg$start < hi_cut[[k]]
      keep[is.na(keep)] <- FALSE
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

    if (nrow(speakers) > 0L) {
      if (by_time) {
        ks <- speakers$start >= lo_cut[[k]] & speakers$start < hi_cut[[k]]
        speakers <- speakers[ks %in% TRUE, , drop = FALSE]
      }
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

#' The diarization speaker for each [start, end] interval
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
