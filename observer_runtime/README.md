# Observer runtime integration (#13)

Real lifecycle wiring for the schema-v1 mini-IA observer. This is not
training, production telemetry, dispatch, or a collector.

## What it does

- `initObserver(path, maxBytes, origin, enabled, epoch)` opens/creates a
  private marked bounded JSONL store inside a private `0700` parent
  directory: the log plus `.store` marker, `.lock` and `.state` sidecars,
  all `0600`, single-link (`st_nlink == 1`), owned by the current user.
  Symlink/FIFO/non-regular/wrong-mode/wrong-owner/hard-linked files,
  symlink ancestors, non-private parents, and pre-existing unmarked files
  are refused without chmod, adoption, or any write to the unrelated file.
  Stores created before the marker existed are refused; start a new path.
  `closeObserver` emits one `ekClose` and is idempotent.
- Mutual exclusion is a Linux `flock` on a separately opened lock file:
  descriptor-scoped, so it excludes writers across processes and across
  threads of one process (POSIX `lockf` record locks are per-process and
  are not used). It is acquired with an immediate nonblocking attempt
  plus retries inside a `LockWaitMs = 2` ms budget. If another writer
  holds it, the event drops recoverably (health is not poisoned);
  telemetry adds at most that budget to the observed operation,
  sequences are never reused under contention, and later events recover
  once the lock is free. A store marker created but not yet written is
  likewise a recoverable temporary drop inside the same budget, adopted
  by a later event once complete.
- Wrappers instrument actual operations: `observedCachePut`,
  `observedCacheGet` (hit/miss/invalid, including a `CacheError` raised by
  the underlying get), `observedCacheGc`, and `observedAppendMessage`
  (created/duplicate/refused). Results and exact `CacheError` propagation
  are unchanged.
- Event IDs are generated internally from `/dev/urandom` (32 lowercase
  hex), never from content, paths, messages, hashes, or caller input.
- Sequence is crash-safe: `.state` records origin and last reserved
  sequence and is published atomically (private temp file, fsync, rename,
  parent fsync) under the lock before appending, so a crash leaves a gap
  but never reuses a sequence. Normal events are plain appends; rotation
  publishes the whole bounded log with the same atomic rename. A
  crash-interrupted append (reserved sequence ahead of the last complete
  line, partial trailing fragment) truncates only that fragment. Stale
  publication temps are removed only when valid private regular files;
  invalid temps are refused untouched. Corrupt state is never reset, and
  the `int64` sequence ceiling drops instead of wrapping.
- Origin is partitioned by the state sidecar and every retained line:
  synthetic/replay/measured records cannot mix in one log.
- Only fixed schema-v1 fields are emitted. No result, body, path, scope,
  prompt, URL, credential, or arbitrary payload is logged. `reward` stays
  null; there are no audited labels and no training here. GC does not
  record its removed-entry count as `bytes` (wrong unit); `bytes` stays
  absent until an explicitly versioned count metric exists.
- Telemetry is fail-closed: corrupt lines, wrong origin, wrong mode,
  symlink, FIFO, hard link, unmarked store, oversized or non-monotonic
  logs are dropped and never repaired or appended to. The observed
  operation is fail-open: observer failure does not change its result or
  exception.

## Bounds and limits

`maxBytes` must be 1024..16 MiB. Each emit revalidates the bounded log
under lock, so cost is O(maxBytes); keep the cap small. Linux/POSIX only.
Deleting/truncating log, state and marker externally resets history by
definition; this is local-trust bookkeeping, not tamper-proof audit.
Expiry vs absent miss is not distinguished by the cache API, so a miss is
recorded as `absent`.

## Tests

Synthetic real invocations only; no real logs in git.

```sh
nim c -r observer_runtime/tests/test_observer_runtime.nim
nim c -d:release -r observer_runtime/tests/test_observer_runtime.nim
```

Coverage includes off/on result and key equality with measured timing,
event counts for init/put/hit/miss/invalid/GC/journal/close, GC bytes
absent, restart and rotation sequence persistence, origin mismatch,
corrupt/wrong-mode/FIFO/symlink refusal without blocking, unmarked and
hard-linked store files (log/state/lock/marker) refused untouched,
symlink ancestor and non-private parent refusal, held-lock deadline with
recovery (external process and same process), get `CacheError`
telemetry, crash-interrupted append recovery, stale/invalid publication
temps, corrupt-state and sequence-ceiling refusal, disabled observer,
invalid bounds, four concurrent processes, and repeated 8-thread
init/close stress producing strictly increasing unique sequences.
