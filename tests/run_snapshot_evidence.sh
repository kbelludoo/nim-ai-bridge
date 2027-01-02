#!/usr/bin/env bash
# Optional offline bridge -> snapshot cache -> real reviewed reader integration.
# This never fetches a website or calls an AI provider.
set -eo pipefail
cd "$(dirname "$(dirname "$0")")"
if [[ -z "$NIM" ]]; then NIM=nim; fi
[[ -n "$FLOPPY_SOURCE_DIR" && -n "$FLOPPY_READER" && -n "$FLOPPY_READER_SHA256" ]] ||
  { echo "Set FLOPPY_SOURCE_DIR, FLOPPY_READER and FLOPPY_READER_SHA256 to audited local artifacts" >&2; exit 2; }
# Public snapshot-cache source introduced by Floppy PR #14, merged at
# 79e19ffa888bd6a462af785d070a35e6d559181f. Review and explicitly override
# both expected hashes for any intentional future source revision.
if [[ -z "$FLOPPY_CACHE_SOURCE_SHA256" ]]; then
  FLOPPY_CACHE_SOURCE_SHA256=005048153455427d8435f97cf18c5268bf5531f2350dfe6c1731a84ae8b1b8ca
fi
if [[ -z "$FLOPPY_SHA_SOURCE_SHA256" ]]; then
  FLOPPY_SHA_SOURCE_SHA256=ab2d3d9f5091c8c806483860b2ca6e0c1190db2f7746d7bc7b180cbe417ecd32
fi
set -u
FLOPPY_READER="$(realpath -- "$FLOPPY_READER")"
verify() {
  local file="$1" expected="$2" actual
  [[ "$expected" =~ ^[0-9a-f]{64}$ && -f "$file" ]]
  actual="$(sha256sum -- "$file" | cut -d' ' -f1)"
  [[ "$actual" == "$expected" ]] || { echo "audited artifact digest mismatch" >&2; exit 2; }
}
verify "$FLOPPY_READER" "$FLOPPY_READER_SHA256"
verify "$FLOPPY_SOURCE_DIR/src/snapshot_cache.nim" "$FLOPPY_CACHE_SOURCE_SHA256"
verify "$FLOPPY_SOURCE_DIR/src/sha256.nim" "$FLOPPY_SHA_SOURCE_SHA256"
umask 077
ROOT="$(mktemp -d)"
trap 'rm -rf -- "$ROOT"' EXIT
mkdir -m 700 "$ROOT/store" "$ROOT/floppy" "$ROOT/bridge"
mkdir -p "$ROOT/bridge/cache_message/tests"
printf 'floppy.snapshot-answer-cache.v1\n' > "$ROOT/store/.floppy-snapshot-cache-v1"
cp "$FLOPPY_SOURCE_DIR/src/"{snapshot_cache,sha256}.nim "$ROOT/floppy/"
cp cache_message/{cache_message,snapshot_evidence}.nim "$ROOT/bridge/cache_message/"
cp cache_message/tests/test_snapshot_evidence.nim "$ROOT/bridge/cache_message/tests/"
cd "$ROOT"
"$NIM" c -d:release --hints:off --nimcache:"$ROOT/nimcache-floppy" \
  -o:"$ROOT/snapshot-cache" -d:ReaderPath="$FLOPPY_READER" \
  -d:ReaderSha256="$FLOPPY_READER_SHA256" -d:CacheDir="$ROOT/store" \
  -d:PublicOrigin=https://github.com "$ROOT/floppy/snapshot_cache.nim"
PIN="$(sha256sum "$ROOT/snapshot-cache" | cut -d' ' -f1)"
"$NIM" c -d:release --hints:off --nimcache:"$ROOT/nimcache-bridge-test" \
  -o:"$ROOT/test-evidence" "$ROOT/bridge/cache_message/tests/test_snapshot_evidence.nim"
timeout 45 "$ROOT/test-evidence" "$ROOT/snapshot-cache" "$PIN" "$FLOPPY_READER"
"$NIM" c -d:release --hints:off --nimcache:"$ROOT/nimcache-bridge-cli" \
  -o:"$ROOT/snapshot-evidence" -d:CacheExecutable="$ROOT/snapshot-cache" \
  -d:CacheExecutableSha256="$PIN" "$ROOT/bridge/cache_message/snapshot_evidence.nim"
printf '%s' '{"url":"https://public.example/bridge-cli","body":"Public synthetic CLI evidence: amber fruit.","content_type":"text/plain","view":"answer","query":"amber fruit"}' > "$ROOT/request.json"
timeout 10 "$ROOT/snapshot-evidence" --synthetic-snapshot < "$ROOT/request.json" > "$ROOT/cold.json" 2> "$ROOT/cold.status"
timeout 10 "$ROOT/snapshot-evidence" --synthetic-snapshot < "$ROOT/request.json" > "$ROOT/warm.json" 2> "$ROOT/warm.status"
timeout 10 "$FLOPPY_READER" --read < "$ROOT/request.json" > "$ROOT/direct.json"
cmp "$ROOT/cold.json" "$ROOT/warm.json"
cmp "$ROOT/cold.json" "$ROOT/direct.json"
grep -Fx 'bridge_cache_status=miss reader_executions=1' "$ROOT/cold.status"
grep -Fx 'bridge_cache_status=hit reader_executions=0' "$ROOT/warm.status"
echo "PASS bridge CLI direct/cold/warm exact bytes"

