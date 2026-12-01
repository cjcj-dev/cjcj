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
    public func VisitWithSnapshotsExpressionsBeforeDetach(): Unit {
        let c = CHIRContext()
        let b = CHIRBuilder(c)
        let fn = b.CreateFunction(c.GetFuncTy(ArrayList<Type>(), c.GetUnitTy()), "visitSnapshot")
        let body = b.CreateBlockGroup(fn)
        fn.InitBody(body)
        let block = b.CreateBlock(body)
        body.SetEntryBlock(block)
        let a = b.CreateConstant(c.GetInt64Ty(), IntLiteral(1), block)
        let valueB = b.CreateConstant(c.GetInt64Ty(), IntLiteral(2), block)
        let exit = b.CreateExit(None, block)
        block.AppendExpressions(ArrayList<Expression>([a, valueB, exit]))

        let result = Engine<LoopHeight>(fn, HeightAnalysis(fn)).IterateToFixpoint().getOrThrow()
        let nonTerminators = ArrayList<Int64>()
        let terminators = ArrayList<Int64>()
        result.VisitWith(
            { _: LoopHeight, expr: Expression, _: Int64 => nonTerminators.add(expr.nodeId) },
            { _: LoopHeight, expr: Expression, _: Int64 =>
                if (expr.nodeId == a.nodeId) { expr.DetachFromBlockOnly() }
            },
            { _: LoopHeight, expr: Expression, _: Option<Block> => terminators.add(expr.nodeId) }
        )
        @Expect(nonTerminators.contains(a.nodeId), true)
        @Expect(nonTerminators.contains(valueB.nodeId), true)
        @Expect(nonTerminators.contains(exit.nodeId), false)
        @Expect(terminators.contains(exit.nodeId), true)
    }

    @TestCase
    public func VisitWithSnapshotsInstanceInitializerReplay(): Unit {
        let c = CHIRContext()
        let b = CHIRBuilder(c)
        let unit = c.GetUnitTy()
        let intTy = c.GetInt64Ty()
        let initFn = b.CreateFunction(c.GetFuncTy(ArrayList<Type>(), unit), "instanceInit")
        initFn.SetFuncKind(FuncKind.INSTANCEVAR_INIT)
        let initBody = b.CreateBlockGroup(initFn)
        initFn.InitBody(initBody)
        let initBlock = b.CreateBlock(initBody)
        initBody.SetEntryBlock(initBlock)
        let alloc = b.CreateAllocate(c.GetRefTy(intTy), intTy, initBlock)
        let one = b.CreateConstant(intTy, IntLiteral(1), initBlock)
        let store = b.CreateStore(one.GetResult().getOrThrow(), alloc.GetResult().getOrThrow(), initBlock)
        let load1 = b.CreateLoad(intTy, alloc.GetResult().getOrThrow(), initBlock)
        let load2 = b.CreateLoad(intTy, alloc.GetResult().getOrThrow(), initBlock)
        let tail = b.CreateConstant(intTy, IntLiteral(2), initBlock)
        let initExit = b.CreateExit(None, initBlock)
        initBlock.AppendExpressions(ArrayList<Expression>([alloc, one, store, load1, load2, tail, initExit]))

        let host = b.CreateFunction(c.GetFuncTy(ArrayList<Type>(), unit), "initializerCaller")
        let hostBody = b.CreateBlockGroup(host)
        host.InitBody(hostBody)
        let hostBlock = b.CreateBlock(hostBody)
        hostBody.SetEntryBlock(hostBlock)
        let apply = b.CreateApply(unit, initFn, FuncCallContext(), hostBlock)
        let hostExit = b.CreateExit(None, hostBlock)
        hostBlock.AppendExpressions(ArrayList<Expression>([apply, hostExit]))

        let result = Engine<LoopHeight>(host, HeightAnalysis(host)).IterateToFixpoint().getOrThrow()
        let visited = ArrayList<Int64>()
        result.VisitWith(
            { _: LoopHeight, expr: Expression, _: Int64 => visited.add(expr.nodeId) },
            { _: LoopHeight, expr: Expression, _: Int64 =>
                if (expr.nodeId == load1.nodeId) {
                    load1.DetachFromBlockOnly()
                    load2.DetachFromBlockOnly()
                }
            },
            { _: LoopHeight, _: Expression, _: Option<Block> => () }
        )
        @Expect(visited.contains(tail.nodeId), true)
        @Expect(load1.GetParentBlock().isNone(), true)
        @Expect(load2.GetParentBlock().isNone(), true)
        @Expect(initBlock.GetExpressionsRef().contains(tail), true)
    }

    @TestCase
    public func ParallelRLEIsolatesInitializerReplay(): Unit {
        let (serialCount, serialIR, serialUsers) = RunInitializerPackage(1)
        for (_ in 0..8) {
            let (count, ir, users) = RunInitializerPackage(8)
            @Expect(count, serialCount)
            @Expect(ir == serialIR, true)
            @Expect(users, serialUsers)
        }
    }

    @TestCase
    public func ParallelRLEIsolatesIndirectInitializerReplay(): Unit {
        let serialIR = RunIndirectInitializerPackage(1)
        let parallelIR = RunIndirectInitializerPackage(8)
        @Expect(parallelIR == serialIR, true)
    }

    private func RunIndirectInitializerPackage(threads: Int64): Array<UInt8> {
        let c = CHIRContext()
        let b = CHIRBuilder(c)
        let pkg = b.CreatePackage("rleIndirect")
        let ty = c.GetFuncTy(ArrayList<Type>(), c.GetUnitTy())
        let entry = { fn: Function =>
            let body = b.CreateBlockGroup(fn)
            fn.InitBody(body)
            let block = b.CreateBlock(body)
            body.SetEntryBlock(block)
            block
        }
        let callerBlock = entry(b.CreateFunction(ty, "caller"))
        let initFn = b.CreateFunction(ty, "init")
        initFn.SetFuncKind(FuncKind.INSTANCEVAR_INIT)
        let initBlock = entry(initFn)
        let intTy = c.GetInt64Ty()
        let alloc = b.CreateAllocate(c.GetRefTy(intTy), intTy, initBlock)
        let one = b.CreateConstant(intTy, IntLiteral(1), initBlock)
        let store = b.CreateStore(one.GetResult().getOrThrow(), alloc.GetResult().getOrThrow(), initBlock)
        let initLoad = b.CreateLoad(intTy, alloc.GetResult().getOrThrow(), initBlock)
        initBlock.AppendExpressions(ArrayList<Expression>([alloc, one, store, initLoad, b.CreateExit(None, initBlock)]))

        let slot = b.CreateAllocate(c.GetRefTy(ty), ty, callerBlock)
        let save = b.CreateStore(initFn, slot.GetResult().getOrThrow(), callerBlock)
        let load = b.CreateLoad(ty, slot.GetResult().getOrThrow(), callerBlock)
        let call = b.CreateApply(c.GetUnitTy(), load.GetResult().getOrThrow(), FuncCallContext(), callerBlock)
        callerBlock.AppendExpressions(ArrayList<Expression>([slot, save, load, call, b.CreateExit(None, callerBlock)]))

        let workerA = b.CreateFunction(ty, "independentA")
        let workerB = b.CreateFunction(ty, "independentB")
        for (fn in [workerA, workerB]) {
            let block = entry(fn)
            block.AppendExpression(b.CreateExit(None, block))
        }
        let rle = RedundantLoadElimination()
        @Expect(TryGetInstanceVarInitFromApply(call).isNone(), true)
        let workers = rle.GetParallelFunctions(pkg.GetGlobalFuncsWithBody())
        @Assert(workers.toArray() == [workerA, workerB])
        @Expect(rle.GetParallelFunctions(ArrayList<Function>([initFn])).isEmpty(), true)
        let count = rle.RunOnPackage(pkg, threadNum: threads)
        @Expect(count, 2)
        @Expect(refEq(call.GetCallee(), initFn), true)
        @Expect(load.GetParentBlock().isNone(), true)
        @Expect(initLoad.GetParentBlock().isNone(), true)
        var ir: Array<UInt8> = []
        try (buf = CHIRSerializer.Serialize(pkg)) {
            ir = Array<UInt8>(buf.size, { i => unsafe { buf.GetBufferPointer().read(i) } })
        }
        return ir
    }

    private func RunInitializerPackage(threads: Int64): (Int64, Array<UInt8>, Array<String>) {
        let c = CHIRContext()
        let b = CHIRBuilder(c)
        let pkg = b.CreatePackage("rle")
        let refTy = c.GetRefTy(c.GetInt64Ty())
        let global = b.CreateGlobalVar(refTy, "shared")
        let ty = c.GetFuncTy(ArrayList<Type>(), c.GetUnitTy())
        let make = { name: String => b.CreateFunction(ty, name) }
        // Interleave workers with serial functions, including callers on both sides of the initializer.
        let first = make("ctorBefore")
        let workerA = make("independentA")
        let leaf = make("leafInit")
        let initFn = make("instanceInit")
        let workerB = make("independentB")
        let last = make("ctorAfter")
        let host = make("lambdaCaller")
        first.SetFuncKind(FuncKind.CLASS_CONSTRUCTOR)
        last.SetFuncKind(FuncKind.CLASS_CONSTRUCTOR)
        leaf.SetFuncKind(FuncKind.INSTANCEVAR_INIT)
        initFn.SetFuncKind(FuncKind.INSTANCEVAR_INIT)
        let loads = ArrayList<Load>()
        for (fn in pkg.GetGlobalFunctions()) {
            let body = b.CreateBlockGroup(fn)
            fn.InitBody(body)
            let block = b.CreateBlock(body)
            body.SetEntryBlock(block)
            let alloc = b.CreateAllocate(c.GetRefTy(refTy), refTy, block)
            let slot = alloc.GetResult().getOrThrow()
            let store = b.CreateStore(global, slot, block)
            let firstLoad = b.CreateLoad(refTy, slot, block)
            let secondLoad = b.CreateLoad(refTy, slot, block)
            let use = b.CreateStore(secondLoad.GetResult().getOrThrow(), slot, block)
            loads.add(firstLoad)
            loads.add(secondLoad)
            block.AppendExpressions(ArrayList<Expression>([alloc, store, firstLoad, secondLoad, use]))
            if (refEq(fn, host)) {
                let lambda = b.CreateLambda(ty, ty, block)
                block.AppendExpression(lambda)
                let nestedBody = b.CreateBlockGroup(fn)
                lambda.InitBody(nestedBody)
                let nested = b.CreateBlock(nestedBody)
                nestedBody.SetEntryBlock(nested)
                nested.AppendExpression(b.CreateApply(c.GetUnitTy(), initFn, FuncCallContext(), nested))
                nested.AppendExpression(b.CreateExit(None, nested))
            } else if (refEq(fn, first) || refEq(fn, last) || refEq(fn, initFn)) {
                let callee = if (refEq(fn, initFn)) { leaf } else { initFn }
                block.AppendExpression(b.CreateApply(c.GetUnitTy(), callee, FuncCallContext(), block))
            }
            block.AppendExpression(b.CreateExit(None, block))
        }

        let rle = RedundantLoadElimination()
        let workers = rle.GetParallelFunctions(pkg.GetGlobalFuncsWithBody())
        @Expect(workers.toArray() == [workerA, workerB], true)
        let count = rle.RunOnPackage(pkg, threadNum: threads)
        @Expect(count, loads.size)
        for (load in loads) {
            @Expect(load.GetParentBlock().isNone(), true)
            @Expect(load.GetNumOfOperands(), 0)
        }
        let users = ArrayList<String>()
        for (user in global.GetUsers()) {
            let owner = user.GetTopLevelFunc().getOrThrow().GetIdentifier()
            users.add(owner + "/" + user.GetResult().getOrThrow().GetIdentifier())
        }
        @Expect(users.size, loads.size)
        var ir: Array<UInt8> = []
        try (buf = CHIRSerializer.Serialize(pkg)) {
            ir = Array<UInt8>(buf.size, { i => unsafe { buf.GetBufferPointer().read(i) } })
        }
        return (count, ir, users.toArray())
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
    public func FourLiveEntriesInTwoThousandSlots(): Unit {
        let c = CHIRContext()
        let b = CHIRBuilder(c)
        let fn = b.CreateFunction(c.GetFuncTy(ArrayList<Type>(), c.GetUnitTy()), "sparse")
        let seed = ConstDomain(ChildrenMap(), AllocatedRefMap(), None, AllocatedObjMap(),
            ArrayList<Ref>(), ArrayList<AbstractObject>())
        seed.SetReachable(true)
        let dense = seed.Clone()
        let params = ArrayList<Parameter>()
        let refs = ArrayList<Ref>()
        let obj = AbstractObject("target")
        for (i in 0..2000) {
            let param = b.CreateParameter(c.GetBoolTy(), DebugLocation(), fn)
            let r = Ref(GetRefName(i), false)
            params.add(param)
            refs.add(r)
            dense.SetToBound(param, false)
            dense.refMap.Set(r, RefMapValue.ObjectTarget(obj))
        }
        let lhs = seed.Clone()
        let rhs = seed.Clone()
        for (i in [1999, 127, 1023, 511]) {
            lhs.Update(params[i], ConstBoolVal(true))
            lhs.refMap.Set(refs[i], RefMapValue.ObjectTarget(obj))
        }
        for (i in [511, 1023, 127, 1999]) {
            rhs.Update(params[i], ConstBoolVal(i != 127))
            rhs.refMap.Set(refs[i], RefMapValue.ObjectTarget(obj))
        }
        let copy = lhs.Clone()
        let retained = copy.programState.At(params[127])
        @Expect(copy.Join(rhs), true)
        @Expect(copy.Join(rhs), false)
        @Expect(copy.CheckValueIsTop(params[127]), true)
        @Expect(lhs.programState.At(params[127]).ToString(), "true")
        @Expect(copy.programState.At(params[1999]).ToString(), "true")
        @Expect(copy.refMap.Find(refs[1999]), Some(0))
        copy.CopyFrom(rhs)
        @Expect(refEq(retained, copy.programState.At(params[127])), true)
        @Expect(retained.ToString(), "false")
        @Expect(copy.programState.Size(), 4)
        @Expect(copy.refMap.Size(), 4)
        @Expect(copy.programState.Find(params[0]).isNone(), true)
        @Expect(copy.refMap.Find(refs[0]).isNone(), true)
        for (i in 0..4) {
            @Expect(refEq(copy.programState.GetAt(i)[0], rhs.programState.GetAt(i)[0]), true)
            @Expect(refEq(copy.refMap.GetAt(i)[0], rhs.refMap.GetAt(i)[0]), true)
        }
        // Bound actual backing storage, independently of allocator timing.
        @Expect(lhs.programState.ValueCapacity() <= 16, true)
        @Expect(lhs.refMap.ValueCapacity() <= 16, true)
        @Expect(copy.programState.ValueCapacity() <= 16, true)
        @Expect(copy.refMap.ValueCapacity() <= 16, true)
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
