package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{Attribute, CHIRMode, ChirArenaPackage, FuncKind, INVALID_LOCATION, ModalInfo}
import cjcj::option.{ArchType, GlobalOptions, OSType, TripleInfo}
import std.collection.*
import std.env.getVariable
import std.fs.{Directory, removeIfExists}
import std.process.executeWithOutput
import std.unittest.*
import std.unittest.testmacro.*

func OpaquePointerModule(pkg: ChirArenaPackage, debug!: Bool = false,
    arch!: ArchType = ArchType.X86_64): CGModule {
    let options = GlobalOptions()
    options.enableCompileDebug = debug
    options.target = TripleInfo()
    options.target.arch = arch
    options.target.os = if (arch == ArchType.WASM32) { OSType.WASI } else { OSType.LINUX }
    let context = TestCodeGenContext(FrozenPackage(pkg), options, false, DiagnosticEngine())
    return CGModule(SubCHIRPackage(1), context)
}

func VerifiedPointerIR(module: CGModule): String {
    module.FinalizeDebugInfo()
    let handle = module.GetLLVMModule().getOrThrow()
    let verified = VerifyModule(handle)
    if (!verified.ok) { throw IllegalStateException(verified.message) }
    return handle.PrintToString()
}

@Test
class OpaquePointerCodeGenTest {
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
        let module = OpaquePointerModule(b.pkg, debug: true)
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
            let body = VerifiedPointerIR(module)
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
        let module = OpaquePointerModule(b.pkg, debug: true)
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
            let body = VerifiedPointerIR(module)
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
        let module = OpaquePointerModule(b.pkg)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let signature = ArenaCGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) },
                ArrayList<LLVMTypeRef>([ArenaCGType.GetRefType(ctx)]))
            let fn = module.GetOrInsertFunction("read_header", signature)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let ti = ir.GetTypeInfoFromObject(unsafe { LLVMGetParam(fn, 0u32) })
            ir.CreateRetVoid()
            @Assert(VerifiedPointerIR(module).contains("load ptr, ptr addrspace(1)"))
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

        let module = OpaquePointerModule(pkg)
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
            @Assert(VerifiedPointerIR(module).contains("@llvm.cj.malloc.local.object("))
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
            let module = OpaquePointerModule(pkg, debug: true, arch: arch)
            try {
                module.GetDIBuilder().getOrThrow().CreateGlobalVar(array)
                let lines = VerifiedPointerIR(module).split("\n")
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
        let module = OpaquePointerModule(b.pkg, arch: ArchType.WASM32)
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
            let text = VerifiedPointerIR(module)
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
        let module = OpaquePointerModule(b.pkg, arch: ArchType.WASM32)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let unit = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            let fn = module.GetOrInsertFunction("varray", ArenaCGType.GetCodeGenFunctionType(ctx, unit))
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            ir.CreateNullValue(huge)
            let refs = unsafe { LLVMArrayType(ArenaCGType.GetRefType(ctx), 9u32) }
            ir.CopyAggregateTyped(refs, ir.CreateEntryAlloca(refs), ir.CreateEntryAlloca(refs))
            ir.CreateRetVoid()
            let text = VerifiedPointerIR(module)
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
        let module = OpaquePointerModule(b.pkg, arch: ArchType.WASM32)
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
        let module = OpaquePointerModule(b.pkg, debug: true, arch: ArchType.WASM32)
        try {
            for (gv in globals) { module.GetDIBuilder().getOrThrow().CreateGlobalVar(gv) }
            let text = VerifiedPointerIR(module)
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
    func castFunctionCallRoundTripsBitcode(): Unit {
        let b = CGFixture("opaque_call")
        let module = OpaquePointerModule(b.pkg)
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
        let module = OpaquePointerModule(pkg)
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
            let text = VerifiedPointerIR(module)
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
        let module = OpaquePointerModule(b.pkg)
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
        let module = OpaquePointerModule(b.pkg)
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
            let text = VerifiedPointerIR(module)
            for (suffix in ["p0", "p1"]) {
                @Expect(text.contains("call i1 @llvm.cj.is.tupletype.of." + suffix + "("))
            }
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
        let module = OpaquePointerModule(pkg)
        try {
            EmitFunctionIR(module, caller)
            let layout = module.GetArenaCGType(ty).GetLLVMType()
            let decl = module.GetOrInsertCGFunction(direct).GetRawFunction()
            @Expect(GetTypeAttributeValueAtIndex(decl, 1u32, "sret").getOrThrow().toUIntNative(), layout.toUIntNative())
            @Expect(GetTypeAttributeValueAtIndex(decl, 2u32, "byval").getOrThrow().toUIntNative(), layout.toUIntNative())
            @Expect(HasAttributeAtIndex(decl, 3u32, "byval"), false)
            let recordName = LLVMConsumeMessage(unsafe { LLVMPrintTypeToString(layout) }).split(" = type")[0]
            let text = VerifiedPointerIR(module)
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
        let module = OpaquePointerModule(b.pkg)
        try {
            EmitFunctionIR(module, caller)
            return VerifiedPointerIR(module)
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
        let module = OpaquePointerModule(b.pkg)
        try {
            EmitFunctionIR(module, caller)
            return VerifiedPointerIR(module)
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
        let module = OpaquePointerModule(b.pkg)
        try {
            EmitFunctionIR(module, caller)
            return VerifiedPointerIR(module)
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
}
