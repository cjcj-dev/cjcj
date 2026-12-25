#!/usr/bin/env bash
# Build browser-ready llvm-wasm-backend.{wasm,mjs} (LLVM 23 WebAssembly target +
# libcjcj-llvm-passes + lld wasm-ld) via Emscripten (emcmake / em++ / ninja).
#
# Usage:
#   sdk/browser-wasm/llvm-backend/build_llvm_wasm_backend.sh [options]
#     --llvm-src <dir>       LLVM 23 + lld monorepo root (default: /root/cj_build/wt_008_int_llvm)
#     --llvm-tblgen <path>   Host llvm-tblgen binary (auto-detected if omitted)
#     --build-dir <dir>      Build root (default: /root/cj_build/build_browser_llvm_wasm)
#     --dist-dir <dir>       Published artifact dir (default: <build-dir>/dist)
#     --emsdk <dir>          Emscripten SDK root (default: /root/emsdk)
#     --jobs <n>             Parallel ninja jobs (default: nproc)
#     --skip-llvm            Skip step 1 (reuse existing <build-dir>/llvm static libs)
#     --clean-obj            Remove intermediate .o files after publishing dist/
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"

LLVM_SRC="/root/cj_build/wt_008_int_llvm"
LLVM_TBLGEN=""
BUILD_DIR="/root/cj_build/build_browser_llvm_wasm"
DIST_DIR=""
EMSDK_DIR="/root/emsdk"
JOBS="$(nproc)"
SKIP_LLVM=0
CLEAN_OBJ=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --llvm-src)    LLVM_SRC="$2"; shift 2 ;;
    --llvm-tblgen) LLVM_TBLGEN="$2"; shift 2 ;;
    --build-dir)   BUILD_DIR="$2"; shift 2 ;;
    --dist-dir)    DIST_DIR="$2"; shift 2 ;;
    --emsdk)       EMSDK_DIR="$2"; shift 2 ;;
    --jobs)        JOBS="$2"; shift 2 ;;
    --skip-llvm)   SKIP_LLVM=1; shift ;;
    --clean-obj)   CLEAN_OBJ=1; shift ;;
    -h|--help)
      sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *) echo "error: unknown option '$1'" >&2; exit 2 ;;
  esac
done

DIST_DIR="${DIST_DIR:-$BUILD_DIR/dist}"

if [[ -z "$LLVM_TBLGEN" ]]; then
  for cand in \
    /root/cj_build/build_007_perf_llvm/bin/llvm-tblgen \
    /root/cj_build/build_llvm23_004/bin/llvm-tblgen \
    "$(command -v llvm-tblgen || true)"; do
    if [[ -n "$cand" && -x "$cand" ]]; then
      LLVM_TBLGEN="$cand"
      break
    fi
  done
fi

if [[ -z "$LLVM_TBLGEN" || ! -x "$LLVM_TBLGEN" ]]; then
  echo "error: host llvm-tblgen not found (pass --llvm-tblgen <path>)" >&2
  exit 1
fi

if [[ -f "$EMSDK_DIR/emsdk_env.sh" ]]; then
  # shellcheck disable=SC1091
  source "$EMSDK_DIR/emsdk_env.sh" >/dev/null 2>&1
fi

if ! command -v emcmake >/dev/null 2>&1; then
  echo "error: emcmake not found in PATH (check --emsdk $EMSDK_DIR)" >&2
  exit 1
fi

LLVM_BUILD="$BUILD_DIR/llvm"
DRIVER_BUILD="$BUILD_DIR/driver"
mkdir -p "$LLVM_BUILD" "$DRIVER_BUILD" "$DIST_DIR"

