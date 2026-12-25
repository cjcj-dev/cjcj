# Tier 3: ThinLTO whole-program devirtualization for Cangjie virtual calls

Status: design. Nothing in this document is implemented yet.

Anchors are against `feat/devirt-3tier` after the `origin/master` 85b2b5f1c9
merge (cjcj), and against the pinned cjcj-llvm
`67b5e7e07a24013d13374ecc78bcf90bb1584eea` (`build/pins.json:6`). Line numbers
are `path:line` at those revisions.

## 1. Scope and relation to Tiers 1 and 2

| Tier | Where | What it proves | Soundness basis |
|------|-------|----------------|-----------------|
| 1 | CHIR (`packages/chir/src/opt/ArenaDevirtualization.cj`) | exact/final/closed receivers become direct `APPLY` | package-local class hierarchy plus `final`/`private`; open world never assumes absence of foreign subclasses |
| 2 | CHIR, late pass (`GuardTargets` at `ArenaDevirtualization.cj:353`, `GuardDispatch` at `:687`) | one visible concrete leaf in open world becomes `if (TypeInfo == Leaf) direct else INVOKE` | exact TypeInfo guard plus an untouched `INVOKE` fallback; at most `ARENA_OPEN_WORLD_GUARDS_PER_CALLER = 8` guards per caller (`:535`) |
| 3 | LLVM, ThinLTO link | slots whose implementation set is fixed across the **whole linked program** become direct calls with no guard | `!type` metadata on every function table plus `!vcall_visibility`, and the linker's knowledge of which modules are present |

Tier 3 only pays off where Tiers 1 and 2 cannot decide: hierarchies that span
packages, with all packages statically linked into one executable. Examples are
std interfaces implemented in user code, or user classes that override across
packages. It must never fire when a dynamically loaded Cangjie DSO could add an
implementation.

## 2. How a Cangjie virtual call is lowered today

### 2.1 codegen (cjcj `packages/codegen`)

`GenerateFuncPtrForNonAutoEnv` (`packages/codegen/src/InvokeImpl.cj:43`) emits
one of two runtime-lookup intrinsics:

* **Class receiver**: `llvm.cj.get.vtable.func(thisTI, introIdx, slot, introTI)`.
  - `introIdx` is `vtableSize(introType) - 1`, from `GetVTableSizeOf` (`InvokeImpl.cj:169`).
  - `slot` is `InvokeMethodOffset()` (`InvokeImpl.cj:55`).
  - It is built by `CallIntrinsicGetVTableFunc` (`IRBuilderTypeInfo.cj:143`), emitted at `InvokeImpl.cj:76`.
  - It is tagged `!IntroType` (`InvokeImpl.cj:78`).
* **Interface receiver**: `llvm.cj.get.mtable.func(thisTI, introTI, slot)` (`IRBuilderTypeInfo.cj:154`).
  - Its fused variant is `llvm.cj.get.mtable.func.outertype` (`IRBuilderTypeInfo.cj:166`), emitted at `InvokeImpl.cj:65` and `:70`.
* Both lookups are tagged with `!objType` (`InvokeImpl.cj:84`), the metadata that today's virtual function elimination (VFE) uses.

### 2.2 Data layout that the lookup walks

TypeInfo is 96 bytes, with 18 fields
(`packages/codegen/src/RuntimeLayout.cj:12-53`, generated from the runtime
header). The fields that matter here:

| index | offset | field | role |
|-------|--------|-------|------|
| 14 | 64 | `superTypeInfo` | parent chain |
| 15 | 72 | `vExtensionDataStart` | `ExtensionDef**`: one entry per inherited type, in vtable order |
| 16 | 80 | `mTableDesc` | inline MTable bitmap (`InlineMTable`, `ArenaCGTypeInfos.cj:778`) |

