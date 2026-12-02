package cjcj::chir

import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

private class ArenaOptFixture {
    let context = CHIRContext()
    let builder: CHIRBuilder
    let fn: Function
    let pkg: Package
    let body: BlockGroup
    let entry: Block
    let intTy: Type
    let condition: Value

    init() {
        builder = CHIRBuilder(context)
        intTy = context.GetInt64Ty()
        fn = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>([context.GetBoolTy()]), context.GetUnitTy()),
            "arenaOpt", packageName: "arenaFixture")
        condition = builder.CreateParameter(context.GetBoolTy(), INVALID_LOCATION, fn)
        pkg = builder.CreatePackage("arenaFixture")
        pkg.AddGlobalFunc(fn)
        body = builder.CreateBlockGroup(fn)
        fn.InitBody(body)
        entry = builder.CreateBlock(body)
        body.SetEntryBlock(entry)
        let ret = builder.CreateAllocate(context.GetRefTy(context.GetUnitTy()), context.GetUnitTy(), entry)
        entry.AppendExpression(ret)
        fn.SetReturnValue(ret.GetResult().getOrThrow())
    }

    func Constant(block: Block, value: Int64): Value {
        let expr = builder.CreateConstant(intTy, IntLiteral(value), block)
        block.AppendExpression(expr)
        return expr.GetResult().getOrThrow()
    }

    func Allocate(block: Block): Value {
        let expr = builder.CreateAllocate(context.GetRefTy(intTy), intTy, block)
        block.AppendExpression(expr)
        return expr.GetResult().getOrThrow()
    }

    func AppendLoad(block: Block, addr: Value): Load {
        let load = builder.CreateLoad(intTy, addr, block)
        block.AppendExpression(load)
        return load
    }

    func Exit(block: Block): Unit { block.AppendExpression(builder.CreateExit(None, block)) }

    func Callee(name: String, packageName!: String = "arenaFixture", param!: Option<Type> = None): Function {
        let args = ArrayList<Type>()
        if (let Some(ty) <- param) { args.add(ty) }
        return builder.CreateFunction(context.GetFuncTy(args, intTy), name, srcCodeIdentifier: name,
            packageName: packageName)
    }

    func CheckIR(): Unit { CheckMechanismIR(fn, builder) }

    func Run(passName: String, useArena: Bool): Int64 {
        CheckIR()
        let changed = if (useArena) {
            let boundary = ChirArenaMaterializer(fn, ChirTypeArena())
            let count = match (passName) {
                case "rle" => boundary.RunRedundantLoadElimination()
                case "getOrThrow" => boundary.RunRedundantGetOrThrowElimination()
                case _ => boundary.RunUselessAllocateElimination()
            }
            boundary.Materialize(builder)
            count
        } else {
            match (passName) {
                case "rle" => RedundantLoadElimination().RunOnFunction(fn)
                case "getOrThrow" => RedundantGetOrThrowElimination(builder).RunOnFunc(fn)
                case _ =>
                    UselessAllocateElimination.RunOnPackage(pkg, builder: Some(builder))
                    0
            }
        }
        CheckIR()
        return changed
    }
}

@Test
public class ArenaLocalOptTest {
    private func Compare(run: (Bool) -> String): Unit {
        let legacy = run(false)
        @Expect(run(true), legacy)
    }

    private func DefineUnitFunction(builder: CHIRBuilder, context: CHIRContext, fn: Function): Block {
        let group = builder.CreateBlockGroup(fn)
        fn.InitBody(group)
        let block = builder.CreateBlock(group)
        group.SetEntryBlock(block)
        let ret = builder.CreateAllocate(context.GetRefTy(context.GetUnitTy()), context.GetUnitTy(), block)
        block.AppendExpression(ret)
        fn.SetReturnValue(ret.GetResult().getOrThrow())
        return block
    }

    private func AddInitializerCall(f: ArenaOptFixture): Unit {
        let c = f.context
        let b = f.builder
        let ty = c.GetFuncTy(ArrayList<Type>(), c.GetUnitTy())
        let initializer = b.CreateFunction(ty, "initializeMember", packageName: f.pkg.GetName())
        initializer.SetFuncKind(FuncKind.INSTANCEVAR_INIT)
        f.Exit(DefineUnitFunction(b, c, initializer))
        f.entry.AppendExpression(b.CreateApply(c.GetUnitTy(), initializer, FuncCallContext(), f.entry))
    }

