package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.CustomDefKind
import cjcj::option.{ArchType, GlobalOptions, OptimizationLevel, OSType, TripleInfo}
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArrayViewLoadTest {
    private func Module(b: ArenaCGDeclarations, arch: ArchType): CGModule {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = arch
        options.target.os = OSType.LINUX
        options.optimizationLevel = OptimizationLevel.O2
        let context = TestCodeGenContext(FrozenPackage(b.pkg), options, false,
            DiagnosticEngine())
        return CGModule(SubCHIRPackage(1), context, llvmContext: LLVMContextHandle.Create())
    }

    private func CreateStructType(b: ArenaCGDeclarations, pkgName: String, srcName: String,
        genericArgs!: ArrayList<ArenaTypeRef> = ArrayList<ArenaTypeRef>()): ArenaTypeRef {
        let def = b.Nominal(CustomDefKind.TYPE_STRUCT, pkgName, srcName, source: srcName)
        b.pkg.definitions.add(def.id)
        let ty = b.GetStructTy(def, genericArgs)
        def.SetType(ty)
        return ty
    }

    // Loads a three-field record from a managed object into a local and
    // returns whether the typed view path handled it, plus the function body.
    private func Emit(arch: ArchType, pkgName: String, srcName: String,
        llvmStructName!: String = "record.custom", indexWidth!: UInt32 = 64u32,
        genericCount!: Int64 = 0): (Bool, String) {
        let b = CGFixture("array_view")
        let args = ArrayList<ArenaTypeRef>()
        for (_ in 0..genericCount) {
            args.add(b.GetInt64Ty())
        }
        let chirStructTy = CreateStructType(b, pkgName, srcName, genericArgs: args)
        let module = Module(b, arch)
        // try-with-resources is Unit-typed, so the result leaves through a local.
        var result = (false, "")
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let ref = ArenaCGType.GetRefType(ctx)
            let word = unsafe { LLVMIntTypeInContext(ctx.raw, indexWidth) }
            let layout = GetOrCreateNamedStructType(ctx, llvmStructName)
            SetStructTypeBody(layout, ArrayList<LLVMTypeRef>([ref, word, word]))
            let unit = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            let fn = module.GetOrInsertFunction("copy",
                ArenaCGType.GetCodeGenFunctionType(ctx, unit, ArrayList<LLVMTypeRef>([ref])))
            SetCangjieGC(fn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let owner = unsafe { LLVMGetParam(fn, 0u32) }
            let source = ir.GetPayloadFromObject(owner)
            let destination = ir.CreateEntryAlloca(layout, name: "view")
            let modChirTy = module.GetCGContext().declarations.TypeAt(chirStructTy.id)
            let typed = ir.TryLoadManagedView(layout, source, owner, destination, chirType: Some(modChirTy))
            ir.CreateRetVoid()
            let handle = module.GetLLVMModule().getOrThrow()
            let verified = VerifyModule(handle)
            if (!verified.ok) { throw IllegalStateException(verified.message) }
            result = (typed, handle.PrintToString())
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
        return result
    }

    @TestCase
    func managedArrayViewUsesTypedScalarLoads(): Unit {
        let (typed, body) = Emit(ArchType.X86_64, "std.core", "Array",
            llvmStructName: "record.std.core:Array<Test>", genericCount: 1)
        @Expect(typed)
        if (HasLLVMStoreCJStrength()) {
            @Expect(body.contains("load ptr addrspace(1), ptr addrspace(1)"))
            @Expect(!body.contains("@llvm.cj.gcread.ref("))
        } else {
            @Expect(body.contains("call ptr addrspace(1) @llvm.cj.gcread.ref("))
        }
        @Expect(!body.contains("@llvm.cj.gcread.struct."))
        @Expect(body.split("load i64, ptr addrspace(1)").size, 3)
        @Expect(body.split("store i64 ").size, 3)
        @Expect(body.contains("!range"))
        @Expect(body.contains("!{i64 0, i64 -9223372036854775808}"))
    }

    @TestCase
    func managedStringViewUsesTypedScalarLoads(): Unit {
        let (typed, body) = Emit(ArchType.X86_64, "std.core", "String",
            llvmStructName: "record.std.core:String", indexWidth: 32u32)
        @Expect(typed)
        if (HasLLVMStoreCJStrength()) {
            @Expect(body.contains("load ptr addrspace(1), ptr addrspace(1)"))
            @Expect(!body.contains("@llvm.cj.gcread.ref("))
        } else {
            @Expect(body.contains("call ptr addrspace(1) @llvm.cj.gcread.ref("))
        }
        @Expect(body.split("load i32, ptr addrspace(1)").size, 3)
        @Expect(body.split("store i32 ").size, 3)
        @Expect(!body.contains("!invariant.load"))
        let (wrongLayout, _) = Emit(ArchType.X86_64, "std.core", "String")
        @Expect(!wrongLayout)
    }

    @TestCase
    func stringViewEqualityComparesOneByteAndKeepsGeneralFallback(): Unit {
        let module = Module(CGFixture("array_view"), ArchType.X86_64)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let i1 = unsafe { LLVMInt1TypeInContext(ctx.raw) }
            let record = module.GetCGContext().GetCjStringType()
            let ptr = unsafe { LLVMPointerType(record, 0u32) }
            let fnType = ArenaCGType.GetCodeGenFunctionType(ctx, i1, ArrayList<LLVMTypeRef>([ptr, ptr]))
            let fallback = module.GetOrInsertFunction("compare_contents", fnType)
            let fn = module.GetOrInsertFunction("string_equal", fnType)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let left = unsafe { LLVMGetParam(fn, 0u32) }
            let right = unsafe { LLVMGetParam(fn, 1u32) }
            let result = ir.EmitStringViewEquality(left, right, {
                => ir.CreateCall(fallback, fnType, ArrayList<LLVMValueRef>([left, right]))
            })
            ir.CreateRet(result)
            let handle = module.GetLLVMModule().getOrThrow()
            let verified = VerifyModule(handle)
            @Assert(verified.ok)
            let text = handle.PrintToString().split("define i1 @string_equal(")[1]
            @Expect(text.contains("br i1 %string.same.length, label %string.compare.view, label %string.compare.end"))
            @Expect(text.contains("br i1 %string.length.is.one, label %string.compare.byte, label %string.compare.contents"))
            @Assert(text.contains("string.compare.byte:"))
            let byteBlock = text.split("string.compare.byte:")[1].split("string.compare.contents:")[0]
            @Expect(byteBlock.split("load i8, ptr addrspace(1)").size, 3)
            @Assert(text.contains("string.compare.contents:"))
            let fallbackBlock = text.split("string.compare.contents:")[1].split("string.compare.end:")[0]
            @Expect(fallbackBlock.contains("call i1 @compare_contents("))
            @Expect(text.contains("phi i1 [ false, %entry ], [ true, %string.compare.view ]"))
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func otherRecordsKeepTheGenericLoad(): Unit {
        // Even if the LLVM struct carries a fake std.core:Array name, non-Array CHIR types keep generic loads.
        let (typed, body) = Emit(ArchType.X86_64, "default", "View", llvmStructName: "record.std.core:Array<T>")
        @Expect(!typed)
        @Expect(!body.contains("@llvm.cj.gcread.ref("))
    }

    @TestCase
    func thirtyTwoBitTargetsKeepTheGenericLoad(): Unit {
        for (arch in [ArchType.ARM32, ArchType.WASM32]) {
            let (typed, body) = Emit(arch, "std.core", "Array", genericCount: 1)
            @Expect(!typed)
            @Expect(!body.contains("@llvm.cj.gcread.ref("))
        }
    }
}
