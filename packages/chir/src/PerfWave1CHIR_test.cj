package cjcj::chir

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

private func MakePerfTestFunction(builder: CHIRBuilder, name: String): (Function, BlockGroup, Block) {
    let ctx = builder.context
    let fn = builder.CreateFunction(ctx.GetFuncTy(ArrayList<Type>(), ctx.GetUnitTy()), name)
    let body = builder.CreateBlockGroup(fn)
    fn.InitBody(body)
    let entry = builder.CreateBlock(body)
    body.SetEntryBlock(entry)
    return (fn, body, entry)
}

@Test
public class PerfWave1CHIRTest {
    @TestCase
    public func appendNewExpressionsAndMoveInBlockSemantics(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let _ = builder.CreatePackage("perf_wave1_append")
        let ctx = builder.context
        let (_, body, blockA) = MakePerfTestFunction(builder, "append_large")
        let blockB = builder.CreateBlock(body)
        let intTy = ctx.GetInt64Ty()

        let count: Int64 = 4096
        let created = ArrayList<Expression>(count)
        for (i in 0..count) {
            let expr = builder.CreateConstant(intTy, IntLiteral(intTy, UInt64(i)), blockA)
            @Expect(expr.IsInBlock(), false)
            blockA.AppendNonTerminatorExpression(expr)
            @Expect(expr.IsInBlock(), true)
            created.add(expr)
        }
        @Expect(blockA.GetExpressionsRef().size, count)
        @Expect(refEq(blockA.GetExpressionByIdx(0), created[0]), true)
        @Expect(refEq(blockA.GetExpressionByIdx(count - 1), created[count - 1]), true)

        // Move an already-attached expression across blocks and verify detach + reattach.
        let moved = created[100]
        blockB.AppendNonTerminatorExpression(moved)
        @Expect(blockA.GetExpressionsRef().size, count - 1)
        @Expect(blockB.GetExpressionsRef().size, 1)
        @Expect(moved.IsInBlock(), true)
        @Expect(refEq(moved.GetParentBlock().getOrThrow(), blockB), true)

        // Append terminator and remove via tail fast path.
        let gotoExpr = builder.CreateGoTo(blockB, blockA)
        @Expect(gotoExpr.IsInBlock(), false)
        blockA.AppendTerminator(gotoExpr)
        @Expect(gotoExpr.IsInBlock(), true)
        @Expect(blockA.GetExpressionsRef().size, count)
        blockA.RemoveExprOnly(gotoExpr)
        @Expect(gotoExpr.IsInBlock(), false)
        @Expect(blockA.GetExpressionsRef().size, count - 1)
    }

    @TestCase
    public func freeMemoryInFuncBulkClearsAndUnlinksExternalUsers(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let _ = builder.CreatePackage("perf_wave1_free")
        let ctx = builder.context
        let intTy = ctx.GetInt64Ty()
        let refIntTy = ctx.GetRefTy(intTy)
        let externalGlobal = builder.CreateGlobalVar(refIntTy, "shared_gv")

        let (victimFn, victimBody, victimBlock) = MakePerfTestFunction(builder, "victim")
        let (survivorFn, _, survivorBlock) = MakePerfTestFunction(builder, "survivor")

        // Survivor keeps one use of externalGlobal.
        let survivorUse = builder.CreateDebug(ctx.GetUnitTy(), externalGlobal, "keep", survivorBlock)
        survivorBlock.AppendNonTerminatorExpression(survivorUse)

        // Victim adds many expressions + a nested lambda body referencing externalGlobal.
        let victimExprs = ArrayList<Expression>()
        for (i in 0..512) {
            let useExpr = builder.CreateDebug(ctx.GetUnitTy(), externalGlobal, "v${i}", victimBlock)
            victimBlock.AppendNonTerminatorExpression(useExpr)
            victimExprs.add(useExpr)
        }
        let lambdaTy = ctx.GetFuncTy(ArrayList<Type>(), ctx.GetUnitTy())
        let lambda = builder.CreateLambda(lambdaTy, lambdaTy, victimBlock)
        let nestedGroup = builder.CreateBlockGroup("nested")
        lambda.InitBody(nestedGroup)
        let nestedBlock = builder.CreateBlock(nestedGroup)
        nestedGroup.SetEntryBlock(nestedBlock)
        let nestedUse = builder.CreateDebug(ctx.GetUnitTy(), externalGlobal, "nested", nestedBlock)
        nestedBlock.AppendNonTerminatorExpression(nestedUse)
        victimBlock.AppendNonTerminatorExpression(lambda)

        @Expect(externalGlobal.GetUsersCount(), 514)

        builder.MergeAllocatedInstance()
        ctx.FreeMemoryInFunc(victimBody)

        @Expect(victimBlock.GetExpressionsRef().isEmpty(), true)
        @Expect(nestedBlock.GetExpressionsRef().isEmpty(), true)
        @Expect(nestedGroup.GetBlocksRef().isEmpty(), true)
        @Expect(nestedGroup.GetEntryBlock().isNone(), true)
        @Expect(nestedGroup.GetOwnerFunc().isNone(), true)
        @Expect(nestedGroup.GetOwnerExpression().isNone(), true)
        @Expect(nestedBlock.GetParentBlockGroup().isNone(), true)
        @Expect(lambda.GetBody().isNone(), true)
        @Expect(victimExprs[0].GetParentBlock().isNone(), true)
        @Expect(victimExprs[0].IsInBlock(), false)
        @Expect(nestedUse.GetParentBlock().isNone(), true)
        @Expect(nestedUse.IsInBlock(), false)
        // Only survivorUse should remain on externalGlobal.
        @Assert(externalGlobal.GetUsersCount(), 1)
        @Expect(refEq(externalGlobal.GetUsers()[0], survivorUse), true)
        @Expect(survivorFn.GetBody().isSome(), true)
        @Expect(victimFn.GetIdentifierWithoutPrefix(), "victim")
    }