`ArenaCGTypeInfos.cj:240-246` fills `vExtensionDataStart` with a pointer into
the module's `NonExternalExtensionDefs` or `ExternalExtensionDefs` array
(`ArenaCGTypeInfos.cj:765`).

`InterfaceExtensionDef.CreateExtensionDefForType`
(`packages/codegen/src/InterfaceExtensionDef.cj:129`) builds one `ExtensionDef`
per (concrete type T, inherited type I):

* The name is `<mangle(T)>_ed_<qualified(I)>` (`:136`).
* `content[3]` is the `i16` table size.
* `content[7]` is the **function table** (`:149`).

`GenerateFuncTableForType` (`InterfaceExtensionDef.cj:482`) emits the function
table as a separate global:

```
@<mangle(T)>_ed_<qualified(I)>.ft = private constant [2N x i8*] [
    fn_0, ..., fn_{N-1},           ; slot i -> implementation (null if abstract)
    outerTI_0, ..., outerTI_{N-1}  ; slot i -> outer TypeInfo or TypeInfo fn
], "CJFuncTable"
```

* The global is created at `:489` and given `Private` linkage at `:513`.
* It gets the `CJFuncTable` attribute at `:515` (`Constants.cj:53`).
* The `ExtensionDef` itself is also `Private` (`:570`).

**This `.ft` array is the Cangjie analogue of a C++ vtable.** It is the object
that must carry `!type`.

### 2.3 cjcj-llvm lowering

* `int_cj_get_vtable_func` is defined at `llvm/include/llvm/IR/Intrinsics.td:657`, and `int_cj_get_mtable_func` at `:635`.
* At `-O2` and above the vtable intrinsic stays opaque through the main pipeline: `addCangjiePreOptPasses` runs `CJRuntimeLowering(Mode::DeferVTableFunc)` (`llvm/lib/Passes/PassBuilder.cpp:1194-1198`).
* It is lowered in `addCangjiePostOptPasses` by `CJRuntimeLowering(Mode::OnlyVTableFunc)` (`PassBuilder.cpp:1215-1216`). This runs **before the pre-link early return** (`:1221-1222`), so ThinLTO pre-link bitcode already contains the lowered form.

`replaceGetVTableFunc` (`llvm/lib/Transforms/Scalar/CJRuntimeLowering.cpp:872`) produces this:

```
LI0 = load ptr, TI + off(CIT_VTABLE)         ; :882  !virtual_call !invariant.load
LI1 = load ptr, LI0[introIdx]                ; :888  ExtensionDef*
call CJ_MCC_UpdateVMT(TI, introTI, LI1)      ; :910  slow path; publishes the table
LI2 = load ptr, &LI1->funcTable (ET_FUNC_TABLE) ; :917  == @..._ed_<I>.ft
LI3 = load ptr, LI2[slot]                    ; :921  !IntroType !func_table !invariant.load
    -> wrapped by llvm.cj.vfe.info when !objType is present
```

* `CIT_VTABLE` is the same field as `vExtensionDataStart` (`llvm/include/llvm/Transforms/Scalar/CJFillMetadata.h:43`).
* `ET_FUNC_TABLE` is defined at `CJFillMetadata.h:122`.
* The interface path, `replaceGetMTableFunc` (`CJRuntimeLowering.cpp:946`), calls into the runtime (`CJ_MCC_GetMTable`, `:108`) and returns a function pointer directly. **There is no table load for WPD to see.**

The existing LLVM-side helpers are:

* `CJDevirtualOpt` (`llvm/lib/Transforms/Scalar/CJDevirtualOpt.cpp`), which is intra-module and works on the unlowered intrinsic (`:49`, `:107`).
* VFE in `GlobalDCE`, which reads `!objType` and the slot from unlowered or `llvm.cj.vfe.info` sites (`llvm/lib/Transforms/IPO/GlobalDCE.cpp:679-690`).
* Upstream WPD and LowerTypeTests are already scheduled:
  - ThinLTO backend: `WholeProgramDevirtPass(nullptr, ImportSummary)` (`llvm/lib/Passes/PassBuilderPipelines.cpp:1618`).
  - Full LTO: `PassBuilderPipelines.cpp:1698` and `:1796`.

  Today they are no-ops for Cangjie, because nothing emits `!type` or `llvm.type.test`.

