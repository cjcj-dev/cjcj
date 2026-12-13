package cjcj::chir.opt

import cjcj::chir.*
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

private class ArenaOptFixture {
    let context = CHIRContext()
    let builder: CHIRBuilder
    let fn: Function
    let pkg: Package
    let body: FixtureGroup
    let entry: FixtureBlock
    let intTy: Type
    let condition: FixtureOperand

    init() {
        builder = CHIRBuilder(context)
        intTy = context.GetInt64Ty()
        fn = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>([context.GetBoolTy()]), context.GetUnitTy()),
            "arenaOpt", packageName: "arenaFixture")
        condition = builder.CreateParameter(context.GetBoolTy(), INVALID_LOCATION, fn)
        pkg = builder.CreatePackage("arenaFixture")
        pkg.AddGlobalFunc(fn)
        body = FixtureGroup(builder, fn)
        entry = body.Block()
        body.SetEntryBlock(entry)
        let ret = entry.Allocate(context.GetRefTy(context.GetUnitTy()), context.GetUnitTy())
        ret.ReturnSlot()
    }

    func Constant(block: FixtureBlock, value: Int64): FixtureOperand {
        let expr = block.Constant(intTy, IntLiteral(value))
        return expr
    }

    func Allocate(block: FixtureBlock): FixtureOperand {
        let expr = block.Allocate(context.GetRefTy(intTy), intTy)
        return expr
    }

    func AppendLoad(block: FixtureBlock, addr: FixtureOperand): FixtureInst {
        let load = block.Load(intTy, addr)
        return load
    }

    func Exit(block: FixtureBlock): Unit { block.Exit() }

    func Callee(name: String, packageName!: String = "arenaFixture", param!: Option<Type> = None): Function {
        let args = ArrayList<Type>()
        if (let Some(ty) <- param) { args.add(ty) }
        return builder.CreateFunction(context.GetFuncTy(args, intTy), name, srcCodeIdentifier: name,
            packageName: packageName)
    }

    var arena: Option<ChirFuncArena> = None
    func Body(): ChirFuncArena { arena.getOrThrow() }
    func Expr(expr: FixtureInst): ExprId { expr.id }
    func ValueId(value: FixtureOperand): ValId {
        Body().ReadExpr((value as FixtureInst).getOrThrow().id).result
    }
    func BlockIdFor(block: FixtureBlock): BlockId { block.id }

    func Kept(expr: FixtureInst): Bool { !Body().IsDeleted(Expr(expr)) }

    func Run(passName: String, wholePackage!: Bool = false): Int64 {
        let directory = FixturePackage(pkg)
        let body = directory.GetBody(directory.FindFunctionId(fn).getOrThrow()).getOrThrow()
        arena = Some(body)
        let changes = if (wholePackage) {
            ArenaLocalOptRunner.RunOnPackage(directory, 2, loads: passName == "rle",
                getOrThrow: passName == "getOrThrow", allocates: passName == "allocate")
        } else {
            match (passName) {
                case "rle" => ArenaRedundantLoadElimination.Run(body)
                case "getOrThrow" => ArenaRedundantGetOrThrowElimination.Run(body)
                case _ => ArenaUselessAllocateElimination.Run(body)
            }
        }
        ChirArenaVerifier.Verify(body)
        return changes
    }
}

@Test
public class ArenaLocalOptTest {
    @TestCase public func straightLineLoadRewriteFollowsReplacedStoreOperands(): Unit {
        let f = ArenaOptFixture()
        let block = f.entry
        let first = f.Allocate(block)
        let second = f.Allocate(block)
        let value = f.Constant(block, 42)
        block.Store(value, first)
        let forwarded = f.AppendLoad(block, first)
        block.Store(forwarded, second)
        let loaded = f.AppendLoad(block, second)
        let use = block.Store(loaded, first)
        f.Exit(block)
        @Expect(f.Run("rle", wholePackage: true), 2)
        @Expect(!f.Kept(forwarded))
        @Expect(!f.Kept(loaded))
        @Expect(f.Body().Operand(f.Expr(use), 0), f.ValueId(value))
    }

    private func DefineUnitFunction(builder: CHIRBuilder, context: CHIRContext, fn: Function): FixtureBlock {
        let group = FixtureGroup(builder, fn)
        let block = group.Block()
        group.SetEntryBlock(block)
        let ret = block.Allocate(context.GetRefTy(context.GetUnitTy()), context.GetUnitTy())
        ret.ReturnSlot()
        return block
    }

