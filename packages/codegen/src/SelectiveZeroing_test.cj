package cjcj::codegen

import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::basic.DiagnosticEngine
import cjcj::option.{ArchType, GlobalOptions, TripleInfo}

foreign func LLVMBFloatTypeInContext(context: LLVMContextRef): LLVMTypeRef

@Test
public class SelectiveZeroingCodeGenTest {
    private func NewModule(chir: ArenaCGDeclarations): CGModule {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        let diag = DiagnosticEngine()
        let data = chir.pkg
        return CGModule(SubCHIRPackage(1), TestCodeGenContext(FrozenPackage(data), options, false, diag),
            llvmContext: LLVMContextHandle.Create())
    }
    @TestCase
    public func createMemSetSkipsZeroOnFreshHeapPayloadAndPreservesDirtyOrNonZero(): Unit {
        let module = NewModule(CGFixture("selzero_memset"))
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let i8Ty = unsafe { LLVMInt8TypeInContext(ctx.raw) }
            let i64Ty = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            let signature = unsafe { LLVMFunctionType(LLVMVoidTypeInContext(ctx.raw), CPointer<LLVMTypeRef>(), 0u32, 0) }
            let fn = module.GetOrInsertFunction("fresh_memset_test", signature)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))

            let int64Ty = module.GetCGContext().declarations.GetInt64Ty()
            let rawArrTy = module.GetCGContext().declarations.GetRawArrayTy(int64Ty)
            let arr = ir.AllocateArray(rawArrTy, ir.GetInt64(8))
            let elem0 = ir.GetArrayElementAddr(rawArrTy, arr, ir.GetInt64(0), false)
            let huge = ir.CreateRawGEP(i64Ty, elem0, ArrayList<LLVMValueRef>([ir.GetInt64(Int64.Max)]))
            @Expect(!ir.IsFreshHeapAllocPayloadPointer(huge))
            let before = ir.CreateRawGEP(i64Ty, elem0, ArrayList<LLVMValueRef>([ir.GetInt32(-1)]))
            @Expect(!ir.IsFreshHeapAllocPayloadPointer(before))

            // Redundant zero memset on freshly allocated TLAB array payload -> skipped!
            let skipped = ir.CreateMemSet(elem0, unsafe { LLVMConstInt(i8Ty, 0u64, 0) },
                unsafe { LLVMConstInt(i64Ty, 64u64, 0) }, align: 8u32)
            @Expect(skipped.isNull())

            // Non-zero fill on fresh array payload -> preserved!
            let keptNonZero = ir.CreateMemSet(elem0, unsafe { LLVMConstInt(i8Ty, 7u64, 0) },
                unsafe { LLVMConstInt(i64Ty, 64u64, 0) }, align: 8u32)
            @Expect(!keptNonZero.isNull())

            // Zero memset AFTER a prior write (dirty!) -> preserved!
            let keptAfterDirty = ir.CreateMemSet(elem0, unsafe { LLVMConstInt(i8Ty, 0u64, 0) },
                unsafe { LLVMConstInt(i64Ty, 64u64, 0) }, align: 8u32)
            @Expect(!keptAfterDirty.isNull())

            // Zero-length memset on any pointer -> skipped!
            let skippedZeroLen = ir.CreateMemSet(elem0, unsafe { LLVMConstInt(i8Ty, 1u64, 0) },
                unsafe { LLVMConstInt(i64Ty, 0u64, 0) }, align: 8u32)
            @Expect(skippedZeroLen.isNull())

            ir.CreateRetVoid()
            @Assert(module.Verify())
            let text = module.GetLLVMModule().getOrThrow().PrintToString()
            @Expect(text.split("call void @llvm.memset").size - 1, 2)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func storeValueToObjectPayloadSkipsConstantZeroOnFreshBox(): Unit {
        let module = NewModule(CGFixture("selzero_box"))
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let signature = unsafe { LLVMFunctionType(LLVMVoidTypeInContext(ctx.raw), CPointer<LLVMTypeRef>(), 0u32, 0) }
            let fn = module.GetOrInsertFunction("fresh_box_test", signature)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))

            let int64Ty = module.GetCGContext().declarations.GetInt64Ty()
            let boxZero = ir.CallValueIntrinsicAlloc(int64Ty, int64Ty)
            ir.StoreValueToObjectPayload(boxZero, ir.GetInt64(0), int64Ty)

            let boxNonZero = ir.CallValueIntrinsicAlloc(int64Ty, int64Ty)
            ir.StoreValueToObjectPayload(boxNonZero, ir.GetInt64(42), int64Ty)

            ir.CreateRetVoid()
            @Assert(module.Verify())
            let text = module.GetLLVMModule().getOrThrow().PrintToString()
            @Expect(text.contains("store i64 0"), false)
            @Expect(text.contains("store i64 42"), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func createMemsetStructWith0SkipsEmptyStruct(): Unit {
        let module = NewModule(CGFixture("selzero_empty_struct"))
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let emptyTy = GetOrCreateNamedStructType(ctx, "EmptyUnit")
            SetStructTypeBody(emptyTy, ArrayList<LLVMTypeRef>())
            let signature = unsafe { LLVMFunctionType(LLVMVoidTypeInContext(ctx.raw), CPointer<LLVMTypeRef>(), 0u32, 0) }
            let fn = module.GetOrInsertFunction("empty_struct_test", signature)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let slot = ir.CreateEntryAlloca(emptyTy, name: "empty")
            let res = ir.CreateMemsetStructWith0(slot)
            @Expect(res.isNull())
            ir.CreateRetVoid()
            @Assert(module.Verify())
            let text = module.GetLLVMModule().getOrThrow().PrintToString()
            @Expect(text.contains("llvm.memset"), false)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func bfloatCountsAsAScalarStructLeaf(): Unit {
        let module = NewModule(CGFixture("bfloat_leaf"))
        try (ir = IRBuilder2(module)) {
            let ty = unsafe { LLVMBFloatTypeInContext(module.GetLLVMContext().raw) }
            @Expect(ir.CountPureScalarStructLeaves(ty, 0), Some(1))
        }
    }
}