The cjcj driver already has `--lto=full|thin`:

* `LTOMode` is declared at `packages/option/src/OptionEnums.cj:85` and stored in `Option.cj:389`.
* `--thinlto-cache-dir` is set at `packages/driver/src/ToolOptions.cj:244`.
* Each platform's linker path branches on `IsLTOEnabled()`, for example `Linux_CJNATIVE.cj:59`.
* `--lto-keep-pkg-visibility` already exists (`Option.cj:1541`).

## 3. Design

### 3.1 Type identifiers

Every (introducing class I, slot table) pair gets an MDString type id:

```
!"_CJT.vt.<qualified(I)>"      ; class vtable slot tables
!"_CJT.mt.<qualified(I)>"      ; interface tables (phase 3 only)
```

* `qualified(I)` is the existing `ArenaQualifiedName(I)` string. It already appears in the `.ft` name (`InterfaceExtensionDef.cj:136`) and in `!IntroType` (`InvokeImpl.cj:78`), so the codegen and LLVM sides agree without a new mangling.
* Generic intro types use the **erased** qualified name, the same one `UnwindGenericRelateType` (`InvokeImpl.cj:84`) already produces for `!objType`. That is how one `.ft` serves every instantiation of a generic class.

### 3.2 `!type` on function tables (codegen)

In `GenerateFuncTableForType` (`InterfaceExtensionDef.cj:482`), when
`IsLTOEnabled()`:

* For every inherited **class** type `I` whose slots this `.ft` implements, attach
  `!type !{i64 0, !"_CJT.vt.<qualified(I)>"}`.
  - The offset is 0 because the slot index is applied to the `.ft` base pointer (`LI2`).
  - The slot byte offset is `slot * ptrsize`, and only the first half of the array holds functions.
* Do **not** attach `!type` to `outerTI` entries; WPD must only see `[0, N)`. Emit the table as `{[N x ptr], [N x ptr]}` with `inrange` on the first element's GEP, so that GlobalSplit (`PassBuilderPipelines.cpp:1792`) can split it.
* Attach `!vcall_visibility` (section 3.4).
* Linkage stays `Private`. ThinLTO promotes locals that are referenced from the summary, and WPD handles local vtables through the summary's `TypeIdCompatibleVtable` map. Do not make `.ft` external just for WPD.

### 3.3 `llvm.type.test` + `llvm.assume` at the call site (cjcj-llvm)

In `replaceGetVTableFunc`, after `LI2` (`CJRuntimeLowering.cpp:917`), and only
when the module flag `CJ.WPD` is set (written by cjcj codegen under
`--lto=thin|full`):

```
%t = call i1 @llvm.public.type.test(ptr %LI2, metadata !"_CJT.vt.<I>")
call void @llvm.assume(i1 %t)
%fp = load ptr, ptr gep(ptr %LI2, slot)   ; existing LI3
```

* `<I>` comes from the call's existing `!IntroType` operand (copied to `LI3` at `CJRuntimeLowering.cpp:921+`).
* Emit `llvm.public.type.test` (`Intrinsics.td:2069`), not `llvm.type.test`. LTO turns it into `llvm.type.test` only when whole-program visibility is asserted, and otherwise drops it. This makes the DSO rule in section 3.4 fail closed.
* The pattern is exactly what WPD's `findDevirtualizableCallsForTypeTest` matches: a type-tested pointer, then a constant-offset load, then an indirect call.
* Because this happens at `PassBuilder.cpp:1216`, before the pre-link return, `ModuleSummaryAnalysis` records `TypeTestAssumeVCalls` in the ThinLTO summary, and the backend WPD at `PassBuilderPipelines.cpp:1618` can resolve them.

