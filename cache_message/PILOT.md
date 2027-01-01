# Offline integration pilot: Floppy + cache + mini messages

This is a **synthetic, local proof of integration**, not automatic dispatch
to AI providers and not an activated production cache. It only runs the
audited Floppy executable with `--read` on a provided snapshot, not a live
URL. No network, credentials, personal messages or production logs are
required. A local question and reply reference the evidence packet hash;
they do not send messages to a remote agent.

## Collector gate

`fulltree_snapshot.nim` constructs a manifest from an actual, isolated,
trusted, regular Git checkout. The initial policy is deliberately
clean-only:

- HEAD tree, index entries (stage 0, object ID, mode) and worktree must
  match exactly; verify bytes against Git blobs using one cat-file batch.
- Reject staged/unstaged changes, mutable permissions/mode, missing or
  extra paths (including ignored files and empty directories), symlinks,
  submodules, FIFOs, unsupported repo layouts, too-large trees and malformed
  entries. Unknown inputs fail closed; no fallback to a partial manifest.
- Use bounded read-only Git plumbing, no shell, no Git network protocols,
  no lazy fetch or replacement objects. Linux system Git, timeout, and
  Nim 2.4.4 are required; each Git process has a deadline. Intended for
  a coordinator-owned isolated checkout with no concurrent writer. Final
  path/index/tree checks also compare per-file inode, mode, size and
  nanosecond mtime/ctime; this is a defense against ordinary changes,
  not an atomic filesystem snapshot or a hostile-writer guarantee.
- A trusted caller still supplies dependency/environment/command/input
  and oracle identities; this is not proof for arbitrary commands
  (which can read outside the tree or depend on other state). Verify
  a full snapshot before and after execution, and before any replay.
  Do not enable arbitrary operational cache hits; support for dirty
  snapshots and separate stage/worktree mode/type representation remains
  future work. Only a deterministic allowlisted operation is eligible.

## Reproduce

From the repository root with Nim 2.4.4:

```sh
nim c -r cache_message/tests/test_fulltree_snapshot.nim
nim c -r -d:release cache_message/tests/test_fulltree_snapshot.nim
nim c -o:/tmp/floppy-pilot cache_message/tests/test_floppy_message_pilot.nim
timeout 45 /tmp/floppy-pilot /absolute/path/to/audited/floppy
nim c -d:release -o:/tmp/floppy-pilot-release cache_message/tests/test_floppy_message_pilot.nim
timeout 45 /tmp/floppy-pilot-release /absolute/path/to/audited/floppy
```

Use an independently verified Floppy build with support for offline
`--read` snapshots. Test fixtures are generated in fresh temporary Git
repositories and cleaned up; no user repository is modified. In the
integration test the source hash and all evidence offsets are checked,
and all required facts must be present. The baseline and each replay
must agree byte-for-byte. The test rejects expired cache, enforces
idempotent local messages and never interprets hashes as authentication.

## Observed synthetic result (Nim 2.4.4, Linux)

Collector 16/16 debug + 16/16 release; actual Floppy integration 17/17
debug + 17/17 release, 66 checks total. Floppy executable SHA-256:
`3713436dce55460b3e3c7306018fc9a3374cf676510306891aeddfc28f013c9c`.
The fixture's 29,110 source bytes produce a 316-byte evidence packet with
exact checks: 98.91% fewer bytes (not measured model tokens). Ten distinct
fresh target executions and ten exact replay checks; the replay executes
no target Floppy process. Measured release batch: fresh ~84 ms, verified
warm ~144 ms, so verification is slower for this small task. The cache
should only be selected for expensive deterministic work where measured
end-to-end savings justify verification overhead. No speed improvement,
production deployment, actual AI transport, or billed token saving is
claimed. An observer integrating real bounded private logs is separate.
