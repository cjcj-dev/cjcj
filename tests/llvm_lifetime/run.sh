#!/usr/bin/env bash
# Usage: run.sh /path/to/llvm/bin /path/to/libcjcj-llvm-passes-plugin.so
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
opt=("$1/opt" -load-pass-plugin="$2")

# Force struct liveness even for the single-field fixture.
"${opt[@]}" -passes=cj-rewrite-statepoint -large-struct-size-threshold=0 -S "$here/live.ll" |
  "$1/FileCheck" "$here/live.ll"
echo "CJGCLiveAnalysis PASS"

# Unknown payloads are diagnostic-only, so check the report itself.
CJ_IR_VERIFIER_REPORT= "${opt[@]}" -passes=cj-ir-verifier -cj-ir-verifier-mode=report \
  -disable-output "$here/spill.ll" 2>&1 | "$1/FileCheck" "$here/spill.ll"
echo "CJIRVerifier PASS"
