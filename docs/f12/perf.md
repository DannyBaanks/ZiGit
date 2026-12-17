# F12 performance and repository maintenance

Base `4769e8e`, branch `swarm/f12-perf`. The sandbox mounts the original Git metadata read-only. Commits use `GIT_DIR=.zig-cache/git` copied once from this checkout. The handoff is `.zig-cache/perf.bundle`. No changes were pushed.

## Measurements

Run `BENCH_RUNS=5 nice zig build bench -j1 -Doptimize=ReleaseFast -- local` from the checkout. The raw TSV lands in `.zig-cache/local.tsv`. The former stress script is available as `tests/bench-f10.sh`. The control executable was built with Zig 0.16.0 from `git archive 4769e8e` in `.zig-cache/before`. Git 2.43.0 and ZiGit each ran five times per command. The table gives the median wall milliseconds and maximum RSS in KiB across the runs. Timing uses Python's monotonic clock around GNU time -v, including process launch. Output goes to /dev/null. A successful exit alone does not establish output parity.

The checkout had 20 packs and 226 commits on HEAD. The worktree changed during development, so status, grep and diff did not run on identical content across versions. The fast-import fixture used 20,000 linear commits, a counter changed every ten commits, a 1,500-line text file introduced near the tip, and a Git-written commit-graph. The initial fixture occupied 5,104 KiB. Blame on this history covers few changes to the file. Checkout blame uses src/refs.zig. Shared CPU and disk contention was substantial. Compare the two Git columns to gauge noise, particularly for the baseline history log. No CPU isolation or cache flushes.

## Matched repeat after the four gates

Five runs per command and tool, using the same checkout content for both builds. Each cell gives median milliseconds / maximum RSS KiB. The Git columns are the controls for their respective runs. The generated history uses deterministic dates and messages. A separate fallback smoke run with GNU time disabled completed for history rev-list. The fallback isolates child RSS per group in a fresh process.

| Repo | Command | Git with BASE | BASE | Git with final | Final |
| --- | --- | ---: | ---: | ---: | ---: |
| checkout | `status` | 7.403 / 5628 | 9.397 / 2896 | 7.75 / 5564 | 7.135 / 3608 |
| checkout | `log -n 1000` | 4.488 / 5752 | 165.723 / 3144 | 4.355 / 5724 | 13.034 / 5460 |
| checkout | `log --oneline` | 5.163 / 5752 | 526.268 / 2968 | 5.946 / 5624 | 22.189 / 5144 |
| checkout | `rev-list --all --count` | 4.658 / 5536 | 122.399 / 3060 | 4.371 / 5656 | 13.224 / 5528 |
| checkout | `diff HEAD~50` | 24.699 / 7256 | 903.105 / 7356 | 24.559 / 7204 | 53.323 / 10772 |
| checkout | `ls-files` | 2.747 / 4324 | 2.418 / 1932 | 2.385 / 4292 | 1.922 / 2644 |
| checkout | `show HEAD` | 3.239 / 5752 | 14.917 / 3544 | 3.115 / 5804 | 5.723 / 5972 |
| checkout | `blame src/refs.zig` | 6.911 / 6840 | 109.24 / 10480 | 7.159 / 6952 | 32.757 / 12436 |
| checkout | `grep const` | 3.529 / 6104 | 17.827 / 2596 | 4.315 / 6184 | 16.984 / 3220 |
| checkout | `cat-file --batch-all-objects --batch-check` | 8.819 / 8700 | 1671.601 / 16480 | 9.888 / 8776 | 668.845 / 19464 |
| history | `status` | 3.544 / 6400 | 5.165 / 4296 | 2.999 / 6496 | 4.439 / 5020 |
| history | `log -n 1000` | 7.121 / 7404 | 19.249 / 5148 | 6.649 / 7404 | 20.641 / 5912 |
| history | `log --oneline` | 72.908 / 12032 | 436.55 / 23204 | 73.337 / 12100 | 434.335 / 23900 |
| history | `rev-list --all --count` | 8.071 / 8892 | 286.095 / 18848 | 8.066 / 8920 | 6.021 / 6236 |
| history | `diff HEAD~50` | 3.105 / 7580 | 6.197 / 4576 | 3.481 / 7648 | 5.717 / 5148 |
| history | `ls-files` | 2.259 / 4260 | 1.768 / 1804 | 2.334 / 4348 | 1.744 / 2520 |
| history | `show HEAD` | 2.597 / 6648 | 7.036 / 6364 | 2.677 / 6688 | 6.678 / 7380 |
| history | `blame long.txt` | 3.501 / 7340 | 6.706 / 5064 | 4.01 / 7088 | 5.682 / 5788 |
| history | `grep benchmark` | 3.405 / 5324 | 1.899 / 2116 | 3.168 / 5232 | 2.383 / 2776 |
| history | `cat-file --batch-all-objects --batch-check` | 8.824 / 8852 | 573.679 / 22216 | 8.276 / 8804 | 566.306 / 22704 |

