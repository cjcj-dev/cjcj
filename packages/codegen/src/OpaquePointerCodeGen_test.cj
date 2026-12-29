package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{ARENA_INVALID_ID, Attribute, CHIRMode, ChirArenaPackage, CustomDefKind, FuncKind,
    INVALID_LOCATION, IntrinsicKind, ModalInfo}
import cjcj::option.{ArchType, GlobalOptions, OSType, TripleInfo}
import std.collection.*
import std.env.getVariable
import std.fs.{Directory, removeIfExists}
import std.process.executeWithOutput
import std.unittest.*
import std.unittest.testmacro.*

@Test
class OpaquePointerCodeGenTest {
    private func Module(pkg: ChirArenaPackage, debug!: Bool = false,
        arch!: ArchType = ArchType.X86_64): CGModule {
        let options = GlobalOptions()
        options.enableCompileDebug = debug
        options.target = TripleInfo()
        options.target.arch = arch
        options.target.os = if (arch == ArchType.WASM32) { OSType.WASI } else { OSType.LINUX }
        let context = TestCodeGenContext(FrozenPackage(pkg), options, false, DiagnosticEngine())
        return CGModule(SubCHIRPackage(1), context)
    }

    private func VerifiedIR(module: CGModule): String {
        module.FinalizeDebugInfo()
        let handle = module.GetLLVMModule().getOrThrow()
        let verified = VerifyModule(handle)
        if (!verified.ok) { throw IllegalStateException(verified.message) }
        return handle.PrintToString()
    }

    private func CheckCJIR(module: CGModule, inspect!: (LLVMModuleHandle) -> Unit = { _ => () }): Unit {
        let dir = Directory.createTemp(".").toString()
        try {
            let path = dir + "/copies.bc"
            @Assert(LLVMWriteBitcodeToFileChecked(module.GetLLVMModule().getOrThrow(), path).ok)
            try (ctx = LLVMContextHandle.Create()) {
                let parsed = LLVMParseBitcodeFile(ctx, path)
                @Assert(parsed.ok)
                try (reloaded = parsed.module) { inspect(reloaded) }
            }
            let opt = getVariable("CANGJIE_HOME").getOrThrow() + "/third_party/llvm/bin/opt"
            let (rc, _, err) = executeWithOutput(opt, [CJPassPluginArg(), path, "-passes=cj-ir-verifier", "-disable-output"])
            @Expect(String.fromUtf8(err), "")
            @Expect(rc, 0)
        } finally {
            let _ = removeIfExists(dir, recursive: true)
        }
    }

    @TestCase
    func defaultContextEmitsOpaquePointerIR(): Unit {
        try (context = LLVMContextHandle.Create(),
            module = LLVMModuleHandle.Create("default_pointers", context),
            name = unsafe { LibC.mallocCString("slot") }.asResource()) {
            let byte = unsafe { LLVMInt8TypeInContext(context.raw) }
            let pointer = unsafe { LLVMPointerType(byte, 0u32) }
            unsafe { LLVMAddGlobal(module.raw, pointer, name.value) }
            let declaration = module.PrintToString().split("\n").filter({ line => line.startsWith("@slot =") }).toArray()
            @Assert(declaration.size, 1)
            @Expect(declaration[0], "@slot = external global ptr")
        }
    }

    @TestCase
    func opaquePointerComparison(): Unit {
        try (context = LLVMContextHandle.Create()) {
            let i8 = unsafe { LLVMInt8TypeInContext(context.raw) }
            let i64 = unsafe { LLVMInt64TypeInContext(context.raw) }
            let left = unsafe { LLVMPointerType(i8, 0u32) }
            let right = unsafe { LLVMPointerType(i64, 0u32) }
            let managed = unsafe { LLVMPointerType(i8, 1u32) }
            @Expect(unsafe { LLVMPointerTypeIsOpaque(left) } != 0)
            @Expect(SameLLVMType(left, right))
            @Expect(SameLLVMType(left, managed), false)
            @Expect(SameLLVMType(unsafe { LLVMArrayType(left, 2u32) }, unsafe { LLVMArrayType(right, 2u32) }))
        }
    }

