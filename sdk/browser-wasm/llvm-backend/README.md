# Cangjie Browser LLVM 23 WebAssembly Backend (`llvm-wasm-backend`)

Module 2 of the two-module Design B-Split browser compiler SDK.

Cross-compiles LLVM 23 (`WebAssembly` target only), `libcjcj-llvm-passes` (all 46 Cangjie optimization, GC statepoint, and Wasm lowering passes), and `lld` (`lld::wasm::link` / `wasm-ld`) via Emscripten into a standalone pure-ESM bundle (`llvm-wasm-backend.mjs` + `llvm-wasm-backend.wasm`).

## Pipeline

1. Accepts textual `.ll` or binary `.bc` LLVM IR (`irFiles`) plus `wasm32-js` static archives (`archiveFiles`, e.g. `libcangjie-std-*.a`, `libcangjie-runtime.a`, `libc.a`).
2. Runs the real Cangjie New Pass Manager pipeline (`cangjie-o0` / `cangjie-o1` / `cangjie-o2` / `cangjie-o3` / `cangjie-os` / `cangjie-oz`, or freestanding `cj-wasm-lower-addrspace,module(default<O*>)`) and emits WebAssembly relocatable `.o` objects in Emscripten `MEMFS`.
3. Links `.o` objects and mounted `.a` archives via `lld::wasm::link` (`wasm-ld`) with clean per-call `lld::CommonLinkerContext::destroy()` teardown for re-entrancy.
4. Returns `{ ok, wasmBytes, stderr, stdout, stats }`.

## Build

```bash
sdk/browser-wasm/llvm-backend/build_llvm_wasm_backend.sh \
  --llvm-src /root/cj_build/wt_008_int_llvm \
  --build-dir /root/cj_build/build_browser_llvm_wasm
```

Outputs are published to `<build-dir>/dist/`:
- `llvm-wasm-backend.wasm`
- `llvm-wasm-backend.mjs`
- `llvm-wasm-backend.d.mts`
- `manifest.json`

## Verification

```bash
node --experimental-wasm-jspi --experimental-wasm-fp16 \
  sdk/browser-wasm/llvm-backend/test_llvm_wasm_backend.mjs
```
