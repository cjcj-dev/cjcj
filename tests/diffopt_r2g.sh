#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CJC="${CJC:-$ROOT_DIR/target/release/bin/cjc}"
TMP_DIR="$(mktemp -d /tmp/cjcj-diff-opt-r2g.XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT

test -x "$CJC"

set +e
green="$($CJC --diff-opt "$ROOT_DIR/tests/diffopt_r2g.cj" 2>&1)"
green_status=$?
red="$(CJCJ_DIFF_OPT_SIMULATE=stdout "$CJC" --diff-opt "$ROOT_DIR/tests/diffopt_r2g.cj" 2>&1)"
red_status=$?
set -e

test "$green_status" -eq 0
grep -Fq 'diff-opt: -O0 and -O2 agree' <<<"$green"
test "$red_status" -eq 1
grep -Fq 'diff-opt: -O0 and -O2 differ' <<<"$red"
grep -Fq 'standard output first differs at line 2' <<<"$red"
printf 'DIFF_OPT_R2G PASS: agreement is GREEN and simulated output drift is RED with first-diff diagnostic\n'
