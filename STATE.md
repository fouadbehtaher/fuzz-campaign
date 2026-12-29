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

## Next target, not started: a mail parser

Planned, not wired. Exim and Sendmail both sit in the Patch Rewards scope as
high-profile mail servers, both have no OSS-Fuzz project under any name tried
(exim, sendmail, gnu-*), and both are reachable by anyone who can open a
connection. Both take patches from outside contributors.

A day of work, and the shape matters more than the target. Feeding SMTP verbs to
the command parser will find very little: the interesting surface is what happens
after DATA. MIME boundary handling, header folding and continuation lines, encoded
words, the address parser and the message-body decoder are where mail parsers
actually break. The harness should build a well-formed envelope, then mutate the
body and the header structure, not just the verbs.

Correction worth keeping: c-ares is not a candidate. It has no project named
"ares", but it is in OSS-Fuzz as "c-ares" with libFuzzer, AFL and honggfuzz under
ASan, MSan and UBSan, and Google's DNS maintainer as primary contact. Check the
project name before calling anything unfuzzed.

## Lane closed: ncompress and cpio (28 Dec 2026)

ncompress - dropped as covered. The CLI under AFL reached 85 edges over 9.2M
executions. The decoder harness, calling the decoder directly with the CLI's
diagnostics compiled out and its exit() caught, reached 59 libFuzzer coverage
points over about 72.9M runs. The two counters are not directly comparable, but
neither is a jump, and about 110M executions across both produced no ASan or
UBSan report. The LZW decode path in a single-file decoder is simply small.

cpio - plateaued after the extraction harness. Listing: 356 edges. First
extraction window: 916 edges, 6,256,393 execs. Second extraction window: 920
edges, 5,868,705 execs. Four edges in a full window is a plateau, so the lane is
closed. Five crashes across the two extraction windows, every one of them a
timeout; no memory corruption at any point.

What a future window would need, if someone picks this up: a different surface,
not more time on this one. The extraction harness still exercises a single
process reading one archive from a file. The untried surfaces are cpio's create
path (-o), format conversion between the four archive formats, and extraction
with privileges (device nodes need root, which the runner does not give).

## Exim lane closed: the build recipe is unfinished (29 Dec 2026)

Four CI attempts at a batch-SMTP harness for exim 4.98. Every failure was in the
recipe, none in exim's code, and the lane stops here by decision rather than by
exhaustion.

1. Tarball path: 4.98 has moved to /pub/exim/exim4/old/, the current path 404s.
   The recipe now tries the current path, old/ and the downloads mirror in turn.
2. Link: objects built with -fsanitize=address but the binaries linked without it,
   because exim links with $(LFLAGS), not $(LDFLAGS). Both are set now.
3. config.h: buildconfig reads CONFIGURE_FILE at build time, and the recipe wrote
   the config after make. The config is written before make now.
4. Still failing at config.h, with exim's own message ending "... in the Local
   directory. Please review your build-time configuration." The annotation channel
   truncates the start of that line, so the exact complaint is unread.

What is still unknown, and the first thing to check next time: whether buildconfig
accepts EXIM_USER= (empty) for an unprivileged build at all, or insists on a real
account. Run scripts/Configure-config.h with the full log visible and read the
whole message; if a real account is required, add a useradd step and set
EXIM_USER/EXIM_GROUP, or build as root inside the job.

The second unknown is untouched because it needs a built binary: whether a shell
wrapper piping the file into `exim -bS` reaches exim's parser under AFL at all.
The forkserver handshake has died on an extra exec layer before in this repo, and
that is why the linked harness was the preferred design.

Recorded capability: campaign.sh carries an exim target that downloads, configures
and compiles exim 4.98 with ASan, a minimal accept-and-blackhole config with
acl_smtp_mime set, and two batch-SMTP seeds. Only the config.h step blocks it.
