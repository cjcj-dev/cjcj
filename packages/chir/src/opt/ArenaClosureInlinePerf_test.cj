package cjcj::chir.opt

import cjcj::chir.*
import cjcj::option.{GlobalOptions, OptimizationLevel}
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

private let inlineAbsent = UInt64(ARENA_INVALID_ID)
private let inlineApply = [0u64, inlineAbsent, 0u64]

private func ClosureInlineType(types: ChirTypeArena, kind: TypeKind, args: Array<ChirTypeId>): ChirTypeId {
    var row = TypeSlot()
    row.kind = UInt8(TypeKindIndex(kind))
    if (kind == TypeKind.TYPE_RAWARRAY) { row.auxBits = 1 }
    return types.InternType(row, args)
}

private class ClosureInlineFixture {
    let types = ChirTypeArena()
    let pkg: ChirArenaPackage
    let int: ChirTypeId
    let bool: ChirTypeId
    let callback: ChirTypeId
    let raw: ChirTypeId

    init() {
        pkg = ChirArenaPackage(types, name: "closure.inline.test")
        int = ClosureInlineType(types, TypeKind.TYPE_INT64, [])
        bool = ClosureInlineType(types, TypeKind.TYPE_BOOLEAN, [])
        callback = ClosureInlineType(types, TypeKind.TYPE_FUNC, [int, int])
        raw = ArenaOptRef(types, ClosureInlineType(types, TypeKind.TYPE_RAWARRAY, [int]))
    }

    func Owner(name: String): DefId {
        var def = DefSlot()
        def.kind = 2
        def.name = types.strings.Intern(name)
        def.sourceName = def.name
        def.packageName = types.strings.Intern(pkg.name)
        let id = types.ReserveDefinition(def)
        var ty = TypeSlot()
        ty.kind = UInt8(TypeKindIndex(TypeKind.TYPE_CLASS))
        ty.defId = id
        def.typeId = types.InternType(ty, [])
        types.SetDefinition(id, def)
        pkg.AddDefinition(id)
        return id
    }

    func Function(name: String, params: Array<ChirTypeId>, ret: ChirTypeId,
        pkgName!: String = "closure.inline.test",
        owner!: DefId = ARENA_INVALID_ID,
        generics!: Array<ChirTypeId> = []): (ChirFuncArena, BlockId, Array<ValId>) {
        var row = FuncSlot()
        row.name = types.strings.Intern("@" + name)
        row.sourceName = types.strings.Intern(name)
        row.linkageName = row.sourceName
        row.packageName = types.strings.Intern(pkgName)
        row.signature = ClosureInlineType(types, TypeKind.TYPE_FUNC, params.concat([ret]))
        row.genericParams = types.StoreDeclarationIds(generics)
        row.defined = true
        row.owner = owner
        let id = types.AddFunction(row)
        if (owner != ARENA_INVALID_ID) { types.AddDefMethod(owner, id) }
        let body = ChirFuncArena(types, functionId: id)
        let group = body.CreateGroup()
        let entry = body.CreateBlock(group)
        body.SetRootGroup(group)
        body.SetGroupEntry(group, entry)
        let values = Array<ValId>(params.size, { i => body.CreateValue(ARENA_PARAMETER, params[i], meta: UInt32(i)) })
        body.SetGroupParameters(group, values)
        pkg.AddFunctionBody(id, body)
        return (body, entry, values)
    }

    func Lambda(body: ChirFuncArena, block: BlockId): (ValId, BlockId, ValId) {
        let group = body.CreateGroup()
        let entry = body.CreateBlock(group)
        body.SetGroupEntry(group, entry)
        let name = UInt64(types.strings.Intern("_CLinitElement"))
        let value = Value(body, block, ExprKind.LAMBDA, [], callback,
            payload: [UInt64(callback), name, UInt64(types.strings.Intern("$lambda")), 1u64,
                0u64, inlineAbsent, inlineAbsent])
        body.SetOwnedGroups(body.ReadValue(value).defExpr, [group])
        let param = body.CreateValue(ARENA_PARAMETER, int, meta: 0)
        body.SetGroupParameters(group, [param])
        return (value, entry, param)
    }

    func Value(body: ChirFuncArena, block: BlockId, kind: ExprKind, operands: Array<ValId>, ty: ChirTypeId,
        payload!: Array<UInt64> = [], loc!: UInt64 = 0): ValId {
        let value = body.CreateValue(ARENA_LOCAL, ty)
        body.AppendExpr(block, kind, operands, result: value, payload: payload, loc: loc)
        return value
    }

