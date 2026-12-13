package cjcj::codegen

import std.collection.*
import std.fs.Directory as FSDirectory
import std.fs.File as FSFile
import std.fs.removeIfExists
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::basic.DiagnosticEngine
import cjcj::basic.Linkage as BasicLinkage
import cjcj::chir.*
import cjcj::option.{GlobalOptions, MaybeUInt64, OptimizationLevel}
import cjcj::utils.FileUtil

private class FinalizationWriterOptions <: GlobalOptions & ModuleEmission & FinalizedModuleStream {
    var writer: Option<FinalizedModuleWriter> = None
    // The default plan declines, so the modules stay with the package context.
    var plan: (String, Int64) -> Option<ArrayList<String>> = { _: String, _: Int64 =>
        Option<ArrayList<String>>.None
    }
    var publish: (Int64, Bool) -> Unit = { _: Int64, _: Bool => () }
    public func GetFinalizedModuleWriter(): Option<FinalizedModuleWriter> { return writer }
    public func PlanFinalizedBitcode(packageName: String, total: Int64): Option<ArrayList<String>> {
        return plan(packageName, total)
    }
    public func PublishFinalizedBitcode(index: Int64, saved: Bool): Unit {
        publish(index, saved)
    }
}

private class SplitWriterFailure <: Exception {}

@Test
public class CodeGenFinalizationPerfTest {
    private func PackageContext(options: GlobalOptions, increment!: Bool = false): CGPkgContext {
        let context = CHIRContext()
        let pkg = CHIRBuilder(context).CreatePackage("finalization_test")
        let diag = DiagnosticEngine()
        return TestCodeGenContext(pkg, options, increment, diag)
    }

    private func AddModule(pkg: CGPkgContext, count!: Int64 = 1, index!: Int64 = 0): CGModule {
        let module = CGModule(SubCHIRPackage(count, index: index), pkg)
        pkg.AddCGModule(module)
        return module
    }

    @TestCase
    public func licmIndexesRawFunctionsAndPreservesBlockOrder(): Unit {
        let pkg = PackageContext(GlobalOptions())
        try {
            let mod = AddModule(pkg)
            let ctx = mod.GetCGContext()
            let b = CHIRBuilder(CHIRContext())
            let _ = b.CreatePackage("finalization_test")
            let ty = b.context.GetClassTy(b.CreateClassDef("finalization_test", "Receiver"), ArrayList<Type>())
            let fnTy = b.context.GetFuncTy(ArrayList<Type>(), b.context.GetUnitTy())
            let fn = b.CreateFunction(fnTy, "first")
            let first = mod.GetOrInsertCGFunction(fn)
            let second = mod.GetOrInsertCGFunction(b.CreateFunction(fnTy, "second"))
            // A fresh wrapper over the original LLVM function must hit the same bucket.
            let alias = CGFunction(first.GetRawFunction(), first.signature, mod.FixtureFunction(fn), mod)
            try (ir = IRBuilder2(mod)) {
                let a = ir.CreateBasicBlockAtEnd(first.GetRawFunction(), "a")
                let b0 = ir.CreateBasicBlockAtEnd(second.GetRawFunction(), "b")
                let c = ir.CreateBasicBlockAtEnd(first.GetRawFunction(), "c")
                let record = { block: LLVMBasicBlockRef, offset: UInt64 =>
                    VirtualCallInfo4LICM(block, LLVMNullValue(), mod.FixtureType(ty), mod.FixtureType(ty), offset)
                }
                @Expect(ctx.GetVirtualCallInfo4LICM(second).size, 0)
                ctx.AddVirtualCallInfo4LICM(first, record(a, 1u64))
                ctx.AddVirtualCallInfo4LICM(second, record(b0, 2u64))
                ctx.AddVirtualCallInfo4LICM(alias, record(c, 3u64))
                ctx.AddVirtualCallInfo4LICM(alias, record(a, 4u64))
                ctx.SetGetOuterTypeInst(alias, a, first.GetRawFunction())
                let items = ctx.GetVirtualCallInfo4LICM(first)
                @Assert(items.size, 2)
                @Expect(items[0].virtualMethodOffset, 1u64)
                @Expect(items[0].getOuterTypeInst.toUIntNative(), first.GetRawFunction().toUIntNative())
                @Expect(items[1].virtualMethodOffset, 3u64)
                let other = ctx.GetVirtualCallInfo4LICM(second)
                @Assert(other.size, 1)
                @Expect(other[0].virtualMethodOffset, 2u64)
                @Expect(other[0].getOuterTypeInst.isNull(), true)
            }
        } finally { pkg.Clear() }
    }

