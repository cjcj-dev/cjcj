package cjcj::chir.opt

import cjcj::chir.*
import cjcj::option.{ArchType, GlobalOptions, OptimizationFlag}
import std.unittest.*
import std.unittest.testmacro.*

private let noType = UInt64(ARENA_INVALID_ID)
private let applyWords = [0u64, noType, 0u64]

@Test
class ArenaConstRlePerfTest {
    private func Propagate(f: OptPackageFixture): Unit {
        let options = GlobalOptions()
        options.target.arch = ArchType.X86_64
        options.enableCompileDebug = true
        options.SelectCHIROpt(OptimizationFlag.CONST_PROPAGATION)
        ArenaRunConstantPropagation(f.pkg, 1, opts: options)
    }

    private func Loads(f: OptPackageFixture): Int64 {
        ArenaLocalOptRunner.RunOnPackage(f.pkg, 1, loads: true, getOrThrow: false, allocates: false)
    }

    private func Slot(fn: OptBodyFixture, ty: ChirTypeId, value: ValId, block!: BlockId = 0): ValId {
        let address = fn.Value(ArenaOptRef((fn.body.Types() as ChirTypeArena).getOrThrow(), ty))
        fn.body.AppendExpr(block, ExprKind.ALLOCATE, [], result: address, payload: [UInt64(ty)])
        fn.body.AppendExpr(block, ExprKind.STORE, [value, address])
        return address
    }

    private func DebugValue(fn: OptBodyFixture, value: ValId, block!: BlockId = 0): ExprId {
        fn.body.AppendExpr(block, ExprKind.DEBUGEXPR, [value], payload: [noType])
    }

    private func ExpectLiteral(fn: OptBodyFixture, value: ValId, bits: UInt64): Unit {
        let def = fn.body.ReadValue(value).defExpr
        @Assert(ArenaKind(fn.body, def) == ExprKind.CONSTANT)
        let literal = fn.body.Operand(def, 0)
        @Expect(fn.body.Types().ReadConstant(fn.body.ReadValue(literal).meta).bits, bits)
    }

    @TestCase
    func loadForwardedStaticCalleeUpdatesApplyReceiver(): Unit {
        CheckReceiver(true)
    }

    @TestCase
    func loadForwardedInstanceCalleeKeepsApplyReceiver(): Unit {
        CheckReceiver(false)
    }

    private func CheckReceiver(isStatic: Bool): Unit {
        let f = OptPackageFixture()
        let owner = f.Nominal("Receiver")
        let attr = if (isStatic) { 1u64 << AttributeIndex(Attribute.STATIC) } else { 0u64 }
        let method = f.Decl("method", if (isStatic) { [] } else { [owner] }, f.unit,
            owner: f.types.ReadType(owner).defId, attrs: attr)
        let fn = f.Fn("caller", params: [owner])
        let body = fn.body
        let callee = fn.Ref(method)
        let sig = body.ReadValue(callee).typeId
        let address = Slot(fn, sig, callee)
        let loaded = fn.Value(sig)
        let load = body.AppendExpr(0, ExprKind.LOAD, [address], result: loaded)
        let args = if (isStatic) { [loaded] } else { [loaded, fn.params[0]] }
        let apply = body.AppendExpr(0, ExprKind.APPLY, args, payload: applyWords)
        let ok = fn.Block()
        let unwind = fn.Block()
        let checked = body.AppendExpr(0, ExprKind.TRY_APPLY, args.concat([fn.Target(ok), fn.Target(unwind)]),
            payload: applyWords)
        fn.Exit(ok)
        fn.Exit(unwind)
        ChirArenaVerifier.Verify(body)

        @Expect(Loads(f), 1)
        @Expect(body.IsDeleted(load))
        for (call in [apply, checked]) {
            @Expect(body.Operand(call, 0), callee)
            @Expect(body.WordAt(body.Payload(call), 1), if (isStatic) { UInt64(owner) } else { noType })
        }
        fn.Verify()
    }

