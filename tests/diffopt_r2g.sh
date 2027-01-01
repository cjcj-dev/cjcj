#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CJC="${CJC:-$ROOT_DIR/target/release/bin/cjc}"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

test -x "$CJC"

set +e
green="$("$CJC" --diff-opt "$ROOT_DIR/tests/diffopt_r2g.cj" 2>&1)"
green_status=$?
red="$("$CJC" --diff-opt "$ROOT_DIR/tests/diffopt_r2g.cj" -- "$TMP_DIR/marker" 2>&1)"
red_status=$?
set -e

test "$green_status" -eq 0
grep -Fq 'diff-opt: -O0 and -O2 agree' <<<"$green"
test "$red_status" -eq 1
grep -Fq 'diff-opt: -O0 and -O2 differ' <<<"$red"
grep -Fq 'standard output first differs at line 2' <<<"$red"
grep -Fq -- '-O0: first run' <<<"$red"
grep -Fq -- '-O2: second run' <<<"$red"
printf 'diff-opt: agreement and first differing output line verified\n'
