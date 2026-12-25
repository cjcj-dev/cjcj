#!/usr/bin/env bash
# Usage: python3 tests/run.py lto_postlink_summary SDK OUT
# The Cangjie post-link pipelines must select LTO builders from the active
# partition's non-null summary index (including split/hybrid links under either
# pipeline name) while preserving the empty-summary `opt` fallback.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
llvm=$(cd "$1/third_party/llvm" && pwd)
plugin="$llvm/lib/libcjcj-llvm-passes-plugin.so"
export LD_LIBRARY_PATH="$llvm/lib:${LD_LIBRARY_PATH:-}"
mkdir -p "$2"
cd "$2"
rm -f -- *.bc *.opt.bc

# Mirror LLDSetLTOOptimizationLevelOptions in packages/driver/src/ToolOptions.cj.
lto_opt_flag() {
    case "$1" in
        O0) echo "--lto-O0" ;;
        O1) echo "--lto-O1" ;;
        O2|Os|Oz) echo "--lto-O2" ;;
        O3) echo "--lto-O3" ;;
        *) echo "unknown level: $1" >&2; return 1 ;;
    esac
}

link() { # level output pipeline input...
    local level=$1 out=$2 passes=$3 lto_flag
    shift 3
    lto_flag=$(lto_opt_flag "$level")
    rm -f -- *.opt.bc "$out" "$out".*
    # The pipelines add runtime calls; only the optimized IR matters here.
    "$llvm/bin/ld.lld" "$@" -o "$out" --save-temps --unresolved-symbols=ignore-all \
        "$lto_flag" --lto-whole-program-visibility --lto-newpm-passes="$passes" \
        --load-pass-plugin="$plugin"
}

check() { # optimized-module source [prefix]
    local prefix=${3:-CHECK}
    "$llvm/bin/llvm-dis" "$1" -o - | "$llvm/bin/FileCheck" --check-prefix="$prefix" "$here/$2"
}

check_empty_summary() { # level pipeline prefix
    "$llvm/bin/opt" --load-pass-plugin="$plugin" -passes="$2<$1>" \
        -debug-pass-manager -disable-output "$here/lib.ll" 2>&1 |
        "$llvm/bin/FileCheck" --check-prefix="$3" "$here/lib.ll"
}

for source in lib thin; do
    "$llvm/bin/opt" -module-summary "$here/$source.ll" -o "$source.bc"
done
for source in lib full; do
    "$llvm/bin/opt" -thinlto-bc -thinlto-split-lto-unit "$here/$source.ll" -o "$source.split.bc"
done

failed=0
for level in O0 O1 O2 O3 Os Oz; do
    link "$level" "thin-$level" "cangjie-thinlto-postlink<$level>" thin.bc lib.bc
    check thin.bc.4.opt.bc thin.ll CHECK ||
        { echo "FAIL: ThinLTO import summary at $level"; failed=1; }

    for kind in cangjie-lto-postlink cangjie-thinlto-postlink; do
        tag="${kind#cangjie-}-$level"
        link "$level" "hybrid-$tag" "$kind<$level>" full.split.bc lib.split.bc
        check "hybrid-$tag.0.4.opt.bc" full.ll EXPORT ||
            { echo "FAIL: hybrid LTO export summary ($kind<$level>)"; failed=1; }
        check full.split.bc.4.opt.bc full.ll IMPORT ||
            { echo "FAIL: hybrid ThinLTO consumer import summary ($kind<$level>)"; failed=1; }
    done

    case "$level" in
        O0|O1) tier="O01" ;;
        *) tier="O23" ;;
    esac
    check_empty_summary "$level" cangjie-lto-postlink "EMPTY-FULL-$tier" ||
        { echo "FAIL: empty-summary opt fallback (cangjie-lto-postlink<$level>)"; failed=1; }
    check_empty_summary "$level" cangjie-thinlto-postlink "EMPTY-THIN-$tier" ||
        { echo "FAIL: empty-summary opt fallback (cangjie-thinlto-postlink<$level>)"; failed=1; }
done

[[ $failed == 0 ]] && echo "PASS: 6 levels, ThinLTO, hybrid regular+thin under both pipelines, and empty-summary opt fallback"
exit "$failed"
