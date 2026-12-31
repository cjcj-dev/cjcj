package cjcj::chir.opt

import cjcj::chir.*
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

private class ArenaOptFixture {
    let builder = OptIR("arenaFixture")
    let context: ChirTypeArena
    let fn: OptFn
    let pkg: ChirArenaPackage
    let body: OptGroup
    let entry: OptBlock
    let intTy: ChirTypeId
    let condition: IrVal

    init() {
        context = builder.types
        intTy = context.GetInt64Ty()
        fn = builder.Declare(context.GetFuncTy([context.GetBoolTy()], context.GetUnitTy()),
            "arenaOpt", packageName: "arenaFixture")
        pkg = builder.pkg
        body = fn.Group()
        condition = fn.Param(0)
        entry = body.Block()
        let ret = entry.Allocate(context.GetRefTy(context.GetUnitTy()), context.GetUnitTy())
        entry.group.ReturnSlot(ret)
    }

    func Constant(block: OptBlock, value: Int64): IrVal {
        return block.Int(intTy, value)
    }

    func Allocate(block: OptBlock): IrVal {
        return block.Allocate(context.GetRefTy(intTy), intTy)
    }

    func AppendLoad(block: OptBlock, addr: IrVal): IrVal {
        return block.Load(intTy, addr)
    }

    func Exit(block: OptBlock): Unit { block.Exit() }

    func Callee(name: String, packageName!: String = "arenaFixture", param!: Option<ChirTypeId> = None): OptFn {
        let args = param.map({ ty => [ty] }) ?? Array<ChirTypeId>()
        return builder.Declare(context.GetFuncTy(args, intTy), name, srcCodeIdentifier: name,
            packageName: packageName)
    }

    func OptionGetOrThrow(param!: Option<ChirTypeId> = None): OptFn {
        let optDef = builder.Nominal(CustomDefKind.TYPE_ENUM, "std.core", "Option", source: "Option")
        let fn = Callee("getOrThrow", packageName: "std.core", param: param)
        fn.SetOwner(optDef)
        return fn
    }

    // Removed values can lose their defining expression during a rewrite.
    private var originalDefs = Array<ExprId>()
    func Body(): ChirFuncArena { fn.body }
    func Expr(value: IrVal): ExprId { originalDefs[Int64(ArenaValueIndex(value.id))] }
    func ValueId(value: IrVal): ValId { value.id }
    func BlockIdFor(block: OptBlock): BlockId { block.id }

    func Kept(expr: IrVal): Bool { !Body().IsDeleted(Expr(expr)) }