Ordering constraints:

* `CJ_MCC_UpdateVMT` (`:910`) must stay **before** the type test. WPD replaces only the `LI3` load and indirect call. It keeps the `LI2` load, so the runtime side effect that publishes generic or extension tables is preserved.
  - When WPD succeeds, `LI2`/`UpdateVMT` may become dead only if UpdateVMT is provably a no-op for that `ExtensionDef`. That is out of scope; phase 2 keeps it.
* VFE (`GlobalDCE.cpp:679`) and WPD must agree on slots. `llvm.cj.vfe.info` wraps `LI3`, so WPD must look through it. Add a matcher in `DevirtModule::scanTypeTestUsers` (`llvm/lib/Transforms/IPO/WholeProgramDevirt.cpp:1848`) that treats `llvm.cj.vfe.info(load)` as the load. Alternatively, emit `vfe.info` after WPD in the backend; this is preferred because it is local to `CJRuntimeLowering`.

### 3.4 ABI and DSO boundary rules (soundness)

| Situation | `!vcall_visibility` | `public.type.test` lowered to `type.test`? |
|-----------|---------------------|--------------------------------------------|
| `--experimental --experimental-wpd --lto=thin`, closed executable, all Cangjie packages linked as bitcode (std included), reflection disabled, no `dlopen` of Cangjie packages | 0 (public) on `.ft` | yes (Linux driver passes `--lto-whole-program-visibility`) |
| `--lto=*`, output `dylib` / `staticlib` | 0 (public) | **no**, so the tests are dropped and calls stay indirect |
| executable linking any non-LTO Cangjie `.a`/`.so` (e.g. std shipped as native objects) | 0 | **no** |
| `.ft` of a type whose package is `IMPORTED` / external (`ArenaCGTypeInfos.cj:239`) | no `!type` emitted | n/a |
| `private` class inside one package, no `extend` from outside | 2 (translation unit) | yes, even without whole-program visibility |
| `sealed` hierarchy (all subclasses in the owning package) | 1 (linkage unit) only when the whole package is one LTO unit | yes, under `--lto` with whole-program visibility |

Further rules:

* **`extend` across packages.** An `extend` in package B can add an interface to a type from package A. This does not add class-vtable slots, so `_CJT.vt.*` is unaffected; it does affect `_CJT.mt.*` (phase 3).
* **Generics.** Instantiations are monomorphized per package and can be duplicated across packages. The `.ft` name contains `mangle(T)`, and Tier-2 `$P<tag>` naming (`ArenaClosureConversion.cj`, master `a29a5ccbff`) keeps package-local wrappers distinct. WPD must therefore see one `.ft` per instantiation per package. That is harmless, because all copies have identical slot contents.
* **Runtime-created tables.** `CJ_MCC_UpdateVMT` may install a table for a type that is only known at runtime: reflection instantiation, or `dlopen`. The executable-only, all-bitcode rule above is what excludes this. The driver must refuse whole-program visibility if `--dy-std` or any reflection-dynamic-load option is set.
* **Interop.** ObjC/Java mirror classes and `@C` types have no Cangjie `.ft`, so they never get `!type`, and calls through them stay indirect.

### 3.5 Driver

* `ToolOptions.cj:110`: under `IsLTOEnabled()`, add whole-program visibility only when the table in 3.4 allows it. Encode that decision as a new `Option.cj` predicate `LtoWholeProgramVisibility()`, alongside `IsFullLTOEnabled` (`Option.cj:859`).
* Codegen sets module flag `!"CJ.WPD" = i32 1` in `CGModule` construction (`CGModule.cj:187` already receives `isLTO`).

## 4. Phased rollout

