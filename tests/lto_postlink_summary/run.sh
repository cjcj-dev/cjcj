#!/usr/bin/env bash
# Usage: python3 tests/run.py lto_postlink_summary SDK OUT
# The Cangjie post-link pipelines must use the summary index from the LTO backend.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
llvm=$(cd "$1/third_party/llvm" && pwd)
export LD_LIBRARY_PATH="$llvm/lib:${LD_LIBRARY_PATH:-}"
mkdir -p "$2"
cd "$2"
rm -f -- *.bc

link() { # output pipeline input...
    local out=$1 passes=$2
    shift 2
    # The pipelines add runtime calls; only the optimized IR matters here.
    "$llvm/bin/ld.lld" "$@" -o "$out" --save-temps --unresolved-symbols=ignore-all \
        --lto-whole-program-visibility --lto-newpm-passes="$passes" \
        --load-pass-plugin="$llvm/lib/libcjcj-llvm-passes-plugin.so"
}
check() { # optimized-module source
    "$llvm/bin/llvm-dis" "$1" -o - | "$llvm/bin/FileCheck" "$here/$2"
}

for source in lib thin; do
    "$llvm/bin/opt" -module-summary "$here/$source.ll" -o "$source.bc"
done
for source in lib full; do
    "$llvm/bin/opt" -thinlto-bc -thinlto-split-lto-unit "$here/$source.ll" -o "$source.split.bc"
done

failed=0
for level in O0 O1 O2 O3 Os Oz; do
    link "thin-$level" "cangjie-thinlto-postlink<$level>" thin.bc lib.bc
    check thin.bc.4.opt.bc thin.ll || { echo "FAIL: ThinLTO import summary at $level"; failed=1; }
    link "full-$level" "cangjie-lto-postlink<$level>" full.split.bc lib.split.bc
    check "full-$level.0.4.opt.bc" full.ll || { echo "FAIL: LTO export summary at $level"; failed=1; }
done
[[ $failed == 0 ]] && echo "PASS: 6 levels, ThinLTO import and LTO export summaries"
exit "$failed"
