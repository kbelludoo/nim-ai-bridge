#!/usr/bin/env bash
# Reproducible, offline verification. No provider credentials or model calls.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
NIM="${NIM:-nim}"
ROOT="$(mktemp -d)"
trap 'rm -rf -- "$ROOT"' EXIT
mkdir -p "$ROOT/bridge"/{src,tests,build}
cp src/{kiro_nim,openhands_nim,kilo_nim,kilo_device}.nim "$ROOT/bridge/src/"
cp tests/{test_cli.py,test_readonly.nim,test_kilo.nim,test_device.nim} "$ROOT/bridge/tests/"
cp -r quota "$ROOT/bridge/quota"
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
done
echo "All offline suites passed."
