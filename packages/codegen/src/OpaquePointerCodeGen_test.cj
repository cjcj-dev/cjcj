package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.*
import cjcj::option.{ArchType, GlobalOptions, OSType, TripleInfo}
import std.collection.*
import std.env.getVariable
import std.fs.{Directory, removeIfExists}
import std.process.executeWithOutput
import std.unittest.*
import std.unittest.testmacro.*

@Test
class OpaquePointerCodeGenTest {
    private func Module(b: CHIRBuilder, pkg: Package, debug!: Bool = false,
        arch!: ArchType = ArchType.X86_64): CGModule {
        let options = GlobalOptions()
        options.enableCompileDebug = debug
        options.target = TripleInfo()
        options.target.arch = arch
        options.target.os = if (arch == ArchType.WASM32) { OSType.WASI } else { OSType.LINUX }
        let context = TestCodeGenContext(CHIRData(b.context, pkg), options, false, DiagnosticEngine())
        return CGModule(SubCHIRPackage(1), context)
    }

    private func VerifiedIR(module: CGModule): String {
        module.FinalizeDebugInfo()
        let handle = module.GetLLVMModule().getOrThrow()
        let verified = VerifyModule(handle)
        if (!verified.ok) { throw IllegalStateException(verified.message) }
        return handle.PrintToString()
    }