A further five-run checkout batch-check using the intermediate graph build measured 710.138 ms and 14136 KiB, against 668.845 ms and 19464 KiB for the final build. This comparison includes changes to MIDX lookup and the delta cache. The history log -n 1000 and grep medians regressed slightly in this repeat. The largest remaining gap is batch-check.

A separate stdout comparison across both repositories matched BASE byte for byte for all 20 command runs. Against Git, log -n 1000, diff HEAD~50, show HEAD and blame differed on both repositories. Examples include unexpanded tabs in checkout merge messages, retained trailing spaces in the generated commit messages, seven instead of eight hex digits in patch index lines, and eight instead of nine in checkout blame. These differences predate this work. Other benchmark commands matched Git.

## Initial measurements under concurrent load

| Repo | Command | Git initial | BASE | Index change | Final | Git final |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| checkout | `status` | 9.996 / 5584 | 9.651 / 3700 | 7.611 / 3700 | 408.04 / 3608 | 101.269 / 5532 |
| checkout | `log -n 1000` | 4.27 / 5716 | 175.828 / 4108 | 13.992 / 5364 | 608.48 / 5460 | 2612.895 / 5552 |
| checkout | `log --oneline` | 5.356 / 5748 | 553.259 / 3844 | 23.488 / 5172 | 1221.726 / 5144 | 574.167 / 5580 |
| checkout | `rev-list --all --count` | 120.283 / 5684 | 203.947 / 3800 | 12.381 / 5300 | 32.179 / 5528 | 78.623 / 5540 |
| checkout | `diff HEAD~50` | 527.181 / 7224 | 948.214 / 8216 | 56.622 / 9588 | 55.302 / 10904 | 38.425 / 7228 |
| checkout | `ls-files` | 1.819 / 4376 | 1.547 / 2612 | 1.766 / 2612 | 1.703 / 2772 | 1.89 / 4320 |
| checkout | `show HEAD` | 3.648 / 5748 | 14.709 / 4400 | 5.666 / 5684 | 6.168 / 5908 | 3.442 / 5640 |
| checkout | `blame src/refs.zig` | 6.53 / 6852 | 115.746 / 11336 | 34.725 / 12668 | 33.739 / 12436 | 6.52 / 6948 |
| checkout | `grep const` | 4.062 / 6332 | 18.829 / 3380 | 17.793 / 3380 | 17.977 / 3220 | 4.145 / 6120 |
| checkout | `cat-file --batch-all-objects --batch-check` | 9.123 / 8636 | 1566.762 / 15944 | 741.225 / 17376 | 669.226 / 18364 | 10.084 / 8496 |
| history | `status` | 2.528 / 6496 | 4.371 / 4980 | 203.391 / 5040 | 4.271 / 5080 | 2.64 / 6364 |
| history | `log -n 1000` | 7.458 / 7436 | 22.005 / 5812 | 103.744 / 5744 | 23.074 / 5976 | 7.309 / 7528 |
| history | `log --oneline` | 1622.327 / 11908 | 480.52 / 23988 | 476.556 / 23924 | 466.01 / 24088 | 74.986 / 12004 |
| history | `rev-list --all --count` | 108.195 / 9052 | 316.976 / 19444 | 296.082 / 19632 | 96.923 / 6296 | 154.26 / 8800 |
| history | `diff HEAD~50` | 2.991 / 7612 | 6.016 / 5172 | 6.121 / 5164 | 102.429 / 5208 | 98.112 / 7664 |
| history | `ls-files` | 1.828 / 4316 | 1.512 / 2484 | 1.326 / 2352 | 96.837 / 2520 | 110.395 / 4340 |
| history | `show HEAD` | 2.582 / 6672 | 6.947 / 7092 | 6.615 / 7084 | 195.299 / 7444 | 96.882 / 6636 |
| history | `blame long.txt` | 3.157 / 7220 | 6.042 / 6008 | 6.152 / 5940 | 170.741 / 5784 | 100.746 / 7144 |
| history | `grep benchmark` | 2.95 / 5220 | 1.805 / 2996 | 1.715 / 2860 | 98.989 / 2776 | 97.177 / 5244 |
| history | `cat-file --batch-all-objects --batch-check` | 9.996 / 8820 | 652.56 / 22736 | 615.438 / 22744 | 731.865 / 22740 | 239.831 / 8804 |

The final run includes the cross-pack delta cache. Git's checkout log -n 1000 changed from 4.27 to 2612.895 ms during a period of high I/O pressure. These samples cannot establish a reliable speedup for the delta cache. Checkout batch-check measured 741.225 ms after the index change and 669.226 ms with all changes. It still inflates and hashes packed objects to read their headers. Peak RSS for that command went from 15944 to 18364 KiB.

