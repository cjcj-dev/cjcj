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
}