    private func RunPackageFallback(f: ArenaOptFixture, loads!: Bool = false, getOrThrow!: Bool = false): Unit {
        f.CheckIR()
        let funcs = f.pkg.GetGlobalFuncsWithBody()
        @Expect(funcs.contains(f.fn), true)
        @Expect(RedundantLoadElimination().GetParallelFunctions(funcs).contains(f.fn), false)
        ChirArenaMaterializer.RunOnPackage(f.pkg, f.builder, 1, loads: loads, getOrThrow: getOrThrow)
        f.CheckIR()
    }

    private func LoadCase(mode: String, arena: Bool): String {
        let f = ArenaOptFixture()
        let b = f.builder
        let block = f.entry
        let address = f.Allocate(block)
        let escape = mode != "read"
        let indirect: Option<(Value, LocalVar)> = if (mode == "store") {
            let arrTy = f.context.GetRefTy(f.context.GetRawArrayTy(f.intTy))
            let arr = b.CreateParameter(arrTy, INVALID_LOCATION, f.fn)
            f.fn.SetType(f.context.GetFuncTy(ArrayList<Type>([f.context.GetBoolTy(), arrTy]), f.context.GetUnitTy()))
            let zero = f.Constant(block, 0)
            let pointer = b.CreateIntrinsic(f.context.GetRefTy(f.intTy),
                IntrisicCallContext(kind: IntrinsicKind.ARRAY_GET_REF_UNCHECKED,
                    args: ArrayList<Value>([arr, zero])), block)
            block.AppendExpression(pointer)
            Some((zero, pointer.GetResult().getOrThrow()))
        } else { None }
        if (escape) {
            let ptr = b.CreateIntrinsic(f.context.GetCPointerTy(f.intTy),
                IntrisicCallContext(kind: IntrinsicKind.INOUT_PARAM, args: ArrayList<Value>([address])), block)
            block.AppendExpression(ptr)
            block.AppendExpression(b.CreateStore(f.Constant(block, 11), address, block))
        }
        let first = f.AppendLoad(block, address)
        let normal = b.CreateBlock(f.body)
        let exceptional = b.CreateBlock(f.body)
        let args = FuncCallContext(args: ArrayList<Value>())
        if (mode == "tryCall") {
            block.AppendExpression(b.CreateTryApply(f.intTy, f.Callee("effect"), args, normal, exceptional, block))
        } else {
            if (mode == "call") {
                block.AppendExpression(b.CreateApply(f.intTy, f.Callee("effect"), args, block))
            }
            if (let Some((stored, pointer)) <- indirect) {
                block.AppendExpression(b.CreateStore(stored, pointer, block))
            }
            block.AppendExpression(b.CreateBranch(f.condition, normal, exceptional, block))
        }
        let left = f.AppendLoad(normal, address)
        let right = f.AppendLoad(exceptional, address)
        f.Exit(normal)
        f.Exit(exceptional)
        let count = f.Run("rle", arena)
        let clobbered = mode == "call" || mode == "tryCall" || mode == "store"
        @Expect(left.GetParentBlock().isSome(), clobbered)
        @Expect(right.GetParentBlock().isSome(), clobbered)
        @Expect(first.GetParentBlock().isSome(), !escape)
        @Expect(count, if (clobbered) { 1 } else if (escape) { 3 } else { 2 })
        return f.fn.ToString(0)
    }

    @TestCase public func redundantLoadControl(): Unit { Compare({ arena => LoadCase("read", arena) }) }

    @TestCase public func callInvalidation(): Unit {
        Compare({ arena => LoadCase("call", arena) })
        Compare({ arena => LoadCase("tryCall", arena) })
    }

    @TestCase public func storeInvalidation(): Unit { Compare({ arena => LoadCase("store", arena) }) }

    @TestCase public func escapedNoCallControl(): Unit { Compare({ arena => LoadCase("control", arena) }) }

    private func Diamond(conflict: Bool, arena: Bool): String {
        let f = ArenaOptFixture()
        let b = f.builder
        let address = f.Allocate(f.entry)
        let value = f.Constant(f.entry, 7)
        f.entry.AppendExpression(b.CreateStore(value, address, f.entry))
        let left = b.CreateBlock(f.body)
        let right = b.CreateBlock(f.body)
        let join = b.CreateBlock(f.body)
        f.entry.AppendExpression(b.CreateBranch(f.condition, left, right, f.entry))
        if (conflict) {
            right.AppendExpression(b.CreateStore(f.Constant(right, 8), address, right))
        }
        left.AppendExpression(b.CreateGoTo(join, left))
        right.AppendExpression(b.CreateGoTo(join, right))
        let load = f.AppendLoad(join, address)
        f.Exit(join)
        @Expect(f.Run("rle", arena), if (conflict) { 0 } else { 1 })
        @Expect(load.GetParentBlock().isSome(), conflict)
        return f.fn.ToString(0)
    }