## Hot paths

* CPU cycles were unavailable in perf stat. Temporary counters in the baseline index loader showed 5135 loads, 5122 parses and 138839776 bytes read for checkout log --oneline. For log -n 1000 they showed 1535 loads, 1522 parses and 41579296 bytes. The counters used a separate Debug build. All timed builds used ReleaseFast.
* The former single-index cache thrashed when alternating packs. The new arena resets at 64 indexes or an estimated 32 MiB, allowing a single larger index. Each hit still checks file identity, size, ctime and mtime. The checked fanout narrows full-ID binary searches. Prefix lookup retains its existing odd-nibble behavior. The isolated checkout log --oneline median changed from 553.259 to 23.488 ms.
* On the same generated history, rev-list --all --count measured 296.082 ms with only the index change and 6.424 ms in a separate five-run graph benchmark (Git 10.957 ms, ZiGit max RSS 6136 KiB). The fast path follows parent positions after checksum, layout and generation checks, using a visited array instead of materializing every commit. Stale or unsupported graphs fall back.
* Delta bases are keyed by pack checksum and offset. Small verified leaves of at most 64 KiB use the same 256-slot storage and core.deltaBaseCacheLimit bound. Objects returned to callers still own their bytes. This avoids clearing the inflation window and all decoded bases on every pack switch.

Shared code changes include pack_cache, pack_store, pack_index, selfhost_index and repo for lookup, lifetime and configuration, cmd_log and export_graph for counting, cmd_maint for pack publication and task reuse, export_replace for raw object access, commit_ident for default dates and dispatch lines in main. The main additions are in perf*, midx* and cmd_perf.

## Commands and compatibility

* `multi-pack-index write` emits version 1 PNAM, OIDF, OIDL, OOFF and, for offsets over 32 bits, LOFF. Supports SHA-1 and SHA-256, v1 and v2 pack indexes, --object-dir, --stdin-packs, --preferred-pack= and --no-bitmap. It rebuilds from indexes and prefers newer pack mtimes on overlap. `verify` checks chunk layout, order, fanout, checksum, referenced index contents and pack existence. A missing MIDX is allowed. Normal full-ID reads use a validated MIDX to try a pack first, then validate the pack index and object hash. Missing or unusable hints fall back to ordinary searches. Prefix ambiguity checks still visit all indexes.
* `multi-pack-index expire` verifies archived data before dropping unreferenced packs. Kept, cruft and promisor packs are protected. `repack` accepts --batch-size= with the config size parser. It selects by age and estimated contribution, publishes a pack through the existing Zig encoder, and rewrites the MIDX. Removal waits for expire. The index writer uses an exclusive lock and rename. A completed pack may survive an interrupted MIDX update.
* `maintenance run` accepts --task= or --task with a separate name, --auto and quiet flags. Without an explicit selection, maintenance.<task>.enabled controls tasks, with gc enabled by default. Tasks reuse the existing gc, pack-refs, single-file commit-graph and pack writers. Loose objects already packed are pruned before packing up to 50,000 remaining objects. Incremental repack uses the second-largest pack size plus one as its batch threshold. `register` and `unregister` support --config-file, and unregister accepts --force. Registration disables local maintenance.auto and supplies incremental strategy when unset. Scheduler start and stop refuse explicitly.
* `for-each-repo --config=<key> [--] ...` runs ZiGit with -C for each configured path, stopping on failure. Registration also invokes ZiGit's own config editor. No Git subprocess is used by ZiGit. `pack-redundant --i-still-use-this --all` considers unique objects and remaining coverage, with --alt-odb, --verbose and stdin exclusions. `unpack-file` writes a private, exclusively created temporary file. Aliases init-db, stage and fsck-objects dispatch to init, add and fsck.
* Default author and committer timestamps now use the existing export_time TZif reader. Named zones in TZ take precedence over /etc/localtime. Explicit dates are unchanged.

## Checks and remaining differences

The baseline negative control ran `bash tests/diff.sh .zig-cache/before/zig-out/bin/zigit '^perf'`. The graph parity case already passed on BASE. All newly dispatched commands and the default-zone case failed there. The benchmark hot paths are performance changes with existing correct output. Checkout log --oneline and the full batch-check output were compared with Git using cmp after the pack index change.

The reproductions below use a fresh initialized repository with a configured identity. See tests/cases.d/perf.sh for the exact oracle scripts and fixtures.

