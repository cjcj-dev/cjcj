package cjcj::codegen

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::basic.DiagnosticEngine
import cjcj::basic.Linkage as BasicLinkage
import cjcj::basic.LinkageToInt as BasicLinkageIndex
import cjcj::chir.{ARENA_INVALID_ID, Attribute, FuncKind}
import cjcj::option.{GlobalOptions, MaybeUInt64, OSType, OptimizationLevel, StableHashString}

@Test
public class UniversalMultiObjectApcTest {
    @TestCase
    public func packageInitOnceFlagsArePinnedToMainModule(): Unit {
        let b = CGFixture("split_flag_pkg")
        let fTy = b.GetFuncTy(ArrayList<ArenaTypeRef>(), b.GetUnitTy())
        let voidFnTy = b.GetFuncTy(ArrayList<ArenaTypeRef>(), b.GetVoidTy())
        let pkgInit = b.CreateFunction(voidFnTy, "_CGP14split_flag_pkgiiHv", packageName: "split_flag_pkg")
        pkgInit.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        let types = b.pkg.typeArena
        types.SetPackageInitFuncIds(pkgInit.id, ARENA_INVALID_ID)
        CGGroup(pkgInit).Block().Exit()
        for (i in 0..4) {
            let fn = b.CreateFunction(fTy, "_CN14split_flag_pkg3fn${i}Hv", packageName: "split_flag_pkg")
            CGGroup(fn).Block().Exit()
        }
        let boolTy = b.GetBoolTy()
        let makeFlag = { name: String =>
            let gv = b.CreateGlobalVar(b.GetRefTy(boolTy), name, srcCodeIdentifier: name, packageName: "split_flag_pkg")
            var slot = gv.row
            slot.initializerKind = 1
            slot.initializer = types.InternBoolConstant(boolTy.id, false)
            types.SetGlobal(gv.id, slot)
            return gv
        }
        // Create dummy globals ahead of the flags so naive round-robin would place the flags off mainModule.
        let _ = makeFlag("pad_global_0")
        let _ = makeFlag("pad_global_1")
        let _ = makeFlag(GV_PKG_INIT_ONCE_FLAG)
        let _ = makeFlag("has_invoked_pkg_init_literal")

        let opts = GlobalOptions()
        opts.aggressiveParallelCompile = MaybeUInt64(3u64)
        opts.jobs = MaybeUInt64(3u64)
        let diag = DiagnosticEngine()
        let pkgCtx = TestCodeGenContext(FrozenPackage(b.pkg), opts, false, diag)
        try {
            let parts = CHIRSplitter(pkgCtx).SplitCHIRPackage()
            @Assert(parts.size >= 2, true)
            var mainIndex: Int64 = -1
            for (i in 0..parts.size) {
                if (parts[i].mainModule) {
                    mainIndex = i
                    break
                }
            }
            @Assert(mainIndex >= 0, true)
            let hasGlobal = { part: SubCHIRPackage, name: String =>
                part.chirGVs.any({ gv => gv.GetIdentifierWithoutPrefix() == name })
            }
            @Expect(hasGlobal(parts[mainIndex], GV_PKG_INIT_ONCE_FLAG), true)
            @Expect(hasGlobal(parts[mainIndex], "has_invoked_pkg_init_literal"), true)
            for (i in 0..parts.size where i != mainIndex) {
                @Expect(hasGlobal(parts[i], GV_PKG_INIT_ONCE_FLAG), false)
                @Expect(hasGlobal(parts[i], "has_invoked_pkg_init_literal"), false)
            }
        } finally {
            pkgCtx.Clear()
        }
    }