    @TestCase public func diamondSameDefinition(): Unit { Compare({ arena => Diamond(false, arena) }) }
    @TestCase public func diamondConflictingDefinition(): Unit { Compare({ arena => Diamond(true, arena) }) }

    private func FieldAliasing(readOnly: Bool, write: Bool, arena: Bool): String {
        let f = ArenaOptFixture()
        let b = f.builder
        let c = f.context
        let def = b.CreateStructDef("arenaFixture", "Storage")
        let ty = c.GetStructTy(def, ArrayList<Type>())
        def.SetType(ty)
        def.AddInstanceVar(MemberVarInfo("item", f.intTy, isReadOnly: readOnly))
        let value = b.CreateParameter(ty, INVALID_LOCATION, f.fn)
        f.fn.SetType(c.GetFuncTy(ArrayList<Type>([c.GetBoolTy(), ty]), c.GetUnitTy()))
        let alloc = b.CreateAllocate(c.GetRefTy(ty), ty, f.entry)
        f.entry.AppendExpression(alloc)
        let address = alloc.GetResult().getOrThrow()
        f.entry.AppendExpression(b.CreateStore(value, address, f.entry))
        let path = ArrayList<UInt64>([0u64])
        if (write) {
            f.entry.AppendExpression(b.CreateStoreElementRef(f.Constant(f.entry, 3), address, path, f.entry))
        } else {
            let field = b.CreateGetElementRef(c.GetRefTy(f.intTy), address, path, f.entry)
            f.entry.AppendExpression(field)
            f.AppendLoad(f.entry, field.GetResult().getOrThrow())
        }
        let after = b.CreateLoad(ty, address, f.entry)
        f.entry.AppendExpression(after)
        f.Exit(f.entry)
        @Expect(f.Run("rle", arena), if (readOnly) { 1 } else { 0 })
        @Expect(after.GetParentBlock().isNone(), readOnly)
        return f.fn.ToString(0)
    }

    @TestCase public func mutableFieldAddressInvalidatesRoot(): Unit {
        Compare({ arena => FieldAliasing(false, false, arena) })
    }

    @TestCase public func immutableFieldAddressKeepsRoot(): Unit {
        Compare({ arena => FieldAliasing(true, false, arena) })
    }

    @TestCase public func storeElementInvalidatesRoot(): Unit {
        Compare({ arena => FieldAliasing(false, true, arena) })
    }

    @TestCase public func tupleElementStoreInvalidatesRoot(): Unit {
        CheckTupleElementStore(false)
    }

    @TestCase public func packageEntryFallbackTupleStoreElementRefInvalidatesRoot(): Unit {
        CheckTupleElementStore(true)
    }

    private func CheckTupleElementStore(fallback: Bool): Unit {
        let f = ArenaOptFixture()
        if (fallback) { AddInitializerCall(f) }
        let b = f.builder
        let block = f.entry
        let ty = f.context.GetTupleTy(ArrayList<Type>([f.intTy, f.intTy]))
        let alloc = b.CreateAllocate(f.context.GetRefTy(ty), ty, block)
        block.AppendExpression(alloc)
        let address = alloc.GetResult().getOrThrow()
        let pair = b.CreateTuple(ty, ArrayList<Value>([f.Constant(block, 1), f.Constant(block, 2)]), block)
        block.AppendExpression(pair)
        block.AppendExpression(b.CreateStore(pair.GetResult().getOrThrow(), address, block))
        let path = ArrayList<UInt64>([0u64])
        block.AppendExpression(b.CreateStoreElementRef(f.Constant(block, 9), address, path, block))
        let load = b.CreateLoad(ty, address, block)
        block.AppendExpression(load)
        let value = load.GetResult().getOrThrow()
        let field = b.CreateField(f.intTy, value, path, block)
        block.AppendExpression(field)
        f.Exit(block)

        if (fallback) {
            RunPackageFallback(f, loads: true)
        } else {
            @Expect(f.Run("rle", true), 0)
        }
        @Expect(load.GetParentBlock().isSome(), true)
        @Expect(refEq(field.GetOperand(0), value), true)
    }