    func Ref(body: ChirFuncArena, fn: ChirFuncArena): ValId {
        let id = fn.FunctionId()
        return body.CreateValue(ARENA_FUNCTION, types.ReadFunction(id).signature, meta: id)
    }

    func Int(body: ChirFuncArena, block: BlockId, number: UInt64): ValId {
        Value(body, block, ExprKind.CONSTANT, [ArenaOptLiteral(body, int, LiteralKind.INT, bits: number)], int)
    }

    func Allocate(body: ChirFuncArena, block: BlockId, ty: ChirTypeId): ValId {
        Value(body, block, ExprKind.ALLOCATE, [], ArenaOptRef(types, ty), payload: [UInt64(ty)])
    }

    func Exit(body: ChirFuncArena, block: BlockId, value: ValId): Unit {
        body.AppendExpr(block, ExprKind.EXIT, [value])
    }

    func Instructions(body: ChirFuncArena, kind: ExprKind): Array<ExprId> {
        let found = ArrayList<ExprId>()
        for (id in 0..body.ExprCount()) {
            if (!body.IsDeleted(id) && ArenaExprKind(body.ReadExpr(id).kind) == kind) { found.add(id) }
        }
        return found.toArray()
    }

    func LambdaEnvironments(): Array<DefId> {
        pkg.definitions.toArray().filter({ id => types.ReadString(types.ReadDefinition(id).name).startsWith("$Cl") })
    }

    func CheckNoLiftedCallback(): Unit {
        // The retained helper declaration can still need abstract function bases.
        @Expect(LambdaEnvironments().size, 0)
        for (id in 0..types.FunctionCount()) {
            let name = types.ReadString(types.ReadFunction(id).name)
            @Expect(!name.startsWith("@_CLinitElement"))
            @Expect(!name.endsWith("$i"))
        }
    }

    func ArrayHelper(): ChirFuncArena {
        let (helper, entry, params) = Function("arrayInitByFunction", [raw, callback], raw, pkgName: "std.core")
        let root = helper.RootGroup()
        let head = helper.CreateBlock(root)
        let initialize = helper.CreateBlock(root)
        let done = helper.CreateBlock(root)
        let returned = Allocate(helper, entry, raw)
        helper.SetGroupParameters(root, params, returnValue: returned)
        let counter = Allocate(helper, entry, int)
        helper.AppendExpr(entry, ExprKind.STORE, [Int(helper, entry, 0), counter])
        helper.AppendExpr(entry, ExprKind.GOTO, [helper.ReadBlock(head).value])
        let current = Value(helper, head, ExprKind.LOAD, [counter], int)
        let length = Value(helper, head, ExprKind.INTRINSIC, [params[0]], int,
            payload: [0u64, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.ARRAY_SIZE))])
        let inRange = Value(helper, head, ExprKind.LT, [current, length], bool, payload: [0u64])
        helper.AppendExpr(head, ExprKind.BRANCH,
            [inRange, helper.ReadBlock(initialize).value, helper.ReadBlock(done).value],
            payload: [UInt64(SourceExprIndex(SourceExpr.WHILE_EXPR))])
        let element = Value(helper, initialize, ExprKind.APPLY, [params[1], current], int, payload: inlineApply)
        helper.AppendExpr(initialize, ExprKind.INTRINSIC, [params[0], current, element],
            payload: [0u64, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.ARRAY_SET))])
        let next = Value(helper, initialize, ExprKind.ADD, [current, Int(helper, initialize, 1)], int, payload: [2u64])
        helper.AppendExpr(initialize, ExprKind.STORE, [next, counter])
        helper.AppendExpr(initialize, ExprKind.GOTO, [helper.ReadBlock(head).value])
        helper.AppendExpr(done, ExprKind.STORE, [params[0], returned])
        helper.AppendExpr(done, ExprKind.EXIT, [])
        return helper
    }

    func Run(): Unit {
        let opts = GlobalOptions()
        opts.SetOptimizationLevel(OptimizationLevel.O2)
        for (id in 0..types.FunctionCount()) { pkg.GetBody(id).getOrThrow().Freeze(verify: true) }
        ArenaClosureConversion.RunOnPackage(pkg, opts: opts)
        for (id in 0..types.FunctionCount()) {
            if (let Some(body) <- pkg.GetBody(id)) { ChirArenaVerifier.Verify(body) }
        }
    }
}