# Step 1: Build slim single-target WebAssembly LLVM 23 + lldWasm static libs
if [[ "$SKIP_LLVM" -eq 0 ]]; then
  if [[ ! -f "$LLVM_BUILD/build.ninja" ]]; then
    echo "[1/3] Configuring slim WebAssembly LLVM 23 + lld via emcmake..."
    emcmake cmake -G Ninja \
      -S "$LLVM_SRC/llvm" \
      -B "$LLVM_BUILD" \
      -DCMAKE_BUILD_TYPE=MinSizeRel \
      -DLLVM_TARGETS_TO_BUILD=WebAssembly \
      -DLLVM_DEFAULT_TARGET_TRIPLE=wasm32-unknown-unknown \
      -DLLVM_TARGET_ARCH=wasm32 \
      -DLLVM_ENABLE_PROJECTS=lld \
      -DLLVM_TABLEGEN="$LLVM_TBLGEN" \
      -DLLVM_NATIVE_TOOL_DIR="$(dirname "$LLVM_TBLGEN")" \
      -DLLVM_INCLUDE_TESTS=OFF \
      -DLLVM_INCLUDE_BENCHMARKS=OFF \
      -DLLVM_INCLUDE_EXAMPLES=OFF \
      -DLLVM_INCLUDE_DOCS=OFF \
      -DLLVM_INCLUDE_UTILS=OFF \
      -DLLVM_INCLUDE_TOOLS=ON \
      -DLLVM_BUILD_TOOLS=OFF \
      -DLLVM_ENABLE_THREADS=OFF \
      -DLLVM_ENABLE_TERMINFO=OFF \
      -DLLVM_ENABLE_ZLIB=OFF \
      -DLLVM_ENABLE_ZSTD=OFF \
      -DLLVM_ENABLE_LIBXML2=OFF \
      -DLLVM_ENABLE_LIBEDIT=OFF \
      -DLLVM_ENABLE_CURL=OFF \
      -DLLVM_ENABLE_HTTPLIB=OFF \
      -DLLVM_ENABLE_ASSERTIONS=OFF \
      -DLLVM_ENABLE_RTTI=OFF \
      -DLLVM_ENABLE_EH=OFF \
      -DLLVM_ENABLE_BACKTRACES=OFF \
      -DLLVM_ENABLE_CRASH_OVERRIDES=OFF \
      -DLLVM_ENABLE_PIC=OFF \
      -DLLVM_ENABLE_PLUGINS=OFF \
      -DLLVM_ENABLE_BINDINGS=OFF \
      -DLLVM_ENABLE_OCAMLDOC=OFF \
      -DLLVM_ENABLE_DOXYGEN=OFF \
      -DLLVM_ENABLE_UNWIND_TABLES=OFF \
      -DCMAKE_CXX_FLAGS="-fno-exceptions -fno-rtti"
  fi

  echo "[1/3] Building WebAssembly LLVM 23 + lldWasm static libraries (-j $JOBS)..."
  ninja -C "$LLVM_BUILD" -j "$JOBS" \
    lldWasm \
    lldCommon \
    LLVMWebAssemblyCodeGen \
    LLVMWebAssemblyAsmParser \
    LLVMWebAssemblyDesc \
    LLVMWebAssemblyInfo \
    LLVMWebAssemblyUtils \
    LLVMPasses \
    LLVMIRReader \
    LLVMAsmParser \
    LLVMBitReader \
    LLVMBitWriter \
    LLVMCodeGen \
    LLVMCore \
    LLVMMC \
    LLVMObject \
    LLVMOption \
    LLVMSupport \
    LLVMTarget \
    LLVMTargetParser \
    LLVMLTO \
    LLVMAnalysis \
    LLVMScalarOpts \
    LLVMipo \
    LLVMInstrumentation \
    LLVMVectorize \
    LLVMTransformUtils \
    LLVMAggressiveInstCombine \
    LLVMInstCombine \
    LLVMObjCARCOpts \
    LLVMCoroutines \
    LLVMProfileData \
    LLVMDemangle \
    LLVMBinaryFormat
fi

