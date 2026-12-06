package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.*
import cjcj::option.{ArchType, GlobalOptions, OSType, TripleInfo}
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class LoadEmissionTest {
    private func Module(b: CHIRBuilder, pkg: Package, arch: ArchType,
        part!: SubCHIRPackage = SubCHIRPackage(1)): CGModule {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = arch
        options.target.os = if (arch == ArchType.WASM32) { OSType.WASI } else { OSType.LINUX }
        let context = TestCodeGenContext(CHIRData(b.context, pkg), options, false, DiagnosticEngine())
        return CGModule(part, context, llvmContext: LLVMContextHandle.Create())
    }

    private func VerifiedIR(module: CGModule): String {
        module.FinalizeDebugInfo()
        let handle = module.GetLLVMModule().getOrThrow()
        let verified = VerifyModule(handle)
        if (!verified.ok) { throw IllegalStateException(verified.message) }
        return handle.PrintToString()
    }

    @TestCase
    func plainLoadsKeepNamesAndAlignment(): Unit {
        for (arch in [ArchType.X86_64, ArchType.WASM32]) {
            let b = CHIRBuilder(CHIRContext())
            let module = Module(b, b.CreatePackage("plain_loads"), arch)
            try (ir = IRBuilder2(module)) {
                let ctx = module.GetLLVMContext()
                let word = unsafe { LLVMInt64TypeInContext(ctx.raw) }
                let pointer = unsafe { LLVMPointerType(word, 0u32) }
                let fn = module.GetOrInsertFunction("plain", CGType.GetCodeGenFunctionType(ctx, word))
                ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
                let slot = ir.CreateEntryAlloca(word, name: "word")
                unsafe { LLVMSetAlignment(slot, 4u32) }
                let _ = ir.CreateLoad(word, slot, name: "named")
                let pointerSlot = ir.CreateEntryAlloca(pointer, name: "native")
                unsafe { LLVMSetAlignment(pointerSlot, 4u32) }
                let _ = ir.CreateLoad(pointer, pointerSlot, name: "pointer")
                ir.CreateRet(ir.CreateLoad(word, slot))

                let lines = VerifiedIR(module).split("\n").filter({ line => line.contains(" = load ") }).toArray()
                @Expect(String.join(lines, delimiter: "\n"),
                    "  %named = load i64, ptr %word, align 4\n" +
                    "  %pointer = load ptr, ptr %native, align 4\n  %0 = load i64, ptr %word, align 4")
            } finally {
                module.Clear()
                module.GetCGContext().GetCGPkgContext().Clear()
            }
        }
    }

    @TestCase
    func referenceLoadsRespectStorageOwner(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let module = Module(b, b.CreatePackage("reference_loads"), ArchType.X86_64)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let ref = CGType.GetRefType(ctx)
            let record = GetOrCreateNamedStructType(ctx, "RefRecord")
            SetStructTypeBody(record, ArrayList<LLVMTypeRef>([ref]))
            let handle = module.GetLLVMModule().getOrThrow()
            let mutable = GetOrInsertLLVMGlobal(handle, "mutable_record", record)
            let immutable = GetOrInsertLLVMGlobal(handle, "immutable_record", record)
            unsafe {
                LLVMSetInitializer(mutable, LLVMConstNull(record))
                LLVMSetInitializer(immutable, LLVMConstNull(record))
                LLVMSetGlobalConstant(immutable, 1)
            }
            let unit = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            let fn = module.GetOrInsertFunction("references",
                CGType.GetCodeGenFunctionType(ctx, unit, ArrayList<LLVMTypeRef>([ref])))
            SetCangjieGC(fn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let slot = ir.CreateEntryAlloca(ref, name: "local")
            let local = ir.CreateLoad(ref, slot, name: "local.ref")
            @Expect(ir.GetTrackedBasePtr(local).getOrThrow().toUIntNative(), local.toUIntNative())
            let payload = ir.GetPayloadFromObject(unsafe { LLVMGetParam(fn, 0u32) })
            let _ = ir.CreateLoad(ref, payload)
            let _ = ir.CallReferenceVolatileLoad(payload)
            let _ = ir.CreateLoad(ref, ir.CreateStructGEP(record, mutable, 0u32))
            let literal = ir.CreateLoad(ref, ir.CreateStructGEP(record, immutable, 0u32), name: "literal.ref")
            @Expect(ir.GetTrackedBasePtr(literal).getOrThrow().toUIntNative(), literal.toUIntNative())
            for (address in [payload, mutable, immutable]) {
                let copied = ir.CreateLoad(record, address)
                @Expect(!unsafe { LLVMIsAAllocaInst(copied) }.isNull())
            }
            ir.CreateRetVoid()

            let body = VerifiedIR(module).split("@references(")[1].split("\n}")[0]
            @Expect(body.contains("%local.ref = load ptr addrspace(1), ptr %local"))
            @Expect(body.contains("%literal.ref = load ptr addrspace(1), ptr @immutable_record"))
            @Expect(body.contains("call ptr addrspace(1) @llvm.cj.gcread.ref("))
            @Expect(body.contains("call ptr addrspace(1) @llvm.cj.atomic.load("))
            @Expect(body.contains("call ptr addrspace(1) @llvm.cj.gcread.static.ref(ptr @mutable_record)"))
            @Expect(body.contains("call void @llvm.cj.gcread.struct."))
            @Expect(body.contains("call void @llvm.cj.gcread.static.struct."))
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func genericLoadKeepsTheKindBranchAndMerge(): Unit {
        let c = CHIRContext()
        let b = CHIRBuilder(c)
        let pkg = b.CreatePackage("generic_loads")
        let t = c.GetGenericTy("T")
        let slotType = c.GetRefTy(t)
        let fn = b.CreateFunction(c.GetFuncTy(ArrayList<Type>([slotType]), c.GetVoidTy()), "generic_load",
            packageName: pkg.GetName(), genericTypeParams: ArrayList<GenericType>([t]))
        let slot = b.CreateParameter(slotType, INVALID_LOCATION, fn)
        let group = b.CreateBlockGroup(fn)
        fn.InitBody(group)
        let entry = b.CreateBlock(group)
        group.SetEntryBlock(entry)
        entry.AppendNonTerminatorExpression(b.CreateLoad(t, slot, entry))
        entry.AppendTerminator(b.CreateExit(None, entry))
        let part = SubCHIRPackage(1)
        part.AddFunction(fn)
        let module = Module(b, pkg, ArchType.X86_64, part: part)
        try {
            EmitFunctionIR(module, fn)
            let body = VerifiedIR(module).split("@generic_load(")[1].split("\n}")[0]
            @Expect(body.contains("label %handle_load_ref, label %handle_load_non_ref"))
            @Expect(body.contains("load_exit:"))
            @Expect(body.contains("phi ptr addrspace(1)"))
            @Expect(body.contains("@llvm.cj.alloca.generic("))
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func cffiReturnCoercionsEmitUnnamedLoads(): Unit {
        for (arch in [ArchType.X86_64, ArchType.AARCH64]) {
            let b = CHIRBuilder(CHIRContext())
            let module = Module(b, b.CreatePackage("cffi_loads"), arch)
            try (ir = IRBuilder2(module)) {
                let ctx = module.GetLLVMContext()
                let word = unsafe { LLVMInt64TypeInContext(ctx.raw) }
                let byte = unsafe { LLVMInt8TypeInContext(ctx.raw) }
                let record = ir.CreateAnonymousStructType(ArrayList<LLVMTypeRef>([word, word]))
                let narrow = ir.CreateAnonymousStructType(ArrayList<LLVMTypeRef>([byte]))
                let unit = unsafe { LLVMVoidTypeInContext(ctx.raw) }
                let fn = module.GetOrInsertFunction("coerce", CGType.GetCodeGenFunctionType(ctx, unit))
                ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
                let source = ir.CreateEntryAlloca(record, name: "source")
                unsafe { LLVMSetAlignment(source, 8u32) }
                if (arch == ArchType.AARCH64) {
                    let cffi = (module.GetCGCFFI() as LinuxAarch64CJNativeCGCFFI).getOrThrow()
                    let _ = cffi.ProcessRetValue(record, record, source, ir)
                    let _ = cffi.ProcessRetValue(word, record, source, ir)
                    let narrowSource = ir.CreateEntryAlloca(narrow, name: "narrow")
                    let _ = cffi.ProcessRetValue(word, narrow, narrowSource, ir)
                } else {
                    let cffi = (module.GetCGCFFI() as LinuxAmd64CJNativeCGCFFI).getOrThrow()
                    let _ = cffi.ProcessRetValue(record, record, source, ir)
                    let _ = cffi.ProcessRetValue(word, record, source, ir)
                }
                ir.CreateRetVoid()

                let lines = VerifiedIR(module).split("\n").filter({ line => line.contains(" = load ") }).toArray()
                @Assert(lines.size, if (arch == ArchType.AARCH64) { 3 } else { 2 })
                @Expect(lines[0], "  %0 = load { i64, i64 }, ptr %source, align 8")
                @Expect(lines[1], "  %1 = load i64, ptr %source, align 8")
                if (arch == ArchType.AARCH64) {
                    @Expect(lines[2], "  %2 = load i64, ptr %cffi.coerce, align 8")
                }
            } finally {
                module.Clear()
                module.GetCGContext().GetCGPkgContext().Clear()
            }
        }
    }
}