    private func CheckDebugIR(debug!: Bool = false, coverage!: Bool = false, lines!: Bool = false,
        increment!: Bool = false, incrementalOption!: Bool = false): Unit {
        let opts = GlobalOptions()
        opts.enableCompileDebug = debug
        opts.enableCoverage = coverage
        opts.displayLineInfo = lines
        opts.enIncrementalCompilation = incrementalOption
        let pkg = PackageContext(opts, increment: increment)
        try {
            let module = AddModule(pkg)
            let sub = module.GetCGContext().GetSubCHIRPackage()
            let b = CHIRBuilder(CHIRContext())
            let _ = b.CreatePackage("finalization_test")
            let intTy = b.context.GetInt64Ty()
            let gv = b.CreateGlobalVar(b.context.GetRefTy(intTy), "debug_global", srcCodeIdentifier: "debug_global")
            gv.SetLinkTypeInfo(BasicLinkage.EXTERNAL)
            gv.SetInitializer(IntLiteral(intTy, 7u64))
            sub.AddGlobalVar(module.FixtureGlobal(gv))
            EmitGlobalVariableIR(module, sub.chirGVs, sub.splitNum)
            module.FinalizeDebugInfo()
            let ir = module.GetLLVMModule().getOrThrow().PrintToString()
            let expected = debug || coverage || lines || increment || incrementalOption
            @Expect(ir.contains("!DICompileUnit("), expected)
            @Expect(ir.contains("!llvm.dbg.cu"), expected)
            @Expect(ir.contains("Debug Info Version"), expected)
            @Expect(ir.contains("Dwarf Version"), expected)
            @Expect(ir.contains("!DIGlobalVariable("), debug)
            @Expect(ir.contains("@debug_global"), true)
        } finally { pkg.Clear() }
    }

    @TestCase
    public func debugMetadataRequiresLineOrIncrementalInfo(): Unit {
        CheckDebugIR()
        CheckDebugIR(debug: true)
        CheckDebugIR(coverage: true)
        CheckDebugIR(lines: true)
        CheckDebugIR(increment: true)
        CheckDebugIR(incrementalOption: true)
    }

    private func WithSplitModules(serial: Bool, run: (CGPkgContext, FinalizationWriterOptions) -> Unit): Unit {
        let opts = FinalizationWriterOptions()
        opts.jobs = MaybeUInt64(2u64)
        opts.disableCodegenConcurrency = serial
        opts.displayLineInfo = false
        opts.optimizationLevel = OptimizationLevel.O2
        let pkg = PackageContext(opts)
        try {
            let owner = AddModule(pkg, count: 2)
            let consumer = AddModule(pkg, count: 2, index: 1)
            let byte = unsafe { LLVMInt8TypeInContext(owner.GetLLVMContext().raw) }
            let shared = GetOrInsertCodeGenGlobal(owner, "shared_byte", byte)
            unsafe { LLVMSetInitializer(shared, LLVMConstNull(byte)) }
            AddLinkageTypeMetadata(shared, LLVMLinkage.LinkOnceODR, true)
            let decl = GetOrInsertCodeGenGlobal(consumer, "shared_byte",
                unsafe { LLVMInt8TypeInContext(consumer.GetLLVMContext().raw) })
            AddLinkageTypeMetadata(decl, LLVMLinkage.Private, true)
            let slot = GetOrInsertCodeGenGlobal(consumer, "use_shared", unsafe { LLVMTypeOf(decl) })
            unsafe { LLVMSetInitializer(slot, decl) }
            let b = CHIRBuilder(CHIRContext())
            let _ = b.CreatePackage("finalization_test")
            let fTy = b.context.GetFuncTy(ArrayList<Type>(), b.context.GetUnitTy())
            // String materialization takes the address of the ordinary package initializer.
            let initializer = b.CreateFunction(fTy, "package_init", packageName: "finalization_test")
            initializer.SetFuncKind(FuncKind.GLOBALVAR_INIT)
            initializer.SetLinkTypeInfo(BasicLinkage.EXTERNAL)
            initializer.SetType(b.context.GetFuncTy(ArrayList<Type>(), b.context.GetVoidTy()))
            let types = pkg.arenaDeclarations.pkg.typeArena
            types.SetPackageInitFuncIds(types.ImportFunctionDecl(initializer), ARENA_INVALID_ID)
            for ((i, mod) in [owner, consumer].enumerate()) {
                let dead = GetOrInsertCodeGenGlobal(mod, "dead_${i}",
                    unsafe { LLVMInt8TypeInContext(mod.GetLLVMContext().raw) })
                unsafe { LLVMSetInitializer(dead, LLVMConstNull(LLVMGlobalGetValueType(dead))) }
                AddLinkageTypeMetadata(dead, LLVMLinkage.Private, true)
                let f = mod.GetOrInsertCGFunction(b.CreateFunction(fTy, "local_fn_${i}")).GetRawFunction()
                try (ir = IRBuilder2(mod)) {
                    ir.SetInsertPoint(ir.CreateBasicBlockAtEnd(f, "entry"))
                    ir.CreateRetVoid()
                }
                AddLinkageTypeMetadata(f, LLVMLinkage.Internal, true)
            }
            run(pkg, opts)
        } finally { pkg.Clear() }
    }

