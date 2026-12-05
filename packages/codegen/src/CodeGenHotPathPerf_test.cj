package cjcj::codegen

import std.collection.*
import std.env.{getVariable, removeVariable, setVariable}
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::basic.DiagnosticEngine
import cjcj::chir.*
import cjcj::option.{ArchType, GlobalOptions, TripleInfo}
import cjcj::utils.IsDebugAssertEnabled

@Test
public class CodeGenHotPathPerfTest {
    private func NewModule(chir: CHIRBuilder): CGModule {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        let diag = DiagnosticEngine()
        let data = CHIRData(chir.context, chir.CreatePackage("codegen_hot_path"))
        return CGModule(SubCHIRPackage(1), TestCodeGenContext(data, options, false, diag))
    }

    @TestCase
    public func testModeEmitsVerifiableDebugInfoForDeclarations(): Unit {
        let chir = CHIRBuilder(CHIRContext())
        let pkg = chir.CreatePackage("declaration_debug_info")
        let fn = chir.CreateFunction(chir.context.GetFuncTy(ArrayList<Type>(), chir.context.GetUnitTy()), "external")
        let options = GlobalOptions()
        options.enableCompileTest = true
        options.displayLineInfo = true
        let ctx = TestCodeGenContext(CHIRData(chir.context, pkg), options, false, DiagnosticEngine())
        let module = CGModule(SubCHIRPackage(1), ctx)
        try {
            let raw = EmitFunctionIR(module, fn).getOrThrow().GetRawFunction()
            module.FinalizeDebugInfo()
            @Assert(unsafe { LLVMIsDeclaration(raw) } != 0)
            @Assert(!unsafe { LLVMGetSubprogram(raw) }.isNull())
            @Expect(module.Verify())
        } finally {
            module.Clear()
            ctx.Clear()
        }
    }