    private func AddInitializerCall(f: ArenaOptFixture): Unit {
        let c = f.context
        let b = f.builder
        let ty = c.GetFuncTy(ArrayList<Type>(), c.GetUnitTy())
        let initializer = b.CreateFunction(ty, "initializeMember", packageName: f.pkg.GetName())
        initializer.SetFuncKind(FuncKind.INSTANCEVAR_INIT)
        f.Exit(DefineUnitFunction(b, c, initializer))
        f.entry.Apply(c.GetUnitTy(), initializer)
    }

    private func LoadCase(mode: String): Unit {
        let f = ArenaOptFixture()
        let b = f.builder
        let block = f.entry
        let address = f.Allocate(block)
        let escape = mode != "read"
        let indirect: Option<(FixtureOperand, FixtureInst)> = if (mode == "store") {
            let arrTy = f.context.GetRefTy(f.context.GetRawArrayTy(f.intTy))
            let arr = b.CreateParameter(arrTy, INVALID_LOCATION, f.fn)
            f.fn.SetType(f.context.GetFuncTy(ArrayList<Type>([f.context.GetBoolTy(), arrTy]), f.context.GetUnitTy()))
            let zero = f.Constant(block, 0)
            let pointer = block.Intrinsic(f.context.GetRefTy(f.intTy), FixtureIntrinsic(kind: IntrinsicKind.ARRAY_GET_REF_UNCHECKED,
                    args: ArrayList<FixtureOperand>([arr, zero])))
            Some((zero, pointer))
        } else { None }
        if (escape) {
            block.Intrinsic(f.context.GetCPointerTy(f.intTy), FixtureIntrinsic(kind: IntrinsicKind.INOUT_PARAM, args: ArrayList<FixtureOperand>([address])))
            block.Store(f.Constant(block, 11), address)
        }
        let first = f.AppendLoad(block, address)
        let normal = f.body.Block()
        let exceptional = f.body.Block()
        let args = FixtureCall(args: ArrayList<FixtureOperand>())
        if (mode == "tryCall") {
            block.TryApply(f.intTy, f.Callee("effect"), args, normal, exceptional)
        } else {
            if (mode == "call") {
                block.Apply(f.intTy, f.Callee("effect"), args)
            }
            if (let Some((stored, pointer)) <- indirect) {
                block.Store(stored, pointer)
            }
            block.Branch(f.condition, normal, exceptional)
        }
        let left = f.AppendLoad(normal, address)
        let right = f.AppendLoad(exceptional, address)
        f.Exit(normal)
        f.Exit(exceptional)
        let count = f.Run("rle")
        let clobbered = mode == "call" || mode == "tryCall" || mode == "store"
        @Expect(f.Kept(left), clobbered)
        @Expect(f.Kept(right), clobbered)
        @Expect(f.Kept(first), !escape)
        @Expect(count, if (clobbered) { 1 } else if (escape) { 3 } else { 2 })
    }

    @TestCase public func redundantLoadControl(): Unit { LoadCase("read") }

    @TestCase public func callInvalidation(): Unit {
        LoadCase("call")
        LoadCase("tryCall")
    }

    @TestCase public func storeInvalidation(): Unit { LoadCase("store") }

    @TestCase public func escapedNoCallControl(): Unit { LoadCase("control") }

    private func Diamond(conflict: Bool): Unit {
        let f = ArenaOptFixture()
        let address = f.Allocate(f.entry)
        let value = f.Constant(f.entry, 7)
        f.entry.Store(value, address)
        let left = f.body.Block()
        let right = f.body.Block()
        let join = f.body.Block()
        f.entry.Branch(f.condition, left, right)
        if (conflict) {
            right.Store(f.Constant(right, 8), address)
        }
        left.Jump(join)
        right.Jump(join)
        let load = f.AppendLoad(join, address)
        f.Exit(join)
        @Expect(f.Run("rle"), if (conflict) { 0 } else { 1 })
        @Expect(f.Kept(load), conflict)
    }

    @TestCase public func diamondSameDefinition(): Unit { Diamond(false) }
    @TestCase public func diamondConflictingDefinition(): Unit { Diamond(true) }