1. **Phase 0: plumbing, no behavior change.**
   - Emit `!type`, `!vcall_visibility` and the module flag behind a hidden option `--enable-wpd-metadata`.
   - lit test in cjcj-llvm: a `.ll` with a Cangjie-shaped `.ft` and a lowered call site; `opt -passes=wholeprogramdevirt` must devirtualize a single-implementation slot.
   - cjcj codegen unit test in `packages/codegen/src/ArenaCodeGenMetadata_test.cj` asserting `!type` on `.ft`.
   - Gate: stage-3 self-build and std build are byte-identical with the option off.
2. **Phase 1: single-impl devirt, class vtables, full LTO executables.**
   - Enable `public.type.test` emission in `replaceGetVTableFunc` and whole-program visibility for the full-LTO executable case.
   - Measure on `tests/devirtualization/*` and the stdx benchmarks.
   - Gate: `tests/devirtualization/open_world/run.mjs` still passes. Its consumer-defined subclass must keep the library's call indirect when the library is linked as a non-LTO `.a`, which proves the fail-closed path.
3. **Phase 2: ThinLTO.**
   - Same as phase 1 under `--lto=thin`.
   - Verify that the summary contains `TypeIdCompatibleVtable` entries for promoted private `.ft`s.
   - Verify that `--thinlto-cache-dir` keys change when the type-id set changes.
   - Add a negative test: a dylib output with `--lto=thin` must keep every call indirect.
4. **Phase 3: interfaces.**
   - Replace the opaque `CJ_MCC_GetMTable` call with an inline-MTable fast path (the bitmap at TypeInfo +80) that loads an `.ft`, then type-test it with `_CJT.mt.*`.
   - This needs a runtime ABI review, because the MTable cache layout becomes compiler-visible.
5. **Phase 4: branch funnels and virtual constant propagation.**
   - Enable `-wholeprogramdevirt-branch-funnel-threshold` and uniform-return-value optimization once phases 1-2 are stable.
   - Retire the closed-world Tier-2 guards that WPD subsumes.

### 4.1 Rollout status

The implementation landed in three steps that do not map one-to-one onto the
plan above. "Step" below refers to these commits, not to the plan phases.

| Step | Commit | What it does |
|------|--------|--------------|
| 1 | cjcj `ff25715ab0` | Under `--lto`, codegen puts `!type !{i64 0, !"_CJT.vt.<qualified(I)>"}` on class `.ft` globals. Non-LTO output is unchanged. |
| 2 | cjcj-llvm `421a30caabca` (`feat/devirt-t3-llvm`) | Hidden `-cj-wpd-type-tests` in `CJRuntimeLowering`: lowering `llvm.cj.get.vtable.func` emits `llvm.public.type.test` + `llvm.assume` against the call's `!IntroType`, after `CJ_MCC_UpdateVMT`. `TypeMetadataUtils` looks through `llvm.cj.vfe.info`. A `llvm-lto2` ThinLTO lit test devirtualizes a single-impl slot under whole-program visibility and keeps it indirect without it. |
| 3 | cjcj, this change | Opt-in driver flag `--experimental-wpd`, which also needs `--experimental`. Only with `--lto=thin` does `OPTSetLTOOptions` (`packages/driver/src/ToolOptions.cj`) pass `-cj-wpd-type-tests` to the pre-link `opt` step, where `CJRuntimeLowering` runs before `--module-summary`. `--experimental-wpd` with `--lto=full` or without `--lto` is rejected at option validation, and `ShouldEmitWPDTypeTests()` (`Option.cj`) is false for those modes too. The flag is added to the serialized compile args only when set, so default builds are unchanged. Covered by `packages/driver/src/WPDTypeTests_test.cj`. |

| 4 | cjcj-llvm `f3e3c9b231ee`, cjcj | `LTOBackend` exposes the active partition's `ImportSummary` / `ExportSummary` on `PassBuilder`, `CJPipeline` forwards non-null summaries to the matching LTO builder (keeping `opt` CLI textual aliases when both are null), and `ToolOptions.GetLTOPostlinkPipeline` routes `--experimental-wpd` to `cangjie-thinlto-postlink`. |

