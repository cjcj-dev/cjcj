PROGRESS=DONE · verdict=Local mode is implemented in cjcj and the latest upstream fixes expose actionable gaps · LANE=opt_003_cjcj
DELIVERY_REF=none|no-code|read-only source audit and uncommitted report
SIDE_EFFECT: Fetched official origin refs in the compiler checkout and wrote this report.
ROLE=explore
EVIDENCE=/root/cj_build/worktrees/opt_003_cjcj/docs/UPSTREAM_LOCAL_MODE_AND_OPT_AUDIT.md

# Upstream local mode and optimization audit for 0.0.3

## Revisions and method

| Tree | Revision | Date and role |
| --- | --- | --- |
| Official Cangjie main | `1f6c947e213534907bcf5a5e46bc748ac3bb3951` | 2026-12-16 09:59:32 +0800, fresh `origin/main` |
| Official modal development branch | `58c13c7e3d064f35ca39ea7c415035182d2fda2f` | 2026-11-05 22:12:42 +0800, fresh `origin/feature/modal-type` |
| Cached official main before fetch | `7af20a986e06438bc7aa15dafed3d02d0fdabf21` | 2026-11-12 12:48:49 +0800, still recorded as `upstream/main` |
| C++ compiler checkout HEAD | `367d9ca8845ba8ef5fd9c17ea983c9692e303f62` | Author 2026-08-07 00:06:10, committer 2026-09-24 21:07:58 +0800, local CJDB build changes atop `174db8f4` |
| cjcj comparison HEAD | `5de8f16f54b4995624d3352b979ba0e8164102c2` | 2026-12-16 13:39:45 +0800, `feat/003-opt-architecture` |
| Pinned cjcj LLVM | `d1c12cabc91811299e349ebc72abd8d8f220f8dc` | 2026-12-16 00:10:18 +0800, read from the object in `/root/cj_build/llvm_rebase` |
| Pinned cjcj runtime | `9f55bb73846e7406a5d043504c8f72f034d59a2e` | 2026-12-16 03:59:59 +0800, read from the object in `/root/cj_build/cangjie_runtime` |

`git remote -v` showed that both `origin` and `upstream` use `https://gitcode.com/Cangjie/cangjie_compiler.git`. The other compiler checkout remotes are the GitHub `CangjieFork` and `cjcj-dev` forks. `git log -n 20 --oneline` on the checkout starts with `367d9ca8`, `1379951a`, `174db8f4`. The explicit `git fetch --no-tags origin '+refs/heads/main:refs/remotes/origin/main' '+refs/heads/feature/modal-type:refs/remotes/origin/feature/modal-type'` succeeded and reported a forced update from stale `origin/main` `7b41219e` and a new tracking ref for the modal branch. All main line anchors below use the fetched hash. The feature branch has 91 commits outside main ancestry, including development history subsequently represented by the main feature changes. Its history is included for provenance.

The recent optimization window runs from the checkout's upstream base `174db8f4` through fetched main. The lifetime and local-mode review also covers the original feature, the modal branch, older mechanisms still present in the latest source, and the LLVM patch shipped in the compiler repo. I compared the relevant code paths by line and followed their callers and consumers through the C++ compiler, Arena CHIR, Cangjie CodeGen, wire formats and pinned dependencies where relevant. This is a source audit. No compiler tests, runtime tests or benchmarks were run. Patch-presence observations are tied to the package pins in `build/pins.json:4–12`. **Done** means matching behavior for the named slice by source inspection. **Partial** means a mechanism exists with a specific difference or a remaining fixture comparison. **Missing** means the named implementation or wiring is absent at the audited revision. Effort is relative and assumes the existing Arena architecture.

## Local mode, lifetime and allocation alignment

Upstream modal values use `NONE`, `MAYBE`, and `MUST`. Source spells these `@~local`, `@local?`, and `@local!`. `local` is read contextually in the mode specifier. `exclave` runs in the caller's allocation region, and `demode` marks a heap-valued member of a possibly regional object. Static mode, Copyable data, and the physical owner of a write each affect lowering.

| Feature | Upstream file:line | cjcj status | Backport effort |
| --- | --- | --- | --- |
| Experimental CLI and mode parsing | `include/cangjie/Option/Options.inc:354`, `:643`, `src/Option/OptionAction.cpp:1115`, `src/Parse/ParseType.cpp:355` | **Done** for core options and syntax. `packages/option/src/Options.cj:579`, `Option.cj:365`, `packages/parse/src/ParseType.cj:59` and `:84` implement it. Keep cjcj's target policy below. | None for core |
| Contextual tokens, adjacency, postfix and restricted type slots | `include/cangjie/Lex/Token.h:178`, `src/Lex/Lexer.cpp:313`, `src/Parse/ParseType.cpp:379`, `:455`, `src/Parse/ParseExpr.cpp:1058` | **Partial**. Main source syntax is present in `packages/lex/src/Tokens.cj:343`, `packages/parse/src/ParseModifiers.cj:17`, `ParseType.cj:42`, `:59`, `:84`, `ParseExpr.cj:417`, `BackportLocalParse1129_test.cj:16`. Macro-expanded adjacency already has focused fixtures in `packages/macro/src/BackportModalMacro1129_test.cj:12` and normalization in `MacroCommon.cj:176`. Check the late composition grammar cases from `5a3bd3f9`. | Small |
| AST modal types and exclave nodes | `include/cangjie/AST/ModalInfo.h:21`, `include/cangjie/AST/Node.h:3301` | **Done** for core representation. `packages/ast/src/ASTModalInfo.cj:3`, `ExprNodes.cj:610`, and CHIR conversion in `packages/chir/src/CHIRModalInfo.cj:70`. | None for core |
| CJO modal declaration flags and wire compatibility | `doc/release_notes/local_mode.md:1`, `src/Modules/ASTSerialization/ASTLoader.cpp:1213`, `ASTWriter.cpp:1518`, `cangjie_compiler/schema/CjoFormat.fbs:642` | **Partial**. Loader/writer persist exclave and demode at `packages/modules/src/CjoDeclLoader.cj:593`, `:744`, `CjoDeclWriter.cj:284`, `:461`. The feature note records the original 0.2.0 transition. Current upstream `include/cangjie/Modules/CjoVersion.h:151–156` reports 0.3.2, while cjcj `packages/modules/src/CjoVersion.cj:8–13` reports 2.2.0. Preserve cjcj's existing format handling and verify actual producer/consumer combinations, imported Copyable, generic modes, and macro serialization separately. | Medium |
| Modal macro AST serialization | `cangjie_compiler/schema/StdAstFormat.fbs:24`, `:403`, `:545`, `src/Macro/ExprSerialization.cpp:402`, `src/Macro/NodeSerialization.cpp:414` | **Missing** for upstream modal type, explicit receiver mode and exclave node payloads in the macro AST writer. `packages/macro/src/NodeSerialization.cj:493`, `:1701` serialize ordinary type and expression nodes without the matching modal fields or exclave dispatch. cjcj has macro token spacing and CJO exclave support at `packages/macro/src/MacroCommon.cj:176` and `packages/modules/src/CjoExprLoader.cj:124`. | Medium |
| Modal mangling, demangling and export IDs | `src/Mangle/BaseMangler.cpp:175`, `:632`, `:1085`, `demangler/Demangler.cpp:681` | **Done** for mode-encoded receiver, function and return signatures and property disambiguation. `packages/mangle/src/BaseMangler.cj:7`, `:712`, `:722`, `:1290`, `Demangler.cj:1162`, `Demangle_test.cj:56` cover these surfaces. | None for core |
| Hide experimental declarations for ordinary CJO consumers | `include/cangjie/AST/AttributePack.h:797`, `src/Modules/ASTSerialization/ASTLoader.cpp:610`, `:1409`, `ExprLoader.cpp:376` | **Missing** for the upstream `EXPERIMENT_ONLY` marker and its scoped import filter. Existing target diagnostics and AST modal decoding are positive controls in `packages/frontend/src/CodeGenBridge.cj:475` and `packages/modules/src/CjoDeclLoader.cj:593`. | Medium |
| Modal applicability, overloads and inheritance | `src/Sema/TypeCheckModal.cpp:379`, `:1671`, `:1732`, `src/Parse/ParserModifierRules.cpp:154` | **Partial**. Region-origin and modal checks in `packages/sema/src/TypeCheckExpr/LocalModeAnalysis.cj:193`, `:321`, `:382`, `:476`. Early filtering in `packages/sema/src/TypeCheckCall.cj:1341`, default inheritance in `InheritanceChecker/StructInheritanceChecker.cj:53`. Latest composition rules, contextual interfaces, first-class function references and overload/default edge cases need fixtures. | Medium |
| Copyable representation and lifetime diagnostics | `src/Sema/TypeCheckModal.cpp:147`, `:407`, `:598`, `:667`, `:853`, `:1199`, `:1251`, `:1285` | **Partial**. `packages/sema/src/TypeManager.cj:4298`, `TypeCheckExpr/LocalModeAnalysis.cj:193`, `:279`, `:499`, `:531` provide Copyable queries, origin flow, and store/field checks. Compare default helpers, tuple and VArray projections, spawn, mixed returns, ObjC/Java boundary rules and capture cases as a behavior matrix. | Medium |
| Borrow-like FFI inout and capture boundaries | `src/Sema/FFI/CFFICheck.cpp:271`, `src/CHIR/Checker/CHIRChecker.cpp:3273`, `:3329`, `src/Sema/TypeCheckModal.cpp:598`, `:629`, `:853` | **Partial**. cjcj has FFI inout legality, including `packages/sema/src/TypeCheckAccess.cj:595`, `packages/chir/src/ChirArenaVerifier.cj:303` and RLE invalidation. `packages/sema/src/TypeCheckExpr/LocalModeAnalysis.cj:358`, `:376`, `:629` handles exclave, nested closures and defaults. In the inspected modal visitor, the spawn reference check has no upstream-style dedicated producer and consumer for outer non-Copyable maybe-local parameters, implicit receiver and local functions. Validate the full spawn/default matrix. | Medium |
| Explicit exclave, lambda isolation and function entry/exit structure | `src/Sema/TypeCheckModal.cpp:936`, `:951`, `:1040`, `src/CHIR/AST2CHIR/TranslateASTNode/TranslateExclaveExpr.cpp:40`, `src/CHIR/Transformation/SetMemRegion.cpp:33`, `:188` | **Done** for explicit AST/CHIR forms and nested lambda isolation. `packages/sema/src/TypeCheckExpr/LocalModeAnalysis.cj:67`, `:95`, `packages/chir/src/translate/TranslatorException.cj:118`, `TranslatorDecl.cj:695`, and `packages/chir/src/opt/ArenaCanonPasses.cj:849`, `:858`, `:967`. Return normalization and verifier parity are tracked below. | None for core |
| Copyable-to-local return conversion in the caller's region | `src/Sema/TypeCheckModal.cpp:42`, `:71`, `:101`, `:141`, `:791`, `src/Sema/TypeChecker.cpp:2153` | **Missing** for the December `77fb1503` insertion of compiler-generated exclaves. `packages/sema/src/TypeCheckExpr/LocalModeAnalysis.cj:244`, `:258` already unwraps and validates returns. It does not perform the two-stage rewrite that evaluates once before region close and inserts Some/interface boxing inside the caller's region. | Medium |
| Function/lambda region discovery and marker insertion | `src/CHIR/Transformation/SetMemRegion.cpp:143`, `:165`, `:188`, `:209`, `:219`, `src/CHIR/CHIR.cpp:650` | **Partial**. The main pass runs in `packages/chir/src/opt/ChirPassManager.cj:44`. `ArenaCanonPasses.cj:821`, `:876`, `:900`, `:926`, `:957` cover region-requiring calls/defaults, lambda chains, arrays, enum, box and literal cases. Match the upstream Nothing-source Box exclusion at `:222` and test returns solely inside exclaves, synthetic wrappers, and exception edges after CFG rewrites. | Medium |
| Region-specific CHIR validation | `src/CHIR/Checker/CHIRChecker.cpp:1773`, `:1845`, `:3503` | **Partial**. `packages/chir/src/ChirArenaVerifier.cj:220`, `:250` knows expression shape, and `packages/chir/src/opt/ArenaRulesCleanup.cj:196`, `:208` handles region-aware exit cleanup. A matching post-transform verifier for marker and owning-scope invariants is a distinct gap. | Medium |
| Modal closure capture and forwarding wrappers | `src/CHIR/Transformation/ClosureConversion.cpp`, `src/CHIR/Transformation/GenerateVTable/WrapMutFunc.cpp`, `WrapVirtualFunc.cpp` | **Partial**. `packages/chir/src/opt/ArenaClosureConversion.cj:1035`, `:1141`, `:3215`, `ArenaCanonPasses.cj:778`, `:900` and `packages/compiler_unittest/src/LocalCaptureSource_test.cj` cover native machinery and capture typing. Audit class/lambda env allocation and mut/virtual/default wrappers against late changes with the actual lowered modes. | Medium |
| Local native objects, arrays, region boundaries and target diagnostics | `src/CodeGen/Base/ExprDispatcher/OtherExprDispatcher.cpp:436`, `src/CodeGen/CJNative/CJNativeIRBuilder.cpp:1437`, `third_party/llvmPatch.diff` local array invoke test | **Done** for basic lowering and cjcj's policy of supporting every non-Wasm target. `packages/codegen/src/IRBuilderMemory.cj:731`, `:745`, `:760`, `OtherExprDispatcher.cj:18`, `packages/chir/src/ArenaRuntimeChecks.cj:298`, `:358`, `packages/option/src/Option.cj:370`. Pinned LLVM has `local_array_invoke.ll` and commit `d7f39fb93946`. | None for this scope |
| Local literal materialization and state | `src/CodeGen/Base/ExprDispatcher/ConstantExprDispatcher.cpp:55`, `src/CodeGen/CJNative/CJNativeIRBuilder.cpp:1575`, `:2305` | **Done** for local String backing allocation in cjcj, including per-byte element GEP from `687a61416d`. `packages/codegen/src/IRBuilderArithmetic.cj:209` selects it and `IRBuilderAggregate.cj:587` emits it. `IRBuilderGC.cj:1170` handles address materialization of the resulting SSA aggregate. TypeInfo masking decisions are listed in the optimization table. | None for basic literal lowering |
| RawArray scalar/ref/generic writes and initialization | `src/CodeGen/Utils/ModalWrite.cpp:119`, `src/CodeGen/CJNative/CJNativeIntrinsicsCall.cpp:271`, `CJNativeIRBuilder.cpp:1487`, `:1739` | **Partial**. `packages/codegen/src/IRBuilderArray.cj:354`, `:362`, `:492` already uses the array's region for write paths. Reference-bearing aggregates still hit ordinary aggregate emission. Verify both indexed stores and literal/repeated/content initialization. | Small after aggregate ABI |
| Physical owner and demode classification | `src/CodeGen/Utils/ModalWrite.cpp:109`, `:147`, `:180`, `:209` | **Partial**. `packages/codegen/src/ModalWrite.cj:27–50` advances the owner for every nested nominal member, including inline layouts. Upstream changes the physical owner only on a reference hop. cjcj also returns ordinary for a nonmodal final value in the general path, where upstream selects demode for a regional physical owner. | Medium |
| Modal aggregate write intrinsic and lowering | `src/CodeGen/CJNative/CJNativeIRBuilder.cpp:621`, `:876`, `:1489`, `third_party/llvmPatch.diff:37132`, `:44906` | **Missing**. `packages/codegen/src/IRBuilderGC.cj:1199`, `:1249` emits ordinary `llvm.cj.gcwrite.struct` and has no write-kind parameter. The compiler gate in `packages/chir/src/ArenaRuntimeChecks.cj:298` has no struct entry and the pinned LLVM has no corresponding intrinsic. The positive control is its `llvm/lib/Transforms/Scalar/CJRuntimeLowering.cpp:161–164` mapping for modal ref/generic and demode ref writes. Runtime pin already contains `runtime/src/CompilerCalls.cpp:2715` and the exported declaration at `CompilerCalls.h:191`. | Large across CodeGen and LLVM |
| Box allocation from result mode, enum constructors, and payload barriers | `src/CHIR/Transformation/SetMemRegion.cpp:219`, `src/CodeGen/Base/TupleExprImpl.cpp:119`, `:148`, `:190`, `src/CodeGen/Base/TypeCastImpl.cpp:574`, `:630`, `src/CodeGen/CJNative/CJNativeIRBuilder.cpp:138` | **Partial**. `packages/codegen/src/IRBuilderMemory.cj:830`, `:843`, `:853` has a source-type-selected local allocation and ordinary payload paths. `TypeCastImpl.cj:124`, `:139`, `:167`, `:256` and `TupleExprImpl.cj:201` expose default/source-driven allocation paths. Some enum payload writes already use region kind at `TupleExprImpl.cj:309`, `:326`. Match target/result mode and propagate it into generic, struct-this, ref and aggregate initialization. | Large with aggregate ABI |
| Mutating invoke unbox/write-back and debug-call rewrites | `src/CodeGen/Base/InvokeImpl.cpp:106`, `:114`, `src/CodeGen/CJNative/EmitPackageIR.cpp:577`, `:616`. Deltas `5f5c8d0b`, `a23f43cc`. | **Missing** for the named late repairs. `packages/codegen/src/InvokeImpl.cj:39`, `:145`, `:162` loses the region operand in the write-back. `packages/codegen/src/EmitPackageIR.cj:834`, `:838`, `:898` similarly use ordinary aggregate writes for receiver copy/write-back. Test both optimized and debug pipelines. | Medium, after barrier changes |
| Checked modal float-to-integer cast | `src/CodeGen/Base/TypeCastImpl.cpp:91` (`af944b60`), throwing path | **Done**. `packages/codegen/src/TypeCastImpl.cj:59`, `:814` keys bounds by data kind and target width. Present as `3deb5d56b4`. | None |
| Borrow checking, lifetime and ownership model | `src/Sema/TypeCheckModal.cpp:407`, `:598`, `:791`, `src/CHIR/Transformation/SetMemRegion.cpp:143`, `third_party/llvmPatch.diff:38113` | **Done** for the existence of modal lifetime checks and region lowering. The audited upstream CHIR pipeline has no standalone borrow checker, move-only ownership IR or general CHIR allocation escape pass. Upstream `Copyable` checking, GC region ownership and LLVM local storage lifetimes are the mechanisms in scope. cjcj counterparts are `LocalModeAnalysis.cj:193`, `ArenaCanonPasses.cj:767` and pinned LLVM PEA. | General CHIR EA is new work |

