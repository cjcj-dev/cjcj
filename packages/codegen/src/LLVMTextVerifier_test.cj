package cjcj::codegen

import std.unittest.*
import std.unittest.testmacro.*
import cjcj::lltext.*

private func AttachBlock(fn: LLGlobal, name: String): LLBlock {
    let block = LLBlock(fn.mod.ctx)
    block.name = name
    block.Attach(fn, None)
    return block
}

@Test
public class LLVMTextVerifierTest {
    @TestCase
    public func acceptsWellFormedControlFlowPhiCallsAndGlobals(): Unit {
        let ctx = LLContext()
        try {
            let mod = LLModule(ctx, "valid_module")
            let i32 = ctx.Int(32)
            let i64 = ctx.Int(64)
            let ptr = ctx.Ptr(0)
            let pairTy = ctx.StructOf([i32, i64], false)

            let g = mod.AddGlobal("counter", i32)
            g.AddOp(ctx.ConstInt(i32, 42, false))

            let helperTy = ctx.FuncOf(i32, [i32], false)
            let helper = mod.AddFunction("helper", helperTy)
            let personality = mod.AddFunction("personality", ctx.FuncOf(i32, [], true))

            let fn = mod.AddFunction("compute", ctx.FuncOf(i32, [i32, i32], false))
            fn.SetPersonality(Some(personality))
            let b = LLBuilder(ctx)

            let entry = AttachBlock(fn, "entry")
            let thenBB = AttachBlock(fn, "then")
            let elseBB = AttachBlock(fn, "else")
            let mergeBB = AttachBlock(fn, "merge")
            let unwindBB = AttachBlock(fn, "unwind")

            b.block = Some(entry)
            let slot = b.Emit(OP_ALLOCA, ptr, [ctx.ConstInt(i32, 1, false)], "slot")
            slot.srcTy = Some(pairTy)
            let agg = b.InsertValue(ctx.Undef(pairTy), fn.args[0], 0u32, "agg0")
            let extracted = b.ExtractValue(agg, 0u32, "ext0")
            let cond = b.Cmp(OP_ICMP, 38, extracted, fn.args[1], "cond")
            b.Emit(OP_CONDBR, ctx.Void(), [cond, elseBB, thenBB], "")

            b.block = Some(thenBB)
            let inv = b.Invoke(helperTy, helper, [fn.args[0]], mergeBB, unwindBB, "inv")

            b.block = Some(elseBB)
            let sum = b.Bin(8, fn.args[0], fn.args[1], "sum")
            b.Emit(OP_BR, ctx.Void(), [mergeBB], "")

            b.block = Some(mergeBB)
            let phi = b.Emit(OP_PHI, i32, [], "merged")
            phi.AddOp(inv)
            phi.phiBlocks.add(thenBB)
            phi.AddOp(sum)
            phi.phiBlocks.add(elseBB)
            b.Emit(OP_RET, ctx.Void(), [phi], "")

            b.block = Some(unwindBB)
            let lpTy = ctx.StructOf([ptr, i32], false)
            let lp = b.Emit(OP_LANDINGPAD, lpTy, [], "lp")
            lp.cleanup = true
            b.Emit(OP_RESUME, ctx.Void(), [lp], "")

            let modResult = VerifyTextModule(mod)
            @Assert(modResult.ok, true)
            @Expect(modResult.message, "")
            let fnResult = VerifyTextFunction(fn)
            @Assert(fnResult.ok, true)
            let declResult = VerifyTextFunction(helper)
            @Assert(declResult.ok, true)
        } finally {
            ctx.Dispose()
        }
    }

