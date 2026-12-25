// Pure-ESM named exports appended after Emscripten's `export default createLlvmWasmModule`.
export const DEFAULT_WASM_FEATURES =
  '+bulk-memory,+sign-ext,+nontrapping-fptoint,+mutable-globals,+simd128,' +
  '-multivalue,+reference-types,+extended-const,+exception-handling';

export const ALL_WASM_FEATURES =
  DEFAULT_WASM_FEATURES + ',+tail-call,+relaxed-simd,+wide-arithmetic,+fp16';

export const DEFAULT_WASM_JS_LD_ARGS = Object.freeze([
  '--fatal-warnings',
  '--strip-all',
  '--compress-relocations',
  '--no-entry',
  '--export=__wasm_call_ctors',
  '--export=CJ_MRT_CjRuntimeInit',
  '--export=CJ_MRT_PreInitializePackage',
  '--export=malloc',
  '--export=free',
  '--export=_start',
  '-z',
  'stack-size=1048576',
  '--stack-first',
]);

export async function createLlvmWasmBackend(options = {}) {
  const { wasmUrl, wasmBinary, ...rest } = options || {};
  const emOpts = { ...rest };
  if (wasmBinary) {
    emOpts.wasmBinary = wasmBinary;
  }
  if (wasmUrl) {
    const prevLocate = emOpts.locateFile;
    emOpts.locateFile = (path, prefix) => {
      if (path.endsWith('.wasm')) return String(wasmUrl);
      return prevLocate ? prevLocate(path, prefix) : prefix + path;
    };
  }
  return await createLlvmWasmModule(emOpts);
}

let _defaultBackendPromise = null;

export async function compileAndLink(req) {
  if (!_defaultBackendPromise) {
    _defaultBackendPromise = createLlvmWasmBackend();
  }
  const backend = await _defaultBackendPromise;
  return backend.compileAndLink(req);
}
