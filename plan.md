# Plan: long recordings with speaker diarization

Meeting recordings of an hour or more do not come back as a complete,
diarized transcript in one `transcribe_run()` call. This plan records what was
measured on 2026-12-31 and answers whether re-vendoring transcribe.cpp fixes
it: on CPU yes, but at 3.6 hours per hour of audio; on the GPU no. It then
proposes a dedicated `transcribe_long()` that chunks the recording, the way
the `transcribe` shell script already does.

## What the test does

`tests/testthat/test-long-diarize.R` runs one diarized transcription over a
whole recording and scores the segments with `long_transcript_report()`
(`helper-rtranscribe.R`). It is gated on `RTRANSCRIBE_TEST_DIARIZE_MODEL` and
`RTRANSCRIBE_TEST_LONG_AUDIO` (≥ 45 min, ≥ 2 speakers), with optional
`RTRANSCRIBE_TEST_BACKEND`, `_THREADS` and `_LONG_KEEP` (an `.rds` path for
the result). It fails if:

- the status is not OK, or `truncated` / `aborted` is set;
- the transcript ends more than max(3 min, 5 %) before the audio does
  (stops early);
- any gap between segments exceeds 5 min, or a 10-minute window has fewer
  than 50 words (skips a stretch);
- fewer than 2 speakers are found, timestamps run backwards or leave the
  audio, or more than 5 % of segments repeat the previous one (looping).

The report takes a bare segments table, so the same yardstick scores
`transcribe-cli` output and stitched chunk output too. The second test in the
file checks the yardstick offline on synthetic segments.

Recording used: `local-test-files/2026-11-24.mp4`, 3,637.9 s (60:38), a meeting with 8
speakers per the reference transcript `local-test-files/2026-11-24.txt` (7,988 words, ends at
"Bye."). Model: MOSS-Transcribe-Diarize Q8_0. Machine: Ryzen AI Max (16
cores), Radeon 8060S iGPU on RADV, 109 GB RAM.

## Results

| # | Build | Backend | How | Outcome | Time |
| --- | --- | --- | --- | --- | --- |
| 1 | package (vendored v0.1.3-4) | Vulkan | one pass | **fails**: `out of memory`, KV cache 7.5 GB > 4 GiB buffer cap | 37 s |
| 2 | transcribe-cli v0.6.0 | Vulkan | one pass | **fails**: same OOM (`n_ctx=131072`) | 16 s |
| 3 | transcribe-cli v0.6.0 | Vulkan | one pass, `--n-ctx 65536` | **fails**: `OUTPUT_TRUNCATED` at 17,286 tokens; ends 54:23 of 60:38, 6,505 words | 622 s |
| 4 | package (vendored v0.1.3-4) | CPU, 16 threads | one pass | **did not finish**: still inside the one native call when stopped, 24.5 GB resident, no output | > 3 h 53 min |
| 5 | transcribe-cli v0.6.0 | CPU, 16 threads | one pass | **passes**: `ok`, ends at "Bye." 60:11 of 60:38, 7,224 words, 11 speaker labels | 3 h 38 min |
| 6 | package (vendored v0.1.3-4) | Vulkan | **7 chunks of ~10 min** (R prototype) | **passes**: all chunks OK, ends 27.7 s before the end, max gap 19 s (real silence), 7,364 words | 366 s |
| 7 | transcribe-cli v0.6.0 | CPU, 4 threads | Nemotron-3-Diarization, whole file | 8 speakers, 1,199 turns | 95 s |
| 8 | package (vendored v0.1.3-4) | Vulkan | 7 chunks, second recording `local-test-files/2026-10-13.mp4` (63:13) | **passes**: all chunks OK, ends 4.7 s before the end, 7,990 words | 386 s |

| 9 | package (vendored v0.1.3-4) | CPU, 16 threads | first chunk only (0–604 s) | `ok`, 106 segments (encode 83 s, decode 1,274 s) | 22 min 38 s |
| 10 | transcribe-cli v0.6.0 | CPU, 16 threads | same chunk | `ok`, 106 segments (encode 13 s, decode 159 s) | 2 min 53 s |

Rows 4 and 5 shared the CPU for the first 2 h 57 min of row 5, so neither
time is clean. Row 4 was stopped at 3 h 53 min so row 5 could have the whole
CPU. It might have finished eventually; it had returned nothing by then.

Why one pass fails on this GPU, in both versions:

- MOSS sizes its KV cache to prompt + generation budget, and the budget is
  ~2 × audio tokens. For 60 min that is the full 131,072-token context.
- `causal_lm::kv_init` still allocates K and V as **one tensor each across
  all layers** at upstream v0.6.0 (`src/causal_lm/causal_lm.cpp:88`):
  131,072 × 57,344 B = 7.5 GB. RADV caps one buffer at 4 GiB.
