#!/usr/bin/env bash
# Run the BCHIR linker regression with the real compiler shim, in a private
# build copy using the workspace CHIR manifest.
# Usage: CANGJIE_HOME=<sdk> BCHIR_TEST_CORES=<cores> bash tests/gates/bchir_linker_test.sh \
#          <private-source> <target-dir> <evidence-dir> [test-filter]
set -euo pipefail

source_dir=$(realpath "${1:?private source directory required}")
target_dir=$(realpath -m "${2:?target directory required}")
evidence_dir=$(realpath -m "${3:?evidence directory required}")
test_filter=${4:-BCHIRLinkerTest.*}
sdk=${CANGJIE_HOME:?CANGJIE_HOME must name the SDK used to build the compiler}
cores=${BCHIR_TEST_CORES:?BCHIR_TEST_CORES must name the reserved core domain}
mkdir -p "$evidence_dir" "$evidence_dir/tmp"
manifest=$source_dir/packages/chir/cjpm.toml
sha256sum "$manifest" > "$evidence_dir/manifest.before.sha256"
# The shared shim and per-target LLVM flags now live in separate entries.
grep -Fq 'link-option = "runtime_shim/cjselfhost_llvmshim.o"' "$manifest"
grep -Fq '${CANGJIE_HOME}/third_party/llvm/lib/libLLVM-15.so -lstdc++' "$manifest"

export PATH="$sdk/bin:$sdk/tools/bin:$sdk/third_party/llvm/bin:/usr/bin:/bin"
export LD_LIBRARY_PATH="$sdk/runtime/lib/linux_x86_64_cjnative:$sdk/lib/linux_x86_64_cjnative:$sdk/third_party/llvm/lib:$sdk/tools/lib:/usr/lib/x86_64-linux-gnu"
export TMPDIR="$evidence_dir/tmp"
export cjHeapSize=24GB
sha256sum "$sdk/bin/cjc" "$sdk/tools/bin/cjpm" \
    "$sdk/runtime/lib/linux_x86_64_cjnative/libcangjie-runtime.so" \
    "$sdk/runtime/lib/linux_x86_64_cjnative/libboundscheck.so" \
    "$sdk/third_party/llvm/lib/libLLVM-15.so" \
    "$source_dir/runtime_shim/cjselfhost_llvmshim.o" > "$evidence_dir/inputs.sha256"
sha256sum "$source_dir/packages/chir/src/bchir/BCHIRLinker.cj" \
    "$source_dir/packages/chir/src/bchir/BCHIR.cj" \
    "$source_dir/packages/chir/src/bchir/BCHIRLinker_test.cj" > "$evidence_dir/source.sha256"
printf 'cores=%s filter=%s flags=-g -i --member=packages/chir\n' "$cores" "$test_filter" > "$evidence_dir/recipe.txt"
date -Ins > "$evidence_dir/build.before"
uptime > "$evidence_dir/uptime.before"
cd "$source_dir"
set +e
taskset -c "$cores" timeout -k 10 1800 cjpm test -g -i -j "$(nproc)" \
    --member=packages/chir --filter "$test_filter" --target-dir "$target_dir" \
    --no-color > "$evidence_dir/test.log" 2>&1
rc=$?
set -e
printf '%s\n' "$rc" > "$evidence_dir/test.rc"
date -Ins > "$evidence_dir/build.after"
uptime > "$evidence_dir/uptime.after"
test_elf=$target_dir/debug/unittest_bin/chir.bchir@cjcj
if [[ -f "$test_elf" ]]; then
    cp -p "$test_elf" "$evidence_dir/chir-test"
    sha256sum "$evidence_dir/chir-test" > "$evidence_dir/test.sha256"
fi
sha256sum "$manifest" > "$evidence_dir/manifest.after.sha256"
cmp "$evidence_dir/manifest.before.sha256" "$evidence_dir/manifest.after.sha256" || rc=1
printf '%s\n' "$rc" > "$evidence_dir/harness.rc"
exit "$rc"