    @TestCase public func nestedLambda(): Unit {
        Compare({ arena =>
            let f = ArenaOptFixture()
            let b = f.builder
            let ty = f.context.GetFuncTy(ArrayList<Type>(), f.context.GetUnitTy())
            let lambda = b.CreateLambda(ty, ty, f.entry, identifier: "inner")
            f.entry.AppendExpression(lambda)
            let body = b.CreateBlockGroup(f.fn)
            lambda.InitBody(body)
            let block = b.CreateBlock(body)
            body.SetEntryBlock(block)
            let ret = b.CreateAllocate(f.context.GetRefTy(f.context.GetUnitTy()), f.context.GetUnitTy(), block)
            block.AppendExpression(ret)
            lambda.SetReturnValue(ret.GetResult().getOrThrow())
            let addr = f.Allocate(block)
            let value = f.Constant(block, 32)
            block.AppendExpression(b.CreateStore(value, addr, block))
            let load = f.AppendLoad(block, addr)
            f.Exit(block)
            f.Exit(f.entry)
            @Expect(f.Run("rle", arena), 1)
            @Expect(load.GetParentBlock().isNone(), true)
            f.fn.ToString(0)
        })
    }

    @TestCase public func callbackArgumentInvalidatesCapturedSlot(): Unit {
        for (writes in [true, false]) {
            CheckCallbackCapture(writes, false)
        }
    }

    @TestCase public func packageEntryFallbackIndirectLambdaWriteKillsOuterSlot(): Unit {
        for (writes in [true, false]) {
            CheckCallbackCapture(writes, true)
        }
    }

    @TestCase public func arenaVArrayBuilderInitFuncKillsCapturedSlot(): Unit {
        CheckVArrayBuilderCapture(false)
    }

    @TestCase public func packageEntryFallbackVArrayBuilderInitFuncKillsCapturedSlot(): Unit {
        CheckVArrayBuilderCapture(true)
    }

    private func CheckVArrayBuilderCapture(fallback: Bool): Unit {
        let f = ArenaOptFixture()
        if (fallback) { AddInitializerCall(f) }
        let b = f.builder
        let slot = f.Allocate(f.entry)
        let ty = f.context.GetFuncTy(ArrayList<Type>([f.intTy]), f.intTy)
        let lambda = b.CreateLambda(ty, ty, f.entry, identifier: "initFunc")
        let index = b.CreateParameter(f.intTy, INVALID_LOCATION, lambda)
        lambda.AddParam(index)
        f.entry.AppendExpression(lambda)
        let body = b.CreateBlockGroup(f.fn)
        lambda.InitBody(body)
        let block = b.CreateBlock(body)
        body.SetEntryBlock(block)
        let ret = f.Allocate(block).AsLocalVar().getOrThrow()
        lambda.SetReturnValue(ret)
        block.AppendExpression(b.CreateStore(f.Constant(block, 2), slot, block))
        block.AppendExpression(b.CreateStore(index, ret, block))
        f.Exit(block)

        let size = f.Constant(f.entry, 1)
        let item = b.CreateConstant(f.intTy, NullLiteral(), f.entry)
        f.entry.AppendExpression(item)
        f.entry.AppendExpression(b.CreateStore(size, slot, f.entry))
        let arrayTy = f.context.GetVArrayTy(f.intTy, 1u64)
        f.entry.AppendExpression(b.CreateVArrayBuilder(arrayTy, size, item.GetResult().getOrThrow(),
            lambda.GetResult().getOrThrow(), f.entry))
        let load = f.AppendLoad(f.entry, slot)
        let loaded = load.GetResult().getOrThrow()
        let consume = f.Callee("consume", param: Some(f.intTy))
        let use = b.CreateApply(f.intTy, consume, FuncCallContext(args: ArrayList<Value>([loaded])), f.entry)
        f.entry.AppendExpression(use)
        f.Exit(f.entry)

        if (fallback) {
            RunPackageFallback(f, loads: true)
        } else {
            @Expect(f.Run("rle", true), 0)
        }
        @Expect(load.GetParentBlock().isSome(), true)
        @Expect(refEq(use.GetOperand(1), loaded), true)
    }

