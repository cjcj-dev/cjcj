# SDK source audit

The legacy C++ repositories (`repos.compiler`, `repos.runtime`, `repos.bounds`,
and `repos.flatbuffers`) have been removed from [pins.json](pins.json),
`REQUIRED_REPOS`, and all build/CI workflows. `repos.javaInterop` is the only
remaining GitCode URL in `build/`, `.github/`, and `tests/sdk_build/`.
`setup.mjs sources` fetches each pinned repository by commit through
`lib/download.mjs`.

## Direct LLVM, libxml2, and standalone LLDB

- Prepare's native LLVM build and LLVM shards fetch only `repos.llvm`.
- `build-llvm.mjs` invokes CMake directly for LLVM/Clang/LLD/compiler-rt,
  libxml2, and standalone LLDB (`LLDB_ENABLE_CANGJIE_EXPR=OFF`), using the
  vendored `CangjieDemangle` and `UGTypeKind.h` in `cjcj-llvm`.
- `build-compiler.mjs` (`copyHostExclusions`) continues to strip legacy C++
  trees (`third_party/flatbuffers`, `include`, `schema/StdAstFormat.fbs`,
  `libboundscheck*`, `libcangjie-ast-support.a`) when bootstrapping from an
  older host SDK seed.

## Standard libraries, runtime, and tools

- `repos.std`, `repos.stdx`, and `repos.tools` check out directly under
  `--sources` (`std/`, `stdx/`, `tools/`).
- `std.ast` is pure Cangjie with a C11 macro host bridge (`macro_host_bridge.c`)
  and vendored `UGTypeKind.h`; neither `flatc`, `libcangjie-ast-support.a`, nor
  C++ compiler headers (`--include`) are required for host, cross, or Wasm
  stdlib builds. `std.ast` builds on `wasm32-wasi`, `wasm32-js`,
  `wasm32-wasip2`, and `wasm32-wasip3`.
- All targets build their runtime from `repos.cjcjRuntime`; the seed SDK
  supplies bootstrap binaries and fallback headers during initial staging.
  Prepare takes both Linux GC probes from `cjcj-runtime/tests/gc_unit/`.
- Native-base and SDK provenance track only `llvm.ref` (against `repos.llvm`).

## javaInterop

- Only Linux x64 Release extras fetch this repository. `release.yml` adds
  `javaInterop` and runs `--only stdx,java-interop`. `build-extras.mjs` checks
  JDK 17, sets up the single-output compiler shim and a clang shim that includes
  the SDK's `Cangjie.h` ahead of the vendored one, and invokes
  `java/build/build.py`. `ci.mjs` hashes the pin for these extras.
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
