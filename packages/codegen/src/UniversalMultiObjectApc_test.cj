package cjcj::codegen

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::basic.DiagnosticEngine
import cjcj::basic.Linkage as BasicLinkage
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
                // 3) Unqualified overflow operator wrapper (_CO...) referenced by sibling partition.
                let ovfFn = decls.CreateFunction(voidFnTy, "_COsaddHll", packageName: "anchor_pkg")
                ovfFn.SetLinkTypeInfo(BasicLinkage.INTERNAL)

                let defineBody = { mod: CGModule, fn: ArenaFunction =>
                    let raw = mod.GetOrInsertCGFunction(fn).GetRawFunction()
                    try (ir = IRBuilder2(mod)) {
                        ir.SetInsertPoint(ir.CreateBasicBlockAtEnd(raw, "entry"))
                        ir.CreateRetVoid()
                    }
                    AddLinkageTypeMetadata(raw, LLVMLinkage.Internal, true)
                    return raw
                }
                let _ = defineBody(owner, privFn)
                let _ = defineBody(owner, monoFn)
                let _ = defineBody(owner, ovfFn)

                // Consumer calls all three from an external entry function so they are cross-module referenced.
                let caller = decls.CreateFunction(voidFnTy, "_CN10anchor_pkg6callerHv", packageName: "anchor_pkg")
                let callerRaw = consumer.GetOrInsertCGFunction(caller).GetRawFunction()
                let declPriv = consumer.GetOrInsertCGFunction(privFn).GetRawFunction()
                let declMono = consumer.GetOrInsertCGFunction(monoFn).GetRawFunction()
                let declOvf = consumer.GetOrInsertCGFunction(ovfFn).GetRawFunction()
                try (ir = IRBuilder2(consumer)) {
                    ir.SetInsertPoint(ir.CreateBasicBlockAtEnd(callerRaw, "entry"))
                    let voidTy = unsafe { LLVMVoidTypeInContext(consumer.GetLLVMContext().raw) }
                    let callTy = unsafe { LLVMFunctionType(voidTy, CPointer<LLVMTypeRef>(), 0u32, 0) }
                    let _ = ir.CreateCall(declPriv, callTy, ArrayList<LLVMValueRef>())
                    let _ = ir.CreateCall(declMono, callTy, ArrayList<LLVMValueRef>())
                    let _ = ir.CreateCall(declOvf, callTy, ArrayList<LLVMValueRef>())
                    ir.CreateRetVoid()
                }
                AddLinkageTypeMetadata(callerRaw, LLVMLinkage.External, true)

                GenSubCHIRPackages(pkgCtx)

                let ownerHandle = owner.GetLLVMModule().getOrThrow()
                let consumerHandle = consumer.GetLLVMModule().getOrThrow()
                @Assert(VerifyModule(ownerHandle).ok)
                @Assert(VerifyModule(consumerHandle).ok)
                let ownerIR = ownerHandle.PrintToString()
                let consumerIR = consumerHandle.PrintToString()

                // Package-owned private function keeps its exact name (stacktrace fidelity) and is hidden.
                @Expect(ownerIR.contains("define hidden void @_CN10anchor_pkg7priv_fnHv()"), true)
                // Cross-package colliding INTERNAL symbols (generic instantiation + _CO wrapper)
                // become weak_odr hidden (+ comdat on ELF/Windows, no comdat on Darwin/Wasm).
                let expectsComdat = targetOS == OSType.LINUX || targetOS == OSType.WINDOWS
                @Expect(ownerIR.contains("define weak_odr hidden void @_CNat5ArrayIlE3getHv()"), true)
                @Expect(ownerIR.contains("define weak_odr hidden void @_COsaddHll()"), true)
                @Expect(ownerIR.contains("$_CNat5ArrayIlE3getHv = comdat any"), expectsComdat)
                @Expect(ownerIR.contains("$_COsaddHll = comdat any"), expectsComdat)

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
}
