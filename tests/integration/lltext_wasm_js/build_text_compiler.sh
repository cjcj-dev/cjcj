#!/bin/bash
# Build a host cjc whose CodeGen emits textual IR through packages/lltext.
#
# LLVMTextShim.cj is selected when os is "JS". This copies the checkout to a
# scratch tree, selects it for Linux instead, and links the usual cjc
# executable, so the backend can be exercised without a JS-hosted compiler.
#
# usage: build_text_compiler.sh <host-sdk> <scratch-dir>
# The checkout's runtime_shim objects must already be built (build_shim.mjs).
set -euo pipefail
sdk=$(realpath "$1"); out=$(realpath -m "$2")
root=$(cd "$(dirname "$0")/../../.." && pwd)
mkdir -p "$out/src" "$out/home"
cp -a "$root/packages" "$root/runtime_shim" "$root/cjpm.toml" "$root/cjpm.lock" "$out/src/"
cd "$out/src"
sed -i 's/@When\[os == "JS"\]/@When[os == "Linux"]/; s/@When\[os != "JS"\]/@When[os != "Linux"]/' packages/codegen/src/*.cj
find packages -name '*_test.cj' -delete
sed -i 's/^  override-compile-option = ""/  override-compile-option = "-O0 -Woff all"/' packages/*/cjpm.toml
sed -i '/"packages\/compiler_unittest",/d' cjpm.toml
export CANGJIE_HOME=$sdk HOME=$out/home LLVM_VERSION=${LLVM_VERSION:-23.1}
export PATH=$sdk/bin:$sdk/tools/bin:$PATH
export LD_LIBRARY_PATH=$sdk/runtime/lib/linux_$(uname -m)_cjnative:$sdk/third_party/llvm/lib:$sdk/tools/lib
cjpm build -j "${JOBS:-4}"
echo "$out/src/target/release/bin/cjc"