    func Run(passName: String, wholePackage!: Bool = false): Int64 {
        let directory = builder.Finish()
        let body = directory.GetBody(fn.id).getOrThrow()
        originalDefs = Array<ExprId>(Int64(body.ValueCount()), { i => body.ReadValue(body.ValueIdAt(UInt32(i))).defExpr })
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

    private func DefineUnitFunction(context: ChirTypeArena, fn: OptFn): OptBlock {
        let group = fn.Group()
        let block = group.Block()
        let ret = block.Allocate(context.GetRefTy(context.GetUnitTy()), context.GetUnitTy())
        block.group.ReturnSlot(ret)
        return block
    }

    private func AddInitializerCall(f: ArenaOptFixture): Unit {
        let c = f.context
        let b = f.builder
        let ty = c.GetFuncTy([], c.GetUnitTy())
        let initializer = b.Declare(ty, "initializeMember", packageName: f.pkg.name)
        initializer.SetFuncKind(FuncKind.INSTANCEVAR_INIT)
        f.Exit(DefineUnitFunction(c, initializer))
        f.entry.Apply(c.GetUnitTy(), initializer)
    }

    private func LoadCase(mode: String): Unit {
        let f = ArenaOptFixture()
        let block = f.entry
        let address = f.Allocate(block)
        let escape = mode != "read"
        let indirect: Option<(IrVal, IrVal)> = if (mode == "store") {
            let arrTy = f.context.GetRefTy(f.context.GetRawArrayTy(f.intTy, 1))
            let arr = f.fn.AddParam(arrTy)
            var row = f.context.ReadFunction(f.fn.id)
            row.signature = f.context.GetFuncTy([f.context.GetBoolTy(), arrTy], f.context.GetUnitTy())
            f.context.SetFunction(f.fn.id, row)
            let zero = f.Constant(block, 0)
            let pointer = block.emit.CreateIntrinsic(f.context.GetRefTy(f.intTy),
                IntrinsicKind.ARRAY_GET_REF_UNCHECKED, [arr, zero], [], block.id)
            Some((zero, pointer))
        } else { None }
        if (escape) {
            block.emit.CreateIntrinsic(f.context.GetCPointerTy(f.intTy), IntrinsicKind.INOUT_PARAM, [address], [], block.id)
            block.Store(f.Constant(block, 11), address)
        }
        let first = f.AppendLoad(block, address)
        let normal = f.body.Block()
        let exceptional = f.body.Block()
        let args = ArenaCallContext()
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

    // INOUT_PARAM publishes the slot, so only the intrinsic under test decides
    // whether its facts survive.
    private func EscapedSlot(f: ArenaOptFixture): (IrVal, IrVal, IrVal, IrVal) {
        let c = f.context
        let block = f.entry
        let arrTy = c.GetRefTy(c.GetRawArrayTy(f.intTy, 1))
        let arr = f.fn.AddParam(arrTy)
        var row = c.ReadFunction(f.fn.id)
        row.signature = c.GetFuncTy([c.GetBoolTy(), arrTy], c.GetUnitTy())
        c.SetFunction(f.fn.id, row)
        let address = f.Allocate(block)
        block.emit.CreateIntrinsic(c.GetCPointerTy(f.intTy), IntrinsicKind.INOUT_PARAM, [address], [], block.id)
        return (arr, address, f.Constant(block, 0), f.Constant(block, 11))
    }

    private func IntrinsicResult(f: ArenaOptFixture, kind: IntrinsicKind): ChirTypeId {
        match (kind) {
            case IntrinsicKind.OBJECT_REFEQ | IntrinsicKind.RAW_ARRAY_REFEQ | IntrinsicKind.IS_NULL |
                IntrinsicKind.ATOMIC_INT64_CAS => f.context.GetBoolTy()
            case IntrinsicKind.ARRAY_SET | IntrinsicKind.ARRAY_SET_UNCHECKED | IntrinsicKind.ARRAY_BUILT_IN_COPY_TO |
                IntrinsicKind.ATOMIC_INT64_STORE => f.context.GetUnitTy()
            case _ => f.intTy
        }
    }

    private func IntrinsicCase(kind: IntrinsicKind, args: (IrVal, IrVal, IrVal) -> Array<IrVal>, preserved: Bool): Unit {
        let f = ArenaOptFixture()
        let block = f.entry
        let (arr, address, index, value) = EscapedSlot(f)
        let sink = f.Allocate(block)
        let ty = IntrinsicResult(f, kind)
        let emit = { target: OptBlock =>
            target.emit.CreateIntrinsic(ty, kind, args(arr, index, value), [f.intTy], target.id)
        }
        let first = f.AppendLoad(block, address)
        emit(block)
        let second = f.AppendLoad(block, address)
        block.Store(value, address)
        emit(block)
        let third = f.AppendLoad(block, address)
        let use = block.Store(third, sink)
        let normal = f.body.Block()
        let other = f.body.Block()
        block.Branch(f.condition, normal, other)
        emit(normal)
        let left = f.AppendLoad(normal, address)
        let right = f.AppendLoad(other, address)
        f.Exit(normal)
        f.Exit(other)
        @Expect(f.Run("rle"), if (preserved) { 4 } else { 1 })
        @Expect(f.Kept(first))
        @Expect(f.Kept(second), !preserved)
        @Expect(f.Kept(third), !preserved)
        @Expect(f.Kept(left), !preserved)
        @Expect(!f.Kept(right))
        let forwarded = if (preserved) { value } else { third }
        @Expect(f.Body().Operand(f.Expr(use), 0), f.ValueId(forwarded))
    }

    private func TryIntrinsicCase(kind: IntrinsicKind, args: (IrVal, IrVal, IrVal) -> Array<IrVal>, preserved: Bool): Unit {
        let f = ArenaOptFixture()
        let block = f.entry
        let (arr, address, index, value) = EscapedSlot(f)
        block.Store(value, address)
        let ok = f.body.Block()
        let error = f.body.Block()
        block.emit.CreateTryIntrinsic(IntrinsicResult(f, kind), kind, args(arr, index, value), [f.intTy], ok.id,
            error.id, block.id)
        let left = f.AppendLoad(ok, address)
        let right = f.AppendLoad(error, address)
        f.Exit(ok)
        f.Exit(error)
        @Expect(f.Run("rle"), if (preserved) { 2 } else { 0 })
        @Expect(f.Kept(left), !preserved)
        @Expect(f.Kept(right), !preserved)
    }

    @TestCase public func readOnlyIntrinsicsKeepEscapedSlotFacts(): Unit {
        IntrinsicCase(IntrinsicKind.ARRAY_SIZE, { a, _, _ => [a] }, true)
        IntrinsicCase(IntrinsicKind.OBJECT_REFEQ, { a, _, _ => [a, a] }, true)
        IntrinsicCase(IntrinsicKind.RAW_ARRAY_REFEQ, { a, _, _ => [a, a] }, true)
        IntrinsicCase(IntrinsicKind.IS_NULL, { a, _, _ => [a] }, true)
        IntrinsicCase(IntrinsicKind.ARRAY_GET, { a, i, _ => [a, i] }, true)
        IntrinsicCase(IntrinsicKind.ARRAY_GET_UNCHECKED, { a, i, _ => [a, i] }, true)
        IntrinsicCase(IntrinsicKind.OVERFLOW_WRAPPING_ADD, { _, i, v => [i, v] }, true)
        TryIntrinsicCase(IntrinsicKind.ARRAY_GET, { a, i, _ => [a, i] }, true)
    }

    @TestCase public func writingOrSynchronizingIntrinsicsInvalidateEscapedSlot(): Unit {
        IntrinsicCase(IntrinsicKind.ARRAY_SET, { a, i, v => [a, i, v] }, false)
        IntrinsicCase(IntrinsicKind.ARRAY_SET_UNCHECKED, { a, i, v => [a, i, v] }, false)
        IntrinsicCase(IntrinsicKind.ARRAY_BUILT_IN_COPY_TO, { a, i, v => [a, a, i, i, v] }, false)
        IntrinsicCase(IntrinsicKind.ATOMIC_INT64_LOAD, { a, _, _ => [a] }, false)
        IntrinsicCase(IntrinsicKind.ATOMIC_INT64_STORE, { a, _, v => [a, v] }, false)
        IntrinsicCase(IntrinsicKind.ATOMIC_INT64_CAS, { a, i, v => [a, i, v] }, false)
        IntrinsicCase(IntrinsicKind.NOT_IMPLEMENTED, { _, _, v => [v] }, false)
        IntrinsicCase(IntrinsicKind.BLACK_BOX, { _, _, v => [v] }, false)
        // Any other arity is not a plain element read.
        IntrinsicCase(IntrinsicKind.ARRAY_GET, { a, i, v => [a, i, v] }, false)
        TryIntrinsicCase(IntrinsicKind.ARRAY_SET, { a, i, v => [a, i, v] }, false)
        TryIntrinsicCase(IntrinsicKind.ARRAY_GET, { a, i, v => [a, i, v] }, false)
    }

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
        let def = b.Nominal(CustomDefKind.TYPE_STRUCT, "arenaFixture", "Storage")
        let ty = c.GetStructTy(def, [])
        b.SetNominalType(def, ty)
        b.Field(def, "item", f.intTy, isReadOnly: readOnly)
        let value = f.fn.AddParam(ty)
        var row = f.context.ReadFunction(f.fn.id)
        row.signature = c.GetFuncTy([c.GetBoolTy(), ty], c.GetUnitTy())
        f.context.SetFunction(f.fn.id, row)
        let alloc = f.entry.Allocate(c.GetRefTy(ty), ty)
        let address = alloc
        f.entry.Store(value, address)
        let path = [0u64]
        if (write) {
            f.entry.emit.CreateStoreElementRef(f.Constant(f.entry, 3), address, path, f.entry.id)
        } else {
            let field = f.entry.emit.CreateGetElementRef(c.GetRefTy(f.intTy), address, path, f.entry.id)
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

    // A by-name member store must kill the root slot's store fact, while an
    // unrelated non-escaping slot keeps forwarding across it.
    @TestCase public func storeElementByNameInvalidatesRoot(): Unit {
        let f = ArenaOptFixture()
        let b = f.builder
        let c = f.context
        let def = b.Nominal(CustomDefKind.TYPE_STRUCT, "arenaFixture", "NamedStorage")
        let ty = c.GetStructTy(def, [])
        b.SetNominalType(def, ty)
        b.Field(def, "item", f.intTy)
        let value = f.fn.AddParam(ty)
        var row = f.context.ReadFunction(f.fn.id)
        row.signature = c.GetFuncTy([c.GetBoolTy(), ty], c.GetUnitTy())
        f.context.SetFunction(f.fn.id, row)
        let address = f.entry.Allocate(c.GetRefTy(ty), ty)
        let other = f.Allocate(f.entry)
        let five = f.Constant(f.entry, 5)
        f.entry.Store(value, address)
        f.entry.Store(five, other)
        f.entry.emit.CreateStoreElementByName(f.Constant(f.entry, 3), address, ["item"], f.entry.id)
        let after = f.entry.Load(ty, address)
        let kept = f.AppendLoad(f.entry, other)
        let use = f.entry.Store(kept, other)
        f.Exit(f.entry)
        @Expect(f.Run("rle"), 1)
        @Expect(f.Kept(after), true)
        @Expect(f.Kept(kept), false)
        @Expect(f.Body().Operand(f.Expr(use), 0), f.ValueId(five))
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
        let ty = f.context.GetTupleTy([f.intTy, f.intTy])
        let alloc = block.Allocate(f.context.GetRefTy(ty), ty)
        let address = alloc
        let pair = block.emit.CreateTuple(ty, [f.Constant(block, 1), f.Constant(block, 2)], block.id)
        block.Store(pair, address)
        let path = [0u64]
        block.emit.CreateStoreElementRef(f.Constant(block, 9), address, path, block.id)
        let load = block.Load(ty, address)
        let value = load
        let field = block.emit.CreateField(f.intTy, value, path, block.id)
        f.Exit(block)

        @Expect(f.Run("rle", wholePackage: fallback), 0)
        @Expect(f.Kept(load), true)
        @Expect(f.Body().Operand(f.Expr(field), 0) == f.ValueId(value), true)
    }

    @TestCase public func nestedLambda(): Unit {
        let f = ArenaOptFixture()
        let ty = f.context.GetFuncTy([], f.context.GetUnitTy())
        let body = f.fn.Group()
        f.entry.emit.CreateLambda(ty, ty, body.id, f.entry.id, identifier: "inner")
        let block = body.Block()
        let ret = block.Allocate(f.context.GetRefTy(f.context.GetUnitTy()), f.context.GetUnitTy())
        block.group.ReturnSlot(ret)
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
        let slot = f.Allocate(f.entry)
        let ty = f.context.GetFuncTy([f.intTy], f.intTy)
        let body = f.fn.Group()
        let lambda = f.entry.emit.CreateLambda(ty, ty, body.id, f.entry.id, identifier: "initFunc")
        let index = f.fn.emit.CreateParameter(f.intTy, INVALID_LOCATION, body.id)
        let block = body.Block()
        let ret = f.Allocate(block)
        block.group.ReturnSlot(ret)
        block.Store(f.Constant(block, 2), slot)
        block.Store(index, ret)
        f.Exit(block)

        let size = f.Constant(f.entry, 1)
        let item = f.fn.emit.CreateNullConstant(f.intTy, f.entry.id)
        f.entry.Store(size, slot)
        let arrayTy = f.context.GetVArrayTy(f.intTy, 1u64)
        f.fn.emit.CreateVArrayBuilder(arrayTy, size, item, lambda, f.entry.id)
        let load = f.AppendLoad(f.entry, slot)
        let loaded = load
        let consume = f.Callee("consume", param: Some(f.intTy))
        let use = f.entry.Apply(f.intTy, consume, args: [loaded])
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
        let ty = c.GetFuncTy([], unit)
        let body = f.fn.Group()
        let lambda = f.entry.emit.CreateLambda(ty, ty, body.id, f.entry.id, identifier: "callback")
        let block = body.Block()
        let ret = block.Allocate(c.GetRefTy(unit), unit)
        block.group.ReturnSlot(ret)
        if (writes) {
            block.Store(f.Constant(block, 2), addr)
        } else {
            f.AppendLoad(block, addr)
        }
        f.Exit(block)

        let runTy = c.GetFuncTy([ty], unit)
        let run = b.Declare(runTy, "run", packageName: f.pkg.name)
        let runEntry = DefineUnitFunction(c, run)
        run.emit.CreateApply(unit, run.Param(0), ArenaCallContext(), runEntry.id)
        f.Exit(runEntry)
        let args = ArenaCallContext(args: [lambda])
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
        let jump = f.entry.emit.CreateMultiBranch(selector, same.id, [2u64, 3u64], [other.id, same.id], f.entry.id)
        let loc = DebugLocation("/arena/switch.cj", 7u32, Position(3, 5), Position(3, 11),
            scopeInfo: ArrayList<Int64>([4, 6]))
        f.fn.body.SetExprLocation(jump, f.fn.emit.Encode(loc))
        f.fn.body.SetExprAnnotations(jump, [ArenaAnnotationSlot(CHIRFB_ANNOTATION_GENERATED_FROM_FOR_IN, 1)])
        f.Exit(same)
        f.Exit(other)
        @Expect(f.Run("rle"), 1)
        @Expect(f.Body().ReadBlock(f.BlockIdFor(f.entry)).lastExpr == jump, true)
        @Expect(f.Body().Operand(jump, 0) == f.ValueId(value), true)
        let expr = jump
        let first = f.Body().FirstSuccessor(expr)
        @Expect(ArenaTarget(f.Body(), expr, first), f.BlockIdFor(same))
        @Expect(ArenaTarget(f.Body(), expr, first + 1), f.BlockIdFor(other))
        @Expect(ArenaTarget(f.Body(), expr, first + 2), f.BlockIdFor(same))
        @Expect(f.Body().ReadBlock(f.BlockIdFor(same)).predLen, 1u32)
        @Expect(ArenaAnnotationBits(f.Body(), f.Body().ExprAnnotations(jump), CHIRFB_ANNOTATION_GENERATED_FROM_FOR_IN, 0), 1u64)
        @Expect(f.Body().DecodeLocation(f.Body().ReadExpr(jump).packedLoc) == loc, true)
    }

    @TestCase public func parallelLoadRewriteIndexesDuplicateGlobalOperands(): Unit {
        let b = OptIR("mixedDuplicateUsers")
        let c = b.types
        let ty = c.GetRefTy(c.GetInt64Ty())
        let shared = b.Global(ty, "shared")
        let unit = c.GetUnitTy()
        let sig = c.GetFuncTy([], unit)
        let consume = b.Declare(c.GetFuncTy([ty, ty], unit), "consume")
        for (name in ["A", "B"]) {
            let fn = b.Declare(sig, name)
            let block = DefineUnitFunction(c, fn)
            let alloc = block.Allocate(c.GetRefTy(ty), ty)
            let slot = alloc
            block.Store(fn.Global(shared), slot)
            let load = block.Load(ty, slot)
            let args = ArenaCallContext(args: [fn.Global(shared), load])
            block.Apply(unit, consume, args)
            block.Exit()
        }
        let arena = b.Finish()
        arena.EnsureGlobalUses()
        @Expect(ArenaLocalOptRunner.RunOnPackage(arena, 2, loads: true, getOrThrow: false, allocates: false), 2)
        @Expect(arena.UsesNeedRebuild())
        let users = arena.globalUses[shared]
        @Expect(!arena.UsesNeedRebuild())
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
        let callee = f.OptionGetOrThrow(param: Some(f.intTy))
        let address = f.Allocate(f.entry)
        let arg = f.Constant(f.entry, 4)
        let args = ArenaCallContext(args: [arg])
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
        let callee = f.OptionGetOrThrow(param: Some(f.intTy))
        let slot = f.Allocate(f.entry)
        let args = ArenaCallContext(args: [f.Constant(f.entry, 4)])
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
        let call = f.entry.Apply(f.intTy, callee, args: [value])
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
        let escape = f.entry.emit.CreateIntrinsic(f.context.GetCPointerTy(f.intTy), IntrinsicKind.INOUT_PARAM, [escaped], [], f.entry.id)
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
        let alloc = f.fn.emit.CreateTryAllocate(f.context.GetRefTy(f.intTy), f.intTy, normal.id, error.id, f.entry.id)
        let loc = DebugLocation("/arena/fixture.cj", 31u32, Position(9, 13), Position(9, 22),
            scopeInfo: ArrayList<Int64>([11, 12]))
        f.entry.Locate(alloc, loc)
        f.Exit(normal)
        f.Exit(error)
        f.Run("allocate")
        @Expect(f.Body().DecodeLocation(f.Body().ReadExpr(f.Body().ReadBlock(0).lastExpr).packedLoc).ToString(), loc.ToString())
        @Expect(f.Body().ReadBlock(f.BlockIdFor(error)).predLen, 0u32)
    }

    @TestCase public func inheritedFinalizerKeepsSubclassAllocation(): Unit {
        let f = ArenaOptFixture()
        let c = f.context
        let baseDef = f.builder.Nominal(CustomDefKind.TYPE_CLASS, "arenaFixture", "BaseFinal")
        let baseTy = c.GetClassTy(baseDef, [])
        f.builder.SetNominalType(baseDef, baseTy)
        let fin = f.builder.Declare(c.GetFuncTy([c.GetRefTy(baseTy)], c.GetUnitTy()), "~init",
            srcCodeIdentifier: "~init", packageName: "arenaFixture")
        fin.SetOwner(baseDef)
        fin.SetFuncKind(FuncKind.FINALIZER)
        c.AddDefMethod(baseDef, fin.id)

        let subDef = f.builder.Nominal(CustomDefKind.TYPE_CLASS, "arenaFixture", "SubFinal")
        let subTy = c.GetClassTy(subDef, [])
        f.builder.SetNominalType(subDef, subTy)
        var subRow = c.ReadDefinition(subDef)
        subRow.superClass = baseTy
        c.SetDefinition(subDef, subRow)

        let alloc = f.entry.Allocate(c.GetRefTy(subTy), subTy)
        f.Exit(f.entry)
        @Expect(f.Run("allocate"), 0)
        @Expect(f.Kept(alloc), true)
    }

    @TestCase public func getOrThrowRejectsNonOptionOrTwoArgAndInvalidatesRefOnStoreAndCall(): Unit {
        // 1) Non-Option class getOrThrow in std.core must NOT be eliminated.
        let f1 = ArenaOptFixture()
        let futDef = f1.builder.Nominal(CustomDefKind.TYPE_CLASS, "std.core", "Future")
        let futGet = f1.Callee("getOrThrow", packageName: "std.core", param: Some(f1.intTy))
        futGet.SetOwner(futDef)
        let v1 = f1.Constant(f1.entry, 1)
        f1.entry.Apply(f1.intTy, futGet, args: [v1])
        let secondFut = f1.entry.Apply(f1.intTy, futGet, args: [v1])
        f1.Exit(f1.entry)
        @Expect(f1.Run("getOrThrow"), 0)
        @Expect(f1.Kept(secondFut), true)

        // 2) Two-argument Option::getOrThrow(exception) must NOT be eliminated.
        let f2 = ArenaOptFixture()
        let optDef2 = f2.builder.Nominal(CustomDefKind.TYPE_ENUM, "std.core", "Option")
        let twoArg = f2.builder.Declare(f2.context.GetFuncTy([f2.intTy, f2.intTy], f2.intTy),
            "getOrThrowWithEx", srcCodeIdentifier: "getOrThrow", packageName: "std.core")
        twoArg.SetOwner(optDef2)
        let a2 = f2.Constant(f2.entry, 1)
        let b2 = f2.Constant(f2.entry, 2)
        f2.entry.Apply(f2.intTy, twoArg, args: [a2, b2])
        let secondTwo = f2.entry.Apply(f2.intTy, twoArg, args: [a2, b2])
        f2.Exit(f2.entry)
        @Expect(f2.Run("getOrThrow"), 0)
        @Expect(f2.Kept(secondTwo), true)

        // 3) Ref-typed Option receiver is invalidated by intervening STORE and APPLY.
        let f3 = ArenaOptFixture()
        let refTy = f3.context.GetRefTy(f3.intTy)
        let refGet = f3.OptionGetOrThrow(param: Some(refTy))
        let slot = f3.Allocate(f3.entry)
        let val = f3.Constant(f3.entry, 7)
        f3.entry.Store(val, slot)
        f3.entry.Apply(f3.intTy, refGet, args: [slot])
        f3.entry.Store(f3.Constant(f3.entry, 8), slot)
        let afterStore = f3.entry.Apply(f3.intTy, refGet, args: [slot])
        f3.entry.Apply(f3.intTy, f3.Callee("mutator"))
        let afterCall = f3.entry.Apply(f3.intTy, refGet, args: [slot])
        f3.Exit(f3.entry)
        @Expect(f3.Run("getOrThrow"), 0)
        @Expect(f3.Kept(afterStore), true)
        @Expect(f3.Kept(afterCall), true)
    }
}