    private func CheckCallbackCapture(writes: Bool, fallback: Bool): Unit {
        let f = ArenaOptFixture()
        if (fallback) { AddInitializerCall(f) }
        let b = f.builder
        let c = f.context
        let addr = f.Allocate(f.entry)
        f.entry.AppendExpression(b.CreateStore(f.Constant(f.entry, 1), addr, f.entry))
        let unit = c.GetUnitTy()
        let ty = c.GetFuncTy(ArrayList<Type>(), unit)
        let lambda = b.CreateLambda(ty, ty, f.entry, identifier: "callback")
        f.entry.AppendExpression(lambda)
        let body = b.CreateBlockGroup(f.fn)
        lambda.InitBody(body)
        let block = b.CreateBlock(body)
        body.SetEntryBlock(block)
        let ret = b.CreateAllocate(c.GetRefTy(unit), unit, block)
        block.AppendExpression(ret)
        lambda.SetReturnValue(ret.GetResult().getOrThrow())
        if (writes) {
            block.AppendExpression(b.CreateStore(f.Constant(block, 2), addr, block))
        } else {
            f.AppendLoad(block, addr)
        }
        f.Exit(block)

        let runTy = c.GetFuncTy(ArrayList<Type>([ty]), unit)
        let run = b.CreateFunction(runTy, "run", packageName: f.pkg.GetName())
        let callback = b.CreateParameter(ty, INVALID_LOCATION, run)
        let runEntry = DefineUnitFunction(b, c, run)
        runEntry.AppendExpression(b.CreateApply(unit, callback, FuncCallContext(), runEntry))
        f.Exit(runEntry)
        let args = FuncCallContext(args: ArrayList<Value>([lambda.GetResult().getOrThrow()]))
        f.entry.AppendExpression(b.CreateApply(unit, run, args, f.entry))
        let load = f.AppendLoad(f.entry, addr)
        let loaded = load.GetResult().getOrThrow()
        let use = b.CreateStore(loaded, addr, f.entry)
        f.entry.AppendExpression(use)
        f.Exit(f.entry)

        if (fallback) {
            RunPackageFallback(f, loads: true)
        } else {
            @Expect(f.Run("rle", true), 0)
        }
        @Expect(load.GetParentBlock().isSome(), true)
        @Expect(refEq(use.GetOperand(0), loaded), true)
    }

    @TestCase public func materializerPreservesSwitchAndMetadata(): Unit {
        Compare({ arena =>
            let f = ArenaOptFixture()
            let b = f.builder
            let address = f.Allocate(f.entry)
            let value = f.Constant(f.entry, 2)
            f.entry.AppendExpression(b.CreateStore(value, address, f.entry))
            let selector = f.AppendLoad(f.entry, address)
            let same = b.CreateBlock(f.body)
            let other = b.CreateBlock(f.body)
            let jump = b.CreateMultiBranch(selector.GetResult().getOrThrow(), same, ArrayList<UInt64>([2u64, 3u64]),
                ArrayList<Block>([other, same]), f.entry)
            let loc = DebugLocation("/arena/switch.cj", 7u32, Position(3, 5), Position(3, 11),
                scopeInfo: ArrayList<Int64>([4, 6]))
            jump.SetDebugLocation(loc)
            jump.Set<GeneratedFromForIn, Bool>(true)
            f.entry.AppendExpression(jump)
            f.Exit(same)
            f.Exit(other)
            @Expect(f.Run("rle", arena), 1)
            @Expect(refEq(f.entry.GetTerminator().getOrThrow(), jump), true)
            @Expect(refEq(jump.GetOperand(0), value), true)
            @Expect(refEq(jump.GetSuccessor(0), same), true)
            @Expect(refEq(jump.GetSuccessor(1), other), true)
            @Expect(refEq(jump.GetSuccessor(2), same), true)
            @Expect(same.GetPredecessors().size, 1)
            @Expect(jump.Get<GeneratedFromForIn, Bool>(), true)
            @Expect(jump.GetDebugLocation() == loc, true)
            f.fn.ToString(0)
        })
    }

    @TestCase public func materializerReplaysOnlyJournaledEdits(): Unit {
        let f = ArenaOptFixture()
        let b = f.builder
        let slot = f.Allocate(f.entry)
        let selector = f.Constant(f.entry, 1)
        f.entry.AppendExpression(b.CreateStore(selector, slot, f.entry))
        let load = f.AppendLoad(f.entry, slot)
        let defaultTarget = b.CreateBlock(f.body)
        let caseTarget = b.CreateBlock(f.body)
        let jump = b.CreateMultiBranch(load.GetResult().getOrThrow(), defaultTarget, ArrayList<UInt64>([1u64]),
            ArrayList<Block>([caseTarget]), f.entry)
        f.entry.AppendExpression(jump)
        f.Exit(defaultTarget)
        f.Exit(caseTarget)
        f.CheckIR()

        let boundary = ChirArenaMaterializer(f.fn, ChirTypeArena())
        @Expect(boundary.RunRedundantLoadElimination(), 1)
        @Expect(refEq(jump.GetOperand(0), load.GetResult().getOrThrow()), true)
        boundary.Materialize(b)
        boundary.Materialize(b)

        @Expect(refEq(jump.GetOperand(0), selector), true)
        @Expect(refEq(jump.GetSuccessor(0), defaultTarget), true)
        @Expect(refEq(jump.GetSuccessor(1), caseTarget), true)
        @Expect(caseTarget.GetPredecessors().size, 1)
        f.CheckIR()
    }

