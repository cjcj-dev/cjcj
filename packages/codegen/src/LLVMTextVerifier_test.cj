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
    public func rejectsInvokeResultUseInUnwindAndMergeBlocks(): Unit {
        let ctx = LLContext()
        try {
            let mod = LLModule(ctx, "invoke_unwind_merge")
            let i32 = ctx.Int(32)
            let ptr = ctx.Ptr(0)
            let lpTy = ctx.StructOf([ptr, i32], false)
            let calleeTy = ctx.FuncOf(i32, [], false)
            let callee = mod.AddFunction("callee", calleeTy)
            let personality = mod.AddFunction("personality", ctx.FuncOf(i32, [], true))
            let b = LLBuilder(ctx)

            let emitLandingPad = { bb: LLBlock =>
                b.block = Some(bb)
                let lp = b.Emit(OP_LANDINGPAD, lpTy, [], "lp")
                lp.cleanup = true
                return lp
            }

            // (a) Non-PHI use of invoke result in unwind handler must be rejected.
            let fnUnwindUse = mod.AddFunction("use_in_handler", ctx.FuncOf(i32, [], false))
            fnUnwindUse.SetPersonality(Some(personality))
            let uEntry = AttachBlock(fnUnwindUse, "entry")
            let uNormal = AttachBlock(fnUnwindUse, "normal")
            let uHandler = AttachBlock(fnUnwindUse, "handler")
            b.block = Some(uEntry)
            let uInv = b.Invoke(calleeTy, callee, [], uNormal, uHandler, "v")
            b.block = Some(uNormal)
            b.Emit(OP_RET, ctx.Void(), [uInv], "")
            let _ = emitLandingPad(uHandler)
            b.Emit(OP_RET, ctx.Void(), [uInv], "")

            let resUnwindUse = VerifyTextFunction(fnUnwindUse)
            @Expect(resUnwindUse.ok, false)
            @Expect(resUnwindUse.message.contains("invoke"))

            // (d) Non-PHI use in a merge block reachable from both normal and handler must be rejected;
            // a PHI in that merge block using the invoke result along the handler edge must also be rejected,
            // while using it only along the normal edge is accepted.
            let fnMergeBad = mod.AddFunction("use_in_merge", ctx.FuncOf(i32, [], false))
            fnMergeBad.SetPersonality(Some(personality))
            let mEntry = AttachBlock(fnMergeBad, "entry")
            let mNormal = AttachBlock(fnMergeBad, "normal")
            let mHandler = AttachBlock(fnMergeBad, "handler")
            let mMerge = AttachBlock(fnMergeBad, "merge")
            b.block = Some(mEntry)
            let mInv = b.Invoke(calleeTy, callee, [], mNormal, mHandler, "v")
            b.block = Some(mNormal)
            b.Emit(OP_BR, ctx.Void(), [mMerge], "")
            let _ = emitLandingPad(mHandler)
            b.Emit(OP_BR, ctx.Void(), [mMerge], "")
            b.block = Some(mMerge)
            b.Emit(OP_RET, ctx.Void(), [mInv], "")

            let resMergeBad = VerifyTextFunction(fnMergeBad)
            @Expect(resMergeBad.ok, false)

            let fnMergePhiBad = mod.AddFunction("phi_in_merge_from_handler", ctx.FuncOf(i32, [], false))
            fnMergePhiBad.SetPersonality(Some(personality))
            let mpEntry = AttachBlock(fnMergePhiBad, "entry")
            let mpNormal = AttachBlock(fnMergePhiBad, "normal")
            let mpHandler = AttachBlock(fnMergePhiBad, "handler")
            let mpMerge = AttachBlock(fnMergePhiBad, "merge")
            b.block = Some(mpEntry)
            let mpInv = b.Invoke(calleeTy, callee, [], mpNormal, mpHandler, "v")
            b.block = Some(mpNormal)
            b.Emit(OP_BR, ctx.Void(), [mpMerge], "")
            let _ = emitLandingPad(mpHandler)
            b.Emit(OP_BR, ctx.Void(), [mpMerge], "")
            b.block = Some(mpMerge)
            let mpPhi = b.Emit(OP_PHI, i32, [], "p")
            mpPhi.AddOp(mpInv)
            mpPhi.phiBlocks.add(mpNormal)
            mpPhi.AddOp(mpInv)
            mpPhi.phiBlocks.add(mpHandler)
            b.Emit(OP_RET, ctx.Void(), [mpPhi], "")

            let resMergePhiBad = VerifyTextFunction(fnMergePhiBad)
            @Expect(resMergePhiBad.ok, false)

            // Replace the handler incoming operand with a constant: now the PHI is valid.
            mpPhi.ops[1].Set(Some(ctx.ConstInt(i32, 0, false)))
            let resMergePhiGood = VerifyTextFunction(fnMergePhiBad)
            @Assert(resMergePhiGood.ok, true)
        } finally {
            ctx.Dispose()
        }
    }

    @TestCase
    public func acceptsInvokeResultInNormalSubtreeAndLoopHeader(): Unit {
        let ctx = LLContext()
        try {
            let mod = LLModule(ctx, "invoke_normal_dom")
            let i1 = ctx.Int(1)
            let i32 = ctx.Int(32)
            let ptr = ctx.Ptr(0)
            let lpTy = ctx.StructOf([ptr, i32], false)
            let calleeTy = ctx.FuncOf(i32, [], false)
            let callee = mod.AddFunction("callee", calleeTy)
            let personality = mod.AddFunction("personality", ctx.FuncOf(i32, [], true))
            let b = LLBuilder(ctx)

            let emitLandingPad = { bb: LLBlock =>
                b.block = Some(bb)
                let lp = b.Emit(OP_LANDINGPAD, lpTy, [], "lp")
                lp.cleanup = true
                return lp
            }

            // (b) Non-PHI use in normal destination and a block dominated by normal must be accepted.
            let fnNormalDom = mod.AddFunction("use_in_normal_and_dom", ctx.FuncOf(i32, [], false))
            fnNormalDom.SetPersonality(Some(personality))
            let nEntry = AttachBlock(fnNormalDom, "entry")
            let nNormal = AttachBlock(fnNormalDom, "normal")
            let nAfter = AttachBlock(fnNormalDom, "after")
            let nHandler = AttachBlock(fnNormalDom, "handler")
            b.block = Some(nEntry)
            let nInv = b.Invoke(calleeTy, callee, [], nNormal, nHandler, "v")
            b.block = Some(nNormal)
            let nInc = b.Bin(8, nInv, ctx.ConstInt(i32, 1, false), "inc")
            b.Emit(OP_BR, ctx.Void(), [nAfter], "")
            b.block = Some(nAfter)
            let nSum = b.Bin(8, nInv, nInc, "sum")
            b.Emit(OP_RET, ctx.Void(), [nSum], "")
            let _ = emitLandingPad(nHandler)
            b.Emit(OP_RET, ctx.Void(), [ctx.ConstInt(i32, 0, false)], "")

            let resNormalDom = VerifyTextFunction(fnNormalDom)
            @Assert(resNormalDom.ok, true)
            @Expect(resNormalDom.message, "")

            // Normal destination that is a loop header entered only via the normal edge:
            // its back-edge predecessor is dominated by normal, so uses in normal/exit are accepted.
            let fnNormalLoop = mod.AddFunction("normal_loop_header_use", ctx.FuncOf(i32, [i1], false))
            fnNormalLoop.SetPersonality(Some(personality))
            let nlEntry = AttachBlock(fnNormalLoop, "entry")
            let nlNormal = AttachBlock(fnNormalLoop, "normal")
            let nlExit = AttachBlock(fnNormalLoop, "exit")
            let nlHandler = AttachBlock(fnNormalLoop, "handler")
            b.block = Some(nlEntry)
            let nlInv = b.Invoke(calleeTy, callee, [], nlNormal, nlHandler, "v")
            b.block = Some(nlNormal)
            b.Emit(OP_CONDBR, ctx.Void(), [fnNormalLoop.args[0], nlExit, nlNormal], "")
            b.block = Some(nlExit)
            b.Emit(OP_RET, ctx.Void(), [nlInv], "")
            let _ = emitLandingPad(nlHandler)
            b.Emit(OP_RET, ctx.Void(), [ctx.ConstInt(i32, 0, false)], "")

            let resNormalLoop = VerifyTextFunction(fnNormalLoop)
            @Assert(resNormalLoop.ok, true)
            @Expect(resNormalLoop.message, "")
        } finally {
            ctx.Dispose()
        }
    }

    @TestCase
    public func enforcesInvokeCriticalEdgeAndBackedgeNormalDominance(): Unit {
        let ctx = LLContext()
        try {
            let mod = LLModule(ctx, "invoke_critical_edges")
            let i1 = ctx.Int(1)
            let i32 = ctx.Int(32)
            let ptr = ctx.Ptr(0)
            let lpTy = ctx.StructOf([ptr, i32], false)
            let calleeTy = ctx.FuncOf(i32, [], false)
            let callee = mod.AddFunction("callee", calleeTy)
            let personality = mod.AddFunction("personality", ctx.FuncOf(i32, [], true))
            let b = LLBuilder(ctx)

            let emitLandingPad = { bb: LLBlock =>
                b.block = Some(bb)
                let lp = b.Emit(OP_LANDINGPAD, lpTy, [], "lp")
                lp.cleanup = true
                return lp
            }

            // (c) PHI use in normal destination from invoke block is accepted even across a critical edge,
            // while a direct non-PHI use in that critical-edge normal destination is rejected.
            let fnCritPhi = mod.AddFunction("phi_in_critical_normal", ctx.FuncOf(i32, [i1], false))
            fnCritPhi.SetPersonality(Some(personality))
            let cEntry = AttachBlock(fnCritPhi, "entry")
            let cInvBB = AttachBlock(fnCritPhi, "inv")
            let cOther = AttachBlock(fnCritPhi, "other")
            let cNormal = AttachBlock(fnCritPhi, "normal")
            let cHandler = AttachBlock(fnCritPhi, "handler")
            b.block = Some(cEntry)
            b.Emit(OP_CONDBR, ctx.Void(), [fnCritPhi.args[0], cOther, cInvBB], "")
            b.block = Some(cInvBB)
            let cInv = b.Invoke(calleeTy, callee, [], cNormal, cHandler, "v")
            b.block = Some(cOther)
            b.Emit(OP_BR, ctx.Void(), [cNormal], "")
            b.block = Some(cNormal)
            let cPhi = b.Emit(OP_PHI, i32, [], "p")
            cPhi.AddOp(cInv)
            cPhi.phiBlocks.add(cInvBB)
            cPhi.AddOp(ctx.ConstInt(i32, 0, false))
            cPhi.phiBlocks.add(cOther)
            b.Emit(OP_RET, ctx.Void(), [cPhi], "")
            let _ = emitLandingPad(cHandler)
            b.Emit(OP_RET, ctx.Void(), [ctx.ConstInt(i32, 0, false)], "")

            let resCritPhi = VerifyTextFunction(fnCritPhi)
            @Assert(resCritPhi.ok, true)
            @Expect(resCritPhi.message, "")

            let fnCritNonPhi = mod.AddFunction("nonphi_in_critical_normal", ctx.FuncOf(i32, [i1], false))
            fnCritNonPhi.SetPersonality(Some(personality))
            let cnEntry = AttachBlock(fnCritNonPhi, "entry")
            let cnInvBB = AttachBlock(fnCritNonPhi, "inv")
            let cnOther = AttachBlock(fnCritNonPhi, "other")
            let cnNormal = AttachBlock(fnCritNonPhi, "normal")
            let cnHandler = AttachBlock(fnCritNonPhi, "handler")
            b.block = Some(cnEntry)
            b.Emit(OP_CONDBR, ctx.Void(), [fnCritNonPhi.args[0], cnOther, cnInvBB], "")
            b.block = Some(cnInvBB)
            let cnInv = b.Invoke(calleeTy, callee, [], cnNormal, cnHandler, "v")
            b.block = Some(cnOther)
            b.Emit(OP_BR, ctx.Void(), [cnNormal], "")
            b.block = Some(cnNormal)
            b.Emit(OP_RET, ctx.Void(), [cnInv], "")
            let _ = emitLandingPad(cnHandler)
            b.Emit(OP_RET, ctx.Void(), [ctx.ConstInt(i32, 0, false)], "")

            let resCritNonPhi = VerifyTextFunction(fnCritNonPhi)
            @Expect(resCritNonPhi.ok, false)

            // Back-edge normal destination (`entry -> loop -> inv`, normal=`loop`, unwind=`handler`):
            // `loop` dominates `handler`, yet the normal edge `inv -> loop` does not dominate `handler`.
            let fnBackedge = mod.AddFunction("backedge_normal_use_in_handler", ctx.FuncOf(i32, [], false))
            fnBackedge.SetPersonality(Some(personality))
            let bEntry = AttachBlock(fnBackedge, "entry")
            let bLoop = AttachBlock(fnBackedge, "loop")
            let bInvBB = AttachBlock(fnBackedge, "inv")
            let bHandler = AttachBlock(fnBackedge, "handler")
            b.block = Some(bEntry)
            b.Emit(OP_BR, ctx.Void(), [bLoop], "")
            b.block = Some(bLoop)
            b.Emit(OP_BR, ctx.Void(), [bInvBB], "")
            b.block = Some(bInvBB)
            let bInv = b.Invoke(calleeTy, callee, [], bLoop, bHandler, "v")
            let _ = emitLandingPad(bHandler)
            b.Emit(OP_RET, ctx.Void(), [bInv], "")

            let resBackedge = VerifyTextFunction(fnBackedge)
            @Expect(resBackedge.ok, false)

            // Handler branches into normal (`entry -> normal`, `entry -> handler -> normal`):
            // `entry` dominates `normal`, yet the normal edge does not dominate non-PHI uses in `normal`,
            // whereas a PHI in `normal` selecting `%v` on the `%entry` edge is valid.
            let fnHandlerToNormalBad = mod.AddFunction("handler_to_normal_nonphi", ctx.FuncOf(i32, [], false))
            fnHandlerToNormalBad.SetPersonality(Some(personality))
            let hnEntry = AttachBlock(fnHandlerToNormalBad, "entry")
            let hnHandler = AttachBlock(fnHandlerToNormalBad, "handler")
            let hnNormal = AttachBlock(fnHandlerToNormalBad, "normal")
            b.block = Some(hnEntry)
            let hnInv = b.Invoke(calleeTy, callee, [], hnNormal, hnHandler, "v")
            let _ = emitLandingPad(hnHandler)
            b.Emit(OP_BR, ctx.Void(), [hnNormal], "")
            b.block = Some(hnNormal)
            b.Emit(OP_RET, ctx.Void(), [hnInv], "")

            let resHandlerToNormalBad = VerifyTextFunction(fnHandlerToNormalBad)
            @Expect(resHandlerToNormalBad.ok, false)

            let fnHandlerToNormalPhi = mod.AddFunction("handler_to_normal_phi", ctx.FuncOf(i32, [], false))
            fnHandlerToNormalPhi.SetPersonality(Some(personality))
            let hnpEntry = AttachBlock(fnHandlerToNormalPhi, "entry")
            let hnpHandler = AttachBlock(fnHandlerToNormalPhi, "handler")
            let hnpNormal = AttachBlock(fnHandlerToNormalPhi, "normal")
            b.block = Some(hnpEntry)
            let hnpInv = b.Invoke(calleeTy, callee, [], hnpNormal, hnpHandler, "v")
            let _ = emitLandingPad(hnpHandler)
            b.Emit(OP_BR, ctx.Void(), [hnpNormal], "")
            b.block = Some(hnpNormal)
            let hnpPhi = b.Emit(OP_PHI, i32, [], "p")
            hnpPhi.AddOp(hnpInv)
            hnpPhi.phiBlocks.add(hnpEntry)
            hnpPhi.AddOp(ctx.ConstInt(i32, 0, false))
            hnpPhi.phiBlocks.add(hnpHandler)
            b.Emit(OP_RET, ctx.Void(), [hnpPhi], "")

            let resHandlerToNormalPhi = VerifyTextFunction(fnHandlerToNormalPhi)
            @Assert(resHandlerToNormalPhi.ok, true)
            @Expect(resHandlerToNormalPhi.message, "")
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
