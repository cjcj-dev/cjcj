package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.*
import cjcj::incremental_compilation.CachedMangleMap
import cjcj::option.{ArchType, GlobalOptions, TripleInfo}
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class BackportCodeGen1129Test {
    private func NewModule(builder: CHIRBuilder): CGModule {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        let diag = DiagnosticEngine()
        let data = CHIRData(builder.context, builder.CreatePackage("ti_guard"))
        return CGModule(SubCHIRPackage(1), CGPkgContext(data, options, false, NoHeapAllocChecker(diag),
            NoWriteBarrierRecChecker(diag), CachedMangleMap()))
    }

    private func OneParamFunction(result: LLVMTypeRef, param: LLVMTypeRef): LLVMTypeRef {
        var functionType = LLVMNullType()
        try (storage = LibC.malloc<LLVMTypeRef>(count: 1).asResource()) {
            functionType = unsafe {
                storage.value.write(param)
                LLVMFunctionType(result, storage.value, 1u32, 0)
            }
        }
        return functionType
    }

    @TestCase
    func nestedTypeInfoReadsStayInGuardedBlock(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let module = NewModule(builder)
        try (ir = IRBuilder2(module)) {
            let ti = CGType.GetOrCreateTypeInfoPtrType(module.GetLLVMContext())
            let predicate = module.GetOrInsertFunction("predicate", OneParamFunction(ti, ti))
            let entry = ir.CreateEntryBasicBlock(predicate, "entry")
            let guarded = ir.CreateBasicBlockAtEnd(predicate, "guarded")
            let miss = ir.CreateBasicBlockAtEnd(predicate, "miss")
            ir.SetInsertPoint(entry)
            ir.CreateCondBr(ir.GetTrue(), guarded, miss)
            ir.SetInsertPoint(miss)
            ir.CreateRet(unsafe { LLVMConstNull(ti) })
            ir.SetInsertPoint(guarded)
            let t = context.GetGenericTy("T")
            let inner = context.GetTupleTy(ArrayList<Type>([t, context.GetInt64Ty()]))
            let outer = context.GetTupleTy(ArrayList<Type>([inner, context.GetInt64Ty()]))
            let providers = HashMap<Int64, (IRBuilder2) -> LLVMValueRef>()
            let observed = Box<LLVMBasicBlockRef>(LLVMNullBasicBlock())
            providers[t.objectId] = { current =>
                observed.value = current.GetInsertBlock()
                unsafe { LLVMGetParam(predicate, 0u32) }
            }
            let generated = ir.CreateTypeInfo(outer, providers, canChangeBB: false)
            ir.CreateRet(generated)
            @Expect(observed.value.toUIntNative(), guarded.toUIntNative())
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func runtimeHeaderDecodeKeepsTheMetadataInAS0(): Unit {
        let module = NewModule(CHIRBuilder(CHIRContext()))
        try (ir = IRBuilder2(module)) {
            let ti = CGType.GetOrCreateTypeInfoPtrType(module.GetLLVMContext())
            let receiver = unsafe { LLVMPointerType(ti, 1u32) }
            let method = module.GetOrInsertFunction("read_header", OneParamFunction(ti, receiver))
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(method, "entry"))
            ir.CreateRet(ir.GetTypeInfoFromObject(unsafe { LLVMGetParam(method, 0u32) }))
            let llvm = module.GetLLVMModule().getOrThrow().PrintToString()
            @Expect(llvm.contains("addrspace(1)"), true)
            @Expect(llvm.contains("281474976710655"), true)
            @Expect(llvm.contains("inttoptr"), true)
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }
}