@Test
class ArenaClosureInlinePerfTest {
    @TestCase
    func smallAndFrozenCallsDoNotConsumeCallerBudget(): Unit {
        let f = ClosureInlineFixture()
        let (medium, mediumEntry, mediumArgs) = f.Function("medium", [f.int], f.int)
        let (tiny, tinyEntry, tinyArgs) = f.Function("getter", [f.int], f.int)
        let (frozen, frozenEntry, frozenArgs) = f.Function("frozen", [f.int], f.int, pkgName: "dependency")
        let (option, optionEntry, optionArgs) = f.Function("getOrThrow", [f.int], f.int,
            pkgName: "std.core", owner: f.Owner("Option"))
        f.pkg.srcCodeImportedFuncs.add(frozen.FunctionId())
        for ((body, entry, value, count) in [(medium, mediumEntry, mediumArgs[0], 5),
            (tiny, tinyEntry, tinyArgs[0], 0), (frozen, frozenEntry, frozenArgs[0], 5),
            (option, optionEntry, optionArgs[0], 12)]) {
            var sum = value
            for (_ in 0..count) {
                let one = f.Int(body, entry, 1)
                sum = f.Value(body, entry, ExprKind.ADD, [sum, one], f.int, payload: [2u64])
            }
            f.Exit(body, entry, sum)
        }
        let (caller, entry, args) = f.Function("manyCalls", [f.int], f.int)
        var sum = args[0]
        for (_ in 0..70) {
            sum = f.Value(caller, entry, ExprKind.APPLY, [f.Ref(caller, medium), sum], f.int, payload: inlineApply)
        }
        for (callee in [tiny, frozen, option]) {
            sum = f.Value(caller, entry, ExprKind.APPLY, [f.Ref(caller, callee), sum], f.int, payload: inlineApply)
        }
        f.Exit(caller, entry, sum)

        ArenaFunctionInline(f.pkg).RunOnPackage()

        let calls = f.Instructions(caller, ExprKind.APPLY)
        @Expect(calls.size, 6)
        @Expect(calls.filter({ call => caller.ReadValue(caller.Operand(call, 0)).meta != medium.FunctionId() }).size, 0)
        ChirArenaVerifier.Verify(caller)
    }