    @TestCase
    func indexedGEPKeepsObjectHeaderOffsetRaw(): Unit {
        let b = CGFixture("gep_bounds")
        let module = Module(b.pkg, debug: true)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let ptr = ArenaCGType.GetRefType(ctx)
            let unit = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            let word = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            let fn = module.GetOrInsertFunction("offsets",
                ArenaCGType.GetCodeGenFunctionType(ctx, unit, ArrayList<LLVMTypeRef>([ptr, word])))
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let object = unsafe { LLVMGetParam(fn, 0u32) }
            let offset = unsafe { LLVMGetParam(fn, 1u32) }
            let payload = ir.GetPayloadFromObject(object)
            let slot = ir.CreateGEP(word, payload, ArrayList<LLVMValueRef>([offset]), name: "slot")
            @Expect(ir.GetTrackedBasePtr(slot).getOrThrow().toUIntNative(), object.toUIntNative())
            ir.CreateRetVoid()
            let body = VerifiedIR(module)
            @Expect(body.contains("%obj.payload = getelementptr ptr,"))
            @Expect(body.contains("%slot = getelementptr inbounds i64,"))
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func uncheckedRawArrayElementKeepsPayloadOffsetInBounds(): Unit {
        let b = CGFixture("raw_array_gep_bounds")
        let module = Module(b.pkg, debug: true)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let word = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            let signature = ArenaCGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) },
                ArrayList<LLVMTypeRef>([ArenaCGType.GetRefType(ctx), word]))
            let fn = module.GetOrInsertFunction("array_element", signature)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let array = unsafe { LLVMGetParam(fn, 0u32) }
            let index = unsafe { LLVMGetParam(fn, 1u32) }
            let _ = ir.GetArrayElementAddr(b.GetRawArrayTy(b.GetInt64Ty()), array, index, false)
            ir.CreateRetVoid()
            let body = VerifiedIR(module)
            @Expect(body.contains("%obj.payload = getelementptr inbounds ptr,"))
            @Expect(body.contains("%arr.idx.get.gep = getelementptr inbounds %ArrayLayout.Int64, ptr addrspace(1) %obj.payload"))
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func objectTypeInfoLoadIsInvariant(): Unit {
        let b = CGFixture("object_type_info")
        let module = Module(b.pkg)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let signature = ArenaCGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) },
                ArrayList<LLVMTypeRef>([ArenaCGType.GetRefType(ctx)]))
            let fn = module.GetOrInsertFunction("read_header", signature)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let ti = ir.GetTypeInfoFromObject(unsafe { LLVMGetParam(fn, 0u32) })
            ir.CreateRetVoid()
            @Assert(VerifiedIR(module).contains("load ptr, ptr addrspace(1)"))
            @Expect(LLVMGetInstructionMetadata(ctx, ti, "invariant.load").isSome())
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func localClassAllocationMarksFinalizerFirst(): Unit {
        let b = CGFixture("local_finalizer")
        let pkg = b.pkg
        let object = b.CreateClassDef("std.core", "Object", "Object")
        let objectTy = b.GetClassTy(object, ArrayList<ArenaTypeRef>())
        object.SetType(objectTy)
        b.pkg.typeArena.SetObjectDef(objectTy.row.defId)
        let resource = b.CreateClassDef(pkg.name, "Resource")
        let resourceTy = b.GetClassTy(resource, ArrayList<ArenaTypeRef>())
        resource.SetType(resourceTy)
        resource.SetSuperClassTy(objectTy)
        pkg.definitions.add(resource.id)
        let receiver = b.GetRefTy(resourceTy)
        let finalizer = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>([receiver]), b.GetUnitTy()), "finalizeResource")
        finalizer.SetFuncKind(FuncKind.FINALIZER)
        resource.AddMethod(finalizer)

        let module = Module(pkg)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let signature = ArenaCGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) },
                ArrayList<LLVMTypeRef>())
            let fn = module.GetOrInsertFunction("allocate_local", signature)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let modal = ModalInfo(CHIRMode.MUST)
            let plain = ir.CallClassIntrinsicAlloc(b.GetClassTy(object, ArrayList<ArenaTypeRef>(), modal: modal))
            let alloc = ir.CallClassIntrinsicAlloc(b.GetClassTy(resource, ArrayList<ArenaTypeRef>(), modal: modal))
            ir.CreateRetVoid()
            @Assert(VerifiedIR(module).contains("@llvm.cj.malloc.local.object("))
            @Expect(LLVMGetInstructionMetadata(ctx, plain, "MallocType").isNone())
            let node = LLVMGetInstructionMetadata(ctx, alloc, "MallocType")
            @Assert(node.isSome())
            @Expect(LLVMGetMDStringValue(LLVMGetMDNodeOperands(node.getOrThrow())[0]).getOrThrow(), "HasFinalizer")
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func arrayDebugInfoUsesPaddedObjectHeader(): Unit {
        for ((arch, pointerBits) in [(ArchType.WASM32, "32"), (ArchType.X86_64, "64")]) {
            let b = CGFixture("array_debug_layout")
            let pkg = b.pkg
            let array = b.CreateGlobalVar(b.GetRefTy(b.GetRawArrayTy(b.GetInt64Ty())), "values",
                srcCodeIdentifier: "values", packageName: pkg.name)
            let module = Module(pkg, debug: true, arch: arch)
            try {
                module.GetDIBuilder().getOrThrow().CreateGlobalVar(array)
                let lines = VerifiedIR(module).split("\n")
                let header = lines.filter({ line => line.contains("DW_TAG_member, name: \"$ti\"") }).toArray()
                let length = lines.filter({ line => line.contains("DW_TAG_member, name: \"size\"") }).toArray()
                @Assert(header.size, 1)
                @Assert(length.size, 1)
                @Expect(header[0].contains("size: " + pointerBits + ","))
                @Expect(length[0].contains("size: 64, offset: 64"))
            } finally {
                module.Clear()
                module.GetCGContext().GetCGPkgContext().Clear()
            }
        }
    }

    @TestCase
    func wasmMemoryOpsKeepWideBoundsAndNarrowAddresses(): Unit {
        let b = CGFixture("wasm_index")
        let array = b.GetRawArrayTy(b.GetInt32Ty())
        let ctor = "_CNat25IndexOutOfBoundsException6<init>Hv"
        let ex = b.CreateClassDef(b.pkg.name, "IndexOutOfBoundsException")
        let ty = b.GetClassTy(ex, ArrayList<ArenaTypeRef>())
        ex.SetType(ty)
        let exRef = b.GetRefTy(ty)
        let managed = b.GetRawArrayTy(exRef)
        b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>([exRef]), exRef), ctor)
        let module = Module(b.pkg, arch: ArchType.WASM32)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let ref = ArenaCGType.GetRefType(ctx)
            module.GetOrInsertFunction(ctor, ArenaCGType.GetCodeGenFunctionType(ctx, ref,
                ArrayList<LLVMTypeRef>([ref, ArenaCGType.GetOrCreateTypeInfoPtrType(ctx)])))
            let signature = ArenaCGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) },
                ArrayList<LLVMTypeRef>([ref, ref, unsafe { LLVMInt64TypeInContext(ctx.raw) }]))
            let fn = module.GetOrInsertFunction("copy_array", signature)
            SetCangjieGC(fn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let src = unsafe { LLVMGetParam(fn, 0u32) }
            let dst = unsafe { LLVMGetParam(fn, 1u32) }
            let index = unsafe { LLVMGetParam(fn, 2u32) }
            let slot = ir.GetArrayElementAddr(array, src, index, true)
            let record = ir.CreateAnonymousStructType(ArrayList<LLVMTypeRef>([ref]))
            let local = ir.CreateEntryAlloca(record)
            ir.CallGCReadStruct(local, src, slot, ir.GetInt64(4), record)
            ir.CallGCWriteAgg(record, ArrayList<LLVMValueRef>([dst, dst, local, ir.GetInt64(4)]))
            ir.CreateMemSet(slot, unsafe { LLVMConstInt(LLVMInt8TypeInContext(ctx.raw), 1, 0) }, index)
            ir.CreateMemCpy(dst, 1u32, slot, 1u32, index)
            ir.CallArrayIntrinsicCopyTo(array, src, dst, index, ir.GetInt64(0), index)
            ir.CallArrayIntrinsicCopyTo(managed, src, dst, index, ir.GetInt64(0), index)
            ir.CreateRetVoid()
            let text = VerifiedIR(module)
            @Expect(text.contains("icmp uge i64"))
            @Expect(text.contains("arr.data.len = mul i32"))
            @Expect(text.contains("offset = phi i32"))
            @Expect(text.contains("call void @llvm.cj.array.copy.ref.i32("))
            @Expect(text.contains("@llvm.cj.gcread.struct.i32("))
            @Expect(text.contains("@llvm.cj.gcwrite.struct.p0.i32("))
            @Expect(text.contains("trunc i64 %2 to i32"))
            @Expect(!text.split("\n").any({ line => line.contains("getelementptr") && line.contains(", i64 ") }))
            for (op in ["memset.p1", "memcpy.p1.p1", "memmove.p1.p1"]) {
                @Expect(text.contains("call void @llvm." + op + ".i32("))
            }
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func wasmVArrayCopyAndZeroUseNativeByteOffsets(): Unit {
        let b = CGFixture("wasm_varray")
        // Verify the IR only. The final byte starts a second memset chunk.
        let huge = b.GetVArrayTy(b.GetInt64Ty(), 268435456u64)
        let module = Module(b.pkg, arch: ArchType.WASM32)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let unit = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            let fn = module.GetOrInsertFunction("varray", ArenaCGType.GetCodeGenFunctionType(ctx, unit))
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            ir.CreateNullValue(huge)
            let refs = unsafe { LLVMArrayType(ArenaCGType.GetRefType(ctx), 9u32) }
            ir.CopyAggregateTyped(refs, ir.CreateEntryAlloca(refs), ir.CreateEntryAlloca(refs))
            ir.CreateRetVoid()
            let text = VerifiedIR(module)
            @Expect(text.contains("typed.copy.index = phi i32"))
            @Expect(text.split("\n").any({ line => line.contains("getelementptr inbounds i8, ptr") &&
                line.contains("i32 2147483647") }))
            @Expect(text.contains("@llvm.memset.p0.i32("))
            @Expect(text.contains("i32 1, i1 false)"))
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func wasmFreshPayloadProofRejectsOffsetsBackIntoTheHeader(): Unit {
        let b = CGFixture("wasm_zero")
        let ty = b.GetRawArrayTy(b.GetInt64Ty())
        let module = Module(b.pkg, arch: ArchType.WASM32)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let unit = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            let fn = module.GetOrInsertFunction("zero", ArenaCGType.GetCodeGenFunctionType(ctx, unit))
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let arr = ir.AllocateArray(ty, ir.GetInt64(8))
            let data = ir.GetArrayElementAddr(ty, arr, ir.GetInt64(0), false)
            @Expect(ir.IsFreshHeapAllocPayloadPointer(data))
            let word = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            // Both scaled offsets alias the length at data - 8 on wasm32.
            for (index in [-1, 536870911]) {
                let ptr = ir.CreateRawGEP(word, data, ArrayList<LLVMValueRef>([ir.GetInt32(index)]))
                @Expect(!ir.IsFreshHeapAllocPayloadPointer(ptr))
            }
            ir.CreateRetVoid()
            @Assert(module.Verify())
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func wasmDebugPointersAndNativeIntegersHaveTargetWidth(): Unit {
        let b = CGFixture("wasm_debug")
        let types = [b.GetIntNativeTy(), b.GetCStringTy(), b.GetCPointerTy(b.GetInt32Ty())]
        let globals = types.map({ ty => b.CreateGlobalVar(b.GetRefTy(ty), ty.ToString(),
            srcCodeIdentifier: ty.ToString(), packageName: b.pkg.name) })
        let module = Module(b.pkg, debug: true, arch: ArchType.WASM32)
        try {
            for (gv in globals) { module.GetDIBuilder().getOrThrow().CreateGlobalVar(gv) }
            let text = VerifiedIR(module)
            @Expect(text.contains("DIBasicType(name: \"IntNative\", size: 32"))
            for (name in ["chars", "ptr"]) {
                @Expect(text.split("\n").any({ line => line.contains("DW_TAG_member, name: \"" + name +
                    "\"") && line.contains("size: 32") }))
            }
            @Expect(!text.split("\n").any({ line => line.contains("DW_TAG_pointer_type") && !line.contains("size: 32") }))
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func primitiveArrayCopyKeepsLayoutAndManagedArrayCopyKeepsBarrier(): Unit {
        let b = CGFixture("array_copy_gep")
        let pkg = b.pkg
        let object = b.CreateClassDef("std.core", "Object")
        let objectTy = b.GetClassTy(object, ArrayList<ArenaTypeRef>())
        object.SetType(objectTy)
        b.pkg.typeArena.SetObjectDef(objectTy.row.defId)
        let module = Module(pkg)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let ref = ArenaCGType.GetRefType(ctx)
            let word = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            let unit = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            let signature = ArenaCGType.GetCodeGenFunctionType(ctx, unit, ArrayList<LLVMTypeRef>([ref, ref, word, word]))
            let elements: Array<(String, ArenaTypeRef)> = [("primitive_copy", b.GetInt64Ty()),
                ("managed_copy", b.GetRefTy(objectTy))]
            for ((name, elem) in elements) {
                let fn = module.GetOrInsertFunction(name, signature)
                SetCangjieGC(fn)
                ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
                let src = unsafe { LLVMGetParam(fn, 0u32) }
                let dst = unsafe { LLVMGetParam(fn, 1u32) }
                let start = unsafe { LLVMGetParam(fn, 2u32) }
                let count = unsafe { LLVMGetParam(fn, 3u32) }
                ir.CallArrayIntrinsicCopyTo(b.GetRawArrayTy(elem), src, dst, start, ir.GetInt64(3), count)
                ir.CreateRetVoid()
            }
            let text = VerifiedIR(module)
            let primitive = text.split("@primitive_copy(")[1].split("\n}")[0]
            let managed = text.split("@managed_copy(")[1].split("\n}")[0]
            for (side in ["src", "dst"]) {
                @Expect(primitive.contains("%" + side + ".arr.data = getelementptr inbounds nuw %ArrayLayout."))
                @Expect(primitive.contains("%" + side + ".arr.elem = getelementptr inbounds i64, ptr addrspace(1) %" +
                    side + ".arr.data,"))
            }
            let move = primitive.split("\n").filter({ line => line.contains("call void @llvm.memmove.") }).toArray()
            @Assert(move.size, 1)
            @Expect(move[0].contains("%dst.arr.elem"))
            @Expect(move[0].contains("%src.arr.elem"))
            @Expect(!primitive.contains("@llvm.cj.array.copy"))
            @Expect(managed.contains("call void @llvm.cj.array.copy.ref"))
            @Expect(!managed.contains("@llvm.memmove"))

            CheckCJIR(module)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func managedAggregateArrayCopyCarriesElementLayout(): Unit {
        let b = CGFixture("managed_aggregate_array_copy")
        let pkg = b.pkg
        let object = b.CreateClassDef("std.core", "Object")
        let objectTy = b.GetClassTy(object, ArrayList<ArenaTypeRef>())
        object.SetType(objectTy)
        b.pkg.typeArena.SetObjectDef(objectTy.row.defId)
        let element = b.GetTupleTy(ArrayList<ArenaTypeRef>([b.GetRefTy(objectTy), b.GetRefTy(objectTy)]))
        let array = b.GetRawArrayTy(element)
        let module = Module(pkg)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let ref = ArenaCGType.GetRefType(ctx)
            let word = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            let voidTy = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            let fn = module.GetOrInsertFunction("managed_aggregate_copy",
                ArenaCGType.GetCodeGenFunctionType(ctx, voidTy,
                    ArrayList<LLVMTypeRef>([ref, ref, word])))
            SetCangjieGC(fn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let src = unsafe { LLVMGetParam(fn, 0u32) }
            let dst = unsafe { LLVMGetParam(fn, 1u32) }
            ir.CallArrayIntrinsicCopyTo(array, src, dst, ir.GetInt64(0), ir.GetInt64(0), ir.GetInt64(1))
            ir.CreateRetVoid()
            let body = module.GetLLVMModule().getOrThrow().PrintToString()
                .split("@managed_aggregate_copy(")[1].split("\n}")[0]
            let copies = body.split("\n").filter({ line => line.contains("@llvm.cj.array.copy.struct") }).toArray()
            @Assert(copies.size, 1)
            @Expect(copies[0].contains("!AggType "))
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func referenceArrayCastAndStaticStoreUseAggregateBarriers(): Unit {
        let b = CGFixture("reference_aggregate_copy")
        let pkg = b.pkg
        let def = b.Nominal(CustomDefKind.TYPE_STRUCT, "std.core", "Array", source: "Array")
        let t = b.GetGenericTy("T")
        def.AddGenericTypeParam(t)
        def.SetType(b.GetStructTy(def, ArrayList<ArenaTypeRef>([t])))
        def.AddField("data", b.GetRefTy(b.GetRawArrayTy(t)))
        pkg.definitions.add(def.id)
        let sourceTy = b.GetRefTy(b.GetStructTy(def, ArrayList<ArenaTypeRef>([b.GetInt64Ty()])))
        let targetRecord = b.GetStructTy(def, ArrayList<ArenaTypeRef>([b.GetUInt64Ty()]))
        let targetTy = b.GetRefTy(targetRecord)
        let module = Module(pkg)
        try (ir = IRBuilder2(module), globalName = unsafe { LibC.mallocCString("static_array") }.asResource()) {
            let ctx = module.GetLLVMContext()
            let ref = ArenaCGType.GetRefType(ctx)
            let targetCGType = module.GetArenaCGType(targetTy)
            let native = targetCGType.GetLLVMType()
            let unit = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            let fn = module.GetOrInsertFunction("copy_reference_aggregate",
                ArenaCGType.GetCodeGenFunctionType(ctx, unit, ArrayList<LLVMTypeRef>([ref, native])))
            SetCangjieGC(fn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let owner = unsafe { LLVMGetParam(fn, 0u32) }
            let nativeBase = unsafe { LLVMGetParam(fn, 1u32) }
            let payload = ir.GetPayloadFromObject(owner)
            let stack = CastValueToType(ir, payload, sourceTy, targetTy, native)
            let layout = module.GetArenaCGType(targetRecord).GetLLVMType()
            @Expect(unsafe { LLVMGetAllocatedType(stack) }.toUIntNative(), layout.toUIntNative())
            let handle = module.GetLLVMModule().getOrThrow()
            let dest = unsafe { LLVMAddGlobal(handle.raw, layout, globalName.value) }
            unsafe { LLVMSetInitializer(dest, LLVMConstNull(layout)) }
            ir.CreateRefStore(CGValue(stack, targetCGType), nativeBase, dest, false)
            ir.CreateRetVoid()
            let body = VerifiedIR(module).split("@copy_reference_aggregate(")[1].split("\n}")[0]
            @Expect(body.contains("call void @llvm.cj.gcread.struct."))
            @Expect(body.contains("call void @llvm.cj.gcwrite.static.struct."))
            @Expect(!body.contains("@llvm.memcpy"))
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func referenceStructStoreReadsMutableStaticSourceBeforeWrite(): Unit {
        let b = CGFixture("static_aggregate_source")
        let pkg = b.pkg
        let record = b.CreateStructDef(pkg.name, "RefRecord")
        let recordTy = b.GetStructTy(record, ArrayList<ArenaTypeRef>())
        record.SetType(recordTy)
        record.AddField("data", b.GetRefTy(b.GetRawArrayTy(b.GetInt64Ty())))
        pkg.definitions.add(record.id)
        let module = Module(pkg, debug: true)
        try (ir = IRBuilder2(module),
            sourceName = unsafe { LibC.mallocCString("mutable_record") }.asResource(),
            wrapperName = unsafe { LibC.mallocCString("mutable_wrapper") }.asResource(),
            constantName = unsafe { LibC.mallocCString("constant_record") }.asResource(),
            destName = unsafe { LibC.mallocCString("dest_record") }.asResource()) {
            let ctx = module.GetLLVMContext()
            let handle = module.GetLLVMModule().getOrThrow()
            let layout = module.GetArenaCGType(recordTy).GetLLVMType()
            let refCGType = module.GetArenaCGType(b.GetRefTy(recordTy))
            let word = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            let wrapper = GetOrCreateNamedStructType(ctx, "RecordWrapper")
            SetStructTypeBody(wrapper, ArrayList<LLVMTypeRef>([word, layout]))
            let source = unsafe { LLVMAddGlobal(handle.raw, layout, sourceName.value) }
            let wrappedSource = unsafe { LLVMAddGlobal(handle.raw, wrapper, wrapperName.value) }
            let constant = unsafe { LLVMAddGlobal(handle.raw, layout, constantName.value) }
            let dest = unsafe { LLVMAddGlobal(handle.raw, layout, destName.value) }
            unsafe {
                LLVMSetInitializer(source, LLVMConstNull(layout))
                LLVMSetInitializer(wrappedSource, LLVMConstNull(wrapper))
                LLVMSetInitializer(constant, LLVMConstNull(layout))
                LLVMSetGlobalConstant(constant, 1)
                LLVMSetInitializer(dest, LLVMConstNull(layout))
            }
            let unit = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            let signature = ArenaCGType.GetCodeGenFunctionType(ctx, unit, ArrayList<LLVMTypeRef>([ArenaCGType.GetRefType(ctx)]))
            let cases = [("global_to_global", source, false, false),
                ("global_to_global_struct_base", source, false, true),
                ("global_field_to_heap", wrappedSource, true, false),
                ("constant_to_global", constant, false, false),
                ("local_to_global", LLVMNullValue(), false, false)]
            for ((name, input, toHeap, isStructBase) in cases) {
                let fn = module.GetOrInsertFunction(name, signature)
                SetCangjieGC(fn)
                ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
                let owner = unsafe { LLVMGetParam(fn, 0u32) }
                let src = if (toHeap) {
                    ir.CreateStructGEP(wrapper, input, 1u32, name: "source.field")
                } else if (input.isNull()) {
                    ir.CreateEntryAlloca(layout, name: "local.record")
                } else {
                    input
                }
                let slot = if (toHeap) {
                    ir.CreateStructGEP(wrapper, ir.GetPayloadFromObject(owner), 1u32, name: "dest.field")
                } else {
                    dest
                }
                ir.CreateRefStore(CGValue(src, refCGType), if (toHeap) { owner } else { dest }, slot, isStructBase)
                ir.CreateRetVoid()
            }
            let text = VerifiedIR(module)
            for ((name, input, toHeap, _) in cases) {
                let body = text.split("@" + name + "(")[1].split("\n}")[0]
                let writeIntrinsic = if (toHeap) { "gcwrite.struct" } else { "gcwrite.static.struct" }
                let write = "call void @llvm.cj." + writeIntrinsic + "."
                let barrierCalls = body.split("\n").filter({ line => line.contains("call void @llvm.cj.gc") }).toArray()
                let needsRead = !input.isNull() && input.toUIntNative() != constant.toUIntNative()
                let expectedCalls = if (needsRead) { 2 } else { 1 }
                @Expect(!body.contains("@llvm.memcpy"))
                @Expect(barrierCalls.size, expectedCalls)
                if (barrierCalls.size != expectedCalls) { continue }
                @Expect(barrierCalls[expectedCalls - 1].contains(write))
                if (needsRead) {
                    @Expect(barrierCalls[0].contains("call void @llvm.cj.gcread.static.struct."))
                    @Expect(barrierCalls[0].contains("ptr %gcwrite.agg.tmp,"))
                    let readSource = if (toHeap) { "@mutable_wrapper, i32 0, i32 1)" } else { "@mutable_record," }
                    @Expect(barrierCalls[0].contains(readSource))
                    @Expect(barrierCalls[1].contains("ptr %gcwrite.agg.tmp,"))
                } else {
                    @Expect(!body.contains("gcwrite.agg.tmp"))
                }
            }
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func typedAggregateStoresReadMutableStaticSources(): Unit {
        let b = CGFixture("typed_aggregate_source")
        let pkg = b.pkg
        let record = b.CreateStructDef(pkg.name, "RefRecord")
        let recordTy = b.GetStructTy(record, ArrayList<ArenaTypeRef>())
        record.SetType(recordTy)
        record.AddField("data", b.GetRefTy(b.GetRawArrayTy(b.GetInt64Ty())))
        pkg.definitions.add(record.id)
        let module = Module(pkg)
        try (ir = IRBuilder2(module),
            sourceName = unsafe { LibC.mallocCString("mutable_source") }.asResource(),
            destName = unsafe { LibC.mallocCString("mutable_dest") }.asResource()) {
            let ctx = module.GetLLVMContext()
            let handle = module.GetLLVMModule().getOrThrow()
            let layout = module.GetArenaCGType(recordTy).GetLLVMType()
            let refCGType = module.GetArenaCGType(b.GetRefTy(recordTy))
            let source = unsafe { LLVMAddGlobal(handle.raw, layout, sourceName.value) }
            let dest = unsafe { LLVMAddGlobal(handle.raw, layout, destName.value) }
            unsafe {
                LLVMSetInitializer(source, LLVMConstNull(layout))
                LLVMSetInitializer(dest, LLVMConstNull(layout))
            }
            let signature = ArenaCGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) },
                ArrayList<LLVMTypeRef>())
            for ((name, toStack) in [("to_stack", true), ("to_static", false), ("stack_to_stack", true)]) {
                let fn = module.GetOrInsertFunction(name, signature)
                SetCangjieGC(fn)
                ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
                let slot = if (toStack) { ir.CreateEntryAlloca(layout, name: "dest") } else { dest }
                let input = if (name == "stack_to_stack") { ir.CreateEntryAlloca(layout, name: "src") } else { source }
                CreateTypedStoreForAddress(ir, CGValue(input, refCGType), CGValue(slot, refCGType))
                ir.CreateRetVoid()
            }
            let text = VerifiedIR(module)
            let stack = text.split("@to_stack(")[1].split("\n}")[0]
            @Expect(stack.contains("gcread.static.struct.i64(ptr %dest, ptr @mutable_source,"))
            let staticBody = text.split("@to_static(")[1].split("\n}")[0]
            @Expect(staticBody.contains("gcread.static.struct.i64(ptr %gcwrite.agg.tmp, ptr @mutable_source,"))
            @Expect(staticBody.contains("gcwrite.static.struct.i64(ptr @mutable_dest, ptr %gcwrite.agg.tmp,"))
            let plain = text.split("@stack_to_stack(")[1].split("\n}")[0]
            @Expect(plain.contains("load ptr addrspace(1)"))
            @Expect(!plain.contains("llvm.memcpy"))
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    private func CheckAggregateStoreToManagedLocal(staticSource: Bool): Unit {
        let b = CGFixture("managed_local_aggregate_dest")
        let pkg = b.pkg
        let record = b.CreateStructDef(pkg.name, "RefRecord")
        let recordTy = b.GetStructTy(record, ArrayList<ArenaTypeRef>())
        record.SetType(recordTy)
        record.AddField("data", b.GetRefTy(b.GetRawArrayTy(b.GetInt64Ty())))
        pkg.definitions.add(record.id)
        let module = Module(pkg)
        try (ir = IRBuilder2(module), name = unsafe { LibC.mallocCString("mutable_source") }.asResource()) {
            let ctx = module.GetLLVMContext()
            let ref = ArenaCGType.GetRefType(ctx)
            let layout = module.GetArenaCGType(recordTy).GetLLVMType()
            let recordPtr = module.GetArenaCGType(b.GetRefTy(recordTy))
            let signature = ArenaCGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) },
                ArrayList<LLVMTypeRef>([ref]))
            let fn = module.GetOrInsertFunction("copy_to_managed_local", signature)
            SetCangjieGC(fn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let source = if (staticSource) {
                let handle = module.GetLLVMModule().getOrThrow()
                let global = unsafe { LLVMAddGlobal(handle.raw, layout, name.value) }
                unsafe { LLVMSetInitializer(global, LLVMConstNull(layout)) }
                global
            } else {
                ir.GetPayloadFromObject(unsafe { LLVMGetParam(fn, 0u32) })
            }
            let slot = ir.CreateEntryAlloca(layout, name: "dest")
            ir.CreateCJMemSetStructWith0(slot)
            let dest = ir.CreateAddrSpaceCast(slot, unsafe { LLVMPointerType(layout, 1u32) }, name: "managed.dest")
            @Assert(ir.IsPlainLocalReferenceAddress(dest))
            CreateTypedStoreForAddress(ir, CGValue(source, recordPtr), CGValue(dest, recordPtr))
            ir.CreateRetVoid()
            let body = VerifiedIR(module).split("@copy_to_managed_local(")[1].split("\n}")[0]
            let read = if (staticSource) { "gcread.static.struct" } else { "gcread.struct" }
            @Expect(body.contains("addrspacecast ptr %dest to ptr addrspace(1)"))
            @Expect(body.contains("call void @llvm.cj." + read + ".i64(ptr %gcwrite.agg.tmp,"))
            @Expect(body.contains("store ptr addrspace(1) %typed.copy.leaf, ptr %typed.copy.dst.field"))
            @Expect(!body.contains("addrspacecast ptr addrspace(1)"))
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func heapAggregateStoreToManagedLocalUsesNativeReadDestination(): Unit {
        CheckAggregateStoreToManagedLocal(false)
    }

    @TestCase
    func staticAggregateStoreToManagedLocalUsesNativeReadDestination(): Unit {
        CheckAggregateStoreToManagedLocal(true)
    }

    @TestCase
    func heapReferenceArrayStoreUsesStructReadTemporary(): Unit {
        let b = CGFixture("heap_ref_array_source")
        let module = Module(b.pkg)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let ref = ArenaCGType.GetRefType(ctx)
            let layout = unsafe { LLVMArrayType(ref, 2u32) }
            let signature = ArenaCGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) },
                ArrayList<LLVMTypeRef>([ref, ref]))
            let fn = module.GetOrInsertFunction("copy_reference_array", signature)
            SetCangjieGC(fn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let owner = unsafe { LLVMGetParam(fn, 0u32) }
            let dest = ir.GetPayloadFromObject(owner)
            let source = ir.GetPayloadFromObject(unsafe { LLVMGetParam(fn, 1u32) })
            ir.StoreHeapPayload(layout, owner, dest, source)
            ir.CreateRetVoid()
            let body = VerifiedIR(module).split("@copy_reference_array(")[1].split("\n}")[0]
            @Expect(body.contains("%gcwrite.agg.tmp = alloca { [2 x ptr addrspace(1)] }"))
            @Expect(!body.contains("alloca [2 x ptr addrspace(1)]"))
            @Expect(body.contains("call void @llvm.cj.memset.p0("))
            let calls = body.split("\n").filter({ line => line.contains("call void @llvm.cj.gc") }).toArray()
            @Assert(calls.size, 2)
            @Expect(calls[0].contains("gcread.struct.i64(ptr %gcwrite.agg.tmp,"))
            @Expect(calls[1].contains("gcwrite.struct.p0.i64("))
            @Expect(calls[1].contains("ptr %gcwrite.agg.tmp, i64 16)"))
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func rawArrayLiteralReadsMutableStaticAggregate(): Unit {
        let b = CGFixture("raw_array_static_source")
        let pkg = b.pkg
        let record = b.CreateStructDef(pkg.name, "RefRecord")
        let recordTy = b.GetStructTy(record, ArrayList<ArenaTypeRef>())
        record.SetType(recordTy)
        record.AddField("data", b.GetRefTy(b.GetRawArrayTy(b.GetInt64Ty())))
        pkg.definitions.add(record.id)
        let source = b.CreateGlobalVar(b.GetRefTy(recordTy), "mutable_source", packageName: pkg.name)
        let arrayTy = b.GetRefTy(b.GetRawArrayTy(recordTy))
        let fn = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>([arrayTy]), b.GetVoidTy()), "init_elements")
        let array = fn.Param(arrayTy, INVALID_LOCATION)
        let group = CGGroup(fn)
        let bb = group.Block()
        bb.RawArrayLiteralInit(b.GetUnitTy(), array, [bb.Symbol(source)])
        bb.Exit()
        let module = Module(pkg)
        try {
            EmitFunctionIR(module, fn)
            let calls = VerifiedIR(module).split("\n").filter({ line => line.contains("call void @llvm.cj.gc") }).toArray()
            @Assert(calls.size, 2)
            @Expect(calls[0].contains("gcread.static.struct"))
            @Expect(calls[0].contains("mutable_source"))
            @Expect(calls[1].contains("gcwrite.struct"))
            @Expect(calls[1].contains("ptr %gcwrite.agg.tmp,"))
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func heapAggregateStoreReadsSourceBeforeWriting(): Unit {
        let b = CGFixture("heap_aggregate_source")
        let module = Module(b.pkg)
        try (ir = IRBuilder2(module), name = unsafe { LibC.mallocCString("mutable_source") }.asResource()) {
            let ctx = module.GetLLVMContext()
            let ref = ArenaCGType.GetRefType(ctx)
            let layout = ir.CreateAnonymousStructType(ArrayList<LLVMTypeRef>([ref]))
            let handle = module.GetLLVMModule().getOrThrow()
            let global = unsafe { LLVMAddGlobal(handle.raw, layout, name.value) }
            unsafe { LLVMSetInitializer(global, LLVMConstNull(layout)) }
            let signature = ArenaCGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) },
                ArrayList<LLVMTypeRef>([ref, ref]))
            for ((fnName, staticSource) in [("static_to_heap", true), ("heap_to_heap", false)]) {
                let fn = module.GetOrInsertFunction(fnName, signature)
                SetCangjieGC(fn)
                ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
                let owner = unsafe { LLVMGetParam(fn, 0u32) }
                let dest = ir.GetPayloadFromObject(owner)
                let source = if (staticSource) { global } else {
                    ir.GetPayloadFromObject(unsafe { LLVMGetParam(fn, 1u32) })
                }
                ir.StoreHeapPayload(layout, owner, dest, source)
                ir.CreateRetVoid()
            }
            let text = VerifiedIR(module)
            for ((fnName, read) in [("static_to_heap", "gcread.static.struct"), ("heap_to_heap", "gcread.struct")]) {
                let body = text.split("@" + fnName + "(")[1].split("\n}")[0]
                let calls = body.split("\n").filter({ line => line.contains("call void @llvm.cj.gc") }).toArray()
                @Assert(calls.size, 2)
                @Expect(calls[0].contains(read))
                @Expect(calls[0].contains("ptr %gcwrite.agg.tmp,"))
                if (fnName == "heap_to_heap") {
                    @Expect(calls[0].contains("ptr addrspace(1) %1, ptr addrspace(1) "))
                }
                @Expect(calls[1].contains("gcwrite.struct"))
                @Expect(calls[1].contains("ptr %gcwrite.agg.tmp,"))
            }
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func structZeroInitKeepsCangjieMemset(): Unit {
        let b = CGFixture("struct_zero")
        let module = Module(b.pkg)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let unit = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            let layout = GetOrCreateNamedStructType(ctx, "Zeroed")
            SetStructTypeBody(layout, ArrayList<LLVMTypeRef>([unsafe { LLVMInt64TypeInContext(ctx.raw) }]))
            let fn = module.GetOrInsertFunction("zero_struct", ArenaCGType.GetCodeGenFunctionType(ctx, unit))
            SetCangjieGC(fn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let slot = ir.CreateEntryAlloca(layout)
            ir.CreateCJMemSetStructWith0(slot)
            ir.CreateRetVoid()
            let body = VerifiedIR(module).split("@zero_struct(")[1].split("\n}")[0]
            @Expect(body.contains("call void @llvm.cj.memset.p0("))
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func castFunctionCallRoundTripsBitcode(): Unit {
        let b = CGFixture("opaque_call")
        let module = Module(b.pkg)
        let dir = Directory.createTemp(".").toString()
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let unit = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            let word = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            let declTy = ArenaCGType.GetCodeGenFunctionType(ctx, unit, ArrayList<LLVMTypeRef>([word, word]))
            let callTy = ArenaCGType.GetCodeGenFunctionType(ctx, unit, ArrayList<LLVMTypeRef>([word]))
            let target = module.GetOrInsertFunction("target", declTy)
            let fn = module.GetOrInsertFunction("caller", ArenaCGType.GetCodeGenFunctionType(ctx, unit))
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let callee = ir.CreateBitCast(target, unsafe { LLVMPointerType(callTy, 0) })
            @Assert(callee.toUIntNative(), target.toUIntNative())
            ir.CreateCall(callee, callTy, ArrayList<LLVMValueRef>([ir.GetInt64(17)]))
            ir.CreateRetVoid()
            module.FinalizeDebugInfo()
            let handle = module.GetLLVMModule().getOrThrow()
            let path = dir + "/call.bc"
            @Assert(LLVMWriteBitcodeToFileChecked(handle, path).ok)
            let dis = getVariable("CANGJIE_HOME").getOrThrow() + "/third_party/llvm/bin/llvm-dis"
            let (rc, output, error) = executeWithOutput(dis, [path, "-o", "-"])
            @Assert(String.fromUtf8(error), "")
            @Assert(rc, 0)
            @Expect(String.fromUtf8(output).contains("call void @target(i64 17)"))
            @Expect(VerifyModule(handle).ok)
        } finally {
            let _ = removeIfExists(dir, recursive: true)
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func specializedManagedCallUsesCallSiteContract(): Unit {
        let b = CGFixture("opaque_managed")
        let pkg = b.pkg
        let object = b.CreateClassDef(pkg.name, "Object")
        let objectTy = b.GetClassTy(object, ArrayList<ArenaTypeRef>())
        object.SetType(objectTy)
        pkg.definitions.add(object.id)
        let module = Module(pkg)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let signature = b.GetFuncTy(ArrayList<ArenaTypeRef>(), b.GetRefTy(objectTy))
            let callTy = module.BuildCallSignature(signature)
            let raw = callTy.LLVMType()
            let declTy = ArenaCGType.GetCodeGenFunctionType(ctx, unsafe { LLVMGetReturnType(raw) },
                ArrayList<LLVMTypeRef>([unsafe { LLVMInt64TypeInContext(ctx.raw) }]))
            let target = module.GetOrInsertFunction("specialized", declTy)
            AddFnStringAttr(target, HAS_WITH_TI_WRAPPER_ATTR)
            let direct = module.GetOrInsertFunction("direct", raw)
            let fn = module.GetOrInsertFunction("caller", raw)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            ir.CreateCallOrInvoke(callTy, direct, ArrayList<CGValue>())
            let casted = ir.CreateBitCast(target, unsafe { LLVMPointerType(raw, 0) })
            let result = ir.CreateCallOrInvoke(callTy, casted, ArrayList<CGValue>())
            ir.CreateRet(result)

            // Raw pointers still use a side-effect-free representation marker.
            let ptr = unsafe { LLVMPointerType(LLVMInt8TypeInContext(ctx.raw), 0u32) }
            let marker = module.GetOrInsertFunction("mark_raw", ArenaCGType.GetCodeGenFunctionType(ctx,
                ptr, ArrayList<LLVMTypeRef>([ptr])))
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(marker, "entry"))
            ir.CreateRet(ir.CreatePlainSafeRepresentationMarker(unsafe { LLVMGetParam(marker, 0u32) }))
            let text = VerifiedIR(module)
            @Expect(text.contains("call ptr addrspace(1) @direct()"))
            @Expect(text.contains('call "cj.repr.ret"="plain_safe" ptr addrspace(1) @specialized()'))
            // AS1 carries the representation contract on the call itself.
            // The result must flow straight to the return, without a marker.
            @Expect(!text.split("@caller(")[1].split("\n}")[0].contains("@llvm.ptr.annotation."))
            @Expect(text.contains("call ptr @llvm.ptr.annotation.p0.p0("))
            @Expect(text.contains("{ willreturn memory(none) }"))
            let ret = unsafe { LLVMGetBasicBlockTerminator(LLVMGetFirstBasicBlock(fn)) }
            @Assert(!unsafe { LLVMIsACallInst(result) }.isNull())
            @Expect(unsafe { LLVMGetCalledValue(result) }.toUIntNative(), target.toUIntNative())
            @Expect(unsafe { LLVMGetOperand(ret, 0u32) }.toUIntNative(), result.toUIntNative())
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func nativeArrayViewArgumentHasDereferenceableStorage(): Unit {
        let b = CGFixture("array_arguments")
        let module = Module(b.pkg)
        try {
            let ctx = module.GetLLVMContext()
            let ref = ArenaCGType.GetRefType(ctx)
            let word = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            let unit = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            let view = GetOrCreateNamedStructType(ctx, "record.std.core:Array<T>")
            SetStructTypeBody(view, ArrayList<LLVMTypeRef>([ref, word, word]))
            let native = unsafe { LLVMPointerType(view, 0u32) }
            let managed = unsafe { LLVMPointerType(view, 1u32) }
            let fn = module.GetOrInsertFunction("view_arguments",
                ArenaCGType.GetCodeGenFunctionType(ctx, unit, ArrayList<LLVMTypeRef>([native, managed, native])))
            AddAggregateParamAttribute(fn, 0u32, view, size: 24, isCoreArray: true)
            AddAggregateParamAttribute(fn, 0u32, view, size: 8, isCoreArray: true)
            AddAggregateParamAttribute(fn, 1u32, view, size: 24, isCoreArray: true)
            AddAggregateParamAttribute(fn, 2u32, view, size: 24)
            let attr = GetAttributeAtIndex(fn, 1u32, "dereferenceable")
            @Assert(!attr.isNull())
            @Expect(unsafe { LLVMGetEnumAttributeValue(attr) }, 24u64)
            @Expect(!HasAttributeAtIndex(fn, 2u32, "dereferenceable"))
            @Expect(!HasAttributeAtIndex(fn, 3u32, "dereferenceable"))
            @Assert(module.Verify())
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func tupleTypeIntrinsicUsesPointerAddressSpace(): Unit {
        let b = CGFixture("opaque_tuple")
        let module = Module(b.pkg)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let unit = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            let byte = unsafe { LLVMInt8TypeInContext(ctx.raw) }
            let ti = unsafe { LLVMConstNull(LLVMPointerType(byte, 0)) }
            let fn = module.GetOrInsertFunction("check", ArenaCGType.GetCodeGenFunctionType(ctx, unit))
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            for (space in [0u32, 1u32]) {
                let obj = unsafe { LLVMConstNull(LLVMPointerType(byte, space)) }
                ir.CallIntrinsicIsTupleTypeOf(ArrayList<LLVMValueRef>([obj, ti, ti]))
            }
            ir.CreateRetVoid()
            let text = VerifiedIR(module)
            for (suffix in ["p0", "p1"]) {
                @Expect(text.contains("call i1 @llvm.cj.is.tupletype.of." + suffix + "("))
            }
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    private func CheckManagedAggregateStore(rawArray: Bool): Unit {
        let b = CGFixture("opaque_barriers")
        let pkg = b.pkg
        let array = b.CreateStructDef(pkg.name, "Array")
        let t = b.GetGenericTy("T")
        array.AddGenericTypeParam(t)
        array.SetType(b.GetStructTy(array, ArrayList<ArenaTypeRef>([t])))
        array.AddField("data", b.GetRefTy(b.GetRawArrayTy(t)))
        pkg.definitions.add(array.id)
        let bytes = b.GetStructTy(array, ArrayList<ArenaTypeRef>([b.GetUInt8Ty()]))
        let handle = b.CreateStructDef(pkg.name, "CPointerHandle")
        let handleTy = b.GetStructTy(handle, ArrayList<ArenaTypeRef>())
        handle.SetType(handleTy)
        handle.AddField("ptr", b.GetCPointerTy(b.GetUInt8Ty()))
        handle.AddField("array", bytes)
        pkg.definitions.add(handle.id)
        let payload = if (rawArray) { bytes } else { handleTy }
        let object = b.CreateClassDef("std.core", "Object", "Object")
        let objectTy = b.GetClassTy(object, ArrayList<ArenaTypeRef>())
        object.SetType(objectTy)
        b.pkg.typeArena.SetObjectDef(objectTy.row.defId)
        let holder = b.CreateClassDef(pkg.name, "Holder")
        holder.SetSuperClassTy(objectTy)
        let holderTy = b.GetClassTy(holder, ArrayList<ArenaTypeRef>())
        holder.SetType(holderTy)
        holder.AddField("value", payload)
        pkg.definitions.add(holder.id)
        let srcTy = b.GetRefTy(holderTy)
        let dstTy = if (rawArray) { b.GetRefTy(b.GetRawArrayTy(payload)) } else { srcTy }
        let fn = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>([srcTy, dstTy]), b.GetVoidTy()), "store_payload")
        let src = fn.Param(srcTy, INVALID_LOCATION)
        let dest = fn.Param(dstTy, INVALID_LOCATION)
        let group = CGGroup(fn)
        let bb = group.Block()
        let field = ArrayList<UInt64>([0])
        let address = bb.GetElementRef(b.GetRefTy(payload), src, field)
        if (rawArray) {
            bb.RawArrayLiteralInit(b.GetUnitTy(), dest, [address])
        } else {
            bb.StoreElementRef(address, dest, field)
        }
        bb.Exit()
        let module = Module(pkg, debug: !rawArray)
        let dir = Directory.createTemp(".").toString()
        try {
            EmitFunctionIR(module, fn)
            module.Opt()
            let ir = VerifiedIR(module)
            let layout = module.GetArenaCGType(payload).GetLLVMType()
            let name = LLVMCStringToString(unsafe { LLVMGetStructName(layout) }).getOrThrow()
            for (intrinsic in ["gcread.struct", "gcwrite.struct"]) {
                let calls = ir.split("\n").filter({ line => line.contains("call void @llvm.cj." + intrinsic) }).toArray()
                @Assert(!calls.isEmpty())
                for (call in calls) {
                    let node = call.split("!AggType ")[1].split(",")[0]
                    @Expect(ir.contains(node + ' = !{%"' + name + '" undef}') ||
                        ir.contains(node + ' = !{%' + name + ' undef}'))
                }
            }
            let path = dir + "/barriers.bc"
            @Assert(LLVMWriteBitcodeToFileChecked(module.GetLLVMModule().getOrThrow(), path).ok)
            let opt = getVariable("CANGJIE_HOME").getOrThrow() + "/third_party/llvm/bin/opt"
            let (rc, _, err) = executeWithOutput(opt,
                [path, "-passes=default<O2>", "--only-verify-out", "-disable-output"])
            if (rc != 0) { println(String.fromUtf8(err)) }
            @Expect(rc, 0)
        } finally {
            let _ = removeIfExists(dir, recursive: true)
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func rawArrayLiteralReadsAndWritesGenericAggregate(): Unit { CheckManagedAggregateStore(true) }

    @TestCase
    func debugMemberCopyReadsAndWritesNestedAggregate(): Unit { CheckManagedAggregateStore(false) }

    private func ArrayTestEnum(b: ArenaCGDeclarations, name: String, variants: Array<Array<ArenaTypeRef>>): ArenaTypeRef {
        let pkg = b.pkg
        let def = b.CreateEnumDef(pkg.name, name)
        let ty = b.GetEnumTy(def, ArrayList<ArenaTypeRef>())
        def.SetType(ty)
        for (i in 0..variants.size) {
            let args = ArrayList<ArenaTypeRef>(variants[i])
            def.AddCtor("Case${i}", args)
        }
        pkg.definitions.add(def.id)
        return ty
    }

    @TestCase
    func heapArrayInitSetGetUseElementReferenceLayout(): Unit {
        let b = CGFixture("array_barriers")
        let pkg = b.pkg
        let stringDef = b.CreateStructDef("std.core", "String")
        let stringTy = b.GetStructTy(stringDef, ArrayList<ArenaTypeRef>())
        stringDef.SetType(stringTy)
        stringDef.AddField("myData", b.GetRefTy(b.GetRawArrayTy(b.GetUInt8Ty())))
        stringDef.AddField("start", b.GetUInt32Ty())
        stringDef.AddField("length", b.GetUInt32Ty())
        pkg.definitions.add(stringDef.id)
        let objectDef = b.CreateClassDef("std.core", "Object")
        let objectTy = b.GetClassTy(objectDef, ArrayList<ArenaTypeRef>())
        objectDef.SetType(objectTy)
        b.pkg.typeArena.SetObjectDef(objectTy.row.defId)
        let objects = b.GetVArrayTy(b.GetRefTy(objectTy), 4u64)
        let numbers = b.GetVArrayTy(b.GetInt64Ty(), 3u64)
        let strings = b.GetVArrayTy(stringTy, 3u64)
        let emptyStrings = b.GetVArrayTy(stringTy, 0u64)
        let format = ArrayTestEnum(b, "FormatType", [[b.GetInt64Ty()], [b.GetRuneTy()], []])
        let option = ArrayTestEnum(b, "MaybeString", [[stringTy], []])
        let boxed = ArrayTestEnum(b, "StringOrInt", [[stringTy], [b.GetInt64Ty()]])
        let nested = ArrayTestEnum(b, "StringsOrInt", [[strings], [b.GetInt64Ty()]])
        let initFn = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>(), b.GetUnitTy()), "package_init")
        initFn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        initFn.SetType(b.GetFuncTy(ArrayList<ArenaTypeRef>(), b.GetVoidTy()))
        pkg.typeArena.SetPackageInitFuncIds(initFn.id, ARENA_INVALID_ID)
        let module = Module(pkg)
        let pkgCtx = module.GetCGContext().GetCGPkgContext()
        pkgCtx.AddCGModule(module)
        let dir = Directory.createTemp(".").toString()
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let ref = ArenaCGType.GetRefType(ctx)
            let word = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            let voidTy = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            // The native verifier disallows stack arrays of bare managed pointers.
            // Check their storage here and exercise managed array copies with String below.
            let objectArray = module.GetArenaCGType(objects)
            @Expect(ir.IsTypeContainsRef(objectArray.GetLLVMType()))
            @Expect(ir.IsTypeContainsRef(objectArray.GetLayoutType()))
            for ((name, elem, hasRef, scalar) in [
                ("format", format, false, false), ("numbers", numbers, false, false),
                ("strings", strings, true, false),
                ("empty_strings", emptyStrings, false, false), ("option", option, true, false),
                ("boxed", boxed, true, true), ("nested", nested, true, true)
            ]) {
                let ty = module.GetArenaCGType(elem)
                let storage = ty.GetLLVMType()
                @Expect(ir.IsTypeContainsRef(storage), hasRef)
                @Expect(ir.IsTypeContainsRef(ty.GetLayoutType()), hasRef)
                if (name == "format") {
                    @Expect(LLVMConsumeMessage(unsafe { LLVMPrintTypeToString(storage) }), "[12 x i8]")
                }
                let isBoxed = storage.toUIntNative() == ref.toUIntNative()
                @Expect(isBoxed, scalar)
                let input = if (isBoxed) { ref } else { unsafe { LLVMPointerType(storage, 0u32) } }
                let fn = module.GetOrInsertFunction(name, ArenaCGType.GetCodeGenFunctionType(ctx, voidTy,
                    ArrayList<LLVMTypeRef>([ref, word, input])))
                SetCangjieGC(fn)
                ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
                let arr = unsafe { LLVMGetParam(fn, 0u32) }
                let count = unsafe { LLVMGetParam(fn, 1u32) }
                let arrayTy = b.GetRawArrayTy(elem)
                ir.CallArrayInit(arr, count, unsafe { LLVMGetParam(fn, 2u32) }, arrayTy)
                let value = ir.CallArrayIntrinsicGet(arrayTy, arr, ir.GetInt64(0), false)
                let write = ir.CallArrayIntrinsicSet(arrayTy, arr, ir.GetInt64(1), CGValue(value, ty), false)
                if (hasRef && !scalar) {
                    let node = LLVMGetInstructionMetadata(ctx, write, "AggType").getOrThrow()
                    let layout = LLVMGetLayoutMetadataType(node).getOrThrow()
                    @Expect(ir.IsTypeContainsRef(layout))
                    @Expect(module.GetTypeSize(layout), module.GetTypeSize(storage))
                }
                ir.CreateRetVoid()
                CGFunction.AddZeroInitForStructWithRefField(module, fn)
                let body = module.GetLLVMModule().getOrThrow().PrintToString()
                    .split("@" + name + "(")[1].split("\n}")[0]
                for ((op, countExpected) in [("gcwrite", 2), ("gcread", 1)]) {
                    let calls = body.split("\n").filter({ line => line.contains("call ") &&
                        line.contains("@llvm.cj." + op + ".struct.") }).toArray()
                    @Expect(calls.size, if (hasRef && !scalar) { countExpected } else { 0 })
                    for (call in calls) { @Expect(call.contains("!AggType ")) }
                }
                if (scalar) {
                    if (HasLLVMStoreCJStrength()) {
                        @Expect(body.contains("load ptr addrspace(1), ptr addrspace(1)"))
                        @Expect(ReferenceWriteStrengths(module.GetLLVMModule().getOrThrow(), name), [1u32, 1u32])
                        @Expect(!body.contains("@llvm.cj.gcread.ref("))
                        @Expect(!body.contains("@llvm.cj.gcwrite.ref("))
                    } else {
                        @Expect(body.contains("@llvm.cj.gcread.ref("))
                        @Expect(body.contains("@llvm.cj.gcwrite.ref("))
                    }
                }
            }
            // Finalization emits type-bearing !AggType metadata without 0_for_keeping_some_types.
            GenSubCHIRPackages(pkgCtx)
            let finalIR = VerifiedIR(module)
            @Assert(finalIR.contains("define void @strings("))
            @Expect(!finalIR.contains("0_for_keeping_some_types"))
            let path = dir + "/array.bc"
            @Assert(LLVMWriteBitcodeToFileChecked(module.GetLLVMModule().getOrThrow(), path).ok)
            let opt = getVariable("CANGJIE_HOME").getOrThrow() + "/third_party/llvm/bin/opt"
            let (rc, _, err) = executeWithOutput(opt, [path, "-passes=default<O2>",
                "--only-verify-out", "-disable-output"])
            if (rc != 0) { println(String.fromUtf8(err)) }
            @Expect(rc, 0)
        } finally {
            let _ = removeIfExists(dir, recursive: true)
            pkgCtx.Clear()
        }
    }

    @TestCase
    func unnamedBarrierLayoutsResolveToSizedStructs(): Unit {
        let b = CGFixture("unnamed_barriers")
        let module = Module(b.pkg)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let word = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            let literal = ir.CreateAnonymousStructType(ArrayList<LLVMTypeRef>([word, ArenaCGType.GetRefType(ctx)]))
            let array = unsafe { LLVMArrayType(literal, 3u32) }
            let fn = module.GetOrInsertFunction("store",
                ArenaCGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) },
                    ArrayList<LLVMTypeRef>([ArenaCGType.GetRefType(ctx)])))
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let dest = unsafe { LLVMGetParam(fn, 0u32) }
            for (ty in [literal, array]) {
                let size = ir.GetInt64(Int64(module.GetTypeSize(ty)))
                let call = ir.CallGCWriteAgg(ty, ArrayList<LLVMValueRef>([dest, dest, ir.CreateEntryAlloca(ty), size]))
                let node = LLVMGetInstructionMetadata(ctx, call, "AggType").getOrThrow()
                let layout = LLVMGetLayoutMetadataType(node).getOrThrow()
                @Expect(unsafe { LLVMIsLiteralStruct(layout) } != 0)
                @Expect(module.GetTypeSize(layout), module.GetTypeSize(ty))
                let first = unsafe { LLVMStructGetTypeAtIndex(layout, 0u32) }
                let expected = if (ty.toUIntNative() == literal.toUIntNative()) { word } else { array }
                @Expect(first.toUIntNative(), expected.toUIntNative())
            }
            ir.CreateRetVoid()
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func largePrimitiveVArrayUsesOneCopyPerAggregate(): Unit {
        let b = CGFixture("primitive_varray_copy")
        let module = Module(b.pkg)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let varray = b.GetVArrayTy(b.GetInt64Ty(), 16u64)
            let array = module.GetArenaCGType(varray).GetLLVMType()
            let fn = module.GetOrInsertFunction("copy_arrays",
                ArenaCGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) },
                    ArrayList<LLVMTypeRef>()))
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            ir.CopyNativeAggregate(array, ir.CreateEntryAlloca(array), ir.CreateEntryAlloca(array))
            ir.CreateRetVoid()
            let body = VerifiedIR(module).split("@copy_arrays(")[1].split("\n}")[0]
            let instructions = body.split("\n").filter({ line => line.startsWith("  ") }).toArray()
            @Expect(instructions.size <= 8)
            let copies = instructions.filter({ line => line.contains("call void @llvm.cj.copy.no.ref.struct") }).toArray()
            @Assert(copies.size, 1)
            @Expect(body.contains("@llvm.cj.copy.no.ref.struct"))
            @Expect(body.contains("i64 128"))
            @Expect(!body.contains("@llvm.memcpy") && !body.contains("@llvm.memmove"))
            CheckCJIR(module)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func constantPrimitiveRawArrayInitUsesTypedCopy(): Unit {
        let b = CGFixture("constant_primitive_raw_array")
        let pkg = b.pkg
        let elemTy = b.GetInt64Ty()
        let arrayTy = b.GetRawArrayTy(elemTy)
        let arrayRefTy = b.GetRefTy(arrayTy)
        let fn = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>([arrayRefTy]), b.GetVoidTy()),
            "init_constant_array")
        let array = fn.Param(arrayRefTy, INVALID_LOCATION)
        let group = CGGroup(fn)
        let bb = group.Block()
        let values = ArrayList<CGOperand>()
        for (index in 0..16) {
            values.add(bb.Constant(elemTy, UInt64(index + 1)))
        }
        bb.RawArrayLiteralInit(b.GetUnitTy(), array, values.toArray())
        bb.Exit()
        let module = Module(pkg)
        try {
            EmitFunctionIR(module, fn)
            let body = VerifiedIR(module).split("@init_constant_array(")[1].split("\n}")[0]
            @Expect(body.contains("store i64 ") && body.contains(", ptr addrspace(1)"))
            @Expect(!body.contains("@llvm.memcpy") && !body.contains("@llvm.memmove"))
            CheckCJIR(module)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func valueStructCopyFromOpaqueArgumentUsesTypedNoRefHelper(): Unit {
        let b = CGFixture("value_struct_copy")
        let pkg = b.pkg
        let entry = b.CreateStructDef(pkg.name, "DeclRef")
        let entryTy = b.GetStructTy(entry, ArrayList<ArenaTypeRef>())
        entry.SetType(entryTy)
        entry.AddField("index", b.GetInt64Ty())
        entry.AddField("kind", b.GetUInt32Ty())
        pkg.definitions.add(entry.id)
        let module = Module(pkg)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let layout = module.GetArenaCGType(entryTy).GetLLVMType()
            @Assert(!ir.IsTypeContainsRef(layout))
            let fn = module.GetOrInsertFunction("store_value",
                ArenaCGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) },
                    ArrayList<LLVMTypeRef>([unsafe { LLVMPointerType(layout, 0u32) }])))
            SetCangjieGC(fn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let value = unsafe { LLVMGetParam(fn, 0u32) }
            let slot = ir.CreateEntryAlloca(layout, name: "slot")
            let size = unsafe {
                LLVMConstInt(LLVMInt64TypeInContext(ctx.raw), module.GetTypeSize(layout), 0)
            }
            ir.CopyNoRefOrMemCpy(layout, slot, value, size)
            ir.CreateRetVoid()
            let body = VerifiedIR(module).split("@store_value(")[1].split("\n}")[0]
            let copies = body.split("\n").filter({ line => line.contains("@llvm.cj.copy.no.ref.struct") }).toArray()
            @Assert(copies.size, 1)
            @Expect(copies[0].contains("!AggType"))
            @Expect(!body.contains("@llvm.memcpy") && !body.contains("@llvm.memmove"))
            CheckCJIR(module)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func enumValueStoreIntoRawArrayElementUsesTypedAggregateCopy(): Unit {
        let b = CGFixture("enum_value_store")
        let pkg = b.pkg
        let enumDef = b.CreateEnumDef(pkg.name, "ArenaDeclRef")
        let enumTy = b.GetEnumTy(enumDef, ArrayList<ArenaTypeRef>())
        enumDef.SetType(enumTy)
        enumDef.AddCtor("Func", ArrayList<ArenaTypeRef>([b.GetUInt32Ty()]))
        enumDef.AddCtor("Global", ArrayList<ArenaTypeRef>([b.GetUInt32Ty()]))
        enumDef.AddCtor("Param", ArrayList<ArenaTypeRef>([b.GetUInt32Ty(), b.GetUInt32Ty()]))
        pkg.definitions.add(enumDef.id)
        let module = Module(pkg)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let layout = module.GetArenaCGType(enumTy).GetLLVMType()
            let refEnumCGType = module.GetArenaCGType(b.GetRefTy(enumTy))
            let arrayTy = b.GetRawArrayTy(enumTy)
            let fn = module.GetOrInsertFunction("store_enum_value",
                ArenaCGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) },
                    ArrayList<LLVMTypeRef>([unsafe { LLVMPointerType(layout, 0u32) }])))
            SetCangjieGC(fn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let value = unsafe { LLVMGetParam(fn, 0u32) }
            let array = ir.AllocateArray(arrayTy, ir.GetInt64(1))
            let slot = ir.GetArrayElementAddr(arrayTy, array, ir.GetInt64(0), false)
            ir.CreateStore(CGValue(value, refEnumCGType), CGValue(slot, refEnumCGType))
            ir.CreateRetVoid()
            let body = VerifiedIR(module).split("@store_enum_value(")[1].split("\n}")[0]
            @Expect(!body.contains("@llvm.memcpy") && !body.contains("@llvm.memmove"))
            @Expect(body.contains("load i8, ptr") && body.contains("store i8 ") && body.contains(", ptr addrspace(1)"))
            CheckCJIR(module)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func primitiveVArrayInsideManagedArrayUsesTypedCopies(): Unit {
        let b = CGFixture("heap_varray_copy")
        let pkg = b.pkg
        let payload = b.GetTupleTy(ArrayList<ArenaTypeRef>([b.GetInt64Ty(), b.GetVArrayTy(b.GetRuneTy(), 4096u64)]))
        let entry = b.CreateStructDef(pkg.name, "Entry")
        let entryTy = b.GetStructTy(entry, ArrayList<ArenaTypeRef>())
        entry.SetType(entryTy)
        entry.AddField("data", b.GetRefTy(b.GetRawArrayTy(b.GetUInt8Ty())))
        entry.AddField("payload", payload)
        pkg.definitions.add(entry.id)
        let module = Module(pkg)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let layout = module.GetArenaCGType(entryTy).GetLLVMType()
            let field = module.GetArenaCGType(payload).GetLLVMType()
            @Assert(ir.IsTypeContainsRef(layout) && !ir.IsTypeContainsRef(field))
            let fn = module.GetOrInsertFunction("copy_fields",
                ArenaCGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) },
                    ArrayList<LLVMTypeRef>([unsafe { LLVMPointerType(field, 0u32) }])))
            SetCangjieGC(fn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let native = unsafe { LLVMGetParam(fn, 0u32) }
            let arrayTy = b.GetRawArrayTy(entryTy)
            let array = ir.AllocateArray(arrayTy, ir.GetInt64(2))
            let first = ir.CreateStructGEP(layout, ir.GetArrayElementAddr(arrayTy, array, ir.GetInt64(0), false), 1u32)
            let second = ir.CreateStructGEP(layout, ir.GetArrayElementAddr(arrayTy, array, ir.GetInt64(1), false), 1u32)
            ir.CopyNativeAggregate(field, native, first)
            ir.CopyNativeAggregate(field, first, second)
            ir.CopyNativeAggregate(field, second, native)
            ir.CreateRetVoid()
            let body = VerifiedIR(module).split("@copy_fields(")[1].split("\n}")[0]
            @Expect(body.contains("@llvm.cj.malloc.array("))
            @Expect(!body.contains("llvm.memcpy") && !body.contains("llvm.memmove"))
            let instructions = body.split("\n").filter({ line => line.startsWith("  ") }).toArray()
            @Expect(instructions.size < 70)
            @Expect(instructions.filter({ line => line.contains("phi i64") }).toArray().size, 3)
            let bounds = instructions.filter({ line => line.contains("icmp ne i64") && line.contains(", 4096") })
            @Expect(bounds.toArray().size, 3)
            @Expect(instructions.filter({ line => line.contains("load i32, ptr addrspace(1)") }).toArray().size, 2)
            let stores = instructions.filter({ line => line.contains("store i32") && line.contains("ptr addrspace(1)") })
            @Expect(stores.toArray().size, 2)
            CheckCJIR(module)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func freshNestedReferenceArraysAndEmptyCopies(): Unit {
        CheckNestedCopies(false)
        CheckNestedCopies(true)
    }

    private func CheckNestedCopies(serialize: Bool): Unit {
        let b = CGFixture("nested_varray_copy")
        let module = Module(b.pkg)
        module.needsSerializableBarriers = serialize
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let ref = ArenaCGType.GetRefType(ctx)
            let nested = unsafe { LLVMArrayType(LLVMArrayType(ref, 16u32), 16u32) }
            let empty = ir.CreateAnonymousStructType(ArrayList<LLVMTypeRef>())
            let signature = ArenaCGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) },
                ArrayList<LLVMTypeRef>([ref, unsafe { LLVMPointerType(nested, 0u32) }]))
            for (name in ["nested_copy", "empty_copy"]) {
                let fn = module.GetOrInsertFunction(name, signature)
                SetCangjieGC(fn)
                ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
                let owner = unsafe { LLVMGetParam(fn, 0u32) }
                let source = unsafe { LLVMGetParam(fn, 1u32) }
                let dest = ir.GetPayloadFromObject(owner)
                if (name == "nested_copy") {
                    ir.CopyAggregateTyped(nested, source, dest, owner: owner, fresh: true)
                } else {
                    for (ty in [unsafe { LLVMArrayType(ref, 0u32) }, unsafe { LLVMArrayType(empty, 4096u32) }]) {
                        ir.CopyAggregateTyped(ty, source, dest, owner: owner, fresh: true)
                    }
                }
                ir.CreateRetVoid()
            }
            let text = VerifiedIR(module)
            let body = text.split("@nested_copy(")[1].split("\n}")[0]
            let instructions = body.split("\n").filter({ line => line.startsWith("  ") }).toArray()
            @Expect(instructions.size < 32)
            @Expect(instructions.filter({ line => line.contains("phi i64") }).toArray().size, 2)
            let bounds = instructions.filter({ line => line.contains("icmp ne i64") && line.contains(", 16") })
            @Expect(bounds.toArray().size, 2)
            @Expect(body.contains("icmp ne ptr addrspace(1)"))
            let handle = module.GetLLVMModule().getOrThrow()
            @Expect(ReferenceWriteStrengths(handle, "nested_copy"), [1u32])
            if (!serialize && HasLLVMStoreCJStrength()) {
                @Expect(body.contains("store ptr addrspace(1) %typed.copy.leaf, ptr addrspace(1)"))
                @Expect(!body.contains("@llvm.cj.gcwrite.ref(") && !body.contains("llvm.memcpy"))
            } else {
                @Expect(instructions.filter({ line => line.contains("@llvm.cj.gcwrite.ref(") && line.contains("i32 1)") }).toArray().size, 1)
                @Expect(!body.contains("llvm.memcpy"))
            }
            let zero = text.split("@empty_copy(")[1].split("\n}")[0]
            @Expect(!zero.contains("typed.copy") && !zero.contains("call ") && !zero.contains("br "))
            if (serialize) {
                CheckCJIR(module, inspect: { reloaded =>
                    @Expect(ReferenceWriteStrengths(reloaded, "nested_copy"), [1u32])
                })
            } else {
                @Assert(RunLLVMPasses(handle, "cj-ir-verifier").ok)
            }
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func largeReferenceVArrayPreservesTypedWrites(): Unit {
        let b = CGFixture("reference_varray_copy")
        let objectDef = b.CreateClassDef("std.core", "Object")
        let objectTy = b.GetClassTy(objectDef, ArrayList<ArenaTypeRef>())
        objectDef.SetType(objectTy)
        b.pkg.typeArena.SetObjectDef(objectTy.row.defId)
        let varray = b.GetVArrayTy(b.GetRefTy(objectTy), 1024u64)
        let module = Module(b.pkg)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let ref = ArenaCGType.GetRefType(ctx)
            let record = module.GetArenaCGType(varray).GetLayoutType()
            let ptr = unsafe { LLVMPointerType(record, 0u32) }
            let names = ["native_copy", "owned_copy", "fresh_copy"]
            for (name in names) {
                let destType = if (name == "native_copy") { ptr } else { ref }
                let signature = ArenaCGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) },
                    ArrayList<LLVMTypeRef>([destType, ptr]))
                let fn = module.GetOrInsertFunction(name, signature)
                SetCangjieGC(fn)
                ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
                let dest = unsafe { LLVMGetParam(fn, 0u32) }
                let source = unsafe { LLVMGetParam(fn, 1u32) }
                if (name == "native_copy") {
                    ir.CopyNativeAggregate(record, source, dest)
                } else {
                    ir.CopyAggregateTyped(record, source, ir.GetPayloadFromObject(dest),
                        owner: dest, fresh: name == "fresh_copy")
                }
                ir.CreateRetVoid()
            }
            let text = VerifiedIR(module)
            for (name in names) {
                let body = text.split("@${name}(")[1].split("\n}")[0]
                let instructions = body.split("\n").filter({ line => line.startsWith("  ") }).toArray()
                @Assert(instructions.size < 24)
                @Expect(body.contains("phi i64") && body.contains(", 1024"))
                @Expect(!body.contains("llvm.memcpy"))
                @Expect(body.contains("icmp ne ptr addrspace(1)"), name == "fresh_copy")
                let writes = instructions.filter({ line => line.contains("@llvm.cj.gcwrite.") }).toArray()
                if (name == "native_copy") {
                    @Expect(writes.size, 0)
                    @Expect(body.contains("store ptr addrspace(1) %typed.copy.leaf, ptr %typed.copy.dst.element"))
                } else if (HasLLVMStoreCJStrength()) {
                    @Expect(writes.size, 0)
                    @Expect(ReferenceWriteStrengths(module.GetLLVMModule().getOrThrow(), name), [1u32])
                    @Expect(body.contains("store ptr addrspace(1) %typed.copy.leaf, ptr addrspace(1) %typed.copy.dst.element"))
                } else {
                    @Expect(writes.size, 1)
                    @Expect(writes[0].contains("i32 1)"))
                }
            }
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func nativeCopyUsesSizeOverload(): Unit {
        let b = CGFixture("opaque_copy")
        let module = Module(b.pkg)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let ty = GetOrCreateNamedStructType(ctx, "Payload")
            SetStructTypeBody(ty, ArrayList<LLVMTypeRef>([unsafe { LLVMInt64TypeInContext(ctx.raw) }]))
            let fn = module.GetOrInsertFunction("copy",
                ArenaCGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) }))
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            ir.CallCopyNoRefStruct(ty, ir.CreateEntryAlloca(ty), ir.CreateEntryAlloca(ty), ir.GetInt64(8))
            ir.CreateRetVoid()
            @Expect(VerifiedIR(module).contains("call void @llvm.cj.copy.no.ref.struct.i64("))
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func sysvStructCallsCarrySRetAndByValTypes(): Unit {
        let b = CGFixture("opaque_abi")
        let pkg = b.pkg
        let record = b.CreateStructDef("opaque_abi", "Record")
        var def = record.row
        def.isCStruct = true
        pkg.typeArena.SetDefinition(record.id, def)
        pkg.definitions.add(record.id)
        let ty = b.GetStructTy(record, ArrayList<ArenaTypeRef>())
        record.SetType(ty)
        let ptr = b.GetCPointerTy(b.GetInt64Ty())
        for (field in ["first", "second", "third"]) { record.AddField(field, ptr) }
        let sig = b.GetFuncTy(ArrayList<ArenaTypeRef>([ty, ptr]), ty, isCFunc: true)
        let direct = b.CreateFunction(sig, "external_record")
        direct.EnableAttr(Attribute.FOREIGN)
        let caller = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>([sig, ty, ptr]), b.GetVoidTy()), "caller")
        let indirect = caller.Param(sig, INVALID_LOCATION)
        let src = caller.Param(ty, INVALID_LOCATION)
        let addr = caller.Param(ptr, INVALID_LOCATION)
        let group = CGGroup(caller)
        let bb = group.Block()
        let args = [src, addr]
        bb.Apply(ty, direct, args: args)
        bb.Apply(ty, indirect, args: args)
        bb.Exit()
        let module = Module(pkg)
        try {
            EmitFunctionIR(module, caller)
            let layout = module.GetArenaCGType(ty).GetLLVMType()
            let decl = module.GetOrInsertCGFunction(direct).GetRawFunction()
            @Expect(GetTypeAttributeValueAtIndex(decl, 1u32, "sret").getOrThrow().toUIntNative(), layout.toUIntNative())
            @Expect(GetTypeAttributeValueAtIndex(decl, 2u32, "byval").getOrThrow().toUIntNative(), layout.toUIntNative())
            @Expect(HasAttributeAtIndex(decl, 3u32, "byval"), false)
            let recordName = LLVMConsumeMessage(unsafe { LLVMPrintTypeToString(layout) }).split(" = type")[0]
            let text = VerifiedIR(module)
            let calls = text.split("\n").filter({ line => line.contains("call void") && line.contains("sret(") }).toArray()
            @Expect(calls.size, 3)
            for (call in calls) {
                @Expect(call.contains("sret(" + recordName + ")"))
                @Expect(call.contains("byval(" + recordName + ")"))
            }
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    private func CallCount(text: String, symbol: String): Int64 {
        text.split("\n").filter({ line => line.contains("call ") && line.contains("@${symbol}(") }).toArray().size
    }

    private func ByteSwapIR(symbol: String, packageName: String, bits: Int64, runtime!: Bool = true): String {
        let b = CGFixture("byte_swap")
        let ty = match (bits) {
            case 16 => b.GetUInt16Ty()
            case 32 => b.GetUInt32Ty()
            case _ => b.GetUInt64Ty()
        }
        let sig = b.GetFuncTy(ArrayList<ArenaTypeRef>([ty]), ty, isCFunc: true)
        let swap = b.CreateFunction(sig, symbol, packageName: packageName)
        if (runtime) { swap.EnableAttr(Attribute.FOREIGN) }
        let caller = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>([ty]), b.GetVoidTy()), "caller")
        let value = caller.Param(ty, INVALID_LOCATION)
        let bb = CGGroup(caller).Block()
        bb.Apply(ty, swap, args: [value])
        bb.Exit()
        let module = Module(b.pkg)
        try {
            EmitFunctionIR(module, caller)
            return VerifiedIR(module)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func binaryByteSwapsUseTheLLVMIntrinsic(): Unit {
        for (bits in [16, 32, 64]) {
            let text = ByteSwapIR("CJ_Bswap${bits}", "std.binary", bits)
            @Expect(text.contains("call i${bits} @llvm.bswap.i${bits}(i${bits} "))
            @Expect(CallCount(text, "CJ_Bswap${bits}"), 0)
        }
    }

    @TestCase
    func unrelatedByteSwapSymbolsRemainCalls(): Unit {
        for ((symbol, packageName, bits, runtime) in [("CJ_Bswap32", "user", 32, true),
            ("CJ_Bswap32", "std.binary", 64, true), ("CJ_Bswap32", "std.binary", 32, false),
            ("CJ_Bswap8", "std.binary", 32, true)]) {
            let text = ByteSwapIR(symbol, packageName, bits, runtime: runtime)
            @Expect(text.contains("@llvm.bswap"), false)
            @Expect(CallCount(text, symbol), 1)
        }
    }

    private func MathBitType(b: ArenaCGDeclarations, code: String): (ArenaTypeRef, Int64) {
        match (code) {
            case "h" => (b.GetUInt8Ty(), 8)
            case "t" => (b.GetUInt16Ty(), 16)
            case "j" => (b.GetUInt32Ty(), 32)
            case "m" => (b.GetUInt64Ty(), 64)
            case "a" => (b.GetInt8Ty(), 8)
            case "s" => (b.GetInt16Ty(), 16)
            case "i" => (b.GetInt32Ty(), 32)
            case "q" => (b.GetIntNativeTy(), 64)
            case _ => (b.GetInt64Ty(), 64)
        }
    }

    private func MathBitUnaryIR(symbol: String, srcName: String, packageName: String, argCode: String,
        retCode: String, foreignAttr!: Bool = false, memberOwner!: Bool = false, tryCall!: Bool = false): String {
        let b = CGFixture("math_bit_unary")
        let (argTy, _) = MathBitType(b, argCode)
        let (retTy, _) = MathBitType(b, retCode)
        let sig = b.GetFuncTy(ArrayList<ArenaTypeRef>([argTy]), retTy)
        let callee = b.CreateFunction(sig, symbol, srcCodeIdentifier: srcName, packageName: packageName)
        if (foreignAttr) { callee.EnableAttr(Attribute.FOREIGN) }
        if (memberOwner) {
            let owner = b.CreateStructDef(packageName, "Spoof")
            owner.SetType(b.GetStructTy(owner, ArrayList<ArenaTypeRef>()))
            owner.AddMethod(callee)
        }
        let caller = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>([argTy]), retTy), "caller")
        let value = caller.Param(argTy, INVALID_LOCATION)
        let group = CGGroup(caller)
        let entry = group.Block()
        let retSlot = entry.Allocate(b.GetRefTy(retTy), retTy)
        retSlot.ReturnSlot()
        if (tryCall) {
            let normal = group.Block()
            let unwind = group.Block()
            unwind.LandingPad()
            let res = entry.TryApply(retTy, callee, [value], normal, unwind)
            normal.Store(res, retSlot)
            normal.Exit()
            unwind.Store(unwind.Constant(retTy, 0u64), retSlot)
            unwind.Exit()
        } else {
            let res = entry.Apply(retTy, callee, args: [value])
            entry.Store(res, retSlot)
            entry.Exit()
        }
        let module = Module(b.pkg)
        try {
            EmitFunctionIR(module, caller)
            return VerifiedIR(module)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    private func MathBitRotateIR(symbol: String, srcName: String, packageName: String, valCode: String,
        shiftCode!: String = "a"): String {
        let b = CGFixture("math_bit_rotate")
        let (valTy, _) = MathBitType(b, valCode)
        let (shiftTy, _) = MathBitType(b, shiftCode)
        let sig = b.GetFuncTy(ArrayList<ArenaTypeRef>([valTy, shiftTy]), valTy)
        let callee = b.CreateFunction(sig, symbol, srcCodeIdentifier: srcName, packageName: packageName)
        let caller = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>([valTy, shiftTy]), valTy), "caller")
        let value = caller.Param(valTy, INVALID_LOCATION)
        let amount = caller.Param(shiftTy, INVALID_LOCATION)
        let group = CGGroup(caller)
        let entry = group.Block()
        let retSlot = entry.Allocate(b.GetRefTy(valTy), valTy)
        retSlot.ReturnSlot()
        let res = entry.Apply(valTy, callee, args: [value, amount])
        entry.Store(res, retSlot)
        entry.Exit()
        let module = Module(b.pkg)
        try {
            EmitFunctionIR(module, caller)
            return VerifiedIR(module)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func mathBitCallsLowerToLLVMIntrinsics(): Unit {
        for (code in ["h", "t", "j", "m", "a", "s", "i", "l"]) {
            let (_, bits) = MathBitType(CGFixture("w"), code)
            let lzSym = "_CNbg12leadingZerosH" + code
            let lz = MathBitUnaryIR(lzSym, "leadingZeros", "std.math", code, "l")
            @Expect(lz.contains("call i${bits} @llvm.ctlz.i${bits}(i${bits} ") && lz.contains(", i1 false)"))
            @Expect(lz.contains("zext i${bits} "), bits < 64)
            @Expect(CallCount(lz, lzSym), 0)

            let tzSym = "_CNbg13trailingZerosH" + code
            let tz = MathBitUnaryIR(tzSym, "trailingZeros", "std.math", code, "l", tryCall: bits == 32)
            @Expect(tz.contains("call i${bits} @llvm.cttz.i${bits}(i${bits} ") && tz.contains(", i1 false)"))
            @Expect(tz.contains("zext i${bits} "), bits < 64)
            @Expect(CallCount(tz, tzSym), 0)
            if (bits == 32) { @Expect(tz.contains("invoke "), false) }

            let popSym = "_CNbg9countOnesH" + code
            let pop = MathBitUnaryIR(popSym, "countOnes", "std.math", code, "l")
            @Expect(pop.contains("call i${bits} @llvm.ctpop.i${bits}(i${bits} "))
            @Expect(pop.contains("zext i${bits} "), bits < 64)
            @Expect(CallCount(pop, popSym), 0)

            let pop8Sym = "_CNbg8countOneH" + code
            let pop8 = MathBitUnaryIR(pop8Sym, "countOne", "std.math", code, "a")
            @Expect(pop8.contains("call i${bits} @llvm.ctpop.i${bits}(i${bits} "))
            @Expect(pop8.contains("trunc i${bits} "), bits > 8)
            @Expect(CallCount(pop8, pop8Sym), 0)

            let rotSym = "_CNbg6rotateH" + code + "a"
            let rot = MathBitRotateIR(rotSym, "rotate", "std.math", code)
            @Expect(rot.contains("call i${bits} @llvm.fshl.i${bits}(i${bits} "))
            @Expect(rot.contains("sext i8 "), bits > 8)
            @Expect(CallCount(rot, rotSym), 0)
        }
        for (code in ["h", "t", "j", "m"]) {
            let (_, bits) = MathBitType(CGFixture("w"), code)
            let revSym = "_CNbg7reverseH" + code
            let rev = MathBitUnaryIR(revSym, "reverse", "std.math", code, code)
            @Expect(rev.contains("call i${bits} @llvm.bitreverse.i${bits}(i${bits} "))
            @Expect(CallCount(rev, revSym), 0)
        }
    }

    @TestCase
    func mismatchedOrSpoofedMathBitSymbolsRemainCalls(): Unit {
        // Wrong package, wrong return type, signed reverse, foreign/member decls, and mismatched mangled codes stay calls.
        let spoofedPkg = MathBitUnaryIR("_CNbg12leadingZerosHm", "leadingZeros", "user", "m", "l")
        @Expect(spoofedPkg.contains("@llvm.ctlz"), false)
        @Expect(CallCount(spoofedPkg, "_CNbg12leadingZerosHm"), 1)

        let numericSubpkg = MathBitUnaryIR("_CNbg13trailingZerosHm", "trailingZeros", "std.math.numeric", "m", "l")
        @Expect(numericSubpkg.contains("@llvm.cttz"), false)
        @Expect(CallCount(numericSubpkg, "_CNbg13trailingZerosHm"), 1)

        let wrongRet = MathBitUnaryIR("_CNbg9countOnesHm", "countOnes", "std.math", "m", "i")
        @Expect(wrongRet.contains("@llvm.ctpop"), false)
        @Expect(CallCount(wrongRet, "_CNbg9countOnesHm"), 1)

        let wrongMangleArg = MathBitUnaryIR("_CNbg12leadingZerosHm", "leadingZeros", "std.math", "j", "l")
        @Expect(wrongMangleArg.contains("@llvm.ctlz"), false)
        @Expect(CallCount(wrongMangleArg, "_CNbg12leadingZerosHm"), 1)

        let wrongSrcName = MathBitUnaryIR("_CNbg12leadingZerosHm", "otherHelper", "std.math", "m", "l")
        @Expect(wrongSrcName.contains("@llvm.ctlz"), false)
        @Expect(CallCount(wrongSrcName, "_CNbg12leadingZerosHm"), 1)

        let signedReverse = MathBitUnaryIR("_CNbg7reverseHl", "reverse", "std.math", "l", "l")
        @Expect(signedReverse.contains("@llvm.bitreverse"), false)
        @Expect(CallCount(signedReverse, "_CNbg7reverseHl"), 1)

        let foreignDecl = MathBitUnaryIR("_CNbg9countOnesHm", "countOnes", "std.math", "m", "l", foreignAttr: true)
        @Expect(foreignDecl.contains("@llvm.ctpop"), false)
        @Expect(CallCount(foreignDecl, "_CNbg9countOnesHm"), 1)

        let memberDecl = MathBitUnaryIR("_CNbg9countOnesHm", "countOnes", "std.math", "m", "l", memberOwner: true)
        @Expect(memberDecl.contains("@llvm.ctpop"), false)
        @Expect(CallCount(memberDecl, "_CNbg9countOnesHm"), 1)

        let nativeWidth = MathBitUnaryIR("_CNbg12leadingZerosHq", "leadingZeros", "std.math", "q", "l")
        @Expect(nativeWidth.contains("@llvm.ctlz"), false)
        @Expect(CallCount(nativeWidth, "_CNbg12leadingZerosHq"), 1)

        let wrongRotateShift = MathBitRotateIR("_CNbg6rotateHma", "rotate", "std.math", "m", shiftCode: "i")
        @Expect(wrongRotateShift.contains("@llvm.fshl"), false)
        @Expect(CallCount(wrongRotateShift, "_CNbg6rotateHma"), 1)
    }

    @TestCase
    func constantVArrayAndCPointerWriteUseArrayStorage(): Unit {
        let b = CGFixture("opaque_varray")
        let pkg = b.pkg
        let int = b.GetInt64Ty()
        let array = b.GetVArrayTy(int, 2u64)
        let ptr = b.GetCPointerTy(array)
        let fn = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>([ptr, int]), b.GetVoidTy()), "write_array")
        let dest = fn.Param(ptr, INVALID_LOCATION)
        let index = fn.Param(int, INVALID_LOCATION)
        let group = CGGroup(fn)
        let bb = group.Block()
        let item = bb.Constant(int, 17u64)
        let literal = bb.ArrayValue(array, [item, item])
        bb.Intrinsic(b.GetUnitTy(), IntrinsicKind.CPOINTER_WRITE,
            inst: [array], args: [dest, index, literal])
        bb.Exit()
        let module = Module(pkg)
        try {
            EmitFunctionIR(module, fn)
            let text = VerifiedIR(module)
            @Expect(text.contains("[2 x i64] [i64 17, i64 17]"))
            @Expect(text.contains("getelementptr inbounds [2 x i64], ptr"))
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func packedGlobalAndAllocaPreserveFieldAlignment(): Unit {
        let b = CGFixture("opaque_alignment")
        let pkg = b.pkg
        let module = Module(pkg)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let ty = GetOrCreateNamedStructType(ctx, "Packed")
            let i64 = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            SetStructTypeBody(ty, ArrayList<LLVMTypeRef>([unsafe { LLVMInt8TypeInContext(ctx.raw) }, i64]), packed: true)
            let global = module.GetOrCreateGlobalVariable(unsafe { LLVMConstNull(ty) }, "packed", true)
            let scalar = module.GetOrCreateGlobalVariable(ir.GetInt64(23), "aligned", true)
            unsafe { LLVMSetAlignment(scalar, 0u32) }
            @Expect(ir.GetAddressAlignment(scalar), 8u32)
            let fn = module.GetOrInsertFunction("copy_field", unsafe {
                LLVMFunctionType(LLVMVoidTypeInContext(ctx.raw), CPointer<LLVMTypeRef>(), 0u32, 0)
            })
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let slot = ir.CreateEntryAlloca(ty)
            unsafe { LLVMSetAlignment(slot, 8u32) }
            @Expect(ir.GetAddressAlignment(slot), 8u32)
            let input = ir.CreateStructGEP(ty, global, 1u32)
            let output = ir.CreateStructGEP(ty, slot, 1u32)
            let load = ir.CreateLoad(i64, input)
            let store = ir.CreateStore(load, output)
            ir.CreateRetVoid()
            @Expect(unsafe { LLVMGetAlignment(load) }, 1u32)
            @Expect(unsafe { LLVMGetAlignment(store) }, 1u32)
            @Expect(VerifiedIR(module).contains("store i64"))
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func smallScalarSubaggregateAndConstGlobalCopyDecomposesToLeafLoadsAndStores(): Unit {
        let b = CGFixture("scalar_subagg_copy")
        let pkg = b.pkg
        let module = Module(pkg)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let i1 = unsafe { LLVMInt1TypeInContext(ctx.raw) }
            let i64 = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            let inner = GetOrCreateNamedStructType(ctx, "InnerPair")
            SetStructTypeBody(inner, ArrayList<LLVMTypeRef>([i64, i64]))
            let outer = GetOrCreateNamedStructType(ctx, "OuterPair")
            SetStructTypeBody(outer, ArrayList<LLVMTypeRef>([inner, inner]))
            let innerOpt = GetOrCreateNamedStructType(ctx, "InnerOpt")
            SetStructTypeBody(innerOpt, ArrayList<LLVMTypeRef>([i1, i64]))
            let outerOpt = GetOrCreateNamedStructType(ctx, "OuterOpt")
            SetStructTypeBody(outerOpt, ArrayList<LLVMTypeRef>([i1, innerOpt]))

            let constInner = module.GetOrCreateGlobalVariable(unsafe { LLVMConstNull(inner) }, "const_inner", true)
            let ptrTy = unsafe { LLVMPointerType(outer, 0u32) }
            let fn = module.GetOrInsertFunction("copy_subaggs",
                ArenaCGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) },
                    ArrayList<LLVMTypeRef>([ptrTy])))
            SetCangjieGC(fn)
            SetCJParamLayout(fn, 0u32, outer)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))

            let param = unsafe { LLVMGetParam(fn, 0u32) }
            let outerSlot = ir.CreateEntryAlloca(outer, name: "outer.slot")
            let innerSlot = ir.CreateEntryAlloca(inner, name: "inner.slot")
            let outerOptSlot = ir.CreateEntryAlloca(outerOpt, name: "outer.opt")
            let innerOptSlot = ir.CreateEntryAlloca(innerOpt, name: "inner.opt")

            let innerSize = unsafe { LLVMConstInt(i64, module.GetTypeSize(inner), 0) }
            let optSize = unsafe { LLVMConstInt(i64, module.GetTypeSize(innerOpt), 0) }
            // 1. Constant global -> sub-aggregate GEP of outer alloca
            let dst0 = ir.CreateStructGEP(outer, outerSlot, 0u32)
            ir.CopyNoRefOrMemCpy(inner, dst0, constInner, innerSize)
            // 2. Proven !cj.param.layouts parameter sub-aggregate -> local inner alloca
            let src1 = ir.CreateStructGEP(outer, param, 1u32)
            ir.CopyNoRefOrMemCpy(inner, innerSlot, src1, innerSize)
            // 3. Nested Option payload sub-aggregate -> local Option alloca
            let optField = ir.CreateStructGEP(outerOpt, outerOptSlot, 1u32)
            ir.CopyNoRefOrMemCpy(innerOpt, innerOptSlot, optField, optSize)
            ir.CreateRetVoid()

            let body = VerifiedIR(module).split("@copy_subaggs(")[1].split("\n}")[0]
            @Expect(!body.contains("@llvm.cj.copy.no.ref.struct"))
            @Expect(!body.contains("@llvm.memcpy") && !body.contains("@llvm.memmove"))
            let loads = body.split("\n").filter({ line => line.contains("= load ") }).toArray()
            let stores = body.split("\n").filter({ line => line.contains("store ") }).toArray()
            @Expect(loads.size, 6)
            @Expect(stores.size, 6)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func wholeAllocaByteArrayAndWideStructCopiesKeepNoRefHelper(): Unit {
        let b = CGFixture("scalar_subagg_guards")
        let pkg = b.pkg
        let module = Module(pkg)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let i8 = unsafe { LLVMInt8TypeInContext(ctx.raw) }
            let i64 = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            let pair = GetOrCreateNamedStructType(ctx, "WholePair")
            SetStructTypeBody(pair, ArrayList<LLVMTypeRef>([i64, i64]))
            let byteStruct = GetOrCreateNamedStructType(ctx, "ByteUnion")
            SetStructTypeBody(byteStruct, ArrayList<LLVMTypeRef>([i8, unsafe { LLVMArrayType(i8, 16u32) }]))
            let wide = GetOrCreateNamedStructType(ctx, "WideStruct")
            SetStructTypeBody(wide, ArrayList<LLVMTypeRef>([i64, i64, i64, i64, i64, i64, i64, i64, i64]))

            let fn = module.GetOrInsertFunction("keep_helpers",
                ArenaCGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) }))
            SetCangjieGC(fn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))

            // 1. Whole-object entry alloca -> entry alloca (already early-lowered before SROA)
            let p1 = ir.CreateEntryAlloca(pair)
            let p2 = ir.CreateEntryAlloca(pair)
            ir.CopyNoRefOrMemCpy(pair, p1, p2, unsafe { LLVMConstInt(i64, module.GetTypeSize(pair), 0) })
            // 2. Struct containing byte array (multi-variant enum / VArray)
            let bOuter = GetOrCreateNamedStructType(ctx, "ByteUnionWrap")
            SetStructTypeBody(bOuter, ArrayList<LLVMTypeRef>([byteStruct, i64]))
            let bo = ir.CreateEntryAlloca(bOuter)
            let bs = ir.CreateEntryAlloca(byteStruct)
            ir.CopyNoRefOrMemCpy(byteStruct, bs, ir.CreateStructGEP(bOuter, bo, 0u32),
                unsafe { LLVMConstInt(i64, module.GetTypeSize(byteStruct), 0) })
            // 3. Struct wider than 64 bytes / > 8 scalar leaves
            let wOuter = GetOrCreateNamedStructType(ctx, "WideWrap")
            SetStructTypeBody(wOuter, ArrayList<LLVMTypeRef>([wide, i64]))
            let wo = ir.CreateEntryAlloca(wOuter)
            let ws = ir.CreateEntryAlloca(wide)
            ir.CopyNoRefOrMemCpy(wide, ws, ir.CreateStructGEP(wOuter, wo, 0u32),
                unsafe { LLVMConstInt(i64, module.GetTypeSize(wide), 0) })
            ir.CreateRetVoid()

            let body = VerifiedIR(module).split("@keep_helpers(")[1].split("\n}")[0]
            let copies = body.split("\n").filter({ line => line.contains("@llvm.cj.copy.no.ref.struct") }).toArray()
            @Expect(copies.size, 3)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }
}
