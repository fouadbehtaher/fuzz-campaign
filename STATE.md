# Campaign state - what was broken and what fixed it

Written 27 Dec 2026 when the CI fuzzing lane was closed. Everything here was found
by measurement, not by reading the code. Keep it if the harness is pointed at a new
target; every one of these bugs silently produced a green job that had done nothing.

## 1. libFuzzer stopped at the first artifact, so most of a window was idle

Before: a timeout, crash or OOM ended the process. The job went on to summarise and
upload, the check-run stayed green, and the reported exec count was whatever the
first few minutes produced.

- jbig2dec: 2,135 execs in a 5.5 h window (crashes in its first minutes)
- libjpeg_turbo: 45,019 execs in one window, 124,480 in another

The first attempt at a fix (c171db55) added -ignore_crashes/-ignore_timeouts/
-ignore_ooms. Those flags do nothing outside fork mode, and the run still ended
early: libjpeg_turbo's job finished 21 minutes in (started 01:01:33Z, completed
01:22:25Z) with 124,480 execs.

After: -fork=1 (d1416f96) so a crash, timeout or OOM is recorded and the fuzzer
keeps going. Run #44 was dispatched with jbig2dec and libjpeg_turbo in it to
confirm the fix; the "fuzz end" line below is how you check it, by comparing the
engine's own run time against the requested max_seconds.

## 2. AFL targets carried their seeds, not what they learned

Before: afl-fuzz writes its evolved inputs to `$OUT/afl/default/queue`, while the
carry step zipped `$OUT/corpus`, which holds only the seeds. Every window restarted
from seeds.

- djvulibre_mmr carried 7 inputs, poppler 81, libtiff_tiffcrop 31 - the seed counts.

After: after the AFL run, the queue is copied into the corpus as `queue-<sanitised
name>` (e049e508), so the carry step ships it. Corpus size after a window should be
in the thousands, not the seed count.

## 3. The byte cap kept the wrong inputs

Before: the carry step took the first 1,500 files under 512 KB, in find order, and
freetype's 3,527-font corpus blew past what the branch push would take. The push
then failed ten times and the whole corpus was lost silently.

After: cap by total bytes per target, 20,000,000, and take the smallest inputs first
(0f6ef543). When the cap bites it keeps many small inputs instead of a few large
ones: libarchive filled it with 1,002 inputs and skipped 498, freetype with 94 and
skipped 1,406.

## 4. A short window looked identical to a long one

Before: the summary published execs, edges and crashes, all of which a 20-minute run
can also produce.

After: 8791a800 prints `fuzz end target=<t> engine=<e> alarms=<n> log_end=<engine's
own closing line>`, so the engine's "Done N runs in M second(s)" is in the
annotations. Compare M against the requested max_seconds before believing a run.

## 5. The prune skipped AFL targets

Before: prune looked only for `bin/fuzz_target`, so any target driven through a
command line with `@@` skipped the prune and replayed its whole carried corpus.

After: the prune reads `$OUT/cmd`, substitutes `@@` with the input path, and drops
inputs that take longer than the per-input timeout (campaign.sh, prune mode).

## Operational facts worth keeping

- Results are read through the check-runs API and the annotation endpoint only; job
  logs and artifacts are not readable. Use a cache-busting query parameter.
- The workflow holds one run per branch (concurrency group), so a dispatch queues
  behind the running wave instead of racing its corpus pushes.
- Public record keeps the build, the input hash, the sanitizer class and the
  disposition. Symbols, stacks and site labels stay in the encrypted bundle.
- Every failure in this campaign has been in the harness or the build recipe, never
  in the target's code. Suspect the harness first.
