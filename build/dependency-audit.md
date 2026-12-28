# SDK source audit for v0.0.9

The three remaining GitCode URLs in `build/`, `.github/` and `tests/sdk_build/` are
`repos.javaInterop`, `repos.bounds` and `repos.flatbuffers` in [pins.json](pins.json).
`setup.mjs sources` fetches each by commit through `lib/download.mjs`.
`ci.mjs` lists all three in `REQUIRED_REPOS`.

## bounds

- `prepare.yml` fetches it for native bases and LLVM shards. `build-llvm.mjs`
  stages it under the compiler's `third_party/boundscheck`. The non-Wasm cross
  AST build in `build-stdlib.mjs` (`crossAst`) also stages it and builds
  `boundscheck` and `boundscheck-static` alongside `cangjie-ast-support`.
- `build-stdlib.mjs` still requires headers and compiles `src/*.c` in the
  legacy WASI path (`wasmStdInputs`, `buildWasmStdCore`, `buildWasmStdFull`).
  The current Wasm toolchain uses CMake. The host stdlib stages only PCRE2.
  Removing boundscheck from stdlib alone leaves the compiler consumers intact.
- The `runtime,cjcjRuntime,bounds,pcre2` checkout is shared by `ci.yml`,
  `prepare.yml`, `release-host-sdk.yml` (`fetch_runtime`) and `release.yml`
  (`stage2-linux` and `cross-std-linux`, including WASI). Host-only fetches can
  be trimmed independently of the compiler and legacy WASI work.
- `ci/plans.mjs` exports `bounds_commit` for Prepare's runtime cache.
  `ci.mjs` hashes it for LLVM, runtime, runtime_core, stdlib and cross.
  `build-runtime.mjs` has no direct checkout use. `ci/artifacts.mjs`
  (`stageSeedRuntime`) carries existing libraries and `build-stdlib.mjs`
  (`installStd`) preserves the runtime's copy when present.

## flatbuffers

- `prepare.yml` fetches it alongside bounds for LLVM and `release.yml`
  adds it for non-WASI cross builds. `setup.mjs` requests the Windows sparse
  checkout that excludes `Zone.Identifier` files. `build-llvm.mjs` stages the
  compiler sources and checks `flatc`. `crossAst` stages and configures
  FlatBuffers with the target compiler and the generator disabled.
- `build-compiler.mjs` runs host `flatc` on the AST schema and copies modules.
  `build-stdlib.mjs` consumes the schema, generated header and generator and
  retains modules. `ci/artifacts.mjs` restores seed inputs, `package/layout.mjs`
  ships the tree and `test-sdk.mjs` exercises `std.ast`. Prepare includes the
  tree in its ABI hash. `ci.mjs` hashes the pin for LLVM, stdlib and cross.

## javaInterop

- Only Linux x64 Release extras fetch this repository. `release.yml` adds
  `javaInterop` and runs `--only stdx,java-interop`. `build-extras.mjs` checks
  JDK 17, syncs the runtime header, sets up the single-output compiler shim
  and invokes `java/build/build.py`. `ci.mjs` hashes the pin for these extras.
- `extras/components.mjs` defines the required modules, native libraries and
  loader JAR. `build-extras.mjs` and `setup.mjs` stage the outputs.
  `test-sdk.mjs` calls `sdk-checks/packages.mjs` (`verifyInstalledJava`)
  when the loader and JDK 17 are available.

## GitHub migration notes

- OpenHarmony `c71a58667e17dbd058fbce53b203d5ec6600ade5` identifies
  [PCRE2 10.46](https://github.com/PCRE2Project/pcre2/tree/pcre2-10.46).
  The CMake files match. The only difference under `src/` is downstream
  cleanup on deserialization errors in `pcre2_serialize.c`. The upstream pin
  omits that change. The stdlib regex wrapper does not call the serialization
  API. The 10.46 SLJIT revision matches the fallback in `Pcre2.cmake`.
- [cjbind v0.4.0](https://github.com/cjbind/cjbind/releases/tag/v0.4.0)
  provides static and dynamic libclang variants for four hosts. Prepare uses
  static libclang and builds Intel macOS from the same tag. HLE stages cjbind
  in `node_modules/.bin`. Packaging excludes that directory and configures
  the npm downloader from the target pin. On Intel macOS, use `hle -b` with
  a source-built executable. Installed SDK verification exercises binding
  generation when cjbind is present and never downloads it.
