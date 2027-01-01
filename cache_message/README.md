# Exact cache + mini messages (local, deterministic)

Implements the narrowed MVP from the design review: only `det_result`
exact-match caching at `FULL_TREE` scope, plus a local mini-message
journal. No network, no automatic dispatch, no shell, no credentials.
Synthetic fixtures only in tests; never store private reports, ledgers,
quotas, approvals or live external state here.

## Cache

- Key: canonical length-framed manifest hashed with a vendored FIPS 180-4
  SHA-256 (standard test vectors in the test suite). The manifest must
  carry the full snapshot proof from the authorized coordinator: scope,
  repo, tree, head, base, merge-base, complete entries (staged, unstaged,
  untracked, ABSENT, mode, symlink target, submodule commit),
  dependencies, compiler, flags (order significant), input hashes,
  oracle and policy. Missing proof is a miss on read and a refusal on
  write; dependency closure is never inferred from path names.
- `cachePut(dir, before, after, result, now, ttl)` refuses if the
  before/after snapshots differ, so a tree that changed during execution
  is never cached.
- Storage: private directory forced to `0700`, symlinks rejected, entry
  size bounded, publication is an immutable blob via temp file + fsync +
  hard link (never overwrites) + parent fsync. An OS `flock` serializes
  put/get/GC and is released by the OS if a holder dies; there is no
  stale-lock takeover.
- `cacheGet` fails closed: corruption, symlink, oversize, TTL expiry or
  a backwards clock are all misses. A hit is marked `replay = true` with
  its creation/expiry times, distinguishing replay from fresh execution.
- `cacheGc` removes expired/corrupt entries and leftover temp files
  under the same lock.

## Mini messages

- Local JSON journal, one immutable file per message id, same private
  directory and locking rules. Nothing is dispatched automatically.
- Fields: version, id, thread, reply_to, sender/recipient from an
  explicit allowlist, timestamp/TTL, kind (`question`/`reply`), body
  (max 1024 bytes of valid UTF-8), hash references and scope.
- The allowlist is local-trust bookkeeping inside a private directory,
  **not authenticated identity**; there is no network transport.
- Validation: identical duplicate id is idempotent, conflicting
  duplicate is rejected; replies must target an existing unanswered
  question in the same thread/scope with sender/recipient swapped;
  references must be known hashes in the message scope; expired replay
  and far-future timestamps are rejected; timestamps are monotonic per
  thread; one round is at most 3 question/reply pairs per thread+scope.

## Tests

```sh
nim c -r cache_message/tests/test_cache_message.nim
nim c -r -d:release cache_message/tests/test_cache_message.nim
```

Covers SHA-256 vectors, framing, cold/warm cache, alteration of every
manifest component, missing proof, before/after mismatch, TTL and
backwards clock, corruption, symlink, interrupted temp + GC, oversize,
8-process concurrent identical puts, and message negatives (conflicting
id, wrong/missing/double reply, allowlist, body budget, UTF-8, unknown
and out-of-scope refs, expired replay, round limit). The benchmark
reports measured time and bytes only; it does not invent token savings.
