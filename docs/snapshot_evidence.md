# Optional Floppy snapshot evidence adapter (Linux)

This is an additive, provider-neutral path:
**authorized public/synthetic text snapshot → pinned Floppy cache → exact
reader evidence → bridge caller/local evidence reference**.

It is intentionally separate from `cache_message` FULL_TREE result
replay. No Git tree proof is fabricated, no model prompts/responses or
approvals are cached, no provider calls are made, and no automatic
dispatch or external message transport is enabled.

## Setup for a manager or local agent

1. Use the reviewed public [Floppy snapshot cache](https://github.com/kbelludoo/FloppyURL-Nim/blob/79e19ffa888bd6a462af785d070a35e6d559181f/docs/SNAPSHOT_CACHE.md)
   (introduced by Floppy PR #14). Compile with Nim 2.4.4, the audited
   reader executable and its independently established SHA-256, a new
   marked private store, and the exact public HTTPS origin you authorize.
   No existing FULL_TREE store should be reused.
2. Verify the freshly built cache executable against the reviewed build
   manifest. Keep the binary and its parent directories controlled by
   root or the intended user, not by an untrusted repository/workspace.
3. Build the optional bridge CLI, pinning the cache executable itself:

```sh
CACHE=/absolute/path/to/audited/floppy-snapshot-cache
CACHE_SHA256='64-lowercase-hex-from-your-reviewed-build-manifest'
sha256sum "$CACHE"  # compare, do not silently adopt changes
mkdir -p build
nim c -d:release -o:build/snapshot-evidence \
  -d:CacheExecutable="$CACHE" -d:CacheExecutableSha256="$CACHE_SHA256" \
  cache_message/snapshot_evidence.nim
```

Pass the exact five-field snapshot JSON to stdin, never an LLM prompt:

```sh
build/snapshot-evidence --synthetic-snapshot < /path/to/synthetic-snapshot.json
build/snapshot-evidence --public-snapshot < /path/to/approved-public-snapshot.json
```

Only authorized `text/plain`, `view=answer` snapshots are in scope.
The fields are `url`, `body`, `content_type`, `view`, `query`;
all must be strings. For synthetic data use `https://public.example/`.
For public data the URL must belong to the cache's configured exact
origin. The supplied body is never fetched and the URL is not a proof
of publication; independently validate provenance before sending it.
The wrapper rejects several credential-like patterns, but no pattern
detector is a guarantee. Never pass secrets, private source, private
messages, model prompts/responses, provider account information or
approval tokens. Use an outer process deadline and isolated service
owner.

The bridge emits unchanged `floppy.answer.v1` JSON on stdout and one
separate stderr line:
`bridge_cache_status=hit|miss|bypass reader_executions=0|1`.
A miss or bypass entails an actual reader invocation; a hit is replay,
not fresh analysis. Nonzero exit is a generic rejection. The bridge
validates reader schema, exact source and extracted text hashes and
length, and evidence byte offsets before returning. No credentials are
inherited by the audited subprocess.

For Nim callers, import `cache_message/snapshot_evidence` and call
`readSnapshotEvidence(SnapshotCacheConfig(executable: auditedPath,
sha256: auditedSha), rawSnapshot, publicSnapshot)` (or
`syntheticSnapshot`). The returned `SnapshotEvidence` contains
`rawAnswer`, parsed `answer`, `cacheStatus`, and
`readerExecutions`. The executable path and hash are trusted local
manager configuration, never values from an incoming request.

A caller can use the verified evidence instead of sending a full public
source to an authorized model, or reference its exact SHA in a local
mini-message (with the same scope and known-hash allowlist). The journal
does not transfer content or authenticate agents. Keep the validated
result available in the caller's private workflow; a hash reference by
itself is not content delivery. Any external model or agent dispatch
still needs its own permitted provider path and quota decision.

## Offline, actual-reader verification

Use local, independently audited Floppy source and executable. The runner
pins the source introduced by PR #14/merge `79e19ffa888bd6a462af785d070a35e6d559181f`
and copies only the two required Floppy Nim sources into its temp directory.
No source checkout or production cache is modified, no network:

```sh
NIM=nim FLOPPY_SOURCE_DIR=/path/to/reviewed/FloppyURL-Nim \
  FLOPPY_READER=/absolute/path/to/audited/floppy-reader \
  FLOPPY_READER_SHA256="$READER_SHA_FROM_REVIEWED_BUILD" \
  bash tests/run_snapshot_evidence.sh
```

For a deliberately reviewed newer Floppy source, override the expected
`FLOPPY_CACHE_SOURCE_SHA256` and `FLOPPY_SHA_SOURCE_SHA256`; never
automatically accept changed sources. The default provider offline suite
remains unchanged. This separate test builds a fresh cache, checks
direct vs cold vs warm bytes with a synthetic body and exact public source
excerpt, verifies wrong-pin/scope/private-host refusal, and journals a
local evidence reference without a FULL_TREE cache write. It also tests
the CLI entry point.

Verified on Nim 2.4.4 Linux with an actual audited Floppy `--read` binary:
12 integration assertions plus direct/cold/warm CLI comparison. A
synthetic 81,639-byte source produced a 1,000-byte verified reader result.
Two cold synthetic/public requests executed the reader twice, and the
two warm requests executed it zero times (independent direct validation
runs excluded). Byte reduction is not billed token savings, and cache
pin/provenance verification can slow tiny snapshots. This is local
evidence delivery and invocation accounting, not proof of a provider
quota reduction or an autonomous multi-agent dispatcher.
