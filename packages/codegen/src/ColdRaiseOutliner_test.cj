package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{Attribute, DebugLocation, ExprKind, Position}
import cjcj::option.{ArchType, GlobalOptions, OptimizationLevel, TripleInfo}
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
public class ColdNoReturnSignatureTest {
    @TestCase
    public func coversAllColdNoReturnSignatureCases(): Unit {
        let context = CGFixture("cold_raise_outliner")
        let nothing: ArenaTypeRef = context.GetNothingType()
        let unit: ArenaTypeRef = context.GetUnitTy()
        @Expect(IsColdNoReturnSignature(true, false, Some(nothing)), true)
        @Expect(IsColdNoReturnSignature(false, false, Some(nothing)), false)
        @Expect(IsColdNoReturnSignature(true, true, Some(nothing)), false)
        @Expect(IsColdNoReturnSignature(true, false, Some(unit)), false)
        @Expect(IsColdNoReturnSignature(true, false, None), false)
    }

    @TestCase
    public func marksNothingReturningNoInlineNonForeignFunctionColdAndNoreturn(): Unit {
        let builder = CGFixture("cold_noreturn_signature")
        let pkg = builder.pkg
        let function = builder.CreateFunction(
            builder.GetFuncTy(ArrayList<ArenaTypeRef>(), builder.GetNothingType()),
            "throws", packageName: pkg.name)
        function.EnableAttr(Attribute.NO_INLINE)
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        let module = CGModule(SubCHIRPackage(1), TestCodeGenContext(FrozenPackage(pkg), options, false, DiagnosticEngine()))
        try {
            let rawFunction = module.GetOrInsertCGFunction(function).GetRawFunction()
            @Expect(HasAttributeAtIndex(rawFunction, UInt32.Max, "noreturn"), true)
            @Expect(HasAttributeAtIndex(rawFunction, UInt32.Max, "cold"), true)
        } finally {
            module.Clear()
        }
    }
}

@Test
public class ColdRaiseOutlinerTest {
    private func NewModule(builder: ArenaCGDeclarations, level!: OptimizationLevel = OptimizationLevel.O2,
        debug!: Bool = false): CGModule {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.optimizationLevel = level
        options.enableCompileDebug = debug
        let diag = DiagnosticEngine()
        let data = builder.pkg
        let context = unsafe { LLVMContextCreate() }
        return CGModule(SubCHIRPackage(1), TestCodeGenContext(FrozenPackage(data), options, false, diag),
            llvmContext: LLVMContextHandle(context))
    }

    private func MakeType(result: LLVMTypeRef, params: Array<LLVMTypeRef>): LLVMTypeRef {
        var functionType = LLVMNullType()
        try (storage = LibC.malloc<LLVMTypeRef>(count: params.size + 1).asResource()) {
            for (i in 0..params.size) {
                unsafe { (storage.value + i).write(params[i]) }
            }
            functionType = unsafe { LLVMFunctionType(result, storage.value, UInt32(params.size), 0) }
        }
        return functionType
    }

    private func AppendBlock(ir: IRBuilder2, function: LLVMValueRef, name: String): LLVMBasicBlockRef {
        var block = LLVMNullBasicBlock()
        try (cname = unsafe { LibC.mallocCString(name) }.asResource()) {
            block = unsafe { LLVMAppendBasicBlockInContext(ir.GetLLVMContext().raw, function, cname.value) }
        }
        return block
    }

    private func HasEnumFnAttr(function: LLVMValueRef, attr: String): Bool {
        var kind = 0u32
        try (cname = unsafe { LibC.mallocCString(attr) }.asResource()) {
            kind = unsafe { LLVMGetEnumAttributeKindForName(cname.value, UIntNative(attr.size)) }
        }
        return !unsafe { LLVMGetEnumAttributeAtIndex(function, 0xFFFF_FFFFu32, kind) }.isNull()
    }

    // Callees of every call/invoke in the function, in block order.
    private func Callees(function: LLVMValueRef): ArrayList<LLVMValueRef> {
        let result = ArrayList<LLVMValueRef>()
        var block = unsafe { LLVMGetFirstBasicBlock(function) }
        while (!block.isNull()) {
            var inst = unsafe { LLVMGetFirstInstruction(block) }
            while (!inst.isNull()) {
                let opcode = unsafe { LLVMGetInstructionOpcode(inst) }
                if (opcode == 45i32 || opcode == 5i32) {
                    result.add(unsafe { LLVMGetCalledValue(inst) })
                }
                inst = unsafe { LLVMGetNextInstruction(inst) }
            }
            block = unsafe { LLVMGetNextBasicBlock(block) }
        }
        return result
    }

    private func CountInvokes(function: LLVMValueRef): Int64 {
        var count: Int64 = 0
        var block = unsafe { LLVMGetFirstBasicBlock(function) }
        while (!block.isNull()) {
            let terminator = unsafe { LLVMGetBasicBlockTerminator(block) }
            if (!terminator.isNull() && unsafe { LLVMGetInstructionOpcode(terminator) } == 5i32) {
                count++
            }
            block = unsafe { LLVMGetNextBasicBlock(block) }
        }
        return count
    }

    private func NameOf(value: LLVMValueRef): String {
        return LLVMCStringToString(unsafe { LLVMGetValueName(value) }) ?? ""
    }

    // fn(index: i64): i64 { if (index == 0) { throw E(ctor(ctor(index))) } return index }
    private func EmitCheckedAccessor(ir: IRBuilder2, module: CGModule, name: String,
        landingPad!: Bool): LLVMValueRef {
        let llvmContext = ir.GetLLVMContext().raw
        let i64 = unsafe { LLVMInt64TypeInContext(llvmContext) }
        let ref = unsafe { LLVMPointerType(LLVMInt8TypeInContext(llvmContext), 1u32) }
        let voidType = unsafe { LLVMVoidTypeInContext(llvmContext) }
        let ctor = module.GetOrInsertFunction("cold.raise.test.ctor", MakeType(ref, [i64]))
        let throwFn = module.GetOrInsertFunction("cold.raise.test.cj.throw.exception", MakeType(voidType, [ref]))
        let function = module.GetOrInsertFunction(name, MakeType(i64, [i64]))
        SetCangjieGC(function)
        module.SetExceptionIntrinsicPersonality(function)
        let entry = AppendBlock(ir, function, "entry")
        let cold = AppendBlock(ir, function, "cold")
        let hot = AppendBlock(ir, function, "hot")
        let index = unsafe { LLVMGetParam(function, 0u32) }
        ir.SetInsertPoint(entry)
        let isBad = ir.CreateICmp(LLVMIntPredicate.EQ, index, ir.GetInt64(0))
        let _ = ir.CreateCondBr(isBad, cold, hot)
        ir.SetInsertPoint(hot)
        let _ = ir.CreateRet(index)
        ir.SetInsertPoint(cold)
        if (landingPad) {
            let pad = AppendBlock(ir, function, "catch")
            try (scope = CodeGenUnwindBlockScope(module, pad)) {
                let first = ir.CreateCallOrInvoke(ctor, ArrayList<LLVMValueRef>([index]))
                let _ = ir.CreateCallOrInvoke(ctor, ArrayList<LLVMValueRef>([index]))
                let _ = ir.CreateCallOrInvoke(throwFn, ArrayList<LLVMValueRef>([first]))
            }
            let _ = ir.CreateUnreachable()
            ir.SetInsertPoint(pad)
            let landing = ir.CreateLandingPad(0u32)
            ir.AddLandingPadCatchAllClause(landing)
            let _ = ir.CreateRet(ir.GetInt64(-1))
        } else {
            try (scope = CodeGenUnwindBlockScope(module, LLVMNullBasicBlock())) {
                let first = ir.CreateCallOrInvoke(ctor, ArrayList<LLVMValueRef>([index]))
                let _ = ir.CreateCallOrInvoke(ctor, ArrayList<LLVMValueRef>([index]))
                let _ = ir.CreateCallOrInvoke(throwFn, ArrayList<LLVMValueRef>([first]))
            }
            let _ = ir.CreateUnreachable()
        }
        return function
    }