    @TestCase
    public func crossModuleInternalVisibilityDeduplicationAndArchiveAnchors(): Unit {
        for (targetOS in [OSType.LINUX, OSType.DARWIN, OSType.WINDOWS, OSType.WASI]) {
            let b = CGFixture("anchor_pkg")
            let opts = GlobalOptions()
            opts.target.os = targetOS
            opts.jobs = MaybeUInt64(2u64)
            opts.disableCodegenConcurrency = true
            opts.displayLineInfo = false
            opts.optimizationLevel = OptimizationLevel.O1
            let diag = DiagnosticEngine()
            let pkgCtx = TestCodeGenContext(FrozenPackage(b.pkg), opts, false, diag)
            try {
                let owner = CGModule(SubCHIRPackage(2, index: 0), pkgCtx)
                let consumer = CGModule(SubCHIRPackage(2, index: 1), pkgCtx)
                pkgCtx.AddCGModule(owner)
                pkgCtx.AddCGModule(consumer)

                let decls = pkgCtx.arenaDeclarations
                let voidFnTy = decls.GetFuncTy(ArrayList<ArenaTypeRef>(), decls.GetVoidTy())
                let pkgInit = decls.CreateFunction(voidFnTy, "_CGP10anchor_pkgiiHv", packageName: "anchor_pkg")
                pkgInit.SetFuncKind(FuncKind.GLOBALVAR_INIT)
                decls.pkg.typeArena.SetPackageInitFuncIds(pkgInit.id, ARENA_INVALID_ID)

                // 1) Package-owned private function referenced by sibling partition.
                let privFn = decls.CreateFunction(voidFnTy, "_CN10anchor_pkg7priv_fnHv", packageName: "anchor_pkg")
                privFn.SetLinkTypeInfo(BasicLinkage.INTERNAL)
                // 2) Generic instantiation from std.core with INTERNAL linkage referenced by sibling partition.
                let monoFn = decls.CreateFunction(voidFnTy, "_CNat5ArrayIlE3getHv", packageName: "std.core")
                monoFn.SetLinkTypeInfo(BasicLinkage.INTERNAL)
                monoFn.EnableAttr(Attribute.GENERIC_INSTANTIATED)
                // 3) Synthesized CHIR ODR internal helpers (LINKONCE_ODR + INTERNAL + COMPILER_ADD):
                //    cross-partition referenced -> weak_odr hidden (+ comdat on ELF/COFF),
                //    partition-local -> linkonce_odr hidden (+ comdat on ELF/COFF).
                let ovfFn = decls.CreateFunction(voidFnTy, "_COsaddHll", packageName: "anchor_pkg")
                ovfFn.SetLinkTypeInfo(BasicLinkage.LINKONCE_ODR)
                ovfFn.EnableAttr(Attribute.INTERNAL)
                ovfFn.EnableAttr(Attribute.COMPILER_ADD)
                let ccAdapterFn = decls.CreateFunction(voidFnTy, "_CC$Cw$CiF0llE$g", packageName: "anchor_pkg")
                ccAdapterFn.SetLinkTypeInfo(BasicLinkage.LINKONCE_ODR)
                ccAdapterFn.EnableAttr(Attribute.INTERNAL)
                ccAdapterFn.EnableAttr(Attribute.COMPILER_ADD)
                let ccLocalFn = decls.CreateFunction(voidFnTy, "_CCN4core3fooHv$i", packageName: "anchor_pkg")
                ccLocalFn.SetLinkTypeInfo(BasicLinkage.LINKONCE_ODR)
                ccLocalFn.EnableAttr(Attribute.INTERNAL)
                ccLocalFn.EnableAttr(Attribute.COMPILER_ADD)
                // 4) Negative control: plain INTERNAL function whose name starts with _CC/_CO must NOT
                //    be magically promoted to weak_odr/comdat by string-prefix heuristics.
                let plainCcNameFn = decls.CreateFunction(voidFnTy, "_CC_not_odr", packageName: "anchor_pkg")
                plainCcNameFn.SetLinkTypeInfo(BasicLinkage.INTERNAL)
                let plainCoNameFn = decls.CreateFunction(voidFnTy, "_CO_not_odr", packageName: "anchor_pkg")
                plainCoNameFn.SetLinkTypeInfo(BasicLinkage.INTERNAL)

                let defineBody = { mod: CGModule, fn: ArenaFunction, linkage: LLVMLinkage =>
                    let raw = mod.GetOrInsertCGFunction(fn).GetRawFunction()
                    try (ir = IRBuilder2(mod)) {
                        ir.SetInsertPoint(ir.CreateBasicBlockAtEnd(raw, "entry"))
                        ir.CreateRetVoid()
                    }
                    AddLinkageTypeMetadata(raw, linkage, true)
                    return raw
                }
                let _ = defineBody(owner, privFn, LLVMLinkage.Internal)
                let _ = defineBody(owner, monoFn, LLVMLinkage.Internal)
                let _ = defineBody(owner, ovfFn, LLVMLinkage.LinkOnceODR)
                let _ = defineBody(owner, ccAdapterFn, LLVMLinkage.LinkOnceODR)
                let _ = defineBody(owner, ccLocalFn, LLVMLinkage.LinkOnceODR)
                let _ = defineBody(owner, plainCcNameFn, LLVMLinkage.Internal)
                let _ = defineBody(owner, plainCoNameFn, LLVMLinkage.Internal)

                // Keep ccLocalFn alive within owner (partition-local call, not cross-partition).
                let ownerEntry = decls.CreateFunction(voidFnTy, "_CN10anchor_pkg5localHv", packageName: "anchor_pkg")
                let ownerEntryRaw = owner.GetOrInsertCGFunction(ownerEntry).GetRawFunction()
                let ownerCcLocal = owner.GetOrInsertCGFunction(ccLocalFn).GetRawFunction()
                try (ir = IRBuilder2(owner)) {
                    ir.SetInsertPoint(ir.CreateBasicBlockAtEnd(ownerEntryRaw, "entry"))
                    let voidTy = unsafe { LLVMVoidTypeInContext(owner.GetLLVMContext().raw) }
                    let callTy = unsafe { LLVMFunctionType(voidTy, CPointer<LLVMTypeRef>(), 0u32, 0) }
                    let _ = ir.CreateCall(ownerCcLocal, callTy, ArrayList<LLVMValueRef>())
                    ir.CreateRetVoid()
                }
                AddLinkageTypeMetadata(ownerEntryRaw, LLVMLinkage.External, true)

                // Consumer calls cross-partition targets from an external entry function.
                let caller = decls.CreateFunction(voidFnTy, "_CN10anchor_pkg6callerHv", packageName: "anchor_pkg")
                let callerRaw = consumer.GetOrInsertCGFunction(caller).GetRawFunction()
                let declPriv = consumer.GetOrInsertCGFunction(privFn).GetRawFunction()
                let declMono = consumer.GetOrInsertCGFunction(monoFn).GetRawFunction()
                let declOvf = consumer.GetOrInsertCGFunction(ovfFn).GetRawFunction()
                let declCcAdapter = consumer.GetOrInsertCGFunction(ccAdapterFn).GetRawFunction()
                let declPlainCc = consumer.GetOrInsertCGFunction(plainCcNameFn).GetRawFunction()
                let declPlainCo = consumer.GetOrInsertCGFunction(plainCoNameFn).GetRawFunction()
                try (ir = IRBuilder2(consumer)) {
                    ir.SetInsertPoint(ir.CreateBasicBlockAtEnd(callerRaw, "entry"))
                    let voidTy = unsafe { LLVMVoidTypeInContext(consumer.GetLLVMContext().raw) }
                    let callTy = unsafe { LLVMFunctionType(voidTy, CPointer<LLVMTypeRef>(), 0u32, 0) }
                    let _ = ir.CreateCall(declPriv, callTy, ArrayList<LLVMValueRef>())
                    let _ = ir.CreateCall(declMono, callTy, ArrayList<LLVMValueRef>())
                    let _ = ir.CreateCall(declOvf, callTy, ArrayList<LLVMValueRef>())
                    let _ = ir.CreateCall(declCcAdapter, callTy, ArrayList<LLVMValueRef>())
                    let _ = ir.CreateCall(declPlainCc, callTy, ArrayList<LLVMValueRef>())
                    let _ = ir.CreateCall(declPlainCo, callTy, ArrayList<LLVMValueRef>())
                    ir.CreateRetVoid()
                }
                AddLinkageTypeMetadata(callerRaw, LLVMLinkage.External, true)

                let localized = HashSet<String>()
                GenSubCHIRPackages(pkgCtx, localizedSymbols: Some(localized))

                let ownerHandle = owner.GetLLVMModule().getOrThrow()
                let consumerHandle = consumer.GetLLVMModule().getOrThrow()
                @Assert(VerifyModule(ownerHandle).ok)
                @Assert(VerifyModule(consumerHandle).ok)
                let ownerIR = ownerHandle.PrintToString()
                let consumerIR = consumerHandle.PrintToString()

                // Package-owned private functions (including _CC_not_odr / _CO_not_odr negative controls)
                // keep their exact names and hidden visibility without weak_odr/comdat heuristics.
                @Expect(ownerIR.contains("define hidden void @_CN10anchor_pkg7priv_fnHv()"), true)
                @Expect(ownerIR.contains("define hidden void @_CC_not_odr()"), true)
                @Expect(ownerIR.contains("define hidden void @_CO_not_odr()"), true)
                @Expect(ownerIR.contains("$_CC_not_odr = comdat any"), false)
                @Expect(ownerIR.contains("$_CO_not_odr = comdat any"), false)
                // Semantic CHIR ODR internal helpers + generic instantiations become weak_odr/linkonce_odr
                // hidden (+ comdat on ELF/Windows, no comdat on Darwin/Wasm) and stay in localizedSymbols.
                let expectsComdat = targetOS == OSType.LINUX || targetOS == OSType.WINDOWS
                @Expect(ownerIR.contains("define weak_odr hidden void @_CNat5ArrayIlE3getHv()"), true)
                @Expect(ownerIR.contains("define weak_odr hidden void @_COsaddHll()"), true)
                @Expect(ownerIR.contains("define weak_odr hidden void @\"_CC$Cw$CiF0llE$g\"()"), true)
                @Expect(ownerIR.contains("define linkonce_odr hidden void @\"_CCN4core3fooHv$i\"()"), true)
                @Expect(ownerIR.contains("$_CNat5ArrayIlE3getHv = comdat any"), expectsComdat)
                @Expect(ownerIR.contains("$_COsaddHll = comdat any"), expectsComdat)
                @Expect(ownerIR.contains("$\"_CC$Cw$CiF0llE$g\" = comdat any"), expectsComdat)
                @Expect(ownerIR.contains("$\"_CCN4core3fooHv$i\" = comdat any"), expectsComdat)
                @Expect(localized.contains("_COsaddHll"), true)
                @Expect(localized.contains("_CC$Cw$CiF0llE$g"), true)
                @Expect(localized.contains("_CCN4core3fooHv$i"), true)

                // Partition archive anchor cycle: partition 0 links to 1, partition 1 links to 0.
                let hash = StableHashString("anchor_pkg")
                @Expect(ownerIR.contains("@.cj.part." + hash + ".0 = hidden constant i8 0"), true)
                @Expect(ownerIR.contains("@.cj.part." + hash + ".1 = external hidden constant i8"), true)
                @Expect(ownerIR.contains("@.cj.part.link." + hash + ".0 = private constant ptr @.cj.part." + hash + ".1"), true)
                @Expect(ownerIR.contains("@llvm.used = appending global") && ownerIR.contains("ptr @.cj.part.link." + hash + ".0"), true)
                @Expect(consumerIR.contains("@.cj.part." + hash + ".1 = hidden constant i8 0"), true)
                @Expect(consumerIR.contains("@.cj.part." + hash + ".0 = external hidden constant i8"), true)
                @Expect(consumerIR.contains("@.cj.part.link." + hash + ".1 = private constant ptr @.cj.part." + hash + ".0"), true)
                @Expect(consumerIR.contains("@llvm.used = appending global") && consumerIR.contains("ptr @.cj.part.link." + hash + ".1"), true)
            } finally {
                pkgCtx.Clear()
            }
        }
    }