| Cases | Reproduction and result |
|---|---|
| graph | Write a reachable commit-graph, then count with rev-list --all --count. Repeat with core.commitGraph=false, a newer tip and a replace ref. |
| midx-sha1, midx-sha256 | Pack two successive commits separately. Write the MIDX, hash its bytes and verify with both tools. Read a packed blob and history. |
| midx-empty, midx-expire | Write without packs to get an error. With two disjoint packs, write, repack, expire, verify, fsck and count remaining packs. |
| each | Configure two run.repo values and run for-each-repo --config=run.repo -- rev-parse --show-toplevel. |
| unpack, unpack-tree | Unpack a binary blob and check the temporary name, mode and bytes. Reject a commit supplied as HEAD. |
| stage, init-db, fsck-objects | Run each alias on a minimal repository and compare state and output. |
| local-time | Unset GIT_AUTHOR_DATE and GIT_COMMITTER_DATE, then commit with TZ=Asia/Kathmandu. Both headers now end in +0545 instead of +0000. |
| maintenance-refs, maintenance-config | Enable only pack-refs, inspect packed-refs, then separately exercise registration and forced removal with a private config file. |
| maintenance-invalid, maintenance-duplicate, maintenance-auto | Select a missing task or repeat gc. Check automatic maintenance below threshold. |
| maintenance-loose, maintenance-graph | Run loose-objects twice, check pack hash output presence, counts and fsck. Verify the graph after the graph task. |
| redundant, redundant-refuse | Run pack-redundant --all with and without the removal opt-in in an empty store. |

Open limitations

* The graph shortcut is limited to unfiltered rev-list --all --count. Other walks still read commit objects. Split graphs, octopus edges, shallow stores, grafts, replacements, missing tips and validation failures use the normal path. A valid graph is trusted for ancestry. Status already performs a stat comparison with timestamp and racy checks. No additional status optimization was measured or applied.
* No MIDX bitmaps, reverse-index cleanup, split chains or incremental reuse of old MIDX rows. Duplicate choices can differ for tied timestamps or a previously preferred pack. Large-offset encoding was not exercised with a real multi-GiB pack. Progress output and some diagnostics differ. Expire and repack target the primary store. Kept packs are always protected. Core.multiPackIndex is checked in repository config for the read hint. A hint still requires an available pack index. The existing GC path does not maintain MIDX files.
* Automatic thresholds are approximate. The graph task counts reachable commits without subtracting those already in the graph. Incremental repack counts local packs. Automatic pack-refs is skipped. There is no scheduled execution, prefetch or Trace2. The graph task writes a single file. Pack hashes can differ due to compression and object order. Verbose pack-redundant output is partial and coverage ties can differ. Alternate handling covers direct packed alternates. Arbitrary POSIX TZ specifications are outside the existing TZif reader.

## Verification

Ran the four gates serially with nice, -j1 and --summary all. Ptrace returned Operation not permitted, so faults used ZIGIT_FAULT_INJECTOR=$PWD/tests/refsfaults_inject.py. The existing per-process trace loop covers 19 new ENOSPC/EIO checks for multi-pack-index write, maintenance pack-refs and loose-objects. Each checks for lock/temp debris, strict fsck, unchanged object inventory and successful retry.

```
Build Summary: 3/3 steps succeeded; 23/23 tests passed
test success
+- run test 23 pass (23 total) 1s MaxRSS:6M
   +- compile test Debug native success 481ms MaxRSS:162M

pass=1377 fail=0 known=4
Build Summary: 3/3 steps succeeded
diff success
+- run bash success 5m
   +- compile exe zigit Debug native cached 8ms MaxRSS:37M

faults: pass=375 fail=0
Build Summary: 3/3 steps succeeded
faults success
+- run bash success 1m
   +- compile exe zigit Debug native cached 8ms MaxRSS:37M

t3403-rebase-skip: 8 passed, 0 failed, 12 skipped
Build Summary: 3/3 steps succeeded
upstream success
+- run bash success 9m
   +- compile exe zigit Debug native cached 7ms MaxRSS:37M
```

Upstream test-lib counters across 206 scripts sum to 10032 passed, 0 failed, 2435 skipped. t0034-root-safe-directory skipped separately because GIT_TEST_ALLOW_SUDO was unset. The new scripts contributed 116 passed, 0 failed and 35 skipped. The harness routes the target command to ZiGit and uses Git for fixture and supporting commands. Counts include setup, cleanup and Git-only reader checks.

```
t5319-multi-pack-index: 84 passed, 0 failed, 5 skipped
t7900-maintenance: 11 passed, 0 failed, 30 skipped
t0068-for-each-repo: 4 passed, 0 failed, 0 skipped
t5323-pack-redundant: 17 passed, 0 failed, 0 skipped
```

The manifest records individual reasons. MIDX skips cover alternate reverse-index cleanup and a synthetic large-offset fixture that edits index bytes without updating the checksum. Maintenance skips cover Trace2 assertions and their setup dependencies, prefetch, schedules, platform schedulers and an expensive large-file case. The two-pass loose-objects differential case checks inventory and hash output presence, since Git and ZiGit produce different compressed pack bytes.
