package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.*
import cjcj::option.{ArchType, GlobalOptions, OptimizationLevel, OSType, TripleInfo}
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArrayViewLoadTest {
    private func Module(b: CHIRBuilder, arch: ArchType): CGModule {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = arch
        options.target.os = OSType.LINUX
        options.optimizationLevel = OptimizationLevel.O2
        let context = TestCodeGenContext(CHIRData(b.context, b.CreatePackage("array_view")), options, false,
            DiagnosticEngine())
        return CGModule(SubCHIRPackage(1), context, llvmContext: LLVMContextHandle.Create())
    }

    // Loads a three-field record from a managed object into a local and
    // returns whether the typed view path handled it, plus the function body.
    private func Emit(arch: ArchType, name: String): (Bool, String) {
        let b = CHIRBuilder(CHIRContext())
        let module = Module(b, arch)
        // try-with-resources is Unit-typed, so the result leaves through a local.
        var result = (false, "")
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let ref = CGType.GetRefType(ctx)
            let word = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            let layout = GetOrCreateNamedStructType(ctx, name)
            SetStructTypeBody(layout, ArrayList<LLVMTypeRef>([ref, word, word]))
            let unit = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            let fn = module.GetOrInsertFunction("copy",
                CGType.GetCodeGenFunctionType(ctx, unit, ArrayList<LLVMTypeRef>([ref])))
            SetCangjieGC(fn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let owner = unsafe { LLVMGetParam(fn, 0u32) }
            let source = ir.GetPayloadFromObject(owner)
            let destination = ir.CreateEntryAlloca(layout, name: "view")
            let typed = ir.TryLoadArrayView(layout, source, owner, destination)
            ir.CreateRetVoid()
            let handle = module.GetLLVMModule().getOrThrow()
            let verified = VerifyModule(handle)
            if (!verified.ok) { throw IllegalStateException(verified.message) }
            result = (typed, handle.PrintToString().split("@copy(")[1].split("\n}")[0])
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
        return result
    }

    @TestCase
    func managedArrayViewUsesTypedScalarLoads(): Unit {
        let (typed, body) = Emit(ArchType.X86_64, "record.std.core:Array<T>")
        @Expect(typed)
        @Expect(body.contains("call ptr addrspace(1) @llvm.cj.gcread.ref("))
        @Expect(!body.contains("@llvm.cj.gcread.struct."))
        @Expect(body.split("load i64, ptr addrspace(1)").size, 3)
        @Expect(body.split("store i64 ").size, 3)
    }

    @TestCase
    func otherRecordsKeepTheGenericLoad(): Unit {
        let (typed, body) = Emit(ArchType.X86_64, "record.default:View")
        @Expect(!typed)
        @Expect(!body.contains("@llvm.cj.gcread.ref("))
    }

    @TestCase
    func thirtyTwoBitTargetsKeepTheGenericLoad(): Unit {
        for (arch in [ArchType.ARM32, ArchType.WASM32]) {
            let (typed, body) = Emit(arch, "record.std.core:Array<T>")
            @Expect(!typed)
            @Expect(!body.contains("@llvm.cj.gcread.ref("))
        }
    }
}