    private func CheckCJIR(module: CGModule): Unit {
        let dir = Directory.createTemp(".").toString()
        try {
            let path = dir + "/copies.bc"
            @Assert(LLVMWriteBitcodeToFileChecked(module.GetLLVMModule().getOrThrow(), path).ok)
            let opt = getVariable("CANGJIE_HOME").getOrThrow() + "/third_party/llvm/bin/opt"
            let (rc, _, err) = executeWithOutput(opt, [path, "-passes=cj-ir-verifier", "-disable-output"])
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
        let b = CHIRBuilder(CHIRContext())
        let module = Module(b, b.CreatePackage("gep_bounds"), debug: true)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let ptr = CGType.GetRefType(ctx)
            let unit = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            let word = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            let fn = module.GetOrInsertFunction("offsets",
                CGType.GetCodeGenFunctionType(ctx, unit, ArrayList<LLVMTypeRef>([ptr, word])))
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
    func objectTypeInfoLoadIsInvariant(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let module = Module(b, b.CreatePackage("object_type_info"))
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let signature = CGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) },
                ArrayList<LLVMTypeRef>([CGType.GetRefType(ctx)]))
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
        let b = CHIRBuilder(CHIRContext())
        let c = b.context
        let pkg = b.CreatePackage("local_finalizer")
        let object = b.CreateClassDef("std.core", "Object", "Object")
        let objectTy = c.GetClassTy(object, ArrayList<Type>())
        object.SetType(objectTy)
        c.SetObjectTy(Some(objectTy))
        let resource = b.CreateClassDef(pkg.GetName(), "Resource")
        let resourceTy = c.GetClassTy(resource, ArrayList<Type>())
        resource.SetType(resourceTy)
        resource.SetSuperClassTy(objectTy)
        pkg.AddClass(resource)
        let receiver = c.GetRefTy(resourceTy)
        let finalizer = b.CreateFunction(c.GetFuncTy(ArrayList<Type>([receiver]), c.GetUnitTy()), "finalizeResource")
        finalizer.SetFuncKind(FuncKind.FINALIZER)
        finalizer.SetOuterDeclaredOrExtendedDef(resource)
        resource.AddMethod(finalizer)
        b.CreateParameter(receiver, INVALID_LOCATION, finalizer)
        let module = Module(b, pkg)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let signature = CGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) },
                ArrayList<LLVMTypeRef>())
            let fn = module.GetOrInsertFunction("allocate_local", signature)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let modal = ModalInfo(CHIRMode.MUST)
            let plain = ir.CallClassIntrinsicAlloc(c.GetClassTy(object, ArrayList<Type>(), modal: modal))
            let alloc = ir.CallClassIntrinsicAlloc(c.GetClassTy(resource, ArrayList<Type>(), modal: modal))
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
            let b = CHIRBuilder(CHIRContext())
            let c = b.context
            let pkg = b.CreatePackage("array_debug_layout")
            let array = b.CreateGlobalVar(c.GetRefTy(c.GetRawArrayTy(c.GetInt64Ty())), "values",
                srcCodeIdentifier: "values", packageName: pkg.GetName())
            array.SetDebugLocation(DebugLocation("/fixture/array_layout.cj", 1u32, Position(1u32, 1u32),
                Position(1u32, 6u32)))
            let module = Module(b, pkg, debug: true, arch: arch)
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
    func primitiveArrayCopyKeepsLayoutAndManagedArrayCopyKeepsBarrier(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let c = b.context
        let pkg = b.CreatePackage("array_copy_gep")
        let object = b.CreateClassDef("std.core", "Object")
        let objectTy = c.GetClassTy(object, ArrayList<Type>())
        object.SetType(objectTy)
        c.SetObjectTy(Some(objectTy))
        let module = Module(b, pkg)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let ref = CGType.GetRefType(ctx)
            let word = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            let unit = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            let signature = CGType.GetCodeGenFunctionType(ctx, unit, ArrayList<LLVMTypeRef>([ref, ref, word, word]))
            let elements: Array<(String, Type)> = [("primitive_copy", c.GetInt64Ty()),
                ("managed_copy", c.GetRefTy(objectTy))]
            for ((name, elem) in elements) {
                let fn = module.GetOrInsertFunction(name, signature)
                SetCangjieGC(fn)
                ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
                let src = unsafe { LLVMGetParam(fn, 0u32) }
                let dst = unsafe { LLVMGetParam(fn, 1u32) }
                let start = unsafe { LLVMGetParam(fn, 2u32) }
                let count = unsafe { LLVMGetParam(fn, 3u32) }
                ir.CallArrayIntrinsicCopyTo(c.GetRawArrayTy(elem), src, dst, start, ir.GetInt64(3), count)
                ir.CreateRetVoid()
            }
            let text = VerifiedIR(module)
            let primitive = text.split("@primitive_copy(")[1].split("\n}")[0]
            let managed = text.split("@managed_copy(")[1].split("\n}")[0]
            for (side in ["src", "dst"]) {
                @Expect(primitive.contains("%" + side + ".arr.data = getelementptr inbounds %ArrayLayout."))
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
    func referenceArrayCastAndStaticStoreUseAggregateBarriers(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let c = b.context
        let pkg = b.CreatePackage("reference_aggregate_copy")
        let def = b.CreateStructDef("std.core", "Array")
        def.SetSrcCodeIdentifier("Array")
        let t = c.GetGenericTy("T")
        def.AddGenericTypeParam(t)
        def.SetType(c.GetStructTy(def, ArrayList<Type>([t])))
        def.AddInstanceVar(MemberVarInfo("data", c.GetRefTy(c.GetRawArrayTy(t))))
        pkg.AddStruct(def)
        let sourceTy = c.GetRefTy(c.GetStructTy(def, ArrayList<Type>([c.GetInt64Ty()])))
        let targetRecord = c.GetStructTy(def, ArrayList<Type>([c.GetUInt64Ty()]))
        let targetTy = c.GetRefTy(targetRecord)
        let module = Module(b, pkg)
        try (ir = IRBuilder2(module), globalName = unsafe { LibC.mallocCString("static_array") }.asResource()) {
            let ctx = module.GetLLVMContext()
            let ref = CGType.GetRefType(ctx)
            let targetCGType = CGType.GetOrCreate(module, targetTy)
            let native = targetCGType.GetLLVMType()
            let unit = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            let fn = module.GetOrInsertFunction("copy_reference_aggregate",
                CGType.GetCodeGenFunctionType(ctx, unit, ArrayList<LLVMTypeRef>([ref, native])))
            SetCangjieGC(fn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let owner = unsafe { LLVMGetParam(fn, 0u32) }
            let nativeBase = unsafe { LLVMGetParam(fn, 1u32) }
            let payload = ir.GetPayloadFromObject(owner)
            let stack = CastValueToType(ir, payload, sourceTy, targetTy, native)
            let layout = CGType.GetOrCreate(module, targetRecord).GetLLVMType()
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
        let b = CHIRBuilder(CHIRContext())
        let c = b.context
        let pkg = b.CreatePackage("static_aggregate_source")
        let record = b.CreateStructDef(pkg.GetName(), "RefRecord")
        let recordTy = c.GetStructTy(record, ArrayList<Type>())
        record.SetType(recordTy)
        record.AddInstanceVar(MemberVarInfo("data", c.GetRefTy(c.GetRawArrayTy(c.GetInt64Ty()))))
        pkg.AddStruct(record)
        let module = Module(b, pkg, debug: true)
        try (ir = IRBuilder2(module),
            sourceName = unsafe { LibC.mallocCString("mutable_record") }.asResource(),
            wrapperName = unsafe { LibC.mallocCString("mutable_wrapper") }.asResource(),
            constantName = unsafe { LibC.mallocCString("constant_record") }.asResource(),
            destName = unsafe { LibC.mallocCString("dest_record") }.asResource()) {
            let ctx = module.GetLLVMContext()
            let handle = module.GetLLVMModule().getOrThrow()
            let layout = CGType.GetOrCreate(module, recordTy).GetLLVMType()
            let refCGType = CGType.GetOrCreate(module, c.GetRefTy(recordTy))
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
            let signature = CGType.GetCodeGenFunctionType(ctx, unit, ArrayList<LLVMTypeRef>([CGType.GetRefType(ctx)]))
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
        let b = CHIRBuilder(CHIRContext())
        let c = b.context
        let pkg = b.CreatePackage("typed_aggregate_source")
        let record = b.CreateStructDef(pkg.GetName(), "RefRecord")
        let recordTy = c.GetStructTy(record, ArrayList<Type>())
        record.SetType(recordTy)
        record.AddInstanceVar(MemberVarInfo("data", c.GetRefTy(c.GetRawArrayTy(c.GetInt64Ty()))))
        pkg.AddStruct(record)
        let module = Module(b, pkg)
        try (ir = IRBuilder2(module),
            sourceName = unsafe { LibC.mallocCString("mutable_source") }.asResource(),
            destName = unsafe { LibC.mallocCString("mutable_dest") }.asResource()) {
            let ctx = module.GetLLVMContext()
            let handle = module.GetLLVMModule().getOrThrow()
            let layout = CGType.GetOrCreate(module, recordTy).GetLLVMType()
            let refCGType = CGType.GetOrCreate(module, c.GetRefTy(recordTy))
            let source = unsafe { LLVMAddGlobal(handle.raw, layout, sourceName.value) }
            let dest = unsafe { LLVMAddGlobal(handle.raw, layout, destName.value) }
            unsafe {
                LLVMSetInitializer(source, LLVMConstNull(layout))
                LLVMSetInitializer(dest, LLVMConstNull(layout))
            }
            let signature = CGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) },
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
        let b = CHIRBuilder(CHIRContext())
        let c = b.context
        let pkg = b.CreatePackage("managed_local_aggregate_dest")
        let record = b.CreateStructDef(pkg.GetName(), "RefRecord")
        let recordTy = c.GetStructTy(record, ArrayList<Type>())
        record.SetType(recordTy)
        record.AddInstanceVar(MemberVarInfo("data", c.GetRefTy(c.GetRawArrayTy(c.GetInt64Ty()))))
        pkg.AddStruct(record)
        let module = Module(b, pkg)
        try (ir = IRBuilder2(module), name = unsafe { LibC.mallocCString("mutable_source") }.asResource()) {
            let ctx = module.GetLLVMContext()
            let ref = CGType.GetRefType(ctx)
            let layout = CGType.GetOrCreate(module, recordTy).GetLLVMType()
            let recordPtr = CGType.GetOrCreate(module, c.GetRefTy(recordTy))
            let signature = CGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) },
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
        let b = CHIRBuilder(CHIRContext())
        let module = Module(b, b.CreatePackage("heap_ref_array_source"))
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let ref = CGType.GetRefType(ctx)
            let layout = unsafe { LLVMArrayType(ref, 2u32) }
            let signature = CGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) },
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
        let b = CHIRBuilder(CHIRContext())
        let c = b.context
        let pkg = b.CreatePackage("raw_array_static_source")
        let record = b.CreateStructDef(pkg.GetName(), "RefRecord")
        let recordTy = c.GetStructTy(record, ArrayList<Type>())
        record.SetType(recordTy)
        record.AddInstanceVar(MemberVarInfo("data", c.GetRefTy(c.GetRawArrayTy(c.GetInt64Ty()))))
        pkg.AddStruct(record)
        let source = b.CreateGlobalVar(c.GetRefTy(recordTy), "mutable_source", packageName: pkg.GetName())
        let arrayTy = c.GetRefTy(c.GetRawArrayTy(recordTy))
        let fn = b.CreateFunction(c.GetFuncTy(ArrayList<Type>([arrayTy]), c.GetVoidTy()), "init_elements")
        let array = b.CreateParameter(arrayTy, INVALID_LOCATION, fn)
        let group = b.CreateBlockGroup(fn)
        fn.InitBody(group)
        let bb = b.CreateBlock(group)
        group.SetEntryBlock(bb)
        bb.AppendNonTerminatorExpression(b.CreateRawArrayLiteralInit(c.GetUnitTy(), array, ArrayList<Value>([source]), bb))
        bb.AppendTerminator(b.CreateExit(None, bb))
        let module = Module(b, pkg)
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
        let b = CHIRBuilder(CHIRContext())
        let module = Module(b, b.CreatePackage("heap_aggregate_source"))
        try (ir = IRBuilder2(module), name = unsafe { LibC.mallocCString("mutable_source") }.asResource()) {
            let ctx = module.GetLLVMContext()
            let ref = CGType.GetRefType(ctx)
            let layout = ir.CreateAnonymousStructType(ArrayList<LLVMTypeRef>([ref]))
            let handle = module.GetLLVMModule().getOrThrow()
            let global = unsafe { LLVMAddGlobal(handle.raw, layout, name.value) }
            unsafe { LLVMSetInitializer(global, LLVMConstNull(layout)) }
            let signature = CGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) },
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
        let b = CHIRBuilder(CHIRContext())
        let module = Module(b, b.CreatePackage("struct_zero"))
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let unit = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            let layout = GetOrCreateNamedStructType(ctx, "Zeroed")
            SetStructTypeBody(layout, ArrayList<LLVMTypeRef>([unsafe { LLVMInt64TypeInContext(ctx.raw) }]))
            let fn = module.GetOrInsertFunction("zero_struct", CGType.GetCodeGenFunctionType(ctx, unit))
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
        let b = CHIRBuilder(CHIRContext())
        let module = Module(b, b.CreatePackage("opaque_call"))
        let dir = Directory.createTemp(".").toString()
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let unit = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            let word = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            let declTy = CGType.GetCodeGenFunctionType(ctx, unit, ArrayList<LLVMTypeRef>([word, word]))
            let callTy = CGType.GetCodeGenFunctionType(ctx, unit, ArrayList<LLVMTypeRef>([word]))
            let target = module.GetOrInsertFunction("target", declTy)
            let fn = module.GetOrInsertFunction("caller", CGType.GetCodeGenFunctionType(ctx, unit))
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
        let b = CHIRBuilder(CHIRContext())
        let c = b.context
        let pkg = b.CreatePackage("opaque_managed")
        let object = b.CreateClassDef(pkg.GetName(), "Object")
        let objectTy = c.GetClassTy(object, ArrayList<Type>())
        object.SetType(objectTy)
        pkg.AddClass(object)
        let module = Module(b, pkg)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let signature = c.GetFuncTy(ArrayList<Type>(), c.GetRefTy(objectTy))
            let callTy = (CGType.GetOrCreate(module, signature) as CGFunctionType).getOrThrow()
            let raw = callTy.GetLLVMFunctionType()
            let declTy = CGType.GetCodeGenFunctionType(ctx, unsafe { LLVMGetReturnType(raw) },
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
            let text = VerifiedIR(module)
            @Expect(text.contains("call ptr addrspace(1) @direct()"))
            @Expect(text.contains('call "cj.repr.ret"="plain_safe" ptr addrspace(1) @specialized()'))
            @Expect(text.contains("@llvm.ptr.annotation.p1("))
            @Expect(text.contains("{ readnone willreturn }"))
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func nativeArrayViewArgumentHasDereferenceableStorage(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let module = Module(b, b.CreatePackage("array_arguments"))
        try {
            let ctx = module.GetLLVMContext()
            let ref = CGType.GetRefType(ctx)
            let word = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            let unit = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            let view = GetOrCreateNamedStructType(ctx, "record.std.core:Array<T>")
            SetStructTypeBody(view, ArrayList<LLVMTypeRef>([ref, word, word]))
            let native = unsafe { LLVMPointerType(view, 0u32) }
            let managed = unsafe { LLVMPointerType(view, 1u32) }
            let fn = module.GetOrInsertFunction("view_arguments",
                CGType.GetCodeGenFunctionType(ctx, unit, ArrayList<LLVMTypeRef>([native, managed])))
            AddAggregateParamAttribute(fn, 0u32, view, size: 24)
            AddAggregateParamAttribute(fn, 0u32, view, size: 8)
            AddAggregateParamAttribute(fn, 1u32, view, size: 24)
            let attr = GetAttributeAtIndex(fn, 1u32, "dereferenceable")
            @Assert(!attr.isNull())
            @Expect(unsafe { LLVMGetEnumAttributeValue(attr) }, 24u64)
            @Expect(!HasAttributeAtIndex(fn, 2u32, "dereferenceable"))
            @Assert(module.Verify())
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func tupleTypeIntrinsicUsesPointerAddressSpace(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let module = Module(b, b.CreatePackage("opaque_tuple"))
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let unit = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            let byte = unsafe { LLVMInt8TypeInContext(ctx.raw) }
            let ti = unsafe { LLVMConstNull(LLVMPointerType(byte, 0)) }
            let fn = module.GetOrInsertFunction("check", CGType.GetCodeGenFunctionType(ctx, unit))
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
        let b = CHIRBuilder(CHIRContext())
        let c = b.context
        let pkg = b.CreatePackage("opaque_barriers")
        let array = b.CreateStructDef(pkg.GetName(), "Array")
        let t = c.GetGenericTy("T")
        array.AddGenericTypeParam(t)
        array.SetType(c.GetStructTy(array, ArrayList<Type>([t])))
        array.AddInstanceVar(MemberVarInfo("data", c.GetRefTy(c.GetRawArrayTy(t))))
        pkg.AddStruct(array)
        let bytes = c.GetStructTy(array, ArrayList<Type>([c.GetUInt8Ty()]))
        let handle = b.CreateStructDef(pkg.GetName(), "CPointerHandle")
        let handleTy = c.GetStructTy(handle, ArrayList<Type>())
        handle.SetType(handleTy)
        handle.AddInstanceVar(MemberVarInfo("ptr", c.GetCPointerTy(c.GetUInt8Ty())))
        handle.AddInstanceVar(MemberVarInfo("array", bytes))
        pkg.AddStruct(handle)
        let payload = if (rawArray) { bytes } else { handleTy }
        let object = b.CreateClassDef("std.core", "Object", "Object")
        let objectTy = c.GetClassTy(object, ArrayList<Type>())
        object.SetType(objectTy)
        c.SetObjectTy(Some(objectTy))
        let holder = b.CreateClassDef(pkg.GetName(), "Holder")
        holder.SetSuperClassTy(objectTy)
        let holderTy = c.GetClassTy(holder, ArrayList<Type>())
        holder.SetType(holderTy)
        holder.AddInstanceVar(MemberVarInfo("value", payload))
        pkg.AddClass(holder)
        let srcTy = c.GetRefTy(holderTy)
        let dstTy = if (rawArray) { c.GetRefTy(c.GetRawArrayTy(payload)) } else { srcTy }
        let fn = b.CreateFunction(c.GetFuncTy(ArrayList<Type>([srcTy, dstTy]), c.GetVoidTy()), "store_payload")
        let src = b.CreateParameter(srcTy, INVALID_LOCATION, fn)
        let dest = b.CreateParameter(dstTy, INVALID_LOCATION, fn)
        let group = b.CreateBlockGroup(fn)
        fn.InitBody(group)
        let bb = b.CreateBlock(group)
        group.SetEntryBlock(bb)
        let field = ArrayList<UInt64>([0])
        let address = b.CreateGetElementRef(c.GetRefTy(payload), src, field, bb)
        bb.AppendNonTerminatorExpression(address)
        let value = address.GetResult().getOrThrow()
        if (rawArray) {
            bb.AppendNonTerminatorExpression(b.CreateRawArrayLiteralInit(c.GetUnitTy(), dest, ArrayList<Value>([value]), bb))
        } else {
            bb.AppendNonTerminatorExpression(b.CreateStoreElementRef(value, dest, field, bb))
        }
        bb.AppendTerminator(b.CreateExit(None, bb))
        let module = Module(b, pkg, debug: !rawArray)
        let dir = Directory.createTemp(".").toString()
        try {
            EmitFunctionIR(module, fn)
            module.Opt()
            let ir = VerifiedIR(module)
            let layout = CGType.GetOrCreate(module, payload).GetLLVMType()
            let name = LLVMCStringToString(unsafe { LLVMGetStructName(layout) }).getOrThrow()
            for (intrinsic in ["gcread.struct", "gcwrite.struct"]) {
                let calls = ir.split("\n").filter({ line => line.contains("call void @llvm.cj." + intrinsic) }).toArray()
                @Assert(!calls.isEmpty())
                for (call in calls) {
                    let node = call.split("!AggType ")[1].split(",")[0]
                    @Expect(ir.contains(node + ' = !{!"' + name + '"}'))
                }
            }
            let path = dir + "/barriers.bc"
            @Assert(LLVMWriteBitcodeToFileChecked(module.GetLLVMModule().getOrThrow(), path).ok)
            let opt = getVariable("CANGJIE_HOME").getOrThrow() + "/third_party/llvm/bin/opt"
            let (rc, _, err) = executeWithOutput(opt,
                [path, "-passes=default<O2>", "--cangjie-pipeline", "--only-verify-out", "-disable-output"])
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

    private func ArrayTestEnum(b: CHIRBuilder, pkg: Package, name: String, variants: Array<Array<Type>>): Type {
        let def = b.CreateEnumDef(pkg.GetName(), name)
        let ty = b.context.GetEnumTy(def, ArrayList<Type>())
        def.SetType(ty)
        for (i in 0..variants.size) {
            let args = ArrayList<Type>(variants[i])
            def.AddCtor(EnumCtorInfo("Case${i}", args, funcType: b.context.GetFuncTy(args, ty)))
        }
        pkg.AddEnum(def)
        return ty
    }

    @TestCase
    func heapArrayInitSetGetUseElementReferenceLayout(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let c = b.context
        let pkg = b.CreatePackage("array_barriers")
        let stringDef = b.CreateStructDef("std.core", "String")
        let stringTy = c.GetStructTy(stringDef, ArrayList<Type>())
        stringDef.SetType(stringTy)
        stringDef.AddInstanceVar(MemberVarInfo("myData", c.GetRefTy(c.GetRawArrayTy(c.GetUInt8Ty()))))
        stringDef.AddInstanceVar(MemberVarInfo("start", c.GetUInt32Ty()))
        stringDef.AddInstanceVar(MemberVarInfo("length", c.GetUInt32Ty()))
        pkg.AddStruct(stringDef)
        let objectDef = b.CreateClassDef("std.core", "Object")
        let objectTy = c.GetClassTy(objectDef, ArrayList<Type>())
        objectDef.SetType(objectTy)
        c.SetObjectTy(Some(objectTy))
        let objects = c.GetVArrayTy(c.GetRefTy(objectTy), 4u64)
        let numbers = c.GetVArrayTy(c.GetInt64Ty(), 3u64)
        let strings = c.GetVArrayTy(stringTy, 3u64)
        let emptyStrings = c.GetVArrayTy(stringTy, 0u64)
        let format = ArrayTestEnum(b, pkg, "FormatType", [[c.GetInt64Ty()], [c.GetRuneTy()], []])
        let option = ArrayTestEnum(b, pkg, "MaybeString", [[stringTy], []])
        let boxed = ArrayTestEnum(b, pkg, "StringOrInt", [[stringTy], [c.GetInt64Ty()]])
        let nested = ArrayTestEnum(b, pkg, "StringsOrInt", [[strings], [c.GetInt64Ty()]])
        let initFn = b.CreateFunction(c.GetFuncTy(ArrayList<Type>(), c.GetUnitTy()), "package_init")
        initFn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        initFn.ReplaceReturnValue(None, b)
        pkg.SetPackageInitFunc(initFn)
        let module = Module(b, pkg)
        let pkgCtx = module.GetCGContext().GetCGPkgContext()
        pkgCtx.AddCGModule(module)
        let dir = Directory.createTemp(".").toString()
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let ref = CGType.GetRefType(ctx)
            let word = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            let voidTy = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            // The native verifier disallows stack arrays of bare managed pointers.
            // Check their storage here and exercise managed array copies with String below.
            let objectArray = CGType.GetOrCreate(module, objects)
            @Expect(ir.IsTypeContainsRef(objectArray.GetLLVMType()))
            @Expect(ir.IsTypeContainsRef(objectArray.GetLayoutType()))
            for ((name, elem, hasRef, scalar) in [
                ("format", format, false, false), ("numbers", numbers, false, false),
                ("strings", strings, true, false),
                ("empty_strings", emptyStrings, false, false), ("option", option, true, false),
                ("boxed", boxed, true, true), ("nested", nested, true, true)
            ]) {
                let ty = CGType.GetOrCreate(module, elem)
                let storage = ty.GetLLVMType()
                @Expect(ir.IsTypeContainsRef(storage), hasRef)
                @Expect(ir.IsTypeContainsRef(ty.GetLayoutType()), hasRef)
                if (name == "format") {
                    @Expect(LLVMConsumeMessage(unsafe { LLVMPrintTypeToString(storage) }), "[12 x i8]")
                }
                let isBoxed = storage.toUIntNative() == ref.toUIntNative()
                @Expect(isBoxed, scalar)
                let input = if (isBoxed) { ref } else { unsafe { LLVMPointerType(storage, 0u32) } }
                let fn = module.GetOrInsertFunction(name, CGType.GetCodeGenFunctionType(ctx, voidTy,
                    ArrayList<LLVMTypeRef>([ref, word, input])))
                SetCangjieGC(fn)
                ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
                let arr = unsafe { LLVMGetParam(fn, 0u32) }
                let count = unsafe { LLVMGetParam(fn, 1u32) }
                let arrayTy = c.GetRawArrayTy(elem)
                ir.CallArrayInit(arr, count, unsafe { LLVMGetParam(fn, 2u32) }, arrayTy)
                let value = ir.CallArrayIntrinsicGet(arrayTy, arr, ir.GetInt64(0), false)
                let write = ir.CallArrayIntrinsicSet(arrayTy, arr, ir.GetInt64(1), CGValue(value, ty), false)
                if (hasRef && !scalar) {
                    let node = LLVMGetInstructionMetadata(ctx, write, "AggType").getOrThrow()
                    let layoutName = LLVMGetMDStringValue(LLVMGetMDNodeOperands(node)[0]).getOrThrow()
                    try (key = unsafe { LibC.mallocCString(layoutName) }.asResource()) {
                        let layout = unsafe { LLVMGetTypeByName2(ctx.raw, key.value) }
                        @Assert(!layout.isNull())
                        @Expect(ir.IsTypeContainsRef(layout))
                        @Expect(module.GetTypeSize(layout), module.GetTypeSize(storage))
                    }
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
                    if (scalar) { @Expect(body.contains("@llvm.cj." + op + ".ref")) }
                }
            }
            // Package finalization retains the named layouts for bitcode readers
            // that resolve AggType after opaque pointers have erased pointee types.
            GenSubCHIRPackages(pkgCtx)
            let finalIR = VerifiedIR(module)
            @Assert(finalIR.contains("define void @strings("))
            let path = dir + "/array.bc"
            @Assert(LLVMWriteBitcodeToFileChecked(module.GetLLVMModule().getOrThrow(), path).ok)
            let opt = getVariable("CANGJIE_HOME").getOrThrow() + "/third_party/llvm/bin/opt"
            let (rc, _, err) = executeWithOutput(opt, [path, "-passes=default<O2>", "--cangjie-pipeline",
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
        let b = CHIRBuilder(CHIRContext())
        let module = Module(b, b.CreatePackage("unnamed_barriers"))
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let word = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            let literal = ir.CreateAnonymousStructType(ArrayList<LLVMTypeRef>([word, CGType.GetRefType(ctx)]))
            let array = unsafe { LLVMArrayType(literal, 3u32) }
            let fn = module.GetOrInsertFunction("store",
                CGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) },
                    ArrayList<LLVMTypeRef>([CGType.GetRefType(ctx)])))
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let dest = unsafe { LLVMGetParam(fn, 0u32) }
            for (ty in [literal, array]) {
                let size = ir.GetInt64(Int64(module.GetTypeSize(ty)))
                let call = ir.CallGCWriteAgg(ty, ArrayList<LLVMValueRef>([dest, dest, ir.CreateEntryAlloca(ty), size]))
                let node = LLVMGetInstructionMetadata(ctx, call, "AggType").getOrThrow()
                let name = LLVMGetMDStringValue(LLVMGetMDNodeOperands(node)[0]).getOrThrow()
                try (key = unsafe { LibC.mallocCString(name) }.asResource()) {
                    let layout = unsafe { LLVMGetTypeByName2(ctx.raw, key.value) }
                    @Assert(!layout.isNull())
                    @Expect(module.GetTypeSize(layout), module.GetTypeSize(ty))
                    @Expect(module.GetCGContext().IsGeneratedStructType(name))
                    let first = unsafe { LLVMStructGetTypeAtIndex(layout, 0u32) }
                    let expected = if (ty.toUIntNative() == literal.toUIntNative()) { word } else { array }
                    @Expect(first.toUIntNative(), expected.toUIntNative())
                }
            }
            ir.CreateRetVoid()
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func largePrimitiveVArrayUsesOneCopyPerAggregate(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let module = Module(b, b.CreatePackage("primitive_varray_copy"))
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let varray = b.context.GetVArrayTy(b.context.GetRuneTy(), 4096u64)
            let array = CGType.GetOrCreate(module, varray).GetLLVMType()
            let fn = module.GetOrInsertFunction("copy_arrays",
                CGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) },
                    ArrayList<LLVMTypeRef>()))
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            ir.CopyNativeAggregate(array, ir.CreateEntryAlloca(array), ir.CreateEntryAlloca(array))
            ir.CreateRetVoid()
            let body = VerifiedIR(module).split("@copy_arrays(")[1].split("\n}")[0]
            let instructions = body.split("\n").filter({ line => line.startsWith("  ") }).toArray()
            @Expect(instructions.size <= 8)
            let copies = instructions.filter({ line => line.contains("call void @llvm.memcpy.") }).toArray()
            @Assert(copies.size, 1)
            @Expect(copies[0].contains("memcpy.p0.p0.i64") && copies[0].contains("i64 16384,"))
            CheckCJIR(module)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func primitiveVArrayInsideManagedArrayUsesTypedCopies(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let c = b.context
        let pkg = b.CreatePackage("heap_varray_copy")
        let payload = c.GetTupleTy(ArrayList<Type>([c.GetInt64Ty(), c.GetVArrayTy(c.GetRuneTy(), 4096u64)]))
        let entry = b.CreateStructDef(pkg.GetName(), "Entry")
        let entryTy = c.GetStructTy(entry, ArrayList<Type>())
        entry.SetType(entryTy)
        entry.AddInstanceVar(MemberVarInfo("data", c.GetRefTy(c.GetRawArrayTy(c.GetUInt8Ty()))))
        entry.AddInstanceVar(MemberVarInfo("payload", payload))
        pkg.AddStruct(entry)
        let module = Module(b, pkg)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let layout = CGType.GetOrCreate(module, entryTy).GetLLVMType()
            let field = CGType.GetOrCreate(module, payload).GetLLVMType()
            @Assert(ir.IsTypeContainsRef(layout) && !ir.IsTypeContainsRef(field))
            let fn = module.GetOrInsertFunction("copy_fields",
                CGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) },
                    ArrayList<LLVMTypeRef>([unsafe { LLVMPointerType(field, 0u32) }])))
            SetCangjieGC(fn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let native = unsafe { LLVMGetParam(fn, 0u32) }
            let arrayTy = c.GetRawArrayTy(entryTy)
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
        let b = CHIRBuilder(CHIRContext())
        let module = Module(b, b.CreatePackage("nested_varray_copy"))
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let ref = CGType.GetRefType(ctx)
            let nested = unsafe { LLVMArrayType(LLVMArrayType(ref, 16u32), 16u32) }
            let empty = ir.CreateAnonymousStructType(ArrayList<LLVMTypeRef>())
            let signature = CGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) },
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
            @Expect(instructions.filter({ line => line.contains("@llvm.cj.gcwrite.ref(") }).toArray().size, 1)
            @Expect(!body.contains("store ptr addrspace(1)") && !body.contains("llvm.memcpy"))
            let zero = text.split("@empty_copy(")[1].split("\n}")[0]
            @Expect(!zero.contains("typed.copy") && !zero.contains("call ") && !zero.contains("br "))
            CheckCJIR(module)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func largeReferenceVArrayPreservesTypedWrites(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let c = b.context
        let objectDef = b.CreateClassDef("std.core", "Object")
        let objectTy = c.GetClassTy(objectDef, ArrayList<Type>())
        objectDef.SetType(objectTy)
        c.SetObjectTy(Some(objectTy))
        let varray = c.GetVArrayTy(c.GetRefTy(objectTy), 1024u64)
        let module = Module(b, b.CreatePackage("reference_varray_copy"))
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let ref = CGType.GetRefType(ctx)
            let record = CGType.GetOrCreate(module, varray).GetLayoutType()
            let ptr = unsafe { LLVMPointerType(record, 0u32) }
            let names = ["native_copy", "owned_copy", "fresh_copy"]
            for (name in names) {
                let destType = if (name == "native_copy") { ptr } else { ref }
                let signature = CGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) },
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
                } else {
                    @Assert(writes.size, 1)
                    @Expect(writes[0].contains("@llvm.cj.gcwrite.ref(ptr addrspace(1) %typed.copy.leaf, " +
                        "ptr addrspace(1) %0, ptr addrspace(1) %typed.copy.dst.element, i32 1)"))
                    @Expect(!body.contains("store ptr addrspace(1)"))
                }
            }
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func nativeCopyUsesSizeOverload(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let module = Module(b, b.CreatePackage("opaque_copy"))
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let ty = GetOrCreateNamedStructType(ctx, "Payload")
            SetStructTypeBody(ty, ArrayList<LLVMTypeRef>([unsafe { LLVMInt64TypeInContext(ctx.raw) }]))
            let fn = module.GetOrInsertFunction("copy",
                CGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) }))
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
        let b = CHIRBuilder(CHIRContext())
        let c = b.context
        let pkg = b.CreatePackage("opaque_abi")
        let record = b.CreateStructDef("opaque_abi", "Record")
        record.SetCStruct(true)
        pkg.AddStruct(record)
        let ty = c.GetStructTy(record, ArrayList<Type>())
        record.SetType(ty)
        let ptr = c.GetCPointerTy(c.GetInt64Ty())
        for (field in ["first", "second", "third"]) { record.AddInstanceVar(MemberVarInfo(field, ptr)) }
        let sig = c.GetFuncTy(ArrayList<Type>([ty, ptr]), ty, isCFunc: true)
        let direct = b.CreateFunction(sig, "external_record")
        direct.EnableAttr(Attribute.FOREIGN)
        let caller = b.CreateFunction(c.GetFuncTy(ArrayList<Type>([sig, ty, ptr]), c.GetVoidTy()), "caller")
        let indirect = b.CreateParameter(sig, INVALID_LOCATION, caller)
        let src = b.CreateParameter(ty, INVALID_LOCATION, caller)
        let addr = b.CreateParameter(ptr, INVALID_LOCATION, caller)
        let group = b.CreateBlockGroup(caller)
        caller.InitBody(group)
        let bb = b.CreateBlock(group)
        group.SetEntryBlock(bb)
        let args = FuncCallContext(args: ArrayList<Value>([src, addr]))
        bb.AppendNonTerminatorExpression(b.CreateApply(ty, direct, args, bb))
        bb.AppendNonTerminatorExpression(b.CreateApply(ty, indirect, args, bb))
        bb.AppendTerminator(b.CreateExit(None, bb))
        let module = Module(b, pkg)
        try {
            EmitFunctionIR(module, caller)
            let layout = CGType.GetOrCreate(module, ty).GetLLVMType()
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

    @TestCase
    func constantVArrayAndCPointerWriteUseArrayStorage(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let c = b.context
        let pkg = b.CreatePackage("opaque_varray")
        let int = c.GetInt64Ty()
        let array = c.GetVArrayTy(int, 2u64)
        let ptr = c.GetCPointerTy(array)
        let fn = b.CreateFunction(c.GetFuncTy(ArrayList<Type>([ptr, int]), c.GetVoidTy()), "write_array")
        let dest = b.CreateParameter(ptr, INVALID_LOCATION, fn)
        let index = b.CreateParameter(int, INVALID_LOCATION, fn)
        let group = b.CreateBlockGroup(fn)
        fn.InitBody(group)
        let bb = b.CreateBlock(group)
        group.SetEntryBlock(bb)
        let item = b.CreateConstant(int, IntLiteral(int, 17u64), bb)
        bb.AppendNonTerminatorExpression(item)
        let value = item.GetResult().getOrThrow()
        let literal = b.CreateVArray(array, ArrayList<Value>([value, value]), bb)
        bb.AppendNonTerminatorExpression(literal)
        bb.AppendNonTerminatorExpression(b.CreateIntrinsic(c.GetUnitTy(), IntrisicCallContext(
            kind: IntrinsicKind.CPOINTER_WRITE, instTypeArgs: ArrayList<Type>([array]),
            args: ArrayList<Value>([dest, index, literal.GetResult().getOrThrow()])), bb))
        bb.AppendTerminator(b.CreateExit(None, bb))
        let module = Module(b, pkg)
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
        let b = CHIRBuilder(CHIRContext())
        let pkg = b.CreatePackage("opaque_alignment")
        let module = Module(b, pkg)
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
}
