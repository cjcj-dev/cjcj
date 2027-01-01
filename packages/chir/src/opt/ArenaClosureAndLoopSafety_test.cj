package cjcj::chir.opt

import cjcj::chir.*
import cjcj::option.{GlobalOptions, OptimizationFlag, OptimizationLevel}
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

private func ClosureTestType(types: ChirTypeArena, kind: TypeKind, args: Array<ChirTypeId>, flags!: UInt16 = 0u16): ChirTypeId {
    var row = TypeSlot()
    row.kind = UInt8(TypeKindIndex(kind))
    row.flags = flags
    return types.InternType(row, args)
}

private func ClosureTestClass(types: ChirTypeArena, pkg: ChirArenaPackage, name: String,
    pkgName!: String = "closuretest.test", superTy!: ChirTypeId = ARENA_INVALID_ID): (DefId, ChirTypeId) {
    var def = DefSlot()
    def.kind = UInt8(CustomDefKindIndex(CustomDefKind.TYPE_CLASS))
    def.name = types.strings.Intern("@" + name)
    def.sourceName = types.strings.Intern(name)
    def.packageName = types.strings.Intern(pkgName)
    def.superClass = superTy
    if (superTy != ARENA_INVALID_ID) {
        def.parents = types.StoreDeclarationIds([superTy])
    }
    let id = types.ReserveDefinition(def)
    var tyRow = TypeSlot()
    tyRow.kind = UInt8(TypeKindIndex(TypeKind.TYPE_CLASS))
    tyRow.defId = id
    def.typeId = types.InternType(tyRow, [])
    types.SetDefinition(id, def)
    pkg.AddDefinition(id)
    return (id, def.typeId)
}