    @TestCase
    public func rejectsMissingTerminatorAndMidBlockTerminator(): Unit {
        let ctx = LLContext()
        try {
            let mod = LLModule(ctx, "missing_term")
            let fn = mod.AddFunction("f", ctx.FuncOf(ctx.Void(), [], false))
            let entry = AttachBlock(fn, "entry")
            let b = LLBuilder(ctx)
            b.block = Some(entry)
            let _ = b.Bin(8, ctx.ConstInt(ctx.Int(32), 1, false), ctx.ConstInt(ctx.Int(32), 2, false), "x")
            let resMissing = VerifyTextModule(mod)
            @Expect(resMissing.ok, false)
            @Expect(resMissing.message.contains("missing terminator") || resMissing.message.contains("does not end with a terminator"))

            // Mid-block terminator: ret followed by another ret.
            b.Emit(OP_RET, ctx.Void(), [], "")
            b.Emit(OP_RET, ctx.Void(), [], "")
            let resMid = VerifyTextFunction(fn)
            @Expect(resMid.ok, false)
            @Expect(resMid.message.contains("middle of a basic block"))
        } finally {
            ctx.Dispose()
        }
    }

    @TestCase
    public func rejectsEntryBlockPredecessorAndCrossFunctionBranchTarget(): Unit {
        let ctx = LLContext()
        try {
            let mod = LLModule(ctx, "bad_cfg")
            let fnA = mod.AddFunction("a", ctx.FuncOf(ctx.Void(), [], false))
            let fnB = mod.AddFunction("b", ctx.FuncOf(ctx.Void(), [], false))
            let entryA = AttachBlock(fnA, "entry")
            let entryB = AttachBlock(fnB, "entry")
            let b = LLBuilder(ctx)
            b.block = Some(entryA)
            b.Emit(OP_BR, ctx.Void(), [entryA], "")
            b.block = Some(entryB)
            b.Emit(OP_RET, ctx.Void(), [], "")

            let resEntryPred = VerifyTextFunction(fnA)
            @Expect(resEntryPred.ok, false)
            @Expect(resEntryPred.message.contains("must not have predecessors"))

            // Now target fnB's block from fnA.
            entryA.terminator.getOrThrow().Erase()
            b.block = Some(entryA)
            b.Emit(OP_BR, ctx.Void(), [entryB], "")
            let resCross = VerifyTextModule(mod)
            @Expect(resCross.ok, false)
            @Expect(resCross.message.contains("outside enclosing function"))
        } finally {
            ctx.Dispose()
        }
    }

    @TestCase
    public func rejectsReturnTypeMismatchAndNonI1BranchCondition(): Unit {
        let ctx = LLContext()
        try {
            let mod = LLModule(ctx, "bad_ret_cond")
            let i32 = ctx.Int(32)
            let i64 = ctx.Int(64)
            let fn = mod.AddFunction("f", ctx.FuncOf(i64, [i32], false))
            let entry = AttachBlock(fn, "entry")
            let thenBB = AttachBlock(fn, "then")
            let elseBB = AttachBlock(fn, "else")
            let b = LLBuilder(ctx)

            b.block = Some(entry)
            // Non-i1 condition (i32).
            b.Emit(OP_CONDBR, ctx.Void(), [fn.args[0], elseBB, thenBB], "")
            b.block = Some(thenBB)
            // Return type mismatch (i32 instead of i64).
            b.Emit(OP_RET, ctx.Void(), [fn.args[0]], "")
            b.block = Some(elseBB)
            // Void return in non-void function.
            b.Emit(OP_RET, ctx.Void(), [], "")

            let res = VerifyTextModule(mod)
            @Expect(res.ok, false)
            @Expect(res.message.contains("branch condition must have type i1"))
            @Expect(res.message.contains("does not match function return type"))
            @Expect(res.message.contains("non-void function must return a value"))
        } finally {
            ctx.Dispose()
        }
    }

