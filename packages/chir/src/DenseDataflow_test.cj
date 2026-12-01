package cjcj::chir

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

// Saturating height forces the back edge to reschedule an already visited block.
private class LoopHeight <: AbstractDomain<LoopHeight> {
    var height = 0
    public override func IsBottom(): Bool { return height == 0 }
    public override func CopyFrom(rhs: LoopHeight): Unit { height = rhs.height }
    public override func Clone(): LoopHeight {
        let copy = LoopHeight()
        copy.CopyFrom(this)
        return copy
    }
    public override func Join(rhs: LoopHeight): Bool {
        if (height >= rhs.height) { return false }
        height = rhs.height
        return true
    }
}

private class HeightAnalysis <: Analysis<LoopHeight> {
    init(fn: Function) { super(fn) }
    public override func Bottom(): LoopHeight { return LoopHeight() }
    public override func InitializeFuncEntryState(state: LoopHeight): Unit { state.height = 1 }
    public override func PreHandleLambdaExpression(state: LoopHeight, lambda: Lambda): Unit {
        if (state.height < 5) { state.height++ }
    }
}

@Test
public class DenseDataflowTest {
    @TestCase
    public func BackEdgeRefreshesLambdaEnvironment(): Unit {
        let c = CHIRContext()
        let b = CHIRBuilder(c)
        let ty = c.GetFuncTy(ArrayList<Type>(), c.GetUnitTy())
        let fn = b.CreateFunction(ty, "loop")
        let group = b.CreateBlockGroup(fn)
        fn.InitBody(group)
        let entry = b.CreateBlock(group)
        let loop = b.CreateBlock(group)
        let exit = b.CreateBlock(group)
        let dead = b.CreateBlock(group)
        group.SetEntryBlock(entry)
        entry.AppendExpression(b.CreateGoTo(loop, entry))
        let lambda = b.CreateLambda(ty, ty, loop)
        let body = b.CreateBlockGroup(fn)
        lambda.InitBody(body)
        let nested = b.CreateBlock(body)
        body.SetEntryBlock(nested)
        nested.AppendExpression(b.CreateExit(None, nested))
        loop.AppendExpression(lambda)
        let cond = b.CreateParameter(c.GetBoolTy(), DebugLocation(), fn)
        loop.AppendExpression(b.CreateBranch(cond, loop, exit, loop))
        exit.AppendExpression(b.CreateExit(None, exit))
        dead.AppendExpression(b.CreateExit(None, dead))

        let result = Engine<LoopHeight>(fn, HeightAnalysis(fn)).IterateToFixpoint().getOrThrow()
        @Expect(result.GetEntryState(entry).height, 1)
        @Expect(result.GetEntryState(loop).height, 5)
        @Expect(result.GetEntryState(exit).height, 5)
        @Expect(result.GetEntryState(nested).height, 5)
        @Expect(result.GetEntryState(dead).IsBottom(), true)
        let visited = ArrayList<Int64>()
        result.VisitWith({ _: LoopHeight, _: Expression, _: Int64 => () },
            { _: LoopHeight, _: Expression, _: Int64 => () },
            { _: LoopHeight, expr: Expression, _: Option<Block> => visited.add(expr.nodeId) })
        @Expect(visited.size, 4)
    }

    @TestCase
    public func StateCopiesKeepLocalMembershipAndExternalValues(): Unit {
        let c = CHIRContext()
        let builder = CHIRBuilder(c)
        builder.CreatePackage("dense")
        let global = builder.CreateGlobalVar(c.GetRefTy(c.GetInt64Ty()), "global")
        let pool = ConstStatePool()
        let common = AbstractObject("common")
        pool.SetBound(common, false)
        let fork = pool.Clone()
        fork.SetBound(common, true)
        fork.SetBound(global, true)
        @Expect(pool.At(common).GetKind() == ValueDomainKind.BOTTOM, true)
        @Expect(pool.Contains(global), false)
        @Expect(pool.Join(fork), true)
        @Expect(pool.Join(fork), false)
        let retained = pool.At(global)
        fork.Clear()
        fork.SetBound(global, false)
        pool.CopyFrom(fork)
        @Expect(pool.Size(), 1)
        @Expect(pool.Contains(common), false)
        @Expect(refEq(pool.GetAt(0)[0], global), true)
        @Expect(refEq(retained, pool.At(global)), true)
        @Expect(retained.GetKind() == ValueDomainKind.BOTTOM, true)
    }

    @TestCase
    public func RefJoinsUseStateOrderWithinOneNumbering(): Unit {
        let seed = ConstDomain(ChildrenMap(), AllocatedRefMap(), None, AllocatedObjMap(),
            ArrayList<Ref>(), ArrayList<AbstractObject>())
        seed.SetReachable(true)
        let lhs = seed.Clone()
        let rhs = seed.Clone()
        let a = Ref("a", false)
        let b = Ref("b", false)
        let c = Ref("global", true)
        let narrow = RefMapValue.RefTarget(a)
        let top = RefMapValue.RefTarget(Ref.GetTopRefInstance())
        lhs.refMap.Set(a, narrow)
        lhs.refMap.Set(b, narrow)
        rhs.refMap.Set(c, narrow)
        rhs.refMap.Set(a, top)
        @Expect(lhs.Join(rhs), true)
        @Expect(lhs.Join(rhs), false)
        @Expect(lhs.refMap.Find(c), Some(2))
        @Expect(rhs.refMap.Find(c), Some(0))
        @Expect(seed.refMap.Size(), 0)
        lhs.CopyFrom(rhs)
        @Expect(lhs.refMap.Size(), 2)
        @Expect(lhs.refMap.Find(b).isNone(), true)
        @Expect(refEq(lhs.refMap.GetAt(0)[0], c), true)
        rhs.refMap.Clear()
        @Expect(lhs.refMap.Find(a), Some(1))
    }

    @TestCase
    public func LocalRefOnlyAllocatesAuxiliaryStorageOnWrite(): Unit {
        let left = Ref("local", false)
        let right = Ref("local", false)
        let merged = Ref("merged", false)
        @Expect(left.CheckCache(right).isNone(), true)
        @Expect(left.IsEquivalent(right), false)
        @Expect(left.HasAuxiliaryStorage(), false)
        merged.AddRoots(left, right)
        @Expect(merged.CanRepresent(left), true)
        @Expect(merged.CheckCache(left), Some(true))
        @Expect(right.HasAuxiliaryStorage(), false)
        let global = Ref("global", true)
        global.WriteCache(merged, false)
        @Expect(global.CheckCache(merged), Some(false))
    }
}
