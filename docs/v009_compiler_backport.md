# v0.0.9 compiler backport, December 24–28

The local base is `44e7f065fc`. I compared the first-parent history of the shared `upstream/main` ref through `c37feab7e7` with the pure-Cangjie compiler, using `git diff <merge>^1 <merge>` for each entry. The dates are Git committer dates. The requested !2647 is dated December 23 in this checkout. The two version bumps are included to account for the entire interval.

| PR | Merge | Disposition | Local result |
|---|---|---|---|
| !2613 | `c37feab7e7` | PORTED | Macro evaluation skips every component of a qualified annotation before consuming arguments and newlines. |
| !2593 | `6d384b7c33` | PORTED | Report a silent failed rematch of the selected variadic overload and check final packs for enum constructors with unbound type parameters. Preserve lexical generic parameters. |
| !2577 | `3f542e95b8` | PORTED | Mark direct imports before expanding macro re-exports. Visit each transitive macro once and emit shared ordinary dependencies once. |
| !2639 | `a27848f86d` | PORTED | Fix enum patterns, generic inference, CFunc signature resolution, recursive value layouts, default argument scope, static references and extension checks. See the breakdown below. |
| !2655 | `22ad583ae0` | NOT-APPLICABLE-WITH-REASON | Only changes CMake link options in the upstream C++ flatc sub-build. No schema, generated binding or wire-format change applies to packages/flatbuffers. |
| !2688 | `3a01f5b52d` | ALREADY-PRESENT | The local range pass uses operand-width APInt and ConstantRange operations, including wrapped subtraction. The remaining LLVM core and debugger changes have no corresponding local pass. |
| !2687 | `c5918b517f` | NOT-APPLICABLE-WITH-REASON | Upstream alpha.16 version metadata only. |
| !2654 | `063c5cde84` | PORTED | Unsized struct arguments and raw receiver copies use the runtime generic payload write barrier. Headered and derived sources already use the generic read barrier. |
| !2669 | `d2515723a9` | PORTED | Carry hidden defaults, check competing constraints, preserve inherited property mutability conflicts, clear extension origins before subclass checks and follow package-qualified lambda initializers. |
| !2679 | `667e8812bb` | PORTED | Preserve the enclosing macro across temporary string-interpolation calls. Nested fragments are transparent to parent lookup. |
| !2667 | `579bc23328` | PORTED | Diagnose missing static CFunc members once and mark the access invalid. |
| !2594 | `ee14701cc2` | PORTED | Reset a speculative lambda and synthesize its body again when Any or CType supplies no return context. Local Sema already replaces ideal literals eagerly and has no separate C++ extern-conversion entry point. |
| !2628 | `9f1dba4c8f` | PORTED | Check accessibility of implicit Resource calls in the binding's lexical context, including unsafe blocks. Share lookup with lowering and add English and Chinese diagnostics. |
| !2604 | `272ff30308` | PORTED | Resolve implicit zero-argument cleanup methods across bounds and report deprecation at distinct ranges for isClosed and close. |
| !2622 | `e271bd8a11` | PORTED | Stop inheritance traversal at cyclic aliases and check ThreadContext through resolved types. Keep earlier Sema fixes. |
| !2637 | `9ef1b49882` | PORTED | Reject inherited-field reads through parenthesized this in field initializers. Preserve existing receiver checks and direct dispatch of parenthesized super. |
| !2599 | `dfa806f7fe` | ALREADY-PRESENT | The CFunc lambda external-generic check and its static-member exceptions are covered by the earlier Sema port and source tests. |
| !2590 | `62de9d0dfd` | PORTED | Fix match lowering, guarded loop exits, generic function values, annotation initializer identity, sibling extension selection, constructor delegation and constant exception unwinding. See CHIR notes below. |
| !2651 | `17393dcecd` | NOT-APPLICABLE-WITH-REASON | The llvmPatch.diff delta is confined to LLDB. This repository builds compiler passes, with no LLDB fork. |
| !2650 | `afc48f54d8` | PORTED | Harden LLVM 23 escape analysis, generic subtype folding and return-slot forwarding. Core LLVM and LLDB patch hunks are outside this plugin. |
| !2649 | `3c7f02167e` | NOT-APPLICABLE-WITH-REASON | Upstream alpha.15 version metadata only. |
| !2647 | `f3a091cbee` | ALREADY-PRESENT | `4dc2b9b5ff` already emits inherited interface extension definitions, substitutes generic parent arguments and checks constraints in InterfaceExtensionDef. |

## Earlier ports and Sema coverage

The existing changes in `a47553d2f4` and `7e746241c2` cover VArray field writes, receiver reads in defaults, named variadic arguments followed by closures, expanded alias bounds, individual property accessors, mutable default setters, generic alias extensions, overload ranking with explicit arguments, enum and immutable property checks and sealed inheritance through aliases. The existing receiver work also covers parenthesized super calls and closure capture. The later local fix `069e3bf86f` rejects increments and decrements through parenthesized receivers. The integration test now checks those six errors separately from the four illegal mutating calls, with a valid mutable-method control.