    @TestCase
    public func moveAttachedTerminatorWithNormalAndExceptionSuccessorsUpdatesPredecessors(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let _ = builder.CreatePackage("perf_wave1_move_term")
        let ctx = builder.context
        let intTy = ctx.GetInt64Ty()
        let (_, body, blockA) = MakePerfTestFunction(builder, "move_term")
        let blockB = builder.CreateBlock(body)
        let blockC = builder.CreateBlock(body)
        let normalSucc = builder.CreateBlock(body)
        let excSucc = builder.CreateBlock(body)
        let fallbackSucc = builder.CreateBlock(body)

        let lhs = builder.CreateConstant(intTy, IntLiteral(intTy, 10u64), blockA)
        let rhs = builder.CreateConstant(intTy, IntLiteral(intTy, 20u64), blockA)
        blockA.AppendNonTerminatorExpression(lhs)
        blockA.AppendNonTerminatorExpression(rhs)

        let expectedLoc = DebugLocation("move_term_test.cj", 7u32, Position(42u32, 9u32), Position(42u32, 18u32))
        let term = builder.CreateTryBinaryExpression(intTy, ExprKind.ADD,
            lhs.GetResult().getOrThrow(), rhs.GetResult().getOrThrow(), normalSucc, excSucc, blockA)
        term.SetDebugLocation(expectedLoc)
        blockA.AppendTerminator(term)

        @Assert(normalSucc.GetPredecessors().size, 1)
        @Expect(refEq(normalSucc.GetPredecessors()[0], blockA), true)
        @Assert(excSucc.GetPredecessors().size, 1)
        @Expect(refEq(excSucc.GetPredecessors()[0], blockA), true)

        // Direct cross-block move via AppendTerminator must drop blockA from both normal & exception predecessors.
        blockB.AppendTerminator(term)
        @Expect(blockA.GetTerminator().isNone(), true)
        @Expect(refEq(blockB.GetTerminator().getOrThrow(), term), true)
        @Expect(refEq(term.GetParentBlock().getOrThrow(), blockB), true)
        @Assert(normalSucc.GetPredecessors().size, 1)
        @Expect(refEq(normalSucc.GetPredecessors()[0], blockB), true)
        @Assert(excSucc.GetPredecessors().size, 1)
        @Expect(refEq(excSucc.GetPredecessors()[0], blockB), true)
        let succsAfterAppend = term.GetSuccessors()
        @Assert(succsAfterAppend.size, 2)
        @Expect(refEq(succsAfterAppend[0], normalSucc), true)
        @Expect(refEq(succsAfterAppend[1], excSucc), true)
        @Expect(term.GetDebugLocation() == expectedLoc, true)

        // Replacing another block's terminator with an already-attached terminator must drop blockB's edges
        // AND register `term` (not old `placeholder`) in both normal and exception successors' user lists.
        let placeholder = builder.CreateGoTo(fallbackSucc, blockC)
        blockC.AppendTerminator(placeholder)
        @Assert(fallbackSucc.GetPredecessors().size, 1)
        placeholder.ReplaceWith(term)
        @Expect(blockB.GetTerminator().isNone(), true)
        @Expect(fallbackSucc.GetPredecessors().isEmpty(), true)
        @Expect(fallbackSucc.GetUsers().isEmpty(), true)
        @Expect(refEq(blockC.GetTerminator().getOrThrow(), term), true)
        @Expect(refEq(term.GetParentBlock().getOrThrow(), blockC), true)
        @Assert(normalSucc.GetPredecessors().size, 1)
        @Expect(refEq(normalSucc.GetPredecessors()[0], blockC), true)
        @Assert(normalSucc.GetUsers().size, 1)
        @Expect(refEq(normalSucc.GetUsers()[0], term), true)
        @Assert(excSucc.GetPredecessors().size, 1)
        @Expect(refEq(excSucc.GetPredecessors()[0], blockC), true)
        @Assert(excSucc.GetUsers().size, 1)
        @Expect(refEq(excSucc.GetUsers()[0], term), true)
        let succsAfterReplace = term.GetSuccessors()
        @Assert(succsAfterReplace.size, 2)
        @Expect(refEq(succsAfterReplace[0], normalSucc), true)
        @Expect(refEq(succsAfterReplace[1], excSucc), true)
        @Expect(term.GetDebugLocation() == expectedLoc, true)

        // Downstream Value.ReplaceWith on both successors must rewrite real `term`'s operands via GetUsers().
        let newNormalSucc = builder.CreateBlock(body)
        let newExcSucc = builder.CreateBlock(body)
        normalSucc.ReplaceWith(newNormalSucc)
        excSucc.ReplaceWith(newExcSucc)
        let succsAfterValueReplace = term.GetSuccessors()
        @Assert(succsAfterValueReplace.size, 2)
        @Expect(refEq(succsAfterValueReplace[0], newNormalSucc), true)
        @Expect(refEq(succsAfterValueReplace[1], newExcSucc), true)
        @Expect(normalSucc.GetPredecessors().isEmpty(), true)
        @Expect(normalSucc.GetUsers().isEmpty(), true)
        @Expect(excSucc.GetPredecessors().isEmpty(), true)
        @Expect(excSucc.GetUsers().isEmpty(), true)
        @Assert(newNormalSucc.GetPredecessors().size, 1)
        @Expect(refEq(newNormalSucc.GetPredecessors()[0], blockC), true)
        @Assert(newNormalSucc.GetUsers().size, 1)
        @Expect(refEq(newNormalSucc.GetUsers()[0], term), true)
        @Assert(newExcSucc.GetPredecessors().size, 1)
        @Expect(refEq(newExcSucc.GetPredecessors()[0], blockC), true)
        @Assert(newExcSucc.GetUsers().size, 1)
        @Expect(refEq(newExcSucc.GetUsers()[0], term), true)
    }

