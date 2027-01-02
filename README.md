
<!-- README.md is generated from README.Rmd. Please edit that file -->

# rtranscribe

<!-- badges: start -->

[![R-CMD-check](https://github.com/JBGruber/rtranscribe/actions/workflows/R-CMD-check.yaml/badge.svg)](https://github.com/JBGruber/rtranscribe/actions/workflows/R-CMD-check.yaml)
<!-- badges: end -->

R bindings to
[transcribe.cpp](https://github.com/handy-computer/transcribe.cpp), a
C++ speech-recognition library that runs 16 model families (Whisper,
Parakeet, Moonshine, Voxtral, Canary and more) locally on the CPU.

Everything runs on your machine: no API keys, no per-minute billing, and
no audio leaves the computer. The C++ sources are bundled and compiled
at install time, so there is no separate library to install.

## Installation

You need **cmake** and a C++17 compiler (on Windows, Rtools provides
both). The R sources build the bundled library, which takes a few
minutes the first time.

``` r
# install.packages("remotes")
remotes::install_github("JBGruber/rtranscribe")
```

## Quick start

``` r
library(rtranscribe)

# Fetch a small model (44 MB) into the package cache
model_file <- transcribe_download_model("whisper-tiny")
#> ✔ Using cached model 'C:\Users\johannes\AppData\Local/R/cache/R/rtranscribe/whisper-tiny-Q8_0.gguf'.

# Transcribe (uses a small audio file included in the package)
jfk_file <- system.file("extdata", "jfk.wav", package = "rtranscribe")
res <- transcribe(jfk_file, model_file)
# OR: res <- transcribe(jfk_file, "whisper-tiny")

res$text
#> [1] "And so my fellow Americans ask not what your country can do for you, ask what you can do for your country."
res
#> <transcribe_result>
#> • language: "en"
#> • timestamps: "segment"
#> • audio: 11s (15.4x real time)
#> • 1 segment, 0 words
#> ────────────────────────────────────────────────────────────────────────────────
#> [00:00:00.000 -> 00:00:10.500] And so my fellow Americans ask not what your country can do for you, ask what you can do for your country.
```

Results come back as tibbles:

``` r
res$segments
#> # A tibble: 1 × 8
#>   start   end text            speaker_id first_word n_words first_token n_tokens
#>   <dbl> <dbl> <chr>                <int>      <int>   <int>       <int>    <int>
#> 1     0  10.5 And so my fell…         NA          0       0           0        0
res$words # word-level rows, when the model produces them
#> # A tibble: 0 × 6
#> # ℹ 6 variables: start <dbl>, end <dbl>, text <chr>, segment <int>,
#> #   first_token <int>, n_tokens <int>
res$tokens # token ids with confidences
#> # A tibble: 0 × 7
#> # ℹ 7 variables: id <int>, p <dbl>, start <dbl>, end <dbl>, text <chr>,
#> #   segment <int>, word <int>
res$speakers # who spoke when, after diarization
#> # A tibble: 0 × 4
#> # ℹ 4 variables: start <dbl>, end <dbl>, speaker_id <int>, p <dbl>
```

Any audio format `ffmpeg` reads works (wav, mp3, m4a, flac, ogg, and the
audio track of video files) via the
[av](https://cran.r-project.org/package=av) package. You can also pass a
numeric vector of 16 kHz mono PCM directly.

## Choosing a model

``` r
transcribe_models()
#> # A tibble: 6 × 6
#>   name                     family              size_mb   wer downloaded note    
#>   <chr>                    <chr>                 <dbl> <dbl> <lgl>      <chr>   
#> 1 whisper-tiny             whisper                  44  7.53 TRUE       Smalles…
#> 2 whisper-tiny.en          whisper                  44  5.72 FALSE      English…
#> 3 whisper-base             whisper                  81  5.12 FALSE      Multili…
#> 4 whisper-large-v3-turbo   whisper                 845  2.01 FALSE      Best ge…
#> 5 parakeet-tdt-0.6b-v3     parakeet                740  1.94 FALSE      Fast tr…
#> 6 moonshine-streaming-tiny moonshine_streaming      48  4.52 FALSE      Small s…
```

That is a curated shortlist. `refresh = TRUE` fetches the full catalogue
(~70 models) from the Hugging Face API and appends everything else at
the bottom:

``` r
transcribe_models(refresh = TRUE)
#> # A tibble: 70 × 6
#>    name                     family              size_mb   wer downloaded note   
#>    <chr>                    <chr>                 <dbl> <dbl> <lgl>      <chr>  
#>  1 whisper-tiny             whisper                  44  7.53 TRUE       Smalle…
#>  2 whisper-tiny.en          whisper                  44  5.72 FALSE      Englis…
#>  3 whisper-base             whisper                  81  5.12 FALSE      Multil…
#>  4 whisper-large-v3-turbo   whisper                 845  2.01 FALSE      Best g…
#>  5 parakeet-tdt-0.6b-v3     parakeet                740  1.94 FALSE      Fast t…
#>  6 moonshine-streaming-tiny moonshine_streaming      48  4.52 FALSE      Small …
#>  7 Breeze-ASR-25            <NA>                     NA NA    FALSE      <NA>   
#>  8 canary-180m-flash        <NA>                     NA NA    FALSE      <NA>   
#>  9 canary-1b                <NA>                     NA NA    FALSE      <NA>   
#> 10 canary-1b-flash          <NA>                     NA NA    FALSE      <NA>   
#> # ℹ 60 more rows
```

The appended rows carry only a name: the listing API does not report
size, WER or the transcribe.cpp architecture, and the repository tags
are not a safe substitute (`moonshine-streaming-*` is tagged
`moonshine`, but its family is `moonshine_streaming`). Read the
authoritative architecture with `transcribe_model_info()` after
downloading. The refreshed catalogue is cached in
`transcribe_cache_dir()`, so later sessions list it without another API
call, and a name that is not in the curated set makes
`transcribe_download_model()` check the catalogue by itself before
giving up – refreshing by hand is only needed to browse the list or to
pick up newly published models.

This is a convenience, not a limit: any GGUF converted for
transcribe.cpp works. Browse the catalogue at
[huggingface.co/handy-computer](https://huggingface.co/handy-computer)
and pass a path or URL directly.

``` r
m <- transcribe_load_model("~/models/parakeet-tdt-0.6b-v3-Q8_0.gguf")
transcribe_capabilities(m)
transcribe_supports(m, "diarization")
```

## Reusing a model

Loading a model is the expensive part. Load once, then reuse the
session:

``` r
m <- transcribe_load_model("whisper-tiny")
#> ✔ Using cached model 'C:\Users\johannes\AppData\Local/R/cache/R/rtranscribe/whisper-tiny-Q8_0.gguf'.
s <- transcribe_session(m, n_threads = 8)

# assuming that the folder audio contains audio files
for (f in list.files("audio", full.names = TRUE)) {
  res <- transcribe_run(s, f)
  cat(basename(f), ":", res$text, "\n")
}
```

For many short clips, `transcribe_run_batch()` processes them in one
dispatch:

``` r
files <- list.files("inst/extdata", pattern = "\\.wav$", full.names = TRUE)
results <- transcribe_run_batch(s, files)
results
#> [[1]]
#> <transcribe_result>
#> • language: "de"
#> • timestamps: "segment"
#> • audio: 29.3s (34.7x real time)
#> • 1 segment, 0 words
#> ────────────────────────────────────────────────────────────────────────────────
#> [00:00:00.000 -> 00:00:29.000] Am Strand der Bade anzug die Badehose, die Sandalen, die Luftmatratze, das Handtuch, das Eis, der Ball, die Sonne, das Meer, die Wellen,
#> 
#> [[2]]
#> <transcribe_result>
#> • language: "en"
#> • timestamps: "segment"
#> • audio: 11s (15.1x real time)
#> • 1 segment, 0 words
#> ────────────────────────────────────────────────────────────────────────────────
#> [00:00:00.000 -> 00:00:10.500] And so my fellow Americans ask not what your country can do for you, ask what you can do for your country.
```

## Timestamps, translation and speakers

Timestamps, translation and diarization are three independent
capabilities and no single family has all three, so this section uses
three sessions. Whisper tops out at segment timestamps; Parakeet
resolves timings per token but has no translate head; speaker
attribution needs a model trained for it.

``` r
# Word-level timings: Parakeet times every token, so "word" is available
pm <- transcribe_load_model("parakeet-tdt-0.6b-v3")
#> ℹ Do you want to download "parakeet-tdt-0.6b-v3"?
#>  (Yes/no/cancel)
#> ℹ Downloading "parakeet-tdt-0.6b-v3" (~740 MB) to 'C:\Users\johannes\AppData\Local/R/cache/R/rtranscribe'
#> ✔ Saved 'C:\Users\johannes\AppData\Local/R/cache/R/rtranscribe/parakeet-tdt-0.6b-v3-Q8_0.gguf'.
ps <- transcribe_session(pm, n_threads = 8)
res <- transcribe_run(ps, jfk_file, timestamps = "word")
res$words
#> # A tibble: 22 × 6
#>    start   end text       segment first_token n_tokens
#>    <dbl> <dbl> <chr>        <int>       <int>    <int>
#>  1  0.24  0.56 And              1           0        0
#>  2  0.56  1.04 so,              1           0        0
#>  3  1.04  1.28 my               1           0        0
#>  4  1.28  1.76 fellow           1           0        0
#>  5  1.76  3.28 Americans,       1           0        0
#>  6  3.28  3.92 ask              1           0        0
#>  7  4.24  4.56 not              1           0        0
#>  8  5.2   5.52 what             1           0        0
#>  9  5.68  6    your             1           0        0
#> 10  6     6.56 country          1           0        0
#> # ℹ 12 more rows

# Translate into English. Note the model: the turbo distillation dropped the
# translate task, so this needs a plain multilingual whisper.
tm <- transcribe_load_model("whisper-base")
#> ℹ Do you want to download "whisper-base"?
#>  (Yes/no/cancel)
#> ℹ Downloading "whisper-base" (~81 MB) to 'C:\Users\johannes\AppData\Local/R/cache/R/rtranscribe'
#> ✔ Saved 'C:\Users\johannes\AppData\Local/R/cache/R/rtranscribe/whisper-base-Q8_0.gguf'.
german_file <- system.file("extdata", "german.wav", package = "rtranscribe")
transcribe_run(
  transcribe_session(tm),
  german_file,
  task = "translate",
  target_language = "en"
)
#> <transcribe_result>
#> • language: "de"
#> • timestamps: "segment"
#> • audio: 29.3s (10.8x real time)
#> • 2 segments, 0 words
#> ────────────────────────────────────────────────────────────────────────────────
#> [00:00:00.000 -> 00:00:24.760] On the beach the boat train, the boat train, the sandals, the air mattress, the shower, the ice, the ball, the sun,
#> [00:00:24.760 -> 00:00:27.720] The way around...
```

``` r
# Speaker attribution, on a model that advertises it
dm <- transcribe_load_model("moss-transcribe-diarize")
res <- transcribe_run(transcribe_session(dm), "meeting.wav", diarize = TRUE)
res$speakers
res$segments$speaker_id
```

Asking a model for something it cannot do is an error rather than a
silent downgrade – `unsupported timestamp granularity (status 12)` for
timestamps, `unsupported task (status 11)` for translation – so check
the model first:

``` r
transcribe_capabilities(pm)$max_timestamp_kind # "token"
#> [1] "token"
transcribe_capabilities(m)$max_timestamp_kind # "segment"
#> [1] "segment"
transcribe_capabilities(m)$supports_translate # FALSE, on turbo
#> [1] TRUE
transcribe_supports(pm, "diarization")
#> [1] FALSE
```

Both limits are properties of the model, not of its size. Every Whisper
variant caps at `"segment"`, `whisper-large-v3-turbo` included;
Parakeet, GigaAM and MedASR reach `"token"`, `granite-speech-*-plus`
reaches `"word"`, and the remaining families report `"none"`.
`timestamps = "auto"` (the default) never errors: it resolves to
whatever the model can produce, and `res$timestamp_kind` reports what
you actually got.

## Long recordings

An hour-long meeting is too much for one run with some models.
MOSS-Transcribe-Diarize, for one, sizes its memory to the whole
recording: one pass over an hour runs out of memory on a GPU and takes
hours on a CPU. `transcribe_long()` cuts the recording into 10-minute
chunks at quiet points, transcribes them with one session, and stitches
the pieces back into one result. A diarization model run over the whole
recording keeps the speaker ids the same from start to end:

```r
res <- transcribe_long(
  "meeting.mp4",
  "MOSS-Transcribe-Diarize",
  diarizer = "Nemotron-3-Diarization", # 109 MB, up to 8 speakers
  checkpoint = "meeting.rds"           # finished chunks survive Ctrl-C
)
res$chunks   # one row per chunk: where it was cut, its status, its run time
res$segments # speaker_id holds across the recording
```

On a 60-minute meeting with 8 people, this took under 5 minutes on an
integrated GPU (Radeon 8060S, Vulkan) and found all 8 speakers.

Without a diarizer, the model's own speaker labels are linked from chunk
to chunk through the 30-second overlaps. Someone who says nothing during
an overlap gets a new id, so one person can end up with several (24 ids
for the 8 people in that meeting), and a warning says so.

The diarizer also gives speakers to a model that cannot tell them apart
itself. With word timestamps, a segment is split where the speaker
changes:

```r
transcribe_long(
  "meeting.mp4",
  "parakeet-tdt-0.6b-v3",
  diarizer = "Nemotron-3-Diarization",
  timestamps = "word"
)
```

`transcribe_diarize()` returns the speaker turns alone.
`transcribe_run()` points at `transcribe_long()` when a recording is
long enough for that to matter, and warns when a transcript ends minutes
before the audio does: that is how a model that stops early without
saying so shows up.

## Model-specific options

Some families expose knobs that do not generalise. They are passed with
`family =` and validated against the loaded model:

``` r
# Get a file for transcription
video_f <- curl::curl_download(
  "https://www.gesis.org/fileadmin/Home/GESIS-Imagefilm_en.webm",
  "GESIS-Imagefilm_en.webm"
)
```

``` r
# Bias Whisper's decoding toward domain vocabulary
transcribe_run(
  s,
  video_f,
  family = whisper_options(
    initial_prompt = "GESIS – Leibniz Institute for the Social Sciences "
  )
)
#> <transcribe_result>
#> • language: "en"
#> • timestamps: "segment"
#> • audio: 134.9s (30.4x real time)
#> • 20 segments, 0 words
#> ────────────────────────────────────────────────────────────────────────────────
#> [00:00:00.000 -> 00:00:07.000] GESIS is one of the world's leading infrastructural institutions for social science research.
#> [00:00:07.000 -> 00:00:15.000] With over 350 employees and manheim and colon, we contribute to a better understanding of our society.
#> [00:00:15.000 -> 00:00:20.000] What attitudes and opinions do people in Germany have?
#> [00:00:20.000 -> 00:00:24.000] What values are important to them? How has their thinking changed over time?
#> [00:00:24.000 -> 00:00:29.000] And how does it differ from our European neighbors and worldwide?
#> ... 15 more segments

transcribe_accepts_options(m, whisper_options()) # TRUE for whisper models
#> [1] TRUE
```

Also available: `parakeet_stream_options()`,
`parakeet_buffered_stream_options()`, `moonshine_streaming_options()`
and `voxtral_realtime_options()`.

## GPU backends

The default build is CPU-only, because it has to work on any machine
with a compiler. A GPU backend is compiled in on request, at install
time:

``` sh
TRANSCRIBE_R_VULKAN=1 R CMD INSTALL .   # AMD, Intel and NVIDIA
TRANSCRIBE_R_CUDA=1   R CMD INSTALL .   # NVIDIA only
TRANSCRIBE_R_METAL=1  R CMD INSTALL .   # Apple Silicon
```

The same variables work with `pak` and `remotes`, which build from
source when installing from GitHub. Set them in `~/.Renviron`
(`usethis::edit_r_environ(scope = "project")`) rather than with
`Sys.setenv()`: pak builds in a background process that inherits the
environment when it starts, so a variable set later in the session may
not reach the build.

``` r
# ~/.Renviron:  TRANSCRIBE_R_VULKAN=1
pak::pak("JBGruber/rtranscribe")
```

Each backend needs its SDK at build time — Vulkan needs the loader
headers, the SPIR-V headers and the `glslc` shader compiler, CUDA needs
the toolkit — and `configure` checks for them up front, with a
per-distribution install hint if something is missing. More than one can
be enabled in the same build.

Then use it:

``` r
transcribe_devices()                     # every device the runtime can see
transcribe_backend_available("vulkan")   # TRUE only if a Vulkan device is there
m <- transcribe_load_model(path, backend = "vulkan")   # or "auto"
```

`transcribe_backend_available()` is a device probe, not a build probe:
it needs both a build that compiled the backend in *and* a working
driver, so it stays `FALSE` on a Vulkan build running on a machine with
no Vulkan device.

`backend = "auto"` takes the first GPU device that initialises (discrete
before integrated) and falls back to the CPU if none does, so a GPU
build still runs on a machine with no usable GPU. Naming a backend
explicitly is an assertion: `backend = "vulkan"` errors rather than
falling back.

Two caveats. Prebuilt r-universe binaries are CPU-only, so a GPU build
always means a source install. And of the three, only Vulkan has been
tested here — CUDA and Metal are wired up but unverified on hardware.
