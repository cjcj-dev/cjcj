#!/usr/bin/env bash
# Reproducibly package the Cangjie v0.0.8 wasm32-js Browser Compiler SDK tarball:
#   cjcj-v0.0.8-wasm32-js-browser-sdk.tar.gz
#
# Usage:
#   scripts/build_browser_wasm_sdk.sh [options]
#     --compiler-dir <dir>   Directory containing cjc-compiler.wasm and cjc-compiler.mjs
#                            (default: sdk/browser-wasm/compiler)
#     --stdlib-dir <dir>     Optional SDK root containing modules/wasm32_js_cjnative/*.cjo
#                            (preloaded into assets/ + stdlib-manifest.json)
#     --out-dir <dir>        Output directory for tarball (default: dist/browser-wasm-sdk)
#     --version <ver>        SDK version tag (default: 0.0.8)
#     --allow-stub           Allow packaging with the ABI conformance stub when cjc-compiler.wasm
#                            is not yet present (clearly marked in manifest.json as compilerKind="stub")
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

COMPILER_DIR="$REPO_ROOT/sdk/browser-wasm/compiler"
LLVM_BACKEND_DIR=""
STDLIB_DIR=""
OUT_DIR="$REPO_ROOT/dist/browser-wasm-sdk"
VERSION="0.0.8"
ALLOW_STUB=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --compiler-dir)     COMPILER_DIR="$2"; shift 2 ;;
    --llvm-backend-dir) LLVM_BACKEND_DIR="$2"; shift 2 ;;
    --stdlib-dir)       STDLIB_DIR="$2"; shift 2 ;;
    --out-dir)          OUT_DIR="$2"; shift 2 ;;
    --version)          VERSION="$2"; shift 2 ;;
    --allow-stub)       ALLOW_STUB=1; shift ;;
    -h|--help)
      sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *) echo "error: unknown option '$1'" >&2; exit 2 ;;
  esac
done

PKG_NAME="cjcj-v${VERSION}-wasm32-js-browser-sdk"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
ROOT="$STAGE/$PKG_NAME"
mkdir -p "$ROOT/assets"

# 1. Core JS/ESM SDK + TypeScript types + Playground + README
cp "$REPO_ROOT/sdk/browser-wasm/js/cjc-browser-sdk.mjs" "$ROOT/cjc-browser-sdk.mjs"
cp "$REPO_ROOT/sdk/browser-wasm/js/cjc-browser-sdk.d.ts" "$ROOT/cjc-browser-sdk.d.ts"
cp "$REPO_ROOT/sdk/browser-wasm/playground/playground.html" "$ROOT/playground.html"
# Rewrite relative imports in packaged playground.mjs to flat tarball layout
sed -e "s|'../js/cjc-browser-sdk.mjs'|'./cjc-browser-sdk.mjs'|g" \
    -e "s|'../compiler/cjc-compiler.wasm'|'./cjc-compiler.wasm'|g" \
    -e "s|'../compiler/stdlib-manifest.json'|'./stdlib-manifest.json'|g" \
    -e "s|'../compiler/llvm-wasm-backend.mjs'|'./llvm-wasm-backend.mjs'|g" \
    -e "s|'../compiler/llvm-wasm-backend.wasm'|'./llvm-wasm-backend.wasm'|g" \
    "$REPO_ROOT/sdk/browser-wasm/playground/playground.mjs" > "$ROOT/playground.mjs"
cp "$REPO_ROOT/sdk/browser-wasm/README.md" "$ROOT/README.md"

