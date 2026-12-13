#!/usr/bin/env bash
# Usage: bash tests/chir_guarded_calls/run.sh SDK OUT
set -euo pipefail
sdk=$1
out=$2
fixture=$(dirname "$0")/main.cj
mkdir -p "$out"
export CANGJIE_HOME="$sdk"
export LD_LIBRARY_PATH="$sdk/runtime/lib/linux_x86_64_cjnative:$sdk/third_party/llvm/lib:${LD_LIBRARY_PATH:-}"
for level in O0 O2; do
    CJCJ_CHIR_ARENA_VERIFY=1 "$sdk/bin/cjc" "$fixture" "-$level" -o "$out/guarded-$level"
    "$out/guarded-$level"
    echo "PASS guarded calls -$level"
done
