# Observer runtime integration (#13)

Real lifecycle wiring for the schema-v1 mini-IA observer. This is not
training, production telemetry, dispatch, or a collector.

## What it does

- `initObserver(path, maxBytes, origin, enabled, epoch)` opens/creates a
  private bounded JSONL log (`0600`, no symlink/FIFO/non-regular adoption,
  wrong mode or owner refused) plus `.lock` and `.state` sidecars, also
  `0600`, and emits `ekInit`. `closeObserver` emits one `ekClose` and is
  idempotent.
- Wrappers instrument actual operations: `observedCachePut`,
  `observedCacheGet` (hit/miss/invalid), `observedCacheGc`, and
  `observedAppendMessage` (created/duplicate/refused). Results and
  `CacheError` propagation are unchanged.
- Event IDs are generated internally from `/dev/urandom` (32 lowercase
  hex), never from content, paths, messages, hashes, or caller input.
- Sequence is durable: `.state` records origin and last reserved sequence,
  is updated and fsynced under an OS file lock before appending, so a
  crash can leave a gap but never reuses a sequence. Rotation keeps the
  newest complete lines within `maxBytes`; sequence survives rotation and
  restart through the sidecar.
- Origin is partitioned by the state sidecar and every retained line:
  synthetic/replay/measured records cannot mix in one log.
- Only fixed schema-v1 fields are emitted. No result, body, path, scope,
  prompt, URL, credential, or arbitrary payload is logged. `reward` stays
  null; there are no audited labels and no training here.
- Telemetry is fail-closed: corrupt lines, wrong origin, wrong mode,
  symlink, FIFO, oversized or non-monotonic logs are dropped and never
  repaired or appended to. The observed operation is fail-open: observer
  failure does not change its result or exception.

## Bounds and limits

`maxBytes` must be 1024..16 MiB. Each emit revalidates the bounded log
under lock, so cost is O(maxBytes); keep the cap small. Linux/POSIX only.
Deleting/truncating both log and state externally resets history by
definition; this is local-trust bookkeeping, not tamper-proof audit.
Expiry vs absent miss is not distinguished by the cache API, so a miss is
recorded as `absent`. GC records the removed count in `bytes`.

## Tests

Synthetic real invocations only; no real logs in git.

```sh
nim c -r observer_runtime/tests/test_observer_runtime.nim
nim c -d:release -r observer_runtime/tests/test_observer_runtime.nim
```

Coverage includes off/on result and key equality with measured timing,
event counts for init/put/hit/miss/invalid/GC/journal/close, restart and
rotation sequence persistence, origin mismatch, corrupt/wrong-mode/FIFO/
symlink refusal without blocking, disabled observer, invalid bounds, and
four concurrent processes producing unique sequences.