    private func SplitIR(serial: Bool): ArrayList<String> {
        let output = ArrayList<String>()
        WithSplitModules(serial, { pkg, opts =>
            opts.writer = { handle: LLVMModuleHandle, index: Int64, total: Int64 =>
                @Assert(index, output.size)
                @Assert(total, 2)
                @Assert(VerifyModule(handle).ok)
                output.add(handle.PrintToString())
            }
            GenSubCHIRPackages(pkg)
            let names = pkg.GetLocalizedSymbols()
            @Assert(output.size, 2)
            @Expect(output[0].contains("@shared_byte = weak_odr global"), true)
            @Expect(output[1].contains("@shared_byte = external global"), true)
            @Expect(names.contains("shared_byte"), false)
            for (i in 0..output.size) {
                @Expect(names.contains("dead_${i}"), true)
                @Expect(names.contains("local_fn_${i}"), true)
                @Expect(output[i].contains("@dead_"), false)
                @Expect(output[i].contains("@local_fn_"), false)
                @Expect(output[i].contains("!LinkageType"), false)
            }
        })
        return output
    }

    private func ExpectSplitWriterFailure(pkg: CGPkgContext): Unit {
        try {
            GenSubCHIRPackages(pkg)
            @Fail("expected split writer failure")
        } catch (_: SplitWriterFailure) {}
    }

    @TestCase
    public func splitWriterSeesLocalizedSymbolsBeforeThrow(): Unit {
        WithSplitModules(false, { pkg, opts =>
            opts.writer = { _: LLVMModuleHandle, index: Int64, _: Int64 =>
                @Expect(index, 0)
                @Expect(pkg.GetLocalizedSymbols().contains("dead_0"), true)
                throw SplitWriterFailure()
            }
            ExpectSplitWriterFailure(pkg)
            @Expect(pkg.GetLocalizedSymbols().contains("dead_0"), true)
        })
    }

    @TestCase
    public func splitLinkageDCEAndWriterMatchSerial(): Unit {
        let serial = SplitIR(true)
        let parallel = SplitIR(false)
        @Expect(parallel[0], serial[0])
        @Expect(parallel[1], serial[1])
    }

    private func StreamPaths(root: String, total: Int64): ArrayList<String> {
        let paths = ArrayList<String>()
        for (i in 0..total) { paths.add("${root}/${i}-finalization_test.bc") }
        return paths
    }

