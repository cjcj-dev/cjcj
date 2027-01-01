# Cangjie Browser Compiler SDK (`wasm32-js`)

Pure-ESM browser SDK for compiling Cangjie (`.cj`) source code to WebAssembly (`.wasm`) and executing it directly in modern browsers — with all `wasm32-js` compiler feature flags enabled.

## Highlights

- **Zero Node-only dependencies** in `cjc-browser-sdk.mjs` — safe for `<script type="module">`, Vite, esbuild, and Webpack.
- **Streaming compilation**: uses `WebAssembly.compileStreaming` when served with `Content-Type: application/wasm`, with buffered fallback.
- **All `wasm32-js` flags**: `--wasm-jspi`, `--experimental --wasm-stack-switching`, `--wasm-wide-arithmetic`, `--wasm-fp16`, `--wasm-tail-call`, `--wasm-relaxed-simd`, and `--wasm-threads` (auto-gated on `SharedArrayBuffer` + `crossOriginIsolated`, and on the compiler reporting `flags.threads`). The bundled compiler does not support threads, `staticlib`, `jsAssets`, `jsAssetFiles` or `extraArgs`; asking for them is an error.
- **Engine feature probing** (`detectFeatures()` + `checkFlagSupport()`): validates real Wasm instruction probes via `WebAssembly.validate()` and provides actionable diagnostics for missing browser/Node flags.
- **Virtual File System (`VirtualFileSystem`)**: supports preloaded `.cjo` stdlib assets (verified via SHA-256 manifest) and multi-file user `.cj` projects.
- **Dual-mode compilation (`fast` + `llvm` `-O2`)**: instant `wasmemit` (`-O0`) fast mode or full LLVM 23 + `wasm-ld` (`-O0`/`-O2`/`-Oz`) pipeline with full stdlib (`std.collection.HashMap`, `std.sort`, etc.).
- **In-browser sandboxed execution**: `compiler.compileAndRun()` runs standalone executables and `@JSExport` libraries with the native `cj` host, capturing UTF-8 `stdout`/`stderr`, exit codes, return values, and callable JS exports, with optional Web Worker timeout isolation (`worker: true`).

Both the SDK and generated `.mjs` adapters expose the `cj` imports directly. Pass `stdin`, `args`, `env`, `onStdout`, and `onStderr` to configure a run. The host reads UTF-8 argument and environment bytes without trailing NULs. Positive sleeps use a Worker or a JSPI-enabled adapter. A synchronous browser window returns `-58` for a positive sleep.

Omit `outputType` to let the compiler choose `exe` or `dylib` from the active declarations. Read `result.outputType` after compilation. For older compilers that return only Wasm, `inferOutputType` now accepts a `WebAssembly.Module`, not source files.

The bundled compiler accepts multiple source files in one package. Its single-artifact ABI requires one CHIR package and, for LLVM, one IR module. A custom frontend can pass multiple named buffers in `irFiles`; the SDK forwards the entire array to the linker.

Use a `wasm32-js` runtime archive built for this ABI. To run an older WASI binary through `runWasmProgram`, supply your own `imports.wasi_snapshot_preview1`.

## Quick Start

```js
import { createCjcBrowserCompiler } from './cjc-browser-sdk.mjs';

const compiler = await createCjcBrowserCompiler({
  wasmUrl: './cjc-compiler.wasm',
  stdlibManifestUrl: './stdlib-manifest.json', // optional
  flags: 'all',
});

const result = await compiler.compileAndRun(`
  main() {
    println("Hello, Cangjie in the browser!")
  }
`);

console.log(result.stdout);       // "Hello, Cangjie in the browser!\n"
console.log(result.stats.wasmSize);
```

## Local Playground

Serve the packaged SDK (or `sdk/browser-wasm/`) over HTTP with `Content-Type: application/wasm` for `.wasm` files:

```bash
python3 -m http.server 8080
# Open http://127.0.0.1:8080/playground.html
```

## Packaging

```bash
bash scripts/build_browser_wasm_sdk.sh \
  --compiler-dir sdk/browser-wasm/compiler \
  --stdlib-dir /path/to/cangjie-sdk \
  --out-dir dist/browser-wasm-sdk
```

Produces `cjcj-v0.0.8-wasm32-js-browser-sdk.tar.gz` + `.sha256` with `manifest.json` (exact SHA-256 of every file and full enabled-flags list).

## Verification

```bash
node --experimental-wasm-jspi --experimental-wasm-fp16 --test tests/browser_sdk/*.test.mjs
```