# 2. Compiler artifacts (cjc-compiler.wasm + cjc-compiler.mjs)
COMPILER_KIND="compiler"
if [[ -f "$COMPILER_DIR/cjc-compiler.wasm" && -f "$COMPILER_DIR/cjc-compiler.mjs" ]]; then
  cp "$COMPILER_DIR/cjc-compiler.wasm" "$ROOT/cjc-compiler.wasm"
  cp "$COMPILER_DIR/cjc-compiler.mjs" "$ROOT/cjc-compiler.mjs"
  [[ -f "$COMPILER_DIR/cjc-compiler.d.mts" ]] && cp "$COMPILER_DIR/cjc-compiler.d.mts" "$ROOT/cjc-compiler.d.mts"
  [[ -f "$COMPILER_DIR/stdlib-manifest.json" ]] && cp "$COMPILER_DIR/stdlib-manifest.json" "$ROOT/stdlib-manifest.json"
elif [[ "$ALLOW_STUB" -eq 1 ]]; then
  COMPILER_KIND="abi-stub"
  STUB_DIR="$(node --input-type=module -e "import {buildAbiStub} from '$REPO_ROOT/tests/browser_sdk/lib/abi_stub_build.mjs'; const d=buildAbiStub(); if(!d) process.exit(1); console.log(d);")"
  cp "$STUB_DIR/cjc-compiler.wasm" "$ROOT/cjc-compiler.wasm"
  cp "$STUB_DIR/cjc-compiler.mjs" "$ROOT/cjc-compiler.mjs"
  [[ -f "$STUB_DIR/cjc-compiler.d.mts" ]] && cp "$STUB_DIR/cjc-compiler.d.mts" "$ROOT/cjc-compiler.d.mts"
else
  echo "error: missing $COMPILER_DIR/cjc-compiler.wasm or cjc-compiler.mjs (pass --compiler-dir <dir> or --allow-stub)" >&2
  exit 1
fi

# 2b. Optional Module 2: Emscripten LLVM 23 + wasm-ld backend (Design B-Split)
if [[ -n "$LLVM_BACKEND_DIR" ]]; then
  if [[ ! -f "$LLVM_BACKEND_DIR/llvm-wasm-backend.wasm" || ! -f "$LLVM_BACKEND_DIR/llvm-wasm-backend.mjs" ]]; then
    echo "error: missing llvm-wasm-backend.{wasm,mjs} in $LLVM_BACKEND_DIR" >&2
    exit 1
  fi
  cp "$LLVM_BACKEND_DIR/llvm-wasm-backend.wasm" "$ROOT/llvm-wasm-backend.wasm"
  cp "$LLVM_BACKEND_DIR/llvm-wasm-backend.mjs" "$ROOT/llvm-wasm-backend.mjs"
fi

# 3. Optional preloaded .cjo stdlib assets (and .a archives when LLVM backend is bundled) -> assets/ + stdlib-manifest.json
if [[ -n "$STDLIB_DIR" ]]; then
  CJO_SRC="$STDLIB_DIR/modules/wasm32_js_cjnative"
  if [[ ! -d "$CJO_SRC" ]]; then
    echo "error: $CJO_SRC not found" >&2
    exit 1
  fi
  mkdir -p "$ROOT/assets/modules/wasm32_js_cjnative"
  cp -a "$CJO_SRC/." "$ROOT/assets/modules/wasm32_js_cjnative/"
  if [[ -n "$LLVM_BACKEND_DIR" && -d "$STDLIB_DIR/lib/wasm32_js_cjnative" ]]; then
    mkdir -p "$ROOT/assets/lib/wasm32_js_cjnative"
    cp -a "$STDLIB_DIR/lib/wasm32_js_cjnative/." "$ROOT/assets/lib/wasm32_js_cjnative/"
  fi
  if [[ -n "$LLVM_BACKEND_DIR" && -d "$STDLIB_DIR/runtime/lib/wasm32_js_cjnative" ]]; then
    mkdir -p "$ROOT/assets/runtime/lib/wasm32_js_cjnative"
    cp -a "$STDLIB_DIR/runtime/lib/wasm32_js_cjnative/." "$ROOT/assets/runtime/lib/wasm32_js_cjnative/"
  fi
fi

# 4. Generate stdlib-manifest.json (if assets exist) and top-level manifest.json with exact sha256 + enabled flags
python3 - "$ROOT" "$VERSION" "$COMPILER_KIND" <<'PY'
import hashlib, json, os, sys