    @TestCase public func materializerKeepsFallbackUsersInPackageOrder(): Unit {
        let c = CHIRContext()
        let b = CHIRBuilder(c)
        let pkg = b.CreatePackage("mixed")
        let refTy = c.GetRefTy(c.GetInt64Ty())
        let shared = b.CreateGlobalVar(refTy, "shared")
        let ty = c.GetFuncTy(ArrayList<Type>(), c.GetUnitTy())
        let oldUsers = ArrayList<Expression>()
        let newUsers = ArrayList<Expression>()
        // Cross a one-worker batch boundary with both replay paths.
        for (i in 0..6) {
            let fn = b.CreateFunction(ty, "mixed${i}")
            if (i % 2 == 0) { fn.SetFuncKind(FuncKind.INSTANCEVAR_INIT) }
            let group = b.CreateBlockGroup(fn)
            fn.InitBody(group)
            let block = b.CreateBlock(group)
            group.SetEntryBlock(block)
            let ret = b.CreateAllocate(c.GetRefTy(c.GetUnitTy()), c.GetUnitTy(), block)
            let alloc = b.CreateAllocate(c.GetRefTy(refTy), refTy, block)
            let slot = alloc.GetResult().getOrThrow()
            let store = b.CreateStore(shared, slot, block)
            let load = b.CreateLoad(refTy, slot, block)
            let use = b.CreateStore(load.GetResult().getOrThrow(), slot, block)
            block.AppendExpressions(ArrayList<Expression>([ret, alloc, store, load, use, b.CreateExit(None, block)]))
            fn.SetReturnValue(ret.GetResult().getOrThrow())
            oldUsers.add(store)
            newUsers.add(use)
        }
        let functions = pkg.GetGlobalFuncsWithBody()
        @Expect(functions.size, 6)
        @Expect(RedundantLoadElimination().GetParallelFunctions(functions).size, 3)
        ChirArenaMaterializer.RunOnPackage(pkg, b, 1, loads: true, getOrThrow: true)

        let users = shared.GetUsers()
        @Expect(users.size, oldUsers.size + newUsers.size)
        for (i in 0..newUsers.size) {
            @Expect(refEq(users[i], oldUsers[i]), true)
            @Expect(refEq(users[oldUsers.size + i], newUsers[i]), true)
        }
    }

    @TestCase public func packageEntryMixedReplayMatchesLegacyParallelDuplicateOperandUsers(): Unit {
        let expected = MixedDuplicateOperandUsers(false)
        let actual = MixedDuplicateOperandUsers(true)
        @Assert(actual.size, expected.size)
        for (i in 0..expected.size) {
            @Expect(actual[i], expected[i])
        }
    }

    private func MixedDuplicateOperandUsers(arena: Bool): ArrayList<Int64> {
        let c = CHIRContext()
        let b = CHIRBuilder(c)
        let pkg = b.CreatePackage("mixedDuplicateUsers")
        let refTy = c.GetRefTy(c.GetInt64Ty())
        let shared = b.CreateGlobalVar(refTy, "shared")
        let unit = c.GetUnitTy()
        let ty = c.GetFuncTy(ArrayList<Type>(), unit)
        let consume = b.CreateFunction(c.GetFuncTy(ArrayList<Type>([refTy, refTy]), unit), "consume")
        let originalUsers = ArrayList<Expression>()
        for (name in ["A", "B"]) {
            let fn = b.CreateFunction(ty, name)
            if (name == "A") { fn.SetFuncKind(FuncKind.INSTANCEVAR_INIT) }
            let block = DefineUnitFunction(b, c, fn)
            let alloc = b.CreateAllocate(c.GetRefTy(refTy), refTy, block)
            let slot = alloc.GetResult().getOrThrow()
            let store = b.CreateStore(shared, slot, block)
            let load = b.CreateLoad(refTy, slot, block)
            let args = FuncCallContext(args: ArrayList<Value>([shared, load.GetResult().getOrThrow()]))
            let use = b.CreateApply(unit, consume, args, block)
            block.AppendExpressions(ArrayList<Expression>([alloc, store, load, use, b.CreateExit(None, block)]))
            originalUsers.add(store)
            originalUsers.add(use)
        }
        let funcs = pkg.GetGlobalFuncsWithBody()
        let legacy = RedundantLoadElimination()
        let independent = legacy.GetParallelFunctions(funcs)
        @Assert(funcs.size, 2)
        @Assert(independent.size, 1)
        @Expect(refEq(independent[0], funcs[1]), true)
        if (arena) {
            ChirArenaMaterializer.RunOnPackage(pkg, b, 2, loads: true)
        } else {
            @Expect(legacy.RunOnPackage(pkg, threadNum: 2), 2)
        }

        @Assert(shared.GetUsersCount(), 6)
        let order = ArrayList<Int64>()
        for (user in shared.GetUsers()) {
            var index = 0
            while (index < originalUsers.size && !refEq(originalUsers[index], user)) {
                index++
            }
            @Assert(index < originalUsers.size, true)
            order.add(index)
        }
        return order
    }