- Capping `n_ctx` makes it fit but takes the room from the output. The
  prompt is 13.3 tokens per second of audio (48,250 for this file), and
  this meeting needs ~5.3 output tokens per second. So an hour needs
  ~67k tokens, more than 65,536 gives. The largest context under the cap,
  74,898 tokens, would stretch to about 67 minutes of dense speech.

The ~40 min early stop the shell script mentions was not reproduced at
v0.6.0 on this file. v0.6.0 now reports `OUTPUT_TRUNCATED` or the new
`OUTPUT_REPETITION` (status 19) rather than a silent stop. The coverage check
in the test still catches a model that emits end-of-stream early with status OK.

Chunking works with the package as it is, and it is faster: 55–66 s per
10-minute chunk on Vulkan, against 622 s for the (incomplete) single pass.
Prefill attention is quadratic in the prompt, and every decode step reads the
whole KV cache, so ten short runs cost less than one long one. The stitched
text matches the single pass almost word for word at the cut checked
(574 s).

Speaker labels are the one thing chunking breaks (measured against Nemotron's
labels, word-weighted):

- *Within* a 10-min chunk, MOSS's labels agree with Nemotron's almost
  perfectly (purity 0.98–1.00 in 6 of 7 chunks). The truncated single pass
  (row 3, first 54 min) is consistent throughout: 9 labels, purity 0.998,
  inverse purity 0.973.
- Across chunks the labels mean nothing: chunk-local ids taken as global give
  purity 0.60.
- Linking chunk-local labels through 30 s overlaps gives 24 labels for 8
  people: purity 0.98, inverse purity 0.72. People who do not speak in an
  overlap get a fresh id. On the second recording it is 15 labels for 7
  (0.98 / 0.84).
- A whole-file diarizer fixes this. It is what the shell script does with
  Nemotron-3, which needs the re-vendor.
- The complete CPU single pass (row 5) has 11 labels for 8 people (purity
  0.985, inverse purity 0.927): one pass is consistent, but it also
  over-splits a little.

## Is updating the package the solution?

**Partly. It fixes completeness on CPU, not on the GPU.**

- On CPU, v0.6.0 transcribes the whole hour correctly in one pass (row 5).
  The pinned build had returned nothing after almost 4 hours (row 4). So an
  update alone does turn "chokes" into "works" on CPU, but at 0.28× real
  time: 3.6 hours per hour of audio, with 15 GB of KV cache.
- On the GPU, v0.6.0 fails exactly as the pinned version does (rows 1–3).
  The cause is upstream's single-tensor KV cache, and a re-vendor does not
  change it.
- Chunking on the GPU does the same hour in 6 minutes, with the package as
  it is (rows 6 and 8), about 35× faster than row 5.
- On CPU, chunking only pays off after the update. A 10-minute chunk takes
  22.6 min at the pinned version and 2.9 min at v0.6.0 (rows 9–10), so an
  hour would be about 2.3 h chunked at the pinned version and about 18 min
  chunked at v0.6.0 (6 chunks), against 3.6 h in one pass.

**So: update, and add chunking. Update first**, because the chunked path
wants what v0.6.0 adds:

- a CPU path that is 6× faster in the encoder and 8× faster in the decoder
  on the same chunk (rows 9–10);

- the DIARIZE role (`include/transcribe/diarize.h`) with
  Nemotron-3-Diarization (≤ 8 speakers, unbounded, constant memory) and
  Sortformer (≤ 4). This is what makes speaker ids consistent across chunks;
- `TRANSCRIBE_ERR_OUTPUT_REPETITION` plus a repetition guard for MOSS (the
  pinned version has none, so a loop runs to the budget);
- chunked prefill (80c7011). The pinned single-shot prefill is the likely
  cause of `ErrorDeviceLost` at `n_ctx = 65536`;