# Step 2: Build libcjcj-llvm-passes + Emscripten driver -> llvm-wasm-backend.{mjs,wasm}
echo "[2/3] Building libcjcj-llvm-passes + llvm-wasm-backend.{mjs,wasm}..."
emcmake cmake -G Ninja \
  -S "$SCRIPT_DIR" \
  -B "$DRIVER_BUILD" \
  -DCMAKE_BUILD_TYPE=MinSizeRel \
  -DLLVM_BUILD_DIR="$LLVM_BUILD" \
  -DLLVM_SRC_DIR="$LLVM_SRC" \
  -DCJCJ_PASSES_DIR="$REPO_ROOT/llvm_passes"

ninja -C "$DRIVER_BUILD" -j "$JOBS" llvm-wasm-backend

# Step 3: Publish artifacts to $DIST_DIR
echo "[3/3] Publishing artifacts to $DIST_DIR..."
cp "$DRIVER_BUILD/llvm-wasm-backend.mjs" "$DIST_DIR/llvm-wasm-backend.mjs"
cp "$DRIVER_BUILD/llvm-wasm-backend.wasm" "$DIST_DIR/llvm-wasm-backend.wasm"
cp "$SCRIPT_DIR/llvm-wasm-backend.d.mts" "$DIST_DIR/llvm-wasm-backend.d.mts"

WASM_RAW="$(stat -c%s "$DIST_DIR/llvm-wasm-backend.wasm")"
MJS_RAW="$(stat -c%s "$DIST_DIR/llvm-wasm-backend.mjs")"
WASM_GZ="$(gzip -9 -c "$DIST_DIR/llvm-wasm-backend.wasm" | wc -c)"
MJS_GZ="$(gzip -9 -c "$DIST_DIR/llvm-wasm-backend.mjs" | wc -c)"
WASM_SHA="$(sha256sum "$DIST_DIR/llvm-wasm-backend.wasm" | awk '{print $1}')"
MJS_SHA="$(sha256sum "$DIST_DIR/llvm-wasm-backend.mjs" | awk '{print $1}')"

WASM_BR=""
if command -v brotli >/dev/null 2>&1; then
  WASM_BR="$(brotli -q 6 -c "$DIST_DIR/llvm-wasm-backend.wasm" | wc -c)"
elif command -v node >/dev/null 2>&1; then
  WASM_BR="$(node -e "const fs=require('fs'),z=require('zlib');process.stdout.write(String(z.brotliCompressSync(fs.readFileSync(process.argv[1]),{params:{[z.constants.BROTLI_PARAM_QUALITY]:6}}).length));" "$DIST_DIR/llvm-wasm-backend.wasm")"
fi

cat > "$DIST_DIR/manifest.json" <<EOF
{
  "name": "llvm-wasm-backend",
  "llvmVersion": "23.1.8",
  "target": "wasm32-unknown-unknown",
  "files": {
    "llvm-wasm-backend.wasm": {
      "bytes": $WASM_RAW,
      "gzipBytes": $WASM_GZ,
      "brotliBytes": ${WASM_BR:-null},
      "sha256": "$WASM_SHA"
    },
    "llvm-wasm-backend.mjs": {
      "bytes": $MJS_RAW,
      "gzipBytes": $MJS_GZ,
      "sha256": "$MJS_SHA"
    }
  }
}
EOF

echo "Published:"
echo "  $DIST_DIR/llvm-wasm-backend.wasm : $WASM_RAW bytes (gzip: $WASM_GZ bytes${WASM_BR:+, brotli: $WASM_BR bytes})"
echo "  $DIST_DIR/llvm-wasm-backend.mjs  : $MJS_RAW bytes (gzip: $MJS_GZ bytes)"

if [[ "$CLEAN_OBJ" -eq 1 ]]; then
  echo "Cleaning intermediate object files in $BUILD_DIR..."
  find "$LLVM_BUILD" "$DRIVER_BUILD" -type f -name '*.o' -delete
fi