    @TestCase
    public func singleModuleApc1OdrHelpersEmitComdatHiddenAndLocalized(): Unit {
        for (targetOS in [OSType.LINUX, OSType.DARWIN, OSType.WINDOWS, OSType.WASI]) {
            let b = CGFixture("apc1_odr_pkg")
            let opts = GlobalOptions()
            opts.target.os = targetOS
            opts.jobs = MaybeUInt64(1u64)
            opts.aggressiveParallelCompile = MaybeUInt64(1u64)
            opts.disableCodegenConcurrency = true
            opts.displayLineInfo = false
            opts.optimizationLevel = OptimizationLevel.O0
            let diag = DiagnosticEngine()
            let pkgCtx = TestCodeGenContext(FrozenPackage(b.pkg), opts, false, diag)
            try {
                let mod = CGModule(SubCHIRPackage(1, index: 0), pkgCtx)
                pkgCtx.AddCGModule(mod)
                let decls = pkgCtx.arenaDeclarations
                let voidFnTy = decls.GetFuncTy(ArrayList<ArenaTypeRef>(), decls.GetVoidTy())
                let pkgInit = decls.CreateFunction(voidFnTy, "_CGP12apc1_odr_pkgiiHv", packageName: "apc1_odr_pkg")
                pkgInit.SetFuncKind(FuncKind.GLOBALVAR_INIT)
                decls.pkg.typeArena.SetPackageInitFuncIds(pkgInit.id, ARENA_INVALID_ID)

                let ovfFn = decls.CreateFunction(voidFnTy, "_COsaddHll", packageName: "apc1_odr_pkg")
                ovfFn.SetLinkTypeInfo(BasicLinkage.LINKONCE_ODR)
                ovfFn.EnableAttr(Attribute.INTERNAL)
                ovfFn.EnableAttr(Attribute.COMPILER_ADD)
                let ccFn = decls.CreateFunction(voidFnTy, "_CC$Cw$CiF0llE$g", packageName: "apc1_odr_pkg")
                ccFn.SetLinkTypeInfo(BasicLinkage.LINKONCE_ODR)
                ccFn.EnableAttr(Attribute.INTERNAL)
                ccFn.EnableAttr(Attribute.COMPILER_ADD)
                let publicOdrFn = decls.CreateFunction(voidFnTy, "_CN12apc1_odr_pkg10public_odrHv", packageName: "apc1_odr_pkg")
                publicOdrFn.SetLinkTypeInfo(BasicLinkage.LINKONCE_ODR)

                // Simulate --apc=1 / parallel == false (markByMD = false -> direct LLVM linkage, no LinkageType MD).
                let defineApc1 = { fn: ArenaFunction, linkage: LLVMLinkage =>
                    let raw = mod.GetOrInsertCGFunction(fn).GetRawFunction()
                    try (ir = IRBuilder2(mod)) {
                        ir.SetInsertPoint(ir.CreateBasicBlockAtEnd(raw, "entry"))
                        ir.CreateRetVoid()
                    }
                    AddLinkageTypeMetadata(raw, linkage, false)
                    return raw
                }
                let _ = defineApc1(ovfFn, LLVMLinkage.LinkOnceODR)
                let _ = defineApc1(ccFn, LLVMLinkage.LinkOnceODR)
                let _ = defineApc1(publicOdrFn, LLVMLinkage.LinkOnceODR)
                // Non-CHIR LinkOnceODR .ti metadata global (emitted by A1 without CHIR decl)
                // must still receive ELF/COFF COMDAT under --apc=1 without entering localizedSymbols.
                let i8Ty = unsafe { LLVMInt8TypeInContext(mod.GetLLVMContext().raw) }
                var tiGlobal = LLVMNullValue()
                try (tiName = unsafe { LibC.mallocCString("other.pkg:Foo.ti") }.asResource()) {
                    tiGlobal = unsafe { LLVMAddGlobal(mod.GetLLVMModule().getOrThrow().raw, i8Ty, tiName.value) }
                }
                unsafe { LLVMSetInitializer(tiGlobal, LLVMConstInt(i8Ty, 0u64, 0)) }
                AddLinkageTypeMetadata(tiGlobal, LLVMLinkage.LinkOnceODR, false)

                let localized = HashSet<String>()
                GenSubCHIRPackages(pkgCtx, localizedSymbols: Some(localized))

                let handle = mod.GetLLVMModule().getOrThrow()
                @Assert(VerifyModule(handle).ok)
                let ir = handle.PrintToString()
                let expectsComdat = targetOS == OSType.LINUX || targetOS == OSType.WINDOWS

                @Expect(ir.contains("define linkonce_odr hidden void @_COsaddHll()"), true)
                @Expect(ir.contains("define linkonce_odr hidden void @\"_CC$Cw$CiF0llE$g\"()"), true)
                @Expect(ir.contains("define linkonce_odr void @_CN12apc1_odr_pkg10public_odrHv()"), true)
                @Expect(ir.contains("$_COsaddHll = comdat any"), expectsComdat)
                @Expect(ir.contains("$\"_CC$Cw$CiF0llE$g\" = comdat any"), expectsComdat)
                @Expect(ir.contains("$_CN12apc1_odr_pkg10public_odrHv = comdat any"), expectsComdat)
                @Expect(ir.contains("$\"other.pkg:Foo.ti\" = comdat any"), expectsComdat)
                @Expect(localized.contains("_COsaddHll"), true)
                @Expect(localized.contains("_CC$Cw$CiF0llE$g"), true)
                @Expect(localized.contains("_CN12apc1_odr_pkg10public_odrHv"), false)
                @Expect(localized.contains("other.pkg:Foo.ti"), false)
            } finally {
                pkgCtx.Clear()
            }
        }
    }