    @TestCase
    public func rejectsMalformedPhiPlacementTypeAndPredecessors(): Unit {
        let ctx = LLContext()
        try {
            let mod = LLModule(ctx, "bad_phi")
            let i32 = ctx.Int(32)
            let i64 = ctx.Int(64)
            let fn = mod.AddFunction("f", ctx.FuncOf(i32, [i32], false))
            let entry = AttachBlock(fn, "entry")
            let join = AttachBlock(fn, "join")
            let other = AttachBlock(fn, "other")
            let b = LLBuilder(ctx)

            b.block = Some(entry)
            b.Emit(OP_BR, ctx.Void(), [join], "")

            b.block = Some(other)
            b.Emit(OP_RET, ctx.Void(), [fn.args[0]], "")

            b.block = Some(join)
            // Non-PHI instruction before PHI!
            let inc = b.Bin(8, fn.args[0], ctx.ConstInt(i32, 1, false), "inc")
            let phi = b.Emit(OP_PHI, i32, [], "badphi")
            // Wrong type (i64) and wrong incoming block (`other` is not a predecessor of `join`).
            phi.AddOp(ctx.ConstInt(i64, 0, false))
            phi.phiBlocks.add(other)
            b.Emit(OP_RET, ctx.Void(), [inc], "")

            let res = VerifyTextFunction(fn)
            @Expect(res.ok, false)
            @Expect(res.message.contains("PHI nodes not grouped at top"))
            @Expect(res.message.contains("does not match PHI type"))
            @Expect(res.message.contains("non-predecessor block"))
        } finally {
            ctx.Dispose()
        }
    }

    @TestCase
    public func rejectsOperandTypeMismatchesInArithmeticMemoryAndCalls(): Unit {
        let ctx = LLContext()
        try {
            let mod = LLModule(ctx, "bad_ops")
            let i32 = ctx.Int(32)
            let i64 = ctx.Int(64)
            let f32 = ctx.Simple(TK_FLOAT, "float")
            let calleeTy = ctx.FuncOf(i32, [i32, i64], false)
            let callee = mod.AddFunction("callee", calleeTy)

            let fn = mod.AddFunction("f", ctx.FuncOf(ctx.Void(), [i32, i64, f32], false))
            let entry = AttachBlock(fn, "entry")
            let b = LLBuilder(ctx)
            b.block = Some(entry)

            // 1. Mismatched binary operands: add i32, i64.
            let _ = b.Emit(8, i32, [fn.args[0], fn.args[1]], "badadd")
            // 2. Float operand in integer add.
            let _ = b.Emit(8, f32, [fn.args[2], fn.args[2]], "badfadd")
            // 3. Load from non-pointer (i32).
            let _ = b.Emit(OP_LOAD, i32, [fn.args[0]], "badload")
            // 4. Call with wrong argument count / type.
            let badCall = b.Emit(OP_CALL, i32, [fn.args[0], callee], "badcall")
            badCall.fnTy = Some(calleeTy)
            b.Emit(OP_RET, ctx.Void(), [], "")

            let res = VerifyTextModule(mod)
            @Expect(res.ok, false)
            @Expect(res.message.contains("binary instruction operand types"))
            @Expect(res.message.contains("requires integer operand"))
            @Expect(res.message.contains("load pointer operand must have pointer type"))
            @Expect(res.message.contains("call expects 2 argument(s), found 1"))
        } finally {
            ctx.Dispose()
        }
    }

    @TestCase
    public func rejectsSsaDominanceViolationsAndCrossFunctionUses(): Unit {
        let ctx = LLContext()
        try {
            let mod = LLModule(ctx, "bad_ssa")
            let i32 = ctx.Int(32)
            let i1 = ctx.Int(1)
            let fn = mod.AddFunction("f", ctx.FuncOf(i32, [i1, i32], false))
            let entry = AttachBlock(fn, "entry")
            let left = AttachBlock(fn, "left")
            let right = AttachBlock(fn, "right")
            let b = LLBuilder(ctx)

            b.block = Some(entry)
            b.Emit(OP_CONDBR, ctx.Void(), [fn.args[0], right, left], "")

            b.block = Some(left)
            let defInLeft = b.Bin(8, fn.args[1], ctx.ConstInt(i32, 1, false), "v")
            b.Emit(OP_RET, ctx.Void(), [defInLeft], "")

            b.block = Some(right)
            // Use `defInLeft` defined in sibling block `left` (does not dominate `right`).
            let useInRight = b.Bin(8, defInLeft, ctx.ConstInt(i32, 2, false), "u")
            b.Emit(OP_RET, ctx.Void(), [useInRight], "")

            let resCrossBlock = VerifyTextFunction(fn)
            @Expect(resCrossBlock.ok, false)
            @Expect(resCrossBlock.message.contains("does not dominate use"))

            // Same-block use-before-def.
            let fn2 = mod.AddFunction("same_block_order", ctx.FuncOf(i32, [i32], false))
            let bb = AttachBlock(fn2, "entry")
            b.block = Some(bb)
            let laterDef = LLInst(8, i32)
            laterDef.AddOp(fn2.args[0])
            laterDef.AddOp(ctx.ConstInt(i32, 1, false))
            let earlierUse = b.Bin(8, laterDef, ctx.ConstInt(i32, 2, false), "early")
            laterDef.InsertAt(bb, None)
            b.Emit(OP_RET, ctx.Void(), [earlierUse], "")

            let resSameBlock = VerifyTextFunction(fn2)
            @Expect(resSameBlock.ok, false)
            @Expect(resSameBlock.message.contains("use before definition"))
        } finally {
            ctx.Dispose()
        }
    }