    private func FieldAliasing(readOnly: Bool, write: Bool): Unit {
        let f = ArenaOptFixture()
        let b = f.builder
        let c = f.context
        let def = b.CreateStructDef("arenaFixture", "Storage")
        let ty = c.GetStructTy(def, ArrayList<Type>())
        def.SetType(ty)
        def.AddInstanceVar(MemberVarInfo("item", f.intTy, isReadOnly: readOnly))
        let value = b.CreateParameter(ty, INVALID_LOCATION, f.fn)
        f.fn.SetType(c.GetFuncTy(ArrayList<Type>([c.GetBoolTy(), ty]), c.GetUnitTy()))
        let alloc = f.entry.Allocate(c.GetRefTy(ty), ty)
        let address = alloc
        f.entry.Store(value, address)
        let path = ArrayList<UInt64>([0u64])
        if (write) {
            f.entry.StoreElementRef(f.Constant(f.entry, 3), address, path)
        } else {
            let field = f.entry.GetElementRef(c.GetRefTy(f.intTy), address, path)
            f.AppendLoad(f.entry, field)
        }
        let after = f.entry.Load(ty, address)
        f.Exit(f.entry)
        @Expect(f.Run("rle"), if (readOnly) { 1 } else { 0 })
        @Expect(!f.Kept(after), readOnly)
    }

    @TestCase public func mutableFieldAddressInvalidatesRoot(): Unit {
        FieldAliasing(false, false)
    }

    @TestCase public func immutableFieldAddressKeepsRoot(): Unit {
        FieldAliasing(true, false)
    }

    @TestCase public func storeElementInvalidatesRoot(): Unit {
        FieldAliasing(false, true)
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
        let block = f.entry
        let ty = f.context.GetTupleTy(ArrayList<Type>([f.intTy, f.intTy]))
        let alloc = block.Allocate(f.context.GetRefTy(ty), ty)
        let address = alloc
        let pair = block.Tuple(ty, ArrayList<FixtureOperand>([f.Constant(block, 1), f.Constant(block, 2)]))
        block.Store(pair, address)
        let path = ArrayList<UInt64>([0u64])
        block.StoreElementRef(f.Constant(block, 9), address, path)
        let load = block.Load(ty, address)
        let value = load
        let field = block.Field(f.intTy, value, path)
        f.Exit(block)

        @Expect(f.Run("rle", wholePackage: fallback), 0)
        @Expect(f.Kept(load), true)
        @Expect(f.Body().Operand(f.Expr(field), 0) == f.ValueId(value), true)
    }

    @TestCase public func nestedLambda(): Unit {
        let f = ArenaOptFixture()
        let b = f.builder
        let ty = f.context.GetFuncTy(ArrayList<Type>(), f.context.GetUnitTy())
        let body = FixtureGroup(b, f.fn)
        f.entry.Lambda(body, ty, ty, identifier: "inner")
        let block = body.Block()
        body.SetEntryBlock(block)
        let ret = block.Allocate(f.context.GetRefTy(f.context.GetUnitTy()), f.context.GetUnitTy())
        ret.ReturnSlot()
        let addr = f.Allocate(block)
        let value = f.Constant(block, 32)
        block.Store(value, addr)
        let load = f.AppendLoad(block, addr)
        f.Exit(block)
        f.Exit(f.entry)
        @Expect(f.Run("rle"), 1)
        @Expect(!f.Kept(load), true)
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
        let body = FixtureGroup(b, f.fn)
        let lambda = f.entry.Lambda(body, ty, ty, identifier: "initFunc")
        let index = body.ParameterOf(f.intTy, INVALID_LOCATION)
        let block = body.Block()
        body.SetEntryBlock(block)
        let ret = (f.Allocate(block) as FixtureInst).getOrThrow()
        ret.ReturnSlot()
        block.Store(f.Constant(block, 2), slot)
        block.Store(index, ret)
        f.Exit(block)

        let size = f.Constant(f.entry, 1)
        let item = f.entry.Constant(f.intTy, NullLiteral())
        f.entry.Store(size, slot)
        let arrayTy = f.context.GetVArrayTy(f.intTy, 1u64)
        f.entry.VArrayBuilder(arrayTy, size, item, lambda)
        let load = f.AppendLoad(f.entry, slot)
        let loaded = load
        let consume = f.Callee("consume", param: Some(f.intTy))
        let use = f.entry.Apply(f.intTy, consume, args: ArrayList<FixtureOperand>([loaded]))
        f.Exit(f.entry)

        @Expect(f.Run("rle", wholePackage: fallback), 0)
        @Expect(f.Kept(load), true)
        @Expect(f.Body().Operand(f.Expr(use), 1) == f.ValueId(loaded), true)
    }