    @TestCase
    public func synthesizedConstODRHelperIsHiddenWithComdat(): Unit {
        for (splitCount in [1, 2]) {
            let b = CGFixture("odr_const_helper_pkg")
            let voidFnTy = b.GetFuncTy(ArrayList<ArenaTypeRef>(), b.GetVoidTy())
            let initFn = b.CreateFunction(voidFnTy, "_CGP20odr_const_helper_pkgiiHv", packageName: b.pkg.name)
            initFn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
            b.pkg.typeArena.SetPackageInitFuncIds(initFn.id, ARENA_INVALID_ID)

            // Closure conversion copies CONST from the wrapped function onto its override.
            let name = "_CCN20odr_const_helper_pkg3fooHv$i"
            let helper = b.CreateFunction(voidFnTy, name, packageName: b.pkg.name)
            helper.SetLinkTypeInfo(BasicLinkage.LINKONCE_ODR)
            helper.EnableAttr(Attribute.INTERNAL)
            helper.EnableAttr(Attribute.COMPILER_ADD)
            helper.EnableAttr(Attribute.CONST)
            CGGroup(helper).Block().Exit()

            let opts = GlobalOptions()
            opts.target.os = OSType.LINUX
            opts.aggressiveParallelCompile = MaybeUInt64(UInt64(splitCount))
            opts.disableCodegenConcurrency = true
            opts.displayLineInfo = false
            opts.optimizationLevel = OptimizationLevel.O2
            let pkgCtx = TestCodeGenContext(FrozenPackage(b.pkg), opts, false, DiagnosticEngine())
            try {
                let ownerPart = SubCHIRPackage(splitCount)
                let _ = ownerPart.AddFunction(pkgCtx.arenaDeclarations.FunctionReference(helper.id))
                let owner = CGModule(ownerPart, pkgCtx)
                pkgCtx.AddCGModule(owner)
                for (index in 1..splitCount) {
                    pkgCtx.AddCGModule(CGModule(SubCHIRPackage(splitCount, index: index), pkgCtx))
                }

                GenSubCHIRPackages(pkgCtx)
                let handle = owner.GetLLVMModule().getOrThrow()
                @Assert(VerifyModule(handle).ok)
                try (symbol = unsafe { LibC.mallocCString(name) }.asResource()) {
                    let raw = unsafe { LLVMGetNamedFunction(handle.raw, symbol.value) }
                    @Assert(!raw.isNull())
                    @Expect(unsafe { LLVMIsDeclaration(raw) }, 0)
                    @Expect(unsafe { LLVMGetLinkage(raw) }, LLVMLinkageValue(LLVMLinkage.LinkOnceODR))
                    @Expect(unsafe { LLVMGetVisibility(raw) }, 1) // LLVMHiddenVisibility
                }
                @Expect(handle.PrintToString().contains("$\"${name}\" = comdat any"), true)
            } finally {
                pkgCtx.Clear()
            }
        }
    }

