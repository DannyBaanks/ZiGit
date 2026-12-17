# F7 local smart transport

Work started at `8dbf06a` on `swarm/f7-transport`. Git metadata was read-only.
The commits use a copy in `.zig-cache/git` with the same working directory.
The handoff is `.zig-cache/transport.bundle`. Nothing was pushed outside test
repositories. The branch uses a local worker identity because Git had no
configured author.

## Wire and storage

The behavior references were the Git 2.43.0 protocol common, pack,
capabilities and v2 manuals and the individual command manuals.
`src/pktline.zig` reads four ASCII hex digits into a fixed header and checks
the length before reading any payload. The caller provides 65,516 bytes.
It distinguishes flush, delimiter, response-end, ERR and binary data,
including empty data. Unit tests cover all controls, exact length limits,
bad digits, short reads and binary payloads. Both raw and mutated inputs
in `src/fuzz.zig` exercise this reader. Control messages have a separate
16 MiB session budget including a per-message charge.

The server and client share `src/transport.zig`. Its iterative walker checks
types, links and object hashes through commits, trees, blobs and annotated
tags. Gitlinks belong to other repositories and are excluded. Full packs
use the F6 writer and decoder, delta resolution, computed IDs, trailer
checks, index and reverse index. The incoming pack overlays the existing
object store in memory for connectivity and ancestry checks. The F6
publisher writes the pack and indexes with exclusive destinations before
ref preparation so the existing ref validator can read their headers.
A failed transaction removes files created by this transfer. A concurrent
reader could see a pack in that interval.

Shared changes are two dispatch lines in `src/main.zig`, exposing the
existing init and checkout `execute` helpers, adding pkt-line fuzz inputs,
and adding `stageFetchHead` and `commitAtomic` to `refs.Transaction`.
The latter holds the original exclusive locks while renaming staged hard
links and keeps backups until all updates succeed. Existing ref commands
retain their publication behavior. Rollback assumes hard links, one
filesystem failure, no concurrent changes to packs and no process crash.
Individual renames are atomic. There is no simultaneous multi-file snapshot
for readers or recovery journal. A connection failure after a successful
remote commit can leave the sender uncertain of its status.

## Commands

* `upload-pack [--advertise-refs] [--stateless-rpc] DIR` serves v0 and
  v1 with HEAD symref, peeled tags, multi_ack_detailed common ACKs,
  side-band-64k, no-progress and ofs-delta. With `GIT_PROTOCOL=version=2`
  it serves ls-refs with prefixes, symrefs, peel and unborn, and fetch
  with want, have, done, acknowledgments and sideband packfile sections.
  Wants must be advertised tips. Negotiation favors correctness over pack
  size. A common have can end a v2 round early.
* `receive-pack DIR` reads old/new/name commands, reports status, advertises
  atomic, delete-refs, no-thin and ofs-delta, and applies the entire batch
  together even without an atomic request. It checks expected old values,
  branch object types, receive.denyNonFastForwards, receive.denyDeletes
  and the checked-out branch of the main non-bare worktree. Force is
  normally a client decision. The server refuses current-branch changes
  by default. Both services respect local transfer and service hideRefs
  patterns with negation.
* Clients use a v0 pipe session with a spawned copy of ZiGit. Local paths
  and absolute file URLs work, including percent escapes. An explicit
  `--upload-pack=git-upload-pack` or `--receive-pack=git-receive-pack`
  selects an external peer for interoperability. The override is an
  executable path or name, without shell parsing. No Git backend is used.
* `ls-remote` supports named remotes, --get-url, --heads, --tags, --refs,
  --symref, --exit-code, quiet, suffix and single-star matching.
* `clone` supports --bare, --no-checkout, -b/--branch, --single-branch,
  --no-tags and quiet. It configures origin, the fetch mapping and branch
  tracking for a regular clone and sets origin/HEAD when the target was
  fetched. Initial checkout uses the F4 hard reset path in the new repo.
  Bare clones store heads directly. SHA-1 and SHA-256 use the advertised
  format.
* `fetch` handles a configured fetch mapping, explicit refspecs, force,
  prune, tags, no-tags, quiet, atomic updates and FETCH_HEAD. It never
  integrates another branch. Auto-following selects tags by reachable
  targets. The transfer can include additional annotated tag objects.
* `push` handles branch and tag sources, explicit destinations, simple
  wildcard mappings, +, --force, --delete, --all, --tags, --atomic and
  quiet. It checks ancestry locally, reads report-status and updates
  mapped tracking refs after successful changes.

## Reproductions

The differential suite fixes identity and dates. Its transport cases use
a main branch, a file, an annotated v1 tag and a topic branch. For clones
and fetches the cases compare Git-readable refs, config, files, FETCH_HEAD
or fsck results before dropping disposable repositories whose internal
pack layout and absolute URLs differ. Rejection cases compare status and
the relevant diagnostics. The checked-out branch case checks the rejection
line separately because Git also prints advice and can retain an unreachable
object. Full case bodies are in `tests/cases.d/transport.sh`.