For opt-in ThinLTO executables, `Linux_CJNATIVE.HasClosedWPDInputs` checks
the selected libraries before requesting whole-program visibility. The pass
plugin loads into `ld.lld` itself. An external shared library linked into
the program prevents the driver from requesting visibility.

Still open:

* Full-LTO WPD is deferred. Step 2 found that full-LTO virtual constant
  propagation needs the phase 4 work, so the flag is ThinLTO-only.
* The `opt` that `cjc` invokes must include cjcj-llvm `421a30caabca`, or it
  rejects `-cj-wpd-type-tests` as an unknown option. This only matters when
  the flag is passed.

## 5. Risks

* **UpdateVMT ordering.** Hoisting the table load above `CJ_MCC_UpdateVMT` reads an unpublished table. The `PassBuilder.cpp:1210-1214` comment already relies on "no LICM/GVN after this point". WPD in the ThinLTO backend runs **before** the backend's own LICM/GVN, so the backend pipeline must keep the call non-pure. `CJRuntimeLowering.cpp:895-908` already drops `readnone` and `willreturn`.
* **VFE interaction.** VFE removes `.ft` slots it proves unreachable. Under LTO, WPD must run first (upstream order), and VFE must treat `type.test` users as live. Add a regression test that VFE does not null a slot that WPD has turned into a direct call.
* **Code size.** Each `.ft` gains one `!type` per class ancestor. This is negligible next to the existing `!objType` and VFE metadata.

## Appendix: Tier 1/2 test coverage audit (CHIR)

Existing tests are in `packages/chir/src/opt/ArenaDevirtPerf_test.cj`, unless
another file is named.

| Edge case | Covered by |
|-----------|------------|
| final receiver | `finalClassReceiverDevirtualizesAndVirtualClassStaysVirtual`; `ArenaPhase5DOpt_test.cj` `devirtualizesInvokeForConcreteAndFinalReceivers` |
| open override keeps base dispatch | `guardedOverridesKeepBaseDispatchAndRequireLocalFinalLeaves` |
| open-world subclassing (foreign subclass possible) | `openWorldGuardsTheSingleLocalImplementorAndKeepsFallback`, `separateCompilationAndWideDispatchStayVirtual`, end-to-end `tests/devirtualization/open_world` |
| guarded monomorphic fallback path | `guardedInterfaceCallsKeepFallbackAndMergeResults`, `openWorldGuardedHitArmInlinesIntoCaller` |
| exception / `TRY_INVOKE` edge | `openWorldGuardsStopAtEightAndLeaveExceptionalEdgesAlone`, `rawMethodUsesCompatibleArgumentsAndCastsTryReturnOnSuccessEdge`; `ArenaPhase5DOpt_test.cj` `devirtualizesTryInvokeUsingClosedSingleImplementor` |
| multi-receiver polymorphism | `openWorldPolymorphicForeignPrivateAndInterpretedSitesStayVirtual`; the closed-world multi-leaf guard is in `guardedOverridesKeepBaseDispatchAndRequireLocalFinalLeaves` |
| `sealed` | `sealedFamilyCallsAFinalLeafDirectlyAndGuardsAnOpenLeafInOpenWorld` (a local `sealed` root whose descendants are all final or `sealed` is closed in open world too, so its single target is called directly; an `open` leaf keeps the guard), `sealedFamilyWithoutALocalProofKeepsTheGuardOrStaysVirtual` (non-sealed abstract middle class, CJMP `common`/`specific` or imported root, root from another package, private leaf), `sealedFamilyWithOverridingGrandchildStaysVirtual` |
| interface default method | `defaultOnlyImplementationDevirtualizesToTheInterfaceDefault`, `defaultOnlyImplementationWithoutProofStaysVirtual` (a foreign implementor keeps reaching its own override through the fallback) |
