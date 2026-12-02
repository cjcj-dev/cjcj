package cjcj::codegen

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::basic.DiagnosticEngine
import cjcj::basic.Linkage as BasicLinkage
import cjcj::chir.*
import cjcj::incremental_compilation.CachedMangleMap
import cjcj::option.{GlobalOptions, MaybeUInt64, OptimizationLevel}

private class FinalizationWriterOptions <: GlobalOptions & ModuleEmission {
    var writer: Option<FinalizedModuleWriter> = None
    public func GetFinalizedModuleWriter(): Option<FinalizedModuleWriter> { return writer }
}

private class SplitWriterFailure <: Exception {}

@Test
public class CodeGenFinalizationPerfTest {
    private func PackageContext(options: GlobalOptions, increment!: Bool = false): CGPkgContext {
        let context = CHIRContext()
        let pkg = CHIRBuilder(context).CreatePackage("finalization_test")
        let diag = DiagnosticEngine()
        return CGPkgContext(CHIRData(context, pkg), options, increment, NoHeapAllocChecker(diag),
            NoWriteBarrierRecChecker(diag), CachedMangleMap())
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
            let b = pkg.GetCHIRBuilder()
            let ty = b.context.GetClassTy(b.CreateClassDef("finalization_test", "Receiver"), ArrayList<Type>())
            let fnTy = b.context.GetFuncTy(ArrayList<Type>(), b.context.GetUnitTy())
            let fn = b.CreateFunction(fnTy, "first")
            let first = mod.GetOrInsertCGFunction(fn)
            let second = mod.GetOrInsertCGFunction(b.CreateFunction(fnTy, "second"))
            // A fresh wrapper over the original LLVM function must hit the same bucket.
            let alias = CGFunction(first.GetRawFunction(), first.GetCGType().getOrThrow(), fn, mod)
            try (ir = IRBuilder2(mod)) {
                let a = ir.CreateBasicBlockAtEnd(first.GetRawFunction(), "a")
                let b0 = ir.CreateBasicBlockAtEnd(second.GetRawFunction(), "b")
                let c = ir.CreateBasicBlockAtEnd(first.GetRawFunction(), "c")
                let record = { block: LLVMBasicBlockRef, offset: UInt64 =>
                    VirtualCallInfo4LICM(block, LLVMNullValue(), ty, ty, offset)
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
            let b = pkg.GetCHIRBuilder()
            let intTy = b.context.GetInt64Ty()
            let gv = b.CreateGlobalVar(b.context.GetRefTy(intTy), "debug_global", srcCodeIdentifier: "debug_global")
            gv.SetLinkTypeInfo(BasicLinkage.EXTERNAL)
            gv.SetInitializer(IntLiteral(intTy, 7u64))
            sub.AddGlobalVar(gv)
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
            let b = pkg.GetCHIRBuilder()
            let fTy = b.context.GetFuncTy(ArrayList<Type>(), b.context.GetUnitTy())
            // String materialization takes the address of the ordinary package initializer.
            let initializer = b.CreateFunction(fTy, "package_init", packageName: "finalization_test")
            initializer.SetFuncKind(FuncKind.GLOBALVAR_INIT)
            initializer.SetLinkTypeInfo(BasicLinkage.EXTERNAL)
            initializer.ReplaceReturnValue(None, b)
            pkg.GetCHIRPackage().SetPackageInitFunc(initializer)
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

    @TestCase
    public func splitWriterSeesLocalizedSymbolsBeforeThrow(): Unit {
        WithSplitModules(false, { pkg, opts =>
            opts.writer = { _: LLVMModuleHandle, index: Int64, _: Int64 =>
                @Expect(index, 0)
                @Expect(pkg.GetLocalizedSymbols().contains("dead_0"), true)
                throw SplitWriterFailure()
            }
            @ExpectThrows[SplitWriterFailure](GenSubCHIRPackages(pkg))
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
}