The first-parent diffs place four changes sometimes grouped with !2669 in !2639. These are the checks for instantiated partial extension duplicates, mut methods on immutable structs, cross-module protected access from extensions and members redeclaring type parameters. The immutable struct check waits until all local extensions have been checked for interface implementations.

The other !2639 changes use enum constructor result types and exclude non-exhaustive patterns from irrefutable contexts. They propagate only direct extension bounds, partition branching inference constraints by shared variables, and check inherited index setters and resolved static references. Recursive value checks follow tuple and VArray elements and the generic arguments actually stored by value. CFunc processing resolves parenthesized aliases and checks substituted parameters. Cloning generic declarations for default arguments preserves lexical shadowing.

## CHIR and LLVM details

For !2590 the local translator already substitutes outer parameters from indirect parents and instantiates builtin extension interfaces in method lookup. The new local function wrapper captures an instantiated call without adding a receiver. The annotation initializer now uses the target's linkage name. Unreachable enum cases do not get a body. Nested for-in exits account for each crossed loop. Vtable generation uses the hierarchy's existing receiver binding and bound checks. Delegating constructors clear the initialization flag again on normal continuation. Explicit raises unwind to the caller's exceptional continuation. Interpreter failures from builtins remain fatal to constant evaluation.

The remaining !2590 changes were checked against the arena implementation. It evaluates casts before folding switch selectors, uses width-aware integer facts, and already hides devirtualized specializations. Its type analysis does not collect the upstream map of constant fields by declaring class. Redundant-load elimination does not overwrite a callback user's receiver context. Constant global reads use literal initializers. The function effect map does not propagate aggregate aliases through global initializer functions. There is no equivalent graph of synthetic global edges to update.

For !2650 the local LLVM pass now treats loop-carried objects as escaping in both PHI paths, bounds array traversal, handles zero strides and avoids truncating large GEP offsets. Subtype folding requires matching generic arguments and complete metadata. Return-slot forwarding checks capture and exceptional successors. Local comparisons already use dominance and non-negativity proofs. LLVM core Loads, LICM, IRCE, LoopIdiomRecognize and MemCpyOpt changes inside the upstream patch cannot be applied as edits to the standalone pass plugin. No external LLVM or SDK source was changed.

## Verification

The build used `CANGJIE_HOME=/root/cj_build/bench_v008/native_v008`, LLVM 23.1, and the pass archive rebuilt from this checkout. A fresh output directory was used for the final optimized compiler.

```sh
cjpm build -m packages/cjc --opt-level 2 -j 8 --target-dir /tmp/v009_bp_compiler/opt
```

Each full suite ran with `cjpm test -m packages/<module> -j 8 --no-color --no-progress` and a target directory under `/tmp/v009_bp_compiler`. The final results have zero failures and zero errors.

| Suite | Packages | Passed |
|---|---:|---:|
| sema | 12 | 327 |
| macro | 1 | 40 |
| parse | 1 | 190 |
| modules | 1 | 30 |
| chir | 6 | 950 |
| codegen | 1 | 481 |
| frontend | 1 | 119 |
| basic | 1 | 40 |
| flatbuffers | 1 | 32 |
| **Full suites** | **25** | **2,209** |

The additional `compiler_unittest` run used `--filter='UpstreamSemaFixesTest.*'`. All 52 selected cases passed. The filter excluded 469 unrelated cases. This brings the total to 2,261 executed Cangjie tests. The Basic tests check both localized catalogs, including the appended diagnostic. Existing diagnostic indices are unchanged.

### Reproductions and build notes

- Before the CFunc change a valid function alias produced “cfunc type must be a function type”. The optimized compiler now accepts it and rejects a substituted Unit parameter. Before the inheritance traversal guard the cyclic superclass test overflowed the stack. It now reports the A → B → A type cycle.
- The SDK pass plugin forwarded the return slot in both the captured-destination and unwind-observer cases and folded a mismatched generic subtype to true. The rebuilt plugin passes those regressions. The 13 LLVM FileCheck runs comprise five simple-opt checks, five partial escape checks, one subtype check and two range checks using the upstream !2688 fixtures. The pass retains the runtime check for a template-only interface without exact concrete metadata, including when the arguments happen to match.
- A development build exposed a bootstrap compiler collision between weak iterator specialization symbols in the driver and legality checker. The final variadic validation lives alongside call checking and tracks nested packs in one traversal. The two archives had disjoint iterator symbols in the final build. All 16 standalone compiler probes completed with the expected success or diagnostic exit code.
- An optimized executable used a local generic function value and called into a separately compiled package that uses a qualified generic function value. Linking against the requested v0.0.8 runtime required the existing `--runtime-abi=legacy-c` option on the smoke program and its libraries. That runtime lacks the default ABI's direct runtime symbols. The compiler build and package tests used their normal options.