    @TestCase
    func safeTryAddFoldsThroughPackagePass(): Unit {
        CheckTry(ExprKind.TRY_ADD, 20, 22, Some(42u64))
    }

    @TestCase
    func safeTryNumericCastFoldsThroughPackagePass(): Unit {
        CheckTry(ExprKind.TRY_NUMERIC_CAST, 42, 0, Some(42u64))
    }

    @TestCase
    func overflowingAndDividingByZeroKeepUnwind(): Unit {
        CheckTry(ExprKind.TRY_ADD, 127, 1, None)
        CheckTry(ExprKind.TRY_DIV, 12, 0, None)
        CheckTry(ExprKind.TRY_NUMERIC_CAST, 128, 0, None)
    }

    private func CheckTry(kind: ExprKind, lhs: UInt64, rhs: UInt64, expected: Option<UInt64>): Unit {
        let f = OptPackageFixture()
        let fn = f.Fn("checked")
        let body = fn.body
        let int8 = f.Ty(TypeKind.TYPE_INT8)
        let ok = fn.Block()
        let unwind = fn.Block()
        let result = fn.Value(int8)
        let inputs = if (kind == ExprKind.TRY_NUMERIC_CAST) {
            [ArenaOptLiteral(body, f.int, LiteralKind.INT, bits: lhs)]
        } else {
            [ArenaOptLiteral(body, int8, LiteralKind.INT, bits: lhs),
                ArenaOptLiteral(body, int8, LiteralKind.INT, bits: rhs)]
        }
        let term = body.AppendExpr(0, kind, inputs.concat([fn.Target(ok), fn.Target(unwind)]),
            result: result, payload: [3u64])
        let use = DebugValue(fn, result, block: ok)
        fn.Exit(ok)
        fn.Exit(unwind)
        fn.Verify()

        Propagate(f)

        if (let Some(bits) <- expected) {
            @Expect(body.IsDeleted(term))
            let go = body.ReadBlock(0).lastExpr
            @Assert(ArenaKind(body, go) == ExprKind.GOTO)
            @Expect(body.Operand(go, 0), fn.Target(ok))
            @Expect(body.ReadBlock(unwind).group, ARENA_INVALID_ID)
            @Expect(body.Operand(use, 0), result)
            ExpectLiteral(fn, result, bits)
        } else {
            @Expect(body.ReadBlock(0).lastExpr, term)
            @Expect(body.Operand(term, body.FirstSuccessor(term) + 1), fn.Target(unwind))
            @Expect(body.ReadBlock(unwind).predLen, 1u32)
        }
        fn.Verify()
    }

    @TestCase
    func readonlyGlobalAndTupleFieldFoldButMutableGlobalDoesNot(): Unit {
        let f = OptPackageFixture()
        let fn = f.Fn("globals")
        let body = fn.body
        let refTy = ArenaOptRef(f.types, f.int)
        let tupleTy = f.Ty(TypeKind.TYPE_TUPLE, args: [f.int, f.int])
        let seed = ArenaOptLiteral(body, f.int, LiteralKind.INT, bits: 42)
        var global = GlobalSlot()
        global.typeId = refTy
        global.initializerKind = 1
        global.initializer = body.ReadValue(seed).meta
        let mutable = f.types.AddGlobal(global)
        global.attrBits = 1u64 << AttributeIndex(Attribute.READONLY)
        let readonly = f.types.AddGlobal(global)
        let left = fn.Value(f.int)
        let right = fn.Value(f.int)
        body.AppendExpr(0, ExprKind.LOAD, [body.CreateValue(ARENA_GLOBAL, refTy, meta: readonly)], result: left)
        let load = body.AppendExpr(0, ExprKind.LOAD, [body.CreateValue(ARENA_GLOBAL, refTy, meta: mutable)], result: right)
        let tuple = fn.Value(tupleTy)
        body.AppendExpr(0, ExprKind.TUPLE, [right, left], result: tuple)
        let field = fn.Value(f.int)
        body.AppendExpr(0, ExprKind.FIELD, [tuple], result: field, payload: [1u64])
        DebugValue(fn, field)
        DebugValue(fn, right)
        fn.Exit(0)
        fn.Verify()

        Propagate(f)

        ExpectLiteral(fn, left, 42)
        ExpectLiteral(fn, field, 42)
        @Expect(body.ReadValue(right).defExpr, load)
        fn.Verify()
    }