    private func WithStreamRoot(run: (String) -> Unit): Unit {
        let root = FSDirectory.createTemp(".").toString()
        try {
            run(root)
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    // Each module is written and its LLVM module, context and CodeGen tables are released on
    // its own finalizer, before the split-order hand-off.
    @TestCase
    public func splitStreamWritesAndReleasesEachModuleInSplitOrder(): Unit {
        for (serial in [true, false]) {
            WithStreamRoot({ root: String =>
                WithSplitModules(serial, { pkg: CGPkgContext, opts: FinalizationWriterOptions =>
                    let plannedNames = ArrayList<String>()
                    let published = ArrayList<Int64>()
                    opts.plan = { name: String, total: Int64 =>
                        plannedNames.add("${name}:${total}")
                        Some(StreamPaths(root, total))
                    }
                    opts.publish = { index: Int64, saved: Bool =>
                        let module = pkg.GetCGModules()[index]
                        @Expect(saved, true)
                        @Expect(module.GetLLVMModule().isNone(), true)
                        @Expect(module.GetLLVMContext().isClosed(), true)
                        @Expect(FileUtil.GetFileSize("${root}/${index}-finalization_test.bc") > 0, true)
                        @Expect(pkg.GetLocalizedSymbols().contains("dead_${index}"), true)
                        published.add(index)
                    }
                    GenSubCHIRPackages(pkg)
                    @Assert(plannedNames.size, 1)
                    @Expect(plannedNames[0].endsWith(":2"), true)
                    @Expect(published.toArray(), [0, 1])
                    // Nothing is left for the emitter to write a second time.
                    @Expect(pkg.ReleaseLLVMModules().size, 0)
                })
            })
        }
    }

    // The streamed files are byte-for-byte what the emitter writes from retained modules,
    // under the same split order.
    @TestCase
    public func splitStreamBitcodeMatchesRetainedModules(): Unit {
        WithStreamRoot({ root: String =>
            WithSplitModules(false, { pkg: CGPkgContext, _: FinalizationWriterOptions =>
                GenSubCHIRPackages(pkg)
                let retained = pkg.ReleaseLLVMModules()
                try {
                    @Assert(retained.size, 2)
                    for (i in 0..retained.size) {
                        @Assert(SavePackageModule(retained[i], "${root}/retained-${i}.bc"))
                    }
                } finally {
                    ClearPackageModules(retained)
                }
            })
            WithSplitModules(false, { pkg: CGPkgContext, opts: FinalizationWriterOptions =>
                opts.plan = { _: String, total: Int64 => Some(StreamPaths(root, total)) }
                GenSubCHIRPackages(pkg)
            })
            for (i in 0..2) {
                let streamed = FSFile.readFrom("${root}/${i}-finalization_test.bc")
                @Expect(streamed.size > 0, true)
                @Expect(streamed == FSFile.readFrom("${root}/retained-${i}.bc"), true)
            }
        })
    }

    // A hand-off failure still joins every finalizer before it escapes: no worker is left
    // running and each module is already released when the package context is cleared.
    @TestCase
    public func splitStreamPublishFailureJoinsFinalizersAndReleasesModules(): Unit {
        WithStreamRoot({ root: String =>
            WithSplitModules(false, { pkg: CGPkgContext, opts: FinalizationWriterOptions =>
                opts.plan = { _: String, total: Int64 => Some(StreamPaths(root, total)) }
                opts.publish = { index: Int64, _: Bool =>
                    @Expect(index, 0)
                    throw SplitWriterFailure()
                }
                ExpectSplitWriterFailure(pkg)
                for (module in pkg.GetCGModules()) {
                    @Expect(module.GetLLVMModule().isNone(), true)
                    @Expect(module.GetLLVMContext().isClosed(), true)
                }
                @Expect(pkg.GetLocalizedSymbols().contains("dead_0"), true)
            })
        })
    }

    // A failed bitcode write is reported per module instead of thrown, and the module is
    // released all the same. A declined plan keeps every module for the emitter.
    @TestCase
    public func splitStreamReportsWriteFailureAndDeclinedPlanKeepsModules(): Unit {
        WithStreamRoot({ root: String =>
            WithSplitModules(false, { pkg: CGPkgContext, opts: FinalizationWriterOptions =>
                let outcomes = ArrayList<Bool>()
                opts.plan = { _: String, total: Int64 => Some(StreamPaths("${root}/missing", total)) }
                opts.publish = { _: Int64, saved: Bool => outcomes.add(saved) }
                GenSubCHIRPackages(pkg)
                @Expect(outcomes.toArray(), [false, false])
                @Expect(pkg.ReleaseLLVMModules().size, 0)
            })
        })
        WithSplitModules(false, { pkg: CGPkgContext, opts: FinalizationWriterOptions =>
            let published = ArrayList<Int64>()
            opts.publish = { index: Int64, _: Bool => published.add(index) }
            GenSubCHIRPackages(pkg)
            @Expect(published.size, 0)
            let retained = pkg.ReleaseLLVMModules()
            try {
                @Expect(retained.size, 2)
            } finally {
                ClearPackageModules(retained)
            }
        })
    }

    @TestCase
    public func nonIncrementalGenIncrementalSkipsMetadataAndPreservesIR(): Unit {
        let opts = GlobalOptions()
        opts.enIncrementalCompilation = false
        let pkg = PackageContext(opts, increment: false)
        let controlPkg = PackageContext(opts, increment: false)
        try {
            let mod = AddModule(pkg)
            let controlMod = AddModule(controlPkg)
            let b = CHIRBuilder(CHIRContext())
            let _ = b.CreatePackage("finalization_test")
            let intTy = b.context.GetInt64Ty()
            mod.GetCGContext().AddCodeGenAddedFuncsOrVars(mod.FixtureType(intTy), "added_ti_symbol")
            mod.GetCGContext().RegisterStaticGIName("static_gi_symbol")
            controlMod.GetCGContext().AddCodeGenAddedFuncsOrVars(mod.FixtureType(intTy), "added_ti_symbol")
            controlMod.GetCGContext().RegisterStaticGIName("static_gi_symbol")

            // Non-incremental GenIncremental skips building and erasing incremental metadata.
            mod.GenIncremental()
            let skippedHandle = mod.GetLLVMModule().getOrThrow()
            @Expect(LLVMGetNamedMetadata(skippedHandle, "CodeGenAddedForIncr").isNull(), true)
            @Expect(LLVMGetNamedMetadata(skippedHandle, "StaticGenericTIsForIncr").isNull(), true)

            // Positive control: direct GenCodeGenAddedMetadata actually populates both metadata nodes.
            controlMod.GenCodeGenAddedMetadata()
            let controlHandle = controlMod.GetLLVMModule().getOrThrow()
            @Expect(LLVMGetNamedMetadata(controlHandle, "CodeGenAddedForIncr").isNull(), false)
            @Expect(LLVMGetNamedMetadata(controlHandle, "StaticGenericTIsForIncr").isNull(), false)
            // After clearing on the control module, the resulting IR is identical.
            try (c1 = unsafe { LibC.mallocCString("CodeGenAddedForIncr") }.asResource(),
                c2 = unsafe { LibC.mallocCString("StaticGenericTIsForIncr") }.asResource()) {
                unsafe {
                    LLVMSelfhostNamedMetadataEraseFromParent(controlHandle.raw, c1.value, 19u32)
                    LLVMSelfhostNamedMetadataEraseFromParent(controlHandle.raw, c2.value, 23u32)
                }
            }
            @Expect(skippedHandle.PrintToString(), controlHandle.PrintToString())
        } finally {
            pkg.Clear()
            controlPkg.Clear()
        }
    }

    private func BuildParallelSplitFixture(serial: Bool): (ArrayList<ArrayList<String>>, ArrayList<ArrayList<String>>) {
        let context = CHIRContext()
        let b = CHIRBuilder(context)
        let pkg = b.CreatePackage("parallel_split_fixture")
        let intTy = b.context.GetInt64Ty()
        let fnTy = b.context.GetFuncTy(ArrayList<Type>(), intTy)
        let funcs = ArrayList<Function>(80)
        for (i in 0..80) {
            let fn = b.CreateFunction(fnTy, "fn_${i}", packageName: "parallel_split_fixture")
            fn.SetLinkTypeInfo(BasicLinkage.EXTERNAL)
            let bg = FixtureGroup(b, fn)
            let entry = bg.Block()
            bg.SetEntryBlock(entry)
            pkg.AddGlobalFunc(fn)
            funcs.add(fn)
        }
        // Build a deterministic call graph with direct calls and a loop call.
        for (i in 0..80) {
            let fn = funcs[i]
            let entry = FixtureEntry(pkg, fn)
            let retSlot = entry.Allocate(b.context.GetRefTy(intTy), intTy)
            let retVal = retSlot
            retVal.ReturnSlot()
            let next = funcs[(i + 1) % 80]
            let call = entry.Apply(intTy, next)
            entry.Store(call, retVal)
            entry.Exit()
        }
        let opts = GlobalOptions()
        opts.jobs = MaybeUInt64(4u64)
        opts.aggressiveParallelCompile = MaybeUInt64(4u64)
        opts.disableCodegenConcurrency = serial
        opts.optimizationLevel = OptimizationLevel.O2
        let diag = DiagnosticEngine()
        let cgPkgCtx = TestCodeGenContext(pkg, opts, false, diag)
        try {
            let splitter = CHIRSplitter(cgPkgCtx)
            let parts = splitter.SplitCHIRPackage()
            let owned = ArrayList<ArrayList<String>>(parts.size)
            let imported = ArrayList<ArrayList<String>>(parts.size)
            for (part in parts) {
                let ownedNames = ArrayList<String>(part.chirFuncs.size)
                for (fn in part.chirFuncs) { ownedNames.add(fn.GetIdentifierWithoutPrefix()) }
                let importedNames = ArrayList<String>(part.chirImportedInlineFuncs.size)
                for (fn in part.chirImportedInlineFuncs) { importedNames.add(fn.GetIdentifierWithoutPrefix()) }
                owned.add(ownedNames)
                imported.add(importedNames)
            }
            return (owned, imported)
        } finally {
            cgPkgCtx.Clear()
        }
    }

    @TestCase
    public func parallelSplitCallGraphMatchesSerialDeterministically(): Unit {
        let (serialOwned, serialImported) = BuildParallelSplitFixture(true)
        let (parallelOwned, parallelImported) = BuildParallelSplitFixture(false)
        @Assert(parallelOwned.size, serialOwned.size)
        @Assert(parallelOwned.size, 4)
        for (i in 0..serialOwned.size) {
            @Expect(parallelOwned[i].toArray(), serialOwned[i].toArray())
            @Expect(parallelImported[i].toArray(), serialImported[i].toArray())
        }
    }

    @TestCase
    public func deadConstExprUserDoesNotKeepUnusedStaticGenericTI(): Unit {
        let pkg = PackageContext(GlobalOptions())
        try {
            let mod = AddModule(pkg)
            let rawCtx = mod.GetLLVMContext().raw
            let i8Ty = unsafe { LLVMInt8TypeInContext(rawCtx) }
            let i8PtrTy = unsafe { LLVMPointerType(i8Ty, 0u32) }
            let managedPtr = unsafe { LLVMPointerType(i8Ty, 1u32) }

            let deadInternal = GetOrInsertCodeGenGlobal(mod, "dead_internal_ti", i8Ty)
            unsafe {
                LLVMSetInitializer(deadInternal, LLVMConstNull(i8Ty))
                LLVMSetLinkage(deadInternal, LLVMLinkageValue(LLVMLinkage.Internal))
            }
            // Attach a dead constexpr user (address-space cast with zero users of its own).
            let _ = unsafe { LLVMConstAddrSpaceCast(deadInternal, managedPtr) }

            let deadLinkOnce = GetOrInsertCodeGenGlobal(mod, "dead_linkonce_ti", i8Ty)
            unsafe {
                LLVMSetInitializer(deadLinkOnce, LLVMConstNull(i8Ty))
                LLVMSetLinkage(deadLinkOnce, LLVMLinkageValue(LLVMLinkage.LinkOnceODR))
            }
            let _ = unsafe { LLVMConstAddrSpaceCast(deadLinkOnce, managedPtr) }

            // Positive control: a live static generic TI referenced by an exported global must still be emitted.
            let liveInternal = GetOrInsertCodeGenGlobal(mod, "live_internal_ti", i8Ty)
            unsafe {
                LLVMSetInitializer(liveInternal, LLVMConstNull(i8Ty))
                LLVMSetLinkage(liveInternal, LLVMLinkageValue(LLVMLinkage.Internal))
            }
            let liveUser = GetOrInsertCodeGenGlobal(mod, "live_user_global", i8PtrTy)
            unsafe {
                LLVMSetInitializer(liveUser, LLVMConstBitCast(liveInternal, i8PtrTy))
                LLVMSetLinkage(liveUser, LLVMLinkageValue(LLVMLinkage.External))
            }

            // Confirm dead constexprs are genuinely attached before EraseUselessInstsAndDeclarations.
            @Expect(CGFunction.HasNoUse(deadInternal), false)
            @Expect(CGFunction.HasNoUse(deadLinkOnce), false)

            mod.EraseUselessInstsAndDeclarations()

            @Expect(ShouldEmitStaticGI(deadInternal), false)
            @Expect(ShouldEmitStaticGI(deadLinkOnce), false)
            @Expect(ShouldEmitStaticGI(liveInternal), true)
        } finally {
            pkg.Clear()
        }
    }
}