### What the LocalLoweringTarget tests establish

`packages/codegen/src/LocalLoweringTarget_test.cj` constructs a real `CGModule` and invokes `IRBuilder2.AllocateArray` or the `CJ_MCC_StartLocalRegion` call. Its cases cover Wasm rejection, ordinary Wasm allocation, a Wasm region boundary, and acceptance on Linux, Android and OHOS, Darwin, iOS and Windows targets. The symbol fixture `SymbolSetIsExactlyLocalLowering` checks modal ref and demode ref intrinsics as well as ordinary allocation/barrier controls. Frontend and CLI coverage is in `packages/frontend/src/LocalLoweringDiagnostics_test.cj` and `packages/cjc/src/LocalLoweringDiagnostics_test.cj`. The ABI test at `packages/chir/src/opt/ArenaPhase5B_test.cj:607` covers CHIR marker insertion for modal calls.

These are emission and diagnostic fixtures. The helper's catch-all exception path at `:56` records `other` in the log at `:65`, while the positive cases assert only rejection and report counts. For the 0.0.3 tests, make success fixtures assert successful emission and the emitted intrinsic or runtime call. Add positive and negative fixtures for the new aggregate barrier, mutating invoke and return ownership. Keep the target policy independent of whether a particular optimized program's local allocations disappear.

## Escape analysis, stack promotion and SROA

| Feature | Upstream file:line | cjcj status | Backport effort |
| --- | --- | --- | --- |
| LLVM CGSCC partial escape analysis, interprocedural facts and stack rewrite | `third_party/llvmPatch.diff:56094`, `:61967`, `:65085`, `:66296` | **Done** for the existing mechanism. Pinned LLVM runs it via `llvm/lib/Passes/PassBuilderPipelines.cpp:902`, `:962`, `:1867`. `llvm/lib/Transforms/IPO/CJPartialEscapeAnalysis.cpp:1137`, `:1357`, `:552`, `:3604` show summary recording, call propagation, an alloca rewrite and allocation selection. Pinned source includes opaque-pointer, Wasm layout and liveness adaptations. | Reuse and measure |
| PEA across repeated CGSCC visits | `third_party/llvmPatch.diff:63402`, `:116337` (`c942f652`) | **Missing** for the upstream recognition of already promoted allocas as allocation locations. Pinned `CJPartialEscapeAnalysis.cpp:977` recognizes eligible calls only, despite creating marked allocas at `:574`. This affects propagation for objects stored into fields of an allocation promoted in an earlier round. | Medium, priority before promotion expansion |
| Finalizable objects in PEA | `third_party/llvmPatch.diff:62512`, `:66075` | **Missing** for the upstream guarded finalizer-promotion path. Pinned `CJPartialEscapeAnalysis.cpp:3604` conservatively marks known finalizable allocations as escaping. Upstream gates on an option, known nonthrowing finalizer, personality and CFG/loop conditions. Preserve heap fallback until destruction timing and unwind equivalence are established. | Large, defer from initial transform |
| Region finalizer deregistration and machine stack-pointer tracking | `third_party/llvmPatch.diff:55813`, `:81482`, `:52348` | **Done** for the pinned mechanisms. `llvm/lib/Passes/PassBuilder.cpp:1218` schedules the finalizer pass before safepoint rewriting, `llvm/lib/Transforms/Scalar/CJInsertRemoveLocalFinalizer.cpp:266` handles edges, and `llvm/lib/CodeGen/TargetPassConfig.cpp:1237` schedules stack-pointer insertion. Runtime pin has both lifetime registry entry points at `runtime/src/CompilerCalls.cpp:3152`, `:3162`. This register/deregister support is distinct from the optional finalizer-promotion producer above. | None for existing passes |
| Stack-pointee liveness and per-lifetime-root initialization | `third_party/llvmPatch.diff`, historical commits `61027449` and `07ecb544` | **Partial**. Pinned LLVM has `796cb5ef46fc`, the two `stack_object_pointee*` fixtures, and `7ceecb0a1f61` for initialization before safepoints. Validate multiple lifetime markers and promoted-reference liveness against current upstream IR fixtures using the native AS1 path. | Medium |
| Slot-aware GC stack zeroing elimination | `third_party/llvmPatch.diff:77748`, `:77796`, `:123022` (`c942f652`) | **Missing**. Pinned `llvm/lib/Transforms/Scalar/CJGCLiveAnalysis.cpp:303–349` uses whole-alloca definitions and postdominance with specific exclusions. Upstream deletes an initializer only after proven coverage of each GC slot before any relevant read or safepoint. Its three new fixtures are absent from the pin. | Medium, priority before broader SROA |
| Ordinary LLVM SROA and Cangjie-aware handling | `third_party/llvmPatch.diff:55998`, `:56140`, `:94524` | **Done** for LLVM pipeline integration. Pinned LLVM `llvm/lib/Passes/PassBuilderPipelines.cpp:327`, `:426`, `:1028` runs SROA. This works on eligible lowered stack storage, including storage created by earlier transforms subject to pipeline placement. Review Cangjie layout metadata and statepoint behavior for additional promoted aggregates. | Reuse and verify |
| General CHIR EA, stack promotion and SROA | `src/Option/Option.cpp:241`, `:245`, `include/cangjie/Option/Options.inc:437`, `src/CHIR/CHIR.cpp:630–645` | **Missing** as runnable general Arena CHIR transforms. Upstream exposes CHIR SROA/EA toggles and selects them at O2, but the checked main pipeline has no corresponding general pass. cjcj also parses SROA at `packages/option/src/Options.cj:321` and selects it in `Option.cj:848`, with no SROA consumer in `packages/frontend/src/CodeGenBridge.cj:400–465`. Arena unused-allocation removal at `packages/chir/src/opt/ArenaUselessAllocateElimination.cj:23` and typed single-use box/unbox folding at `ArenaSmallOpts.cj:615` are already present. | Large enhancement |

