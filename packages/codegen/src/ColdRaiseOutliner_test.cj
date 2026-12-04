package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.*
import cjcj::option.{ArchType, GlobalOptions, TripleInfo}
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
public class ColdRaiseOutlinerTest {
    private func NewModule(builder: CHIRBuilder): CGModule {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        let diag = DiagnosticEngine()
        let data = CHIRData(builder.context, builder.CreatePackage("cold_raise_outliner"))
        return CGModule(SubCHIRPackage(1), TestCodeGenContext(data, options, false, diag))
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
    public func outlinesBoundsCheckRaiseIntoColdNoinlineHelper(): Unit {
        let builder = CHIRBuilder(CHIRContext())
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
        let builder = CHIRBuilder(CHIRContext())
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
    public func onlyNothingReturningNoInlineFunctionsAreColdNoReturn(): Unit {
        let context = CHIRContext()
        let nothing: Type = context.GetNothingType()
        let unit: Type = context.GetUnitTy()
        @Expect(IsColdNoReturnSignature(true, false, Some(nothing)), true)
        @Expect(IsColdNoReturnSignature(false, false, Some(nothing)), false)
        @Expect(IsColdNoReturnSignature(true, true, Some(nothing)), false)
        @Expect(IsColdNoReturnSignature(true, false, Some(unit)), false)
        @Expect(IsColdNoReturnSignature(true, false, None), false)
    }

    @TestCase
    public func hintsAccessorWhoseOnlyCallsAreColdExits(): Unit {
        let builder = CHIRBuilder(CHIRContext())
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
        let builder = CHIRBuilder(CHIRContext())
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

    // A guard into an unreachable cold block, then `hotInsts` hot-path
    // instructions in total: the entry compare and branch, fillers, and the ret.
    private func EmitGuardedLeaf(ir: IRBuilder2, module: CGModule, name: String, hotInsts: Int64): LLVMValueRef {
        let i64 = unsafe { LLVMInt64TypeInContext(ir.GetLLVMContext().raw) }
        let function = module.GetOrInsertFunction(name, MakeType(i64, [i64]))
        let entry = AppendBlock(ir, function, "entry")
        let cold = AppendBlock(ir, function, "cold")
        let hot = AppendBlock(ir, function, "hot")
        let index = unsafe { LLVMGetParam(function, 0u32) }
        ir.SetInsertPoint(entry)
        let isBad = ir.CreateICmp(LLVMIntPredicate.EQ, index, ir.GetInt64(0))
        let _ = ir.CreateCondBr(isBad, cold, hot)
        ir.SetInsertPoint(cold)
        let _ = ir.CreateUnreachable()
        ir.SetInsertPoint(hot)
        var filler: Int64 = 3
        while (filler < hotInsts) {
            let _ = ir.CreateICmp(LLVMIntPredicate.EQ, index, ir.GetInt64(filler))
            filler++
        }
        let _ = ir.CreateRet(index)
        return function
    }

    @TestCase
    public func hintStopsAtTheHotInstructionCap(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let module = NewModule(builder)
        try (ir = IRBuilder2(module)) {
            let atCap = EmitGuardedLeaf(ir, module, "cold.raise.test.at.cap", ColdExitHintMaxHotInsts())
            @Expect(MarkColdExitAccessorInlineHint(atCap), true)
            @Expect(HasEnumFnAttr(atCap, "inlinehint"), true)

            let overCap = EmitGuardedLeaf(ir, module, "cold.raise.test.over.cap", ColdExitHintMaxHotInsts() + 1)
            @Expect(MarkColdExitAccessorInlineHint(overCap), false)
            @Expect(HasEnumFnAttr(overCap, "inlinehint"), false)
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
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

    @TestCase
    public func skipsOutliningWhenColdBlockUsesRecordMutNonInt8GCParam(): Unit {
        let builder = CHIRBuilder(CHIRContext())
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
        let builder = CHIRBuilder(CHIRContext())
        let module = NewModule(builder)
        try (ir = IRBuilder2(module)) {
            let llvmContext = ir.GetLLVMContext().raw
            let i64 = unsafe { LLVMInt64TypeInContext(llvmContext) }
            let i8As1 = unsafe { LLVMPointerType(LLVMInt8TypeInContext(llvmContext), 1u32) }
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
        let builder = CHIRBuilder(CHIRContext())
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
        let builder = CHIRBuilder(CHIRContext())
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
        let builder = CHIRBuilder(CHIRContext())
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
        let builder = CHIRBuilder(CHIRContext())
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
        let builder = CHIRBuilder(CHIRContext())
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
        let builder = CHIRBuilder(CHIRContext())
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
    public func handlesNonZeroIndexByValAndMixedScalarWithAddrSpace0LiveIns(): Unit {
        let builder = CHIRBuilder(CHIRContext())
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
}