- vocabulary prompting for MOSS (the script's `--vocabulary`). This needs the
  re-converted GGUF (the copy in `~/.cache/transcribe` is 544 bytes larger
  than the one in `~/.cache/R/rtranscribe`);
- mmap'd weights, and the VAD role (better cut points later).

Glue changes the re-vendor needs (abihash `d67a9bd78b964445` →
`bbf5386cbd965136`):

1. Device API renamed: `transcribe_backend_device` → `transcribe_device_info`,
   `transcribe_backend_device_count()` → `transcribe_device_count()`,
   `transcribe_get_backend_device(i, …)` →
   `transcribe_device_get_info(transcribe_device_get(i), …)`. Model load
   takes a device *handle*, not an index; NULL means automatic selection, so
   check `transcribe_device_get()` for NULL before assigning it.
2. `is_partial_status()` (`transcribe_glue.cpp:974`) must add
   `TRANSCRIBE_ERR_OUTPUT_REPETITION`. Otherwise a looping run becomes an R
   error and the partial transcript is lost.
3. New enum values: `TRANSCRIBE_BACKEND_ROCM`, `TRANSCRIBE_TASK_INSTRUCT`,
   `transcribe_transcript_style`, statuses 20–21, and
   `transcribe_run_params::vocabulary` (expose it in `build_run_opts()`).
4. `tools/vendor.sh` allowlist: ggml 1.1.0 adds `ggml-et`, which the
   allowlist already prunes. ROCm is `ggml-hip`; it stays out unless wanted,
   and wanting it means a `TRANSCRIBE_R_ROCM` knob and a licence check.
   Re-run the Windows `configure.win` archive-name loop.
5. Re-check `transcribe-link.json` parsing in `configure`, since the manifest
   format may have moved since v0.1.3.

## Proposal: `transcribe_long()`, not a fallback inside `transcribe_run()`

Not inside `transcribe_run()`, because:

- it is documented as one native call. Chunking changes what `status`,
  `timings`, `raw_text`, `whisper_chunk_traces()` and speaker ids mean;
- a fallback after failure pays twice. Row 3 failed after 10 minutes, and
  row 4 ran for almost 4 hours without returning. The chunk decision has to
  be made up front;
- speaker identity across chunks needs a second model, which
  `transcribe_run()` has no argument for.

What `transcribe_run()` gets instead (cheap, and useful on its own):

- **Before the run**: if the model has a finite `effective_max_audio` (a
  hard-cap family) and the audio is over 20 min, `cli_inform()` once per
  session that `transcribe_long()` exists and why (memory, speed). Read it
  from `transcribe_session_limits()`, not `transcribe_capabilities()`: at the
  pinned version the latter reports `max_audio = Inf` for MOSS, while the
  session says 10,458 s.
- **After the run**: on `OUTPUT_TRUNCATED` / `OUTPUT_REPETITION`, and on
  `out of memory` / `INPUT_TOO_LONG` with audio over 20 min, add an `i`
  bullet pointing at `transcribe_long()`.
- **Coverage check**: if segments have timestamps, the status is OK, and the
  last segment ends more than max(3 min, 5 %) before the audio does, warn
  ("transcript ends at 41:20 of 60:38"). This is the only way to catch a
  model that stops early with status OK; the library cannot.

### Signature

```r
transcribe_long(
  audio, model,
  chunk_seconds = 600,
  overlap_seconds = 30,
  diarizer = NULL,     # path / name / model serving the DIARIZE role;
                       # never downloaded implicitly
  diarize = NULL,      # passed on to transcribe_run() for the ASR model
  ...,                 # language, timestamps, family, vocabulary, ...
  n_threads = NULL,
  progress = NULL,
  checkpoint = NULL    # optional .rds: finished chunks survive Ctrl-C
)
```

It returns a `transcribe_result` (so `print()` and `as.data.frame()` work),
with extra columns `chunk` and `chunk_speaker` in `segments`, and an extra
element `chunks`: a tibble of `from`, `cut`, `to`, `status`,
`status_message`, `truncated`, `elapsed`. `status` is the first non-OK chunk
status, `truncated` is any chunk's, and `timings` are summed.

### Steps, as R

1. **Read once.** `as_pcm(audio)`: an hour is 58 M doubles (466 MB). Slicing
   is free, so no ffmpeg temp files, unlike the script.
2. **Plan cuts.** Use `n = ceiling(duration / chunk_seconds)` chunks of equal
   target length, so there is no 2-minute tail chunk with little context
   (the prototype made one). Snap each cut to the quietest 0.5 s, by RMS over
   100 ms frames, in the 30 s before the target. This is pure R, ~1 s for an
   hour. The script cuts blind every 600 s. After the re-vendor, the VAD
   role can choose cuts instead.
3. **Run.** One session reused for every chunk: the KV cache only grows, so
   later chunks allocate nothing. Chunk *k* runs `[cut_k, cut_{k+1} +
   overlap]`. A `cli` bar shows real progress (chunk *i* of *n*, ETA), as in
   `transcribe_stream_all()`. The inner run is `progress = FALSE`. Ctrl-C
   still works within a chunk through the existing hooks.
4. **Retry.** A chunk that returns `OUTPUT_REPETITION` or `OUTPUT_TRUNCATED`
   is re-run once as two halves split at its quietest point. Upstream:
   "splitting it at a different point may not loop".
5. **Offset** `start`/`end` in segments, words, tokens and speakers by the
   chunk start.
6. **Stitch.** Keep chunk *k*'s segments that start before `cut_k+1`. A
   segment that straddles the cut is kept whole, and chunk *k+1*'s segments
   starting before its end are dropped. Words and tokens follow their
   segment, with segment indices renumbered. Measured: no text lost or
   doubled at the cut checked. Without segment timestamps
   (`timestamps = "none"`), force `overlap_seconds = 0` and concatenate.
7. **Speakers:**
   - With `diarizer`: diarize the whole recording once (95 s per hour on 4
     CPU threads). Give each segment the speaker with the **largest total**
     overlap, summed per speaker. The script takes the largest *single*
     turn instead, which favours one long turn over several short ones. With
     no overlap at all, take the nearest turn, not the previous segment's
     speaker. With word timestamps (Parakeet, Whisper), assign per word and
     split segments where the speaker changes. That makes `transcribe_long()`
     useful for unbounded models too: Parakeet + Nemotron gives a diarized
     transcript with word times.
   - Without `diarizer`, with `diarize = TRUE`: link chunk-local labels
     through the overlaps by greedy shared time, and give unmatched labels
     new ids. When there is more than one chunk, `cli_warn()` once per call
     that ids are linked through the overlaps and may split one person into
     several (measured: 24 ids for 8 people, 15 for 7), with an `i` bullet
     suggesting `diarizer = "Nemotron-3-Diarization"`. Nothing is
     downloaded without being asked for. Document the fragmentation, and
     keep `chunk_speaker` so a user can remap by hand.
   - Neither: no speaker columns are filled.
8. **Unbounded families** (`effective_max_audio` infinite, e.g. Whisper and
   Parakeet, which window internally): run once, unchunked, and still apply
   `diarizer`. `chunk_seconds` is ignored unless set explicitly.

### Choosing `chunk_seconds`

Default 600 s, the script's value, verified here on all 7 chunks. Before
running, check that a chunk fits the session: the KV the library will ask for
is about (13.3 + 2 × 12.5) tok/s × chunk, so ~23k tokens and 1.3 GB per
tensor for 10 min, well under RADV's 4 GiB. If `chunk_seconds` exceeds
`transcribe_session_limits()$effective_max_audio / 3`, lower it with a
message. Shorter chunks are faster but give each one less context. 10 min
was fine here; nothing below 5 min should be the default.

### New pieces

- `R/long.R`: `transcribe_long()`, with internal `plan_cuts()`,
  `stitch_chunks()`, `link_speakers()` and `assign_speakers()`. Each takes
  plain vectors or tibbles, so all four can be tested offline.
- `R/diarize.R` plus glue: `transcribe_diarize(audio, model)` returns a
  tibble of `start`, `end`, `speaker_id`. It uses a new tagged external
  pointer `rtranscribe_diarize_session`, freed with
  `transcribe_diarize_session_free`, and the abort callback as in `RunHooks`.
  `transcribe_load_model()` should report the model's roles
  (`transcribe_model_roles()`).
- Registry: add `Nemotron-3-Diarization` (108 MB, OpenMDW-1.1 licence, role
  diarize) and `diar_streaming_sortformer_4spk-v2.1`, with a `role` column.

## Order of work

1. Re-vendor to v0.6.0 and port the glue (above). The default suite, and
   the gated suite with whisper-tiny / moonshine-streaming, must pass.
2. Bind the DIARIZE role (`transcribe_diarize()`) and add Nemotron to the
   registry.
3. `plan_cuts()`, `stitch_chunks()`, `assign_speakers()`, `link_speakers()`,
   each with offline tests on synthetic PCM and segments: silence at known
   positions, a straddling segment, a speaker absent from an overlap.
4. `transcribe_long()`, and a cheap gated smoke test: whisper-tiny on
   `jfk.wav` with `chunk_seconds = 4`, which exercises the chunk machinery
   without a big model.
5. Point `test-long-diarize.R` at `transcribe_long()` too, as a second test
   alongside the one-pass one. Then speaker consistency across chunks gets
   checked: with a diarizer, expect ≤ 10 ids for an 8-speaker meeting.
6. The `transcribe_run()` hints and coverage warning.
7. README section on long recordings; NEWS; update the AGENTS.md "State"
   section (diarization would then be verified end to end).

## Decisions (2027-01-01)

- Name: `transcribe_long()`, a function of its own. No `chunk_seconds`
  argument on `transcribe()`.
- No `diarizer` given and the model diarizes: fall back to overlap linking
  with a warning (step 7). Nemotron is never downloaded by default.
- No upstream issue about the one-tensor KV cache. Chunking is the
  long-term answer: the memory and speed limits come from how audio-LLMs
  work, and per-layer KV would only lift the GPU buffer cap.
