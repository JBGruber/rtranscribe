# rtranscribe (development version)

## Long recordings

* New `transcribe_long()` transcribes a long recording in chunks, with one
  session. It cuts at quiet points, lets neighbouring chunks overlap by 30 s,
  and stitches the pieces into one `transcribe_result`, with a `chunks`
  tibble of each chunk's status and run time. A chunk whose decode loops or
  runs out of budget is run again in halves. `checkpoint =` keeps finished
  chunks in an `.rds` file, so an interrupted run resumes where it stopped.
  One pass over an hour with MOSS-Transcribe-Diarize runs out of memory on a
  GPU and takes hours on a CPU; in chunks it took under 5 minutes on an
  integrated Radeon GPU.
* With `diarizer =`, speaker ids come from one diarization of the whole
  recording, so they hold across chunks. With word timestamps, segments are
  split where the speaker changes, so a model that cannot diarize (Parakeet,
  say) gets speakers too. Without a diarizer, the model's own labels are
  linked through the overlaps, and a warning says this can split one person
  into several ids.
* New `transcribe_diarize()` runs a speaker-diarization model: who spoke
  when, without text. `transcribe_models()` lists two,
  `"Nemotron-3-Diarization"` (up to 8 speakers, 109 MB) and
  `"diar_streaming_sortformer_4spk-v2.1"` (up to 4), and has a new `role`
  column. Loaded models report their `roles`, and passing a diarization model
  to a transcription function is an error that says where it goes.
* Speaker diarization is now verified end to end, on a 60-minute meeting with
  8 people.
* `transcribe_run()` points at `transcribe_long()` where it would help:
  a message before a run over 20 minutes on a model with a hard length limit
  (once per session), a warning when a transcript is partial
  (`OUTPUT_TRUNCATED`, `OUTPUT_REPETITION`), a hint on "out of memory" and
  `INPUT_TOO_LONG` errors over 20 minutes, and a warning when a transcript
  with status OK ends more than 3 minutes (and 5%) before the audio does.

## transcribe.cpp v0.6.0

* The bundled transcribe.cpp is updated from v0.1.3-4 to v0.6.0. It is much
  faster on the CPU: a 10-minute MOSS chunk that took this package 22.6 min
  took v0.6.0's own command-line tool 2.9 min. A decode stuck in a loop now stops with status `OUTPUT_REPETITION` and
  returns its partial transcript, like `OUTPUT_TRUNCATED`, instead of running
  to its budget.
* New run options: `vocabulary` (terms to bias recognition towards),
  `prompt` (context text), `transcript_style` (`"verbatim"` or `"clean"`) and
  `task = "instruct"`. `transcribe_supports()` knows the matching features,
  `"vocabulary"`, `"context_prompt"`, `"instruct"`, `"transcript_prefix"` and
  `"transcript_style"`.
* `transcribe_devices()` has a new `device_uuid` column. `backend = "rocm"` is
  recognised but not bundled, and the error suggests Vulkan.
* **Breaking:** `gpu_device` now counts rows of `transcribe_devices()` from 1,
  and 0 still means automatic. It used to be a 0-based index into the device
  registry, so the same number now picks the device one row earlier. A row
  past the end is an error.
* Bundles upstream's translation of the Silero VAD code (MIT), credited in
  `LICENSE.note`.

# rtranscribe 0.1.0

First release: R bindings to
[transcribe.cpp](https://github.com/handy-computer/transcribe.cpp), built from
bundled sources with no external library to install.

## Transcription

* `transcribe()` transcribes an audio file or PCM vector in one call.
* `transcribe_load_model()`, `transcribe_session()` and `transcribe_run()`
  expose the reusable path, so a model is loaded once and used many times.
* `transcribe_run_batch()` runs several clips in one dispatch, with
  per-utterance statuses.
* Results carry `text`, `raw_text`, detected `language`, and `segments`,
  `words`, `tokens` and `speakers` tibbles, plus stage `timings`.
  `print()`, `format()`, `as.character()` and `as.data.frame()` methods are
  provided.

## Streaming

* `transcribe_stream_begin()` / `_feed()` / `_finalize()` / `_reset()` drive
  incremental transcription, with `transcribe_stream_text()` exposing the
  append-only `committed` view alongside the volatile `full` hypothesis.
* `transcribe_stream_all()` runs the whole loop over one vector.

## Models

* `transcribe_download_model()` and `transcribe_models()` fetch and list a
  small curated registry; any GGUF converted for transcribe.cpp also works.
* A name outside the curated set makes `transcribe_download_model()` consult
  the full Hugging Face catalogue itself, and `transcribe_models(refresh =
  TRUE)` caches that catalogue in `transcribe_cache_dir()`, so refreshed names
  keep resolving in later sessions.
* `transcribe_capabilities()`, `transcribe_supports()` and
  `transcribe_model_info()` report what a loaded model can do.

## Model-specific options

* `whisper_options()` for Whisper decoding (initial prompt, temperature
  fallback, no-speech gate, seed).
* `parakeet_stream_options()`, `parakeet_buffered_stream_options()`,
  `moonshine_streaming_options()` and `voxtral_realtime_options()` for
  streaming knobs, validated with `transcribe_accepts_options()`.

## Backends

* The default build is CPU-only and needs nothing but a compiler and `cmake`.
* Vulkan, CUDA and Metal can be compiled in per install, from a source install
  (`pak::pak()`, `remotes::install_github()` or `R CMD INSTALL`):

  ```sh
  TRANSCRIBE_R_VULKAN=1 R CMD INSTALL .   # AMD / Intel / NVIDIA, needs glslc
                                          # and the Vulkan + SPIR-V headers
  TRANSCRIBE_R_CUDA=1   R CMD INSTALL .   # NVIDIA, needs the CUDA toolkit
  TRANSCRIBE_R_METAL=1  R CMD INSTALL .   # Apple Silicon
  ```

  `configure` checks for the build dependencies first and fails with an
  install hint rather than deep inside CMake. `transcribe_devices()` then lists
  the GPU alongside the CPU, and `transcribe_load_model(backend = "vulkan")`
  selects it; `backend = "auto"` prefers a GPU and falls back to the CPU.

## Other

* Long runs can be interrupted with Ctrl-C.
* Native diagnostics are buffered off-thread and re-emitted through `cli`;
  control them with `transcribe_set_verbosity()`.
* `transcribe_read_audio()` decodes any `ffmpeg`-readable format to 16 kHz
  mono via the `av` package. It filters out av's spurious "Insufficient memory
  to recode all samples" output, which av prints once per decoded frame
  whenever the target rate is below the file's native rate (that is, on almost
  every real input). The message is a false positive -- av compares the output
  sample count against the input count, which downsampling always reduces --
  and no audio is lost. See [ropensci/av#27](https://github.com/ropensci/av/issues/27).
  Genuine decoder messages are still passed through.

## Known limitations

* Windows is supported for the CPU build (verified with Rtools45 / R 4.5.2).
  GPU backends on Windows are untested.
* Only the CPU (Linux, macOS, Windows) and Vulkan (Linux) builds have been
  tested. The CUDA and Metal switches are wired up but have not been run on
  hardware; reports welcome.
* GPU backends require a source install. Prebuilt r-universe binaries are
  CPU-only, since a binary has to install on machines with no GPU SDK.
* Speaker diarization is implemented but has not been verified end-to-end,
  because the smallest diarization-capable model is over 1 GB.