    private func GetOrThrow(mode: String, arena: Bool): String {
        let f = ArenaOptFixture()
        let b = f.builder
        let callee = f.Callee("getOrThrow", packageName: "std.core", param: Some(f.intTy))
        let address = f.Allocate(f.entry)
        let arg = f.Constant(f.entry, 4)
        let args = FuncCallContext(args: ArrayList<Value>([arg]))
        let normal = b.CreateBlock(f.body)
        let error = b.CreateBlock(f.body)
        let first = if (mode == "successEdge") {
            b.CreateTryApply(f.intTy, callee, args, normal, error, f.entry)
        } else if (mode == "merge") {
            f.entry.AppendExpression(b.CreateBranch(f.condition, normal, error, f.entry))
            b.CreateApply(f.intTy, callee, args, normal)
        } else {
            b.CreateApply(f.intTy, callee, args, f.entry)
        }
        if (mode == "merge") {
            normal.AppendExpression(first)
            normal.AppendExpression(b.CreateGoTo(error, normal))
        } else {
            f.entry.AppendExpression(first)
        }
        if (mode == "storeCall") {
            f.entry.AppendExpression(b.CreateStore(arg, address, f.entry))
            f.entry.AppendExpression(b.CreateApply(f.intTy, f.Callee("opaque"), FuncCallContext(), f.entry))
        }
        if (mode != "successEdge" && mode != "merge") {
            f.entry.AppendExpression(b.CreateGoTo(normal, f.entry))
        }
        let target = if (mode == "merge") { error } else { normal }
        let test = if (mode == "tryRedundant") {
            let exit = b.CreateBlock(f.body)
            let expr = b.CreateTryApply(f.intTy, callee, args, exit, error, target)
            target.AppendExpression(expr)
            exit.AppendExpression(b.CreateStore(expr.GetResult().getOrThrow(), address, exit))
            f.Exit(exit)
            expr
        } else {
            let expr = b.CreateApply(f.intTy, callee, args, target)
            target.AppendExpression(expr)
            target.AppendExpression(b.CreateStore(expr.GetResult().getOrThrow(), address, target))
            f.Exit(target)
            expr
        }
        if (mode != "merge") {
            if (mode == "successEdge") {
                let onError = b.CreateApply(f.intTy, callee, args, error)
                error.AppendExpression(onError)
            }
            f.Exit(error)
        }
        @Expect(f.Run("getOrThrow", arena), if (mode == "merge") { 0 } else { 1 })
        @Expect(test.GetParentBlock().isSome(), mode == "merge")
        if (mode == "tryRedundant") {
            @Expect(normal.GetTerminator().getOrThrow().GetExprKindName(), "GoTo")
            @Expect(error.GetPredecessors().size, 0)
        }
        if (mode == "successEdge") { @Expect(error.GetExpressionsRef().size, 2) }
        return f.fn.ToString(0)
    }

    @TestCase public func getOrThrowRedundant(): Unit { Compare({ arena => GetOrThrow("ordinary", arena) }) }
    @TestCase public func getOrThrowMerge(): Unit { Compare({ arena => GetOrThrow("merge", arena) }) }
    @TestCase public func getOrThrowAfterUnrelatedStoreAndCall(): Unit {
        Compare({ arena => GetOrThrow("storeCall", arena) })
    }
    @TestCase public func getOrThrowTrySuccessOnly(): Unit { Compare({ arena => GetOrThrow("successEdge", arena) }) }
    @TestCase public func getOrThrowTryBecomesGoTo(): Unit { Compare({ arena => GetOrThrow("tryRedundant", arena) }) }

    @TestCase public func getOrThrowTrySharedSuccessorKeepsUnwrap(): Unit {
        CheckSharedSuccessorUnwrap(false)
    }

    @TestCase public func packageEntryFallbackSharedSuccessorTryApplyKeepsUnwrap(): Unit {
        CheckSharedSuccessorUnwrap(true)
    }

