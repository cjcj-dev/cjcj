#!/usr/bin/env bash
# Observe the actual macro package calling the native runtime entry point.
set -euo pipefail
out=$(realpath -m "${1:?output directory}")
mkdir -p "$out"
cd "$(dirname "$0")"
shim=$(realpath ../../../../runtime_shim)
export CJCJ_LLVM_SHIM_O="${CJCJ_LLVM_SHIM_O:-$shim/cjselfhost_llvmshim.o}"
export CJCJ_RUNTIME_CONFIG_O="${CJCJ_RUNTIME_CONFIG_O:-$shim/cjc_runtime_config.o}"
cc -shared -fPIC -o "$out/probe.so" probe.c
export CJCJ337_LIB="$out/probe.so" CJCJ337_OUT="$out/stack.log"
: > "$CJCJ337_OUT"
cjpm run --target-dir "$out/target"