    @TestCase
    public func firstSuccessorIdxAndRawArrayLiteralInitElements(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let _ = builder.CreatePackage("perf_wave1_operands")
        let ctx = builder.context
        let (_, body, entry) = MakePerfTestFunction(builder, "array_lit")
        let trueBlock = builder.CreateBlock(body)
        let falseBlock = builder.CreateBlock(body)
        let altBlock = builder.CreateBlock(body)
        let intTy = ctx.GetInt64Ty()
        let rawArrTy = ctx.GetRawArrayTy(intTy)
        let arrRef = builder.CreateGlobalVar(ctx.GetRefTy(rawArrTy), "arr_storage")

        let elemCount: Int64 = 1024
        let elems = ArrayList<Value>(elemCount)
        for (i in 0..elemCount) {
            let c = builder.CreateConstant(intTy, IntLiteral(intTy, UInt64(i)), entry)
            entry.AppendNonTerminatorExpression(c)
            elems.add(c.GetResult().getOrThrow())
        }
        let litInit = builder.CreateRawArrayLiteralInit(ctx.GetUnitTy(), arrRef, elems, entry)
        entry.AppendNonTerminatorExpression(litInit)
        @Expect(litInit.GetNumOfNonSuccessorOperands(), elemCount + 1)
        @Expect(litInit.GetNumOfSuccessor(), 0)
        let extracted = litInit.GetElements()
        @Assert(extracted.size, elemCount)
        @Expect(refEq(extracted[0], elems[0]), true)
        @Expect(refEq(extracted[elemCount - 1], elems[elemCount - 1]), true)

        // Branch has 1 non-successor operand (cond) + 2 successor blocks.
        let condExpr = builder.CreateConstant(ctx.GetBoolTy(), BoolLiteral(ctx.GetBoolTy(), true), entry)
        entry.AppendNonTerminatorExpression(condExpr)
        let br = builder.CreateBranch(condExpr.GetResult().getOrThrow(), trueBlock, falseBlock, entry)
        entry.AppendTerminator(br)
        @Expect(br.GetNumOfNonSuccessorOperands(), 1)
        @Expect(br.GetNumOfSuccessor(), 2)
        let succs = br.GetSuccessors()
        @Assert(succs.size, 2)
        @Expect(refEq(succs[0], trueBlock), true)
        @Expect(refEq(succs[1], falseBlock), true)

        br.ReplaceOperand(1, altBlock)
        @Expect(br.GetNumOfNonSuccessorOperands(), 1)
        @Expect(br.GetNumOfSuccessor(), 2)
        @Expect(refEq(br.GetSuccessors()[0], altBlock), true)
    }

