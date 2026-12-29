#!/usr/bin/env bash
# Linux x86-64. Run against the SDK on PATH, optionally overriding its plugin.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
ir="$here/../../llvm_passes/testcases"
llvm="$CANGJIE_HOME/third_party/llvm"
plugin=${CJCJ_LLVM_PLUGIN:-$llvm/lib/libcjcj-llvm-passes-plugin.so}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
printf 'stale\nshrinking\nalias\n0\n1\n' >expected
failed=0
for level in 0 2; do
    "${CJC:-cjc}" -O"$level" "$here/main.cj" -o program
    ./program >"out$level"
    diff -u expected "out$level" || failed=1
    # Feed the exact IR patterns to the passes before native code generation.
    # These small functions need no managed runtime once the passes have run.
    for pass in cj-partial-escape-analysis cj-runtime-lowering; do
        for case in range-soundness heap-zero-escape; do
            pipeline=verify
            if [[ $level == 2 ]]; then
                pipeline=$pass,verify
                if [[ $case == range-soundness ]]; then
                    pipeline=loop-simplify,cj-simple-range-analysis,verify
                fi
            fi
            "$llvm/bin/opt" -load-pass-plugin="$plugin" -passes="$pipeline" -S "$ir/cj-$case.ll" |
                sed -e 's/ gc "cangjie"//g' -e 's/@CJ_MCC_NewObject/@test_new_object/g' |
                "$llvm/bin/llc" -O"$level" -filetype=obj -o "$case.o"
        done
        cc -O"$level" -no-pie "$here/native.c" ./*.o -o native
        for scenario in alias heap store; do
            if ! ./native "$scenario"; then
                echo "FAIL -O$level $pass $scenario" >&2
                failed=1
            fi
        done
    done
done
diff -u out0 out2
exit "$failed"
