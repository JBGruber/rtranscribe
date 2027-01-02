# AGENTS.md

Orientation for coding agents working on **rtranscribe**. The README is the
user-facing document; this file is about how the package is put together and
which parts will bite you.

## What this package is

R bindings to [transcribe.cpp](https://github.com/handy-computer/transcribe.cpp),
a C++ speech-recognition library covering 16 model families (Whisper, Parakeet,
Moonshine, Voxtral, Canary, …) in GGUF format. Everything runs locally on the
CPU — no API keys, no network at inference time.

The C/C++ sources are **vendored** into `src/transcribe-cpp/` and built from
source at install time by the upstream CMake project. There is no external
library for the user to install; only `cmake` and a C++17 compiler.

Distribution is GitHub + r-universe. **Not CRAN** yet, which is why the
"installed package size" and "compilation time" NOTEs are tolerated.

## Layout

| Path | What lives there |
| --- | --- |
| `R/` | The whole R API, ~3.9k lines, one file per concern |
| `src/transcribe_glue.cpp` | The only hand-written C++ (~1.4k lines). All `[[Rcpp::export]]` entry points |
| `src/RcppExports.cpp`, `R/RcppExports.R` | Generated — never edit by hand |
| `src/transcribe-cpp/` | Vendored upstream tree (21 MB: CPU plus the Vulkan/CUDA/Metal sources, only CPU is compiled by default), plus `VENDOR` provenance |
| `src/Makevars.in`, `Makevars.win.in` | Templates; `configure` substitutes `@PKG_LIBS@` / `@VENDOR_INC@` |
| `configure`, `cleanup` | Drive the CMake build and tear it down. `.win` variants are unproven |
| `tools/vendor.sh` | Re-syncs the vendored tree from an upstream ref |
| `tests/testthat/` | 12 test files plus `helper-rtranscribe.R`, which holds the model-gating skips |
| `inst/extdata/` | `jfk.wav` (~11 s, offline tests) and `german.wav` (translation test) |
| `plan.md` | The long-recordings plan: what one pass over an hour costs on CPU and GPU, and the design behind `transcribe_long()` |

### R file map

| File | Contents |
| --- | --- |
| `rtranscribe-package.R` | `.onLoad`/`.onAttach`, the package-state env `the` |
| `model.R` | `transcribe_load_model()`, capabilities, model info, tokenizer |
| `session.R` | `transcribe_session()`, limits, print method |
| `run.R` | `build_run_opts()`, `transcribe_run()`, `transcribe_run_batch()`, the one-shot `transcribe()` |
| `stream.R` | Incremental API: `_begin` / `_feed` / `_finalize` / `_reset` / `_text` / `_state`, plus `transcribe_stream_all()` |
| `family.R` | `whisper_options()` and the four streaming option constructors |
| `diarize.R` | `transcribe_diarize()`, the DIARIZE role (Nemotron, Sortformer) |
| `long.R` | `transcribe_long()` and its pure helpers: `plan_cuts()`, `stitch_chunks()`, `link_speakers()`, `assign_speakers()` |
| `result.R` | `transcribe_result` class + `print`/`format`/`as.character`/`as.data.frame` |
| `download.R` | The static `transcribe_registry` tibble, `transcribe_models()`, HF catalogue fetch, downloader |
| `audio.R` | `transcribe_read_audio()` via `av`, `without_av_noise()` |
| `devices.R` | Version, device listing, backend probe, `transcribe_set_verbosity()` |
| `utils.R` | Argument validators, the native-log drain, timestamp formatting, the run-progress heartbeat |

## Architecture

Three layers, and it matters which one a change belongs in:

1. **R API** (`R/*.R`) — functional + S3, no R6. Errors and messages go through
   `cli`. Tabular results are tibbles. Argument validation happens here, before
   the native call, so users get an R-level error rather than a C-level one.
2. **Rcpp glue** (`src/transcribe_glue.cpp`) — marshalling only. It converts
   strings to enums, builds the size-aware option structs, wraps handles, and
   translates statuses into R conditions. No transcription logic.
3. **Vendored C++** (`src/transcribe-cpp/`) — upstream, unmodified. Do not
   patch it in place; changes belong upstream and come back through
   `tools/vendor.sh`.

### Handles

Models and sessions are R external pointers, not `Rcpp::XPtr` (see
`transcribe_glue.cpp:157-241`). Reasons, in case someone is tempted to
"simplify" it:

- The finalizer must be the library's own `transcribe_model_free` /
  `transcribe_session_free`, never `delete`.
- `Rcpp::XPtr` will not compile with a `NULL` finalizer, and **borrowed**
  handles need exactly that: `cpp_session_model()` hands out a model pointer
  the session owns.
- Each pointer carries a **tag** (`rtranscribe_model` / `rtranscribe_session`
  / `rtranscribe_diarize_session`). Passing a session where a model is
  expected becomes an R error instead of a wild dereference.
- A diarize session stashes its model in `prot`: upstream's rule
  (`docs/roles.md`) is that the model outlives its sessions, and the model
  handle is otherwise only reachable from R.
- A borrowed model handle stashes the owning session in the external pointer's
  `prot` slot, so the session cannot be collected out from under it.
- Handles do not survive `save()`/`load()`; the address comes back `NULL` and
  `get_model()`/`get_session()` raise a message that says so.

### Logging

`transcribe.cpp` writes diagnostics to stderr by default. The package installs
a buffered sink at load time (`transcribe_set_verbosity()` in `.onLoad`,
*before* any model exists, as upstream requires). The callback can fire on ggml
worker threads, **so it must never touch R** — it appends under a mutex, and
`flush_native_log()` (`utils.R:81`) drains and re-emits through `cli` after the
native call returns. `with_native_log()` wraps calls so the drain happens even
on error.

### Interrupts and the progress heartbeat

Long runs are Ctrl-C-able. The mechanism (the `RunHooks` block in
`transcribe_glue.cpp`): `interrupt_pending()` probes via `R_ToplevelExec`, an
abort callback tells the library to stop, and `g_interrupted` is re-raised
after the native call unwinds. See the gotcha below for why the flag is not
optional.

The same abort callback doubles as the **only** progress hook there is, which
is why `transcribe_run(progress =)` shows a spinner and not a percentage:

- The C API has no progress callback. `transcribe_run_params` carries no such
  field (verified absent from `v0.1.3-4` through the vendored `v0.6.0`),
  and nothing upstream logs a percentage.
- The position *exists* but never escapes. Whisper's seek loop
  (`arch/whisper/model.cpp`) is `while (seek < total_mel_frames)` with the
  abort poll at the top, so `seek / total_mel_frames` is the fraction. Every
  public accessor is gated on `has_result`, which the families only flip in
  `commit_result()` at the end, so `transcribe_n_segments()` returns 0 for the
  whole run. Do not "fix" this by reaching into `src/transcribe-session.h` —
  that is an internal header and the tree is unmodified by policy.
- The real fix is upstream: a progress callback on `transcribe_run_params`,
  set from the seek loop where `seek` is already in scope.

So `RunHooks` also carries an R closure, called from `abort_callback` and
throttled against `steady_clock` (`rtranscribe.tick_interval`, default 0.1 s,
because the poll fires every decode step). Constraints that are not obvious:

- **The tick must never raise.** It is evaluated re-entrantly with the
  library's C++ frames live, so it goes through `R_ToplevelExec` like the
  interrupt probe, and `run_ticker()` wraps its body in `tryCatch` as well.
- **A failed tick stops ticking; it does not abort.** `R_ToplevelExec` cannot
  tell an error from an interrupt the tick's own R code consumed. Aborting
  would turn a cli formatting slip into a spurious "interrupted by user";
  stopping costs at most one extra Ctrl-C, since the next poll is one decode
  step away.
- **cli evaluates a format string in `.envir`**, i.e. the *caller's* frame. A
  `{dur}` referring to a local of the function that built the bar never
  resolves, every redraw fails, and — because the tick swallows errors — the
  bar silently never paints. `ticker_format()` bakes the text in for exactly
  this reason.
- **Nothing polls during the encoder pass** ("mid-encoder abort is not
  supported today"), so the spinner cannot move until the first decode step.
  For whisper that is one window away. Measured with whisper-tiny on CPU:
  long-form (176 s audio, 6 chunks) first ticks 0.3 s in with a worst gap of
  2.7 s, and short-form (11 s, one chunk) waits 3.2 s of a 7.4 s run.
- **For encoder + LLM families the wait grows with the audio.** MOSS encodes
  every 30 s chunk in `encode_one()` without polling, then prefills the whole
  prompt (12.5 audio tokens/s plus a time marker every 5 s, so ~31k tokens for
  38.8 min) as **one** `ggml_backend_sched_graph_compute`. On that recording
  (default build, 8 threads) about ten minutes of encoder were followed by a
  prefill still running four minutes later, with no tick at any point.
  MOSS on `jfk.wav` was already blank for 43 s of 67 s. So the gap is worst
  on long audio, where progress matters most, and Ctrl-C is dead for the same
  stretch. The vendored `v0.6.0` chunks the prefill (`prefill_chunked()`,
  from 80c7011) but polls neither between prefill chunks nor between encoder
  chunks (`arch/moss/model.cpp` polls once before the run and once per
  decode step). The upstream fix is one
  `poll_abort()` in each of those two loops.
- **The line is therefore drawn before the native call**, not on the first
  tick. `run_ticker()` creates the bar with status `ticker_waiting`
  ("encoding, updates start with decoding") and forces one render past cli's
  2 s show-after delay. Each tick replaces the status with the elapsed time
  since the bar was created (`format_elapsed()`), so the format string holds
  only `{cli::pb_spin}` and `{cli::pb_status}`. cli redraws an unforced update
  only when its own timer is due, so a test cannot observe a tick's redraw
  directly. It checks the line cli prints when the bar closes under
  `cli.dynamic = FALSE`, which carries the last status.

`transcribe_stream_all()` is the one path with genuine per-chunk progress,
because there R drives the chunk loop and the library keeps the context.

## Build

`configure` is a POSIX `sh` script that:

1. Locates `cmake` (helpful per-distro error if missing).
2. Reads `R CMD config CC`/`CXX` and **splits off the first word** (gotcha
   below).
3. Probes for any opted-in GPU backend's build dependencies (see below), then
   runs the upstream CMake with a static, no-OpenMP, no-tests configuration
   into `src/transcribe-cpp/build`, installing to `src/transcribe-cpp/install`.
4. Parses `lib/transcribe-link.json` with `sed` (no JSON package available at
   configure time) to get the archive list and system libs, falling back to a
   glob if the manifest shape changes.
5. Emits `src/Makevars` from `Makevars.in`.

Link line specifics:

- GNU ld gets `-Wl,--start-group … --end-group` so inter-archive ordering is
  irrelevant, plus `-Wl,--exclude-libs,ALL` to keep the ~130 exported
  `transcribe_*` symbols out of the shared object's dynamic table (avoids
  colliding with any other package embedding ggml). The `--exclude-libs` flag
  is **compile-tested before use** — not every linker takes it.
- macOS gets a plain archive listing; `ld64` resolves in multiple passes and
  rejects `--start-group`.

Environment knobs:

- `TRANSCRIBE_R_NATIVE=1` — `-march=native`. Local builds only; the binary is
  not portable. Default is `TRANSCRIBE_X86_CONSERVATIVE=ON`.
- `TRANSCRIBE_R_JOBS=N` — parallel compile jobs.
- `CMAKE` — path to a specific cmake.
- `TRANSCRIBE_R_VULKAN=1` / `TRANSCRIBE_R_CUDA=1` / `TRANSCRIBE_R_METAL=1` —
  compile in that backend. Off by default.
- `TRANSCRIBE_R_CUDA_ARCHS` — pass-through for `CMAKE_CUDA_ARCHITECTURES`.
  Upstream's default is `native`, which is right for a source install and
  wrong for anything you plan to move to another machine.

### GPU backends

Off by default for a distribution reason, not a capability one: the CPU build
needs only a compiler, while each GPU backend needs an SDK at build time and
drivers at run time, so none of them can be in a binary that has to install
everywhere. Nothing above the build layer changes — the compiled-in set is what
`transcribe_load_model(backend =)` can accept. Note that
`transcribe_backend_available()` is a *device* probe, not a build probe: it
walks the registered devices, so it answers `FALSE` on a Vulkan-enabled build
running where no Vulkan driver exists.

Two halves have to agree, and they are in different files:

1. `tools/vendor.sh` — the allowlist decides which backend sources are in the
   tree at all (`ggml-cpu`, `ggml-vulkan`, `ggml-cuda`, `ggml-metal`).
2. `configure` — `require_backend_sources()` checks the directory is there,
   then a dependency probe runs before CMake: for Vulkan, `glslc` plus a
   `#include <vulkan/vulkan.h>` compile test plus a throwaway CMake project
   doing `find_package(SPIRV-Headers CONFIG)` (ggml-vulkan requires that
   package and includes `<spirv/unified1/spirv.hpp>`, and it is packaged
   separately from the loader); `nvcc` (or `CUDACXX`) for CUDA; `uname -s`
   for Metal. Each failure prints a per-distribution install hint, because
   the CMake-level failure for a missing dependency is unreadable.

Verified: **CPU** (Linux, macOS, Windows) and **Vulkan** (Linux). **CUDA** and
**Metal** are wired but have never been built — no hardware here. Treat their
link lines as unproven, and treat any GPU backend on Windows as unproven too —
only the CPU path in `configure.win` has been run.

`ggml-sycl` and `ggml-openvino` stay out of the tree deliberately: they hold
the only Apache-2.0 code upstream, and excluding them is what keeps the
compiled path uniformly MIT (`LICENSE.note`). Do not add them to the allowlist
without redoing the licence bundle.

### Re-vendoring upstream

```sh
tools/vendor.sh https://github.com/handy-computer/transcribe.cpp v0.2.0
```

The script copies every `ggml-*` backend directory and then prunes with an
**allowlist** (`ggml-cpu`, `ggml-vulkan`, `ggml-cuda`, `ggml-metal` survive,
anything else is deleted), so a new upstream backend cannot silently slip into
the tarball. Sources being present is not the same as being compiled — see the
GPU backends section above. It records
url/ref/describe/sha/abihash in `src/transcribe-cpp/VENDOR`. Currently pinned at
`v0.6.0` (`fcdf11c`), abihash `bbf5386cbd965136`.

After re-vendoring, check `include/transcribe.abihash` against the recorded
value — a change there means the glue may need updating.

## Non-obvious constraints

These each cost real time to discover:

- **`R CMD config CXX` returns compiler *plus* standard flag** (`g++
  -std=gnu++20`). CMake rejects that for `CMAKE_CXX_COMPILER`. `configure`
  splits the first word and lets upstream CMake pick the standard (C++17).
- **`Rcpp::compileAttributes()` says "pkgdir must refer to the directory
  containing an R package" for a missing NAMESPACE**, not just a missing
  DESCRIPTION — identical message for both.
- **`R_ToplevelExec` consumes the interrupt it catches.** A later
  `R_CheckUserInterrupt()` sees nothing, so the naive pattern silently returns
  partial results instead of aborting. Record a flag and re-raise after
  unwinding.
- **Upstream's `transcribe_log_level` enum is not severity-ordered**
  (`INFO=1, WARN=2, ERROR=3, DEBUG=4`). A `level <= threshold` filter drops
  errors before warnings. Use `severity_rank()`.
- **Option structs are size-aware**: a `struct_size` field of 0 is a bug. Call
  the corresponding `_init()` before filling one in.
- **A reinstall reuses `src/rtranscribe.so`.** `make` sees it newer than the
  glue sources and does nothing, so switching backends (or any change confined
  to the vendored tree) silently keeps the previously linked shared object —
  the install log says `make: Nothing to be done for 'all'` and everything else
  looks like a success. `cleanup` now removes `src/*.o` and `src/*.so`; run it
  (or `R CMD INSTALL --preclean`) when changing the backend set.
- **`transcribe-link.json` does not carry ggml-cuda's dependencies.** The
  manifest is reconstructed from `libtranscribe`'s *own* link list, and
  cudart/cublas/the driver library are `PRIVATE` to the `ggml-cuda` target, so
  a static CUDA build links with undefined CUDA symbols unless `configure`
  appends them — which it does, in the block after `SYSLIBS` is assembled.
  Vulkan and Metal need no such fixup: `cmake/transcribe-install.cmake` special
  cases those two (`-lvulkan`, the Metal frameworks) and not CUDA.
- **`av::read_audio_bin()` returns signed 32-bit samples** (`s32le`), so
  normalise by `2^31`, not `2^15`.
- **GC protection**: an unprotected SEXP is collectable while a *later*
  `List::create` argument allocates. `mk_utf8_str()` returns an
  `Rcpp::CharacterVector` rather than a bare SEXP for exactly this reason.
  Verify changes here under `gctorture(TRUE)`.
- **UTF-8**: strings from the library are marshalled with
  `Rf_mkCharLenCE(..., CE_UTF8)`. Several are borrowed pointers valid only until
  the next library call — copy before returning.
- **Do not derive `family` from Hugging Face tags.** `moonshine-streaming-tiny`
  is tagged `moonshine`, but its transcribe.cpp family is `moonshine_streaming`,
  and `family` selects which `*_options()` helper applies. The authoritative
  value comes from `transcribe_model_info()` on a downloaded model.

### The `av` message

`av` prints `Insufficient memory to recode all samples` once per decoded frame
whenever the target rate is below the file's native rate — roughly 1150 times
for a 30 s 44.1→16 kHz file, i.e. on almost every real input. It is a false
positive: `av` compares the *output* sample count against the *input* count,
which downsampling always reduces. No audio is lost.

It is emitted with `REprintf`, so neither `suppressWarnings()` nor
`av::av_log_level()` touches it — only a **message sink** can. That is what
`without_av_noise()` (`R/audio.R:35`) does: it redirects, filters the known
string, and re-emits everything else. It saves and restores any pre-existing
sink via `getConnection()`, because R's message sink is a single destination
rather than a stack and clobbering it breaks knitr/Quarto.

Upstream: [ropensci/av#27](https://github.com/ropensci/av/issues/27). A fix
exists in the local clone at `~/Documents/GitHub/av`, branch
`fix-resample-buffer-warning` (sizes the buffer with `swr_get_out_samples()`),
not yet pushed. **Keep the filter regardless** — it will be needed for everyone
on CRAN's `av` until that lands and ships.

## Conventions

- Roxygen 7 with markdown; `NAMESPACE` and `man/` are generated. Run
  `devtools::document()` (or the `btw` doc tool) after touching roxygen.
- After editing `[[Rcpp::export]]` signatures, run `Rcpp::compileAttributes()`
  before documenting.
- Every exported function is documented with a runnable or `@examplesIf`-guarded
  example. `@examplesIf FALSE` for anything needing a model.
- User-visible text goes through `cli`. `cli::cli_abort()` for errors, with an
  `i` bullet pointing at the fix where there is one.
- Tabular output is always a tibble.
- `the` (`rtranscribe-package.R:12`) is the package-state environment:
  `backends_ok`, `verbosity`, and the cached refreshed model `registry`.
- Argument validators live in `utils.R` (`match_opt`, `as_tristate`,
  `check_scalar_int`, `check_pcm`). Reuse them rather than hand-rolling checks.

## Testing

```r
devtools::load_all(); devtools::test()
```

The default suite is **offline and model-free** — it covers argument
validation, handle type-safety, registry logic, result shaping and the av
filter. Tests needing a real model skip unless you set:

```sh
RTRANSCRIBE_TEST_MODEL=~/.cache/R/rtranscribe/whisper-tiny-Q8_0.gguf
RTRANSCRIBE_TEST_STREAM_MODEL=~/.cache/R/rtranscribe/moonshine-streaming-tiny-Q8_0.gguf
RTRANSCRIBE_TEST_DOWNLOAD=1   # or let the suite fetch them
```

Two models are needed because whisper-tiny can neither stream nor diarize.
`RTRANSCRIBE_TEST_DIARIZER` (a Nemotron-3-Diarization GGUF, 109 MB) enables the
`transcribe_diarize()` tests and the diarizer path of `transcribe_long()`.
The hour-long tests in `test-long-diarize.R` take their model and recording
from further variables, listed above `long_diarize_inputs()` in the helper.
Models come from
`https://huggingface.co/handy-computer/<name>-gguf/resolve/main/<name>-Q8_0.gguf`.

CI: `R-CMD-check.yaml` on every push (ubuntu release/devel/oldrel + macOS +
windows-latest). `test-with-model.yaml` runs the gated suite weekly with a
model cache.

**`R CMD check` hanging at "checking package dependencies"** is almost always
a Bioconductor entry in `options(repos)` reaching out over the network. Work
around it with `R_PROFILE_USER` pointing at a profile that sets a valid **empty
local repo** — a nonexistent path makes check error out hard instead.

Current status: **1 NOTE** (installed size / compilation time), no warnings.

## State and limitations

- `snowflake.log` and the `transcribe` shell script at the root are scratch
  and gitignored. So is `local-test-files/`, which holds the hour-long
  meetings the long tests were run on.
- **Windows is supported (CPU only, verified by hand on Rtools45/R 4.5.2).**
  `configure.win` builds the vendored tree with the MSYS Makefiles generator
  and Rtools' own gcc/g++. Two things `configure` didn't need: mingw-w64's
  headers lack `THREAD_POWER_THROTTLING_STATE` (only the process-scoped
  variant), aliased via `-D` flags onto the identical `PROCESS_*` type rather
  than patching vendored `ggml-cpu.c`; and ggml's own CMakeLists drops the
  `lib` prefix from `ggml.a`/`ggml-cpu.a`/`ggml-base.a` on Windows while
  `libtranscribe.a` keeps it, so the archive-resolution loop in both
  `configure` and `configure.win` tries `lib${l}.a` then bare `${l}.a`.
  GPU backends on Windows are unproven (Vulkan/CUDA build dependency probes
  in `configure.win` are copied from `configure` but never exercised).
- **CPU by default, GPU opt-in.** Vulkan is tested on Linux; CUDA and Metal are
  wired up but unbuilt for want of hardware. Distributed r-universe binaries
  stay CPU-only, so a GPU build always means a source install.
- **Diarization is verified end to end** (2027-01-01, Vulkan on a Radeon
  8060S). MOSS-Transcribe-Diarize labels speakers on `jfk.wav`.
  Nemotron-3-Diarization diarizes a 60-minute, 8-person meeting in 32 s on
  Vulkan (698 s on 4 CPU threads) and finds the 8 speakers. `transcribe_long()`
  with both takes 277 s for that hour: all 9 chunks OK, 7,243 words, 8 ids.
  The cheap gated check is whisper-tiny plus Nemotron on `jfk.wav`
  (`test-long.R`). The hour-long tests need the variables listed above
  `long_diarize_inputs()`, and the one-pass test there still fails on Vulkan
  with "out of memory" (the one-tensor KV cache, see `plan.md`).
- **Long recordings** (`R/long.R`, design in `plan.md`). Two rules differ
  from the plan, for measured reasons:
  - Stitching drops a segment of the next chunk only if its *midpoint* lies
    before the end of the previous chunk's last kept segment. The plan's
    "starts before" rule lost "not what your country can do for you" with
    whisper on `jfk.wav` in 4 s chunks, because the models segment the
    overlap differently.
  - A chunk that ends with `OUTPUT_REPETITION` / `OUTPUT_TRUNCATED` is halved
    up to three times (`max_split_depth`), not once. On the meeting, MOSS
    looped in chunk 7 and again in its first half, and not in its quarters.
  - A chunk that stopped early closes its last segment at the end of its
    audio, so that end is synthetic: `stitch_chunks(partial =)` caps it at
    the cut so it does not hide the next chunk.
  - `transcribe_run()`'s hints and warnings are off while `the$in_long` is
    set, so chunk runs do not point at the function running them.
  - v0.6.0's repetition guard is upstream's (`TRANSCRIBE_NO_REPETITION_GUARD=1`
    disables it).
- The `transcribe_registry` tibble is 8 curated models: 6 transcription and 2
  diarization, told apart by `role`. `refresh = TRUE`
  appends the rest of the `handy-computer` catalogue (~68 total) with `family`,
  `size_mb`, `wer` and `note` as `NA`, and caches the result in `the$registry`
  so appended names become resolvable for download.