| Minimal scenario | Finding and correction |
| --- | --- |
| `git -c protocol.version=2 clone --upload-pack='zigit upload-pack' file://$PWD/source copy` | The delimiter ended the outer request loop. Consume the delimiter inside a dedicated header loop. |
| `git clone source copy`, advance source, then in copy `zigit fetch --upload-pack=git-upload-pack origin main` | Refs sharing a tip caused repeated ACKs. Deduplicate haves and accept ACKs before sideband data. A source-only explicit fetch also omits automatic tag following. |
| In a clone with one extra commit, `zigit push origin main` to a non-bare source | Parsing the default refusal as a boolean let a checked-out branch advance. Refuse unless the mode explicitly permits the update. |
| Detach source at HEAD~ then `GIT_TEST_DEFAULT_INITIAL_BRANCH_NAME=main zigit clone --bare source copy` | Simultaneous explicit and indirect HEAD locks collided. Initialize with an unused unborn name for a detached bare clone. |
| Push a large file twice after appending a line, using `git push --receive-pack='zigit receive-pack' ../sink main` | A Git sender may assume thin pack support. Advertise no-thin and verify the second push with Git fsck. |
| Feed a commit-only pack lacking its tree or a pack with a zero trailer to `receive-pack --stateless-rpc` | Both Git and ZiGit report ng and leave the destination refs and object directory empty. |

## Boundaries

Smart HTTP, CGI, git daemon, SSH, ext helpers, shallow/deepen negotiation,
partial clones, mirror clones, alternates, gitfile remotes, submodules and
pull are outside this implementation. Shallow history would require
persistent boundary tracking in the graph walk. HTTP would need stateless
client negotiation and a separate CGI fixture. The client does not request
v2. Server capability sets and diagnostic output are smaller than Git's.
No hooks, pack streaming beyond F6 limits, configurable unpack threshold,
updateInstead checkout, linked-worktree protection or global transport
config. The main non-bare branch is the only worktree protected by the
receiver. Use these endpoints with trusted local repositories.

The client does not cover all Git refspec and remote selection rules,
negative mappings, multiple configured URLs or fetch mappings, raw object
wants, arbitrary glob syntax, sorting, prune-tags, push porcelain, push
prune, follow-tags or dry runs. Non-quiet fetch summaries omit per-ref rows.
Reflog messages, empty clone policy, local clone storage, tag selection for
single-branch clones and refusal advice can differ. A failed clone into
a pre-existing empty directory can leave initialization files. No files
are hard-linked from the source by clone.

## Verification

The baseline used `git archive 8dbf06a` in `.zig-cache/before`. Both
compiler caches and TMPDIR stayed under `.zig-cache`.

```text
bash tests/diff.sh .zig-cache/before/zig-out/bin/zigit '^transport\.'
pass=0 fail=29 known=0
bash tests/diff.sh zig-out/bin/zigit '^transport\.'
pass=29 fail=0 known=0
```

The fault fixtures transfer main and topic. The unmodified baseline
returned 128 for each probe. Git and this branch returned 0 and produced
matching pairs of refs. The fault suite uses the seccomp helper with
`ZIGIT_FAULT_INJECTOR="$PWD/tests/refsfaults_inject.py"`. It probes syscall
order, injects ENOSPC and EIO at pack, index and ref writes and EIO at
renames, checks for leftovers and preservation of FETCH_HEAD, retries
and runs Git fsck.

Only the five added upstream suites route the six transport commands to
ZiGit. Git handles other setup, including fetch-pack, test-tool and commands
with leading global options other than -C. Counts are for whole scripts
and include Git-only setup and checks. Each skipped test has a reason in
`tests/upstream/skips.txt`. Candidate t5701 calls Git's test-tool serve-v2
directly. Candidate t5702 returned `1..0 # SKIP git daemon failed to start`.
Neither was counted. The differential cases exercise v2 with a real Git
client over local pipes.

A direct stateless comparison used `GIT_PROTOCOL=version=2`,
`upload-pack --stateless-rpc`, a command=ls-refs packet, a delimiter,
symrefs, peel, unborn, a ref-prefix and a flush. Responses matched Git
byte for byte for each of HEAD, refs/heads/, refs/tags/ and refs/none/
against both a populated repository and an empty one. The baseline
rejected upload-pack in every run.

```text
zig build fuzz -Dfuzz-iters=2000 --summary all
fuzz seed=0x5eed2a17 inputs=4000 decoded=17 corrupt_zlib=2078 bad_header=1162 size_mismatch=240 trailing_garbage=503
Build Summary: 4/4 steps succeeded
fuzz success
```

The four existing known differences concern corrupt loose objects.

```text
zig build test --summary all
Build Summary: 3/3 steps succeeded; 23/23 tests passed
test success
zig build diff --summary all
pass=772 fail=0 known=4
Build Summary: 3/3 steps succeeded
diff success
ZIGIT_FAULT_INJECTOR="$PWD/tests/refsfaults_inject.py" zig build faults --summary all
refs: 85 ZiGit injections, 74 Git injections
faults: pass=160 fail=0
Build Summary: 3/3 steps succeeded
faults success
zig build upstream --summary all
t5500-fetch-pack: 317 passed, 0 failed, 57 skipped
t5510-fetch: 115 passed, 0 failed, 70 skipped
t5512-ls-remote: 30 passed, 0 failed, 6 skipped
t5516-fetch-push: 45 passed, 0 failed, 74 skipped
t5601-clone: 31 passed, 0 failed, 74 skipped
Build Summary: 3/3 steps succeeded
upstream success
Transport scripts: 538 passed, 0 failed, 281 skipped
All scripts: 2373 passed, 0 failed, 1727 skipped
```