    private func CheckCallbackCapture(writes: Bool, fallback: Bool): Unit {
        let f = ArenaOptFixture()
        if (fallback) { AddInitializerCall(f) }
        let b = f.builder
        let c = f.context
        let addr = f.Allocate(f.entry)
        f.entry.Store(f.Constant(f.entry, 1), addr)
        let unit = c.GetUnitTy()
        let ty = c.GetFuncTy(ArrayList<Type>(), unit)
        let body = FixtureGroup(b, f.fn)
        let lambda = f.entry.Lambda(body, ty, ty, identifier: "callback")
        let block = body.Block()
        body.SetEntryBlock(block)
        let ret = block.Allocate(c.GetRefTy(unit), unit)
        ret.ReturnSlot()
        if (writes) {
            block.Store(f.Constant(block, 2), addr)
        } else {
            f.AppendLoad(block, addr)
        }
        f.Exit(block)

        let runTy = c.GetFuncTy(ArrayList<Type>([ty]), unit)
        let run = b.CreateFunction(runTy, "run", packageName: f.pkg.GetName())
        let callback = b.CreateParameter(ty, INVALID_LOCATION, run)
        let runEntry = DefineUnitFunction(b, c, run)
        runEntry.Apply(unit, callback)
        f.Exit(runEntry)
        let args = FixtureCall(args: ArrayList<FixtureOperand>([lambda]))
        f.entry.Apply(unit, run, args)
        let load = f.AppendLoad(f.entry, addr)
        let loaded = load
        let use = f.entry.Store(loaded, addr)
        f.Exit(f.entry)

        @Expect(f.Run("rle", wholePackage: fallback), 0)
        @Expect(f.Kept(load), true)
        @Expect(f.Body().Operand(f.Expr(use), 0) == f.ValueId(loaded), true)
    }

    @TestCase public func loadRewritePreservesSwitchAndMetadata(): Unit {
        let f = ArenaOptFixture()
        let address = f.Allocate(f.entry)
        let value = f.Constant(f.entry, 2)
        f.entry.Store(value, address)
        let selector = f.AppendLoad(f.entry, address)
        let same = f.body.Block()
        let other = f.body.Block()
        let jump = f.entry.MultiBranch(selector, same, ArrayList<UInt64>([2u64, 3u64]), ArrayList<FixtureBlock>([other, same]))
        let loc = DebugLocation("/arena/switch.cj", 7u32, Position(3, 5), Position(3, 11),
            scopeInfo: ArrayList<Int64>([4, 6]))
        jump.SetDebugLocation(loc)
        jump.Annotate(CHIRFB_ANNOTATION_GENERATED_FROM_FOR_IN, 1)
        f.Exit(same)
        f.Exit(other)
        @Expect(f.Run("rle"), 1)
        @Expect(f.Body().ReadBlock(f.BlockIdFor(f.entry)).lastExpr == f.Expr(jump), true)
        @Expect(f.Body().Operand(f.Expr(jump), 0) == f.ValueId(value), true)
        let expr = f.Expr(jump)
        let first = f.Body().FirstSuccessor(expr)
        @Expect(ArenaTarget(f.Body(), expr, first), f.BlockIdFor(same))
        @Expect(ArenaTarget(f.Body(), expr, first + 1), f.BlockIdFor(other))
        @Expect(ArenaTarget(f.Body(), expr, first + 2), f.BlockIdFor(same))
        @Expect(f.Body().ReadBlock(f.BlockIdFor(same)).predLen, 1u32)
        @Expect(ArenaAnnotationBits(f.Body(), f.Body().ExprAnnotations(f.Expr(jump)), CHIRFB_ANNOTATION_GENERATED_FROM_FOR_IN, 0), 1u64)
        @Expect(f.Body().DecodeLocation(f.Body().ReadExpr(f.Expr(jump)).packedLoc) == loc, true)
    }