root, version, compiler_kind = sys.argv[1], sys.argv[2], sys.argv[3]

def sha256(p):
    h = hashlib.sha256()
    with open(p, 'rb') as f:
        for chunk in iter(lambda: f.read(65536), b''):
            h.update(chunk)
    return h.hexdigest()

assets_dir = os.path.join(root, 'assets')
stdlib_files = []
for dp, _, fns in os.walk(assets_dir):
    for fn in sorted(fns):
        full = os.path.join(dp, fn)
        rel = os.path.relpath(full, assets_dir).replace('\\', '/')
        stdlib_files.append({
            'path': rel,
            'url': 'assets/' + rel,
            'size': os.path.getsize(full),
            'sha256': sha256(full),
        })
stdlib_files.sort(key=lambda x: x['path'])

if stdlib_files and not os.path.exists(os.path.join(root, 'stdlib-manifest.json')):
    with open(os.path.join(root, 'stdlib-manifest.json'), 'w') as f:
        json.dump({
            'abi': 1,
            'sdkVersion': version,
            'target': 'wasm32-js',
            'files': stdlib_files,
        }, f, indent=2)
        f.write('\n')

all_files = []
for dp, _, fns in os.walk(root):
    for fn in sorted(fns):
        full = os.path.join(dp, fn)
        rel = os.path.relpath(full, root).replace('\\', '/')
        if rel == 'manifest.json':
            continue
        all_files.append({
            'path': rel,
            'size': os.path.getsize(full),
            'sha256': sha256(full),
        })
all_files.sort(key=lambda x: x['path'])

manifest = {
    'schema': 1,
    'name': 'cjcj-wasm32-js-browser-sdk',
    'version': version,
    'abi': 1,
    'target': 'wasm32-js',
    'compilerKind': compiler_kind,
    'enabledFlags': [
        '--target=wasm32-js',
        '--experimental',
        '--wasm-jspi',
        '--wasm-stack-switching',
        '--wasm-wide-arithmetic',
        '--wasm-fp16',
        '--wasm-tail-call',
        '--wasm-relaxed-simd',
    ],
    'optionalFlags': [
        '--wasm-threads',
    ],
    'entrypoints': {
        'sdk': 'cjc-browser-sdk.mjs',
        'types': 'cjc-browser-sdk.d.ts',
        'compilerWasm': 'cjc-compiler.wasm',
        'compilerGlue': 'cjc-compiler.mjs',
        'llvmBackendWasm': 'llvm-wasm-backend.wasm' if os.path.exists(os.path.join(root, 'llvm-wasm-backend.wasm')) else None,
        'llvmBackendGlue': 'llvm-wasm-backend.mjs' if os.path.exists(os.path.join(root, 'llvm-wasm-backend.mjs')) else None,
        'playground': 'playground.html',
        'stdlibManifest': 'stdlib-manifest.json' if os.path.exists(os.path.join(root, 'stdlib-manifest.json')) else None,
    },
    'files': all_files,
}

with open(os.path.join(root, 'manifest.json'), 'w') as f:
    json.dump(manifest, f, indent=2)
    f.write('\n')
PY

# 5. Reproducible tarball (sorted entries, deterministic mtime/uid/gid, gzip -n)
mkdir -p "$OUT_DIR"
TARBALL="$OUT_DIR/${PKG_NAME}.tar.gz"
tar --sort=name --mtime='UTC 2026-01-01' --owner=0 --group=0 --numeric-owner -C "$STAGE" -cf - "$PKG_NAME" | gzip -n > "$TARBALL"
(cd "$OUT_DIR" && sha256sum "${PKG_NAME}.tar.gz" > "${PKG_NAME}.tar.gz.sha256")
echo "packaged: $TARBALL ($(stat -c%s "$TARBALL") bytes, compilerKind=$COMPILER_KIND)"
cat "$OUT_DIR/${PKG_NAME}.tar.gz.sha256"
