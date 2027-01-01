# Exact cache + mini messages (local, deterministic)

Implements the narrowed MVP from the design review: only `det_result`
exact-match caching at `FULL_TREE` scope, plus a local mini-message
journal. No network, no automatic dispatch, no shell, no credentials.
Synthetic fixtures only in tests; never store private reports, ledgers,
quotas, approvals or live external state here.

## Store layout and directory invariant

The `dir` argument is a store root created by this module:

```text
<root>/                 0700, marker .cache-message-store (kind=root)
  .lock                 0600, OS flock for every operation
  .clock-high-water     0600, durable monotonic wall-clock mark
  cache/                0700, marker kind=cache
    det-<sha256>.json   0600 immutable entries, .det-tmp-* temps
  journal/              0700, marker kind=journal
    msg-<sha256>.json   0600 immutable messages, .msg-tmp-* temps
```

Existing directories are never chmodded or adopted. A pre-existing
non-private (for example `0750`), unmarked, wrong-owner or
symlink-ancestor path is refused on put/get/GC/message, with its
permissions and files untouched. Only regular `0600` files owned by the
current user are read inside the store; symlinks are never followed.
Reads open nonblocking and verify the descriptor type before reading, so
FIFO entries or control files cannot indefinitely block store operations.
The tests use child processes with deadlines and verify lock recovery.

## Cache

**Deployment gate:** this module validates the caller-supplied manifest;
it does not collect or independently verify a Git FULL_TREE snapshot.
Do not enable operational replay until the coordinator provides and
tests complete index/worktree snapshots, including distinct staged and
worktree mode/type changes, dependencies, environment and inputs.
Synthetic tests of this module are not proof of that collector.


- Key: canonical length-framed manifest hashed with a vendored FIPS 180-4
  SHA-256 (standard test vectors in the test suite). The manifest must
  carry the full snapshot proof from the authorized coordinator: scope,
  repo, tree, head, base, merge-base plus a merge-base proof explicitly
  binding `merge-base:<mergeBase>:<base>:<head>`, purpose, command,
  environment, complete entries, dependencies, compiler, flags (order
  significant), input hashes, oracle and policy.
- Every tree entry proves staged and worktree sides separately
  (`stagedHash` / `worktreeHash`, explicit `ABSENT` sentinel where a side
  does not exist), so different staged data cannot hide behind an
  unchanged worktree hash. ABSENT, mode, symlink target and submodule
  commit are explicit. Missing or inconsistent proof is a miss on read
  and a refusal on write; dependency closure is never inferred from
  path names. Manifest counts and field sizes are bounded.
- `cachePut(dir, before, after, result, now, ttl)` refuses if the
  before/after snapshots differ, so a tree that changed during execution
  is never cached. Timestamps and TTL are bounded; expiry overflow is
  refused.
- Publication is an immutable blob via temp file + fsync + hard link
  (never overwrites) + parent fsync. An OS `flock` serializes
  put/get/GC/message and is released by the OS if a holder dies; there
  is no stale-lock takeover.
- Clock policy: a durable high-water mark is advanced under the lock on
  every operation. The effective clock is `max(now, high-water)`, so an
  expired entry is never resurrected by rewinding the clock. Backdated
  writes are refused (a byte-identical idempotent re-put is the only
  exception). A hit is marked `replay = true` with creation/expiry
  times, distinguishing replay from fresh execution.
- Bounds: result, entry and manifest bytes; at most 256 cache entries
  and 64 MiB total cache storage.
- `cacheGc` runs under the same lock and removes at most 128 artifacts
  per call, only its own namespace in the marked cache dir:
  expired/corrupt `det-<sha256>.json` entries (a corrupt entry with a
  genuine key remains removable) and `.det-tmp-*` temps. Unrelated
  files, symlinks and journal entries are never deleted.

## Mini messages

- Local JSON journal in the marked `journal/` dir, one immutable
  `msg-<sha256-of-id>.json` file per message. Nothing is dispatched.
- Fields: version, id, thread, reply_to, sender/recipient from an
  explicit allowlist, timestamp/TTL, kind (`question`/`reply`), body
  (max 1024 bytes of valid UTF-8), hash references and scope. Field
  sizes, refs (max 16), allowlist, known refs, entry bytes, messages
  per thread (max 6), journal entries (max 256) and journal total
  bytes (max 4 MiB) are all bounded.
- The allowlist is local-trust bookkeeping inside a private store,
  **not authenticated identity**; there is no network transport.
- Validation: identical duplicate id is idempotent, conflicting
  duplicate is rejected; replies must target an existing unanswered
  question in the same thread/scope with sender/recipient swapped;
  a reply to an expired target is rejected at reply time, including
  after clock rollback (high-water mark); references must be known
  hashes in the message scope; expired replay, far-future timestamps
  and invalid/oversized TTL are rejected; timestamps are monotonic per
  thread; one round is at most 3 question/reply pairs per thread+scope.

## Tests

```sh
nim c -r cache_message/tests/test_cache_message.nim
nim c -r -d:release cache_message/tests/test_cache_message.nim
```

Covers SHA-256 vectors, framing, cold/warm cache, alteration of every
manifest component (including purpose/command/environment, staged-only
and worktree-only hashes), missing proof, before/after mismatch,
corruption, symlink entry, GC preserving unrelated/journal files and
bounded GC, TTL expiry with no resurrection after clock rewind,
backdated-write refusal, invalid TTL/timestamp/overflow, pre-existing
`0750`/unmarked/symlink-ancestor directories refused without chmod,
cache and journal count bounds, 8-process concurrent identical puts,
and message negatives (conflicting id, wrong/missing/double/expired
reply, rollback reply, allowlist, body budget, UTF-8, unknown and
out-of-scope refs, ref/field bounds, expired replay, round limit).
The benchmark reports measured time and bytes only; it does not invent
token savings.

