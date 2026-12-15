package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{Attribute, ChirArenaPackage, FuncKind, INVALID_LOCATION}
import cjcj::option.{ArchType, GlobalOptions, InProcessBackendConfig, OSType, OptimizationLevel, TripleInfo}
import std.collection.ArrayList
import std.fs.{exists, remove}
import std.unittest.*
import std.unittest.testmacro.*

@Test
public class ManagedDerefAndColdInlineTest {
    private func NewModule(pkg: ChirArenaPackage, part!: SubCHIRPackage = SubCHIRPackage(1),
        level!: OptimizationLevel = OptimizationLevel.O2, arch!: ArchType = ArchType.X86_64): CGModule {
        let options = GlobalOptions()
        options.optimizationLevel = level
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

    private func AppendBlock(ir: IRBuilder2, fn: LLVMValueRef, name: String): LLVMBasicBlockRef {
        var block = LLVMNullBasicBlock()
        try (text = unsafe { LibC.mallocCString(name) }.asResource()) {
            block = unsafe { LLVMAppendBasicBlockInContext(ir.GetLLVMContext().raw, fn, text.value) }
        }
        return block
    }

    @TestCase
    public func managedClassParamsEmitAlignAndDereferenceable(): Unit {
        let b = CGFixture("managed_param_attrs")
        let pkg = b.pkg
        let boxDef = b.CreateClassDef(pkg.name, "Box", "Box")
        pkg.definitions.add(boxDef.id)
        boxDef.AddField("x", b.GetInt64Ty())
        boxDef.AddField("y", b.GetInt64Ty())
        let boxTy = b.GetClassTy(boxDef, ArrayList<ArenaTypeRef>())
        boxDef.SetType(boxTy)
        let refBox = b.GetRefTy(boxTy)

        let optDef = b.CreateEnumDef(pkg.name, "OptionBox")
        pkg.definitions.add(optDef.id)
        let optTy = b.GetEnumTy(optDef, ArrayList<ArenaTypeRef>())
        optDef.SetType(optTy)
        optDef.AddCtor("None", ArrayList<ArenaTypeRef>())
        optDef.AddCtor("Some", ArrayList<ArenaTypeRef>([refBox]))

        let rawArrTy = b.GetRefTy(b.GetRawArrayTy(b.GetInt64Ty()))
        let fnTy = b.GetFuncTy(ArrayList<ArenaTypeRef>([refBox, refBox, optTy, rawArrTy]), b.GetInt64Ty())
        let method = b.CreateFunction(fnTy, "use_boxes", packageName: pkg.name)
        boxDef.AddMethod(method)
        let _ = method.Param(refBox, INVALID_LOCATION)
        let _ = method.Param(refBox, INVALID_LOCATION)
        let _ = method.Param(optTy, INVALID_LOCATION)
        let _ = method.Param(rawArrTy, INVALID_LOCATION)
        let group = CGGroup(method)
        let entry = group.Block()
        let retSlot = entry.Allocate(b.GetRefTy(b.GetInt64Ty()), b.GetInt64Ty())
        retSlot.ReturnSlot()
        entry.Store(entry.Constant(b.GetInt64Ty(), 0u64), retSlot)
        entry.Exit()

        let part = SubCHIRPackage(1)
        part.AddFunction(method)
        let module = NewModule(pkg, part: part)
        try {
            EmitFunctionIR(module, method)
            let rawFn = module.GetOrInsertCGFunction(method).GetRawFunction()
            let _ = VerifiedIR(module)

            // param 0: this (Box: 8B header + 16B payload = 24B)
            @Expect(HasAttributeAtIndex(rawFn, 1u32, "align"), true)
            @Expect(unsafe { LLVMGetEnumAttributeValue(GetAttributeAtIndex(rawFn, 1u32, "align")) }, 8u64)
            @Expect(HasAttributeAtIndex(rawFn, 1u32, "dereferenceable"), true)
            @Expect(unsafe { LLVMGetEnumAttributeValue(GetAttributeAtIndex(rawFn, 1u32, "dereferenceable")) }, 24u64)

            // param 1: non-receiver concrete Box parameter
            @Expect(HasAttributeAtIndex(rawFn, 2u32, "align"), true)
            @Expect(unsafe { LLVMGetEnumAttributeValue(GetAttributeAtIndex(rawFn, 2u32, "align")) }, 8u64)
            @Expect(HasAttributeAtIndex(rawFn, 2u32, "dereferenceable"), true)
            @Expect(unsafe { LLVMGetEnumAttributeValue(GetAttributeAtIndex(rawFn, 2u32, "dereferenceable")) }, 24u64)

            // param 2: Option<Box> (enum) must NOT get dereferenceable or align
            @Expect(HasAttributeAtIndex(rawFn, 3u32, "dereferenceable"), false)
            @Expect(HasAttributeAtIndex(rawFn, 3u32, "dereferenceable_or_null"), false)
            @Expect(HasAttributeAtIndex(rawFn, 3u32, "align"), false)

            // param 3: RawArray<Int64> gets align 8 + dereferenceable(16)
            @Expect(HasAttributeAtIndex(rawFn, 4u32, "align"), true)
            @Expect(unsafe { LLVMGetEnumAttributeValue(GetAttributeAtIndex(rawFn, 4u32, "align")) }, 8u64)
            @Expect(HasAttributeAtIndex(rawFn, 4u32, "dereferenceable"), true)
            @Expect(unsafe { LLVMGetEnumAttributeValue(GetAttributeAtIndex(rawFn, 4u32, "dereferenceable")) }, 16u64)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func genericInstantiatedParamsUseDereferenceableOrNullForZeroValueSafety(): Unit {
        let b = CGFixture("generic_inst_zero_value")
        let pkg = b.pkg
        let boxDef = b.CreateClassDef(pkg.name, "Item", "Item")
        pkg.definitions.add(boxDef.id)
        boxDef.AddField("v", b.GetInt64Ty())
        let boxTy = b.GetClassTy(boxDef, ArrayList<ArenaTypeRef>())
        boxDef.SetType(boxTy)
        let refBox = b.GetRefTy(boxTy)

        let fnTy = b.GetFuncTy(ArrayList<ArenaTypeRef>([refBox, refBox]), b.GetInt64Ty())
        let method = b.CreateFunction(fnTy, "set_item_inst", packageName: pkg.name)
        boxDef.AddMethod(method)
        method.EnableAttr(Attribute.GENERIC_INSTANTIATED)
        let _ = method.Param(refBox, INVALID_LOCATION)
        let _ = method.Param(refBox, INVALID_LOCATION)
        let group = CGGroup(method)
        let entry = group.Block()
        let retSlot = entry.Allocate(b.GetRefTy(b.GetInt64Ty()), b.GetInt64Ty())
        retSlot.ReturnSlot()
        entry.Store(entry.Constant(b.GetInt64Ty(), 0u64), retSlot)
        entry.Exit()

        let part = SubCHIRPackage(1)
        part.AddFunction(method)
        let module = NewModule(pkg, part: part)
        try {
            EmitFunctionIR(module, method)
            let rawFn = module.GetOrInsertCGFunction(method).GetRawFunction()
            let _ = VerifiedIR(module)

            // Receiver keeps dereferenceable(16) + align 8
            @Expect(HasAttributeAtIndex(rawFn, 1u32, "dereferenceable"), true)
            @Expect(unsafe { LLVMGetEnumAttributeValue(GetAttributeAtIndex(rawFn, 1u32, "dereferenceable")) }, 16u64)
            @Expect(HasAttributeAtIndex(rawFn, 1u32, "align"), true)

            // Non-receiver param of GENERIC_INSTANTIATED uses dereferenceable_or_null(16) + align 8
            @Expect(HasAttributeAtIndex(rawFn, 2u32, "dereferenceable"), false)
            @Expect(HasAttributeAtIndex(rawFn, 2u32, "dereferenceable_or_null"), true)
            @Expect(unsafe { LLVMGetEnumAttributeValue(GetAttributeAtIndex(rawFn, 2u32, "dereferenceable_or_null")) }, 16u64)
            @Expect(HasAttributeAtIndex(rawFn, 2u32, "align"), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func heapFieldAlignmentPropagatesThroughGEPsAndRespectsPackedOffsets(): Unit {
        let b = CGFixture("heap_field_alignment")
        let module = NewModule(b.pkg)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let ref = ArenaCGType.GetRefType(ctx)
            let i32Ty = unsafe { LLVMInt32TypeInContext(ctx.raw) }
            let i64Ty = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            let unit = unsafe { LLVMVoidTypeInContext(ctx.raw) }

            let packedLayout = GetOrCreateNamedStructType(ctx, "ObjLayout.test:Packed")
            SetStructTypeBody(packedLayout, ArrayList<LLVMTypeRef>([i32Ty, i64Ty]), packed: true)

            let fn = module.GetOrInsertFunction("check_align",
                ArenaCGType.GetCodeGenFunctionType(ctx, unit, ArrayList<LLVMTypeRef>([ref, ref])))
            AddAlignParamAttribute(fn, 0u32, 8u64)
            SetCangjieGC(fn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))

            let alignedParam = unsafe { LLVMGetParam(fn, 0u32) }
            let unalignedParam = unsafe { LLVMGetParam(fn, 1u32) }

            let payloadAligned = ir.GetPayloadFromObject(alignedParam)
            let field0 = ir.CreateStructGEP(packedLayout, payloadAligned, 0u32)
            let field1 = ir.CreateStructGEP(packedLayout, payloadAligned, 1u32)
            // +8 from base -> align 8; +8+4 = +12 -> align 4
            @Expect(ir.GetAddressAlignment(field0), 8u32)
            @Expect(ir.GetAddressAlignment(field1), 4u32)

            // Unaligned AS1 param (e.g. struct mut interior pointer) must stay align 1
            let payloadUnaligned = ir.GetPayloadFromObject(unalignedParam)
            let uField0 = ir.CreateStructGEP(packedLayout, payloadUnaligned, 0u32)
            @Expect(ir.GetAddressAlignment(uField0), 1u32)

            // gcread.ref always returns an 8-byte aligned heap object base
            let loadedRef = ir.CallGCReadRef(alignedParam, payloadAligned)
            let loadedPayload = ir.GetPayloadFromObject(loadedRef)
            @Expect(ir.GetAddressAlignment(loadedPayload), 8u32)

            ir.CreateRetVoid()
            let _ = VerifiedIR(module)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func nonOptionClassFieldGcreadEmitsCjDerefAndSkipsUnsafeCases(): Unit {
        let b = CGFixture("cj_deref_field")
        let pkg = b.pkg

        let leafDef = b.CreateClassDef(pkg.name, "Leaf", "Leaf")
        pkg.definitions.add(leafDef.id)
        leafDef.AddField("a", b.GetInt64Ty())
        leafDef.AddField("b", b.GetInt64Ty())
        let leafTy = b.GetClassTy(leafDef, ArrayList<ArenaTypeRef>())
        leafDef.SetType(leafTy)
        let refLeaf = b.GetRefTy(leafTy)

        let optDef = b.CreateEnumDef(pkg.name, "OptLeaf")
        pkg.definitions.add(optDef.id)
        let optLeafTy = b.GetEnumTy(optDef, ArrayList<ArenaTypeRef>())
        optDef.SetType(optLeafTy)
        optDef.AddCtor("None", ArrayList<ArenaTypeRef>())
        optDef.AddCtor("Some", ArrayList<ArenaTypeRef>([refLeaf]))

        let holderDef = b.CreateClassDef(pkg.name, "Holder", "Holder")
        pkg.definitions.add(holderDef.id)
        holderDef.AddField("leaf", refLeaf)
        holderDef.AddField("optLeaf", optLeafTy)
        let holderTy = b.GetClassTy(holderDef, ArrayList<ArenaTypeRef>())
        holderDef.SetType(holderTy)
        let refHolder = b.GetRefTy(holderTy)

        let getterTy = b.GetFuncTy(ArrayList<ArenaTypeRef>([refHolder]), refLeaf)
        let getter = b.CreateFunction(getterTy, "read_fields", packageName: pkg.name)
        holderDef.AddMethod(getter)
        let pThis = getter.Param(refHolder, INVALID_LOCATION)
        let gGroup = CGGroup(getter)
        let gEntry = gGroup.Block()
        let retSlot = gEntry.Allocate(b.GetRefTy(refLeaf), refLeaf)
        retSlot.ReturnSlot()
        let leafSlot = gEntry.GetElementRef(b.GetRefTy(refLeaf), pThis, ArrayList<UInt64>([0u64]))
        let leafVal = gEntry.Load(refLeaf, leafSlot)
        let optSlot = gEntry.GetElementRef(b.GetRefTy(optLeafTy), pThis, ArrayList<UInt64>([1u64]))
        let _ = gEntry.Load(optLeafTy, optSlot)
        gEntry.Store(leafVal, retSlot)
        gEntry.Exit()

        let ctorTy = b.GetFuncTy(ArrayList<ArenaTypeRef>([refHolder]), b.GetUnitTy())
        let ctor = b.CreateFunction(ctorTy, "ctor_read", packageName: pkg.name)
        holderDef.AddMethod(ctor)
        ctor.SetFuncKind(FuncKind.CLASS_CONSTRUCTOR)
        let cThis = ctor.Param(refHolder, INVALID_LOCATION)
        let cGroup = CGGroup(ctor)
        let cEntry = cGroup.Block()
        let cLeafSlot = cEntry.GetElementRef(b.GetRefTy(refLeaf), cThis, ArrayList<UInt64>([0u64]))
        let _ = cEntry.Load(refLeaf, cLeafSlot)
        cEntry.Exit()

        let part = SubCHIRPackage(1)
        part.AddFunction(getter)
        part.AddFunction(ctor)
        let module = NewModule(pkg, part: part)
        try {
            EmitFunctionIR(module, getter)
            EmitFunctionIR(module, ctor)
            let irText = VerifiedIR(module)

            let getterBody = irText.split("@read_fields(")[1].split("\n}")[0]
            @Expect(getterBody.contains("!cj.deref"), true)
            @Expect(getterBody.contains("!untrusted_ref"), true)
            // Concrete Leaf is 8B header + 16B payload = 24B
            @Expect(irText.contains("!{i64 24}"), true)

            // Constructor must NOT emit !cj.deref
            let ctorBody = irText.split("@ctor_read(")[1].split("\n}")[0]
            @Expect(ctorBody.contains("!cj.deref"), false)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func coldRaiseOutlinerWeightsOptionDiamondAndHintsSmallAcyclicDispatcher(): Unit {
        let b = CGFixture("cold_dispatcher_and_diamond")
        let module = NewModule(b.pkg)
        try (ir = IRBuilder2(module)) {
            let ctx = ir.GetLLVMContext()
            let i64Ty = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            let fnTy = ArenaCGType.GetCodeGenFunctionType(ctx, i64Ty, ArrayList<LLVMTypeRef>([i64Ty]))

            // Helper defined AFTER dispatcher (tests module-wide HintColdExitDispatchers)
            let dispatcher = module.GetOrInsertFunction("small_dispatcher", fnTy)
            let cyclic = module.GetOrInsertFunction("cyclic_dispatcher", fnTy)
            let helper = module.GetOrInsertFunction("local_helper", fnTy)
            let coldRaise = module.GetOrInsertFunction("cold_raise_stub",
                ArenaCGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) }))
            AddFnAttr(coldRaise, "cold")
            AddFnAttr(coldRaise, "noreturn")
            AddFnAttr(coldRaise, "noinline")

            // Build dispatcher with Option.getOrThrow()-style 2-step diamond + call to local_helper
            let dEntry = AppendBlock(ir, dispatcher, "entry")
            let dSome = AppendBlock(ir, dispatcher, "some")
            let dRecheck = AppendBlock(ir, dispatcher, "recheck")
            let dCold = AppendBlock(ir, dispatcher, "cold")
            let dMerge = AppendBlock(ir, dispatcher, "merge")
            let x = unsafe { LLVMGetParam(dispatcher, 0u32) }
            ir.SetInsertPoint(dEntry)
            let isNonZero = ir.CreateICmp(LLVMIntPredicate.NE, x, ir.GetInt64(0))
            let outerBr = ir.CreateCondBr(isNonZero, dSome, dRecheck)
            ir.SetInsertPoint(dSome)
            let _ = ir.CreateBr(dMerge)
            ir.SetInsertPoint(dRecheck)
            let isZero = ir.CreateICmp(LLVMIntPredicate.EQ, x, ir.GetInt64(0))
            let _ = ir.CreateCondBr(isZero, dCold, dMerge)
            ir.SetInsertPoint(dCold)
            let _ = ir.CreateCall(coldRaise, ArenaCGType.GetCodeGenFunctionType(ctx,
                unsafe { LLVMVoidTypeInContext(ctx.raw) }), ArrayList<LLVMValueRef>())
            let _ = ir.CreateUnreachable()
            ir.SetInsertPoint(dMerge)
            let res = ir.CreateCall(helper, fnTy, ArrayList<LLVMValueRef>([x]))
            let _ = ir.CreateRet(res)

            // Build cyclic dispatcher (has a loop -> must NOT receive inlinehint)
            let cEntry = AppendBlock(ir, cyclic, "entry")
            let cLoop = AppendBlock(ir, cyclic, "loop")
            let cCold = AppendBlock(ir, cyclic, "cold")
            let cExit = AppendBlock(ir, cyclic, "exit")
            let cx = unsafe { LLVMGetParam(cyclic, 0u32) }
            ir.SetInsertPoint(cEntry)
            let _ = ir.CreateCondBr(ir.CreateICmp(LLVMIntPredicate.EQ, cx, ir.GetInt64(0)), cCold, cLoop)
            ir.SetInsertPoint(cCold)
            let _ = ir.CreateCall(coldRaise, ArenaCGType.GetCodeGenFunctionType(ctx,
                unsafe { LLVMVoidTypeInContext(ctx.raw) }), ArrayList<LLVMValueRef>())
            let _ = ir.CreateUnreachable()
            ir.SetInsertPoint(cLoop)
            let cRes = ir.CreateCall(helper, fnTy, ArrayList<LLVMValueRef>([cx]))
            let _ = ir.CreateCondBr(ir.CreateICmp(LLVMIntPredicate.NE, cRes, ir.GetInt64(0)), cLoop, cExit)
            ir.SetInsertPoint(cExit)
            let _ = ir.CreateRet(cRes)

            // Before helper has a body: dispatcher sees helper as declaration -> no inlinehint yet,
            // while outerBr still gets !prof from the 2-step cold-check diamond!
            let _ = OutlineColdRaiseBlocks(module, dispatcher)
            @Expect(LLVMGetInstructionMetadata(ctx, outerBr, "prof").isSome(), true)
            @Expect(HasAttributeAtIndex(dispatcher, UInt32.Max, "inlinehint"), false)

            // Define helper body later in module and run HintColdExitDispatchers
            let hEntry = AppendBlock(ir, helper, "entry")
            ir.SetInsertPoint(hEntry)
            let _ = ir.CreateRet(unsafe { LLVMGetParam(helper, 0u32) })

            HintColdExitDispatchers(module.GetLLVMModule().getOrThrow().raw)
            @Expect(HasAttributeAtIndex(dispatcher, UInt32.Max, "inlinehint"), true)
            @Expect(HasAttributeAtIndex(cyclic, UInt32.Max, "inlinehint"), false)
            let _ = VerifiedIR(module)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func inProcessBackendPromotesCjDerefAndStripsBeforeGCStatepoint(): Unit {
        let b = CGFixture("inprocess_cj_deref")
        let module = NewModule(b.pkg)
        let objPath = "/tmp/cjcj_test_cj_deref_promote.o"
        try (ir = IRBuilder2(module)) {
            let (initOk, initErr) = InitInProcessLLVMBackend(["backend", "--cangjie-pipeline"])
            @Assert(initOk, true)
            let _ = initErr

            let ctx = ir.GetLLVMContext()
            let ref = ArenaCGType.GetRefType(ctx)
            let i64Ty = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            let fnTy = ArenaCGType.GetCodeGenFunctionType(ctx, i64Ty, ArrayList<LLVMTypeRef>([ref, i64Ty]))
            let fn = module.GetOrInsertFunction("hoist_via_cj_deref", fnTy)
            SetCangjieGC(fn)
            AddAlignParamAttribute(fn, 0u32, 8u64)
            AddDereferenceableParamAttribute(fn, 0u32, 32u64)

            let entry = AppendBlock(ir, fn, "entry")
            let loopBB = AppendBlock(ir, fn, "loop")
            let condBB = AppendBlock(ir, fn, "cond")
            let exitBB = AppendBlock(ir, fn, "exit")
            let base = unsafe { LLVMGetParam(fn, 0u32) }
            let n = unsafe { LLVMGetParam(fn, 1u32) }

            ir.SetInsertPoint(entry)
            let fieldSlot = ir.GetPayloadFromObject(base)
            let child = ir.CallGCReadRef(base, fieldSlot)
            let bytesVal = unsafe { LLVMConstInt(i64Ty, 32u64, 0) }
            LLVMSetInstructionMetadata(ctx, child, "cj.deref", LLVMCreateMDTuple(ctx, LLVMValueToMetadata(bytesVal)))
            let _ = ir.CreateBr(loopBB)

            ir.SetInsertPoint(loopBB)
            let iv = ir.CreatePHI(i64Ty, name: "iv")
            let acc = ir.CreatePHI(i64Ty, name: "acc")
            let check = ir.CreateICmp(LLVMIntPredicate.SLT, iv, n)
            let _ = ir.CreateCondBr(check, condBB, exitBB)

            ir.SetInsertPoint(condBB)
            let childPayload = ir.GetPayloadFromObject(child)
            let v = ir.CreateLoad(i64Ty, childPayload, name: "v")
            let nextAcc = unsafe { LLVMBuildAdd(ir.GetBuilder().raw, acc, v, EMPTY_CSTRING) }
            let nextIv = unsafe { LLVMBuildAdd(ir.GetBuilder().raw, iv, ir.GetInt64(1), EMPTY_CSTRING) }
            let _ = ir.CreateBr(loopBB)

            ir.AddIncoming(iv, ArrayList<LLVMValueRef>([ir.GetInt64(0), nextIv]),
                ArrayList<LLVMBasicBlockRef>([entry, condBB]))
            ir.AddIncoming(acc, ArrayList<LLVMValueRef>([ir.GetInt64(0), nextAcc]),
                ArrayList<LLVMBasicBlockRef>([entry, condBB]))

            ir.SetInsertPoint(exitBB)
            let _ = ir.CreateRet(acc)

            let _ = VerifiedIR(module)
            let cfg = InProcessBackendConfig()
            cfg.passes = "default<O2>"
            cfg.triple = "x86_64-unknown-linux-gnu"
            cfg.cpu = "x86-64"
            cfg.cgOptLevel = 2
            cfg.verifyOut = true
            let (ok, err) = CompileModuleToObjectInProcess(module.GetLLVMModule().getOrThrow(), cfg, objPath)
            @Assert(ok, true)
            let _ = err
            @Expect(exists(objPath), true)
        } finally {
            if (exists(objPath)) { remove(objPath) }
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }
}