    private func CheckSharedSuccessorUnwrap(fallback: Bool): Unit {
        let f = ArenaOptFixture()
        if (fallback) { AddInitializerCall(f) }
        let b = f.builder
        let callee = f.Callee("getOrThrow", packageName: "std.core", param: Some(f.intTy))
        let slot = f.Allocate(f.entry)
        let args = FuncCallContext(args: ArrayList<Value>([f.Constant(f.entry, 4)]))
        let join = b.CreateBlock(f.body)
        f.entry.AppendExpression(b.CreateTryApply(f.intTy, callee, args, join, join, f.entry))
        let unwrap = b.CreateApply(f.intTy, callee, args, join)
        join.AppendExpression(unwrap)
        let value = unwrap.GetResult().getOrThrow()
        let use = b.CreateStore(value, slot, join)
        join.AppendExpression(use)
        f.Exit(join)

        if (fallback) {
            RunPackageFallback(f, getOrThrow: true)
        } else {
            @Expect(f.Run("getOrThrow", true), 0)
        }
        @Expect(unwrap.GetParentBlock().isSome(), true)
        @Expect(refEq(use.GetOperand(0), value), true)
    }

    @TestCase public func deadAllocateRemoval(): Unit {
        Compare({ arena =>
            let f = ArenaOptFixture()
            let addr = f.Allocate(f.entry)
            let value = f.Constant(f.entry, 13)
            let store = f.builder.CreateStore(value, addr, f.entry)
            f.entry.AppendExpression(store)
            f.Exit(f.entry)
            f.Run("allocate", arena)
            @Expect(store.GetParentBlock().isNone(), true)
            @Expect(f.entry.GetExpressionsRef().size, 3)
            f.fn.ToString(0)
        })
    }

    @TestCase public func usedStoreResultKeepsAllocation(): Unit {
        let f = ArenaOptFixture()
        let b = f.builder
        let addr = f.Allocate(f.entry)
        let store = b.CreateStore(f.Constant(f.entry, 13), addr, f.entry)
        f.entry.AppendExpression(store)
        let value = store.GetResult().getOrThrow()
        let callee = f.Callee("consume", param: Some(f.context.GetUnitTy()))
        let call = b.CreateApply(f.intTy, callee, FuncCallContext(args: ArrayList<Value>([value])), f.entry)
        f.entry.AppendExpression(call)
        f.Exit(f.entry)

        @Expect(f.Run("allocate", true), 0)
        @Expect(store.GetParentBlock().isSome(), true)
        @Expect(addr.AsLocalVar().getOrThrow().GetExpr().getOrThrow().GetParentBlock().isSome(), true)
        @Expect(refEq(call.GetOperand(1), value), true)
    }

    @TestCase public func liveAllocatePreservation(): Unit {
        Compare({ arena =>
            let f = ArenaOptFixture()
            let addr = f.Allocate(f.entry)
            let escaped = f.Allocate(f.entry)
            let value = f.Constant(f.entry, 13)
            f.entry.AppendExpression(f.builder.CreateStore(value, addr, f.entry))
            let read = f.AppendLoad(f.entry, addr)
            let escape = f.builder.CreateIntrinsic(f.context.GetCPointerTy(f.intTy),
                IntrisicCallContext(kind: IntrinsicKind.INOUT_PARAM, args: ArrayList<Value>([escaped])), f.entry)
            f.entry.AppendExpression(escape)
            f.Exit(f.entry)
            f.Run("allocate", arena)
            @Expect(read.GetParentBlock().isSome(), true)
            @Expect(escaped.AsLocalVar().getOrThrow().GetExpr().getOrThrow().GetParentBlock().isSome(), true)
            @Expect(escape.GetParentBlock().isSome(), true)
            f.fn.ToString(0)
        })
    }

    @TestCase public func tryAllocatePreservesLocationOnGoTo(): Unit {
        Compare({ arena =>
            let f = ArenaOptFixture()
            let b = f.builder
            let normal = b.CreateBlock(f.body)
            let error = b.CreateBlock(f.body)
            let alloc = b.CreateTryAllocate(f.context.GetRefTy(f.intTy), f.intTy, normal, error, f.entry)
            let loc = DebugLocation("/arena/fixture.cj", 31u32, Position(9, 13), Position(9, 22),
                scopeInfo: ArrayList<Int64>([11, 12]))
            alloc.SetDebugLocation(loc)
            f.entry.AppendExpression(alloc)
            f.Exit(normal)
            f.Exit(error)
            f.Run("allocate", arena)
            @Expect(f.entry.GetTerminator().getOrThrow().GetDebugLocation().ToString(), loc.ToString())
            @Expect(error.GetPredecessors().size, 0)
            f.fn.ToString(0)
        })
    }
}
