#!/usr/bin/env bash
# Reproducible, offline verification. No provider credentials or model calls.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
NIM="${NIM:-nim}"
# Optional audited Floppy binary; default tests never invoke a browser.
FLOPPY_BIN="${FLOPPY_BIN:-}"
if [[ -n "$FLOPPY_BIN" ]]; then
  FLOPPY_BIN="$(realpath -- "$FLOPPY_BIN")"
  [[ -f "$FLOPPY_BIN" && -x "$FLOPPY_BIN" ]] || { echo "FLOPPY_BIN is not executable" >&2; exit 2; }
fi
ROOT="$(mktemp -d)"
trap 'rm -rf -- "$ROOT"' EXIT
mkdir -p "$ROOT/bridge"/{src,tests,build}
cp src/{kiro_nim,openhands_nim,kilo_nim,kilo_device}.nim "$ROOT/bridge/src/"
cp tests/{test_cli.py,test_readonly.nim,test_kilo.nim,test_device.nim} "$ROOT/bridge/tests/"
cp -r quota "$ROOT/bridge/quota"
mkdir -p "$ROOT/bridge"/{cache_message,observer_design,observer_runtime}/tests
# Exact source/test files only. Do not copy local logs/caches/credentials.
cp cache_message/{cache_message,fulltree_snapshot}.nim "$ROOT/bridge/cache_message/"
cp cache_message/tests/{test_cache_message,test_fulltree_snapshot,test_floppy_message_pilot}.nim "$ROOT/bridge/cache_message/tests/"
cp observer_design/observer.nim "$ROOT/bridge/observer_design/"
cp observer_design/tests/test_observer.nim "$ROOT/bridge/observer_design/tests/"
cp observer_runtime/observer_runtime.nim "$ROOT/bridge/observer_runtime/"
cp observer_runtime/tests/test_observer_runtime.nim "$ROOT/bridge/observer_runtime/tests/"
cd "$ROOT/bridge"
for mode in debug release; do
  flags=()
  if [[ "$mode" == release ]]; then flags+=(-d:release); fi
  echo "=== $mode ==="
  "$NIM" c -r "${flags[@]}" --hints:off --nimcache:"$ROOT/cache-router-$mode" -o:"$ROOT/router-tests" quota/tests/test_router.nim
  "$NIM" c "${flags[@]}" --hints:off --nimcache:"$ROOT/cache-kiro-$mode" -o:build/kiro-nim src/kiro_nim.nim
  python3 tests/test_cli.py
  "$NIM" c -r "${flags[@]}" -d:ssl --hints:off --nimcache:"$ROOT/cache-oh-$mode" -o:"$ROOT/oh-tests" tests/test_readonly.nim
  "$NIM" c -r "${flags[@]}" -d:ssl --hints:off --nimcache:"$ROOT/cache-kilo-$mode" -o:"$ROOT/kilo-tests" tests/test_kilo.nim
  "$NIM" c -r "${flags[@]}" -d:ssl --hints:off --nimcache:"$ROOT/cache-device-$mode" -o:"$ROOT/device-tests" tests/test_device.nim
  for test in cache_message/tests/test_cache_message.nim cache_message/tests/test_fulltree_snapshot.nim observer_design/tests/test_observer.nim observer_runtime/tests/test_observer_runtime.nim; do
    name="$(basename "$test" .nim)"
    "$NIM" c -r "${flags[@]}" --hints:off --nimcache:"$ROOT/cache-$name-$mode" -o:"$ROOT/$name-$mode" "$test"
  done
  if [[ -n "$FLOPPY_BIN" ]]; then
    "$NIM" c "${flags[@]}" --hints:off --nimcache:"$ROOT/cache-floppy-pilot-$mode" -o:"$ROOT/floppy-pilot-$mode" cache_message/tests/test_floppy_message_pilot.nim
    timeout 45 "$ROOT/floppy-pilot-$mode" "$FLOPPY_BIN"
  else
    echo "Optional offline Floppy integration skipped (set FLOPPY_BIN to audited executable)."
  fi
done
echo "All requested offline suites passed."

