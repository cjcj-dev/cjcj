#!/usr/bin/env bash
# Run with the candidate compiler and its SDK environment on Linux x86_64.
set -euo pipefail
compiler=${1:?compiler path}
out=${2:?output directory}
src=$(cd "$(dirname "$0")" && pwd)
unset CJCJ_OPAQUE_POINTERS CJCJ_INPROCESS_BACKEND
mkdir -p "$out"
"${CC:-cc}" -fPIC -c "$src/pair.c" -o "$out/pair.o"
for mode in native full; do
    dest="$out/$mode"
    mkdir -p "$dest/temps"
    flags=()
    if [[ $mode == full ]]; then flags+=(--lto=full); fi
    "$compiler" "$src/main.cj" -O2 --verbose --save-temps="$dest/temps" "${flags[@]}" \
        --link-options "$out/pair.o" -o "$dest/main" > "$dest/compile.log" 2>&1
    "${CANGJIE_HOME:?}/third_party/llvm/bin/llvm-dis" "$dest/temps/main.bc" -o "$dest/main.ll"
    grep -Fq 'declare ptr addrspace(1) @llvm.cj.malloc.object(' "$dest/main.ll"
    "$dest/main" > "$dest/run.log"
    grep -Fx 'opaque pointer smoke passed' "$dest/run.log"
done