    @TestCase public func parallelLoadRewriteIndexesDuplicateGlobalOperands(): Unit {
        let c = CHIRContext()
        let b = CHIRBuilder(c)
        let pkg = b.CreatePackage("mixedDuplicateUsers")
        let ty = c.GetRefTy(c.GetInt64Ty())
        let shared = b.CreateGlobalVar(ty, "shared")
        let unit = c.GetUnitTy()
        let sig = c.GetFuncTy(ArrayList<Type>(), unit)
        let consume = b.CreateFunction(c.GetFuncTy(ArrayList<Type>([ty, ty]), unit), "consume")
        for (name in ["A", "B"]) {
            let fn = b.CreateFunction(sig, name)
            let block = DefineUnitFunction(b, c, fn)
            let alloc = block.Allocate(c.GetRefTy(ty), ty)
            let slot = alloc
            block.Store(shared, slot)
            let load = block.Load(ty, slot)
            let args = FixtureCall(args: ArrayList<FixtureOperand>([shared, load]))
            block.Apply(unit, consume, args)
            block.Exit()
        }
        let arena = FixturePackage(pkg, metadata: false)
        arena.EnsureGlobalUses()
        let initialBuilds = arena.globalUsesRebuildCount
        @Expect(ArenaLocalOptRunner.RunOnPackage(arena, 2, loads: true, getOrThrow: false, allocates: false), 2)
        @Expect(arena.globalUsesRebuildCount, initialBuilds)
        let users = arena.globalUses[arena.typeArena.PreparedGlobal(shared)]
        @Expect(arena.globalUsesRebuildCount, initialBuilds + 1)
        @Assert(users.size, 6)
        for (i in [0, 3]) {
            @Expect(users[i][0], users[i + 1][0])
            @Expect(users[i + 1][0], users[i + 2][0])
            @Expect(users[i + 1][1], users[i + 2][1])
        }
        @Expect(users[0][0] != users[3][0])
    }

    private func GetOrThrow(mode: String): Unit {
        let f = ArenaOptFixture()
        let callee = f.Callee("getOrThrow", packageName: "std.core", param: Some(f.intTy))
        let address = f.Allocate(f.entry)
        let arg = f.Constant(f.entry, 4)
        let args = FixtureCall(args: ArrayList<FixtureOperand>([arg]))
        let normal = f.body.Block()
        let error = f.body.Block()
        if (mode == "successEdge") {
            f.entry.TryApply(f.intTy, callee, args, normal, error)
        } else if (mode == "merge") {
            f.entry.Branch(f.condition, normal, error)
            normal.Apply(f.intTy, callee, args)
        } else {
            f.entry.Apply(f.intTy, callee, args)
        }
        if (mode == "merge") {
            normal.Jump(error)
        }
        if (mode == "storeCall") {
            f.entry.Store(arg, address)
            f.entry.Apply(f.intTy, f.Callee("opaque"))
        }
        if (mode != "successEdge" && mode != "merge") {
            f.entry.Jump(normal)
        }
        let target = if (mode == "merge") { error } else { normal }
        let test = if (mode == "tryRedundant") {
            let exit = f.body.Block()
            let expr = target.TryApply(f.intTy, callee, args, exit, error)
            exit.Store(expr, address)
            f.Exit(exit)
            expr
        } else {
            let expr = target.Apply(f.intTy, callee, args)
            target.Store(expr, address)
            f.Exit(target)
            expr
        }
        if (mode != "merge") {
            if (mode == "successEdge") {
                error.Apply(f.intTy, callee, args)
            }
            f.Exit(error)
        }
        @Expect(f.Run("getOrThrow"), if (mode == "merge") { 0 } else { 1 })
        @Expect(f.Kept(test), mode == "merge")
        if (mode == "tryRedundant") {
            @Expect(ArenaKind(f.Body(), f.Body().ReadBlock(f.BlockIdFor(normal)).lastExpr), ExprKind.GOTO)
            @Expect(f.Body().ReadBlock(f.BlockIdFor(error)).predLen, 0u32)
        }
        if (mode == "successEdge") { @Expect(f.Body().ReadBlock(f.BlockIdFor(error)).exprCount, 2u32) }
    }

    @TestCase public func getOrThrowRedundant(): Unit { GetOrThrow("ordinary") }
    @TestCase public func getOrThrowMerge(): Unit { GetOrThrow("merge") }
    @TestCase public func getOrThrowAfterUnrelatedStoreAndCall(): Unit {
        GetOrThrow("storeCall")
    }
    @TestCase public func getOrThrowTrySuccessOnly(): Unit { GetOrThrow("successEdge") }
    @TestCase public func getOrThrowTryBecomesGoTo(): Unit { GetOrThrow("tryRedundant") }

