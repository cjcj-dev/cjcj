#!/usr/bin/env bash
# Reproducibly builds the in-browser all-flags-on wasm32-js Cangjie compiler
# (packages/browser -> cjc-compiler.{wasm,mjs,d.mts}) for the Browser SDK.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="${OUT_DIR:-$ROOT/sdk/browser-wasm/compiler}"
TARGET_DIR="${TARGET_DIR:-/tmp/browser_cjc_build_tgt}"
JOBS="${JOBS:-8}"
OPT_LEVEL="${OPT_LEVEL:-1}"
WITH_WIDE_ARITH="${WITH_WIDE_ARITH:-0}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --out-dir) OUT_DIR="$2"; shift 2 ;;
        --target-dir) TARGET_DIR="$2"; shift 2 ;;
        --jobs|-j) JOBS="$2"; shift 2 ;;
        --opt-level) OPT_LEVEL="$2"; shift 2 ;;
        --with-wide-arithmetic) WITH_WIDE_ARITH=1; shift ;;
        *) echo "Unknown arg: $1" >&2; exit 2 ;;
    esac
done

if [[ -z "${CANGJIE_HOME:-}" ]]; then
    echo "error: CANGJIE_HOME must point to a cjcj SDK with wasm32-js support" >&2
    exit 1
fi
export LD_LIBRARY_PATH="${CANGJIE_HOME}/runtime/lib/linux_x86_64_cjnative:${CANGJIE_HOME}/tools/lib:${CANGJIE_HOME}/third_party/llvm/lib:${LD_LIBRARY_PATH:-}"
export PATH="${CANGJIE_HOME}/bin:${CANGJIE_HOME}/tools/bin:${PATH}"

WASM_FLAGS="--experimental --wasm-jspi --wasm-stack-switching --wasm-fp16 --wasm-tail-call --wasm-relaxed-simd"
WIDE_JSON="false"
if [[ "$WITH_WIDE_ARITH" == "1" ]]; then
    WASM_FLAGS="${WASM_FLAGS} --wasm-wide-arithmetic"
    WIDE_JSON="true"
fi

echo "== Building cjcj::lltext + cjcj::browser (wasm32-js, -O${OPT_LEVEL}, flags: ${WASM_FLAGS})"
(cd "$ROOT" && cjpm build -i -m packages/lltext \
    --target wasm32-js \
    -j "$JOBS" \
    --opt-level "$OPT_LEVEL" \
    --override-compile-option "$WASM_FLAGS" \
    --override-link-option "" \
    --target-dir "$TARGET_DIR")
(cd "$ROOT" && cjpm build -i -m packages/browser \
    --target wasm32-js \
    -j "$JOBS" \
    --opt-level "$OPT_LEVEL" \
    --override-compile-option "$WASM_FLAGS" \
    --override-link-option "$TARGET_DIR/wasm32-js/release/lltext@cjcj/liblltext@cjcj.a" \
    --target-dir "$TARGET_DIR")

SRC_DIR="$TARGET_DIR/wasm32-js/release/browser@cjcj"
mkdir -p "$OUT_DIR"
cp "$SRC_DIR/browser@cjcj.wasm" "$OUT_DIR/cjc-compiler.wasm"
# Rewrite default wasm filename and add non-FS WASI stubs (compiler uses in-memory VFS)
python3 - "$SRC_DIR/browser@cjcj.mjs" "$OUT_DIR/cjc-compiler.mjs" <<'PY'
import sys
src = open(sys.argv[1], 'r', encoding='utf-8').read()
src = src.replace('browser@cjcj.wasm', 'cjc-compiler.wasm').replace('browser%40cjcj.wasm', 'cjc-compiler.wasm')
needle = 'fd_close(fd) {'
stubs = (
    'fd_fdstat_set_flags() { return 58; },\n'
    '    fd_prestat_get() { return 8; },\n'
    '    fd_prestat_dir_name() { return 8; },\n'
    '    fd_filestat_get() { return 58; },\n'
    '    fd_readdir() { return 58; },\n'
    '    path_open() { return 58; },\n'
    '    path_filestat_get() { return 58; },\n'
    '    path_unlink_file() { return 58; },\n'
    '    path_remove_directory() { return 58; },\n'
    '    path_rename() { return 58; },\n'
    '    '
)
assert needle in src, 'expected fd_close in generated glue'
src = src.replace(needle, stubs + needle, 1)
open(sys.argv[2], 'w', encoding='utf-8').write(src)
PY
cp "$SRC_DIR/browser@cjcj.d.mts" "$OUT_DIR/cjc-compiler.d.mts"

WASM_SHA="$(sha256sum "$OUT_DIR/cjc-compiler.wasm" | awk '{print $1}')"
MJS_SHA="$(sha256sum "$OUT_DIR/cjc-compiler.mjs" | awk '{print $1}')"
WASM_SIZE="$(stat -c %s "$OUT_DIR/cjc-compiler.wasm")"
MJS_SIZE="$(stat -c %s "$OUT_DIR/cjc-compiler.mjs")"

cat > "$OUT_DIR/compiler-manifest.json" <<EOF
{
  "abi": 1,
  "name": "cjc-browser",
  "target": "wasm32-js",
  "optLevel": "O${OPT_LEVEL}",
  "flags": {
    "experimental": true,
    "jspi": true,
    "stackSwitching": true,
    "fp16": true,
    "tailCall": true,
    "relaxedSimd": true,
    "wideArithmetic": ${WIDE_JSON},
    "threads": false
  },
  "files": {
    "cjc-compiler.wasm": { "size": ${WASM_SIZE}, "sha256": "${WASM_SHA}" },
    "cjc-compiler.mjs": { "size": ${MJS_SIZE}, "sha256": "${MJS_SHA}" }
  }
}
EOF

echo "== Done: $OUT_DIR/cjc-compiler.wasm (${WASM_SIZE} bytes, sha256=${WASM_SHA})"