    @TestCase
    func readonlyEnumTagGlobalScalarizes(): Unit {
        let f = OptPackageFixture()
        let fn = f.Fn("enumGlobal")
        let body = fn.body
        let enumTy = f.Nominal("Tag", kind: TypeKind.TYPE_ENUM)
        let refTy = ArenaOptRef(f.types, enumTy)
        let seed = ArenaOptLiteral(body, f.Ty(TypeKind.TYPE_UINT32), LiteralKind.INT, bits: 2)
        var global = GlobalSlot()
        global.typeId = refTy
        global.initializerKind = 1
        global.initializer = body.ReadValue(seed).meta
        global.attrBits = ArenaAttr(Attribute.READONLY)
        let id = f.types.AddGlobal(global)
        let loaded = fn.Value(enumTy)
        body.AppendExpr(0, ExprKind.LOAD, [body.CreateValue(ARENA_GLOBAL, refTy, meta: id)], result: loaded)
        DebugValue(fn, loaded)
        fn.Exit(0)
        fn.Verify()

        Propagate(f)

        ExpectLiteral(fn, loaded, 2)
        fn.Verify()
    }

    @TestCase
    func importedNonConstReadonlyGlobalDoesNotFoldButImportedConstAndLocalDo(): Unit {
        let f = OptPackageFixture()
        let fn = f.Fn("importedGlobals")
        let body = fn.body
        let refTy = ArenaOptRef(f.types, f.int)
        let seed = ArenaOptLiteral(body, f.int, LiteralKind.INT, bits: 42)
        let roBit = 1u64 << AttributeIndex(Attribute.READONLY)
        let importedBit = 1u64 << AttributeIndex(Attribute.IMPORTED)
        let constBit = 1u64 << AttributeIndex(Attribute.CONST)

        var global = GlobalSlot()
        global.typeId = refTy
        global.initializerKind = 1
        global.initializer = body.ReadValue(seed).meta
        global.attrBits = roBit | importedBit
        let importedReadonly = f.types.AddGlobal(global)
        global.attrBits = roBit | importedBit | constBit
        let importedConst = f.types.AddGlobal(global)
        global.attrBits = roBit
        let localReadonly = f.types.AddGlobal(global)

        let impVal = fn.Value(f.int)
        let impConstVal = fn.Value(f.int)
        let localVal = fn.Value(f.int)
        let impLoad = body.AppendExpr(0, ExprKind.LOAD,
            [body.CreateValue(ARENA_GLOBAL, refTy, meta: importedReadonly)], result: impVal)
        body.AppendExpr(0, ExprKind.LOAD,
            [body.CreateValue(ARENA_GLOBAL, refTy, meta: importedConst)], result: impConstVal)
        body.AppendExpr(0, ExprKind.LOAD,
            [body.CreateValue(ARENA_GLOBAL, refTy, meta: localReadonly)], result: localVal)
        DebugValue(fn, impVal)
        DebugValue(fn, impConstVal)
        DebugValue(fn, localVal)
        fn.Exit(0)
        fn.Verify()

        Propagate(f)

        @Expect(body.ReadValue(impVal).defExpr, impLoad)
        ExpectLiteral(fn, impConstVal, 42)
        ExpectLiteral(fn, localVal, 42)
        fn.Verify()
    }