    @TestCase public func getOrThrowTrySharedSuccessorKeepsUnwrap(): Unit {
        CheckSharedSuccessorUnwrap(false)
    }

    @TestCase public func packageEntryFallbackSharedSuccessorTryApplyKeepsUnwrap(): Unit {
        CheckSharedSuccessorUnwrap(true)
    }

    private func CheckSharedSuccessorUnwrap(fallback: Bool): Unit {
        let f = ArenaOptFixture()
        if (fallback) { AddInitializerCall(f) }
        let callee = f.Callee("getOrThrow", packageName: "std.core", param: Some(f.intTy))
        let slot = f.Allocate(f.entry)
        let args = FixtureCall(args: ArrayList<FixtureOperand>([f.Constant(f.entry, 4)]))
        let join = f.body.Block()
        f.entry.TryApply(f.intTy, callee, args, join, join)
        let unwrap = join.Apply(f.intTy, callee, args)
        let value = unwrap
        let use = join.Store(value, slot)
        f.Exit(join)

        @Expect(f.Run("getOrThrow", wholePackage: fallback), 0)
        @Expect(f.Kept(unwrap), true)
        @Expect(f.Body().Operand(f.Expr(use), 0) == f.ValueId(value), true)
    }

    @TestCase public func deadAllocateRemoval(): Unit {
        let f = ArenaOptFixture()
        let addr = f.Allocate(f.entry)
        let value = f.Constant(f.entry, 13)
        let store = f.entry.Store(value, addr)
        f.Exit(f.entry)
        f.Run("allocate")
        @Expect(!f.Kept(store), true)
        @Expect(f.Body().ReadBlock(f.BlockIdFor(f.entry)).exprCount, 3u32)
    }

    @TestCase public func usedStoreResultKeepsAllocation(): Unit {
        let f = ArenaOptFixture()
        let addr = f.Allocate(f.entry)
        let store = f.entry.Store(f.Constant(f.entry, 13), addr)
        let value = store
        let callee = f.Callee("consume", param: Some(f.context.GetUnitTy()))
        let call = f.entry.Apply(f.intTy, callee, args: ArrayList<FixtureOperand>([value]))
        f.Exit(f.entry)

        @Expect(f.Run("allocate"), 0)
        @Expect(f.Kept(store), true)
        @Expect(!f.Body().IsDeleted(f.Body().ReadValue(f.ValueId(addr)).defExpr), true)
        @Expect(f.Body().Operand(f.Expr(call), 1) == f.ValueId(value), true)
    }

    @TestCase public func liveAllocatePreservation(): Unit {
        let f = ArenaOptFixture()
        let addr = f.Allocate(f.entry)
        let escaped = f.Allocate(f.entry)
        let value = f.Constant(f.entry, 13)
        f.entry.Store(value, addr)
        let read = f.AppendLoad(f.entry, addr)
        let escape = f.entry.Intrinsic(f.context.GetCPointerTy(f.intTy), FixtureIntrinsic(kind: IntrinsicKind.INOUT_PARAM, args: ArrayList<FixtureOperand>([escaped])))
        f.Exit(f.entry)
        f.Run("allocate")
        @Expect(f.Kept(read), true)
        @Expect(!f.Body().IsDeleted(f.Body().ReadValue(f.ValueId(escaped)).defExpr), true)
        @Expect(f.Kept(escape), true)
    }

    @TestCase public func tryAllocatePreservesLocationOnGoTo(): Unit {
        let f = ArenaOptFixture()
        let normal = f.body.Block()
        let error = f.body.Block()
        let alloc = f.entry.TryAllocate(f.context.GetRefTy(f.intTy), f.intTy, normal, error)
        let loc = DebugLocation("/arena/fixture.cj", 31u32, Position(9, 13), Position(9, 22),
            scopeInfo: ArrayList<Int64>([11, 12]))
        alloc.SetDebugLocation(loc)
        f.Exit(normal)
        f.Exit(error)
        f.Run("allocate")
        @Expect(f.Body().DecodeLocation(f.Body().ReadExpr(f.Body().ReadBlock(0).lastExpr).packedLoc).ToString(), loc.ToString())
        @Expect(f.Body().ReadBlock(f.BlockIdFor(error)).predLen, 0u32)
    }
}