private func ClosureTestFunc(types: ChirTypeArena, pkg: ChirArenaPackage, name: String,
    params: Array<ChirTypeId>, ret: ChirTypeId): (ChirFuncArena, BlockId, Array<ValId>) {
    var row = FuncSlot()
    row.name = types.strings.Intern("@" + name)
    row.sourceName = types.strings.Intern(name)
    row.linkageName = row.sourceName
    row.packageName = types.strings.Intern(pkg.name)
    row.signature = ClosureTestType(types, TypeKind.TYPE_FUNC, params.concat([ret]))
    row.defined = true
    let id = types.AddFunction(row)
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

@Test
class ArenaClosureAndLoopSafetyTest {
    @TestCase
    func closureConversionDoesNotInlineInnerTryIntoOuterTryApply(): Unit {
        let types = ChirTypeArena()
        let pkg = ChirArenaPackage(types, name: "closuretest.cc.try")
        let intTy = ClosureTestType(types, TypeKind.TYPE_INT64, [])
        let fnZeroToInt = ClosureTestType(types, TypeKind.TYPE_FUNC, [intTy])
        let (_, _) = ClosureTestClass(types, pkg, "Object", pkgName: "std.core")
        let (_, exATy) = ClosureTestClass(types, pkg, "ExA")
        let (_, exBTy) = ClosureTestClass(types, pkg, "ExB")

        let (callee, calleeEntry, _) = ClosureTestFunc(types, pkg, "throwB", [], intTy)
        let calleeRet = callee.CreateValue(ARENA_LOCAL, ArenaOptRef(types, intTy))
        callee.AppendExpr(calleeEntry, ExprKind.ALLOCATE, [], result: calleeRet, payload: [UInt64(intTy)])
        callee.SetGroupParameters(callee.RootGroup(), [], returnValue: calleeRet)
        let one = callee.CreateValue(ARENA_LOCAL, intTy)
        callee.AppendExpr(calleeEntry, ExprKind.CONSTANT, [ArenaOptLiteral(callee, intTy, LiteralKind.INT, bits: 1)], result: one)
        callee.AppendExpr(calleeEntry, ExprKind.STORE, [one, calleeRet])
        callee.AppendExpr(calleeEntry, ExprKind.EXIT, [])

        let (body, entry, _) = ClosureTestFunc(types, pkg, "repro", [], intTy)
        let retSlot = body.CreateValue(ARENA_LOCAL, ArenaOptRef(types, intTy))
        body.AppendExpr(entry, ExprKind.ALLOCATE, [], result: retSlot, payload: [UInt64(intTy)])
        body.SetGroupParameters(body.RootGroup(), [], returnValue: retSlot)

        // Lambda with inner TRY_APPLY catching only ExA.
        let lamGroup = body.CreateGroup()
        let lamEntry = body.CreateBlock(lamGroup)
        let lamOk = body.CreateBlock(lamGroup)
        let lamCatch = body.CreateBlock(lamGroup)
        body.SetGroupEntry(lamGroup, lamEntry)
        body.SetCatchTypes(lamCatch, [exATy])
        let lamRet = body.CreateValue(ARENA_LOCAL, ArenaOptRef(types, intTy))
        body.AppendExpr(lamEntry, ExprKind.ALLOCATE, [], result: lamRet, payload: [UInt64(intTy)])
        body.SetGroupParameters(lamGroup, [], returnValue: lamRet)
        let calleeVal = body.CreateValue(ARENA_FUNCTION, types.ReadFunction(callee.FunctionId()).signature, meta: callee.FunctionId())
        let innerRes = body.CreateValue(ARENA_LOCAL, intTy)
        body.AppendExpr(lamEntry, ExprKind.TRY_APPLY,
            [calleeVal, body.ReadBlock(lamOk).value, body.ReadBlock(lamCatch).value],
            result: innerRes, payload: [0u64, UInt64(ARENA_INVALID_ID), 0u64])
        body.AppendExpr(lamOk, ExprKind.STORE, [innerRes, lamRet])
        body.AppendExpr(lamOk, ExprKind.EXIT, [])
        let c1 = body.CreateValue(ARENA_LOCAL, intTy)
        body.AppendExpr(lamCatch, ExprKind.CONSTANT, [ArenaOptLiteral(body, intTy, LiteralKind.INT, bits: 1)], result: c1)
        body.AppendExpr(lamCatch, ExprKind.STORE, [c1, lamRet])
        body.AppendExpr(lamCatch, ExprKind.EXIT, [])

        let lamName = UInt64(types.strings.Intern("inner_try_lambda"))
        let lamVal = body.CreateValue(ARENA_LOCAL, fnZeroToInt)
        let lamExpr = body.AppendExpr(entry, ExprKind.LAMBDA, [], result: lamVal,
            payload: [UInt64(fnZeroToInt), lamName, lamName, 0u64, 0u64, UInt64(ARENA_INVALID_ID), UInt64(ARENA_INVALID_ID)])
        body.SetOwnedGroups(lamExpr, [lamGroup])

        // Outer TRY_APPLY calling lambda with handler catching ExB.
        let outerOk = body.CreateBlock(body.RootGroup())
        let outerCatch = body.CreateBlock(body.RootGroup())
        body.SetCatchTypes(outerCatch, [exBTy])
        let outerRes = body.CreateValue(ARENA_LOCAL, intTy)
        body.AppendExpr(entry, ExprKind.TRY_APPLY,
            [lamVal, body.ReadBlock(outerOk).value, body.ReadBlock(outerCatch).value],
            result: outerRes, payload: [0u64, UInt64(ARENA_INVALID_ID), 0u64])
        body.AppendExpr(outerOk, ExprKind.STORE, [outerRes, retSlot])
        body.AppendExpr(outerOk, ExprKind.EXIT, [])
        let c42 = body.CreateValue(ARENA_LOCAL, intTy)
        body.AppendExpr(outerCatch, ExprKind.CONSTANT, [ArenaOptLiteral(body, intTy, LiteralKind.INT, bits: 42)], result: c42)
        body.AppendExpr(outerCatch, ExprKind.STORE, [c42, retSlot])
        body.AppendExpr(outerCatch, ExprKind.EXIT, [])

        callee.Freeze(verify: true)
        body.Freeze(verify: true)

        let opts = GlobalOptions()
        opts.optimizationLevel = OptimizationLevel.O2
        opts.SelectCHIROpt(OptimizationFlag.FUNC_INLINING)
        let _ = ArenaClosureConversion.RunOnPackage(pkg, opts: opts)

        // The inner lambda with TRY_APPLY must NOT be inlined into the outer TRY_APPLY:
        // outerCatch (catching ExB) must remain reachable as an exception handler of a TRY_APPLY/TRY_INVOKE.
        var hasOuterTryHandler = false
        for (e in 0..body.ExprCount()) {
            if (body.IsDeleted(e)) { continue }
            let k = ArenaExprKind(body.ReadExpr(e).kind)
            if (k == ExprKind.TRY_APPLY || k == ExprKind.TRY_INVOKE) {
                let firstSucc = body.FirstSuccessor(e)
                if (body.OperandCount(e) >= firstSucc + 2) {
                    let handlerBlock = body.ReadValue(body.Operand(e, firstSucc + 1)).meta
                    if (handlerBlock == outerCatch) { hasOuterTryHandler = true }
                }
            }
        }
        @Expect(hasOuterTryHandler, true)
    }

    @TestCase
    func closureConversionDoesNotInlineRegionOwningLambdaIntoTryApply(): Unit {
        let types = ChirTypeArena()
        let pkg = ChirArenaPackage(types, name: "closuretest.cc.region")
        let intTy = ClosureTestType(types, TypeKind.TYPE_INT64, [])
        let fnZeroToInt = ClosureTestType(types, TypeKind.TYPE_FUNC, [intTy])
        let (_, _) = ClosureTestClass(types, pkg, "Object", pkgName: "std.core")
        let (_, exBTy) = ClosureTestClass(types, pkg, "ExB")

        let (callee, calleeEntry, _) = ClosureTestFunc(types, pkg, "mayThrow", [], intTy)
        let calleeRet = callee.CreateValue(ARENA_LOCAL, ArenaOptRef(types, intTy))
        callee.AppendExpr(calleeEntry, ExprKind.ALLOCATE, [], result: calleeRet, payload: [UInt64(intTy)])
        callee.SetGroupParameters(callee.RootGroup(), [], returnValue: calleeRet)
        let one = callee.CreateValue(ARENA_LOCAL, intTy)
        callee.AppendExpr(calleeEntry, ExprKind.CONSTANT, [ArenaOptLiteral(callee, intTy, LiteralKind.INT, bits: 1)], result: one)
        callee.AppendExpr(calleeEntry, ExprKind.STORE, [one, calleeRet])
        callee.AppendExpr(calleeEntry, ExprKind.EXIT, [])

        let (body, entry, _) = ClosureTestFunc(types, pkg, "reproRegion", [], intTy)
        let retSlot = body.CreateValue(ARENA_LOCAL, ArenaOptRef(types, intTy))
        body.AppendExpr(entry, ExprKind.ALLOCATE, [], result: retSlot, payload: [UInt64(intTy)])
        body.SetGroupParameters(body.RootGroup(), [], returnValue: retSlot)

        let lamGroup = body.CreateGroup()
        let lamEntry = body.CreateBlock(lamGroup)
        body.SetGroupEntry(lamGroup, lamEntry)
        let lamRet = body.CreateValue(ARENA_LOCAL, ArenaOptRef(types, intTy))
        body.AppendExpr(lamEntry, ExprKind.ALLOCATE, [], result: lamRet, payload: [UInt64(intTy)])
        body.SetGroupParameters(lamGroup, [], returnValue: lamRet)
        body.AppendExpr(lamEntry, ExprKind.START_REGION, [])
        let calleeVal = body.CreateValue(ARENA_FUNCTION, types.ReadFunction(callee.FunctionId()).signature, meta: callee.FunctionId())
        let innerRes = body.CreateValue(ARENA_LOCAL, intTy)
        body.AppendExpr(lamEntry, ExprKind.APPLY, [calleeVal], result: innerRes,
            payload: [0u64, UInt64(ARENA_INVALID_ID), 0u64])
        body.AppendExpr(lamEntry, ExprKind.END_REGION, [])
        body.AppendExpr(lamEntry, ExprKind.STORE, [innerRes, lamRet])
        body.AppendExpr(lamEntry, ExprKind.EXIT, [])

        let lamName = UInt64(types.strings.Intern("region_lambda"))
        let lamVal = body.CreateValue(ARENA_LOCAL, fnZeroToInt)
        let lamExpr = body.AppendExpr(entry, ExprKind.LAMBDA, [], result: lamVal,
            payload: [UInt64(fnZeroToInt), lamName, lamName, 0u64, 0u64, UInt64(ARENA_INVALID_ID), UInt64(ARENA_INVALID_ID)])
        body.SetOwnedGroups(lamExpr, [lamGroup])

        let outerOk = body.CreateBlock(body.RootGroup())
        let outerCatch = body.CreateBlock(body.RootGroup())
        body.SetCatchTypes(outerCatch, [exBTy])
        let outerRes = body.CreateValue(ARENA_LOCAL, intTy)
        body.AppendExpr(entry, ExprKind.TRY_APPLY,
            [lamVal, body.ReadBlock(outerOk).value, body.ReadBlock(outerCatch).value],
            result: outerRes, payload: [0u64, UInt64(ARENA_INVALID_ID), 0u64])
        body.AppendExpr(outerOk, ExprKind.STORE, [outerRes, retSlot])
        body.AppendExpr(outerOk, ExprKind.EXIT, [])
        let c42 = body.CreateValue(ARENA_LOCAL, intTy)
        body.AppendExpr(outerCatch, ExprKind.CONSTANT, [ArenaOptLiteral(body, intTy, LiteralKind.INT, bits: 42)], result: c42)
        body.AppendExpr(outerCatch, ExprKind.STORE, [c42, retSlot])
        body.AppendExpr(outerCatch, ExprKind.EXIT, [])

        callee.Freeze(verify: true)
        body.Freeze(verify: true)

        let opts = GlobalOptions()
        opts.optimizationLevel = OptimizationLevel.O2
        opts.SelectCHIROpt(OptimizationFlag.FUNC_INLINING)
        let _ = ArenaClosureConversion.RunOnPackage(pkg, opts: opts)

        // Region-owning lambda must not be inlined into TRY_APPLY (START_REGION must not appear in caller).
        var sawStartRegionInCaller = false
        for (e in 0..body.ExprCount()) {
            if (body.IsDeleted(e)) { continue }
            if (ArenaExprKind(body.ReadExpr(e).kind) == ExprKind.START_REGION) {
                sawStartRegionInCaller = true
            }
        }
        @Expect(sawStartRegionInCaller, false)
    }

    @TestCase
    func closureConversionSubstitutesGenericEnumPayloadTypesInTuple(): Unit {
        let types = ChirTypeArena()
        let pkg = ChirArenaPackage(types, name: "closuretest.cc.enum")
        let intTy = ClosureTestType(types, TypeKind.TYPE_INT64, [])
        let u32Ty = ClosureTestType(types, TypeKind.TYPE_UINT32, [])
        let (_, _) = ClosureTestClass(types, pkg, "Object", pkgName: "std.core")

        // Generic parameter T for enum FnHolder<T> { | Hold(T, (T) -> T) }
        var genRow = TypeSlot()
        genRow.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
        genRow.nameId = types.strings.Intern("T")
        genRow.auxBits = UInt64(types.strings.Intern("T"))
        let tTy = types.InternType(genRow, [])
        let fnTT = ClosureTestType(types, TypeKind.TYPE_FUNC, [tTy, tTy])
        let fnIntInt = ClosureTestType(types, TypeKind.TYPE_FUNC, [intTy, intTy])

        var enumDef = DefSlot()
        enumDef.kind = UInt8(CustomDefKindIndex(CustomDefKind.TYPE_ENUM))
        enumDef.name = types.strings.Intern("@FnHolder")
        enumDef.sourceName = types.strings.Intern("FnHolder")
        enumDef.packageName = types.strings.Intern(pkg.name)
        enumDef.attrBits = ArenaAttr(Attribute.GENERIC)
        enumDef.isExhaustive = true
        let enumDefId = types.ReserveDefinition(enumDef)
        var enumGenTyRow = TypeSlot()
        enumGenTyRow.kind = UInt8(TypeKindIndex(TypeKind.TYPE_ENUM))
        enumGenTyRow.defId = enumDefId
        let enumGenTy = types.InternType(enumGenTyRow, [tTy])
        let enumIntTy = types.InternType(enumGenTyRow, [intTy])

        var ctor = ArenaEnumConstructorSlot()
        ctor.name = types.strings.Intern("Hold")
        ctor.mangledName = types.strings.Intern("Hold")
        ctor.signature = ClosureTestType(types, TypeKind.TYPE_FUNC, [tTy, fnTT, enumGenTy])
        ctor.payloadTypes = types.StoreDeclarationIds([tTy, fnTT])
        let ctorId = types.AddEnumConstructor(ctor)

        enumDef.typeId = enumGenTy
        enumDef.genericParams = types.StoreDeclarationIds([tTy])
        enumDef.constructors = types.StoreDeclarationIds([ctorId])
        types.SetDefinition(enumDefId, enumDef)
        pkg.AddDefinition(enumDefId)

        let (body, entry, _) = ClosureTestFunc(types, pkg, "mk", [], enumIntTy)
        let retSlot = body.CreateValue(ARENA_LOCAL, ArenaOptRef(types, enumIntTy))
        body.AppendExpr(entry, ExprKind.ALLOCATE, [], result: retSlot, payload: [UInt64(enumIntTy)])
        body.SetGroupParameters(body.RootGroup(), [], returnValue: retSlot)

        let lamGroup = body.CreateGroup()
        let lamEntry = body.CreateBlock(lamGroup)
        body.SetGroupEntry(lamGroup, lamEntry)
        let lamParam = body.CreateValue(ARENA_PARAMETER, intTy, meta: 0)
        let lamRet = body.CreateValue(ARENA_LOCAL, ArenaOptRef(types, intTy))
        body.AppendExpr(lamEntry, ExprKind.ALLOCATE, [], result: lamRet, payload: [UInt64(intTy)])
        body.SetGroupParameters(lamGroup, [lamParam], returnValue: lamRet)
        body.AppendExpr(lamEntry, ExprKind.STORE, [lamParam, lamRet])
        body.AppendExpr(lamEntry, ExprKind.EXIT, [])

        let lamName = UInt64(types.strings.Intern("id_fn"))
        let lamVal = body.CreateValue(ARENA_LOCAL, fnIntInt)
        let lamExpr = body.AppendExpr(entry, ExprKind.LAMBDA, [], result: lamVal,
            payload: [UInt64(fnIntInt), lamName, lamName, 0u64, 0u64, UInt64(ARENA_INVALID_ID), UInt64(ARENA_INVALID_ID)])
        body.SetOwnedGroups(lamExpr, [lamGroup])

        let tag = body.CreateValue(ARENA_LOCAL, u32Ty)
        body.AppendExpr(entry, ExprKind.CONSTANT, [ArenaOptLiteral(body, u32Ty, LiteralKind.INT, bits: 0)], result: tag)
        let payloadInt = body.CreateValue(ARENA_LOCAL, intTy)
        body.AppendExpr(entry, ExprKind.CONSTANT, [ArenaOptLiteral(body, intTy, LiteralKind.INT, bits: 1)], result: payloadInt)
        let tup = body.CreateValue(ARENA_LOCAL, enumIntTy)
        body.AppendExpr(entry, ExprKind.TUPLE, [tag, payloadInt, lamVal], result: tup)
        body.AppendExpr(entry, ExprKind.STORE, [tup, retSlot])
        body.AppendExpr(entry, ExprKind.EXIT, [])
        body.Freeze(verify: true)

        let opts = GlobalOptions()
        let _ = ArenaClosureConversion.RunOnPackage(pkg, opts: opts)

        // Concrete function `mk` must NEVER contain any value whose type references unbound generic T.
        for (i in 0..body.ValueCount()) {
            let v = body.ValueIdAt(i)
            let ty = body.ReadValue(v).typeId
            if (ty != ARENA_INVALID_ID) {
                @Expect(IsGenericRelated(types, ty), false)
            }
        }
    }

    private func BuildFormDLoop(earlyExit!: Bool = false, skipLatchContinue!: Bool = false,
        start!: Int64 = 0, directLiteral!: Bool = false): Array<ChirTypeId> {
        let types = ChirTypeArena()
        let pkg = ChirArenaPackage(types, name: "closuretest.formd")
        let intTy = ClosureTestType(types, TypeKind.TYPE_INT64, [])
        let boolTy = ClosureTestType(types, TypeKind.TYPE_BOOLEAN, [])
        let unitTy = ClosureTestType(types, TypeKind.TYPE_UNIT, [])
        let (_, baseTy) = ClosureTestClass(types, pkg, "Base")
        let (_, subTy) = ClosureTestClass(types, pkg, "Sub", superTy: baseTy)
        let baseRef = ArenaOptRef(types, baseTy)
        let subRef = ArenaOptRef(types, subTy)

        var rawRow = TypeSlot()
        rawRow.kind = UInt8(TypeKindIndex(TypeKind.TYPE_RAWARRAY))
        rawRow.auxBits = 1u64
        let rawTy = ArenaOptRef(types, types.InternType(rawRow, [baseRef]))

        let (body, allocBlock, params) = ClosureTestFunc(types, pkg, "fill", [intTy, boolTy], baseRef)
        let lenVal = params[0]
        let flagVal = params[1]
        let retSlot = body.CreateValue(ARENA_LOCAL, ArenaOptRef(types, baseRef))
        body.AppendExpr(allocBlock, ExprKind.ALLOCATE, [], result: retSlot, payload: [UInt64(baseRef)])
        body.SetGroupParameters(body.RootGroup(), params, returnValue: retSlot)

        let raw = body.CreateValue(ARENA_LOCAL, rawTy)
        body.AppendExpr(allocBlock, ExprKind.RAW_ARRAY_ALLOCATE, [lenVal], result: raw, payload: [UInt64(baseRef)])
        let counterSlot = body.CreateValue(ARENA_LOCAL, ArenaOptRef(types, intTy))
        body.AppendExpr(allocBlock, ExprKind.ALLOCATE, [], result: counterSlot, payload: [UInt64(intTy)])
        let literal = body.CreateValue(ARENA_LITERAL, intTy, meta: types.InternIntConstant(intTy, start))
        let startVal = if (directLiteral) {
            literal
        } else {
            let local = body.CreateValue(ARENA_LOCAL, intTy)
            body.AppendExpr(allocBlock, ExprKind.CONSTANT, [literal], result: local)
            local
        }
        body.AppendExpr(allocBlock, ExprKind.STORE, [startVal, counterSlot])

        let group = body.RootGroup()
        let headerBlock = body.CreateBlock(group)
        let bodyEntry = body.CreateBlock(group)
        let latchBlock = body.CreateBlock(group)
        let exitBlock = body.CreateBlock(group)

        body.AppendExpr(allocBlock, ExprKind.GOTO, [body.ReadBlock(headerBlock).value])

        let idxVal = body.CreateValue(ARENA_LOCAL, intTy)
        body.AppendExpr(headerBlock, ExprKind.LOAD, [counterSlot], result: idxVal)
        let cond = body.CreateValue(ARENA_LOCAL, boolTy)
        body.AppendExpr(headerBlock, ExprKind.LT, [idxVal, lenVal], result: cond, payload: [0u64])
        body.AppendExpr(headerBlock, ExprKind.BRANCH,
            [cond, body.ReadBlock(bodyEntry).value, body.ReadBlock(exitBlock).value], payload: [0u64])

        if (earlyExit) {
            body.AppendExpr(bodyEntry, ExprKind.BRANCH,
                [flagVal, body.ReadBlock(exitBlock).value, body.ReadBlock(latchBlock).value], payload: [0u64])
        } else if (skipLatchContinue) {
            body.AppendExpr(bodyEntry, ExprKind.BRANCH,
                [flagVal, body.ReadBlock(headerBlock).value, body.ReadBlock(latchBlock).value], payload: [0u64])
        } else {
            body.AppendExpr(bodyEntry, ExprKind.GOTO, [body.ReadBlock(latchBlock).value])
        }

        let elem = body.CreateValue(ARENA_LOCAL, subRef)
        body.AppendExpr(latchBlock, ExprKind.ALLOCATE, [], result: elem, payload: [UInt64(subTy)])
        let elemAsBase = body.CreateValue(ARENA_LOCAL, baseRef)
        body.AppendExpr(latchBlock, ExprKind.CLASS_STATIC_CAST, [elem], result: elemAsBase)
        let setRes = body.CreateValue(ARENA_LOCAL, unitTy)
        body.AppendExpr(latchBlock, ExprKind.INTRINSIC, [raw, idxVal, elemAsBase], result: setRes,
            payload: [0u64, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.ARRAY_SET))])
        let one = body.CreateValue(ARENA_LOCAL, intTy)
        body.AppendExpr(latchBlock, ExprKind.CONSTANT, [ArenaOptLiteral(body, intTy, LiteralKind.INT, bits: 1)], result: one)
        let nextIdx = body.CreateValue(ARENA_LOCAL, intTy)
        body.AppendExpr(latchBlock, ExprKind.ADD, [idxVal, one], result: nextIdx, payload: [2u64])
        body.AppendExpr(latchBlock, ExprKind.STORE, [nextIdx, counterSlot])
        body.AppendExpr(latchBlock, ExprKind.GOTO, [body.ReadBlock(headerBlock).value])

        let readElem = body.CreateValue(ARENA_LOCAL, baseRef)
        body.AppendExpr(exitBlock, ExprKind.INTRINSIC, [raw, startVal], result: readElem,
            payload: [0u64, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.ARRAY_GET))])
        body.AppendExpr(exitBlock, ExprKind.STORE, [readElem, retSlot])
        body.AppendExpr(exitBlock, ExprKind.EXIT, [])
        body.Freeze(verify: true)

        let facts = ArenaTypeAnalysis(body)
        let arrTypes = ArenaLocalArrayElementTypes(body, facts, HashMap<UInt64, Bool>())
        return arrTypes.ElementTypes(readElem)
    }

    @TestCase
    func formDRejectsEarlyExitAndSkipLatchContinue(): Unit {
        // Positive control: clean full fill loop proves element type [Sub].
        @Expect(BuildFormDLoop().size, 1)
        // Early break from loop body to exitBlock leaves tail uninitialized -> must reject.
        @Expect(BuildFormDLoop(earlyExit: true).isEmpty(), true)
        // Continue from loop body directly to headerBlock skipping latch ARRAY_SET -> must reject.
        @Expect(BuildFormDLoop(skipLatchContinue: true).isEmpty(), true)
    }

    @TestCase
    func formDRejectsNegativeCounterStart(): Unit {
        @Expect(BuildFormDLoop(start: -1).isEmpty(), true)
    }

    @TestCase
    func formDRejectsNegativeCounterStartAsDirectLiteral(): Unit {
        @Expect(BuildFormDLoop(start: -1, directLiteral: true).isEmpty(), true)
    }
}