    @TestCase
    func constAnalysisWithFoldGlobalsFalseSkipsLocalReadonlyGlobal(): Unit {
        let f = OptPackageFixture()
        let fn = f.Fn("incrementalGlobals")
        let body = fn.body
        let refTy = ArenaOptRef(f.types, f.int)
        let seed = ArenaOptLiteral(body, f.int, LiteralKind.INT, bits: 42)
        var global = GlobalSlot()
        global.typeId = refTy
        global.initializerKind = 1
        global.initializer = body.ReadValue(seed).meta
        global.attrBits = 1u64 << AttributeIndex(Attribute.READONLY)
        let localReadonly = f.types.AddGlobal(global)

        let loaded = fn.Value(f.int)
        body.AppendExpr(0, ExprKind.LOAD,
            [body.CreateValue(ARENA_GLOBAL, refTy, meta: localReadonly)], result: loaded)
        DebugValue(fn, loaded)
        fn.Exit(0)
        fn.Verify()

        let disabled = ArenaConstAnalysis(body, foldGlobals: false)
        @Expect(!disabled.Value(loaded).IsConstant())
        @Expect(disabled.Value(loaded).tag, ArenaConstCell.Top)

        let enabled = ArenaConstAnalysis(body)
        @Expect(enabled.Value(loaded).IsConstant())
        @Expect(enabled.Value(loaded).value, 42u64)
    }

    @TestCase
    func integerIdentitiesAndMatchingDoubleNegationsForwardUses(): Unit {
        let f = OptPackageFixture()
        let fn = f.Fn("identities", params: [f.int, f.bool])
        let body = fn.body
        let x = fn.params[0]
        let flag = fn.params[1]
        let zero = ArenaOptLiteral(body, f.int, LiteralKind.INT)
        let one = ArenaOptLiteral(body, f.int, LiteralKind.INT, bits: 1)
        for ((kind, rhs) in [(ExprKind.ADD, zero), (ExprKind.SUB, zero), (ExprKind.MUL, one),
            (ExprKind.DIV, one), (ExprKind.LSHIFT, zero), (ExprKind.RSHIFT, zero), (ExprKind.BITAND, x), (ExprKind.BITOR, x)]) {
            let result = fn.Value(f.int)
            body.AppendExpr(0, kind, [x, rhs], result: result, payload: [0u64])
            DebugValue(fn, result)
        }
        for ((kind, source, ty) in [(ExprKind.NOT, flag, f.bool), (ExprKind.BITNOT, x, f.int)]) {
            let inner = fn.Value(ty)
            let outer = fn.Value(ty)
            body.AppendExpr(0, kind, [source], result: inner, payload: [0u64])
            body.AppendExpr(0, kind, [inner], result: outer, payload: [0u64])
            DebugValue(fn, outer)
        }
        fn.Exit(0)
        fn.Verify()

        Propagate(f)

        var seen = 0i64
        for (expr in 0u32..body.ExprCount()) {
            if (body.IsDeleted(expr) || ArenaKind(body, expr) != ExprKind.DEBUGEXPR) { continue }
            @Expect(body.Operand(expr, 0), if (seen == 8) { flag } else { x })
            seen++
        }
        @Expect(seen, 10)
        fn.Verify()
    }