    @TestCase
    func twoArrayConstructorWrappersExposeCallbacksAtEachCaller(): Unit {
        let f = ClosureInlineFixture()
        let helper = f.ArrayHelper()
        let (array, arrayEntry, arrayArgs) = f.Function("init", [f.raw, f.callback], f.raw,
            pkgName: "std.core", owner: f.Owner("Array"))
        let (list, listEntry, listArgs) = f.Function("init", [f.raw, f.callback], f.raw,
            pkgName: "std.collection", owner: f.Owner("ArrayList"))
        let (target, targetEntry, targetArgs) = f.Function("element", [f.int], f.int)
        f.Exit(target, targetEntry, targetArgs[0])
        for ((body, entry, args, callee) in [(array, arrayEntry, arrayArgs, helper), (list, listEntry, listArgs, array)]) {
            let result = f.Value(body, entry, ExprKind.APPLY, [f.Ref(body, callee), args[0], args[1]], f.raw,
                payload: inlineApply)
            f.Exit(body, entry, result)
        }
        let (caller, entry, args) = f.Function("makeLists", [f.raw, f.callback], f.raw)
        let known = f.Ref(caller, target)
        let first = f.Value(caller, entry, ExprKind.APPLY, [f.Ref(caller, list), args[0], known], f.raw, payload: inlineApply)
        let second = f.Value(caller, entry, ExprKind.APPLY, [f.Ref(caller, list), first, known], f.raw, payload: inlineApply)
        let result = f.Value(caller, entry, ExprKind.APPLY, [f.Ref(caller, list), second, args[1]], f.raw, payload: inlineApply)
        f.Exit(caller, entry, result)

        ArenaFunctionInline(f.pkg).RunOnPackage()

        let calls = f.Instructions(caller, ExprKind.APPLY)
        @Assert(calls.size, 1)
        @Expect(caller.ReadValue(caller.Operand(calls[0], 0)).meta, helper.FunctionId())
        let writes = f.Instructions(caller, ExprKind.INTRINSIC).filter({ expr =>
            caller.WordAt(caller.Payload(expr), 1) == UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.ARRAY_SET))
        })
        @Expect(writes.size, 2)
        ChirArenaVerifier.Verify(caller)
    }

    @TestCase
    func singleCallerWithKnownFunctionArgumentEliminatesIndirectCall(): Unit {
        for (known in [true, false]) {
            let f = ClosureInlineFixture()
            let (target, targetEntry, targetParams) = f.Function("identity", [f.int], f.int)
            f.Exit(target, targetEntry, targetParams[0])
            let (helper, helperEntry, helperParams) = f.Function("applyKnown", [f.callback, f.int], f.int)
            var next = helperParams[1]
            for (_ in 0..42) {
                let one = f.Int(helper, helperEntry, 1)
                next = f.Value(helper, helperEntry, ExprKind.ADD, [next, one], f.int, payload: [2u64])
            }
            let mapped = f.Value(helper, helperEntry, ExprKind.APPLY, [helperParams[0], next], f.int,
                payload: inlineApply)
            f.Exit(helper, helperEntry, mapped)
            let (caller, callerEntry, callerParams) = f.Function("runApply", [f.callback, f.int], f.int)
            let callback = if (known) { f.Ref(caller, target) } else { callerParams[0] }
            let value = f.Value(caller, callerEntry, ExprKind.APPLY, [f.Ref(caller, helper), callback, callerParams[1]],
                f.int, payload: inlineApply)
            f.Exit(caller, callerEntry, value)

            ArenaFunctionInline(f.pkg).RunOnPackage()

            let calls = f.Instructions(caller, ExprKind.APPLY)
            if (known) {
                @Expect(calls.size, 0)
                @Expect(f.Instructions(caller, ExprKind.ADD).size, 42)
            } else {
                @Assert(calls.size, 1)
                @Expect(caller.ReadValue(caller.Operand(calls[0], 0)).meta, helper.FunctionId())
            }
            ChirArenaVerifier.Verify(caller)
        }
    }

    @TestCase
    func arrayInitializerAndCapturedCallbackShareCaller(): Unit {
        let f = ClosureInlineFixture()
        let helper = f.ArrayHelper()
        let (caller, entry, _) = f.Function("makeArray", [f.int], f.raw)
        let root = caller.RootGroup()
        let returned = f.Allocate(caller, entry, f.raw)
        caller.SetGroupParameters(root, ArenaOptParameters(caller, caller.ReadGroup(root)), returnValue: returned)
        let size = f.Int(caller, entry, 256)
        let captured = f.Int(caller, entry, 13)
        let array = f.Value(caller, entry, ExprKind.RAW_ARRAY_ALLOCATE, [size], f.raw, payload: [UInt64(f.int)])
        let (lambda, child, index) = f.Lambda(caller, entry)
        let lambdaSlot = f.Allocate(caller, child, f.int)
        caller.SetGroupParameters(caller.ReadBlock(child).group, [index], returnValue: lambdaSlot)
        let loc = DebugLocation("/makeArray.cj", 1u32, Position(12u32, 18u32), Position(12u32, 36u32))
        let sum = f.Value(caller, child, ExprKind.ADD, [captured, index], f.int, payload: [2u64],
            loc: caller.EncodeLocation(loc))
        caller.AppendExpr(child, ExprKind.STORE, [sum, lambdaSlot])
        caller.AppendExpr(child, ExprKind.EXIT, [])
        caller.AppendExpr(entry, ExprKind.DEBUGEXPR, [lambda], payload: [UInt64(f.types.strings.Intern("callback"))])
        let result = f.Value(caller, entry, ExprKind.APPLY, [f.Ref(caller, helper), array, lambda], f.raw,
            payload: inlineApply)
        caller.AppendExpr(entry, ExprKind.STORE, [result, returned])
        caller.AppendExpr(entry, ExprKind.EXIT, [])

        f.Run()

        let remainingHelperCalls = f.Instructions(caller, ExprKind.APPLY).size
        @Assert(remainingHelperCalls, 0)
        @Assert(f.Instructions(caller, ExprKind.INVOKE).size, 0)
        f.CheckNoLiftedCallback()
        @Expect(caller.ReadGroup(root).returnValue, returned)
        let adds = f.Instructions(caller, ExprKind.ADD)
        @Assert(adds.size, 2)
        let calculation = adds.filter({ expr => caller.Operand(expr, 0) == captured })
        @Assert(calculation.size, 1)
        let writes = f.Instructions(caller, ExprKind.INTRINSIC).filter({ expr =>
            caller.WordAt(caller.Payload(expr), 1) == UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.ARRAY_SET))
        })
        @Assert(writes.size, 1)
        @Expect(caller.Operand(writes[0], 0), array)
        @Expect(caller.Operand(writes[0], 1), caller.Operand(calculation[0], 1))
        let loadedElement = caller.ReadValue(caller.Operand(writes[0], 2)).defExpr
        @Assert(ArenaExprKind(caller.ReadExpr(loadedElement).kind) == ExprKind.LOAD)
        let elementSlot = caller.Operand(loadedElement, 0)
        @Expect(f.Instructions(caller, ExprKind.STORE).filter({ expr =>
            caller.Operand(expr, 0) == caller.ReadExpr(calculation[0]).result &&
            caller.Operand(expr, 1) == elementSlot
        }).size, 1)
        @Expect(caller.DecodeLocation(caller.ReadExpr(calculation[0]).packedLoc) == loc)
        @Expect(caller.ReadBlock(caller.ReadLink(writes[0]).parent).group, caller.RootGroup())
        @Expect(caller.ReadBlock(caller.ReadLink(calculation[0]).parent).group, caller.RootGroup())
    }

    @TestCase
    func escapingAndMultiplyUsedCallbacksAreLifted(): Unit {
        let f = ClosureInlineFixture()
        let (escaping, escapeEntry, escapeParams) = f.Function("escape", [f.int], f.callback)
        let (escaped, escapeChild, _) = f.Lambda(escaping, escapeEntry)
        f.Exit(escaping, escapeChild, escapeParams[0])
        f.Exit(escaping, escapeEntry, escaped)
        let helper = f.ArrayHelper()
        let (multiple, multiEntry, multiParams) = f.Function("twice", [f.raw, f.int], f.raw)
        let (shared, multiChild, _) = f.Lambda(multiple, multiEntry)
        f.Exit(multiple, multiChild, multiParams[1])
        let callee = f.Ref(multiple, helper)
        f.Value(multiple, multiEntry, ExprKind.APPLY, [callee, multiParams[0], shared], f.raw, payload: inlineApply)
        let second = f.Value(multiple, multiEntry, ExprKind.APPLY, [callee, multiParams[0], shared], f.raw,
            payload: inlineApply)
        f.Exit(multiple, multiEntry, second)

        f.Run()

        for ((body, count) in [(escaping, 1), (multiple, 2)]) {
            @Expect(f.Instructions(body, ExprKind.LAMBDA).size, 0)
            let allocations = f.Instructions(body, ExprKind.ALLOCATE)
            @Assert(allocations.size, count)
            for (allocation in allocations) {
                let ty = UInt32(body.WordAt(body.Payload(allocation), 0))
                let def = f.types.ReadDefinition(f.types.ReadType(ty).defId)
                @Expect(f.types.ReadString(def.name).startsWith("$Cl"))
                @Expect(def.members.len, 1u32)
            }
        }
        @Expect(f.Instructions(multiple, ExprKind.APPLY).size, 2)
    }

    @TestCase
    func mutableCaptureSharesOriginalStorage(): Unit {
        let f = ClosureInlineFixture()
        let (helper, helperEntry, params) = f.Function("applyAt", [f.callback, f.int], f.int)
        let applied = f.Value(helper, helperEntry, ExprKind.APPLY, params, f.int, payload: inlineApply)
        f.Exit(helper, helperEntry, applied)
        let (caller, entry, args) = f.Function("modify", [f.int], f.int)
        let slot = f.Allocate(caller, entry, f.int)
        caller.AppendExpr(entry, ExprKind.STORE, [args[0], slot])
        let (lambda, child, index) = f.Lambda(caller, entry)
        let old = f.Value(caller, child, ExprKind.LOAD, [slot], f.int)
        let newValue = f.Value(caller, child, ExprKind.ADD, [old, index], f.int, payload: [2u64])
        caller.AppendExpr(child, ExprKind.STORE, [newValue, slot])
        f.Exit(caller, child, newValue)
        f.Value(caller, entry, ExprKind.APPLY, [f.Ref(caller, helper), lambda, args[0]], f.int, payload: inlineApply)
        f.Exit(caller, entry, f.Value(caller, entry, ExprKind.LOAD, [slot], f.int))

        f.Run()

        @Assert(f.Instructions(caller, ExprKind.APPLY).size, 0)
        f.CheckNoLiftedCallback()
        let loads = f.Instructions(caller, ExprKind.LOAD)
        @Expect(loads.size, 2)
        for (load in loads) { @Expect(caller.Operand(load, 0), slot) }
        let stores = f.Instructions(caller, ExprKind.STORE).filter({ expr => caller.Operand(expr, 1) == slot })
        @Expect(stores.size, 2)
    }

    @TestCase
    func helperWithConcreteTypeArgumentAndGenericBodyStaysLifted(): Unit {
        let f = ClosureInlineFixture()
        var genericRow = TypeSlot()
        genericRow.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
        genericRow.binderId = f.types.ReserveBinder()
        genericRow.nameId = f.types.strings.Intern("T")
        let generic = f.types.InternType(genericRow, [])
        let (helper, helperEntry, params) = f.Function("applyGeneric", [f.callback, f.int], f.int,
            generics: [generic])
        let _ = f.Allocate(helper, helperEntry, generic)
        let applied = f.Value(helper, helperEntry, ExprKind.APPLY, params, f.int, payload: inlineApply)
        f.Exit(helper, helperEntry, applied)
        let (caller, entry, args) = f.Function("callGeneric", [f.int], f.int)
        let (lambda, child, index) = f.Lambda(caller, entry)
        f.Exit(caller, child, f.Value(caller, child, ExprKind.ADD, [args[0], index], f.int, payload: [2u64]))
        let instantiation = caller.StoreIds([f.int]).Pack()
        let result = f.Value(caller, entry, ExprKind.APPLY, [f.Ref(caller, helper), lambda, args[0]], f.int,
            payload: [instantiation, inlineAbsent, 0u64])
        f.Exit(caller, entry, result)

        f.Run()

        let calls = f.Instructions(caller, ExprKind.APPLY)
        @Assert(calls.size, 1)
        @Expect(caller.ReadValue(caller.Operand(calls[0], 0)).meta, helper.FunctionId())
        let argsSpan = ArenaSpan.Unpack(caller.WordAt(caller.Payload(calls[0]), 0))
        @Assert(argsSpan.len, 1u32)
        @Expect(caller.IdAt(argsSpan, 0), f.int)
        @Expect(f.LambdaEnvironments().size, 1)
        for (allocate in f.Instructions(caller, ExprKind.ALLOCATE)) {
            @Expect(caller.WordAt(caller.Payload(allocate), 0) != UInt64(generic))
        }
    }

    @TestCase
    func repeatedHelperParameterInlinesBothCalls(): Unit {
        let f = ClosureInlineFixture()
        let (helper, helperEntry, params) = f.Function("applyTwice", [f.callback, f.int], f.int)
        let first = f.Value(helper, helperEntry, ExprKind.APPLY, params, f.int, payload: inlineApply)
        let second = f.Value(helper, helperEntry, ExprKind.APPLY, [params[0], first], f.int, payload: inlineApply)
        f.Exit(helper, helperEntry, second)
        let (caller, entry, args) = f.Function("runApplyTwice", [f.int], f.int)
        let (lambda, child, index) = f.Lambda(caller, entry)
        f.Exit(caller, child, f.Value(caller, child, ExprKind.ADD, [args[0], index], f.int, payload: [2u64]))
        let result = f.Value(caller, entry, ExprKind.APPLY, [f.Ref(caller, helper), lambda, args[0]], f.int,
            payload: inlineApply)
        f.Exit(caller, entry, result)

        f.Run()

        @Assert(f.Instructions(caller, ExprKind.LAMBDA).size, 0)
        @Expect(f.Instructions(caller, ExprKind.APPLY).size, 0)
        @Expect(f.Instructions(caller, ExprKind.ADD).size, 2)
        @Expect(f.Instructions(helper, ExprKind.INVOKE).size, 2)
        @Expect(f.LambdaEnvironments().size, 0)
    }

    private func CheckCallbackMethod(readsThis: Bool): Unit {
        let f = ClosureInlineFixture()
        let owner = f.Owner("CallbackRunner")
        let receiver = ArenaOptRef(f.types, f.types.ReadDefinition(owner).typeId)
        let (helper, helperEntry, params) = f.Function("applyMethod", [receiver, f.callback, f.int], f.int,
            owner: owner)
        if (readsThis) {
            let thisType = ClosureInlineType(f.types, TypeKind.TYPE_THIS, [])
            let _ = f.Value(helper, helperEntry, ExprKind.GET_RTTI_STATIC, [], f.int, payload: [UInt64(thisType)])
        }
        let applied = f.Value(helper, helperEntry, ExprKind.APPLY, [params[1], params[2]], f.int,
            payload: inlineApply)
        f.Exit(helper, helperEntry, applied)
        let (caller, entry, args) = f.Function("runMethod", [receiver, f.int], f.int)
        let (lambda, child, index) = f.Lambda(caller, entry)
        f.Exit(caller, child, f.Value(caller, child, ExprKind.ADD, [args[1], index], f.int, payload: [2u64]))
        let result = f.Value(caller, entry, ExprKind.APPLY, [f.Ref(caller, helper), args[0], lambda, args[1]], f.int,
            payload: [0u64, UInt64(receiver), 0u64])
        f.Exit(caller, entry, result)

        f.Run()

        @Expect(f.Instructions(caller, ExprKind.LAMBDA).size, 0)
        let calls = f.Instructions(caller, ExprKind.APPLY)
        if (readsThis) {
            @Assert(calls.size, 1)
            @Expect(caller.ReadValue(caller.Operand(calls[0], 0)).meta, helper.FunctionId())
            @Expect(caller.Operand(calls[0], 1), args[0])
            @Expect(f.LambdaEnvironments().size, 1)
        } else {
            @Expect(calls.size, 0)
            @Expect(f.Instructions(caller, ExprKind.ADD).size, 1)
            @Expect(f.LambdaEnvironments().size, 0)
        }
    }

    @TestCase
    func concreteMethodHelperInlinesItsCallback(): Unit { CheckCallbackMethod(false) }

    @TestCase
    func methodHelperKeepsItsReceiverContext(): Unit { CheckCallbackMethod(true) }

    @TestCase
    func earlyInlineLeavesBodyMutableWithoutBlockMerging(): Unit {
        let f = ClosureInlineFixture()
        let (caller, entry, args) = f.Function("earlyInline", [f.int], f.int)
        let (lambda, child, arg) = f.Lambda(caller, entry)
        f.Exit(caller, child, arg)
        let result = f.Value(caller, entry, ExprKind.APPLY, [lambda, args[0]], f.int, payload: inlineApply)
        f.Exit(caller, entry, result)
        caller.Freeze(verify: true)

        let opts = GlobalOptions()
        opts.SetOptimizationLevel(OptimizationLevel.O2)
        ArenaClosureConversion.InlineEarly(f.pkg, opts, 1)
        @Assert(f.Instructions(caller, ExprKind.APPLY).size, 0)
        let exit = f.Instructions(caller, ExprKind.EXIT)[0]
        caller.SetExprLocation(exit, caller.ReadExpr(exit).packedLoc)
        ChirArenaVerifier.Verify(caller)
    }

    private func TryInlineWithHandler(lambda: Bool,
        emit: (ClosureInlineFixture, ChirFuncArena, BlockId, ValId, ValId) -> Unit):
        (ClosureInlineFixture, ChirFuncArena, ValId, ExprId) {
        let f = ClosureInlineFixture()
        let (caller, entry, args) = f.Function("caught", [f.int, f.raw], f.int)
        let normal = caller.CreateBlock(caller.RootGroup())
        let handler = caller.CreateBlock(caller.RootGroup())
        let unwind = caller.ReadBlock(handler).value
        caller.SetCatchTypes(handler, [f.int])
        let operands: Array<ValId>
        if (lambda) {
            let (value, child, arg) = f.Lambda(caller, entry)
            emit(f, caller, child, arg, args[1])
            f.Exit(caller, child, arg)
            operands = [value, args[0]]
        } else {
            let (callee, helperEntry, params) = f.Function("helper", [f.int, f.raw], f.int)
            emit(f, callee, helperEntry, params[0], params[1])
            f.Exit(callee, helperEntry, params[0])
            callee.Freeze(verify: true)
            operands = [f.Ref(caller, callee), args[0], args[1]]
        }
        let returned = f.Value(caller, entry, ExprKind.TRY_APPLY,
            operands.concat([caller.ReadBlock(normal).value, unwind]), f.int, payload: inlineApply)
        let call = caller.ReadValue(returned).defExpr
        f.Exit(caller, normal, returned)
        f.Exit(caller, handler, args[0])
        caller.Freeze(verify: true)
        if (lambda) {
            let opts = GlobalOptions()
            opts.SetOptimizationLevel(OptimizationLevel.O2)
            ArenaClosureConversion.InlineEarly(f.pkg, opts, 1)
        } else {
            ArenaFunctionInline(f.pkg).RunOnPackage()
        }
        ChirArenaVerifier.Verify(caller)
        return (f, caller, unwind, call)
    }

    @TestCase
    func allocatingCastsKeepTheirCallUnwindEdge(): Unit {
        for (lambda in [false, true]) {
            for (kind in [ExprKind.BOX, ExprKind.CAST_TO_GENERIC, ExprKind.CAST_TO_CONCRETE]) {
                let (_, caller, unwind, call) = TryInlineWithHandler(lambda, { f, body, entry, arg, _ =>
                    let boxed = ClosureInlineType(f.types, TypeKind.TYPE_BOXTYPE, [f.int])
                    let generic = ClosureInlineType(f.types, TypeKind.TYPE_GENERIC, [])
                    match (kind) {
                        case ExprKind.BOX => f.Value(body, entry, kind, [arg], boxed)
                        case ExprKind.CAST_TO_GENERIC => f.Value(body, entry, kind, [arg], generic)
                        case _ =>
                            let input = ArenaOptLiteral(body, generic, LiteralKind.NULL)
                            f.Value(body, entry, kind, [input], f.int)
                    }
                    ()
                })
                @Expect(!caller.IsDeleted(call), true)
                if (!caller.IsDeleted(call)) {
                    @Expect(caller.Operand(call, caller.FirstSuccessor(call) + 1), unwind)
                }
            }
        }
    }

    @TestCase
    func rawDataIntrinsicsInheritTheirCallUnwindEdge(): Unit {
        for (lambda in [false, true]) {
            let (f, caller, unwind, _) = TryInlineWithHandler(lambda, { f, body, entry, _, raw =>
                let pointer = ClosureInlineType(f.types, TypeKind.TYPE_CPOINTER, [f.int])
                let unit = ClosureInlineType(f.types, TypeKind.TYPE_UNIT, [])
                let typeArgs = body.StoreIds([f.int]).Pack()
                let data = f.Value(body, entry, ExprKind.INTRINSIC, [raw], pointer,
                    payload: [typeArgs, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.ARRAY_ACQUIRE_RAW_DATA))])
                f.Value(body, entry, ExprKind.INTRINSIC, [raw, data], unit,
                    payload: [typeArgs, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.ARRAY_RELEASE_RAW_DATA))])
                ()
            })
            @Expect(f.Instructions(caller, ExprKind.TRY_APPLY).size, 0)
            let invokes = f.Instructions(caller, ExprKind.TRY_INTRINSIC)
            @Expect(invokes.size, 2)
            for (expr in invokes) {
                @Expect(caller.Operand(expr, caller.FirstSuccessor(expr) + 1), unwind)
            }
        }
    }

    @TestCase
    func throwingCallbackTargetsOriginalHandler(): Unit {
        let f = ClosureInlineFixture()
        let (helper, helperEntry, params) = f.Function("applyAt", [f.callback, f.int], f.int)
        let applied = f.Value(helper, helperEntry, ExprKind.APPLY, params, f.int, payload: inlineApply)
        f.Exit(helper, helperEntry, applied)
        let (caller, entry, args) = f.Function("tryApplyAt", [f.int], f.int)
        let root = caller.RootGroup()
        let success = caller.CreateBlock(root)
        let handler = caller.CreateBlock(root)
        caller.SetCatchTypes(handler, [f.int])
        let (lambda, child, index) = f.Lambda(caller, entry)
        let childGroup = caller.ReadBlock(child).group
        let innerSuccess = caller.CreateBlock(childGroup)
        let innerHandler = caller.CreateBlock(childGroup)
        caller.SetCatchTypes(innerHandler, [f.int])
        let sum = f.Value(caller, child, ExprKind.ADD, [args[0], index], f.int, payload: [3u64])
        let inner = f.Value(caller, child, ExprKind.TRY_ADD, [sum, index, caller.ReadBlock(innerSuccess).value,
            caller.ReadBlock(innerHandler).value], f.int, payload: [3u64])
        f.Exit(caller, innerSuccess, inner)
        let exception = f.Value(caller, innerHandler, ExprKind.GET_EXCEPTION, [], f.int)
        let caught = f.Value(caller, innerHandler, ExprKind.INTRINSIC, [exception], f.int,
            payload: [0u64, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.BEGIN_CATCH))])
        caller.AppendExpr(innerHandler, ExprKind.RAISE_EXCEPTION, [caught])
        let returned = f.Value(caller, entry, ExprKind.TRY_APPLY, [f.Ref(caller, helper), lambda, args[0],
            caller.ReadBlock(success).value, caller.ReadBlock(handler).value], f.int, payload: inlineApply)
        f.Exit(caller, success, returned)
        f.Exit(caller, handler, args[0])

        f.Run()

        @Assert(f.Instructions(caller, ExprKind.TRY_APPLY).size, 0)
        f.CheckNoLiftedCallback()
        let throwing = f.Instructions(caller, ExprKind.TRY_ADD)
        @Assert(throwing.size, 2)
        let outer = throwing.filter({ expr => caller.Operand(expr, 3) == caller.ReadBlock(handler).value })
        @Assert(outer.size, 1)
        let rethrows = f.Instructions(caller, ExprKind.RAISE_EXCEPTION)
        @Assert(rethrows.size, 1)
        @Expect(caller.Operand(rethrows[0], 1), caller.ReadBlock(handler).value)
        let clonedHandler = caller.ReadLink(rethrows[0]).parent
        @Expect(throwing.filter({ expr => caller.Operand(expr, 3) == caller.ReadBlock(clonedHandler).value }).size, 1)
        @Expect(caller.ReadBlock(handler).predLen, 2u32)
        @Expect(caller.ReadBlock(success).predLen, 1u32)
        @Expect(caller.IdAt(caller.CatchTypes(handler), 0), f.int)
        @Expect(caller.IdAt(caller.CatchTypes(clonedHandler), 0), f.int)
    }
}
