package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{ChirArenaPackage, INVALID_LOCATION}
import cjcj::option.{ArchType, EnvironmentType, GlobalOptions, OSType, TripleInfo}
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class LoadEmissionTest {
    private func Module(pkg: ChirArenaPackage, arch: ArchType,
        part!: SubCHIRPackage = SubCHIRPackage(1)): CGModule {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = arch
        options.target.os = if (arch == ArchType.WASM32) { OSType.WASI } else { OSType.LINUX }
        let context = TestCodeGenContext(FrozenPackage(pkg), options, false, DiagnosticEngine())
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
            let b = CGFixture("plain_loads")
            let module = Module(b.pkg, arch)
            try (ir = IRBuilder2(module)) {
                let ctx = module.GetLLVMContext()
                let word = unsafe { LLVMInt64TypeInContext(ctx.raw) }
                let pointer = unsafe { LLVMPointerType(word, 0u32) }
                let fn = module.GetOrInsertFunction("plain", ArenaCGType.GetCodeGenFunctionType(ctx, word))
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
        let b = CGFixture("reference_loads")
        let module = Module(b.pkg, ArchType.X86_64)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let ref = ArenaCGType.GetRefType(ctx)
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
                ArenaCGType.GetCodeGenFunctionType(ctx, unit, ArrayList<LLVMTypeRef>([ref])))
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
            if (HasLLVMStoreCJStrength()) {
                @Expect(body.contains("%gcread.ref = load ptr addrspace(1), ptr addrspace(1)"))
                @Expect(!body.contains("@llvm.cj.gcread.ref("))
            } else {
                @Expect(body.contains("call ptr addrspace(1) @llvm.cj.gcread.ref("))
            }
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
        let c = CGFixture("generic_loads")
        let pkg = c.pkg
        let t = c.GetGenericTy("T")
        let slotType = c.GetRefTy(t)
        let fn = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>([slotType]), c.GetVoidTy()), "generic_load",
            packageName: pkg.name, genericTypeParams: ArrayList<ArenaTypeRef>([t]))
        let slot = fn.Param(slotType, INVALID_LOCATION)
        let group = CGGroup(fn)
        let entry = group.Block()
        entry.Load(t, slot)
        entry.Exit()
        let part = SubCHIRPackage(1)
        let module = Module(pkg, ArchType.X86_64, part: part)
        part.AddFunction(fn)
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
            let b = CGFixture("cffi_loads")
            let module = Module(b.pkg, arch)
            try (ir = IRBuilder2(module)) {
                let ctx = module.GetLLVMContext()
                let word = unsafe { LLVMInt64TypeInContext(ctx.raw) }
                let byte = unsafe { LLVMInt8TypeInContext(ctx.raw) }
                let record = ir.CreateAnonymousStructType(ArrayList<LLVMTypeRef>([word, word]))
                let narrow = ir.CreateAnonymousStructType(ArrayList<LLVMTypeRef>([byte]))
                let unit = unsafe { LLVMVoidTypeInContext(ctx.raw) }
                let fn = module.GetOrInsertFunction("coerce", ArenaCGType.GetCodeGenFunctionType(ctx, unit))
                ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
                let source = ir.CreateEntryAlloca(record, name: "source")
                unsafe { LLVMSetAlignment(source, 8u32) }
                let abi = ArenaCGCFunctionType(module.GetArenaLLVMDeclarations().layouts)
                let _ = abi.ProcessRetValue(record, record, source, ir)
                let _ = abi.ProcessRetValue(word, record, source, ir)
                if (arch == ArchType.AARCH64) {
                    let narrowSource = ir.CreateEntryAlloca(narrow, name: "narrow")
                    let _ = abi.ProcessRetValue(word, narrow, narrowSource, ir)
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

    @TestCase
    func globalStructArgPassesRootTagAndNonNullBaseAcrossTargets(): Unit {
        let cases = [
            (ArchType.X86_64, OSType.LINUX, EnvironmentType.GNU, false, "inttoptr (i64 1 to ptr addrspace(1))"),
            (ArchType.AARCH64, OSType.LINUX, EnvironmentType.GNU, true, "inttoptr (i64 1 to ptr addrspace(1))"),
            (ArchType.AARCH64, OSType.DARWIN, EnvironmentType.NOT_AVAILABLE, true, "inttoptr (i64 1 to ptr addrspace(1))"),
            (ArchType.AARCH64, OSType.LINUX, EnvironmentType.ANDROID, false, "inttoptr (i64 1 to ptr addrspace(1))"),
            (ArchType.ARM32, OSType.LINUX, EnvironmentType.GNU, false, "inttoptr (i32 1 to ptr addrspace(1))"),
            (ArchType.WASM32, OSType.WASI, EnvironmentType.NOT_AVAILABLE, false, "ptr addrspace(1) null")
        ]
        for ((arch, os, env, expectBit63, expectBase) in cases) {
            let b = CGFixture("global_struct_arg")
            let pkg = b.pkg
            let clsDef = b.CreateClassDef(pkg.name, "Box", "Box")
            pkg.definitions.add(clsDef.id)
            let clsTy = b.GetClassTy(clsDef, ArrayList<ArenaTypeRef>())
            clsDef.SetType(clsTy)
            let refObjTy = b.GetRefTy(clsTy)

            let structDef = b.CreateStructDef(pkg.name, "Holder")
            pkg.definitions.add(structDef.id)
            structDef.AddField("item", refObjTy)
            let structTy = b.GetStructTy(structDef, ArrayList<ArenaTypeRef>())
            structDef.SetType(structTy)
            let refStructTy = b.GetRefTy(structTy)
            let calleeChirTy = b.GetFuncTy(ArrayList<ArenaTypeRef>([refStructTy]), b.GetUnitTy())

            let options = GlobalOptions()
            options.target = TripleInfo()
            options.target.arch = arch
            options.target.os = os
            options.target.env = env
            let context = TestCodeGenContext(FrozenPackage(pkg), options, false, DiagnosticEngine())
            let module = CGModule(SubCHIRPackage(1), context, llvmContext: LLVMContextHandle.Create())
            try (ir = IRBuilder2(module)) {
                let ctx = module.GetLLVMContext()
                let handle = module.GetLLVMModule().getOrThrow()
                let calleeCGType = module.BuildCallSignature(calleeChirTy)
                let calleeFn = module.GetOrInsertFunction("take_holder", calleeCGType.LLVMType())
                SetCangjieGC(calleeFn)

                let structCGType = module.GetArenaCGType(structTy)
                let globalVal = GetOrInsertLLVMGlobal(handle, "g_holder", structCGType.GetLLVMType())
                unsafe { LLVMSetInitializer(globalVal, LLVMConstNull(structCGType.GetLLVMType())) }
                let globalAddrType = module.GetArenaCGType(refStructTy, addrSpace: 0u32)

                let unit = unsafe { LLVMVoidTypeInContext(ctx.raw) }
                let callerFn = module.GetOrInsertFunction("caller", ArenaCGType.GetCodeGenFunctionType(ctx, unit))
                SetCangjieGC(callerFn)
                ir.SetInsertPoint(ir.CreateEntryBasicBlock(callerFn, "entry"))
                let _ = ir.CreateCallOrInvoke(calleeCGType, calleeFn,
                    ArrayList<CGValue>([CGValue(globalVal, globalAddrType)]))
                ir.CreateRetVoid()

                let irText = VerifiedIR(module)
                let callLine = irText.split("\n").filter({ line => line.contains("call ") && line.contains("@take_holder(") }).toArray()
                @Assert(callLine.size, 1)
                @Expect(callLine[0].contains(expectBase))
                @Expect(irText.contains("-9223372036854775808"), expectBit63)
            } finally {
                module.Clear()
                module.GetCGContext().GetCGPkgContext().Clear()
            }
        }
    }
}