    @TestCase
    public func rejectsMalformedGlobalInitializerAndNonFunctionTarget(): Unit {
        let ctx = LLContext()
        try {
            let mod = LLModule(ctx, "bad_global")
            let i32 = ctx.Int(32)
            let i64 = ctx.Int(64)
            let g = mod.AddGlobal("g", i32)
            g.AddOp(ctx.ConstInt(i64, 7, false))

            let modRes = VerifyTextModule(mod)
            @Expect(modRes.ok, false)
            @Expect(modRes.message.contains("initializer type"))

            let gAsFnRes = VerifyTextFunction(g)
            @Expect(gAsFnRes.ok, false)
            @Expect(gAsFnRes.message.contains("not a function"))

            // Handle-based shim entry points must reject null, stale, wrong-type, and malformed IR handles.
            @Expect(VerifyTextModuleByHandle(0).ok, false)
            @Expect(VerifyTextModuleByHandle(UIntNative.Max).ok, false)
            @Expect(VerifyTextModuleByHandle(LLHandles.Of(g)).ok, false)
            @Expect(VerifyTextModuleByHandle(LLHandles.Of(mod)).ok, false)
            @Expect(VerifyTextFunctionByHandle(0).ok, false)
            @Expect(VerifyTextFunctionByHandle(LLHandles.Of(mod)).ok, false)
            @Expect(VerifyTextFunctionByHandle(LLHandles.Of(g)).ok, false)

            // Action dispatch: ReturnStatus (2) returns normally, AbortProcess (0) throws.
            DispatchTextVerifyFailure(2i32, "ignored")
            var aborted = false
            try {
                DispatchTextVerifyFailure(0i32, "malformed module")
            } catch (_: IllegalStateException) {
                aborted = true
            }
            @Expect(aborted, true)
        } finally {
            ctx.Dispose()
        }
    }

    @TestCase
    public func nativeVerifyRejectsNullAndMalformedNativeIR(): Unit {
        // Null handles must always fail verification cleanly.
        let nullModRes = VerifyModule(LLVMModuleHandle(LLVMNullModule(), "null"))
        @Expect(nullModRes.ok, false)
        @Expect(!nullModRes.message.isEmpty())
        @Expect(VerifyFunction(LLVMNullValue()), false)

        // Malformed native LLVM function (missing terminator) must be rejected by LLVMVerifyModule/Function.
        try (ctx = LLVMContextHandle.Create()) {
            try (mod = LLVMModuleHandle.Create("native_bad_ir", ctx)) {
                let voidTy = unsafe { LLVMVoidTypeInContext(ctx.raw) }
                let fnTy = unsafe { LLVMFunctionType(voidTy, CPointer<LLVMTypeRef>(), 0u32, 0) }
                var fn = LLVMNullValue()
                try (fnName = unsafe { LibC.mallocCString("broken") }.asResource(),
                     bbName = unsafe { LibC.mallocCString("entry") }.asResource()) {
                    fn = unsafe { LLVMAddFunction(mod.raw, fnName.value, fnTy) }
                    let _ = unsafe { LLVMAppendBasicBlockInContext(ctx.raw, fn, bbName.value) }
                }
                let modRes = VerifyModule(mod)
                @Expect(modRes.ok, false)
                @Expect(!modRes.message.isEmpty())
                @Expect(VerifyFunction(fn), false)
            }
        }
    }
}
