# Compiler plugins

The compiler runs each enabled hook in ascending priority, breaking ties by
command-line order. Parse runs after macro expansion, before reindexing and
incremental analysis. Sema sees resolved declarations before further desugaring.
Pre-opt sees the lowered arena before canonicalization. Post-opt sees the
optimized arena before wire metadata is released and bodies are frozen.
When a plugin registers an IR hook, interface-only compilation also runs
lowering so its exported metadata matches a full build.

```sh
source "$SDK/envsetup.sh"
python3 tests/plugins/run.py
```

The runner builds everything in a temporary directory. Set
`WASI_PREVIEW1_COMMAND_ADAPTER` to a Preview 1 command adapter .wasm to include
the Wasmtime component test. The small WAT probe works with Wasmtime releases
that cannot execute Cangjie's Wasm exception instructions. The Compose guest
itself is built from Cangjie with `--target=wasm32-wasi`.

## Public SDK (protocol 2, ABI 1)

[compose_v2.cj](compose_v2.cj) uses only `import cjcj.plugin.*`. Mark one
public, default-constructible subclass of `CompilerPlugin` with
`@CompilerPlugin`. The compiler supplies the entry point and links the
installed SDK archive for the selected target.

```sh
d=$(mktemp -d)
cjc tests/plugins/compose_v2.cj --output-type=dylib -o "$d/compose.so"
cjc tests/plugins/compose_v2.cj --target=wasm32-wasi -o "$d/compose.wasm"
```

Use `--plugin "$d/compose.so"` for trusted in-process code or
`--plugin "$d/compose.wasm"` for a WASI command. Without the marker,
a WASI main can call `PluginRuntime.run(ComposePlugin())`. A native
`@C public func cjcj_plugin_v2_dispatch(request: CString): CString`
can return `PluginRuntime.dispatchNative(ComposePlugin(), request)`.
The host frees the returned string. A new instance handles each request.
The descriptor includes `protocol: 2` and the option schema. Boolean values
are `true` and `false`, and integers must fit in `Int64`. Required options
must be present. The host fills defaults before calling hooks.

Generator patches create virtual files, extensions, and replacement bodies.
Use imports already resolved by the package. Sema hooks receive declarations,
annotations, call sites and symbol metadata. IR hooks receive snapshots
and return ordered edits with stage-local IDs. Both forms of dispatch use
the same JSON data. Protocol 2 leaves the binary frame empty. The host
checks direct calls, applies the plan and verifies the resulting CHIR.
For hidden parameters it keeps user-visible types in the interface and
records the lowered signature per declaration. A distinct linkage name
prevents callers that omit lowering from using the old calling convention.
Compile both sides of the package boundary with the plugin.

`DiagnosticEngine.getPluginDiagnostics()` returns structured records for
editor integrations. Coordinates are one-based, with exclusive ends.
The CLI includes the code, related locations, hint and fix titles.
[diagnostics_probe.cj](diagnostics_probe.cj) is a compiler client for
testing the in-process records. Build it with the compiler's module search
path, archives, runtime shim and LLVM link options. Set
`CJCJ_DIAGNOSTIC_PROBE` to its absolute executable path for the runner to
also verify the precise insertion range and replacement for both backends.

## Native Cangjie (protocol 1)

Use the same compiler build, module interfaces, platform ABI and runtime as
the host. Only load trusted native code. On Linux the executable hosting the
compiler must export the Cangjie symbols used by plugins. The test SDK links
cjc with `--link-options "--export-dynamic"` in addition to its regular link
options. A host with hidden symbols cannot resolve these imports. Build the
plugin against the host's .cjo files and leave the compiler symbols to the host.
Statically linking another copy of the compiler would duplicate type identities
and the registry.

```sh
d=$(mktemp -d)
cjc tests/plugins/compose.cj --import-path "$CANGJIE_HOME/share/cjcj/cjo" \
    --output-type=dylib --output-dir "$d" -o compose.so
cjc --plugin "$d/compose.so" --plugin-option compose:generate=true \
    tests/plugins/valid.cj --output-dir "$d" -o app
"$d/app"
```