    @TestCase
    public func keepsOneBirthClearForReferenceStructs(): Unit {
        let module = NewModule(CGFixture("cold_raise_outliner"))
        try (ir = IRBuilder2(module)) {
            let ctx = ir.GetLLVMContext()
            let record = GetOrCreateNamedStructType(ctx, "View")
            SetStructTypeBody(record, ArrayList<LLVMTypeRef>([ArenaCGType.GetRefType(ctx),
                unsafe { LLVMInt64TypeInContext(ctx.raw) }]))
            let fn = module.GetOrInsertFunction("birth", MakeType(unsafe { LLVMVoidTypeInContext(ctx.raw) }, []))
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let _ = ir.CreateEntryAlloca(record, name: "view")
            let observable = ir.CreateEntryAlloca(record, name: "observable")
            unsafe { LLVMSetVolatile(LLVMGetNextInstruction(observable), 1) }
            let _ = ir.CreateEntryAlloca(ArenaCGType.GetRefType(ctx), name: "root")
            ir.CreateRetVoid()
            CGFunction.AddZeroInitForStructWithRefField(module, fn)
            @Assert(module.Verify())
            let text = module.GetLLVMModule().getOrThrow().PrintToString()
            @Expect(text.split("call void @llvm.cj.memset").size - 1, 2)
            @Expect(text.contains("store %View zeroinitializer"), false)
            @Expect(text.contains("store volatile %View zeroinitializer"))
            @Expect(text.contains("store ptr addrspace(1) null, ptr %root"))
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func skipsSecondOutlineInsideColdFunction(): Unit {
        let module = NewModule(CGFixture("cold_raise_outliner"))
        try (ir = IRBuilder2(module)) {
            let fn = EmitCheckedAccessor(ir, module, "already.cold", landingPad: false)
            AddFnAttr(fn, "cold")
            AddFnAttr(fn, "noinline")
            @Expect(OutlineColdRaiseBlocks(module, fn), 0)
            @Expect(Callees(fn).size, 3)
            @Expect(module.Verify())
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func weightsRaiseEdgesAndPreservesExistingProfile(): Unit {
        let module = NewModule(CGFixture("cold_raise_outliner"))
        try (ir = IRBuilder2(module)) {
            let ctx = ir.GetLLVMContext()
            for (profiled in [false, true]) {
                let fn = EmitCheckedAccessor(ir, module, "guard.${profiled}", landingPad: false)
                let branch = unsafe { LLVMGetBasicBlockTerminator(LLVMGetEntryBasicBlock(fn)) }
                if (profiled) { ir.AttachColdBranchWeights(branch, false) }
                @Assert(OutlineColdRaiseBlocks(module, fn), 1)
                let expected = if (profiled) { module.GetCGContext().GetColdFalseBranchWeightsMD() }
                    else { module.GetCGContext().GetColdTrueBranchWeightsMD() }
                let profile = LLVMGetInstructionMetadata(ctx, branch, "prof")
                @Assert(profile.isSome())
                @Expect(profile.getOrThrow().toUIntNative(), LLVMMetadataToValue(ctx, expected).toUIntNative())
            }
            let invoke = EmitCheckedAccessor(ir, module, "caught", landingPad: true)
            @Expect(OutlineColdRaiseBlocks(module, invoke), 0)
            let branch = unsafe { LLVMGetBasicBlockTerminator(LLVMGetEntryBasicBlock(invoke)) }
            @Expect(LLVMGetInstructionMetadata(ctx, branch, "prof").isNone())
            @Expect(module.Verify())
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func weightsOutlinedThrowBeforeExitCleanup(): Unit {
        let module = NewModule(CGFixture("cold_raise_outliner"))
        try (ir = IRBuilder2(module)) {
            let ctx = ir.GetLLVMContext()
            let i64 = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            let helper = module.GetOrInsertFunction("raise", MakeType(unsafe { LLVMVoidTypeInContext(ctx.raw) }, []))
            AddFnAttr(helper, "cold")
            AddFnAttr(helper, "noreturn")
            let fn = module.GetOrInsertFunction("checked", MakeType(i64, [i64]))
            let entry = AppendBlock(ir, fn, "entry")
            let normal = AppendBlock(ir, fn, "normal")
            let failure = AppendBlock(ir, fn, "failure")
            let index = unsafe { LLVMGetParam(fn, 0u32) }
            ir.SetInsertPoint(entry)
            let valid = ir.CreateICmp(LLVMIntPredicate.SGE, index, ir.GetInt64(0))
            let branch = ir.CreateCondBr(valid, normal, failure)
            ir.SetInsertPoint(normal)
            ir.CreateRet(index)
            ir.SetInsertPoint(failure)
            ir.CreateCall(helper, unsafe { LLVMGlobalGetValueType(helper) }, ArrayList<LLVMValueRef>())
            ir.CreateRet(ir.GetInt64(0))
            @Expect(OutlineColdRaiseBlocks(module, fn), 0)
            @Assert(module.Verify())
            let profile = LLVMGetInstructionMetadata(ctx, branch, "prof")
            @Assert(profile.isSome())
            let expected = LLVMMetadataToValue(ctx, module.GetCGContext().GetColdFalseBranchWeightsMD())
            @Expect(profile.getOrThrow().toUIntNative(), expected.toUIntNative())
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func outlinesBoundsCheckRaiseIntoColdNoinlineHelper(): Unit {
        let builder = CGFixture("cold_raise_outliner")
        let module = NewModule(builder)
        try (ir = IRBuilder2(module)) {
            let function = EmitCheckedAccessor(ir, module, "cold.raise.test.accessor", landingPad: false)
            @Expect(OutlineColdRaiseBlocksUnchecked(module, function), 1)
            let callees = Callees(function)
            @Expect(callees.size, 1)
            let helper = callees[0]
            @Expect(NameOf(helper), "cold.raise.test.accessor.cold.raise.0")
            @Expect(HasEnumFnAttr(helper, "cold"), true)
            @Expect(HasEnumFnAttr(helper, "noinline"), true)
            @Expect(HasEnumFnAttr(helper, "noreturn"), true)
            @Expect(HasEnumFnAttr(helper, "optsize"), true)
            @Expect(HasEnumFnAttr(helper, "minsize"), true)
            // The index is the only live-in; the helper owns ctor + ctor + throw.
            @Expect(unsafe { LLVMCountParams(helper) }, 1u32)
            @Expect(Callees(helper).size, 3)
            // No line info in this module: like the IRBuilder `.cold.` helpers the
            // helper has no DISubprogram and its instructions carry no !dbg.
            @Expect(unsafe { LLVMGetSubprogram(helper) }.isNull(), true)
            @Expect(unsafe { LLVMGetSubprogram(function) }.isNull(), true)
            @Expect(unsafe { LLVMCountBasicBlocks(function) }, 3u32)
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func keepsRaiseInsideTryWithItsUnwindEdge(): Unit {
        let builder = CGFixture("cold_raise_outliner")
        let module = NewModule(builder)
        try (ir = IRBuilder2(module)) {
            let function = EmitCheckedAccessor(ir, module, "cold.raise.test.guarded", landingPad: true)
            let invokesBefore = CountInvokes(function)
            @Expect(invokesBefore >= 1, true)
            @Expect(OutlineColdRaiseBlocksUnchecked(module, function), 0)
            @Expect(CountInvokes(function), invokesBefore)
            for (callee in Callees(function)) {
                @Expect(NameOf(callee).contains(".cold.raise."), false)
            }
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func hintsSingleUseStructReturnWithLiteralArgument(): Unit {
        let module = NewModule(CGFixture("cold_raise_outliner"))
        try (ir = IRBuilder2(module)) {
            let context = ir.GetLLVMContext().raw
            let i64 = unsafe { LLVMInt64TypeInContext(context) }
            let record = MakeNamedRecordType(context, "hint.pair", ArrayList<LLVMTypeRef>([i64, i64]))
            let ptr = unsafe { LLVMPointerType(record, 0u32) }
            let voidType = unsafe { LLVMVoidTypeInContext(context) }
            let signature = MakeType(voidType, [ptr, i64])
            let callees = ArrayList<LLVMValueRef>()
            for (name in ["literal", "dynamic", "shared", "noinline", "forwarded"]) {
                let callee = module.GetOrInsertFunction("hint." + name, signature)
                AddSRetAttribute(callee, record)
                if (name == "noinline") { AddFnAttr(callee, "noinline") }
                ir.SetInsertPoint(ir.CreateEntryBasicBlock(callee, "entry"))
                let out = unsafe { LLVMGetParam(callee, 0u32) }
                let value = unsafe { LLVMGetParam(callee, 1u32) }
                let _ = ir.CreateStore(value, ir.CreateStructGEP(record, out, 0u32))
                let _ = ir.CreateStore(value, ir.CreateStructGEP(record, out, 1u32))
                ir.CreateRetVoid()
                callees.add(callee)
            }
            let caller = module.GetOrInsertFunction("hint.caller", signature)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(caller, "entry"))
            let slot = ir.CreateEntryAlloca(record)
            let literal = unsafe { LLVMConstInt(i64, 8u64, 0) }
            let parameter = unsafe { LLVMGetParam(caller, 1u32) }
            let forwarded = unsafe { LLVMGetParam(caller, 0u32) }
            for ((callee, dest, arg) in [(callees[0], slot, literal), (callees[1], slot, parameter),
                (callees[2], slot, literal), (callees[2], slot, literal), (callees[3], slot, literal),
                (callees[4], forwarded, literal)]) {
                let call = ir.CreateCall(callee, signature, ArrayList<LLVMValueRef>([dest, arg]))
                AddSRetAttribute(call, record)
            }
            ir.CreateRetVoid()

            HintSingleUseStructReturns(module.GetLLVMModule().getOrThrow().raw)
            @Expect(HasAttributeAtIndex(callees[0], UInt32.Max, "inlinehint"), true)
            for (i in 1..callees.size) {
                @Expect(HasAttributeAtIndex(callees[i], UInt32.Max, "inlinehint"), false)
            }
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func hintsAccessorWhoseOnlyCallsAreColdExits(): Unit {
        let builder = CGFixture("cold_raise_outliner")
        let module = NewModule(builder)
        try (ir = IRBuilder2(module)) {
            let function = EmitCheckedAccessor(ir, module, "cold.raise.test.hinted", landingPad: false)
            @Expect(OutlineColdRaiseBlocksUnchecked(module, function), 1)
            @Expect(HasEnumFnAttr(function, "inlinehint"), false)
            @Expect(MarkColdExitAccessorInlineHint(function), true)
            @Expect(HasEnumFnAttr(function, "inlinehint"), true)
            // Idempotent, and the IR itself is unchanged.
            @Expect(MarkColdExitAccessorInlineHint(function), false)
            @Expect(unsafe { LLVMCountBasicBlocks(function) }, 3u32)
            @Expect(module.Verify(), true)

            let pinned = EmitCheckedAccessor(ir, module, "cold.raise.test.pinned", landingPad: false)
            AddFnAttr(pinned, "noinline")
            @Expect(MarkColdExitAccessorInlineHint(pinned), false)
            @Expect(HasEnumFnAttr(pinned, "inlinehint"), false)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func doesNotHintFunctionsWithInvokesOnTheHotPath(): Unit {
        let builder = CGFixture("cold_raise_outliner")
        let module = NewModule(builder)
        try (ir = IRBuilder2(module)) {
            let function = EmitCheckedAccessor(ir, module, "cold.raise.test.unhinted", landingPad: true)
            @Expect(MarkColdExitAccessorInlineHint(function), false)
            @Expect(HasEnumFnAttr(function, "inlinehint"), false)
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    // The hot count includes the guard, branch, ctpop, fillers, and return.
    private func EmitGuardedLeaf(ir: IRBuilder2, module: CGModule, name: String, hotInsts: Int64): LLVMValueRef {
        let context = ir.GetLLVMContext().raw
        let i64 = unsafe { LLVMInt64TypeInContext(context) }
        let ref = unsafe { LLVMPointerType(LLVMInt8TypeInContext(context), 1u32) }
        @Assert(unsafe { LLVMPointerTypeIsOpaque(ref) } != 0)
        let popcount = ir.GetOrInsertIntrinsicDeclaration("llvm.ctpop", ArrayList<LLVMTypeRef>([i64]))
        let function = module.GetOrInsertFunction(name, MakeType(i64, [i64, ref]))
        let entry = AppendBlock(ir, function, "entry")
        let cold = AppendBlock(ir, function, "cold")
        let hot = AppendBlock(ir, function, "hot")
        let index = unsafe { LLVMGetParam(function, 0u32) }
        let receiver = unsafe { LLVMGetParam(function, 1u32) }
        ir.SetInsertPoint(entry)
        let isBad = ir.CreateICmp(LLVMIntPredicate.EQ, receiver, unsafe { LLVMConstNull(ref) })
        let _ = ir.CreateCondBr(isBad, cold, hot)
        ir.SetInsertPoint(cold)
        let _ = ir.CreateUnreachable()
        ir.SetInsertPoint(hot)
        let count = ir.CreateCallOrInvoke(popcount, ArrayList<LLVMValueRef>([index]))
        for (filler in 4..hotInsts) {
            let _ = ir.CreateICmp(LLVMIntPredicate.EQ, index, ir.GetInt64(filler))
        }
        let _ = ir.CreateRet(count)
        return function
    }

    @TestCase
    public func opaquePointerHintStopsAtTheHotInstructionCap(): Unit {
        let builder = CGFixture("cold_raise_outliner")
        let module = NewModule(builder)
        try (ir = IRBuilder2(module)) {
            let atCap = EmitGuardedLeaf(ir, module, "cold.raise.test.at.cap", ColdExitHintMaxHotInsts())
            @Expect(OutlineColdRaiseBlocks(module, atCap), 0)
            @Expect(HasEnumFnAttr(atCap, "inlinehint"), true)

            let overCap = EmitGuardedLeaf(ir, module, "cold.raise.test.over.cap", ColdExitHintMaxHotInsts() + 1)
            @Expect(OutlineColdRaiseBlocks(module, overCap), 0)
            @Expect(HasEnumFnAttr(overCap, "inlinehint"), false)
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func opaquePointerOutliningAndHintAreDisabledAtO0AndWithDebug(): Unit {
        for ((level, debug) in [(OptimizationLevel.O0, false), (OptimizationLevel.O2, true)]) {
            let builder = CGFixture("cold_raise_outliner")
            let module = NewModule(builder, level: level, debug: debug)
            try (ir = IRBuilder2(module)) {
                let atCap = EmitGuardedLeaf(ir, module, "cold.raise.test.disabled.hint", ColdExitHintMaxHotInsts())
                let raise = EmitCheckedAccessor(ir, module, "cold.raise.test.disabled.outline", landingPad: false)
                @Expect(OutlineColdRaiseBlocks(module, atCap), 0)
                @Expect(HasEnumFnAttr(atCap, "inlinehint"), false)
                @Expect(OutlineColdRaiseBlocks(module, raise), 0)
                @Expect(Callees(raise).size, 3)
                module.FinalizeDebugInfo()
                @Expect(module.Verify(), true)
            } finally {
                module.Clear()
                module.GetCGContext().GetCGPkgContext().Clear()
            }
        }
    }

    private func MakeNamedRecordType(context: LLVMContextRef, name: String, fieldTypes: ArrayList<LLVMTypeRef>): LLVMTypeRef {
        var recordTy = LLVMNullType()
        try (cname = unsafe { LibC.mallocCString(name) }.asResource()) {
            recordTy = unsafe { LLVMStructCreateNamed(context, cname.value) }
        }
        SetStructTypeBody(recordTy, fieldTypes)
        return recordTy
    }

    // Emits a function with a single cold raise block (3 calls + unreachable) that consumes `coldLiveIns`.
    private func EmitGuardedColdRaiseWithLiveIns(ir: IRBuilder2, module: CGModule, name: String,
        paramTypes: Array<LLVMTypeRef>, guardParamIdx: UInt32,
        buildColdConsumer: (LLVMValueRef, LLVMBasicBlockRef, LLVMValueRef, LLVMValueRef) -> Unit): LLVMValueRef {
        let llvmContext = ir.GetLLVMContext().raw
        let i64 = unsafe { LLVMInt64TypeInContext(llvmContext) }
        let ref = unsafe { LLVMPointerType(LLVMInt8TypeInContext(llvmContext), 1u32) }
        let voidType = unsafe { LLVMVoidTypeInContext(llvmContext) }
        let ctor = module.GetOrInsertFunction("cold.raise.test.ctor", MakeType(ref, [i64]))
        let throwFn = module.GetOrInsertFunction("cold.raise.test.cj.throw.exception", MakeType(voidType, [ref]))
        let function = module.GetOrInsertFunction(name, MakeType(i64, paramTypes))
        SetCangjieGC(function)
        module.SetExceptionIntrinsicPersonality(function)
        let entry = AppendBlock(ir, function, "entry")
        let cold = AppendBlock(ir, function, "cold")
        let hot = AppendBlock(ir, function, "hot")
        let guardVal = unsafe { LLVMGetParam(function, guardParamIdx) }
        ir.SetInsertPoint(entry)
        let isBad = ir.CreateICmp(LLVMIntPredicate.EQ, guardVal, ir.GetInt64(0))
        let _ = ir.CreateCondBr(isBad, cold, hot)
        ir.SetInsertPoint(hot)
        let _ = ir.CreateRet(guardVal)
        ir.SetInsertPoint(cold)
        try (scope = CodeGenUnwindBlockScope(module, LLVMNullBasicBlock())) {
            buildColdConsumer(function, entry, ctor, throwFn)
        }
        let _ = ir.CreateUnreachable()
        return function
    }

    private func EmitColdRaiseReadingEntryAlloca(ir: IRBuilder2, module: CGModule, name: String,
        initialize: (LLVMValueRef) -> Unit): (LLVMValueRef, LLVMValueRef) {
        let i64 = unsafe { LLVMInt64TypeInContext(ir.GetLLVMContext().raw) }
        let loadRef = Array<LLVMValueRef>(1, repeat: LLVMNullValue())
        let function = EmitGuardedColdRaiseWithLiveIns(ir, module, name, [i64], 0u32, { fn, entry, ctor, throwFn =>
            let cold = ir.GetInsertBlock()
            ir.SetInsertPointBefore(unsafe { LLVMGetBasicBlockTerminator(entry) })
            let slot = ir.CreateEntryAlloca(i64)
            let allocaBlock = unsafe { LLVMGetInstructionParent(slot) }
            ir.SetInsertPointBefore(unsafe { LLVMGetBasicBlockTerminator(allocaBlock) })
            initialize(slot)
            ir.SetInsertPoint(cold)
            let load = ir.CreateLoad(i64, slot)
            loadRef[0] = load
            let _ = ir.CreateCallOrInvoke(ctor, ArrayList<LLVMValueRef>([unsafe { LLVMGetParam(fn, 0u32) }]))
            let exception = ir.CreateCallOrInvoke(ctor, ArrayList<LLVMValueRef>([load]))
            let _ = ir.CreateCallOrInvoke(throwFn, ArrayList<LLVMValueRef>([exception]))
        })
        return (function, loadRef[0])
    }

    @TestCase
    public func replaysEntryZeroStoreOnNonRefAlloca(): Unit {
        let module = NewModule(CGFixture("cold_raise_outliner"))
        try (ir = IRBuilder2(module)) {
            let zero = ir.GetInt64(0)
            let (function, load) = EmitColdRaiseReadingEntryAlloca(ir, module, "cold.raise.test.zero.store", { slot =>
                let _ = ir.CreateStore(zero, slot)
            })
            let original = unsafe { LLVMGetOperand(load, 0u32) }
            @Assert(OutlineColdRaiseBlocksUnchecked(module, function), 1)
            let helper = Callees(function)[0]
            let fresh = unsafe { LLVMGetOperand(load, 0u32) }
            @Expect(fresh.toUIntNative() != original.toUIntNative())
            @Expect(unsafe { LLVMGetInstructionParent(fresh) }.toUIntNative(),
                unsafe { LLVMGetEntryBasicBlock(helper) }.toUIntNative())
            let store = unsafe { LLVMGetNextInstruction(fresh) }
            @Assert(unsafe { LLVMGetInstructionOpcode(store) }, 28i32)
            @Expect(unsafe { LLVMGetOperand(store, 0u32) }.toUIntNative(), zero.toUIntNative())
            @Expect(unsafe { LLVMGetOperand(store, 1u32) }.toUIntNative(), fresh.toUIntNative())
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func allowsEntryLifetimeMarkersOnRecreatedAlloca(): Unit {
        let module = NewModule(CGFixture("cold_raise_outliner"))
        try (ir = IRBuilder2(module)) {
            let (function, _) = EmitColdRaiseReadingEntryAlloca(ir, module, "cold.raise.test.lifetime", { slot =>
                let types = ArrayList<LLVMTypeRef>([unsafe { LLVMTypeOf(slot) }])
                let args = ArrayList<LLVMValueRef>([slot])
                let _ = ir.CreateIntrinsicCallNoInvoke("llvm.lifetime.start", types, args)
                let _ = ir.CreateIntrinsicCallNoInvoke("llvm.lifetime.end", types, args)
                let _ = ir.CreateIntrinsicCallNoInvoke("llvm.lifetime.start", types, args)
                let _ = ir.CreateStore(ir.GetInt64(0), slot)
            })
            @Expect(OutlineColdRaiseBlocksUnchecked(module, function), 1)
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func replaysEntryZeroMemsetWithItsOriginalLength(): Unit {
        let module = NewModule(CGFixture("cold_raise_outliner"))
        try (ir = IRBuilder2(module)) {
            let zeroByte = unsafe { LLVMConstNull(LLVMInt8TypeInContext(ir.GetLLVMContext().raw)) }
            let length = ir.GetInt64(1)
            let (function, load) = EmitColdRaiseReadingEntryAlloca(ir, module, "cold.raise.test.zero.memset", { slot =>
                let _ = ir.CreateMemSet(slot, zeroByte, length)
            })
            let originalMemset = Callees(function)[0]
            @Assert(OutlineColdRaiseBlocksUnchecked(module, function), 1)
            let helper = Callees(function)[1]
            let fresh = unsafe { LLVMGetOperand(load, 0u32) }
            let memset = unsafe { LLVMGetNextInstruction(fresh) }
            @Assert(!unsafe { LLVMIsACallInst(memset) }.isNull())
            @Expect(unsafe { LLVMGetCalledValue(memset) }.toUIntNative(), originalMemset.toUIntNative())
            @Expect(unsafe { LLVMGetOperand(memset, 0u32) }.toUIntNative(), fresh.toUIntNative())
            @Expect(unsafe { LLVMGetOperand(memset, 1u32) }.toUIntNative(), zeroByte.toUIntNative())
            @Expect(unsafe { LLVMGetOperand(memset, 2u32) }.toUIntNative(), length.toUIntNative())
            @Expect(unsafe { LLVMGetInstructionParent(memset) }.toUIntNative(),
                unsafe { LLVMGetEntryBasicBlock(helper) }.toUIntNative())
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func leavesNonZeroMemsetAndPartialStoreInParent(): Unit {
        let module = NewModule(CGFixture("cold_raise_outliner"))
        try (ir = IRBuilder2(module)) {
            let i8 = unsafe { LLVMInt8TypeInContext(ir.GetLLVMContext().raw) }
            let (memsetParent, _) = EmitColdRaiseReadingEntryAlloca(ir, module, "cold.raise.test.nonzero.memset", { slot =>
                let _ = ir.CreateMemSet(slot, unsafe { LLVMConstInt(i8, 1u64, 0) }, ir.GetInt64(8))
            })
            @Expect(OutlineColdRaiseBlocksUnchecked(module, memsetParent), 0)
            let (storeParent, _) = EmitColdRaiseReadingEntryAlloca(ir, module, "cold.raise.test.partial.store", { slot =>
                let _ = ir.CreateStore(unsafe { LLVMConstNull(i8) }, slot)
            })
            @Expect(OutlineColdRaiseBlocksUnchecked(module, storeParent), 0)
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func outlinesThirteenCallStringBuilderRaiseWithOpaquePointers(): Unit {
        let builder = CGFixture("cold_raise_outliner")
        let module = NewModule(builder)
        try (ir = IRBuilder2(module)) {
            let context = ir.GetLLVMContext().raw
            let i64 = unsafe { LLVMInt64TypeInContext(context) }
            let ref = unsafe { LLVMPointerType(LLVMInt8TypeInContext(context), 1u32) }
            let refSlot = unsafe { LLVMPointerType(ref, 0u32) }
            let voidType = unsafe { LLVMVoidTypeInContext(context) }
            @Assert(unsafe { LLVMPointerTypeIsOpaque(ref) } != 0)
            let slotType = MakeNamedRecordType(context, "cold.raise.test.builder.slot", ArrayList<LLVMTypeRef>([ref]))
            let append = module.GetOrInsertFunction("StringBuilder.append", MakeType(voidType, [ref, ref]))
            let toString = module.GetOrInsertFunction("StringBuilder.toString", MakeType(ref, [ref]))
            let newException = module.GetOrInsertFunction("Exception.init", MakeType(ref, [ref]))
            let throwCallRef = Array<LLVMValueRef>(1, repeat: LLVMNullValue())
            let function = EmitGuardedColdRaiseWithLiveIns(ir, module, "cold.raise.test.string.builder",
                [i64, ref, refSlot], 0u32, { fn, entry, newBuilder, throwFn =>
                    let index = unsafe { LLVMGetParam(fn, 0u32) }
                    let prefix = unsafe { LLVMGetParam(fn, 1u32) }
                    let suffixSlot = unsafe { LLVMGetParam(fn, 2u32) }
                    let cold = ir.GetInsertBlock()
                    ir.SetInsertPointBefore(unsafe { LLVMGetBasicBlockTerminator(entry) })
                    let slot = ir.CreateEntryAlloca(slotType)
                    let suffix = ir.CreateLoad(ref, suffixSlot)
                    ir.SetInsertPoint(cold)
                    let buffer = ir.CreateCallOrInvoke(newBuilder, ArrayList<LLVMValueRef>([index]))
                    let field = ir.CreateStructGEP(slotType, slot, 0u32)
                    let _ = ir.CreateStore(buffer, field)
                    let receiver = ir.CreateLoad(ref, field)
                    for (part in [prefix, suffix, prefix, suffix, prefix, suffix, prefix, suffix, prefix]) {
                        let _ = ir.CreateCallOrInvoke(append, ArrayList<LLVMValueRef>([receiver, part]))
                    }
                    let message = ir.CreateCallOrInvoke(toString, ArrayList<LLVMValueRef>([receiver]))
                    let exception = ir.CreateCallOrInvoke(newException, ArrayList<LLVMValueRef>([message]))
                    throwCallRef[0] = ir.CreateCallOrInvoke(throwFn, ArrayList<LLVMValueRef>([exception]))
                })
            let throwCall = throwCallRef[0]
            let chirFn = builder.CreateFunction(builder.GetFuncTy(ArrayList<ArenaTypeRef>(), builder.GetUnitTy()),
                "stringBuilderRaise")
            let position = Position(42u32, 7u32)
            let location = DebugLocation("cold_raise.cj", 1u32, position, position)
            chirFn.SetDebugLocation(location)
            let di = module.GetDIBuilder().getOrThrow()
            di.SetSubprogram(chirFn, function)
            let cold = unsafe { LLVMGetInstructionParent(throwCall) }
            let throwLoc = di.CreateDILoc(cold, location, ExprKind.APPLY, Some(chirFn))
            @Assert(!throwLoc.isNull())
            unsafe { LLVMInstructionSetDebugLoc(throwCall, throwLoc) }
            let originalCalls = Callees(function)
            @Assert(originalCalls.size, 13)
            @Assert(OutlineColdRaiseBlocks(module, function), 1)
            @Expect(HasEnumFnAttr(function, "inlinehint"), true)
            let parentCalls = Callees(function)
            @Assert(parentCalls.size, 1)
            let helper = parentCalls[0]
            @Expect(NameOf(helper), "cold.raise.test.string.builder.cold.raise.0")
            @Expect(HasEnumFnAttr(helper, "cold"), true)
            @Expect(HasEnumFnAttr(helper, "noinline"), true)
            @Expect(HasEnumFnAttr(helper, "noreturn"), true)
            @Expect(HasEnumFnAttr(helper, "optsize"), true)
            @Expect(HasEnumFnAttr(helper, "minsize"), true)
            @Expect(unsafe { LLVMCountParams(helper) }, 3u32)
            let helperScope = unsafe { LLVMGetSubprogram(helper) }
            @Assert(!helperScope.isNull())
            let outlinedLoc = unsafe { LLVMInstructionGetDebugLoc(throwCall) }
            @Assert(!outlinedLoc.isNull())
            @Expect(unsafe { LLVMDILocationGetLine(outlinedLoc) }, 42u32)
            @Expect(unsafe { LLVMDILocationGetColumn(outlinedLoc) }, 7u32)
            let helperCalls = Callees(helper).toArray().filter({ callee =>
                !NameOf(callee).startsWith("llvm.cj.memset")
            }).toArray()
            @Assert(helperCalls.size, originalCalls.size)
            for (i in 0..originalCalls.size) {
                @Expect(helperCalls[i].toUIntNative(), originalCalls[i].toUIntNative())
            }
            di.FinalizeSubProgram(function)
            module.FinalizeDebugInfo()
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func skipsOutliningWhenColdBlockUsesRecordMutNonInt8GCParam(): Unit {
        let builder = CGFixture("cold_raise_outliner")
        let module = NewModule(builder)
        try (ir = IRBuilder2(module)) {
            let llvmContext = ir.GetLLVMContext().raw
            let i64 = unsafe { LLVMInt64TypeInContext(llvmContext) }
            let i8As1 = unsafe { LLVMPointerType(LLVMInt8TypeInContext(llvmContext), 1u32) }
            let recordTy = MakeNamedRecordType(llvmContext, "record.std.time:DateTimeParser", ArrayList<LLVMTypeRef>([i64]))
            let recordAs1 = unsafe { LLVMPointerType(recordTy, 1u32) }
            let readRecord = module.GetOrInsertFunction("cold.raise.test.read.record.as1", MakeType(i64, [recordAs1]))
            let function = EmitGuardedColdRaiseWithLiveIns(ir, module, "cold.raise.test.record.mut.this",
                [recordAs1, i8As1, i64], 2u32, { fn, _, ctor, throwFn =>
                    let thisParam = unsafe { LLVMGetParam(fn, 0u32) }
                    let fieldVal = ir.CreateCallOrInvoke(readRecord, ArrayList<LLVMValueRef>([thisParam]))
                    let exc = ir.CreateCallOrInvoke(ctor, ArrayList<LLVMValueRef>([fieldVal]))
                    let _ = ir.CreateCallOrInvoke(throwFn, ArrayList<LLVMValueRef>([exc]))
                })
            AddFnStringAttr(function, STRUCT_MUT_FUNC_ATTR)
            // Helper functions do not carry `record_mut`, so passing `%record addrspace(1)*`
            // would violate CJIRVerifier ("The gc pointer parameter should be i8 addrspace(1)*").
            @Expect(OutlineColdRaiseBlocksUnchecked(module, function), 0)
            for (callee in Callees(function)) {
                @Expect(NameOf(callee).contains(".cold.raise."), false)
            }
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func skipsOutliningWhenColdBlockUsesRecordMutInt8ThisParam(): Unit {
        let builder = CGFixture("cold_raise_outliner")
        let module = NewModule(builder)
        try (ir = IRBuilder2(module)) {
            let llvmContext = ir.GetLLVMContext().raw
            let i64 = unsafe { LLVMInt64TypeInContext(llvmContext) }
            let i8As1 = unsafe { LLVMPointerType(LLVMInt8TypeInContext(llvmContext), 1u32) }
            @Assert(unsafe { LLVMPointerTypeIsOpaque(i8As1) } != 0)
            let consumeRef = module.GetOrInsertFunction("cold.raise.test.consume.ref", MakeType(i64, [i8As1]))
            let function = EmitGuardedColdRaiseWithLiveIns(ir, module, "cold.raise.test.record.mut.generic.this",
                [i8As1, i8As1, i64], 2u32, { fn, _, ctor, throwFn =>
                    // Param 0 of a `record_mut` function is the derived `this` pointer, not a base pointer.
                    let thisParam = unsafe { LLVMGetParam(fn, 0u32) }
                    let v = ir.CreateCallOrInvoke(consumeRef, ArrayList<LLVMValueRef>([thisParam]))
                    let exc = ir.CreateCallOrInvoke(ctor, ArrayList<LLVMValueRef>([v]))
                    let _ = ir.CreateCallOrInvoke(throwFn, ArrayList<LLVMValueRef>([exc]))
                })
            AddFnStringAttr(function, STRUCT_MUT_FUNC_ATTR)
            @Expect(OutlineColdRaiseBlocksUnchecked(module, function), 0)
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func skipsOutliningWhenColdBlockUsesNonInt8GCLoadOrCall(): Unit {
        let builder = CGFixture("cold_raise_outliner")
        let module = NewModule(builder)
        try (ir = IRBuilder2(module)) {
            let llvmContext = ir.GetLLVMContext().raw
            let i64 = unsafe { LLVMInt64TypeInContext(llvmContext) }
            let recordTy = MakeNamedRecordType(llvmContext, "record.cold.raise:NonInt8Holder", ArrayList<LLVMTypeRef>([i64]))
            let recordAs1 = unsafe { LLVMPointerType(recordTy, 1u32) }
            let recordAs1Slot = unsafe { LLVMPointerType(recordAs1, 0u32) }
            let produceRecordAs1 = module.GetOrInsertFunction("cold.raise.test.produce.record.as1", MakeType(recordAs1, [i64]))
            let consumeRecordAs1 = module.GetOrInsertFunction("cold.raise.test.consume.record.as1", MakeType(i64, [recordAs1]))

            let callProduced = EmitGuardedColdRaiseWithLiveIns(ir, module, "cold.raise.test.nonint8.call",
                [i64], 0u32, { fn, entry, ctor, throwFn =>
                    let idx = unsafe { LLVMGetParam(fn, 0u32) }
                    let coldBlock = ir.GetInsertBlock()
                    let entryTerm = unsafe { LLVMGetBasicBlockTerminator(entry) }
                    ir.SetInsertPointBefore(entryTerm)
                    let nonInt8FromCall = ir.CreateCallOrInvoke(produceRecordAs1, ArrayList<LLVMValueRef>([idx]))
                    ir.SetInsertPoint(coldBlock)
                    let v = ir.CreateCallOrInvoke(consumeRecordAs1, ArrayList<LLVMValueRef>([nonInt8FromCall]))
                    let exc = ir.CreateCallOrInvoke(ctor, ArrayList<LLVMValueRef>([v]))
                    let _ = ir.CreateCallOrInvoke(throwFn, ArrayList<LLVMValueRef>([exc]))
                })
            @Expect(OutlineColdRaiseBlocksUnchecked(module, callProduced), 0)

            let loadProduced = EmitGuardedColdRaiseWithLiveIns(ir, module, "cold.raise.test.nonint8.load",
                [recordAs1Slot, i64], 1u32, { fn, entry, ctor, throwFn =>
                    let slot = unsafe { LLVMGetParam(fn, 0u32) }
                    let coldBlock = ir.GetInsertBlock()
                    let entryTerm = unsafe { LLVMGetBasicBlockTerminator(entry) }
                    ir.SetInsertPointBefore(entryTerm)
                    let nonInt8FromLoad = ir.CreateLoad(recordAs1, slot)
                    ir.SetInsertPoint(coldBlock)
                    let v = ir.CreateCallOrInvoke(consumeRecordAs1, ArrayList<LLVMValueRef>([nonInt8FromLoad]))
                    let exc = ir.CreateCallOrInvoke(ctor, ArrayList<LLVMValueRef>([v]))
                    let _ = ir.CreateCallOrInvoke(throwFn, ArrayList<LLVMValueRef>([exc]))
                })
            @Expect(OutlineColdRaiseBlocksUnchecked(module, loadProduced), 0)
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func skipsOutliningWhenColdBlockUsesSRetOrByValArg(): Unit {
        let builder = CGFixture("cold_raise_outliner")
        let module = NewModule(builder)
        try (ir = IRBuilder2(module)) {
            let llvmContext = ir.GetLLVMContext().raw
            let i64 = unsafe { LLVMInt64TypeInContext(llvmContext) }
            let ref = unsafe { LLVMPointerType(LLVMInt8TypeInContext(llvmContext), 1u32) }
            let voidType = unsafe { LLVMVoidTypeInContext(llvmContext) }
            let recordTy = MakeNamedRecordType(llvmContext, "record.cold.raise:AbiSlot", ArrayList<LLVMTypeRef>([i64]))
            let recordAs0 = unsafe { LLVMPointerType(recordTy, 0u32) }
            let readAs0 = module.GetOrInsertFunction("cold.raise.test.read.record.as0", MakeType(i64, [recordAs0]))
            let ctor = module.GetOrInsertFunction("cold.raise.test.ctor", MakeType(ref, [i64]))
            let throwFn = module.GetOrInsertFunction("cold.raise.test.cj.throw.exception", MakeType(voidType, [ref]))

            // sret functions must return void in valid LLVM IR.
            let sretFn = module.GetOrInsertFunction("cold.raise.test.sret.livein", MakeType(voidType, [recordAs0, i64]))
            SetCangjieGC(sretFn)
            module.SetExceptionIntrinsicPersonality(sretFn)
            AddNoAliasAttribute(sretFn)
            AddSRetAttribute(sretFn, recordTy)
            let sretEntry = AppendBlock(ir, sretFn, "entry")
            let sretCold = AppendBlock(ir, sretFn, "cold")
            let sretHot = AppendBlock(ir, sretFn, "hot")
            let sretArg = unsafe { LLVMGetParam(sretFn, 0u32) }
            let sretGuard = unsafe { LLVMGetParam(sretFn, 1u32) }
            ir.SetInsertPoint(sretEntry)
            let sretBad = ir.CreateICmp(LLVMIntPredicate.EQ, sretGuard, ir.GetInt64(0))
            let _ = ir.CreateCondBr(sretBad, sretCold, sretHot)
            ir.SetInsertPoint(sretHot)
            let _ = ir.CreateRetVoid()
            ir.SetInsertPoint(sretCold)
            try (scope = CodeGenUnwindBlockScope(module, LLVMNullBasicBlock())) {
                let v = ir.CreateCallOrInvoke(readAs0, ArrayList<LLVMValueRef>([sretArg]))
                let exc = ir.CreateCallOrInvoke(ctor, ArrayList<LLVMValueRef>([v]))
                let _ = ir.CreateCallOrInvoke(throwFn, ArrayList<LLVMValueRef>([exc]))
            }
            let _ = ir.CreateUnreachable()
            @Expect(OutlineColdRaiseBlocksUnchecked(module, sretFn), 0)

            let byValFn = EmitGuardedColdRaiseWithLiveIns(ir, module, "cold.raise.test.byval.livein",
                [recordAs0, i64], 1u32, { fn, _, ctorFn, throwCallFn =>
                    let byValArg = unsafe { LLVMGetParam(fn, 0u32) }
                    let v = ir.CreateCallOrInvoke(readAs0, ArrayList<LLVMValueRef>([byValArg]))
                    let exc = ir.CreateCallOrInvoke(ctorFn, ArrayList<LLVMValueRef>([v]))
                    let _ = ir.CreateCallOrInvoke(throwCallFn, ArrayList<LLVMValueRef>([exc]))
                })
            AddByValAttribute(byValFn, 0u32, recordTy)
            @Expect(OutlineColdRaiseBlocksUnchecked(module, byValFn), 0)
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func preservesOutliningForInt8GCBasePtrAndAddrSpace0Args(): Unit {
        let builder = CGFixture("cold_raise_outliner")
        let module = NewModule(builder)
        try (ir = IRBuilder2(module)) {
            let llvmContext = ir.GetLLVMContext().raw
            let i64 = unsafe { LLVMInt64TypeInContext(llvmContext) }
            let i8As1 = unsafe { LLVMPointerType(LLVMInt8TypeInContext(llvmContext), 1u32) }
            let i8As1Slot = unsafe { LLVMPointerType(i8As1, 0u32) }
            let recordTy = MakeNamedRecordType(llvmContext, "record.cold.raise:Forwarded", ArrayList<LLVMTypeRef>([i8As1, i64]))
            let recordAs0 = unsafe { LLVMPointerType(recordTy, 0u32) }
            let recordAs1 = unsafe { LLVMPointerType(recordTy, 1u32) }
            let produceI8As1 = module.GetOrInsertFunction("cold.raise.test.produce.i8.as1", MakeType(i8As1, [i64]))
            let consumeAll = module.GetOrInsertFunction("cold.raise.test.consume.all",
                MakeType(i64, [i8As1, recordAs0, i8As1, i8As1]))

            let function = EmitGuardedColdRaiseWithLiveIns(ir, module, "cold.raise.test.valid.liveins",
                [i8As1, recordAs0, i8As1Slot, i64], 3u32, { fn, entry, ctor, throwFn =>
                    let baseArg = unsafe { LLVMGetParam(fn, 0u32) }
                    let recArg = unsafe { LLVMGetParam(fn, 1u32) }
                    let refSlot = unsafe { LLVMGetParam(fn, 2u32) }
                    let idx = unsafe { LLVMGetParam(fn, 3u32) }
                    let coldBlock = ir.GetInsertBlock()
                    let entryTerm = unsafe { LLVMGetBasicBlockTerminator(entry) }
                    ir.SetInsertPointBefore(entryTerm)
                    let fromCall = ir.CreateCallOrInvoke(produceI8As1, ArrayList<LLVMValueRef>([idx]))
                    let fromLoad = ir.CreateLoad(i8As1, refSlot)
                    ir.SetInsertPoint(coldBlock)
                    let v = ir.CreateCallOrInvoke(consumeAll, ArrayList<LLVMValueRef>([baseArg, recArg, fromCall, fromLoad]))
                    let exc = ir.CreateCallOrInvoke(ctor, ArrayList<LLVMValueRef>([v]))
                    let _ = ir.CreateCallOrInvoke(throwFn, ArrayList<LLVMValueRef>([exc]))
                })
            AddParamAttr(function, 1u32, "noalias")
            @Expect(OutlineColdRaiseBlocksUnchecked(module, function), 1)
            let callees = Callees(function)
            @Expect(callees.size, 2)
            let helper = callees[1]
            @Expect(NameOf(helper), "cold.raise.test.valid.liveins.cold.raise.0")
            @Expect(unsafe { LLVMCountParams(helper) }, 4u32)
            // Forwarded addrspace(0) struct pointer preserves its `noalias` parameter attribute.
            @Expect(HasAttributeAtIndex(helper, 2u32, "noalias"), true)

            // A `record_mut` function whose cold block uses only the `i8 addrspace(1)*`
            // base pointer (not `this`) still outlines cleanly.
            let consumeRef = module.GetOrInsertFunction("cold.raise.test.consume.bp", MakeType(i64, [i8As1]))
            let mutUsingBaseOnly = EmitGuardedColdRaiseWithLiveIns(ir, module, "cold.raise.test.record.mut.base.only",
                [recordAs1, i8As1, i64], 2u32, { fn, _, ctor, throwFn =>
                    let basePtr = unsafe { LLVMGetParam(fn, 1u32) }
                    let v = ir.CreateCallOrInvoke(consumeRef, ArrayList<LLVMValueRef>([basePtr]))
                    let exc = ir.CreateCallOrInvoke(ctor, ArrayList<LLVMValueRef>([v]))
                    let _ = ir.CreateCallOrInvoke(throwFn, ArrayList<LLVMValueRef>([exc]))
                })
            AddFnStringAttr(mutUsingBaseOnly, STRUCT_MUT_FUNC_ATTR)
            @Expect(OutlineColdRaiseBlocksUnchecked(module, mutUsingBaseOnly), 1)
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func skipsRecordMutSRetThisAtParamOneAndAllowsBasePtrAtParamTwo(): Unit {
        let builder = CGFixture("cold_raise_outliner")
        let module = NewModule(builder)
        try (ir = IRBuilder2(module)) {
            let llvmContext = ir.GetLLVMContext().raw
            let i64 = unsafe { LLVMInt64TypeInContext(llvmContext) }
            let i8As1 = unsafe { LLVMPointerType(LLVMInt8TypeInContext(llvmContext), 1u32) }
            let voidType = unsafe { LLVMVoidTypeInContext(llvmContext) }
            let retTy = MakeNamedRecordType(llvmContext, "record.cold.raise:MutSRet", ArrayList<LLVMTypeRef>([i64]))
            let retAs0 = unsafe { LLVMPointerType(retTy, 0u32) }
            let consumeRef = module.GetOrInsertFunction("cold.raise.test.sret.mut.consume", MakeType(i64, [i8As1]))
            let ctor = module.GetOrInsertFunction("cold.raise.test.ctor", MakeType(i8As1, [i64]))
            let throwFn = module.GetOrInsertFunction("cold.raise.test.cj.throw.exception", MakeType(voidType, [i8As1]))

            let buildSRetMut = { name: String, liveInParamIdx: UInt32 =>
                let fn = module.GetOrInsertFunction(name, MakeType(voidType, [retAs0, i8As1, i8As1, i64]))
                SetCangjieGC(fn)
                module.SetExceptionIntrinsicPersonality(fn)
                AddFnStringAttr(fn, STRUCT_MUT_FUNC_ATTR)
                AddNoAliasAttribute(fn)
                AddSRetAttribute(fn, retTy)
                let entry = AppendBlock(ir, fn, "entry")
                let cold = AppendBlock(ir, fn, "cold")
                let hot = AppendBlock(ir, fn, "hot")
                let guardVal = unsafe { LLVMGetParam(fn, 3u32) }
                ir.SetInsertPoint(entry)
                let isBad = ir.CreateICmp(LLVMIntPredicate.EQ, guardVal, ir.GetInt64(0))
                let _ = ir.CreateCondBr(isBad, cold, hot)
                ir.SetInsertPoint(hot)
                let _ = ir.CreateRetVoid()
                ir.SetInsertPoint(cold)
                try (scope = CodeGenUnwindBlockScope(module, LLVMNullBasicBlock())) {
                    let arg = unsafe { LLVMGetParam(fn, liveInParamIdx) }
                    let v = ir.CreateCallOrInvoke(consumeRef, ArrayList<LLVMValueRef>([arg]))
                    let exc = ir.CreateCallOrInvoke(ctor, ArrayList<LLVMValueRef>([v]))
                    let _ = ir.CreateCallOrInvoke(throwFn, ArrayList<LLVMValueRef>([exc]))
                }
                let _ = ir.CreateUnreachable()
                return fn
            }

            // With `sret` at param 0, `record_mut` `this` sits at param 1 and must not be outlined.
            let usesThis = buildSRetMut("cold.raise.test.record.mut.sret.this", 1u32)
            @Expect(OutlineColdRaiseBlocksUnchecked(module, usesThis), 0)

            // Param 2 is the canonical `i8 addrspace(1)*` base pointer and still outlines.
            let usesBase = buildSRetMut("cold.raise.test.record.mut.sret.base", 2u32)
            @Expect(OutlineColdRaiseBlocksUnchecked(module, usesBase), 1)
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func doesNotPropagateNoAliasFromDisallowedOrNonCangjieGCParent(): Unit {
        let builder = CGFixture("cold_raise_outliner")
        let module = NewModule(builder)
        try (ir = IRBuilder2(module)) {
            let llvmContext = ir.GetLLVMContext().raw
            let i64 = unsafe { LLVMInt64TypeInContext(llvmContext) }
            let i8As1 = unsafe { LLVMPointerType(LLVMInt8TypeInContext(llvmContext), 1u32) }
            let voidType = unsafe { LLVMVoidTypeInContext(llvmContext) }
            let recordTy = MakeNamedRecordType(llvmContext, "record.cold.raise:NoAliasGate", ArrayList<LLVMTypeRef>([i64]))
            let recordAs0 = unsafe { LLVMPointerType(recordTy, 0u32) }
            let readAs0 = module.GetOrInsertFunction("cold.raise.test.noalias.gate.read", MakeType(i64, [recordAs0]))
            let ctor = module.GetOrInsertFunction("cold.raise.test.ctor", MakeType(i8As1, [i64]))
            let throwFn = module.GetOrInsertFunction("cold.raise.test.cj.throw.exception", MakeType(voidType, [i8As1]))

            // Parent with `cfunc` must not propagate `noalias` to helper.
            let cfuncParent = EmitGuardedColdRaiseWithLiveIns(ir, module, "cold.raise.test.cfunc.noalias",
                [recordAs0, i64], 1u32, { fn, _, ctorFn, throwCallFn =>
                    let recArg = unsafe { LLVMGetParam(fn, 0u32) }
                    let v = ir.CreateCallOrInvoke(readAs0, ArrayList<LLVMValueRef>([recArg]))
                    let exc = ir.CreateCallOrInvoke(ctorFn, ArrayList<LLVMValueRef>([v]))
                    let _ = ir.CreateCallOrInvoke(throwCallFn, ArrayList<LLVMValueRef>([exc]))
                })
            AddFnStringAttr(cfuncParent, CFUNC_ATTR)
            AddParamAttr(cfuncParent, 0u32, "noalias")
            @Expect(OutlineColdRaiseBlocksUnchecked(module, cfuncParent), 1)
            let cfuncHelper = Callees(cfuncParent)[0]
            @Expect(HasAttributeAtIndex(cfuncHelper, 1u32, "noalias"), false)

            // Parent with `c2cj` must not propagate `noalias` to helper.
            let c2cjParent = EmitGuardedColdRaiseWithLiveIns(ir, module, "cold.raise.test.c2cj.noalias",
                [recordAs0, i64], 1u32, { fn, _, ctorFn, throwCallFn =>
                    let recArg = unsafe { LLVMGetParam(fn, 0u32) }
                    let v = ir.CreateCallOrInvoke(readAs0, ArrayList<LLVMValueRef>([recArg]))
                    let exc = ir.CreateCallOrInvoke(ctorFn, ArrayList<LLVMValueRef>([v]))
                    let _ = ir.CreateCallOrInvoke(throwCallFn, ArrayList<LLVMValueRef>([exc]))
                })
            AddFnStringAttr(c2cjParent, C2CJ_ATTR)
            AddParamAttr(c2cjParent, 0u32, "noalias")
            @Expect(OutlineColdRaiseBlocksUnchecked(module, c2cjParent), 1)
            let c2cjHelper = Callees(c2cjParent)[0]
            @Expect(HasAttributeAtIndex(c2cjHelper, 1u32, "noalias"), false)

            // Parent without `gc "cangjie"` must not propagate `noalias` to helper.
            let noGCParent = module.GetOrInsertFunction("cold.raise.test.nogc.noalias", MakeType(i64, [recordAs0, i64]))
            module.SetExceptionIntrinsicPersonality(noGCParent)
            AddParamAttr(noGCParent, 0u32, "noalias")
            let entry = AppendBlock(ir, noGCParent, "entry")
            let cold = AppendBlock(ir, noGCParent, "cold")
            let hot = AppendBlock(ir, noGCParent, "hot")
            let recArg = unsafe { LLVMGetParam(noGCParent, 0u32) }
            let guardVal = unsafe { LLVMGetParam(noGCParent, 1u32) }
            ir.SetInsertPoint(entry)
            let isBad = ir.CreateICmp(LLVMIntPredicate.EQ, guardVal, ir.GetInt64(0))
            let _ = ir.CreateCondBr(isBad, cold, hot)
            ir.SetInsertPoint(hot)
            let _ = ir.CreateRet(guardVal)
            ir.SetInsertPoint(cold)
            try (scope = CodeGenUnwindBlockScope(module, LLVMNullBasicBlock())) {
                let v = ir.CreateCallOrInvoke(readAs0, ArrayList<LLVMValueRef>([recArg]))
                let exc = ir.CreateCallOrInvoke(ctor, ArrayList<LLVMValueRef>([v]))
                let _ = ir.CreateCallOrInvoke(throwFn, ArrayList<LLVMValueRef>([exc]))
            }
            let _ = ir.CreateUnreachable()
            @Expect(OutlineColdRaiseBlocksUnchecked(module, noGCParent), 1)
            let noGCHelper = Callees(noGCParent)[0]
            @Expect(HasAttributeAtIndex(noGCHelper, 1u32, "noalias"), false)
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func doesNotAddNoAliasToPlainAddrSpace0Arg(): Unit {
        let builder = CGFixture("cold_raise_outliner")
        let module = NewModule(builder)
        try (ir = IRBuilder2(module)) {
            let llvmContext = ir.GetLLVMContext().raw
            let i64 = unsafe { LLVMInt64TypeInContext(llvmContext) }
            let recordTy = MakeNamedRecordType(llvmContext, "record.cold.raise:PlainAs0", ArrayList<LLVMTypeRef>([i64]))
            let recordAs0 = unsafe { LLVMPointerType(recordTy, 0u32) }
            let readAs0 = module.GetOrInsertFunction("cold.raise.test.plain.as0.read", MakeType(i64, [recordAs0]))

            let function = EmitGuardedColdRaiseWithLiveIns(ir, module, "cold.raise.test.plain.as0.parent",
                [recordAs0, i64], 1u32, { fn, _, ctor, throwFn =>
                    let recArg = unsafe { LLVMGetParam(fn, 0u32) }
                    let v = ir.CreateCallOrInvoke(readAs0, ArrayList<LLVMValueRef>([recArg]))
                    let exc = ir.CreateCallOrInvoke(ctor, ArrayList<LLVMValueRef>([v]))
                    let _ = ir.CreateCallOrInvoke(throwFn, ArrayList<LLVMValueRef>([exc]))
                })
            @Expect(OutlineColdRaiseBlocksUnchecked(module, function), 1)
            let helper = Callees(function)[0]
            @Expect(unsafe { LLVMCountParams(helper) }, 1u32)
            @Expect(HasAttributeAtIndex(helper, 1u32, "noalias"), false)
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func forwardsAggregateTypeOnOpaqueAddrSpace0Param(): Unit {
        let module = NewModule(CGFixture("cold_raise_outliner"))
        try (ir = IRBuilder2(module)) {
            let context = ir.GetLLVMContext().raw
            let i64 = unsafe { LLVMInt64TypeInContext(context) }
            let recordName = "record.cold.raise:OpaqueForwarded"
            let record = MakeNamedRecordType(context, recordName, ArrayList<LLVMTypeRef>([i64]))
            let ptr = unsafe { LLVMPointerType(record, 0u32) }
            @Assert(unsafe { LLVMPointerTypeIsOpaque(ptr) } != 0)
            let read = module.GetOrInsertFunction("cold.raise.test.aggregate.read", MakeType(i64, [ptr]))
            let parent = EmitGuardedColdRaiseWithLiveIns(ir, module, "cold.raise.test.aggregate.parent",
                [i64, ptr], 0u32, { fn, _, ctor, throwFn =>
                    let arg = unsafe { LLVMGetParam(fn, 1u32) }
                    let field = ir.CreateCallOrInvoke(read, ArrayList<LLVMValueRef>([arg]))
                    let exception = ir.CreateCallOrInvoke(ctor, ArrayList<LLVMValueRef>([field]))
                    let _ = ir.CreateCallOrInvoke(throwFn, ArrayList<LLVMValueRef>([exception]))
                })
            AddAggregateParamAttribute(parent, 1u32, record)
            @Assert(GetCJParamLayout(parent, 1u32).map({ ty => ty.toUIntNative() }), Some(record.toUIntNative()))
            @Expect(!HasAttributeAtIndex(parent, 2u32, "cj-agg-type"))
            @Assert(OutlineColdRaiseBlocksUnchecked(module, parent), 1)
            let helper = Callees(parent)[0]
            @Assert(unsafe { LLVMCountParams(helper) }, 1u32)
            @Expect(GetCJParamLayout(helper, 0u32).map({ ty => ty.toUIntNative() }), Some(record.toUIntNative()))
            @Expect(!HasAttributeAtIndex(helper, 1u32, "cj-agg-type"))
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func handlesNonZeroIndexByValAndMixedScalarWithAddrSpace0LiveIns(): Unit {
        let builder = CGFixture("cold_raise_outliner")
        let module = NewModule(builder)
        try (ir = IRBuilder2(module)) {
            let llvmContext = ir.GetLLVMContext().raw
            let i64 = unsafe { LLVMInt64TypeInContext(llvmContext) }
            let f64 = unsafe { LLVMDoubleTypeInContext(llvmContext) }
            let recordTy = MakeNamedRecordType(llvmContext, "record.cold.raise:MixedAbi", ArrayList<LLVMTypeRef>([i64]))
            let recordAs0 = unsafe { LLVMPointerType(recordTy, 0u32) }
            let readAs0 = module.GetOrInsertFunction("cold.raise.test.mixed.read.as0", MakeType(i64, [recordAs0]))
            let consumeMixed = module.GetOrInsertFunction("cold.raise.test.mixed.consume",
                MakeType(i64, [f64, i64, recordAs0, recordAs0]))

            // `byval` at non-zero param index 1 verifies `attrIdx = paramIdx + 1` lookup.
            let byValNonZero = EmitGuardedColdRaiseWithLiveIns(ir, module, "cold.raise.test.byval.param1",
                [i64, recordAs0], 0u32, { fn, _, ctor, throwFn =>
                    let byValArg = unsafe { LLVMGetParam(fn, 1u32) }
                    let v = ir.CreateCallOrInvoke(readAs0, ArrayList<LLVMValueRef>([byValArg]))
                    let exc = ir.CreateCallOrInvoke(ctor, ArrayList<LLVMValueRef>([v]))
                    let _ = ir.CreateCallOrInvoke(throwFn, ArrayList<LLVMValueRef>([exc]))
                })
            AddByValAttribute(byValNonZero, 1u32, recordTy)
            @Expect(OutlineColdRaiseBlocksUnchecked(module, byValNonZero), 0)

            // Mix scalar (`double`, `i64`) and AS0 (`noalias` + plain) arguments as live-ins;
            // non-pointer scalars must never be queried for pointer address space or tagged `noalias`.
            let mixed = EmitGuardedColdRaiseWithLiveIns(ir, module, "cold.raise.test.mixed.scalar.as0",
                [f64, i64, recordAs0, recordAs0], 1u32, { fn, _, ctor, throwFn =>
                    let dblArg = unsafe { LLVMGetParam(fn, 0u32) }
                    let intArg = unsafe { LLVMGetParam(fn, 1u32) }
                    let noAliasRec = unsafe { LLVMGetParam(fn, 2u32) }
                    let plainRec = unsafe { LLVMGetParam(fn, 3u32) }
                    let v = ir.CreateCallOrInvoke(consumeMixed,
                        ArrayList<LLVMValueRef>([dblArg, intArg, noAliasRec, plainRec]))
                    let exc = ir.CreateCallOrInvoke(ctor, ArrayList<LLVMValueRef>([v]))
                    let _ = ir.CreateCallOrInvoke(throwFn, ArrayList<LLVMValueRef>([exc]))
                })
            AddParamAttr(mixed, 2u32, "noalias")
            @Expect(OutlineColdRaiseBlocksUnchecked(module, mixed), 1)
            let helper = Callees(mixed)[0]
            @Expect(unsafe { LLVMCountParams(helper) }, 4u32)
            @Expect(HasAttributeAtIndex(helper, 1u32, "noalias"), false)
            @Expect(HasAttributeAtIndex(helper, 2u32, "noalias"), false)
            @Expect(HasAttributeAtIndex(helper, 3u32, "noalias"), true)
            @Expect(HasAttributeAtIndex(helper, 4u32, "noalias"), false)
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func deduplicatesIdenticalColdRaiseHelpersAcrossCallers(): Unit {
        let module = NewModule(CGFixture("cold_raise_outliner"))
        try (ir = IRBuilder2(module)) {
            let context = ir.GetLLVMContext().raw
            let i64 = unsafe { LLVMInt64TypeInContext(context) }
            let helperFn = module.GetOrInsertFunction("cold.raise.test.dedup.shared", MakeType(i64, [i64]))
            let otherFn = module.GetOrInsertFunction("cold.raise.test.dedup.distinct", MakeType(i64, [i64]))
            let p1 = EmitGuardedColdRaiseWithLiveIns(ir, module, "cold.raise.test.dedup.caller1",
                [i64], 0u32, { fn, _, ctor, throwFn =>
                    let arg = unsafe { LLVMGetParam(fn, 0u32) }
                    let v = ir.CreateCallOrInvoke(helperFn, ArrayList<LLVMValueRef>([arg]))
                    let exc = ir.CreateCallOrInvoke(ctor, ArrayList<LLVMValueRef>([v]))
                    let _ = ir.CreateCallOrInvoke(throwFn, ArrayList<LLVMValueRef>([exc]))
                })
            let p2 = EmitGuardedColdRaiseWithLiveIns(ir, module, "cold.raise.test.dedup.caller2",
                [i64], 0u32, { fn, _, ctor, throwFn =>
                    let arg = unsafe { LLVMGetParam(fn, 0u32) }
                    let v = ir.CreateCallOrInvoke(helperFn, ArrayList<LLVMValueRef>([arg]))
                    let exc = ir.CreateCallOrInvoke(ctor, ArrayList<LLVMValueRef>([v]))
                    let _ = ir.CreateCallOrInvoke(throwFn, ArrayList<LLVMValueRef>([exc]))
                })
            let p3 = EmitGuardedColdRaiseWithLiveIns(ir, module, "cold.raise.test.dedup.caller3",
                [i64], 0u32, { fn, _, ctor, throwFn =>
                    let arg = unsafe { LLVMGetParam(fn, 0u32) }
                    let v = ir.CreateCallOrInvoke(otherFn, ArrayList<LLVMValueRef>([arg]))
                    let exc = ir.CreateCallOrInvoke(ctor, ArrayList<LLVMValueRef>([v]))
                    let _ = ir.CreateCallOrInvoke(throwFn, ArrayList<LLVMValueRef>([exc]))
                })
            @Assert(OutlineColdRaiseBlocksUnchecked(module, p1), 1)
            @Assert(OutlineColdRaiseBlocksUnchecked(module, p2), 1)
            @Assert(OutlineColdRaiseBlocksUnchecked(module, p3), 1)
            let h1 = Callees(p1)[0]
            let h2 = Callees(p2)[0]
            let h3 = Callees(p3)[0]
            // Structurally identical callers share one helper; distinct body gets its own.
            @Expect(h1.toUIntNative() == h2.toUIntNative(), true)
            @Expect(h1.toUIntNative() != h3.toUIntNative(), true)
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func deduplicatesIdenticalColdRaiseHelpersWithDebugInfo(): Unit {
        let builder = CGFixture("cold_raise_outliner_di")
        let module = NewModule(builder)
        try (ir = IRBuilder2(module)) {
            let context = ir.GetLLVMContext().raw
            let i64 = unsafe { LLVMInt64TypeInContext(context) }
            let helperFn = module.GetOrInsertFunction("cold.raise.test.di.shared", MakeType(i64, [i64]))
            let throw1Ref = Array<LLVMValueRef>(1, repeat: LLVMNullValue())
            let throw2Ref = Array<LLVMValueRef>(1, repeat: LLVMNullValue())
            let p1 = EmitGuardedColdRaiseWithLiveIns(ir, module, "cold.raise.test.di.caller1",
                [i64], 0u32, { fn, _, ctor, throwFn =>
                    let arg = unsafe { LLVMGetParam(fn, 0u32) }
                    let v = ir.CreateCallOrInvoke(helperFn, ArrayList<LLVMValueRef>([arg]))
                    let exc = ir.CreateCallOrInvoke(ctor, ArrayList<LLVMValueRef>([v]))
                    throw1Ref[0] = ir.CreateCallOrInvoke(throwFn, ArrayList<LLVMValueRef>([exc]))
                })
            let p2 = EmitGuardedColdRaiseWithLiveIns(ir, module, "cold.raise.test.di.caller2",
                [i64], 0u32, { fn, _, ctor, throwFn =>
                    let arg = unsafe { LLVMGetParam(fn, 0u32) }
                    let v = ir.CreateCallOrInvoke(helperFn, ArrayList<LLVMValueRef>([arg]))
                    let exc = ir.CreateCallOrInvoke(ctor, ArrayList<LLVMValueRef>([v]))
                    throw2Ref[0] = ir.CreateCallOrInvoke(throwFn, ArrayList<LLVMValueRef>([exc]))
                })
            let di = module.GetDIBuilder().getOrThrow()
            let fnTy = builder.GetFuncTy(ArrayList<ArenaTypeRef>(), builder.GetUnitTy())
            let chir1 = builder.CreateFunction(fnTy, "diCaller1")
            let loc1 = DebugLocation("cold_raise_di.cj", 1u32, Position(10u32, 3u32), Position(10u32, 3u32))
            chir1.SetDebugLocation(loc1)
            di.SetSubprogram(chir1, p1)
            let dl1 = di.CreateDILoc(unsafe { LLVMGetInstructionParent(throw1Ref[0]) }, loc1, ExprKind.APPLY, Some(chir1))
            @Assert(!dl1.isNull())
            unsafe { LLVMInstructionSetDebugLoc(throw1Ref[0], dl1) }
            di.FinalizeSubProgram(p1)

            let chir2 = builder.CreateFunction(fnTy, "diCaller2")
            let loc2 = DebugLocation("cold_raise_di.cj", 1u32, Position(25u32, 5u32), Position(25u32, 5u32))
            chir2.SetDebugLocation(loc2)
            di.SetSubprogram(chir2, p2)
            let dl2 = di.CreateDILoc(unsafe { LLVMGetInstructionParent(throw2Ref[0]) }, loc2, ExprKind.APPLY, Some(chir2))
            @Assert(!dl2.isNull())
            unsafe { LLVMInstructionSetDebugLoc(throw2Ref[0], dl2) }
            di.FinalizeSubProgram(p2)

            @Assert(OutlineColdRaiseBlocks(module, p1), 1)
            let h1 = Callees(p1)[0]
            @Assert(!unsafe { LLVMGetSubprogram(h1) }.isNull())
            @Assert(OutlineColdRaiseBlocks(module, p2), 1)
            let h2 = Callees(p2)[0]
            @Expect(h1.toUIntNative() == h2.toUIntNative(), true)
            @Expect(unsafe { LLVMGetSubprogram(h1) }.isNull(), true)
            var bb = unsafe { LLVMGetFirstBasicBlock(h1) }
            while (!bb.isNull()) {
                var inst = unsafe { LLVMGetFirstInstruction(bb) }
                while (!inst.isNull()) {
                    @Expect(unsafe { LLVMInstructionGetDebugLoc(inst) }.isNull(), true)
                    inst = unsafe { LLVMGetNextInstruction(inst) }
                }
                bb = unsafe { LLVMGetNextBasicBlock(bb) }
            }
            module.FinalizeDebugInfo()
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func skipsColdRaiseDedupInIncrementalCompilation(): Unit {
        let module = NewModule(CGFixture("cold_raise_outliner_inc"))
        module.GetCGContext().GetCompileOptions().enIncrementalCompilation = true
        try (ir = IRBuilder2(module)) {
            let context = ir.GetLLVMContext().raw
            let i64 = unsafe { LLVMInt64TypeInContext(context) }
            let helperFn = module.GetOrInsertFunction("cold.raise.test.inc.shared", MakeType(i64, [i64]))
            let p1 = EmitGuardedColdRaiseWithLiveIns(ir, module, "cold.raise.test.inc.caller1",
                [i64], 0u32, { fn, _, ctor, throwFn =>
                    let arg = unsafe { LLVMGetParam(fn, 0u32) }
                    let v = ir.CreateCallOrInvoke(helperFn, ArrayList<LLVMValueRef>([arg]))
                    let exc = ir.CreateCallOrInvoke(ctor, ArrayList<LLVMValueRef>([v]))
                    let _ = ir.CreateCallOrInvoke(throwFn, ArrayList<LLVMValueRef>([exc]))
                })
            let p2 = EmitGuardedColdRaiseWithLiveIns(ir, module, "cold.raise.test.inc.caller2",
                [i64], 0u32, { fn, _, ctor, throwFn =>
                    let arg = unsafe { LLVMGetParam(fn, 0u32) }
                    let v = ir.CreateCallOrInvoke(helperFn, ArrayList<LLVMValueRef>([arg]))
                    let exc = ir.CreateCallOrInvoke(ctor, ArrayList<LLVMValueRef>([v]))
                    let _ = ir.CreateCallOrInvoke(throwFn, ArrayList<LLVMValueRef>([exc]))
                })
            @Assert(OutlineColdRaiseBlocksUnchecked(module, p1), 1)
            @Assert(OutlineColdRaiseBlocksUnchecked(module, p2), 1)
            let h1 = Callees(p1)[0]
            let h2 = Callees(p2)[0]
            @Expect(h1.toUIntNative() != h2.toUIntNative(), true)
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func purgesDeletedColdRaiseHelperValuesFromCGContext(): Unit {
        let module = NewModule(CGFixture("cold_raise_outliner_purge"))
        try (ir = IRBuilder2(module)) {
            let context = ir.GetLLVMContext().raw
            let i64 = unsafe { LLVMInt64TypeInContext(context) }
            let helperFn = module.GetOrInsertFunction("cold.raise.test.purge.shared", MakeType(i64, [i64]))
            let trackedInstRef = Array<LLVMValueRef>(1, repeat: LLVMNullValue())
            let p1 = EmitGuardedColdRaiseWithLiveIns(ir, module, "cold.raise.test.purge.caller1",
                [i64], 0u32, { fn, _, ctor, throwFn =>
                    let arg = unsafe { LLVMGetParam(fn, 0u32) }
                    let v = ir.CreateCallOrInvoke(helperFn, ArrayList<LLVMValueRef>([arg]))
                    let exc = ir.CreateCallOrInvoke(ctor, ArrayList<LLVMValueRef>([v]))
                    let _ = ir.CreateCallOrInvoke(throwFn, ArrayList<LLVMValueRef>([exc]))
                })
            let p2 = EmitGuardedColdRaiseWithLiveIns(ir, module, "cold.raise.test.purge.caller2",
                [i64], 0u32, { fn, _, ctor, throwFn =>
                    let arg = unsafe { LLVMGetParam(fn, 0u32) }
                    let v = ir.CreateCallOrInvoke(helperFn, ArrayList<LLVMValueRef>([arg]))
                    let exc = ir.CreateCallOrInvoke(ctor, ArrayList<LLVMValueRef>([v]))
                    trackedInstRef[0] = exc
                    let _ = ir.CreateCallOrInvoke(throwFn, ArrayList<LLVMValueRef>([exc]))
                })
            let cgCtx = module.GetCGContext()
            let trackedInst = trackedInstRef[0]
            cgCtx.SetBasePtr(trackedInst, p2)
            cgCtx.SetBoxedValueMap(trackedInst, p2)
            cgCtx.MarkProvenHeapSlot(trackedInst)
            @Assert(cgCtx.GetBasePtrOf(trackedInst).isSome(), true)
            @Assert(cgCtx.GetOriginalNonRefValOfBoxedValue(trackedInst).isSome(), true)
            @Assert(cgCtx.IsProvenHeapSlot(trackedInst), true)

            @Assert(OutlineColdRaiseBlocksUnchecked(module, p1), 1)
            @Assert(OutlineColdRaiseBlocksUnchecked(module, p2), 1)
            let h1 = Callees(p1)[0]
            let h2 = Callees(p2)[0]
            @Expect(h1.toUIntNative() == h2.toUIntNative(), true)
            // Duplicate helper was deleted; its freed instruction address must not linger in CGContext caches.
            @Expect(cgCtx.GetBasePtrOf(trackedInst).isNone(), true)
            @Expect(cgCtx.GetOriginalNonRefValOfBoxedValue(trackedInst).isNone(), true)
            @Expect(cgCtx.IsProvenHeapSlot(trackedInst), false)
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }
}
