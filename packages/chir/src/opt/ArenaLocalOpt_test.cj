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

    var arena: Option<ChirFuncArena> = None
    var inputs: Array<Value> = []
    var expressions: Array<Expression> = []

    func Body(): ChirFuncArena { arena.getOrThrow() }

    func Expr(expr: Expression): ExprId {
        for (i in 0..expressions.size) {
            if (refEq(expressions[i], expr)) { return UInt32(i) }
        }
        throw IllegalArgumentException("missing input expression")
    }

    func ValueId(value: Value): ValId {
        for (i in 0..inputs.size) {
            if (refEq(inputs[i], value)) { return Body().ValueIdAt(UInt32(i)) }
        }
        throw IllegalArgumentException("missing input value")
    }

    func BlockIdFor(block: Block): BlockId { Body().ReadValue(ValueId(block)).meta }

    func Kept(expr: Expression): Bool { !Body().IsDeleted(Expr(expr)) }

    func Run(passName: String, wholePackage!: Bool = false): Int64 {
        let pkg: Option<ChirArenaPackage> = if (wholePackage) { Some(ChirArenaPackage.BuildFromLegacyPackageParallel(this.pkg, 1)) } else { None }
        let (body, vals, exprs) = ChirArenaImporter.ImportForMaterialization(fn, pkg?.typeArena ?? ChirTypeArena(), pkg: pkg)
        arena = Some(body)
        inputs = vals
        expressions = exprs
        let changes = if (let Some(directory) <- pkg) {
            directory.SetBody(body.FunctionId(), body)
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
        let b = f.builder
        let block = f.entry
        let first = f.Allocate(block)
        let second = f.Allocate(block)
        let value = f.Constant(block, 42)
        block.AppendExpression(b.CreateStore(value, first, block))
        let forwarded = f.AppendLoad(block, first)
        block.AppendExpression(b.CreateStore(forwarded.GetResult().getOrThrow(), second, block))
        let loaded = f.AppendLoad(block, second)
        let use = b.CreateStore(loaded.GetResult().getOrThrow(), first, block)
        block.AppendExpression(use)
        f.Exit(block)
        @Expect(f.Run("rle", wholePackage: true), 2)
        @Expect(!f.Kept(forwarded))
        @Expect(!f.Kept(loaded))
        @Expect(f.Body().Operand(f.Expr(use), 0), f.ValueId(value))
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

    private func LoadCase(mode: String): Unit {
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

        @Expect(f.Run("rle", wholePackage: fallback), 0)
        @Expect(f.Kept(load), true)
        @Expect(f.Body().Operand(f.Expr(field), 0) == f.ValueId(value), true)
    }

    @TestCase public func nestedLambda(): Unit {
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

        @Expect(f.Run("rle", wholePackage: fallback), 0)
        @Expect(f.Kept(load), true)
        @Expect(f.Body().Operand(f.Expr(use), 0) == f.ValueId(loaded), true)
    }

    @TestCase public func loadRewritePreservesSwitchAndMetadata(): Unit {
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
            let alloc = b.CreateAllocate(c.GetRefTy(ty), ty, block)
            let slot = alloc.GetResult().getOrThrow()
            let load = b.CreateLoad(ty, slot, block)
            let args = FuncCallContext(args: ArrayList<Value>([shared, load.GetResult().getOrThrow()]))
            block.AppendExpressions(ArrayList<Expression>([alloc, b.CreateStore(shared, slot, block), load,
                b.CreateApply(unit, consume, args, block), b.CreateExit(None, block)]))
        }
        let arena = ChirArenaPackage.BuildFromLegacyPackageParallel(pkg, 2)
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

        @Expect(f.Run("getOrThrow", wholePackage: fallback), 0)
        @Expect(f.Kept(unwrap), true)
        @Expect(f.Body().Operand(f.Expr(use), 0) == f.ValueId(value), true)
    }

    @TestCase public func deadAllocateRemoval(): Unit {
        let f = ArenaOptFixture()
        let addr = f.Allocate(f.entry)
        let value = f.Constant(f.entry, 13)
        let store = f.builder.CreateStore(value, addr, f.entry)
        f.entry.AppendExpression(store)
        f.Exit(f.entry)
        f.Run("allocate")
        @Expect(!f.Kept(store), true)
        @Expect(f.Body().ReadBlock(f.BlockIdFor(f.entry)).exprCount, 3u32)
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
        f.entry.AppendExpression(f.builder.CreateStore(value, addr, f.entry))
        let read = f.AppendLoad(f.entry, addr)
        let escape = f.builder.CreateIntrinsic(f.context.GetCPointerTy(f.intTy),
            IntrisicCallContext(kind: IntrinsicKind.INOUT_PARAM, args: ArrayList<Value>([escaped])), f.entry)
        f.entry.AppendExpression(escape)
        f.Exit(f.entry)
        f.Run("allocate")
        @Expect(f.Kept(read), true)
        @Expect(!f.Body().IsDeleted(f.Body().ReadValue(f.ValueId(escaped)).defExpr), true)
        @Expect(f.Kept(escape), true)
    }

    @TestCase public func tryAllocatePreservesLocationOnGoTo(): Unit {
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
        f.Run("allocate")
        @Expect(f.Body().DecodeLocation(f.Body().ReadExpr(f.Body().ReadBlock(0).lastExpr).packedLoc).ToString(), loc.ToString())
        @Expect(f.Body().ReadBlock(f.BlockIdFor(error)).predLen, 0u32)
    }
}
