#!/usr/bin/env bash
# Usage: python3 tests/run.py sret_dse SDK OUT
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
CANGJIE_HOME=$(cd "$1" && pwd)
export CANGJIE_HOME
llvm=$CANGJIE_HOME/third_party/llvm
export LD_LIBRARY_PATH="$CANGJIE_HOME/runtime/lib/linux_x86_64_cjnative:$CANGJIE_HOME/tools/lib:$llvm/lib:${LD_LIBRARY_PATH:-}"
cjc=$CANGJIE_HOME/bin/cjc
mkdir -p "$2"/{lib,use}
cd "$2"

# Separate compilation keeps the generic implementation out of the consumer.
"$cjc" "$here/lib.cj" --dy-std -O2 --save-temps lib --output-type=staticlib -o libdep.a
"$cjc" "$here/use.cj" --dy-std -O2 --save-temps use --import-path . -L . -ldep -o run

failed=0
actual=$(./run)
echo "Option<Int64>.read(42) returned $actual (expected 42)"
[[ $actual == 42 ]] || failed=1
check_ir() {
    "$llvm/bin/llvm-dis" "$1" -o - | "$llvm/bin/FileCheck" "$here/$2.cj" --check-prefix="$3" \
        --implicit-check-not='sret(i8)' --implicit-check-not='dereferenceable(1)' || failed=1
}
check_ir lib/dep.bc lib LIB
check_ir use/use.bc use USE
check_ir lib/dep.opt.bc lib OPT
"$llvm/bin/opt" -load-pass-plugin="$llvm/lib/libcjcj-llvm-passes-plugin.so" \
    -passes=cj-ir-verifier -disable-output use/use.bc
exit "$failed"