    @TestCase
    public func nestedDebugScopesShareTheirLexicalParent(): Unit {
        let chir = CHIRBuilder(CHIRContext())
        let module = NewModule(chir)
        try (ir = IRBuilder2(module)) {
            let fn = chir.CreateFunction(chir.context.GetFuncTy(ArrayList<Type>(), chir.context.GetUnitTy()), "scopes")
            let raw = module.GetOrInsertFunction("scopes", unsafe {
                LLVMFunctionType(LLVMVoidTypeInContext(ir.GetLLVMContext().raw), CPointer<LLVMTypeRef>(), 0u32, 0)
            })
            let di = module.GetDIBuilder().getOrThrow()
            di.SetSubprogram(fn, raw)
            for ((i, leaf) in [20i64, 21i64, 20i64].enumerate()) {
                let bb = ir.CreateBasicBlockAtEnd(raw, "scope")
                ir.SetInsertPoint(bb)
                let pos = Position(UInt32(i + 1), 1u32)
                let loc = DebugLocation("scopes.cj", 1u32, pos, pos, scopeInfo: ArrayList<Int64>([0, 10, leaf]))
                let md = di.CreateDILoc(bb, loc, ExprKind.EXIT, Some(fn))
                unsafe { LLVMInstructionSetDebugLoc(ir.CreateRetVoid(), md) }
            }
            di.FinalizeSubProgram(raw)
            module.FinalizeDebugInfo()
            @Assert(module.Verify())
            let text = module.GetLLVMModule().getOrThrow().PrintToString()
            @Expect(text.split("!DILexicalBlock(").size - 1, 3)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func staticGenericTopologicalSortPreservesContentOrderForTies(): Unit {
        let module = NewModule(CHIRBuilder(CHIRContext()))
        try {
            let ty = CGType.GetOrCreateTypeInfoType(module.GetLLVMContext())
            let a = GetOrInsertCodeGenGlobal(module, "topo_a", ty)
            let b = GetOrInsertCodeGenGlobal(module, "topo_b", ty)
            let c = GetOrInsertCodeGenGlobal(module, "topo_c", ty)
            let d = GetOrInsertCodeGenGlobal(module, "topo_d", ty)
            let e = GetOrInsertCodeGenGlobal(module, "topo_e", ty)
            let ctx = module.GetCGContext()
            ctx.AddDependentPartialOrderOfTypes(a, c)
            ctx.AddDependentPartialOrderOfTypes(a, d)
            ctx.AddDependentPartialOrderOfTypes(b, e)
            for ((name, value) in [("topo_d", d), ("topo_b", b), ("topo_c", c), ("topo_a", a), ("topo_e", e)]) {
                unsafe { LLVMSetInitializer(value, LLVMConstNull(ty)) }
                ctx.RegisterReflectGeneratedStaticGIName(name)
            }
            let table = EmitStaticGenericTITable(module)
            @Assert(!table.isNull())
            let initializer = unsafe { LLVMGetInitializer(table) }
            let expected = [b, a, e, d, c]
            for (i in 0..expected.size) {
                @Expect(unsafe { LLVMGetOperand(initializer, UInt32(i)).toUIntNative() }, expected[i].toUIntNative())
            }
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func staticGenericTopologicalSortLeavesCycleOutOfReleasePrefix(): Unit {
        if (IsDebugAssertEnabled()) { return }
        let module = NewModule(CHIRBuilder(CHIRContext()))
        try {
            let ty = CGType.GetOrCreateTypeInfoType(module.GetLLVMContext())
            let a = GetOrInsertCodeGenGlobal(module, "cycle_a", ty)
            let b = GetOrInsertCodeGenGlobal(module, "cycle_b", ty)
            let c = GetOrInsertCodeGenGlobal(module, "cycle_control", ty)
            let ctx = module.GetCGContext()
            ctx.AddDependentPartialOrderOfTypes(a, b)
            ctx.AddDependentPartialOrderOfTypes(b, a)
            let sorted = TopologicalSortStaticGIs(module, ArrayList<LLVMValueRef>([a, c, b]))
            @Assert(sorted.size, 1)
            @Expect(sorted[0].toUIntNative(), c.toUIntNative())
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    private func EmitCensusStore(changeEnvAfterModuleInit!: Bool = false): CGValueRepresentationState {
        let chir = CHIRBuilder(CHIRContext())
        let module = NewModule(chir)
        var result = CGValueRepresentationState.UNKNOWN
        try (ir = IRBuilder2(module)) {
            if (changeEnvAfterModuleInit) {
                removeVariable("CJCJ_CGVALSTATE_DUMP")
            }
            let node = chir.CreateClassDef("codegen_hot_path", "CensusNode")
            let nodeType = chir.context.GetClassTy(node, ArrayList<Type>())
            node.SetType(nodeType)
            let refType = chir.context.GetRefTy(nodeType)
            let cgRef = CGType.GetOrCreate(module, refType)
            let cgSlot = CGType.GetOrCreate(module, chir.context.GetRefTy(refType))
            let voidTy = unsafe { LLVMVoidTypeInContext(module.GetLLVMContext().raw) }
            let refTy = cgRef.GetLLVMType()
            let bodyType = unsafe { LLVMFunctionType(voidTy, CPointer<LLVMTypeRef>(), 0u32, 0) }
            let producerType = unsafe { LLVMFunctionType(refTy, CPointer<LLVMTypeRef>(), 0u32, 0) }
            let body = module.GetOrInsertFunction("census_store", bodyType)
            let producer = module.GetOrInsertFunction("fixture.GetCurrentCJThreadObject", producerType)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(body, "entry"))
            let raw = ir.CreateCall(producer, producerType, ArrayList<LLVMValueRef>())
            let value = CGValueFromProducer(raw, cgRef)
            let slot = ir.CreateEntryAlloca(refTy)
            let store = CreateTypedStoreForAddress(ir, value, CGValue(slot, cgSlot))
            @Assert(!store.isNull())
            ir.CreateRetVoid()
            @Assert(module.Verify())
            result = value.GetRepresentationState()
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
        return result
    }

    @TestCase
    public func censusFlagsGateInferenceAndCountNonHeapStoresPerModule(): Unit {
        let dump = "CJCJ_CGVALSTATE_DUMP"
        let posctrl = "CJCJ_CGVALSTATE_POSCTRL"
        let oldDump = getVariable(dump)
        let oldPosctrl = getVariable(posctrl)
        try {
            removeVariable(dump)
            removeVariable(posctrl)
            let (total, safe, plainUnsafe, coloured, unknown) = CGValueRepresentationCensus.GetCounts()
            @Expect(EmitCensusStore() == CGValueRepresentationState.UNKNOWN)
            let (disabledTotal, disabledSafe, disabledUnsafe, disabledColoured, disabledUnknown) =
                CGValueRepresentationCensus.GetCounts()
            @Expect(disabledTotal, total)
            @Expect(disabledSafe, safe)
            @Expect(disabledUnsafe, plainUnsafe)
            @Expect(disabledColoured, coloured)
            @Expect(disabledUnknown, unknown)

            setVariable(dump, "1")
            @Expect(EmitCensusStore(changeEnvAfterModuleInit: true) == CGValueRepresentationState.PLAIN_SAFE)
            let (dumpTotal, dumpSafe, dumpUnsafe, dumpColoured, dumpUnknown) = CGValueRepresentationCensus.GetCounts()
            @Expect(dumpTotal - total, 1)
            @Expect(dumpSafe - safe, 1)
            @Expect(dumpUnsafe, plainUnsafe)
            @Expect(dumpColoured, coloured)
            @Expect(dumpUnknown, unknown)

            setVariable(posctrl, "1")
            @Expect(EmitCensusStore() == CGValueRepresentationState.PLAIN_SAFE)
            let (posTotal, posSafe, posUnsafe, posColoured, posUnknown) = CGValueRepresentationCensus.GetCounts()
            @Expect(posSafe - dumpSafe, 1)
            @Expect(posUnsafe, dumpUnsafe)
            @Expect(posColoured, dumpColoured)
            // A suite launched with POSCTRL may have fired the control before this case.
            let injected = posUnknown - dumpUnknown
            @Expect(injected == 1 || (injected == 0 && oldPosctrl == Some("1")))
            @Expect(posTotal - dumpTotal, 1 + injected)
            @Expect(EmitCensusStore() == CGValueRepresentationState.PLAIN_SAFE)
            let (repeatTotal, repeatSafe, _, _, repeatUnknown) = CGValueRepresentationCensus.GetCounts()
            @Expect(repeatTotal - posTotal, 1)
            @Expect(repeatSafe - posSafe, 1)
            @Expect(repeatUnknown, posUnknown)
        } finally {
            if (let Some(value) <- oldDump) { setVariable(dump, value) } else { removeVariable(dump) }
            if (let Some(value) <- oldPosctrl) { setVariable(posctrl, value) } else { removeVariable(posctrl) }
        }
    }

    @TestCase
    public func intrinsicAndAttributeLookupsMatchLLVM(): Unit {
        let module = NewModule(CHIRBuilder(CHIRContext()))
        try (ir = IRBuilder2(module)) {
            let i32 = unsafe { LLVMInt32TypeInContext(module.GetLLVMContext().raw) }
            let overloads = ArrayList<LLVMTypeRef>([i32])
            for (name in ["llvm.ctpop", "llvm.trap", "cjcj.unknown.intrinsic"]) {
                try (rawName = unsafe { LibC.mallocCString(name) }.asResource()) {
                    let expected = unsafe { LLVMLookupIntrinsicID(rawName.value, UIntNative(name.size)) }
                    @Expect(ir.LookupIntrinsicID(name), expected)
                    @Expect(ir.LookupIntrinsicID(name), expected)
                }
            }
            let intrinsic = ir.GetOrInsertIntrinsicDeclaration("llvm.ctpop", overloads)
            let fnType = ir.GetIntrinsicFunctionType("llvm.ctpop", overloads)
            @Assert(!intrinsic.isNull())
            @Expect(fnType.toUIntNative(), unsafe { LLVMGlobalGetValueType(intrinsic).toUIntNative() })
            for (name in ["align", "byval", "noinline", "fixture-string"]) {
                try (rawName = unsafe { LibC.mallocCString(name) }.asResource()) {
                    let expected = unsafe { LLVMGetEnumAttributeKindForName(rawName.value, UIntNative(name.size)) }
                    @Expect(GetAttributeKind(name), expected)
                    @Expect(GetAttributeKind(name), expected)
                }
            }
            try (param = LibC.malloc<LLVMTypeRef>().asResource()) {
                unsafe { param.value.write(LLVMPointerType(i32, 0u32)) }
                let ty = unsafe { LLVMFunctionType(i32, param.value, 1u32, 0) }
                let fn = module.GetOrInsertFunction("attributes", ty)
                AddByValAttribute(fn, i32, align: 16u64)
                AddFnAttr(fn, "noinline")
                AddFnStringAttr(fn, "fixture-string", attrValue: "present")
                AddFnStringAttr(fn, "align", attrValue: "string with an enum spelling")
                @Expect(GetTypeAttributeValueAtIndex(fn, 1u32, "byval").getOrThrow().toUIntNative(), i32.toUIntNative())
                let align = GetAttributeAtIndex(fn, 1u32, "align")
                @Assert(!align.isNull())
                @Expect(unsafe { LLVMGetEnumAttributeValue(align) }, 16u64)
                @Expect(HasAttributeAtIndex(fn, UInt32.Max, "noinline"))
                @Expect(GetStringAttributeValue(GetAttributeAtIndex(fn, UInt32.Max, "fixture-string")).getOrThrow(),
                    "present")
                @Expect(GetAttributeAtIndex(fn, UInt32.Max, "align").isNull())
                @Expect(HasStringAttributeAtIndex(fn, UInt32.Max, "align"))
                @Expect(GetAttributeAtIndex(fn, 0u32, "missing").isNull())
            }
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func metadataAndRuntimeStructsBelongToTheirLLVMContext(): Unit {
        try (left = LLVMContextHandle.Create(), right = LLVMContextHandle.Create()) {
            let _ = LLVMGetMDKindID(left, "cg.hotpath.preceding")
            let name = "cg.hotpath.kind"
            let leftID = LLVMGetMDKindID(left, name)
            let rightID = LLVMGetMDKindID(right, name)
            @Assert(leftID != rightID)
            @Expect(LLVMGetMDKindID(left, name), leftID)
            @Expect(LLVMGetMDKindID(right, name), rightID)
            try (borrowed = LLVMContextHandle(left.raw, owned: false)) {
                @Expect(borrowed.metadataKindIDs.get(name).getOrThrow(), leftID)
                @Expect(LLVMGetMDKindID(borrowed, name), leftID)
            }
            try (rawName = unsafe { LibC.mallocCString(name) }.asResource()) {
                let len = UInt32(name.size)
                @Expect(leftID, unsafe { LLVMGetMDKindIDInContext(left.raw, rawName.value, len) })
                @Expect(rightID, unsafe { LLVMGetMDKindIDInContext(right.raw, rawName.value, len) })
                let globalID = LLVMGetGlobalMDKindID(name)
                @Expect(globalID, unsafe { LLVMGetMDKindID(rawName.value, len) })
                @Expect(LLVMGetGlobalMDKindID(name), globalID)
            }
            let leftTypes = [CGType.GetOrCreateTypeInfoType(left), CGType.GetOrCreateTypeTemplateType(left),
                CGType.GetOrCreateExtensionDefType(left)]
            let rightTypes = [CGType.GetOrCreateTypeInfoType(right), CGType.GetOrCreateTypeTemplateType(right),
                CGType.GetOrCreateExtensionDefType(right)]
            let cached = [CGType.GetOrCreateTypeInfoType(left), CGType.GetOrCreateTypeTemplateType(left),
                CGType.GetOrCreateExtensionDefType(left)]
            let names = ["TypeInfo", "TypeTemplate", "ExtensionDef"]
            for (i in 0..leftTypes.size) {
                @Expect(leftTypes[i].toUIntNative(), cached[i].toUIntNative())
                @Expect(leftTypes[i].toUIntNative() != rightTypes[i].toUIntNative())
                @Expect(unsafe { LLVMIsOpaqueStruct(leftTypes[i]) }, 0)
                try (rawName = unsafe { LibC.mallocCString(names[i]) }.asResource()) {
                    @Expect(leftTypes[i].toUIntNative(), unsafe { LLVMGetTypeByName2(left.raw, rawName.value).toUIntNative() })
                }
            }
        }
    }

    @TestCase
    public func containedTypeAccessPreservesTheDefensiveCopy(): Unit {
        let chir = CHIRBuilder(CHIRContext())
        let module = NewModule(chir)
        try {
            let context = chir.context
            let tuple = context.GetTupleTy(ArrayList<Type>([context.GetInt64Ty(), context.GetBoolTy()]))
            let tupleType = CGType.GetOrCreate(module, tuple)
            let copy = tupleType.GetContainedTypes()
            @Assert(copy.size, 2)
            @Expect(tupleType.GetContainedTypeAt(0).GetLLVMType().toUIntNative(), copy[0].GetLLVMType().toUIntNative())
            let booleanType = copy[1].GetLLVMType().toUIntNative()
            copy.clear()
            @Expect(tupleType.GetContainedTypes().size, 2)
            @Expect(tupleType.GetContainedTypeAt(1).GetLLVMType().toUIntNative(), booleanType)
            let tuplePtr = CGType.GetOrCreate(module, context.GetRefTy(tuple))
            @Expect(tuplePtr.GetPointerElementType().getOrThrow().GetLLVMType().toUIntNative(),
                tupleType.GetLLVMType().toUIntNative())
            @Expect(tuplePtr.IsStructPtrType())
            @Expect(!tuplePtr.IsLoadablePtrType())
            let intPtr = CGType.GetOrCreate(module, context.GetRefTy(context.GetInt64Ty()))
            @Expect(intPtr.IsLoadablePtrType())
            @Expect(CGType.GetInt64CGType(module).GetPointerElementType().isNone())
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func gcStructBirthInitPrecedesTheOriginalRootStore(): Unit {
        let module = NewModule(CHIRBuilder(CHIRContext()))
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let ty = GetOrCreateNamedStructType(ctx, "RootSlot")
            SetStructTypeBody(ty, ArrayList<LLVMTypeRef>([CGType.GetRefType(ctx)]))
            let signature = unsafe { LLVMFunctionType(LLVMVoidTypeInContext(ctx.raw), CPointer<LLVMTypeRef>(), 0u32, 0) }
            let body = module.GetOrInsertFunction("birth_init", signature)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(body, "entry"))
            let plain = ir.CreateEntryAlloca(ty, name: "plain")
            let observable = ir.CreateEntryAlloca(ty, name: "observable")
            unsafe { LLVMSetVolatile(LLVMGetNextInstruction(observable), 1) }
            ir.CreateRetVoid()
            CGFunction.AddZeroInitForStructWithRefField(module, body)
            @Assert(module.Verify())
            let text = module.GetLLVMModule().getOrThrow().PrintToString()
            @Expect(text.split("call void @llvm.cj.memset").size - 1, 2)
            @Expect(text.contains("store %RootSlot zeroinitializer"))
            @Expect(text.contains("store volatile %RootSlot zeroinitializer"))
            let cast = unsafe { LLVMGetNextInstruction(plain) }
            @Assert(!cast.isNull() && !unsafe { LLVMIsABitCastInst(cast) }.isNull())
            let clear = unsafe { LLVMGetNextInstruction(cast) }
            @Assert(!clear.isNull() && !unsafe { LLVMIsACallInst(clear) }.isNull())
            @Expect(unsafe { LLVMGetOperand(cast, 0u32) }.toUIntNative(), plain.toUIntNative())
            @Expect(unsafe { LLVMSelfhostCallBaseGetArgOperand(clear, 0u32) }.toUIntNative(), cast.toUIntNative())
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func scratchGrowthPreservesNestedCallInvokeGEPAndPhiOperands(): Unit {
        let module = NewModule(CHIRBuilder(CHIRContext()))
        let ir = IRBuilder2(module)
        try {
            let ctx = module.GetLLVMContext().raw
            let i32 = unsafe { LLVMInt32TypeInContext(ctx) }
            let bodyType = unsafe { LLVMFunctionType(i32, CPointer<LLVMTypeRef>(), 0u32, 0) }
            let calleeType = unsafe { LLVMFunctionType(i32, CPointer<LLVMTypeRef>(), 0u32, 1) }
            let body = module.GetOrInsertFunction("scratch_body", bodyType)
            let callee = module.GetOrInsertFunction("scratch_callee", calleeType)
            module.SetExceptionIntrinsicPersonality(body)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(body, "entry"))
            let noArgs = ArrayList<LLVMValueRef>()
            let inner = ir.CreateCall(callee, calleeType, noArgs)
            @Expect(unsafe { LLVMSelfhostCallBaseArgSize(inner) }, 0u32)
            let values = ArrayList<LLVMValueRef>([inner])
            let small = ir.CreateCall(callee, calleeType, values, name: "call")
            @Expect(unsafe { LLVMSelfhostCallBaseGetArgOperand(small, 0u32).toUIntNative() }, inner.toUIntNative())

            let count: Int64 = 25
            let indices = ArrayList<LLVMValueRef>([ir.GetInt32(0)])
            var nested = i32
            for (i in 1..count) {
                values.add(ir.GetInt32(i))
                indices.add(ir.GetInt32(i % 2))
                nested = unsafe { LLVMArrayType(nested, 2u32) }
            }
            let ptr = ir.CreateEntryAlloca(nested)
            let gep = ir.CreateGEP(nested, ptr, indices, name: "wide.gep")
            let inBounds = ir.CreateInBoundsGEP(nested, ptr, indices)
            @Expect(ir.CreateGEP(nested, ptr, noArgs).toUIntNative(), ptr.toUIntNative())
            let call = ir.CreateCall(callee, calleeType, values, name: "wide.call")
            let normal = ir.CreateBasicBlockAtEnd(body, "normal")
            let unwind = ir.CreateBasicBlockAtEnd(body, "unwind")
            let invoke = ir.CreateInvoke(callee, calleeType, normal, unwind, values)
            @Expect(unsafe { LLVMGetNumOperands(gep) }, Int32(count + 1))
            @Expect(unsafe { LLVMGetNumOperands(inBounds) }, Int32(count + 1))
            @Expect(unsafe { LLVMSelfhostCallBaseArgSize(call) }, UInt32(count))
            @Expect(unsafe { LLVMSelfhostCallBaseArgSize(invoke) }, UInt32(count))
            for (i in 0..count) {
                @Expect(unsafe { LLVMGetOperand(gep, UInt32(i + 1)).toUIntNative() }, indices[i].toUIntNative())
                @Expect(unsafe { LLVMGetOperand(inBounds, UInt32(i + 1)).toUIntNative() }, indices[i].toUIntNative())
                @Expect(unsafe { LLVMSelfhostCallBaseGetArgOperand(call, UInt32(i)).toUIntNative() },
                    values[i].toUIntNative())
                @Expect(unsafe { LLVMSelfhostCallBaseGetArgOperand(invoke, UInt32(i)).toUIntNative() },
                    values[i].toUIntNative())
            }
            @Expect(LLVMCStringToString(unsafe { LLVMGetValueName(small) }).getOrThrow(), "call")
            @Expect(LLVMCStringToString(unsafe { LLVMGetValueName(gep) }).getOrThrow(), "wide.gep")

            ir.SetInsertPoint(unwind)
            try (fields = LibC.malloc<LLVMTypeRef>(count: 2).asResource()) {
                let padType = unsafe {
                    fields.value.write(LLVMPointerType(LLVMInt8TypeInContext(ctx), 0u32))
                    (fields.value + 1).write(i32)
                    LLVMStructTypeInContext(ctx, fields.value, 2u32, 0)
                }
                let pad = ir.CreateLandingPad(padType, 0u32)
                @Expect(LLVMCStringToString(unsafe { LLVMGetValueName(pad) }).getOrThrow(), "landingpad")
                unsafe { LLVMSetCleanup(pad, 1) }
            }
            ir.CreateRet(ir.GetInt32(-1))

            let blocks = ArrayList<LLVMBasicBlockRef>()
            let join = ir.CreateBasicBlockAtEnd(body, "join")
            for (i in 0..count) {
                let predecessor = ir.CreateBasicBlockAtEnd(body, "from." + i.toString())
                blocks.add(predecessor)
                ir.SetInsertPoint(predecessor)
                ir.CreateBr(join)
            }
            ir.SetInsertPoint(normal)
            let dispatch = ir.CreateSwitch(invoke, blocks[0], UInt32(count - 1))
            for (i in 1..count) {
                unsafe { LLVMAddCase(dispatch, values[i], blocks[i]) }
            }
            ir.SetInsertPoint(join)
            let phi = ir.CreatePHI(i32)
            ir.AddIncoming(phi, ArrayList<LLVMValueRef>([values[0]]), ArrayList<LLVMBasicBlockRef>([blocks[0]]))
            let remainingValues = ArrayList<LLVMValueRef>()
            let remainingBlocks = ArrayList<LLVMBasicBlockRef>()
            for (i in 1..count) {
                remainingValues.add(values[i])
                remainingBlocks.add(blocks[i])
            }
            ir.AddIncoming(phi, remainingValues, remainingBlocks)
            ir.CreateRet(phi)
            @Expect(unsafe { LLVMCountIncoming(phi) }, UInt32(count))
            for (i in 0..count) {
                @Expect(unsafe { LLVMGetOperand(phi, UInt32(i)).toUIntNative() }, values[i].toUIntNative())
                @Expect(unsafe { LLVMGetIncomingBlock(phi, UInt32(i)).toUIntNative() }, blocks[i].toUIntNative())
            }
            @Expect(module.Verify())
            ir.close()
            @Expect(ir.isClosed())
            @Expect(ir.GetBuilder().isClosed())
        } finally {
            ir.close()
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }
}