Implement `CompilerPlugin.describe` and the required hooks. The entry is

```cj
@C
public func cjcj_plugin_register_v1(token: Int64): Bool {
    PluginHostRegistry.register(token, Compose())
}
```

Register exactly one instance synchronously. The host revokes the handle on
return, including failed registration. Objects in a hook are borrowed for
that call. Mutate the provided AST or arena directly. `addSource` accepts a
simple .cj filename and source for the current package. Use declarations
whose dependencies are already available, since imports and macro expansion
have run. Compiler diagnostics use the source manager's path and one-based
line and column. An error stops the pipeline.

The loader checks the v2 dispatcher, then v1 registration. A legacy `executeCHIRPlugins` library runs only at
pre-opt with priority zero. It must expose `freeSerializedMemory` for an owned
result. It can also return the borrowed input. Only legacy calls are serialized
to protect their shared result buffers.

## WASI command binding and protocol 1 frames

[The WIT interface](../../schema/cjcj-plugin.wit) specifies the logical types and
operations. The v1 transport for both core and component plugins is a WASI
command. Export `_start` or `wasi:cli/run` and dispatch by the JSON `stage`.
A component exporting just the typed WIT functions needs a command adapter.
The compiler starts a fresh instance for each request. The guest has stdin,
stdout, stderr, no preopened directories, no environment entries and no network
access. The host stages read-only stdin in a private temporary directory and
removes it on completion. Wasmtime is preferred. Node supports core WASI only
and is selected when Wasmtime is absent or cannot parse Cangjie exception
instructions during discovery. Traps and timeouts fail compilation.

Each direction carries exactly one frame.

| Field | Encoding |
| --- | --- |
| JSON length | 4 bytes, unsigned little-endian |
| JSON | UTF-8 object, at most 16 MiB |
| Binary length | 4 bytes, unsigned little-endian, zero when absent |
| Binary | CR01 CHIR FlatBuffer, at most 256 MiB |

Reserve stdout for the frame. Stderr is capped at 64 KiB. The host waits up
to 15 seconds for output and Wasmtime limits guest execution to 10 seconds.
The JSON subset uses integers, strings, arrays, objects, booleans and null.
Use camelCase field names. The binding flattens WIT context, summary and
location fields into their containing objects. Options form a sorted JSON
object. A missing optional list means an empty list.

* `{"abiVersion":1,"stage":"describe"}` receives, for example,
  `{"id":"compose","version":"1","abiVersion":1,"priority":0,"stages":15,"incremental":true}`.
  Stage bits in pipeline order are 1, 2, 4 and 8. The defaults for priority
  and incremental are zero and true.
* All other requests add `packageName`, `targetTriple` and `options`. Both
  `on-parse` and `on-sema` include `declarations` and `calls`. Functions appear
  in declarations with their AST kind, name, signature and annotations. Calls
  carry caller, callee, callerAnnotations and calleeAnnotations. Locations
  are `filePath`, `line` and `column`. Unresolved names can have empty metadata.
* Hook replies may include `diagnostics` with severity `error`, `warning` or
  `note`, message, location and optional hint. Only `on-parse` can also return
  `sources`, a list of virtual file patches with `fileName` and `source`.
* `on-chir-pre-opt` and `on-chir-post-opt` receive CR01 bytes after the JSON.
  Return zero bytes to keep the current arena or a complete replacement
  package with the same name. The host validates the buffer and bodies and
  rebinds pipeline metadata before passing the result to the next plugin.

## Incremental behavior

Use repeatable `--plugin-option id:key=value` or `--plugin-arg`. IDs and keys
use ASCII letters, digits, underscores, periods and hyphens. Values must be
nonempty and may contain further colons and equals signs. The last value for
a key wins. Plugin paths in CLI order, binary contents and sorted effective
options contribute to SHA-256 in the compilation and backend cache keys.
A no-change cache hit can skip sema and CHIR. Set `incremental: false` in the
descriptor if results depend on additional inputs or hooks must always run.
