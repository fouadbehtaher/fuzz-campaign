# fuzz-campaign

A GitHub Actions harness for running AFL++ and libFuzzer against a fixed set of C/C++ parser libraries on standard hosted runners.

## What runs

`fuzz-campaign.yml` builds one target under AddressSanitizer and fuzzes it for a configurable budget. Every run is a manual dispatch; nothing is scheduled, and nothing is sent to any upstream project or third-party host.

Targets, each with a pinned source revision:

- djvulibre 3.5.30, MMR decoder, driven through `ddjvu` under AFL++
- jbig2dec 0.20, in-repo harness
- libtiff 4.7.2, twice: the `tiffcrop` CLI under AFL++, and the PixarLog codec under libFuzzer
- libheif, box parser
- libarchive 2d3a8539, the upstream all-format harness
- freetype 84255ea2, glyph loading across both TrueType interpreters
- poppler 68d8cab9, `pdftotext` under AFL++
- libjpeg-turbo 1c00544b, libgif 98ec5f7e, zlib 99623ef7, in-repo harnesses

A CLI target only counts if it passes a coverage gate: a mapping probe has to show the parser was actually reached, and the job fails with an annotation rather than reporting a hollow zero.

## What is published

Each run publishes numbers only, as check annotations: executions, coverage edges and crash count. Nothing else.

Crash records live in `crashes/`, one JSON file per crash, carrying the build, the input hash and size, the sanitizer class and the disposition. Stack traces and the crashing inputs themselves are not published in this repository.

## Branches

- `main` holds the workflow, the campaign script and the crash records.
- `corpus` is machine-generated. It holds one zip of the current fuzzing corpus per target and is rewritten on every run, so each run starts where the last one stopped. It is not hand-written, and its history is not kept.

`deploy/attackbox` builds a separate tooling image and is not part of the fuzzing jobs.

## Harness defects found and fixed

Four bugs in this harness each produced a green job that had done almost nothing. They are written up with before/after numbers in `STATE.md`:

- libFuzzer stopped at the first timeout or crash, so a 5.5 h window could be 20 minutes of work. Fixed with `-fork=1`, and the annotations now publish the engine's own `Done N runs in M second(s)` line so a short window cannot pass for a long one.
- AFL targets carried their seeds instead of the queue AFL learned, so they restarted every run. The queue is now copied into the corpus before the carry step.
- The corpus byte cap kept whatever came first. It now takes the smallest inputs first under a 20 MB per-target ceiling.
- The corpus prune skipped every CLI-driven target because it only looked for a libFuzzer binary. It now reads the target's command line and substitutes `@@`.
