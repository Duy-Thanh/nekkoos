#!/bin/bash
# Chạy các test trên máy chủ (không cần QEMU): lõi thuần mm_frame/hv_* dựng bằng FPC thường.
set -e
cd "$(dirname "$0")/../.."
OUT=$(mktemp -d); trap 'rm -rf "$OUT"' EXIT
FAIL=0
for t in test/host/*_test.pas test/host/*_prop.pas; do
  n=$(basename "$t" .pas)
  fpc -Mobjfpc -Sc -O1 -Fusrc/hv -Fusrc/kernel/pas -Futest/host -FE"$OUT" -FU"$OUT" "$t" >"$OUT/$n.build" 2>&1 || { echo "BUILD FAIL: $n"; tail -5 "$OUT/$n.build"; FAIL=1; continue; }
  if "$OUT/$n" >"$OUT/$n.out" 2>&1; then echo "PASS: $n ($(tail -1 "$OUT/$n.out"))"; else echo "FAIL: $n"; head -20 "$OUT/$n.out"; FAIL=1; fi
done
exit $FAIL
