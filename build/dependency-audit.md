# SDK source audit for v0.0.9

The three remaining GitCode URLs in `build/`, `.github/` and `tests/sdk_build/` are
`repos.javaInterop`, `repos.bounds` and `repos.flatbuffers` in [pins.json](pins.json).
`setup.mjs sources` fetches each by commit through `lib/download.mjs`.
`ci.mjs` lists all three in `REQUIRED_REPOS`.

## bounds

- Only Prepare's native LLVM build and LLVM shards fetch `repos.bounds`.
  The pinned compiler (`29652e3e6f`) needs it for the full CJC/CJDB build.
  `build-llvm.mjs` stages the checkout at `third_party/boundscheck`.
  Keep the required pin and the LLVM component hash until that compiler changes.
- The compiler also attempts a GitCode clone during AST-only configuration.
  CMake skips the clone when `third_party/boundscheck` exists, so
  `compiler/cross-ast.mjs` puts empty placeholder sources there in a private
  compiler copy. Cross stdlib builds request only `cangjie-ast-support`, which
  compiles none of them. Drop the placeholders when the compiler drops the rules.
- Host SDK assembly takes the debugger's shared library from the native
  compiler install when present. Windows also keeps the compiler's copy in
  `third_party/llvm/bin`. Runtime staging excludes old seed copies.
- Runtime, stdlib and cross component hashes omit the pin. Bootstrap, host
  shards and cross builds fetch `std,pcre2` and target-specific inputs, plus
  `cjcjRuntime` when rebuilding the runtime. Neither the CMake nor the manual
  WASI builder needs external sources for checked buffer operations.

## Standard libraries and runtime

`repos.std` and `repos.stdx` check out directly to `std/` and `stdx/` under
`--sources`. The std manifest, build scripts, CMake project and `libs/std/`
share that project root. All targets build their runtime from `cjcjRuntime`;
the seed SDK supplies bootstrap binaries and public headers.

Prepare takes both Linux GC probes from `cjcj-runtime/tests/gc_unit/`.
The rebuilt runtime supplies `runtime/include/Cangjie.h`. `repos.runtime`
only preserves `runtime.ref` for cache keys and artifact verification; no
workflow checks it out. LLVM tracks its own `CangjieRuntimeLayout.h`.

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