    @TestCase
    public func singleModuleInternalConstKeepsDefaultVisibility(): Unit {
        expectInternalConstDefaultVisibility(1)
    }

    @TestCase
    public func splitModuleInternalConstKeepsDefaultVisibility(): Unit {
        expectInternalConstDefaultVisibility(2)
    }

    private func expectInternalConstDefaultVisibility(splitCount: Int64): Unit {
        let b = CGFixture("odr_const_pkg")
        let arena = b.pkg.typeArena
        let initFn = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>(), b.GetVoidTy()), "_CGP13odr_const_pkgiiHv",
            packageName: b.pkg.name)
        initFn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        arena.SetPackageInitFuncIds(initFn.id, ARENA_INVALID_ID)

        let name = "_CNat21EMPTY_UINT8_RAW_ARRAYE"
        let boolTy = b.GetBoolTy()
        let global = b.CreateGlobalVar(b.GetRefTy(boolTy), name, packageName: b.pkg.name)
        global.EnableAttr(Attribute.INTERNAL)
        global.EnableAttr(Attribute.CONST)
        var row = global.row
        row.linkage = UInt8(BasicLinkageIndex(BasicLinkage.WEAK_ODR))
        row.initializerKind = 1
        row.initializer = arena.InternBoolConstant(boolTy.id, false)
        arena.SetGlobal(global.id, row)

        let opts = GlobalOptions()
        opts.target.os = OSType.LINUX
        opts.aggressiveParallelCompile = MaybeUInt64(UInt64(splitCount))
        opts.disableCodegenConcurrency = true
        opts.displayLineInfo = false
        opts.optimizationLevel = OptimizationLevel.O2
        let pkgCtx = TestCodeGenContext(FrozenPackage(b.pkg), opts, false, DiagnosticEngine())
        try {
            let ownerPart = SubCHIRPackage(splitCount)
            let _ = ownerPart.AddGlobalVar(pkgCtx.arenaDeclarations.GlobalReference(global.id, row.name, row.typeId))
            let owner = CGModule(ownerPart, pkgCtx)
            pkgCtx.AddCGModule(owner)
            for (index in 1..splitCount) {
                pkgCtx.AddCGModule(CGModule(SubCHIRPackage(splitCount, index: index), pkgCtx))
            }

            let localized = HashSet<String>()
            GenSubCHIRPackages(pkgCtx, localizedSymbols: Some(localized))
            let handle = owner.GetLLVMModule().getOrThrow()
            @Assert(VerifyModule(handle).ok)
            try (symbol = unsafe { LibC.mallocCString(name) }.asResource()) {
                let raw = unsafe { LLVMGetNamedGlobal(handle.raw, symbol.value) }
                @Assert(!raw.isNull())
                @Expect(unsafe { LLVMIsDeclaration(raw) }, 0)
                @Expect(unsafe { LLVMGetLinkage(raw) }, LLVMLinkageValue(LLVMLinkage.WeakODR))
                @Expect(unsafe { LLVMGetVisibility(raw) }, 0) // LLVMDefaultVisibility
            }
            @Expect(localized.contains(name), false)
        } finally {
            pkgCtx.Clear()
        }
    }

    @TestCase
    public func semanticLLVMAttributesForStringAnnoExceptionAndUntrustedRef(): Unit {
        let b = CGFixture("semantic_attrs_pkg")
        let pkg = b.pkg
        let i64Ty = b.GetInt64Ty()
        let clsDef = b.CreateClassDef(pkg.name, "Node", "Node")
        pkg.definitions.add(clsDef.id)
        clsDef.AddField("x", i64Ty)
        let clsTy = b.GetClassTy(clsDef, ArrayList<ArenaTypeRef>())
        clsDef.SetType(clsTy)
        let refCls = b.GetRefTy(clsTy)

        let optDef = b.CreateEnumDef(pkg.name, "OptNode")
        pkg.definitions.add(optDef.id)
        let optTy = b.GetEnumTy(optDef, ArrayList<ArenaTypeRef>())
        optDef.SetType(optTy)
        optDef.AddCtor("None", ArrayList<ArenaTypeRef>())
        optDef.AddCtor("Some", ArrayList<ArenaTypeRef>([refCls]))

        let safeStructDef = b.CreateStructDef(pkg.name, "SafePair")
        pkg.definitions.add(safeStructDef.id)
        safeStructDef.AddField("node", refCls)
        safeStructDef.AddField("n", i64Ty)
        let safeStructTy = b.GetStructTy(safeStructDef, ArrayList<ArenaTypeRef>())
        safeStructDef.SetType(safeStructTy)

        let enumStructDef = b.CreateStructDef(pkg.name, "OptPair")
        pkg.definitions.add(enumStructDef.id)
        enumStructDef.AddField("opt", optTy)
        enumStructDef.AddField("n", i64Ty)
        let enumStructTy = b.GetStructTy(enumStructDef, ArrayList<ArenaTypeRef>())
        enumStructDef.SetType(enumStructTy)

        let voidFnTy = b.GetFuncTy(ArrayList<ArenaTypeRef>(), b.GetUnitTy())
        let annoInit = b.CreateFunction(voidFnTy, "custom_anno_init", packageName: pkg.name)
        var annoInitRow = pkg.typeArena.ReadFunction(annoInit.id)
        annoInitRow.isAnnoInit = true
        pkg.typeArena.SetFunction(annoInit.id, annoInitRow)
        let annoFactory = b.CreateFunction(voidFnTy, "custom_anno_factory", packageName: pkg.name)
        annoFactory.SetFuncKind(FuncKind.ANNOFACTORY_FUNC)

        let opts = GlobalOptions()
        opts.target.os = OSType.LINUX
        opts.optimizationLevel = OptimizationLevel.O2
        let pkgCtx = TestCodeGenContext(FrozenPackage(pkg), opts, false, DiagnosticEngine())
        let mod = CGModule(SubCHIRPackage(1), pkgCtx, llvmContext: LLVMContextHandle.Create())
        try (ir = IRBuilder2(mod)) {
            let matFn = GetCjStringMaterializeFunction(mod, 0)
            @Expect(HasAttributeAtIndex(matFn, UInt32.Max, "cj.string.materialize"), true)

            let decls = mod.GetCGContext().declarations
            let rawAnnoInit = mod.GetOrInsertCGFunction(decls.FunctionReference(annoInit.id)).GetRawFunction()
            let rawAnnoFactory = mod.GetOrInsertCGFunction(decls.FunctionReference(annoFactory.id)).GetRawFunction()
            @Expect(HasAttributeAtIndex(rawAnnoInit, UInt32.Max, "cj.anno.init"), true)
            @Expect(HasAttributeAtIndex(rawAnnoFactory, UInt32.Max, "cj.anno.factory"), true)
            @Expect(HasAttributeAtIndex(rawAnnoFactory, UInt32.Max, "cj.anno.init"), false)

            let safeTy = decls.TypeAt(safeStructTy.id)
            let enumTy = decls.TypeAt(enumStructTy.id)
            @Expect(ir.IsUntrustedRefCHIRType(safeTy), false)
            @Expect(ir.IsUntrustedRefCHIRType(enumTy), true)

            // Emit gcread.struct and gcread.static.struct for both safe and enum-bearing structs.
            let ctx = mod.GetLLVMContext()
            let refTy = ArenaCGType.GetRefType(ctx)
            let unitTy = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            let testFn = mod.GetOrInsertFunction("test_untrusted_reads",
                ArenaCGType.GetCodeGenFunctionType(ctx, unitTy, ArrayList<LLVMTypeRef>([refTy])))
            SetCangjieGC(testFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(testFn, "entry"))
            let owner = unsafe { LLVMGetParam(testFn, 0u32) }
            let safeLLVM = mod.GetArenaCGType(safeTy).GetLLVMType()
            let enumLLVM = mod.GetArenaCGType(enumTy).GetLLVMType()
            let dstSafe = ir.CreateEntryAlloca(safeLLVM, name: "dst.safe")
            let dstEnum = ir.CreateEntryAlloca(enumLLVM, name: "dst.enum")
            let srcPayload = ir.GetPayloadFromObject(owner)
            let safeCall = ir.CallGCReadStruct(dstSafe, owner, srcPayload, ir.GetInt64(16), safeLLVM,
                untrustedRef: ir.IsUntrustedRefCHIRType(safeTy))
            let enumCall = ir.CallGCReadStruct(dstEnum, owner, srcPayload, ir.GetInt64(16), enumLLVM,
                untrustedRef: ir.IsUntrustedRefCHIRType(enumTy))
            let gvEnum = GetOrInsertLLVMGlobal(mod.GetLLVMModule().getOrThrow(), "global_enum_pair", enumLLVM)
            let staticEnumCall = ir.CallGCReadStaticAgg(enumLLVM,
                ArrayList<LLVMValueRef>([dstEnum, gvEnum, ir.GetInt64(16)]),
                untrustedRef: ir.IsUntrustedRefCHIRType(enumTy))
            ir.CreateRetVoid()

            let handle = mod.GetLLVMModule().getOrThrow()
            @Assert(VerifyModule(handle).ok)
            let untrustedKind = LLVMGetMDKindID(ctx, "untrusted_ref")
            @Expect(unsafe { LLVMGetMetadata(safeCall, untrustedKind) }.isNull(), true)
            @Expect(unsafe { LLVMGetMetadata(enumCall, untrustedKind) }.isNull(), false)
            @Expect(unsafe { LLVMGetMetadata(staticEnumCall, untrustedKind) }.isNull(), false)

            // Verify fallback runtime exception helper gets cj.exception.factory + readonly String param.
            let exBlock = ir.CreateBasicBlockAtEnd(testFn, "ex.check")
            ir.SetInsertPoint(exBlock)
            ir.CreateOverflowOrArithmeticException("overflow", isOverflow: false)
            var exHelper = LLVMNullValue()
            try (cName = unsafe { LibC.mallocCString("rt$CreateArithmeticException_msg") }.asResource()) {
                exHelper = unsafe { LLVMGetNamedFunction(handle.raw, cName.value) }
            }
            @Assert(!exHelper.isNull(), true)
            @Expect(HasAttributeAtIndex(exHelper, UInt32.Max, "cj.exception.factory"), true)
            @Expect(HasAttributeAtIndex(exHelper, 1u32, "readonly"), true)

            // W2: direct LLVMSetValueName2 names parameters without dlsym lookup.
            SetLLVMValueName(testFn, 0u32, "direct_named_owner")
            let namedParam = LLVMCStringToString(unsafe { LLVMGetValueName(owner) }) ?? ""
            @Expect(namedParam, "direct_named_owner")
        } finally {
            mod.Clear()
            pkgCtx.Clear()
        }
    }
}