    @TestCase
    func tryAllocateAndCoreArrayRangeConstructorsPropagateFields(): Unit {
        let f = OptPackageFixture()
        let fn = f.Fn("aggregateConstruction")
        let body = fn.body
        let array = f.Nominal("Array", pkgName: "std.core", kind: TypeKind.TYPE_STRUCT)
        let range = f.Nominal("Range", pkgName: "std.core", kind: TypeKind.TYPE_STRUCT)
        let arrayRef = ArenaOptRef(f.types, array)
        let rangeRef = ArenaOptRef(f.types, range)
        let arrayInit = f.Decl("init", [arrayRef, f.int, f.int], f.unit, pkgName: "std.core",
            owner: f.types.ReadType(array).defId)
        let arraySize = f.Decl("$sizeget", [array], f.int, pkgName: "std.core",
            owner: f.types.ReadType(array).defId)
        let rangeInit = f.Decl("init", [rangeRef, f.int, f.int, f.int, f.bool, f.bool, f.bool], f.unit,
            pkgName: "std.core", owner: f.types.ReadType(range).defId)
        let ok = fn.Block()
        let unwind = fn.Block()
        let size = ArenaOptLiteral(body, f.int, LiteralKind.INT, bits: 4)
        let one = ArenaOptLiteral(body, f.int, LiteralKind.INT, bits: 1)
        let yes = ArenaOptLiteral(body, f.bool, LiteralKind.BOOL, bits: 1)
        let arraySlot = fn.Value(arrayRef)
        let rangeSlot = fn.Value(rangeRef)
        let arrayValue = fn.Value(array)
        let rangeValue = fn.Value(range)
        let count = fn.Value(f.int)
        let step = fn.Value(f.int)
        let alloc = body.AppendExpr(0, ExprKind.TRY_ALLOCATE, [fn.Target(ok), fn.Target(unwind)],
            result: arraySlot, payload: [UInt64(array)])
        fn.Apply(ok, arrayInit, args: [arraySlot, size, one])
        body.AppendExpr(ok, ExprKind.LOAD, [arraySlot], result: arrayValue)
        fn.Apply(ok, arraySize, args: [arrayValue], result: count)
        body.AppendExpr(ok, ExprKind.ALLOCATE, [], result: rangeSlot, payload: [UInt64(range)])
        fn.Apply(ok, rangeInit, args: [rangeSlot, one, size, one, yes, yes, yes])
        body.AppendExpr(ok, ExprKind.LOAD, [rangeSlot], result: rangeValue)
        body.AppendExpr(ok, ExprKind.FIELD, [rangeValue], result: step, payload: [2u64])
        DebugValue(fn, count, block: ok)
        DebugValue(fn, step, block: ok)
        fn.Exit(ok)
        fn.Exit(unwind)
        fn.Verify()

        Propagate(f)

        @Expect(body.ReadBlock(0).lastExpr, alloc)
        ExpectLiteral(fn, count, 4)
        ExpectLiteral(fn, step, 1)
        fn.Verify()
    }