Runtime region allocation uses a frame as an owner and executes region start, end and local-object entry points. The storage is managed by the local-region runtime, so a region-owned identity may be visible to a caller, to nested calls, or to region and GC machinery. Even a proven `@local!` value can live in the caller's region via exclave, can carry heap references, and may need runtime edges and cleanup. The cjcj pin's PEA allocation recognizer at `CJPartialEscapeAnalysis.cpp:227` handles ordinary object and array allocation entry points. Its existence does not promote local-region runtime calls. [Runtime source at the pinned revision](https://github.com/cjcj-dev/cangjie-runtime/blob/9f55bb73846e7406a5d043504c8f72f034d59a2e/runtime/src/CompilerCalls.cpp#L3137).

Local mode can reduce the cost of inferred escape analysis by seeding provenance. A checked `@~local` reference excludes local-region ownership in the language contract. A checked `@local!` allocation has region provenance, and `@local?` joins the possible storage domains. Track **which** region, the physical owner and whether the reference or its contents flow to an outer scope. An exclave result belongs to a caller-supplied region. Treat it as a caller-visible sink for callee-frame promotion. Mode can prune impossible edges when the producer and consumer preserve the checked contract. It cannot alone prove that a callee retains nothing, that two references do not alias, or that values die before an iteration, handler or safepoint.

A Go-style Arena analysis can build a per-function location graph over allocation results, parameters, captures, stores, projections, aggregates and call results. Propagate escape to returns, heap/global stores, captured or asynchronous state, FFI, unknown virtual targets and longer-lived regions. Record bounded parameter-to-result, parameter-to-heap and parameter-to-parameter/field effects, with conservative widening or opaque-call defaults. Use bottom-up SCC processing and iterate recursion to a fixed point. Go's implementation supplies the weighted flow and compact exported-summary model. Field sensitivity for known CHIR layouts is an additional choice that can enable SROA when just one field flows out. [Go escape analysis](https://go.dev/src/cmd/compile/internal/escape/escape.go), [Go location graph and solver](https://go.dev/src/cmd/compile/internal/escape/graph.go).

Swift's `AllocBoxToStack` is the model for treating capture boxes as distinct candidates. Prove the box and address uses stay within the caller or a proven nonescaping closure and account for copies and destruction. The historical Swift `StackPromotion` pass adds a separate transform for class allocations, derives a use/lifetime frontier and checks stack nesting. In cjcj, use CHIR/GC-specific placement after proof, preserving exception and early-return edges, loop iteration identity and GC layout. Runtime region exit and finalizer calls carry language/runtime behavior and cannot be represented solely as LLVM lifetime hints. [Swift 6.2 AllocBoxToStack source](https://raw.githubusercontent.com/swiftlang/swift/swift-6.2-RELEASE/lib/SILOptimizer/Transforms/AllocBoxToStack.cpp), [Swift StackPromotion source](https://fuchsia.googlesource.com/third_party/swift/+/b6077176eedfbadad7cbab45f7ad11b5fe5c0bca/lib/SILOptimizer/Transforms/StackPromotion.cpp).

Lower fixed-layout, nonescaping boxes and value aggregates first. Use typed storage and layout metadata, initialize managed slots before the first possible safepoint, and keep the closure, EH and GC views consistent. Scalarize field-only loads/stores and projections into SSA with join values and preserve aggregate forms when full-width copies, aliases, runtime identity, dynamic layouts, unknown unboxing or unwinding require them. LLVM SROA can consume eligible allocas that survive CHIR scalarization. Region erasure is a separate proof after every region-requiring operation is removed or rewritten and no nested call, finalizer, boundary or observable registry effect needs it. [LLVM SROA implementation](https://llvm.org/doxygen/SROA_8cpp_source.html).

## Other optimization candidates and existing equivalents

| Feature | Upstream file:line | cjcj status | Backport effort |
| --- | --- | --- | --- |
| ArrayList and iterator constant-start specialization | `src/CHIR/CHIR.cpp:429`, `:634`, `src/CHIR/Optimization/ArrayListConstStartOpt.cpp:215` | **Done** for the specialization. `packages/frontend/src/CodeGenBridge.cj:402` schedules `packages/chir/src/opt/ArenaSmallOpts.cj:40`, whose whitelist inlines matching Array accessors and rewrites a proven `myData.start` at `:76–104`. The legacy pass was replaced by Arena wiring in `c19f71ff60`. | None |
| Cached instantiated vtable ancestors | `src/CHIR/Transformation/GenerateVTable/VTableGenerator.cpp:215` (`310461bb`) | **Partial**. `packages/chir/src/opt/ArenaVTable.cj:913` calls `packages/chir/src/ArenaTypeQueries.cj:684` to rebuild an ancestor vector. cjcj already caches elsewhere in its devirtualization path. The repeated vtable build query is the candidate, with mode and specialization included in the key. | Small/medium |
| Interface debug-type reuse and class member type vector reuse | `src/CodeGen/DIBuilder.cpp:564`, `src/CodeGen/CJNative/CJNativeDIBuilder.cpp:114` (`aa135e31`) | **Partial**. cjcj already caches DI types and declaration metadata. `packages/codegen/src/DIBuilder.cj:722` still keys on the dereferenced type ID, so the modal-interface graph can be duplicated. Compare qualified and editable views and retain distinct debug fields where needed. | Small |
| Skip redundant TypeInfo state mask for provably non-local values | `src/CodeGen/CJNative/CJNativeIRBuilder.cpp:2305`, `:2316` (`06b73039`) | **Partial** by backend design. `packages/codegen/src/IRBuilderTypeInfo.cj:529` delegates header handling to native AS1 lowering and has no `mayBeLocal` parameter. Inspect object loads post-LLVM lowering before deciding if the same mask survives, and use backend provenance if there is a measured gap. | Small investigation |
| Complete root-package match for trusted class size | `src/CodeGen/Utils/CGUtils.cpp:631`, `src/Utils/Utils.cpp:199` (`1bb4fad9`) | **Partial**, with a concrete incorrect predicate. `packages/codegen/src/CGUtils.cj:493–516` returns true when either matched prefix ends, so `foo` and `foobar` can be treated as the same root. `IRBuilderMemory.cj:752` consumes the result. Reuse a shared quote-/module-aware root predicate for extension definitions and class sizes. | Small, correctness first |
| CHIR RLE nested member paths and INOUT invalidation | `src/CHIR/Optimization/RedundantLoadElimination.cpp:45`, `src/CHIR/Analysis/ReachingDefinitionAnalysis.cpp` (`dbb31b8f`) | **Partial**. cjcj has Alias/RLE and INOUT handling at `packages/chir/src/opt/ArenaRedundantLoadElimination.cj:279`, `:328`, `:374`, `:451`. Re-run member-path kill, readonly receiver versus mutable field, and call-root fixture shapes before changing the Arena solver. | Medium validation |
| CHIR range replay, nonzero divisors, VArray/nested loops | `src/CHIR/CHIR.cpp:533`, `src/CHIR/Optimization/RangePropagation.cpp:60`, `:225`, `src/CHIR/Analysis/ValueRangeAnalysis.cpp` (`64f78e86`, `f899ac46`) | **Partial** across latest changes. The November range work has Arena equivalents and history in `bbdbb3cd7a` and `406e29798d`. `packages/chir/src/opt/ArenaRangePropagation.cj:163`, `ArenaRangeAnalysis.cj:690`, `:990`, `:1095` already handle divisor checks, VArray targets and symbolic branch refinement. Use the December divide-by-zero and edge-replay cases to establish residual gaps. | Medium validation |
| LLVM loop, object reuse, generic intrinsic and outlining passes | `third_party/llvmPatch.diff:55805`, `:56001`, `:56014`, `:56054`, `:74096` | **Done** for availability and scheduling of the named passes. The pin's `llvm/lib/Passes/PassBuilder.cpp:1209–1221` and `PassBuilderPipelines.cpp:484`, `:516`, `:635`, `:895` register exception/annotation outlining, CJ-specific/barrier passes, object reuse, generic intrinsic cleanup, loop FP and LLVM devirtualization. cjcj uses native AS1 lowering in place of the upstream replace/restore GC instruction pair, so preserve that backend model during backports. | None for pass availability |
| Link-time Cangjie string pool merging | `src/CodeGen/CJNative/EmitPackageIR.cpp:766`, `:825`, `third_party/llvmPatch.diff:55797`, `:91337` | **Missing** for upstream deferred cross-module merging. cjcj packs raw string data at `packages/codegen/src/EmitCjStringLiteralIR.cj:23` and materializes per-module literals at `:87`. Pinned LLVM has no CJStringPoolMerge pass. Compare only the LTO configurations that would consume deferred pools and keep regular and local literal paths valid. | Medium, secondary size candidate |
| LLVM simple range analysis updates | `third_party/llvmPatch.diff:130835` (`bd492fd2`) | **Partial**. Pinned LLVM `llvm/lib/Passes/PassBuilderPipelines.cpp:517` runs the pass and has loop-versioning and wrapping tests. Upstream's four recent accept/reject range tests have no matching files in the pin. Port or adapt the guarded compare-chain/module changes after differential IR checks. | Medium |
| `InvokeStatic` generic call specialization and devirtualization | `src/CHIR/Optimization/Devirtualization.cpp:158`, `:446` (`2a468452`, `f8e91b3b`) | **Done** for the existing transform and specialization infrastructure. cjcj has method-parent data-type lookup and the fail-closed rewrite verifier at `packages/chir/src/opt/ArenaDevirtualization.cj:916`. Use a generic static try-call test to confirm exception-edge and instantiated return parity before expanding the transform. | Small validation |
| Try-aware redundant GetOrThrow and unused allocations | `src/CHIR/Optimization/RedundantGetOrThrowElimination.cpp:26`, `UselessAllocateElimination.cpp:23` (`d30f86e2`) | **Done** for the named deltas. Arena availability is success-edge-only at `packages/chir/src/opt/ArenaRedundantGetOrThrowElimination.cj:96`. Unused try-allocate handles CFG at `ArenaUselessAllocateElimination.cj:23`, `:31`. | None |
| Unit to void, array lambda, redundant future and array-ref cleanup | `src/CHIR/CHIR.cpp:622`, `:642`, `:643`, `:644`, `src/CHIR/Optimization/MergeBlocks.cpp:145` | **Done** for pass availability. `packages/chir/src/opt/ArenaSmallOpts.cj:128`, `:228`, `:309`, `:488`; `ArenaCFGSimplify.cj:197`, and `packages/frontend/src/CodeGenBridge.cj:400`, `:461`, `:465`. The October `01bea105` future/merge cases merit parity fixtures when changing CFG. | Small validation |
| Preserve unchanged interned substitutions | `src/CHIR/Utils/Utils.cpp:1723` (`ad4639e8`) | **Done** for the identity reuse. `packages/chir/src/ArenaTypeQueries.cj:217–243` resolves a compound type only on changed arguments. It still constructs the temporary arguments, a profiling opportunity independent of the port. | None |
| Array copy-to chunk-loop cleanup | `src/CodeGen/Base/IntrinsicsDispatcher.cpp:421` (`3bda7b24`) | **Done** for PHI-based chunk iteration in `packages/codegen/src/IRBuilderArray.cj:641`, with chunk emission at `:688`. Check typed/reference cases with the aggregate barrier work. | None for loop |
| Arbitrary generic arity virtual-function elimination metadata | `src/CodeGen/Base/InvokeImpl.cpp:62`, `src/CodeGen/Utils/CGUtils.cpp:88` (`bcf2836c`) | **Done** for producer and pinned backend presence. `packages/codegen/src/InvokeImpl.cj:85` and `InterfaceExtensionDef.cj:574` emit `objType`/`inheritedType`. Pinned LLVM has both `cangjie-vfe-arity2.ll` and `cangjie-vfe-arity3-wildcard.ll`. | None |
| LLVM IRCE preserve shared NUW compare uses | `third_party/llvmPatch.diff:132749` (`369e05de`) | **Done** in pinned LLVM (`6f612e5c627f` and `optimize-nuw-compare-shared-use.ll`). | None |
| Extension predicate argument guard and delayed upper-bound loads | `src/CodeGen/CJNative/CGTypes/CJNativeCGExtensionDef.cpp` (`8f5f5e19`, `b7d6780d`) | **Done** for deferred emission at `packages/codegen/src/InterfaceExtensionDef.cj:214`, `:265` and history `fb3a3d230b`. Retain the guarded child-load fixture from `f502ab819d`. | None |
| Java array specialized JNI calls and exclusive-scope entry/exit glue | `src/Sema/NativeFFI/Java/AfterTypeCheck/DesugarJArray.cpp` (`35bf1419`), `src/CodeGen/Base/IntrinsicsDispatcher.cpp` (`d6ec47ed`) | **Partial** across Java work. JNI specialization has cjcj commit `5d0036536e`. `packages/codegen/src/IntrinsicsDispatcher.cj:502`, `:512` still uses the combined runtime call. `packages/sema/src/NativeFFI/Java/ExclusiveScope.cj:103` preserves the existing scoped semantics. Compare pinned Java/runtime ABI before trying direct Enter/Leave. | Medium, Java-only |
| Full-width BCHIR const-eval switch | `src/CHIR/Interpreter/BCHIRInterpreter.cpp:637` (`b06e7144`) | **Done**. `packages/chir/src/bchir/CHIR2BCHIRAtomic.cj:79`, `ChirArena2BCHIR.cj:294`, `BCHIRInterpreter.cj:948` compare normalized full-width cases and selectors. | None |

Other changes worth keeping in the regression queue are the December nested for-in/try return fix (`e746abbf`), VArray parameter initializer fix (`afe58d3d`), deterministic global initialization order (`9385d383`), and wider const-eval changes in `src/CHIR/Interpreter/ConstEval.cpp`. These are correctness/diagnostic changes. cjcj has corresponding loop, VArray, and const-init machinery, including its own import/file-entry init fixes `18b31dac18` and `a9705e50e0`. The optimization inventory treats ArkTS construction, CFFI/Java/ObjC ABI work, PCT instrumentation, driver changes and debug-only features as adjacent to the candidate list when they change a relevant path.

## Ordered plan for 0.0.3

1. **Pin the comparison and add failing behavior fixtures.** Anchor to the source hashes above. Start with inline aggregate versus reference hops, local Array/ref/generic/aggregate writes, boxed interfaces/enum/struct-this, and mutating invoke write-back. Cover plain heap, proven local-to-local and region-to-heap controls, and compile each allocation path for Linux x86-64 GNU with O0, O2 and debug. Include unsupported-target diagnostics for each new local-only intrinsic. Use the existing target fixture and assert successful IR emission in supported controls.
2. **Port the barrier ABI and owner classification together.** Extend the pinned LLVM's intrinsic definition, verification, native AS1 lowering and relevant optimizer, liveness and statepoint handling. Preserve the write's base object, aggregate layout and source-slot metadata through lowering. Connect `CallGCWriteAgg` and its stores/array/copy callers to the runtime symbol already in the pin. Implement physical-owner tracking across inline aggregates and reference hops, with an explicit region/heap/de-mode truth table. Keep the target gate synchronized with the chosen intrinsic dispatch. Demonstrate reference survival under GC for each regression fixture.
3. **Complete modal boxes, calls and exclave semantics.** Derive placement from the result/target type, propagate mode to payload initialization and unbox write-back, cover enum constructor variants, and skip Nothing boxes. Apply `77fb1503` at the Sema/desugar boundary. Preserve single evaluation and conditional return execution, and check that Option/interface boxing occurs after entering the caller's region. Validate region marker placement for local-result calls, constructors, default helpers, nested lambdas, wrappers, catch/finally and normal termination. Add an Arena verifier for marker and ownership invariants before activation. Round-trip CJO and macro node formats, test imported Copyable and experimental filtering, and retain the existing target policy.
4. **Harden the LLVM promotion baseline before broadening it.** Adapt `c942f652` for cross-round PEA and GC-slot-aware zeroing to pinned LLVM's opaque-pointer/native AS1 implementation. Add the upstream shape for an allocation already promoted in an earlier round, a header-only store versus fully initialized GC slots, stack-pointee aliases and multiple lifetime regions. Apply the root-package predicate fix before trusting allocation size. Run IR and statepoint verification and test with GC-active controls. Leave finalizable objects on the conservative path until separate destructor-timing and unwind tests justify promotion.
5. **Port small measured optimization gaps.** Implement vtable ancestor caching scoped to the owning arena and substitutions, and share mode-independent interface debug metadata. Use the existing ArrayList `start` specialization as a collection benchmark control. Port remaining range fixes by demonstrated fixture differences, including signed/wrapping bounds and control-flow changes. Evaluate cross-module string pooling only after quantifying duplicated readonly bytes on the supported LTO paths. Keep cjcj's existing devirtualization verifier, native AS1 backend and parallel/frozen-body machinery.
6. **Add Arena escape facts in analysis-only mode.** Add a function summary over bounded dereference depth and known fields, start with direct calls/closure targets already proven by existing CHIR, and conservatively handle exceptions, opaque imports, FFI, spawn, reflection, weak/finalizable objects and dynamic layout. Use modal origin as an input alongside SSA def-use. Recompute after relevant inlining, devirtualization and closure-conversion changes. Initially keep facts in an Arena side table. Any later CJO persistence needs versioned summaries, ABI identity and invalidation across imports. Record rejected candidates and compare decisions with LLVM PEA on identical inputs.
7. **Enable narrow stack promotion, then field SSA.** Start with fixed-size, non-finalizable capture boxes and aggregates with bounded known layout and complete use/liveness proof. Follow staged validation from CHIR through LLVM IR to native stack maps. Require positive and negative controls for pointer publication, captures across iterations, caller-region returns, unknown calls, safepoints and EH. Scalarize proven field-only users and feed eligible survivors to LLVM SROA. Expand to class/array objects only with per-target layout, stack budget and root verification. Evaluate region erasure and finalizable allocations independently.
8. **Release gates.** Require source-to-CHIR tests, pre/post LLVM checks, behavioral runtime tests and same-source stage3 self-check on the supported host matrix. Measure allocation volume, promoted bytes, stack frame size, collection activity, runtime, compile time and generated code size against a same-source baseline. Use explicit nonescaping/escaping and local/plain pairs and report unchanged outputs alongside codegen changes. Enable only the transformations that have correctness coverage for their enabled targets.

## FALSIFIED

- A checkout-only audit misses official main work after September. The successful fetch made the December 16 snapshot available without changing the checkout.
- Local mode is already integrated into cjcj. Its target test drives real backend emitters. The largest open source-backed difference is the combination of modal aggregate writes, physical owner tracking and result-directed allocation.
- General allocation escape analysis already exists in the pinned LLVM, as do stack rewrites and LLVM SROA. The new high-level work is to supply Arena facts and earlier transformations while closing backend gaps.
- The CHIR SROA options occur in option parsing and selection. The runnable SROA in the audited toolchains is in LLVM.
- The ArrayList constant-start pass is already scheduled through Arena CHIR despite the old pass file being removed. `CodeGenBridge.cj:402` and `ArenaSmallOpts.cj:40` show the replacement.

## Commit and file inventory

Main entries include direct modal changes, prerequisite or mixed commits that touch the audited behavior, and relevant LLVM patch snapshots. Author dates are shown in the tables. Merge dates in the merge table use the commit's author date. Mixed commits list their complete changed paths. The December optimization window is also indexed below so the pass comparison can be reproduced for unnamed fixes.

### Official main merges

| Commit | Date | Subject |
| --- | --- | --- |
| `3f21366b` | 2026-12-15 | !2492 merge bugfix_opt_compile_time_1 into main |
| `a7adbab8` | 2026-12-14 | !2520 merge investigate/issue-1510 into main |
| `6023de05` | 2026-12-14 | !2502 merge bugfix_return_copy_type into main |
| `9bb90833` | 2026-12-12 | !2512 merge fix/local-mode-debug-rewrite into main |
| `9a6b63c5` | 2026-12-10 | !2474 merge fix/cjmp-private-decl-cjo into main |
| `281e1344` | 2026-12-10 | !2498 merge update-llvm-patch-20261210115106 into main |
| `1aef7be6` | 2026-12-08 | !2471 merge bugfix_composition into main |
| `5cbb2524` | 2026-12-08 | !2470 merge update-llvm-patch-20261207174951 into main |
| `a666b238` | 2026-12-07 | !2432 merge bugfix_local_issues4 into main |
| `0ea00df1` | 2026-12-04 | !2460 merge 1425_local_mode_float_ice into main |
| `2ae0a0cb` | 2026-12-04 | !2447 merge bugfix_opt_compile_time_2 into main |
| `754ba3a9` | 2026-12-01 | !2443 merge fix/lambda-reinfer-local-generic-param into main |
| `011e434d` | 2026-11-27 | !2412 merge feat/arkts_interop into main |
| `a116b272` | 2026-11-26 | !2435 merge update-llvm-patch-20261126202110 into main |
| `129594b1` | 2026-11-25 | !2423 merge codegen_perf into main |
| `dd811a24` | 2026-11-25 | !2413 merge fix/local-mode-gc-write-barriers into main |
| `ea522c7c` | 2026-11-24 | !2407 merge bugfix_local_issues3 into main |
| `ab429772` | 2026-11-24 | !2401 merge fix_generic_trailing_lambda into main |
| `2301af8a` | 2026-11-23 | !2400 merge bugfix_exclave_lambda into main |
| `ec40e009` | 2026-11-23 | !2375 merge fix_macro_modal_type into main |
| `63bf237b` | 2026-11-19 | !2405 merge update-llvm-patch-20261119093605 into main |
| `289460f8` | 2026-11-18 | !2391 merge bugfix_local_issues2 into main |
| `b7f75561` | 2026-11-17 | !2395 merge update-llvm-patch-20261117093119 into main |
| `08d841fa` | 2026-11-16 | !2378 merge bugfix_local_issues into main |
| `674cb938` | 2026-11-13 | !2372 merge bugfix_intrinsic into main |
| `7af20a98` | 2026-11-12 | !2371 merge bugfix_ast into main |
| `9183366b` | 2026-11-12 | !2381 merge update-llvm-patch-20261112113925 into main |
| `9d8dd526` | 2026-11-12 | !2376 merge update-llvm-patch-20261111150436 into main |
| `25601be1` | 2026-11-11 | !2369 merge fix/demangle-function-modal-type into main |
| `a97e2f40` | 2026-11-10 | !2370 merge bugfix_cc_local into main |
| `c84cb181` | 2026-11-09 | !2345 merge feature_local_mode into main |

### Official main changes and files

| Commit | Date | Subject | Changed paths |
| --- | --- | --- | --- |
| `310461bb` | 2026-11-20 | perf(chir): cache vtable ancestors | `include/cangjie/CHIR/Transformation/GenerateVTable/VTableGenerator.h`, `src/CHIR/Transformation/GenerateVTable/VTableGenerator.cpp`, `src/CHIR/Utils/UserDefinedType.cpp` |
| `aa135e31` | 2026-11-20 | perf(codegen): reuse debug type data | `src/CodeGen/CJNative/CJNativeDIBuilder.cpp`, `src/CodeGen/DIBuilder.cpp` |
| `ad4639e8` | 2026-11-20 | perf(chir): reuse unchanged types | `src/CHIR/Utils/Utils.cpp`, `unittests/Sema/GenericTest.cpp` |
| `00d12ead` | 2026-11-20 | perf(sema): desugar by AST kind | `src/Sema/Desugar/AfterTypeCheck/ExternDesugaring.cpp`, `src/Sema/Desugar/DesugarAfterInstantiation.cpp` |
| `5f5c8d0b` | 2026-12-14 | fix(codegen): pass the region flag to the invoke unbox write-back | `src/CodeGen/Base/InvokeImpl.cpp` |
| `b6be9661` | 2026-12-14 | fix(codegen): make struct-to-generic cast boxes use the modal-aware barrier | `src/CodeGen/Base/TypeCastImpl.cpp` |
| `9b98f30d` | 2026-12-12 | fix(codegen): use modal-aware barrier for generic argument boxes | `src/CodeGen/Base/TypeCastImpl.cpp`, `src/CodeGen/CJNative/CJNativeIRBuilder.cpp` |
| `77fb1503` | 2026-12-10 | fix: fix box creation when return copy type as local interface | `include/cangjie/CHIR/AST2CHIR/TranslateASTNode/Translator.h`, `src/CHIR/AST2CHIR/TranslateASTNode/TranslateExclaveExpr.cpp`, `src/CHIR/AST2CHIR/TranslateASTNode/TranslateTryExpr.cpp`, `src/CHIR/Transformation/GenerateVTable/WrapMutFunc.cpp`, `src/CHIR/Transformation/GenerateVTable/WrapVirtualFunc.cpp`, `src/CHIR/Transformation/SetMemRegion.cpp`, `src/Sema/Desugar/DesugarAfterInstantiation.cpp`, `src/Sema/TypeCheckExpr/IfExpr.cpp`, `src/Sema/TypeCheckExpr/TryExpr.cpp`, `src/Sema/TypeCheckMatchExpr.cpp`, `src/Sema/TypeCheckModal.cpp`, `src/Sema/TypeChecker.cpp`, `src/Sema/TypeCheckerImpl.h` |
| `a23f43cc` | 2026-12-12 | fix(codegen): register local-to-heap edges in debug call rewrite | `src/CodeGen/CJNative/EmitPackageIR.cpp` |
| `fc808487` | 2026-12-08 | fix: address review findings in cjmp private declaration export | `include/cangjie/Modules/CjoVersion.h`, `src/Modules/ASTSerialization/ASTWriter.cpp`, `src/Modules/ASTSerialization/ASTWriterImpl.h`, `src/Sema/CheckFunctionLinkage.cpp` |
| `c6f3a685` | 2026-12-08 | fix: export private types referenced by cjmp common part declarations | `include/cangjie/Modules/CjoVersion.h`, `src/Modules/ASTSerialization/ASTWriter.cpp`, `src/Modules/ASTSerialization/ASTWriterImpl.h`, `src/Sema/CheckFunctionLinkage.cpp` |
| `bd492fd2` | 2026-12-10 | chore(llvm): update llvmPatch.diff from llvm-project 77c8a5e6 | `third_party/llvmPatch.diff` |
| `5a3bd3f9` | 2026-12-03 | fix: local mode issues | `include/cangjie/Basic/DiagRefactor/DiagnosticSema.def`, `src/AST/RecoverDesugar.cpp`, `src/Frontend/CompilerInstance.cpp`, `src/Parse/ParseDecl.cpp`, `src/Parse/ParseType.cpp`, `src/Parse/Parser.cpp`, `src/Parse/ParserImpl.h`, `src/Sema/TypeCheckBuiltinExpr.cpp`, `src/Sema/TypeCheckDecl.cpp`, `src/Sema/TypeCheckExpr/BinaryExpr.cpp`, `src/Sema/TypeCheckExpr/SubscriptExpr.cpp`, `src/Sema/TypeCheckExpr/TupleLit.cpp`, `src/Sema/TypeChecker.cpp`, `src/Sema/TypeCheckerImpl.h` |
| `c942f652` | 2026-12-07 | chore(llvm): update llvmPatch.diff from llvm-project 1c3e4a3f | `third_party/llvmPatch.diff` |
| `e76513a4` | 2026-11-27 | fix(sema): correct local mode type checking | `include/cangjie/Basic/DiagRefactor/DiagnosticSema.def`, `include/cangjie/CHIR/AST2CHIR/TranslateASTNode/Translator.h`, `include/cangjie/CHIR/IR/Type/Type.h`, `include/cangjie/CHIR/Utils/Utils.h`, `src/CHIR/AST2CHIR/TranslateASTNode/TranslateAssignExpr.cpp`, `src/CHIR/AST2CHIR/TranslateASTNode/TranslateForInExpr.cpp`, `src/CHIR/AST2CHIR/TranslateASTNode/TranslateFuncDecl.cpp`, `src/CHIR/AST2CHIR/TranslateASTNode/TranslateReturnExpr.cpp`, `src/CHIR/AST2CHIR/Utils.cpp`, `src/CHIR/Checker/CHIRChecker.cpp`, `src/CHIR/IR/CHIRBuilder.cpp`, `src/CHIR/IR/Type/Type.cpp`, `src/CHIR/Transformation/ClosureConversion.cpp`, `src/CHIR/Transformation/SetMemRegion.cpp`, `src/CHIR/Utils/Utils.cpp`, `src/CodeGen/Base/AllocateImpl.cpp`, `src/CodeGen/Base/ExprDispatcher/ConstantExprDispatcher.cpp`, `src/CodeGen/Base/ExprDispatcher/MemoryExprDispatcher.cpp`, `src/CodeGen/Base/ExprDispatcher/OtherExprDispatcher.cpp`, `src/CodeGen/Base/InstanceOfExprImpl.cpp`, `src/CodeGen/Base/IntrinsicsDispatcher.cpp`, `src/CodeGen/Base/InvokeImpl.cpp`, `src/CodeGen/Base/TupleExprImpl.cpp`, `src/CodeGen/Base/TypeCastImpl.cpp`, `src/CodeGen/CJNative/CJNativeIRBuilder.cpp`, `src/CodeGen/CJNative/CJNativeIntrinsicsCall.cpp`, `src/CodeGen/CJNative/EmitPackageIR.cpp`, `src/CodeGen/IRBuilder.cpp`, `src/CodeGen/Utils/ModalWrite.cpp`, `src/Modules/CjoManager.cpp`, `src/Sema/Desugar/DesugarAfterInstantiation.cpp`, `src/Sema/TypeCheckBuiltinExpr.cpp`, `src/Sema/TypeCheckCall.cpp`, `src/Sema/TypeCheckExpr/BinaryExpr.cpp`, `src/Sema/TypeCheckExpr/IfExpr.cpp`, `src/Sema/TypeCheckExpr/LambdaExpr.cpp`, `src/Sema/TypeCheckExpr/NameReferenceExpr.cpp`, `src/Sema/TypeCheckExpr/RangeExpr.cpp`, `src/Sema/TypeCheckExpr/TryExpr.cpp`, `src/Sema/TypeCheckExpr/TupleLit.cpp`, `src/Sema/TypeCheckExtend.cpp`, `src/Sema/TypeCheckModal.cpp`, `src/Sema/TypeChecker.cpp`, `src/Sema/TypeCheckerImpl.h`, `src/Sema/TypeManager.cpp` |
| `af944b60` | 2026-12-03 | fix(codegen): build float-to-int bound map key without modal suffix | `src/CodeGen/Base/TypeCastImpl.cpp` |
| `1629e9e1` | 2026-12-03 | fix: scope and gate the EXPERIMENT_ONLY import filter | `src/ConditionalCompilation/ConditionalCompilation.cpp`, `src/ConditionalCompilation/ConditionalCompilationImpl.h`, `src/Modules/ASTSerialization/ASTLoader.cpp` |
| `21c37824` | 2026-11-27 | fix: exclude experimental local-mode APIs from non-experimental imports | `include/cangjie/AST/AttributePack.h`, `include/cangjie/Modules/CjoVersion.h`, `src/AST/AttributePack.cpp`, `src/ConditionalCompilation/ConditionalCompilation.cpp`, `src/Modules/ASTSerialization/ASTLoader.cpp`, `src/Modules/ASTSerialization/ExprLoader.cpp`, `unittests/AST/SearchTest.cpp` |
| `74c58ce8` | 2026-11-28 | fix: keep generic parameter types in lambda re-infer | `src/Sema/TypeCheckExpr/LambdaExpr.cpp` |
| `0e6b59d0` | 2026-11-27 | fix(interop): require the OHOS target and keep the modal type in CHIR | `src/CHIR/AST2CHIR/ASTPackage2CHIR.cpp`, `src/Sema/NativeFFI/ArkTS/ArkTSInterop.h`, `src/Sema/NativeFFI/ArkTS/BeforeTypeCheck/DiagnoseDeclarations.cpp`, `unittests/Sema/ArkTSEnumVarTest.cpp`, `unittests/Sema/ArkTSForeignDiagTest.cpp` |
| `07ecb544` | 2026-11-26 | chore(llvm): update llvmPatch.diff from llvm-project 943c47b7 | `third_party/llvmPatch.diff` |
| `06b73039` | 2026-11-25 | perf: remove redundant mask and in non-local | `src/CodeGen/Base/ApplyImpl.cpp`, `src/CodeGen/Base/ExprDispatcher/OtherExprDispatcher.cpp`, `src/CodeGen/Base/InstanceOfExprImpl.cpp`, `src/CodeGen/Base/InvokeImpl.cpp`, `src/CodeGen/CGFunction.cpp`, `src/CodeGen/CJNative/CJNativeIRBuilder.cpp`, `src/CodeGen/CJNative/CJNativeIntrinsicsCall.cpp`, `src/CodeGen/CJNative/EmitPackageIR.cpp`, `src/CodeGen/IRBuilder.h` |
| `16e6a507` | 2026-11-24 | fix(codegen): make generic-cast payload and struct-this box modal-aware | `src/CodeGen/Base/ExprDispatcher/MemoryExprDispatcher.cpp`, `src/CodeGen/Base/ExprDispatcher/OtherExprDispatcher.cpp` |
| `5472c28c` | 2026-11-23 | fix(codegen): allocate enum constructions in the region their type demands | `src/CodeGen/Base/TupleExprImpl.cpp` |
| `e8d164b2` | 2026-11-20 | refactor(codegen): split ClassifyModalWrite into per-scenario classifiers | `src/CodeGen/Utils/ModalWrite.cpp` |
| `6a17fdbf` | 2026-11-20 | fix(codegen): allocate boxed values in the region their box result type demands | `src/CodeGen/Base/AllocateImpl.cpp`, `src/CodeGen/Base/ExprDispatcher/OtherExprDispatcher.cpp`, `src/CodeGen/CJNative/CJNativeIntrinsicsCall.cpp`, `src/CodeGen/IRBuilder.h` |
| `06ae24b5` | 2026-11-20 | fix(codegen): keep the local-aware barrier for aggregate member writes | `src/CodeGen/CJNative/CJNativeIRBuilder.cpp`, `src/CodeGen/CJNative/CJNativeIntrinsicsCall.cpp`, `src/CodeGen/IRBuilder.h` |
| `29894bb4` | 2026-11-20 | fix(codegen): classify member writes by the physical owner object | `src/CodeGen/Utils/ModalWrite.cpp` |
| `b4c3e966` | 2026-11-20 | fix(codegen): classify local array element stores as maybe-local writes | `src/CodeGen/Utils/ModalWrite.cpp` |
| `e132300c` | 2026-11-19 | fix: resolve local mode issues | `include/cangjie/Option/Options.inc`, `src/Option/OptionAction.cpp`, `src/Parse/ParseType.cpp`, `src/Parse/ParserImpl.h`, `src/Sema/TypeCheckUtil.cpp` |
| `c4930bf3` | 2026-11-19 | fix: enforce modal interface boxing and return rules | `src/CHIR/Transformation/SetMemRegion.cpp`, `src/CodeGen/Base/ExprDispatcher/OtherExprDispatcher.cpp`, `src/CodeGen/CJNative/CJNativeIntrinsicsCall.cpp`, `src/CodeGen/IRBuilder.h`, `src/Parse/ParseType.cpp`, `src/Sema/Desugar/DesugarInTypeCheck.cpp`, `src/Sema/PreCheck.cpp`, `src/Sema/TypeCheckDecl.cpp`, `src/Sema/TypeCheckModal.cpp`, `src/Sema/TypeCheckUtil.cpp` |
| `9dedecf0` | 2026-11-18 | fix: diagnose trailing lambda inference and normalize exclave returns | `src/Sema/TypeArgumentInference.cpp`, `src/Sema/TypeCheckModal.cpp` |
| `b0a65cfa` | 2026-11-18 | fix: add exclave attribute for lambda | `src/CHIR/AST2CHIR/TranslateASTNode/TranslateFuncDecl.cpp`, `src/CHIR/Checker/CHIRChecker.cpp`, `src/CHIR/Transformation/SetMemRegion.cpp` |
| `543057f3` | 2026-11-10 | fix: token adjacency for macro with local mode | `include/cangjie/Lex/Token.h`, `include/cangjie/Macro/MacroCommon.h`, `cangjie_compiler/schema/StdAstFormat.fbs`, `src/Lex/Lexer.cpp`, `src/Macro/MacroCommon.cpp`, `src/Macro/MacroEvaluation.cpp`, `src/Macro/MacroProcess.cpp`, `src/Parse/ParseDecl.cpp`, `src/Parse/ParseType.cpp`, `unittests/Lex/CMakeLists.txt`, `unittests/Lex/LexerTest.cpp` |
| `369e05de` | 2026-11-19 | chore(llvm): update llvmPatch.diff from llvm-project de924629 | `third_party/llvmPatch.diff` |
| `b6ea1858` | 2026-11-16 | fix: close local mode validation gaps and restore imported Copyable | `src/Modules/CjoManager.cpp`, `src/Modules/CjoManagerImpl.h`, `src/Parse/ParseAtom.cpp`, `src/Parse/ParseDecl.cpp`, `src/Parse/ParseExpr.cpp`, `src/Parse/ParserImpl.h`, `src/Sema/PreCheck.cpp`, `src/Sema/TypeCheckDecl.cpp`, `src/Sema/TypeCheckExpr/NameReferenceExpr.cpp`, `src/Sema/TypeCheckModal.cpp` |
| `c65e4005` | 2026-11-16 | fix: correct local mode validation and constructor lowering | `include/cangjie/Basic/DiagRefactor/DiagnosticSema.def`, `src/CHIR/AST2CHIR/TranslateASTNode/TranslateFuncDecl.cpp`, `src/CHIR/Optimization/MergeBlocks.cpp`, `src/Parse/ParseMacro.cpp`, `src/Sema/PreCheck.cpp`, `src/Sema/TypeCheckDecl.cpp`, `src/Sema/TypeCheckModal.cpp` |
| `61027449` | 2026-11-17 | chore(llvm): update llvmPatch.diff from llvm-project 9a145861 | `third_party/llvmPatch.diff` |
| `179d7b65` | 2026-11-11 | fix: correct local mode validation and overload resolution | `src/CHIR/AST2CHIR/TranslateASTNode/TranslateFuncDecl.cpp`, `src/CHIR/Interpreter/CHIR2BCHIR/TranslateOthersExpression.cpp`, `src/Parse/ParseDecl.cpp`, `src/Sema/JoinAndMeet.cpp`, `src/Sema/TypeCheckDecl.cpp`, `src/Sema/TypeCheckExpr/IsAsExprs.cpp`, `src/Sema/TypeCheckExpr/LambdaExpr.cpp`, `src/Sema/TypeCheckExpr/NameReferenceExpr.cpp`, `src/Sema/TypeCheckModal.cpp`, `src/Sema/TypeCheckUtil.cpp`, `src/Sema/TypeCheckUtil.h`, `src/Sema/TypeChecker.cpp`, `src/Sema/Utils.cpp` |
| `81427ffd` | 2026-11-10 | fix: rename local mode intrinsic | `include/cangjie/Basic/DiagRefactor/DiagnosticParser.def`, `include/cangjie/CHIR/IR/IntrinsicKind.h`, `src/CHIR/AST2CHIR/TranslateASTNode/TranslateCallExpr.cpp`, `src/Parse/ParseDecl.cpp`, `src/Parse/ParserDiag.cpp`, `src/Parse/ParserImpl.h`, `src/Sema/TypeCheckCall.cpp` |
| `188eb3fa` | 2026-11-10 | fix: fix abstract prop lookup under modal prop overloads | `src/Sema/LookUpImpl.cpp`, `src/Sema/NativeFFI/ObjC/Utils/InteropLibBridge.cpp`, `src/Sema/TypeCheckModal.cpp` |
| `cbe393af` | 2026-11-10 | fix: fix local mode bugs | `include/cangjie/Basic/DiagRefactor/DiagnosticSema.def`, `src/CHIR/Interpreter/CHIR2BCHIR/TranslateOthersExpression.cpp`, `src/Parse/ParseType.cpp`, `src/Sema/TypeCheckModal.cpp` |
| `cce390f7` | 2026-11-12 | chore(llvm): update llvmPatch.diff from llvm-project 3d198f08 | `third_party/llvmPatch.diff` |
| `127f19b6` | 2026-11-11 | chore(llvm): update llvmPatch.diff from llvm-project 5d5fa94b | `third_party/llvmPatch.diff` |
| `50407f98` | 2026-11-10 | fix: demangle for function modal type | `demangler/Demangler.cpp`, `demangler/Demangler.h`, `src/CodeGen/Utils/ModalWrite.cpp`, `src/Mangle/BaseMangler.cpp`, `src/Mangle/CHIRTypeManglingUtils.cpp`, `unittests/CodeGen/ModalMangleTest.cpp`, `unittests/CodeGen/ModeMangleTest.cpp`, `unittests/Demangle/DemangleTest.cpp` |
| `f463f5a8` | 2026-11-10 | fix: capture maybe local var in lambda | `src/CHIR/Transformation/ClosureConversion.cpp` |
| `2e7b7dd9` | 2026-11-02 | feat: local mode | [All 450 paths](#initial-main-feature-file-manifest) |

### Initial main feature file manifest

<details>
<summary>All paths changed by 2e7b7dd9</summary>

```text
CMakeLists.txt
demangler/DeCompression.cpp
demangler/Demangler.cpp
demangler/Demangler.h
doc/release_notes/local_mode.md
include/cangjie/AST/ASTContext.h
include/cangjie/AST/ASTKind.inc
include/cangjie/AST/ASTModalInfo.h
include/cangjie/AST/Cache.h
include/cangjie/AST/Clone.h
include/cangjie/AST/Create.h
include/cangjie/AST/ModalInfo.h
include/cangjie/AST/Node.h
include/cangjie/AST/TypeKind.inc
include/cangjie/AST/Types.h
include/cangjie/AST/Utils.h
include/cangjie/AST/Walker.h
include/cangjie/Basic/DiagRefactor/DiagnosticParser.def
include/cangjie/Basic/DiagRefactor/DiagnosticSema.def
include/cangjie/Basic/DiagnosticEngine.h
include/cangjie/Basic/DiagnosticSema.def
include/cangjie/CHIR/AST2CHIR/AST2CHIR.h
include/cangjie/CHIR/AST2CHIR/TranslateASTNode/Translator.h
include/cangjie/CHIR/AST2CHIR/Utils.h
include/cangjie/CHIR/Analysis/ConstAnalysis.h
include/cangjie/CHIR/CHIR.h
include/cangjie/CHIR/Checker/CHIRChecker.h
include/cangjie/CHIR/IR/AttributeInfo.h
include/cangjie/CHIR/IR/CHIRBuilder.h
include/cangjie/CHIR/IR/CHIRContext.h
include/cangjie/CHIR/IR/Expression/ExprKind.inc
include/cangjie/CHIR/IR/Expression/Expression.h
include/cangjie/CHIR/IR/Expression/Terminator.h
include/cangjie/CHIR/IR/IntrinsicKind.h
include/cangjie/CHIR/IR/Type/CHIRType.h
include/cangjie/CHIR/IR/Type/StructDef.h
include/cangjie/CHIR/IR/Type/Type.h
include/cangjie/CHIR/IR/Value/Value.h
include/cangjie/CHIR/Interpreter/CHIR2BCHIR.h
include/cangjie/CHIR/Optimization/UnitUnify.h
include/cangjie/CHIR/Transformation/ClosureConversion.h
include/cangjie/CHIR/Transformation/GenerateVTable/WrapVirtualFunc.h
include/cangjie/CHIR/Transformation/SetMemRegion.h
include/cangjie/CHIR/Utils/CHIRCasting.h
include/cangjie/CHIR/Utils/UserDefinedType.h
include/cangjie/CHIR/Utils/Utils.h
include/cangjie/Driver/Toolchains/ToolChain.h
include/cangjie/Frontend/CompilerInstance.h
include/cangjie/Lex/Lexer.h
include/cangjie/Lex/Tokens.inc
include/cangjie/Macro/MacroCommon.h
include/cangjie/Macro/NodeSerialization.h
include/cangjie/Mangle/BaseMangler.h
include/cangjie/Mangle/CHIRManglingUtils.h
include/cangjie/Mangle/MangleUtils.h
include/cangjie/Modules/ASTSerialization.h
include/cangjie/Modules/CjoManager.h
include/cangjie/Modules/CjoVersion.h
include/cangjie/Modules/ImportManager.h
include/cangjie/Option/Option.h
include/cangjie/Option/Options.inc
include/cangjie/Parse/Parser.h
include/cangjie/Sema/CommonTypeAlias.h
include/cangjie/Sema/IncrementalUtils.h
include/cangjie/Sema/TypeChecker.h
include/cangjie/Sema/TypeManager.h
include/cangjie/Utils/Casting.h
include/cangjie/Utils/ConstantsUtils.h
cangjie_compiler/schema/CjoFormat.fbs
cangjie_compiler/schema/StdAstFormat.fbs
cangjie_compiler/schema/StdxChirFormat.fbs
src/AST/ASTContext.cpp
src/AST/ASTTypeValidator.cpp
src/AST/CMakeLists.txt
src/AST/Cache.cpp
src/AST/Clone.cpp
src/AST/Create.cpp
src/AST/ModalInfo.cpp
src/AST/Node.cpp
src/AST/PrintNode.cpp
src/AST/Types.cpp
src/AST/Utils.cpp
src/AST/Walker.cpp
src/Basic/DiagnosticEmitter.cpp
src/Basic/DiagnosticEngine.cpp
src/CHIR/AST2CHIR/AST2CHIR.cpp
src/CHIR/AST2CHIR/AST2CHIRChecker.cpp
src/CHIR/AST2CHIR/ASTPackage2CHIR.cpp
src/CHIR/AST2CHIR/CollectLocalConstDecl/CollectLocalConstDecl.cpp
src/CHIR/AST2CHIR/GlobalVarInitializer.cpp
src/CHIR/AST2CHIR/MarkClassHasInited.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateAnnotation.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateArrayExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateArrayLit.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateAssignExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateBinaryExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateCallExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateClassDecl.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateEnumDecl.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateExclaveExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateExtendDecl.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateForInExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateFuncDecl.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateIfExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateLambdaExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateLitConstExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateMatchExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateMemberAccess.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslatePointerExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateRefExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateReturnExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateSpawnExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateStructDecl.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateSubscriptExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateTryExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateTupleLit.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateTypeConvExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateUnaryExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateVarDecl.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateVarWithPatternDecl.cpp
src/CHIR/AST2CHIR/TranslateASTNode/Translator.cpp
src/CHIR/AST2CHIR/Utils.cpp
src/CHIR/Analysis/CallGraphAnalysis.cpp
src/CHIR/Analysis/ConstMemberVarCollector.cpp
src/CHIR/Analysis/InheritanceInfoCollector.cpp
src/CHIR/Analysis/ReturnTypeMapCollector.cpp
src/CHIR/CHIR.cpp
src/CHIR/Checker/CHIRChecker.cpp
src/CHIR/Checker/ComputeAnnotations.cpp
src/CHIR/IR/AttributeInfo.cpp
src/CHIR/IR/CHIRContext.cpp
src/CHIR/IR/Expression/Expression.cpp
src/CHIR/IR/Expression/Terminator.cpp
src/CHIR/IR/Type/CHIRType.cpp
src/CHIR/IR/Type/CustomTypeDef.cpp
src/CHIR/IR/Type/StructDef.cpp
src/CHIR/IR/Type/Type.cpp
src/CHIR/IR/Value/Value.cpp
src/CHIR/Interpreter/CHIR2BCHIR.cpp
src/CHIR/Interpreter/CHIR2BCHIR/TranslateOthersExpression.cpp
src/CHIR/Interpreter/CHIR2BCHIR/TranslateTerminatorExpression.cpp
src/CHIR/Optimization/BlockGroupCopyHelper.cpp
src/CHIR/Optimization/DeadCodeElimination.cpp
src/CHIR/Optimization/Devirtualization.cpp
src/CHIR/Optimization/LambdaInline.cpp
src/CHIR/Optimization/UnitUnify.cpp
src/CHIR/Serializer/CHIRDeserializer.cpp
src/CHIR/Serializer/CHIRSerializer.cpp
src/CHIR/Transformation/BoxRecursionValueType.cpp
src/CHIR/Transformation/ClosureConversion.cpp
src/CHIR/Transformation/FlatForInExpr.cpp
src/CHIR/Transformation/GenerateVTable/GenerateVTable.cpp
src/CHIR/Transformation/GenerateVTable/UpdateOperatorVTable.cpp
src/CHIR/Transformation/GenerateVTable/VTableGenerator.cpp
src/CHIR/Transformation/GenerateVTable/WrapVirtualFunc.cpp
src/CHIR/Transformation/SetMemRegion.cpp
src/CHIR/Utils/UserDefinedType.cpp
src/CHIR/Utils/Utils.cpp
src/CodeGen/Base/CGTypes/CGType.cpp
src/CodeGen/Base/ExprDispatcher/ConstantExprDispatcher.cpp
src/CodeGen/Base/ExprDispatcher/MemoryExprDispatcher.cpp
src/CodeGen/Base/ExprDispatcher/OtherExprDispatcher.cpp
src/CodeGen/Base/IntrinsicsDispatcher.cpp
src/CodeGen/Base/TupleExprImpl.cpp
src/CodeGen/Base/TypeCastImpl.cpp
src/CodeGen/CGModule.cpp
src/CodeGen/CJNative/CGTypeInfo.cpp
src/CodeGen/CJNative/CJNativeCGCFFI.cpp
src/CodeGen/CJNative/CJNativeGenMetadata.cpp
src/CodeGen/CJNative/CJNativeIRBuilder.cpp
src/CodeGen/CJNative/CJNativeIntrinsicsCall.cpp
src/CodeGen/CJNative/EmitPackageIR.cpp
src/CodeGen/IRBuilder.cpp
src/CodeGen/IRBuilder.h
src/CodeGen/Utils/Constants.h
src/CodeGen/Utils/ModalWrite.cpp
src/CodeGen/Utils/ModalWrite.h
src/Driver/Toolchains/Gnu.cpp
src/Driver/Toolchains/MachO.cpp
src/Driver/Toolchains/ToolChain.cpp
src/Frontend/CompileStrategy.cpp
src/Frontend/CompilerInstance.cpp
src/Frontend/MergeAnnoFromCjd.cpp
src/FrontendTool/IncrementalCompilerInstance.cpp
src/IncrementalCompilation/IncrementalScopeAnalysis.cpp
src/IncrementalCompilation/PollutionAnalyzer.cpp
src/Lex/Lexer.cpp
src/Lex/LexerImpl.cpp
src/Lex/LexerImpl.h
src/Macro/ExprSerialization.cpp
src/Macro/MacroCommon.cpp
src/Macro/MacroEvaluation.cpp
src/Macro/MacroExpansion.cpp
src/Macro/MacroProcess.cpp
src/Macro/NodeSerialization.cpp
src/Mangle/BaseMangler.cpp
src/Mangle/CHIRManglingUtils.cpp
src/Mangle/CHIRTypeManglingUtils.cpp
src/Modules/ASTSerialization/ASTLoader.cpp
src/Modules/ASTSerialization/ASTLoaderImpl.h
src/Modules/ASTSerialization/ASTSerializeUtils.cpp
src/Modules/ASTSerialization/ASTSerializeUtils.h
src/Modules/ASTSerialization/ASTWriter.cpp
src/Modules/ASTSerialization/ASTWriterImpl.h
src/Modules/ASTSerialization/ExprLoader.cpp
src/Modules/ASTSerialization/ExprWriter.cpp
src/Modules/ASTSerialization/ReferenceLoader.cpp
src/Modules/CjoManager.cpp
src/Modules/CjoManagerImpl.h
src/Modules/ImportManager.cpp
src/Option/Option.cpp
src/Option/OptionAction.cpp
src/Parse/ASTChecker.cpp
src/Parse/ASTHasher.cpp
src/Parse/AttachComment.cpp
src/Parse/NativeFFI/FFIParserImpl.cpp
src/Parse/NativeFFI/Java/JFFIParserImpl.cpp
src/Parse/NativeFFI/ObjC/OCFFIParserImpl.cpp
src/Parse/ParseAnnotations.cpp
src/Parse/ParseAtom.cpp
src/Parse/ParseCJMPDecl.cpp
src/Parse/ParseDecl.cpp
src/Parse/ParseExpr.cpp
src/Parse/ParseMacro.cpp
src/Parse/ParseModifiers.cpp
src/Parse/ParsePattern.cpp
src/Parse/ParseQuote.cpp
src/Parse/ParseType.cpp
src/Parse/Parser.cpp
src/Parse/ParserDiag.cpp
src/Parse/ParserImpl.cpp
src/Parse/ParserImpl.h
src/Parse/ParserModifierRules.cpp
src/Parse/ParserUtils.cpp
src/Sema/Assumption.cpp
src/Sema/CJMP/CheckCJMP.cpp
src/Sema/CJMP/MPTypeCheckerImpl.h
src/Sema/CJMP/Parameters.cpp
src/Sema/CalcConstExpr.cpp
src/Sema/CheckFuncInline.cpp
src/Sema/CheckFunctionLinkage.cpp
src/Sema/Collector.cpp
src/Sema/Collector.h
src/Sema/ConstEvaluationChecker.cpp
src/Sema/DeclAttributeChecker.cpp
src/Sema/Desugar/AfterTypeCheck.cpp
src/Sema/Desugar/AfterTypeCheck/AsExpr.cpp
src/Sema/Desugar/AfterTypeCheck/BinaryExpr.cpp
src/Sema/Desugar/AfterTypeCheck/CallExpr.cpp
src/Sema/Desugar/AfterTypeCheck/Coalescing.cpp
src/Sema/Desugar/AfterTypeCheck/Create.cpp
src/Sema/Desugar/AfterTypeCheck/EffectHandlers.cpp
src/Sema/Desugar/AfterTypeCheck/ForInExpr.cpp
src/Sema/Desugar/AfterTypeCheck/IsExpr.cpp
src/Sema/Desugar/AfterTypeCheck/Package.cpp
src/Sema/Desugar/AfterTypeCheck/RangeExpr.cpp
src/Sema/Desugar/AfterTypeCheck/SemanticUsageCollector.cpp
src/Sema/Desugar/AfterTypeCheck/SpawnExpr.cpp
src/Sema/Desugar/AfterTypeCheck/StrInterpolationExpr.cpp
src/Sema/Desugar/AfterTypeCheck/TryExpr.cpp
src/Sema/Desugar/AutoBoxing.h
src/Sema/Desugar/DesugarAfterInstantiation.cpp
src/Sema/Desugar/DesugarBeforeTypeCheck.cpp
src/Sema/Desugar/DesugarInTypeCheck.cpp
src/Sema/Desugar/DesugarMacro.cpp
src/Sema/Diags.cpp
src/Sema/Diags.h
src/Sema/EliminateRecursiveTypes.cpp
src/Sema/EnumSugarChecker.cpp
src/Sema/EnumSugarTargetsFinder.cpp
src/Sema/EnumSugarTargetsFinder.h
src/Sema/ExtendBoxMarker.cpp
src/Sema/ExtendBoxMarker.h
src/Sema/ExtraScopes.cpp
src/Sema/ExtraScopes.h
src/Sema/FFI/CFFICheck.cpp
src/Sema/GenericInstantiation/GenericInstantiationContext.cpp
src/Sema/GenericInstantiation/GenericInstantiationManagerImpl.cpp
src/Sema/GenericInstantiation/GenericInstantiationManagerImpl.h
src/Sema/GenericInstantiation/ImplUtils.h
src/Sema/GenericInstantiation/InstantiatedExtendRecorder.cpp
src/Sema/GenericInstantiation/InstantiatedExtendRecorder.h
src/Sema/GenericInstantiation/PartialInstantiation.cpp
src/Sema/GenericInstantiation/PartialInstantiation.h
src/Sema/IncrementalUtils.cpp
src/Sema/InheritanceChecker/BuiltInInheritanceHelper.cpp
src/Sema/InheritanceChecker/GenericInheritanceChecker.cpp
src/Sema/InheritanceChecker/InstantiatedChecker.cpp
src/Sema/InheritanceChecker/MemberSignature.h
src/Sema/InheritanceChecker/MergeInheritedMemberHelper.cpp
src/Sema/InheritanceChecker/StructInheritanceChecker.cpp
src/Sema/InheritanceChecker/StructInheritanceChecker.h
src/Sema/JoinAndMeet.cpp
src/Sema/JoinAndMeet.h
src/Sema/LegalityOfUsage/CheckInternalTypeUse.cpp
src/Sema/LegalityOfUsage/GlobalVarChecker.cpp
src/Sema/LegalityOfUsage/InitializationChecker.cpp
src/Sema/LegalityOfUsage/LegalityOfUsage.cpp
src/Sema/LocalTypeArgumentSynthesis.cpp
src/Sema/LocalTypeArgumentSynthesis.h
src/Sema/LookUpImpl.cpp
src/Sema/MultiTypeSubstUtils.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/ASTFactory.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/DesugarJArray.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/DesugarJavaImplSuperConstructorCall.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/DesugarJavaMirror.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/DesugarTypeCheckingAndCasting.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/DesugarTypeCheckingAndCasting.h
src/Sema/NativeFFI/Java/AfterTypeCheck/DiagsInterop.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/EscapeChecks.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/ExclusiveScope.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/ExclusiveScope.h
src/Sema/NativeFFI/Java/AfterTypeCheck/GenerateInJavaImplReferenceWrapper.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/GenerateInJavaImplRegistryCompanion.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/GenerateJavaImplApiStub.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/GenerateJavaMirrorApiStub.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/GenerateNativeBridgeForJavaImpl.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/InteropLibBridge.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/InteropLibBridge.h
src/Sema/NativeFFI/Java/AfterTypeCheck/JniBridge.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/PopulateJavaMirrorStubs.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/RewriteJavaImplReferenceWrapperFields.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/TypeCheckJavaInterop.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/Utils.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/Utils.h
src/Sema/NativeFFI/Java/CachingApi/JClassCache.cpp
src/Sema/NativeFFI/Java/CachingApi/JFieldIdCache.cpp
src/Sema/NativeFFI/Java/CachingApi/JMethodIdCache.cpp
src/Sema/NativeFFI/Java/JavaCodeGenerator/JavaSourceCodeGenerator.cpp
src/Sema/NativeFFI/Java/JavaCodeGenerator/JavaSourceCodeGenerator.h
src/Sema/NativeFFI/Java/JavaMemberSignature.cpp
src/Sema/NativeFFI/Java/Utils.cpp
src/Sema/NativeFFI/Java/Utils.h
src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/DesugarImpls.cpp
src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/DesugarMirrors.cpp
src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/GenerateObjCImplMembers.cpp
src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/InsertBaseCtorBody.cpp
src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/MoveImplMembersToRegCompanion.cpp
src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/RewriteObjCBlockConstruction.cpp
src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/RewriteObjCFuncCall.cpp
src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/RewriteObjCPointerAccess.cpp
src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/RewriteObjCTypechecks.cpp
src/Sema/NativeFFI/ObjC/AfterTypeCheck/Utils/AfterTypeCheckASTTransformer.cpp
src/Sema/NativeFFI/ObjC/ObjCCodeTranspiler/ObjCParamMapper.cpp
src/Sema/NativeFFI/ObjC/ObjCCodeTranspiler/ObjCParamMapper.h
src/Sema/NativeFFI/ObjC/ObjCCodeTranspiler/Transpiler.cpp
src/Sema/NativeFFI/ObjC/ObjCCodeTranspiler/Transpiler.h
src/Sema/NativeFFI/ObjC/TypeCheck/CheckImplInheritMirror.cpp
src/Sema/NativeFFI/ObjC/TypeCheck/CheckInitMethod.cpp
src/Sema/NativeFFI/ObjC/TypeCheck/CheckMemberTypes.cpp
src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp
src/Sema/NativeFFI/ObjC/Utils/ASTFactory.h
src/Sema/NativeFFI/ObjC/Utils/ASTQuery.cpp
src/Sema/NativeFFI/ObjC/Utils/InteropLibBridge.cpp
src/Sema/NativeFFI/ObjC/Utils/TypeMapper.cpp
src/Sema/NativeFFI/ObjC/Utils/TypeMapper.h
src/Sema/NativeFFI/Utils.cpp
src/Sema/NativeFFI/Utils.h
src/Sema/NodeContext.h
src/Sema/OverrideFunctionResolver.cpp
src/Sema/OverrideFunctionResolver.h
src/Sema/PatternUsefulness.cpp
src/Sema/PreCheck.cpp
src/Sema/Promotion.cpp
src/Sema/Promotion.h
src/Sema/Test/MockManager.cpp
src/Sema/Test/MockManager.h
src/Sema/Test/MockSupportManager.cpp
src/Sema/Test/MockSupportManager.h
src/Sema/Test/MockUtils.cpp
src/Sema/Test/MockUtils.h
src/Sema/Test/TestManager.cpp
src/Sema/TyVarConstraintGraph.h
src/Sema/TypeArgumentInference.cpp
src/Sema/TypeCheckAccess.cpp
src/Sema/TypeCheckAnnotation.cpp
src/Sema/TypeCheckBuiltinExpr.cpp
src/Sema/TypeCheckCall.cpp
src/Sema/TypeCheckClassLike.cpp
src/Sema/TypeCheckDecl.cpp
src/Sema/TypeCheckExpr.cpp
src/Sema/TypeCheckExpr/AssignExpr.cpp
src/Sema/TypeCheckExpr/BinaryExpr.cpp
src/Sema/TypeCheckExpr/Block.cpp
src/Sema/TypeCheckExpr/Diags.cpp
src/Sema/TypeCheckExpr/IfAvailableExpr.cpp
src/Sema/TypeCheckExpr/IfExpr.cpp
src/Sema/TypeCheckExpr/IncOrDecExpr.cpp
src/Sema/TypeCheckExpr/IsAsExprs.cpp
src/Sema/TypeCheckExpr/JumpExpr.cpp
src/Sema/TypeCheckExpr/LambdaExpr.cpp
src/Sema/TypeCheckExpr/LitConstExpr.cpp
src/Sema/TypeCheckExpr/LoopExprs.cpp
src/Sema/TypeCheckExpr/NameReferenceExpr.cpp
src/Sema/TypeCheckExpr/OptionalChainExpr.cpp
src/Sema/TypeCheckExpr/ParenExpr.cpp
src/Sema/TypeCheckExpr/PerformExpr.cpp
src/Sema/TypeCheckExpr/QuoteExpr.cpp
src/Sema/TypeCheckExpr/RangeExpr.cpp
src/Sema/TypeCheckExpr/ResumeExpr.cpp
src/Sema/TypeCheckExpr/ReturnExpr.cpp
src/Sema/TypeCheckExpr/SpawnExpr.cpp
src/Sema/TypeCheckExpr/SubscriptExpr.cpp
src/Sema/TypeCheckExpr/SynchronizedExpr.cpp
src/Sema/TypeCheckExpr/ThrowExpr.cpp
src/Sema/TypeCheckExpr/TryExpr.cpp
src/Sema/TypeCheckExpr/TupleLit.cpp
src/Sema/TypeCheckExpr/TypeConvExpr.cpp
src/Sema/TypeCheckExpr/UnaryExpr.cpp
src/Sema/TypeCheckExtend.cpp
src/Sema/TypeCheckForLSP.cpp
src/Sema/TypeCheckGeneric.cpp
src/Sema/TypeCheckMatchExpr.cpp
src/Sema/TypeCheckModal.cpp
src/Sema/TypeCheckOverflow.cpp
src/Sema/TypeCheckPattern.cpp
src/Sema/TypeCheckReference.cpp
src/Sema/TypeCheckType.cpp
src/Sema/TypeCheckUtil.cpp
src/Sema/TypeCheckUtil.h
src/Sema/TypeChecker.cpp
src/Sema/TypeCheckerImpl.h
src/Sema/TypeManager.cpp
src/Sema/Utils.cpp
unittests/AST/CMakeLists.txt
unittests/AST/CloneTest.cpp
unittests/AST/ModalTyTest.cpp
unittests/AST/SearchTest.cpp
unittests/AST/ToStringTest.cpp
unittests/Basic/EngineTest.cpp
unittests/CHIR/CHIRDeSerialzierTest.cpp
unittests/CHIR/CHIRSerialzierTest.cpp
unittests/CodeGen/CGTest.h
unittests/CodeGen/MangleTypeTest.cpp
unittests/CodeGen/ModalMangleTest.cpp
unittests/Demangle/DemangleTest.cpp
unittests/Lex/LexerTest.cpp
unittests/Macro/NodeSerializationTest.cpp
unittests/Modules/CangjieFiles/coremock.cj
unittests/Modules/PackageTest.cpp
unittests/Parse/CMakeLists.txt
unittests/Parse/CheckCjdTest.cpp
unittests/Parse/ParseTypeTest.cpp
unittests/Parse/ParserTest.cpp
unittests/Parse/ParserTest2.cpp
unittests/Sema/OverrideFunctionResolverTest.cpp
unittests/Sema/TypeCheckerTest.cpp
unittests/TestCompilerInstance/TestCompilerInstance.cpp
unittests/Utils/CMakeLists.txt
unittests/Utils/CastTyTests.cpp
```

</details>

### Modal development branch history

This is the complete source-of-record list for the 91 branch-only commits by Git ancestry. The count for each row includes all paths in its first-parent delta. The modal branch includes synchronization merges and work subsequently integrated in the main feature. Inspect a branch commit's exact paths with `git diff --no-renames --name-status <commit>^1 <commit>`. The union is below.

| Commit | Date | Subject | Changed paths |
| --- | --- | --- | ---: |
| `58c13c7e` | 2026-11-05 | !2350 merge bugfix_if into feature/modal-type | 9 |
| `13bde59c` | 2026-11-03 | fix: fix to spec changes | 9 |
| `8a3a8937` | 2026-11-03 | !2349 merge bugfix_ohos_local_mode into feature/modal-type | 7 |
| `63269aa1` | 2026-11-02 | fix: remove local mode on ohos | 7 |
| `55f48b9b` | 2026-10-31 | !2312 merge feat_experimental_local into feature/modal-type | 39 |
| `8822420f` | 2026-10-27 | feat: add enable local option | 39 |
| `702bfeba` | 2026-10-30 | !2333 merge bugfix_chir_checker into feature/modal-type | 9 |
| `4f78432a` | 2026-10-30 | fix: chir checker | 9 |
| `2028c632` | 2026-10-28 | !2311 merge up_modal-type into feature/modal-type | 1 |
| `f9f5d60d` | 2026-10-27 | fix: delete bool return of startlocalregion | 1 |
| `cd972291` | 2026-10-27 | !2306 merge bugfix_region_in_wrapper into feature/modal-type | 2 |
| `6394fca4` | 2026-10-26 | fix: region in wrapper func | 2 |
| `f73d9033` | 2026-10-27 | !2278 merge feature/modal-type into feature/modal-type | 4 |
| `13149d53` | 2026-10-26 | fix: roll back the demangle incompatibilities change | 2 |
| `f1bae8c3` | 2026-10-20 | test: add unittest | 2 |
| `ef9ec150` | 2026-10-22 | fix: debuginfo of zero size gloabal var | 1 |
| `9f0eda6a` | 2026-10-23 | !2280 merge bugfix_dead_code_init into feature/modal-type | 8 |
| `f15a1597` | 2026-10-20 | fix: exclave init check | 8 |
| `5df0dbb1` | 2026-10-22 | !2271 merge bugfix_set_region_ret_type into feature/modal-type | 11 |
| `9256f64b` | 2026-10-20 | fix: mark CJ_MCC_EndLocalRegion as notail to keep correct region owner | 4 |
| `51bef581` | 2026-10-19 | fix: set region when return type is local | 10 |
| `aeb32a32` | 2026-10-20 | !2253 merge bugfix_cast into feature/modal-type | 33 |
| `ff9e238b` | 2026-10-15 | fix: cast mode failures | 28 |
| `a17119e4` | 2026-10-14 | fix: chir translation bugs | 9 |
| `d92ecdf6` | 2026-10-19 | !2270 merge bugfix_hhx_261019 into feature/modal-type | 11 |
| `42813dfd` | 2026-08-27 | fix: fixed GetTopOverriddenFunc return no relationship func | 11 |
| `a0665559` | 2026-10-15 | !2216 merge bugfix_set_region into feature/modal-type | 17 |
| `06bb3f04` | 2026-10-13 | fix: start region | 17 |
| `92b0c44b` | 2026-10-15 | !2221 merge bugfix_hhx_261009 into feature/modal-type | 3 |
| `aff12041` | 2026-10-12 | fix: let the expected type resolve a pending ideal | 2 |
| `b99643cb` | 2026-10-10 | fix: resolve pending ideal nested in a function type | 1 |
| `f966685a` | 2026-10-14 | !2196 merge bugfix_modal_spec into feature/modal-type | 43 |
| `e4e6c4fb` | 2026-09-28 | fix: bugs | 24 |
| `dc172386` | 2026-09-24 | fix: hlt cases | 2 |
| `d655e40c` | 2026-09-22 | fix: fix according to spec | 22 |
| `91c8e90f` | 2026-10-13 | !2231 merge feature/modal-type into feature/modal-type | 2 |
| `56c8f206` | 2026-10-12 | fix: fast path for MUST2MUST | 2 |
| `00c3c9b3` | 2026-09-30 | !2132 merge bugfix_hhx_0911 into feature/modal-type | 13 |
| `d75aa20b` | 2026-09-29 | fix: address review comments on modal inference | 11 |
| `6a238c64` | 2026-09-11 | fix: resolve modal inference bugs for lambda params and overload resolution | 6 |
| `d5d89f4a` | 2026-09-05 | fix: use IDEAL modal for lambda parameter type inference | 9 |
| `3f02ad08` | 2026-09-30 | !2198 merge bugfix_hhx_0924 into feature/modal-type | 2 |
| `b59fbfa5` | 2026-09-24 | fix: use context mode for enum ctor result in inference | 2 |
| `89039ee7` | 2026-09-28 | !2157 merge feat_local_mode_pub into feature/modal-type | 17 |
| `0627dca8` | 2026-09-18 | fix: mode mark in macro | 7 |
| `0f867c87` | 2026-09-17 | fix: ambiguous nested call of literal | 7 |
| `2e5187fe` | 2026-09-17 | fix: adapt cjmp | 5 |
| `83566f21` | 2026-09-28 | !2173 merge bugfix_start_region into feature/modal-type | 3 |
| `f86567a8` | 2026-09-22 | fix: start region | 3 |
| `00b8ed8c` | 2026-09-21 | !2162 merge perf_local into feature/modal-type | 3 |
| `598c3add` | 2026-09-18 | feat: optimize the implementation of local type | 3 |
| `3430d3e9` | 2026-09-17 | !2131 merge private_feat_local_mode_pub into feature/modal-type | 22 |
| `4fdb9ff0` | 2026-09-16 | fix: codecheck | 1 |
| `51343457` | 2026-09-15 | fix: node stack | 3 |
| `ae652bb3` | 2026-09-15 | fix: ideal string | 3 |
| `9b1673fb` | 2026-09-15 | fix: local string array creation | 6 |
| `d5588939` | 2026-09-14 | fix: null pointer in desugared call args check | 3 |
| `97317c5c` | 2026-09-10 | fix: local enum | 4 |
| `02e0905b` | 2026-09-10 | fix: type mismatched in enum constructor | 3 |
| `75d7279f` | 2026-09-09 | fix: prop override check | 2 |
| `cb158c1c` | 2026-09-09 | fix: some write_generic | 6 |
| `d824ab98` | 2026-09-09 | fix: enum ctor call type check | 2 |
| `d81d37e1` | 2026-09-10 | !2065 merge feat_local_mode_pub into feature/modal-type | 414 |
| `a293e921` | 2026-09-09 | fix: disallow abstract exclave func | 8 |
| `8b54ec2d` | 2026-09-07 | fix: translate modal type | 20 |
| `305d17f9` | 2026-09-06 | fix: allow extend copyable interface | 5 |
| `f79fc4f0` | 2026-09-05 | fix: objc arg check | 2 |
| `e8a5a938` | 2026-09-02 | fix: codecheck | 1 |
| `bb9eac77` | 2026-09-02 | fix: fun ref check | 1 |
| `ee060fb7` | 2026-09-01 | fix: demangle for model type | 3 |
| `3b42115b` | 2026-09-01 | fix: nested call ambiguation | 8 |
| `1e0cb32f` | 2026-08-31 | fix: adapt macro serialization | 8 |
| `7c8fa184` | 2026-09-01 | fix: bug in closure conversion | 2 |
| `31f9f730` | 2026-08-31 | fix: write exclave modifier into cjo | 14 |
| `95241a02` | 2026-08-31 | fix: rules about start region | 4 |
| `79c22f0e` | 2026-08-29 | fix: ci errors | 7 |
| `6c360b78` | 2026-08-28 | fix: exclave check | 1 |
| `1161bc14` | 2026-08-21 | fix: fixed extend inhert | 5 |
| `94ebb89b` | 2026-08-21 | fix: add unittest case for bugfix | 8 |
| `550ba41d` | 2026-08-19 | fix: add check implment check of srcImported code depend | 6 |
| `e6934ff9` | 2026-08-26 | fix: unittests | 2 |
| `704d6eeb` | 2026-08-26 | feat: compiler adaptation about assign local generic | 5 |
| `d285da4e` | 2026-08-26 | fix: codecheck | 3 |
| `6f949d2e` | 2026-08-26 | fix: mismatch in closure conversion | 2 |
| `a88f47ec` | 2026-08-24 | fix: codecheck | 23 |
| `881e9894` | 2026-08-24 | fix: type mismatched | 3 |
| `652036c7` | 2026-08-24 | fix: codecheck | 7 |
| `2adb9476` | 2026-08-24 | feat: new mangle for model type | 10 |
| `18fbe6d5` | 2026-08-24 | feat: add local mode implementation | 397 |
| `964927bb` | 2026-09-08 | !2117 merge feat_codeowners into feature/modal-type | 1 |
| `02d62874` | 2026-09-08 | fix: change codeowners in modal type | 1 |

<details>
<summary>Union of first-parent changed paths on the modal development branch</summary>

```text
.gitcode/CODEOWNERS
CMakeLists.txt
demangler/DeCompression.cpp
demangler/Demangler.cpp
demangler/Demangler.h
include/cangjie/AST/ASTContext.h
include/cangjie/AST/ASTKind.inc
include/cangjie/AST/ASTModalInfo.h
include/cangjie/AST/Cache.h
include/cangjie/AST/Clone.h
include/cangjie/AST/Create.h
include/cangjie/AST/ModalInfo.h
include/cangjie/AST/Node.h
include/cangjie/AST/TypeKind.inc
include/cangjie/AST/Types.h
include/cangjie/AST/Utils.h
include/cangjie/AST/Walker.h
include/cangjie/Basic/DiagRefactor/DiagnosticParser.def
include/cangjie/Basic/DiagRefactor/DiagnosticSema.def
include/cangjie/Basic/DiagnosticEngine.h
include/cangjie/Basic/DiagnosticSema.def
include/cangjie/CHIR/AST2CHIR/AST2CHIR.h
include/cangjie/CHIR/AST2CHIR/TranslateASTNode/Translator.h
include/cangjie/CHIR/AST2CHIR/Utils.h
include/cangjie/CHIR/Analysis/ConstAnalysis.h
include/cangjie/CHIR/CHIR.h
include/cangjie/CHIR/Checker/CHIRChecker.h
include/cangjie/CHIR/IR/AttributeInfo.h
include/cangjie/CHIR/IR/CHIRBuilder.h
include/cangjie/CHIR/IR/CHIRContext.h
include/cangjie/CHIR/IR/Expression/ExprKind.inc
include/cangjie/CHIR/IR/Expression/Expression.h
include/cangjie/CHIR/IR/Expression/Terminator.h
include/cangjie/CHIR/IR/IntrinsicKind.h
include/cangjie/CHIR/IR/Type/CHIRType.h
include/cangjie/CHIR/IR/Type/StructDef.h
include/cangjie/CHIR/IR/Type/Type.h
include/cangjie/CHIR/IR/Value/Value.h
include/cangjie/CHIR/Interpreter/CHIR2BCHIR.h
include/cangjie/CHIR/Optimization/UnitUnify.h
include/cangjie/CHIR/Transformation/ClosureConversion.h
include/cangjie/CHIR/Transformation/GenerateVTable/WrapVirtualFunc.h
include/cangjie/CHIR/Transformation/SetMemRegion.h
include/cangjie/CHIR/Utils/CHIRCasting.h
include/cangjie/CHIR/Utils/UserDefinedType.h
include/cangjie/CHIR/Utils/Utils.h
include/cangjie/Driver/Toolchains/ToolChain.h
include/cangjie/Frontend/CompilerInstance.h
include/cangjie/Lex/Lexer.h
include/cangjie/Lex/Tokens.inc
include/cangjie/Macro/MacroCommon.h
include/cangjie/Macro/NodeSerialization.h
include/cangjie/Mangle/BaseMangler.h
include/cangjie/Mangle/CHIRManglingUtils.h
include/cangjie/Mangle/MangleUtils.h
include/cangjie/Modules/ASTSerialization.h
include/cangjie/Modules/CjoManager.h
include/cangjie/Modules/ImportManager.h
include/cangjie/Option/Option.h
include/cangjie/Option/Options.inc
include/cangjie/Parse/Parser.h
include/cangjie/Sema/CommonTypeAlias.h
include/cangjie/Sema/IncrementalUtils.h
include/cangjie/Sema/TypeChecker.h
include/cangjie/Sema/TypeManager.h
include/cangjie/Utils/Casting.h
include/cangjie/Utils/ConstantsUtils.h
include/cangjie/Utils/ParallelUtil.h
cangjie_compiler/schema/ModuleFormat.fbs
cangjie_compiler/schema/NodeFormat.fbs
cangjie_compiler/schema/PackageFormat.fbs
src/AST/ASTContext.cpp
src/AST/ASTTypeValidator.cpp
src/AST/CMakeLists.txt
src/AST/Cache.cpp
src/AST/Clone.cpp
src/AST/Create.cpp
src/AST/ModalInfo.cpp
src/AST/Node.cpp
src/AST/PrintNode.cpp
src/AST/Types.cpp
src/AST/Utils.cpp
src/AST/Walker.cpp
src/Basic/DiagnosticEmitter.cpp
src/Basic/DiagnosticEngine.cpp
src/CHIR/AST2CHIR/AST2CHIR.cpp
src/CHIR/AST2CHIR/AST2CHIRChecker.cpp
src/CHIR/AST2CHIR/ASTPackage2CHIR.cpp
src/CHIR/AST2CHIR/CollectLocalConstDecl/CollectLocalConstDecl.cpp
src/CHIR/AST2CHIR/GlobalVarInitializer.cpp
src/CHIR/AST2CHIR/MarkClassHasInited.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateAnnotation.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateArrayExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateArrayLit.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateAssignExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateBinaryExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateCallExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateClassDecl.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateEnumDecl.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateExclaveExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateExtendDecl.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateForInExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateFuncDecl.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateIfExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateLambdaExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateLitConstExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateMatchExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateMemberAccess.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslatePointerExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateRefExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateReturnExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateSpawnExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateStructDecl.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateSubscriptExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateTryExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateTupleLit.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateTypeConvExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateUnaryExpr.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateVarDecl.cpp
src/CHIR/AST2CHIR/TranslateASTNode/TranslateVarWithPatternDecl.cpp
src/CHIR/AST2CHIR/TranslateASTNode/Translator.cpp
src/CHIR/AST2CHIR/Utils.cpp
src/CHIR/Analysis/ConstMemberVarCollector.cpp
src/CHIR/Analysis/DevirtualizationInfo.cpp
src/CHIR/CHIR.cpp
src/CHIR/Checker/CHIRChecker.cpp
src/CHIR/Checker/ComputeAnnotations.cpp
src/CHIR/IR/AttributeInfo.cpp
src/CHIR/IR/CHIRContext.cpp
src/CHIR/IR/Expression/Expression.cpp
src/CHIR/IR/Expression/Terminator.cpp
src/CHIR/IR/Type/CHIRType.cpp
src/CHIR/IR/Type/CustomTypeDef.cpp
src/CHIR/IR/Type/StructDef.cpp
src/CHIR/IR/Type/Type.cpp
src/CHIR/IR/Value/Value.cpp
src/CHIR/Interpreter/CHIR2BCHIR.cpp
src/CHIR/Interpreter/CHIR2BCHIR/TranslateOthersExpression.cpp
src/CHIR/Interpreter/CHIR2BCHIR/TranslateTerminatorExpression.cpp
src/CHIR/Optimization/BlockGroupCopyHelper.cpp
src/CHIR/Optimization/DeadCodeElimination.cpp
src/CHIR/Optimization/Devirtualization.cpp
src/CHIR/Optimization/LambdaInline.cpp
src/CHIR/Optimization/MergeBlocks.cpp
src/CHIR/Optimization/UnitUnify.cpp
src/CHIR/Serializer/CHIRDeserializer.cpp
src/CHIR/Serializer/CHIRSerializer.cpp
src/CHIR/Transformation/BoxRecursionValueType.cpp
src/CHIR/Transformation/ClosureConversion.cpp
src/CHIR/Transformation/FlatForInExpr.cpp
src/CHIR/Transformation/GenerateVTable/GenerateVTable.cpp
src/CHIR/Transformation/GenerateVTable/UpdateOperatorVTable.cpp
src/CHIR/Transformation/GenerateVTable/VTableGenerator.cpp
src/CHIR/Transformation/GenerateVTable/WrapVirtualFunc.cpp
src/CHIR/Transformation/SetMemRegion.cpp
src/CHIR/Utils/UserDefinedType.cpp
src/CHIR/Utils/Utils.cpp
src/CodeGen/Base/CGTypes/CGType.cpp
src/CodeGen/Base/ExprDispatcher/ConstantExprDispatcher.cpp
src/CodeGen/Base/ExprDispatcher/MemoryExprDispatcher.cpp
src/CodeGen/Base/ExprDispatcher/OtherExprDispatcher.cpp
src/CodeGen/Base/IntrinsicsDispatcher.cpp
src/CodeGen/Base/TupleExprImpl.cpp
src/CodeGen/Base/TypeCastImpl.cpp
src/CodeGen/CGModule.cpp
src/CodeGen/CJNative/CGTypeInfo.cpp
src/CodeGen/CJNative/CJNativeCGCFFI.cpp
src/CodeGen/CJNative/CJNativeGenMetadata.cpp
src/CodeGen/CJNative/CJNativeIRBuilder.cpp
src/CodeGen/CJNative/CJNativeIntrinsicsCall.cpp
src/CodeGen/CJNative/EmitPackageIR.cpp
src/CodeGen/EmitGlobalVariableIR.cpp
src/CodeGen/IRBuilder.cpp
src/CodeGen/IRBuilder.h
src/CodeGen/Utils/Constants.h
src/CodeGen/Utils/ModalWrite.cpp
src/CodeGen/Utils/ModalWrite.h
src/Driver/Toolchains/Gnu.cpp
src/Driver/Toolchains/MachO.cpp
src/Driver/Toolchains/ToolChain.cpp
src/Frontend/CompileStrategy.cpp
src/Frontend/CompilerInstance.cpp
src/Frontend/MergeAnnoFromCjd.cpp
src/FrontendTool/IncrementalCompilerInstance.cpp
src/IncrementalCompilation/IncrementalScopeAnalysis.cpp
src/IncrementalCompilation/PollutionAnalyzer.cpp
src/Lex/Lexer.cpp
src/Lex/LexerImpl.cpp
src/Lex/LexerImpl.h
src/Macro/ExprSerialization.cpp
src/Macro/MacroCommon.cpp
src/Macro/MacroEvaluation.cpp
src/Macro/MacroExpansion.cpp
src/Macro/MacroProcess.cpp
src/Macro/NodeSerialization.cpp
src/Mangle/BaseMangler.cpp
src/Mangle/CHIRManglingUtils.cpp
src/Mangle/CHIRTypeManglingUtils.cpp
src/Modules/ASTSerialization/ASTLoader.cpp
src/Modules/ASTSerialization/ASTLoaderImpl.h
src/Modules/ASTSerialization/ASTSerializeUtils.cpp
src/Modules/ASTSerialization/ASTSerializeUtils.h
src/Modules/ASTSerialization/ASTWriter.cpp
src/Modules/ASTSerialization/ASTWriterImpl.h
src/Modules/ASTSerialization/ExprLoader.cpp
src/Modules/ASTSerialization/ExprWriter.cpp
src/Modules/ASTSerialization/ReferenceLoader.cpp
src/Modules/CjoManager.cpp
src/Modules/CjoManagerImpl.h
src/Modules/ImportManager.cpp
src/Option/Option.cpp
src/Option/OptionAction.cpp
src/Parse/ASTChecker.cpp
src/Parse/ASTHasher.cpp
src/Parse/AttachComment.cpp
src/Parse/NativeFFI/Java/JFFIParserImpl.cpp
src/Parse/NativeFFI/ObjC/OCFFIParserImpl.cpp
src/Parse/ParseAnnotations.cpp
src/Parse/ParseAtom.cpp
src/Parse/ParseCJMPDecl.cpp
src/Parse/ParseDecl.cpp
src/Parse/ParseExpr.cpp
src/Parse/ParseMacro.cpp
src/Parse/ParseModifiers.cpp
src/Parse/ParsePattern.cpp
src/Parse/ParseQuote.cpp
src/Parse/ParseType.cpp
src/Parse/Parser.cpp
src/Parse/ParserDiag.cpp
src/Parse/ParserImpl.cpp
src/Parse/ParserImpl.h
src/Parse/ParserModifierRules.cpp
src/Parse/ParserUtils.cpp
src/Sema/Assumption.cpp
src/Sema/CJMP/CheckCJMP.cpp
src/Sema/CJMP/MPTypeCheckerImpl.h
src/Sema/CJMP/Parameters.cpp
src/Sema/CalcConstExpr.cpp
src/Sema/CheckFuncInline.cpp
src/Sema/CheckFunctionLinkage.cpp
src/Sema/Collector.cpp
src/Sema/Collector.h
src/Sema/ConstEvaluationChecker.cpp
src/Sema/DeclAttributeChecker.cpp
src/Sema/Desugar/AfterTypeCheck.cpp
src/Sema/Desugar/AfterTypeCheck.h
src/Sema/Desugar/AfterTypeCheck/AsExpr.cpp
src/Sema/Desugar/AfterTypeCheck/BinaryExpr.cpp
src/Sema/Desugar/AfterTypeCheck/CallExpr.cpp
src/Sema/Desugar/AfterTypeCheck/Coalescing.cpp
src/Sema/Desugar/AfterTypeCheck/Create.cpp
src/Sema/Desugar/AfterTypeCheck/EffectHandlers.cpp
src/Sema/Desugar/AfterTypeCheck/ForInExpr.cpp
src/Sema/Desugar/AfterTypeCheck/IsExpr.cpp
src/Sema/Desugar/AfterTypeCheck/Package.cpp
src/Sema/Desugar/AfterTypeCheck/RangeExpr.cpp
src/Sema/Desugar/AfterTypeCheck/SemanticUsageCollector.cpp
src/Sema/Desugar/AfterTypeCheck/SpawnExpr.cpp
src/Sema/Desugar/AfterTypeCheck/StrInterpolationExpr.cpp
src/Sema/Desugar/AfterTypeCheck/TryExpr.cpp
src/Sema/Desugar/AfterTypeCheck/Utils.cpp
src/Sema/Desugar/AutoBoxing.h
src/Sema/Desugar/DesugarAfterInstantiation.cpp
src/Sema/Desugar/DesugarBeforeTypeCheck.cpp
src/Sema/Desugar/DesugarInTypeCheck.cpp
src/Sema/Desugar/DesugarMacro.cpp
src/Sema/Diags.cpp
src/Sema/Diags.h
src/Sema/EliminateRecursiveTypes.cpp
src/Sema/EnumSugarChecker.cpp
src/Sema/EnumSugarTargetsFinder.cpp
src/Sema/EnumSugarTargetsFinder.h
src/Sema/ExtendBoxMarker.cpp
src/Sema/ExtendBoxMarker.h
src/Sema/ExtraScopes.cpp
src/Sema/ExtraScopes.h
src/Sema/FFI/CFFICheck.cpp
src/Sema/GenericInstantiation/GenericInstantiationContext.cpp
src/Sema/GenericInstantiation/GenericInstantiationManagerImpl.cpp
src/Sema/GenericInstantiation/GenericInstantiationManagerImpl.h
src/Sema/GenericInstantiation/ImplUtils.h
src/Sema/GenericInstantiation/InstantiatedExtendRecorder.cpp
src/Sema/GenericInstantiation/InstantiatedExtendRecorder.h
src/Sema/GenericInstantiation/PartialInstantiation.cpp
src/Sema/GenericInstantiation/PartialInstantiation.h
src/Sema/IncrementalUtils.cpp
src/Sema/InheritanceChecker/BuiltInInheritanceHelper.cpp
src/Sema/InheritanceChecker/GenericInheritanceChecker.cpp
src/Sema/InheritanceChecker/InstantiatedChecker.cpp
src/Sema/InheritanceChecker/MemberSignature.h
src/Sema/InheritanceChecker/MergeInheritedMemberHelper.cpp
src/Sema/InheritanceChecker/StructInheritanceChecker.cpp
src/Sema/InheritanceChecker/StructInheritanceChecker.h
src/Sema/JoinAndMeet.cpp
src/Sema/JoinAndMeet.h
src/Sema/LegalityOfUsage/CheckInternalTypeUse.cpp
src/Sema/LegalityOfUsage/GlobalVarChecker.cpp
src/Sema/LegalityOfUsage/InitializationChecker.cpp
src/Sema/LegalityOfUsage/LegalityOfUsage.cpp
src/Sema/LocalTypeArgumentSynthesis.cpp
src/Sema/LocalTypeArgumentSynthesis.h
src/Sema/LookUpImpl.cpp
src/Sema/MultiTypeSubstUtils.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/DesugarJArray.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/DesugarJavaImplSuperConstructorCall.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/DesugarJavaMirror.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/DesugarTypeCheckingAndCasting.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/DesugarTypeCheckingAndCasting.h
src/Sema/NativeFFI/Java/AfterTypeCheck/DiagsInterop.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/EscapeChecks.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/GenerateInJavaImplReferenceWrapper.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/GenerateInJavaImplRegistryCompanion.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/GenerateJavaImplApiStub.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/GenerateNativeBridgeForJavaImpl.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/InteropLibBridge.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/InteropLibBridge.h
src/Sema/NativeFFI/Java/AfterTypeCheck/JniBridge.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/RewriteJavaImplReferenceWrapperFields.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/TypeCheckJavaInterop.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/Utils.cpp
src/Sema/NativeFFI/Java/AfterTypeCheck/Utils.h
src/Sema/NativeFFI/Java/JavaCodeGenerator/JavaSourceCodeGenerator.cpp
src/Sema/NativeFFI/Java/JavaCodeGenerator/JavaSourceCodeGenerator.h
src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/CheckObjCFuncTypeArguments.cpp
src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/CheckObjCPointerTypeArguments.cpp
src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/DesugarImpls.cpp
src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/DesugarMirrors.cpp
src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/InsertBaseCtorBody.cpp
src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/RewriteObjCBlockConstruction.cpp
src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/RewriteObjCFuncCall.cpp
src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/RewriteObjCPointerAccess.cpp
src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/RewriteObjCTypechecks.cpp
src/Sema/NativeFFI/ObjC/BeforeTypeCheck/Desugar.cpp
src/Sema/NativeFFI/ObjC/ObjCCodeTranspiler/ObjCParamMapper.cpp
src/Sema/NativeFFI/ObjC/ObjCCodeTranspiler/ObjCParamMapper.h
src/Sema/NativeFFI/ObjC/ObjCCodeTranspiler/Transpiler.cpp
src/Sema/NativeFFI/ObjC/ObjCCodeTranspiler/Transpiler.h
src/Sema/NativeFFI/ObjC/TypeCheck/CheckImplInheritMirror.cpp
src/Sema/NativeFFI/ObjC/TypeCheck/CheckInitMethod.cpp
src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp
src/Sema/NativeFFI/ObjC/Utils/ASTFactory.h
src/Sema/NativeFFI/ObjC/Utils/InteropLibBridge.cpp
src/Sema/NativeFFI/ObjC/Utils/NameGenerator.cpp
src/Sema/NativeFFI/ObjC/Utils/TypeMapper.cpp
src/Sema/NativeFFI/ObjC/Utils/TypeMapper.h
src/Sema/NativeFFI/Utils.cpp
src/Sema/NativeFFI/Utils.h
src/Sema/NodeContext.h
src/Sema/OverrideFunctionResolver.cpp
src/Sema/OverrideFunctionResolver.h
src/Sema/PatternUsefulness.cpp
src/Sema/Plugin/PluginCustomAnnoChecker.cpp
src/Sema/PreCheck.cpp
src/Sema/Promotion.cpp
src/Sema/Promotion.h
src/Sema/Test/MockManager.cpp
src/Sema/Test/MockManager.h
src/Sema/Test/MockSupportManager.cpp
src/Sema/Test/MockSupportManager.h
src/Sema/Test/MockUtils.cpp
src/Sema/Test/MockUtils.h
src/Sema/Test/TestManager.cpp
src/Sema/TyVarConstraintGraph.h
src/Sema/TypeArgumentInference.cpp
src/Sema/TypeCheckAccess.cpp
src/Sema/TypeCheckAnnotation.cpp
src/Sema/TypeCheckBuiltinExpr.cpp
src/Sema/TypeCheckCall.cpp
src/Sema/TypeCheckClassLike.cpp
src/Sema/TypeCheckDecl.cpp
src/Sema/TypeCheckExpr.cpp
src/Sema/TypeCheckExpr/AssignExpr.cpp
src/Sema/TypeCheckExpr/BinaryExpr.cpp
src/Sema/TypeCheckExpr/Block.cpp
src/Sema/TypeCheckExpr/Diags.cpp
src/Sema/TypeCheckExpr/IfAvailableExpr.cpp
src/Sema/TypeCheckExpr/IfExpr.cpp
src/Sema/TypeCheckExpr/IncOrDecExpr.cpp
src/Sema/TypeCheckExpr/IsAsExprs.cpp
src/Sema/TypeCheckExpr/JumpExpr.cpp
src/Sema/TypeCheckExpr/LambdaExpr.cpp
src/Sema/TypeCheckExpr/LitConstExpr.cpp
src/Sema/TypeCheckExpr/LoopExprs.cpp
src/Sema/TypeCheckExpr/NameReferenceExpr.cpp
src/Sema/TypeCheckExpr/OptionalChainExpr.cpp
src/Sema/TypeCheckExpr/ParenExpr.cpp
src/Sema/TypeCheckExpr/PerformExpr.cpp
src/Sema/TypeCheckExpr/QuoteExpr.cpp
src/Sema/TypeCheckExpr/RangeExpr.cpp
src/Sema/TypeCheckExpr/ResumeExpr.cpp
src/Sema/TypeCheckExpr/ReturnExpr.cpp
src/Sema/TypeCheckExpr/SpawnExpr.cpp
src/Sema/TypeCheckExpr/SubscriptExpr.cpp
src/Sema/TypeCheckExpr/SynchronizedExpr.cpp
src/Sema/TypeCheckExpr/ThrowExpr.cpp
src/Sema/TypeCheckExpr/TryExpr.cpp
src/Sema/TypeCheckExpr/TupleLit.cpp
src/Sema/TypeCheckExpr/TypeConvExpr.cpp
src/Sema/TypeCheckExpr/UnaryExpr.cpp
src/Sema/TypeCheckExtend.cpp
src/Sema/TypeCheckForLSP.cpp
src/Sema/TypeCheckGeneric.cpp
src/Sema/TypeCheckMatchExpr.cpp
src/Sema/TypeCheckModal.cpp
src/Sema/TypeCheckOverflow.cpp
src/Sema/TypeCheckPattern.cpp
src/Sema/TypeCheckReference.cpp
src/Sema/TypeCheckType.cpp
src/Sema/TypeCheckUtil.cpp
src/Sema/TypeCheckUtil.h
src/Sema/TypeChecker.cpp
src/Sema/TypeCheckerImpl.h
src/Sema/TypeManager.cpp
src/Sema/Utils.cpp
unittests/AST/CMakeLists.txt
unittests/AST/ModalTyTest.cpp
unittests/AST/SearchTest.cpp
unittests/AST/ToStringTest.cpp
unittests/Basic/EngineTest.cpp
unittests/CHIR/CHIRDeSerialzierTest.cpp
unittests/CHIR/CHIRSerialzierTest.cpp
unittests/CodeGen/CGTest.h
unittests/CodeGen/MangleTypeTest.cpp
unittests/CodeGen/ModalMangleTest.cpp
unittests/Demangle/DemangleTest.cpp
unittests/Lex/LexerTest.cpp
unittests/Modules/CangjieFiles/coremock.cj
unittests/Modules/PackageTest.cpp
unittests/Parse/CMakeLists.txt
unittests/Parse/CheckCjdTest.cpp
unittests/Parse/ParserTest.cpp
unittests/Parse/ParserTest2.cpp
unittests/Sema/CMakeLists.txt
unittests/Sema/GetTopOverriddenFuncDeclTest.cpp
unittests/Sema/TypeCheckerTest.cpp
unittests/TestCompilerInstance/TestCompilerInstance.cpp
unittests/Utils/CMakeLists.txt
unittests/Utils/CastTyTests.cpp
```

</details>

### Recent CHIR, CodeGen and LLVM patch history

The index below includes every non-merge commit in the stated recent window that touched the compared CHIR or CodeGen source folders, CHIR headers or the LLVM patch. The alignment table above identifies the optimization candidates and existing cjcj equivalents.

<details>
<summary>Commit index for the recent optimization comparison</summary>

```text
310461bb 2026-11-20 perf(chir): cache vtable ancestors
aa135e31 2026-11-20 perf(codegen): reuse debug type data
ad4639e8 2026-11-20 perf(chir): reuse unchanged types
5f5c8d0b 2026-12-14 fix(codegen): pass the region flag to the invoke unbox write-back
b6be9661 2026-12-14 fix(codegen): make struct-to-generic cast boxes use the modal-aware barrier
9b98f30d 2026-12-12 fix(codegen): use modal-aware barrier for generic argument boxes
77fb1503 2026-12-10 fix: fix box creation when return copy type as local interface
1bb4fad9 2026-12-12 fix(codegen): trust class size only within the same root package
e746abbf 2026-12-12 fix(chir): avoid rethrowing on return from nested for-in loops
a23f43cc 2026-12-12 fix(codegen): register local-to-heap edges in debug call rewrite
afe58d3d 2026-12-11 fix(codegen): initialize a VArray from a parameter item
bd492fd2 2026-12-10 chore(llvm): update llvmPatch.diff from llvm-project 77c8a5e6
08c2dcde 2026-12-07 fix: numeric cast for bool rune and int
c942f652 2026-12-07 chore(llvm): update llvmPatch.diff from llvm-project 1c3e4a3f
e76513a4 2026-11-27 fix(sema): correct local mode type checking
af944b60 2026-12-03 fix(codegen): build float-to-int bound map key without modal suffix
b6bd8d02 2026-12-01 fix: signed rshift
f899ac46 2026-11-30 fix: div zero
9385d383 2026-11-30 fix: global var decl sort
b7d6780d 2026-11-27 fix(codegen): defer extension upper-bound checks until args match
78e44278 2026-11-30 fix: zero power
742648b5 2026-11-30 fix: float signed zero
8f5f5e19 2026-11-27 fix(codegen): keep extension predicate loads valid for all type args
64f78e86 2026-11-11 fix: range analysis
835f6e2e 2026-11-27 fix(interop): trim the ArkTS presets to ArkTSType and remove the dead carrier paths
993d8d20 2026-11-27 fix(interop): fail closed on malformed annotation records and constant shapes
0e6b59d0 2026-11-27 fix(interop): require the OHOS target and keep the modal type in CHIR
06d43e82 2026-11-26 feat(interop): deliver ArkTSFunc construction, preset carriers and hardened parsing
69f8d9d7 2026-11-23 fix(interop): align the ArkTS interop review details and lift block foreignName
6a07cddb 2026-11-23 fix(interop): complete the ArkTS interop review fixes
96b627a3 2026-11-23 fix(interop): align the rebased tree with current main
67739da4 2026-11-16 feat(interop): keep FOREIGN on prepared ArkTS declarations
a6036ce6 2026-11-18 fix(pct): honor unwind scopes and remap details under --cj-pct
07ecb544 2026-11-26 chore(llvm): update llvmPatch.diff from llvm-project 943c47b7
9ab2e408 2026-11-19 fix: refresh the var init signature when reusing the common part function
f8e91b3b 2026-11-25 fix: inst func after InvokeStatic opt
06b73039 2026-11-25 perf: remove redundant mask and in non-local
16e6a507 2026-11-24 fix(codegen): make generic-cast payload and struct-this box modal-aware
5472c28c 2026-11-23 fix(codegen): allocate enum constructions in the region their type demands
e8d164b2 2026-11-20 refactor(codegen): split ClassifyModalWrite into per-scenario classifiers
6a17fdbf 2026-11-20 fix(codegen): allocate boxed values in the region their box result type demands
06ae24b5 2026-11-20 fix(codegen): keep the local-aware barrier for aggregate member writes
29894bb4 2026-11-20 fix(codegen): classify member writes by the physical owner object
b4c3e966 2026-11-20 fix(codegen): classify local array element stores as maybe-local writes
c4930bf3 2026-11-19 fix: enforce modal interface boxing and return rules
b0a65cfa 2026-11-18 fix: add exclave attribute for lambda
39ffa86f 2026-11-18 fix: comment in AST2CHIR mentioning the issue
ba557374 2026-11-17 fix: remove the dereference of Extern mapped arguments, CHIR already does it
e16d1efe 2026-11-16 fix: dereference only Extern mapped arguments in compound assignments
76e3092a 2026-11-16 fix: recognise only implicit toExtern calls as conversions in CHIR
3fa275a9 2026-09-24 feat: foreign runtime and extern feature
369e05de 2026-11-19 chore(llvm): update llvmPatch.diff from llvm-project de924629
d689dfa7 2026-11-15 feat(pct): add --cj-pct compiler support for deterministic PCT testing
c65e4005 2026-11-16 fix: correct local mode validation and constructor lowering
d2ca37fb 2026-10-16 fix: remove catchResult argument, resolve it by mangled name
d6ec47ed 2026-11-13 refactor(codegen): exclusiveScope glue with Enter/Leave
61027449 2026-11-17 chore(llvm): update llvmPatch.diff from llvm-project 9a145861
179d7b65 2026-11-11 fix: correct local mode validation and overload resolution
81427ffd 2026-11-10 fix: rename local mode intrinsic
bcf2836c 2026-07-13 feat: emit VFE objType/inheritedType metadata for arbitrary generic arity
cbe393af 2026-11-10 fix: fix local mode bugs
cce390f7 2026-11-12 chore(llvm): update llvmPatch.diff from llvm-project 3d198f08
127f19b6 2026-11-11 chore(llvm): update llvmPatch.diff from llvm-project 5d5fa94b
50407f98 2026-11-10 fix: demangle for function modal type
f463f5a8 2026-11-10 fix: capture maybe local var in lambda
2e7b7dd9 2026-11-02 feat: local mode
d30f86e2 2026-11-02 fix: chir opt
c8a615d8 2026-11-04 fix: state analysis
b06e7144 2026-10-26 fix: compare full-width switch selector in const-eval interpreter instead of truncating it to 8 bits
a82f8ecb 2026-10-22 fix: debuginfo of zero size gloabal var
d31491df 2026-10-29 chore(llvm): update llvmPatch.diff from llvm-project 3782f837
e9fe0b0e 2026-10-27 fix: use with-TI body for dynamic generic struct methods
01bea105 2026-10-26 fix: merge block
523ab05c 2026-10-23 fix: only hide Unit.Val on non-local linkage to fix MinGW debug assert
18565063 2026-10-21 fix: mark class has inited
df49477b 2026-07-15 fix(cjmp): fix platform_in_common test
de050ee8 2026-10-22 fix: allow a specific member function to refine the common return type
8d8ff119 2026-10-22 fix: classify imported platform-side extends as specific at chir level
728c90d9 2026-10-14 fix(chir): avoid false unreachable warning after match guard
c3bab149 2026-10-21 feat: hide Unit.Val from the dynamic symbol table
e978d941 2026-10-22 chore(llvm): update llvmPatch.diff from llvm-project f4a5eec7
e34c2091 2026-10-20 fix: location info in const expression of function
d3904ac7 2026-10-01 feat: rename mirrors and impl into foreign and exported & diags format
810c5c77 2026-10-14 feat: hide static-GI typeInfo symbols from dynamic symbol table
3bda7b24 2026-03-19 fix: refactor ArrayMemCpyOrCopyTo loop structure
c9590777 2026-10-14 refactor: split CreateCFuncCallOrInvoke into helpers
1b753bd0 2026-10-14 fix: sign/zero-extend sub-word integer args in C func calls
dbb31b8f 2026-10-12 fix: redundant load elimination
d80f2f44 2026-10-15 chore(llvm): update llvmPatch.diff from llvm-project 4d9bf39a
2a5ac6dc 2026-10-10 fix: min of int mod -1
2a468452 2026-09-17 fix: improve InvokeStatic optimization, do more
```

</details>

### Reproduce the source checks

```sh
git -C /root/cj_build/cangjie_compiler remote -v
git -C /root/cj_build/cangjie_compiler log -n 20 --oneline
git -C /root/cj_build/cangjie_compiler show 1f6c947e213534907bcf5a5e46bc748ac3bb3951:src/CHIR/CHIR.cpp | nl -ba
git -C /root/cj_build/cangjie_compiler log --oneline 1f6c947e213534907bcf5a5e46bc748ac3bb3951..58c13c7e3d064f35ca39ea7c415035182d2fda2f
git -C /root/cj_build/cangjie_compiler log --no-merges --oneline 174db8f4..1f6c947e213534907bcf5a5e46bc748ac3bb3951 -- src/CHIR src/CodeGen include/cangjie/CHIR third_party/llvmPatch.diff
git -C /root/cj_build/worktrees/opt_003_cjcj show HEAD:packages/frontend/src/CodeGenBridge.cj | nl -ba
git -C /root/cj_build/llvm_rebase show d1c12cabc91811299e349ebc72abd8d8f220f8dc:llvm/lib/Passes/PassBuilderPipelines.cpp | nl -ba
```
