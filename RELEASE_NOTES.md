# Release notes

## v0.0.9

### Highlights

**Compiler Plugin System (`cjcj.plugin`, `@CompilerPlugin`, `cjpm.toml [compiler-plugins]`)**
- Full Stage-2 compiler plugin authoring & execution pipeline with native `.so`/`.dylib`/`.dll` and Wasm plugin hosts (persistent framed Wasm host: **6.64x** faster plugin round-trips).
- Declare compiler plugins directly in `cjpm.toml` under `[compiler-plugins]` with `LSPServer` live plugin diagnostics and QuickFix integration.

**Compiler Performance & Pipeline Parallelization (~20–24% faster `-O2` self-host builds)**
- **Frontend & Sema**: Pruned impossible overload conflicts in `InstantiatedChecker`, reachable-key generic substitution, single-target `TypeManager` fast path (`InternType` calls -20.5% to -25.4%); parallelized `InstantiatedChecker` (-37.7% / -32.1% inheritance time), `PostTypeCheck` legality, `ParallelBodies` scheduling (+194/+50 bodies off serial fallback), `DesugarAfterSema` (-19.5% / -15.4%), `DesugarAfterInstantiation`, and parallel `.cjo` declaration-header decoding.
- **CHIR & AST-to-CHIR**: Iterative Tarjan loop classification for inline priority, parallel SCC escape analysis, deferred mono alias overlap + shared AST size estimation (-23.8% / -19.7% A2C), and parallel call-graph wave inlining.
- **CodeGen & LLVM 23 Passes**: Branch-heavy & large-function CGU cost weighting in `CHIRSplitter` (-8.11% CodeGen, -11.7% peak RSS on `sema`), loop write-set caching in `CJFinalFieldCSE` (**73.4x** faster), sparse frame state in `CJWasmRoots`, and dominance-checked PHI-edge rematerialization in `CJRewriteStatepoint`.

**Pure-Cangjie Runtime (`cjcj-runtime`) & Standard Library (`cangjie-runtime`)**
- **ZGC Marking**: Slimmed small-page `ZMarkStats` to 3 words (eliminating hot-path register spill and redundant alignment) and unlocked the full helper worker pool during major mark (**1.36x** faster `mark` workload, -9.45% mark-path instructions).
- **Standard Library**: Split SwissTable `HashMap` (up to **3.81x** faster), 8-stripe + 64-slot TLS regex cache and capture-free fast match (up to **8.5x** faster), owned `ArrayList` operations (-12.6% to -84.4%), doubling `String`/`StringBuilder` repeat (up to **31x** faster), and self-contained `checked_buffer.h` removing external `libboundscheck` dependency.

**Toolchain & LSP (`cjcj-tools`)**
- Non-blocking versioned `LSPServer` snapshots with validated project-graph reuse, per-file occurrence indexing, accelerated UTF-16 mapping, bounded macro cache eviction, and clean `didClose` teardown (Hover **-99.99%**, Completion **-99.98%** under heavy macro editing; edit-to-diagnostics **-16.3%**, 105-edit macro storm definition accuracy **105/105**).
- `cjlint` modern syntax alignment and full Wasm P2/P3 packaging inside the unified Wasm SDK.

**Upstream Backports (synced through 2026-12-28 / `1.3.0-alpha.16+`)**
- **Compiler (`cangjie_compiler`)**: 15 upstream PRs ported across Sema, CHIR, LLVM 23 passes, CodeGen, Macro, Modules, and diagnostics (see `docs/v009_compiler_backport.md`).
- **Pure-Cangjie Runtime (`cangjie_runtime/runtime/`)**: All 35 upstream runtime PRs audited; 13 applicable reflection, GC rooting, generic constraint, mTable concurrency, and scheduler fixes ported (see `cjcj-runtime/docs/v009_runtime_audit.md`).
- **Standard Library (`cangjie_runtime/stdlib/`)**: All 209 upstream stdlib PRs audited; 14 applicable correctness and security fixes ported (`std.sort` NaN/CME, `CLOEXEC`, Windows handle whitelist, `ArrayList` iterator order, `ConcurrentHashMap` backoff, lenient UTF-8 console, etc.).
- **Tools (`cangjie_tools`)**: All 41 upstream tools PRs audited; 11 applicable fixes ported across `cjfmt`, `cjlint`, `cjpm`, `cjprof`, and `lsp`.

---

## v0.0.8

- Pure-Cangjie runtime (`cjcj-runtime`) full-platform cutover with native Cangjie inline assembly (`@GlobalAsm` / `asm`), direct Cangjie ABI, unified Wasm P1/P2/P3 + JS SDK packaging, and LLVM 23 pass plugin pipeline.
- Initial compiler & tools i18n (`zh`/`en`), `cjpm` / `cjlint` / `LSPServer` modernization, and standard library initial performance wave.

---

## v0.0.2

### Known limitations

**cjdb requires a system Python 3.11**

`cjdb` links against `libpython3.11.so.1.0`, which the SDK does not ship. Install
python3.11 (or a distribution package providing that shared library) before using
the debugger; the rest of the toolchain does not depend on it.