    @TestCase
    public func valueStateMapsAndRefRootsPromoteAboveInlineThreshold(): Unit {
        let childrenMap = ChildrenMap()
        let allocRefMap = AllocatedRefMap()
        let allocObjMap = AllocatedObjMap()
        let vals = ArrayList<Value>()
        let exprs = ArrayList<Expression>()
        let refs = ArrayList<Ref>()
        let objs = ArrayList<AbstractObject>()
        for (i in 0..32) {
            let v = Value(None, "v${i}", ValueKind.KIND_LOCALVAR)
            let e = Expression(ExprKind.TUPLE, ArrayList<Value>(), None)
            let r = Ref("r${i}", false)
            let o = AbstractObject("o${i}")
            vals.add(v)
            exprs.add(e)
            refs.add(r)
            objs.add(o)
            let childList = ArrayList<AbstractObject>([o])
            childrenMap.Set(v, childList)
            allocRefMap.Set(e, r)
            allocObjMap.Set(e, o)
        }
        @Expect(childrenMap.Size(), 32)
        @Expect(allocObjMap.Size(), 32)
        for (i in 0..32) {
            @Expect(refEq(childrenMap.Get(vals[i]).getOrThrow()[0], objs[i]), true)
            @Expect(refEq(allocRefMap.Find(exprs[i]).getOrThrow(), refs[i]), true)
            @Expect(refEq(allocObjMap.Find(exprs[i]).getOrThrow(), objs[i]), true)
        }
        // Overwrite existing entry after HashMap promotion.
        let replacementRef = Ref("replaced", false)
        allocRefMap.Set(exprs[5], replacementRef)
        @Expect(refEq(allocRefMap.Find(exprs[5]).getOrThrow(), replacementRef), true)

        // Ref roots promote cleanly past inline threshold (8), and cache promotes cleanly past 8 queries.
        let holder = Ref("holder", false)
        let mirror = Ref("mirror", false)
        for (i in 0..8) {
            holder.AddRoots(refs[i * 2], refs[i * 2 + 1])
            mirror.AddRoots(refs[i * 2 + 1], refs[i * 2])
        }
        // Duplicate insert must remain idempotent.
        holder.AddRoots(refs[3], refs[4])
        @Expect(holder.IsEquivalent(mirror), true)
        for (i in 0..16) {
            @Expect(holder.CanRepresent(refs[i]), true)
        }
        @Expect(holder.CanRepresent(refs[20]), false)
        // Re-check cached entries after cacheMap promotion.
        @Expect(holder.CanRepresent(refs[0]), true)
        @Expect(holder.CanRepresent(refs[20]), false)
    }

    @TestCase
    public func topologicalSortAndUnreachableBlockEliminationLinear(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let _ = builder.CreatePackage("perf_wave1_cfg")
        let (_, body, entry) = MakePerfTestFunction(builder, "cfg_chain")
        let chainLen: Int64 = 128
        let reachable = ArrayList<Block>(chainLen)
        reachable.add(entry)
        var prev = entry
        for (_ in 1..chainLen) {
            let next = builder.CreateBlock(body)
            prev.AppendTerminator(builder.CreateGoTo(next, prev))
            reachable.add(next)
            prev = next
        }
        prev.AppendTerminator(builder.CreateExit(None, prev))

        let deadCount: Int64 = 32
        for (_ in 0..deadCount) {
            let dead = builder.CreateBlock(body)
            dead.AppendTerminator(builder.CreateExit(None, dead))
        }

        let sorted = TopologicalSort(entry)
        @Assert(sorted.size, chainLen)
        for (i in 0..chainLen) {
            @Expect(refEq(sorted[i], reachable[i]), true)
        }

        @Expect(body.GetBlocksRef().size, chainLen + deadCount)
        DeadCodeElimination(builder).UnreachableBlockEliminationForFunc(body)
        @Expect(body.GetBlocksRef().size, chainLen)
    }
}