    @TestCase
    func vArrayConstantIndexAndEnumTagRoundTrip(): Unit {
        let f = OptPackageFixture()
        let fn = f.Fn("immutableProjections")
        let body = fn.body
        let u32 = f.Ty(TypeKind.TYPE_UINT32)
        let en = f.Nominal("Simple", kind: TypeKind.TYPE_ENUM)
        var array = TypeSlot()
        array.kind = UInt8(TypeKindIndex(TypeKind.TYPE_VARRAY))
        array.auxBits = 2
        let arrayTy = f.types.InternType(array, [f.int])
        let varray = fn.Value(arrayTy)
        let picked = fn.Value(f.int)
        let tagged = fn.Value(en)
        let ordinal = fn.Value(u32)
        let one = ArenaOptLiteral(body, f.int, LiteralKind.INT, bits: 1)
        let two = ArenaOptLiteral(body, f.int, LiteralKind.INT, bits: 2)
        let tag = ArenaOptLiteral(body, u32, LiteralKind.INT, bits: 1)
        body.AppendExpr(0, ExprKind.VARRAY, [one, two], result: varray)
        body.AppendExpr(0, ExprKind.INTRINSIC, [varray, one], result: picked,
            payload: [0u64, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.VARRAY_GET))])
        body.AppendExpr(0, ExprKind.CLASS_STATIC_CAST, [tag], result: tagged)
        body.AppendExpr(0, ExprKind.CLASS_STATIC_CAST, [tagged], result: ordinal)
        DebugValue(fn, picked)
        DebugValue(fn, ordinal)
        fn.Exit(0)
        fn.Verify()

        Propagate(f)

        ExpectLiteral(fn, picked, 2)
        ExpectLiteral(fn, ordinal, 1)
        fn.Verify()
    }

    @TestCase
    func repeatedLambdaCallsKeepCapturedLoadsAndForwardPrivateLoads(): Unit {
        let f = OptPackageFixture()
        let fn = f.Fn("captures")
        let body = fn.body
        let one = ArenaOptLiteral(body, f.int, LiteralKind.INT, bits: 1)
        let capture = Slot(fn, f.int, one)
        let privateSlot = Slot(fn, f.int, one)
        let lambdaTy = f.Ty(TypeKind.TYPE_FUNC, args: [f.unit])
        let callable = fn.Value(lambdaTy)
        let lambda = body.AppendExpr(0, ExprKind.LAMBDA, [], result: callable,
            payload: [UInt64(lambdaTy), noType, noType, 0u64, 0u64, noType, noType])
        let nested = body.CreateGroup()
        body.SetOwnedGroups(lambda, [nested])
        let nestedEntry = body.CreateBlock(nested)
        body.SetGroupEntry(nested, nestedEntry)
        let capturedValue = fn.Value(f.int)
        let innerLoad = body.AppendExpr(nestedEntry, ExprKind.LOAD, [capture], result: capturedValue)
        DebugValue(fn, capturedValue, block: nestedEntry)
        fn.Exit(nestedEntry)

        for (_ in 0..2) {
            body.AppendExpr(0, ExprKind.APPLY, [callable], payload: applyWords)
            let loaded = fn.Value(f.int)
            body.AppendExpr(0, ExprKind.LOAD, [capture], result: loaded)
            DebugValue(fn, loaded)
            body.AppendExpr(0, ExprKind.STORE, [one, capture])
        }
        let privateValue = fn.Value(f.int)
        let privateLoad = body.AppendExpr(0, ExprKind.LOAD, [privateSlot], result: privateValue)
        let use = DebugValue(fn, privateValue)
        fn.Exit(0)
        ChirArenaVerifier.Verify(body)

        @Expect(Loads(f), 1)
        @Expect(!body.IsDeleted(innerLoad))
        @Expect(body.IsDeleted(privateLoad))
        @Expect(body.Operand(use, 0), one)
        @Expect(fn.Count(ExprKind.LOAD), 3)
        fn.Verify()
    }

    private func PropagateWith(f: OptPackageFixture, jobs: Int64): Unit {
        let options = GlobalOptions()
        options.target.arch = ArchType.X86_64
        options.enableCompileDebug = true
        options.SelectCHIROpt(OptimizationFlag.CONST_PROPAGATION)
        ArenaRunConstantPropagation(f.pkg, jobs, opts: options)
    }

    // entry(0) -> middle(4) -> last(5). Blocks 1..3 are removed and keep their arena
    // ordinals, so block ids exceed the number of reachable blocks.
    private func Tombstoned(f: OptPackageFixture, name: String, seed: UInt64): (OptBodyFixture, Array<ValId>, Array<ExprId>) {
        let fn = f.Fn(name)
        let body = fn.body
        let stale = [fn.Block(), fn.Block(), fn.Block()]
        let middle = fn.Block()
        let last = fn.Block()
        for (block in stale) { body.RemoveBlock(block) }
        let literal = ArenaOptLiteral(body, f.int, LiteralKind.INT, bits: seed)
        let slot = Slot(fn, f.int, literal)
        fn.Jump(fn.entry, middle)
        let first = fn.Value(f.int)
        let firstLoad = body.AppendExpr(middle, ExprKind.LOAD, [slot], result: first)
        let firstUse = DebugValue(fn, first, block: middle)
        fn.Jump(middle, last)
        let second = fn.Value(f.int)
        let secondLoad = body.AppendExpr(last, ExprKind.LOAD, [slot], result: second)
        let secondUse = DebugValue(fn, second, block: last)
        fn.Exit(last)
        return (fn, [literal, first, second], [firstLoad, firstUse, secondLoad, secondUse])
    }

    @TestCase
    func constMemoryRowsAreKeyedByRankNotByRemovedBlockOrdinals(): Unit {
        let f = OptPackageFixture()
        let (fn, values, _) = Tombstoned(f, "tombstones", 7)
        @Expect(Int64(fn.body.BlockCount()), 6)
        @Expect(ArenaDataflowFramework(fn.body).OrderCount(), 3)
        fn.Verify()

        Propagate(f)

        ExpectLiteral(fn, values[1], 7)
        ExpectLiteral(fn, values[2], 7)
    }

    @TestCase
    func constMemoryRowsMatchAcrossWorkerCounts(): Unit {
        let serial = OptPackageFixture()
        let parallel = OptPackageFixture()
        let serialFns = Array<(OptBodyFixture, Array<ValId>, Array<ExprId>)>(6, { i =>
            Tombstoned(serial, "tombstones${i}", UInt64(i) + 3)
        })
        let parallelFns = Array<(OptBodyFixture, Array<ValId>, Array<ExprId>)>(6, { i =>
            Tombstoned(parallel, "tombstones${i}", UInt64(i) + 3)
        })
        for ((fn, _, _) in serialFns) { fn.Verify() }
        for ((fn, _, _) in parallelFns) { fn.Verify() }

        PropagateWith(serial, 1)
        PropagateWith(parallel, 4)

        for (i in 0..serialFns.size) {
            let (one, oneValues, _) = serialFns[i]
            let (four, fourValues, _) = parallelFns[i]
            ExpectLiteral(one, oneValues[1], UInt64(i) + 3)
            ExpectLiteral(one, oneValues[2], UInt64(i) + 3)
            ExpectLiteral(four, fourValues[1], UInt64(i) + 3)
            ExpectLiteral(four, fourValues[2], UInt64(i) + 3)
            @Expect(four.body.BlockCount(), one.body.BlockCount())
            @Expect(four.body.ExprCount(), one.body.ExprCount())
            @Expect(four.body.ValueCount(), one.body.ValueCount())
            @Expect(four.Count(ExprKind.CONSTANT), one.Count(ExprKind.CONSTANT))
            @Expect(four.Count(ExprKind.LOAD), one.Count(ExprKind.LOAD))
        }
    }

    @TestCase
    func loadFactRowsAreDenseAcrossRemovedBlockOrdinals(): Unit {
        let f = OptPackageFixture()
        let (fn, values, exprs) = Tombstoned(f, "tombstoneLoads", 9)
        let body = fn.body
        ChirArenaVerifier.Verify(body)

        @Expect(Loads(f), 2)
        @Expect(body.IsDeleted(exprs[0]))
        @Expect(body.IsDeleted(exprs[2]))
        @Expect(body.Operand(exprs[1], 0), values[0])
        @Expect(body.Operand(exprs[3], 0), values[0])
        @Expect(fn.Count(ExprKind.LOAD), 0)
        fn.Verify()
    }

    @TestCase
    func loadFactRowsMatchAcrossWorkerCounts(): Unit {
        let serial = OptPackageFixture()
        let parallel = OptPackageFixture()
        let serialFns = Array<(OptBodyFixture, Array<ValId>, Array<ExprId>)>(6, { i =>
            Tombstoned(serial, "tombstoneLoads${i}", UInt64(i) + 3)
        })
        let parallelFns = Array<(OptBodyFixture, Array<ValId>, Array<ExprId>)>(6, { i =>
            Tombstoned(parallel, "tombstoneLoads${i}", UInt64(i) + 3)
        })

        let serialCount = ArenaLocalOptRunner.RunOnPackage(serial.pkg, 1, loads: true, getOrThrow: false, allocates: false)
        let parallelCount = ArenaLocalOptRunner.RunOnPackage(parallel.pkg, 4, loads: true, getOrThrow: false, allocates: false)

        @Expect(serialCount, 12)
        @Expect(parallelCount, serialCount)
        for (i in 0..serialFns.size) {
            let (one, oneValues, oneExprs) = serialFns[i]
            let (four, fourValues, fourExprs) = parallelFns[i]
            for (at in [1, 3]) {
                @Expect(one.body.Operand(oneExprs[at], 0), oneValues[0])
                @Expect(four.body.Operand(fourExprs[at], 0), fourValues[0])
            }
            @Expect(four.Count(ExprKind.LOAD), one.Count(ExprKind.LOAD))
            @Expect(four.body.ExprCount(), one.body.ExprCount())
            @Expect(four.body.ValueCount(), one.body.ValueCount())
            one.Verify()
            four.Verify()
        }
    }
}
