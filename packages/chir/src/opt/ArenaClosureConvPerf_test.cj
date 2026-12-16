package cjcj::chir.opt

import cjcj::chir.*
import cjcj::option.{GlobalOptions, OptimizationLevel}
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

private let ccPerfInvalid = UInt64(ARENA_INVALID_ID)
private let ccPerfApplyPayload = [0u64, ccPerfInvalid, 0u64]

private func CCPerfType(types: ChirTypeArena, kind: TypeKind, args: Array<ChirTypeId>, flags!: UInt16 = 0u16): ChirTypeId {
    var row = TypeSlot()
    row.kind = UInt8(TypeKindIndex(kind))
    row.flags = flags
    return types.InternType(row, args)
}

private class CCPerfFixture {
    let types = ChirTypeArena()
    let pkg: ChirArenaPackage
    let intTy: ChirTypeId
    let unitTy: ChirTypeId
    let fnIntToInt: ChirTypeId
    let fnHigher: ChirTypeId
    let cfuncTy: ChirTypeId

    init() {
        pkg = ChirArenaPackage(types, name: "cc.perf.test")
        intTy = CCPerfType(types, TypeKind.TYPE_INT64, [])
        unitTy = CCPerfType(types, TypeKind.TYPE_UNIT, [])
        fnIntToInt = CCPerfType(types, TypeKind.TYPE_FUNC, [intTy, intTy])
        fnHigher = CCPerfType(types, TypeKind.TYPE_FUNC, [fnIntToInt, intTy, intTy])
        cfuncTy = CCPerfType(types, TypeKind.TYPE_FUNC, [intTy, intTy], flags: 2u16)
        // Register std.core.Object so mutable capture boxing works.
        var objDef = DefSlot()
        objDef.kind = 2
        objDef.name = types.strings.Intern("Object")
        objDef.sourceName = objDef.name
        objDef.packageName = types.strings.Intern("std.core")
        let objId = types.ReserveDefinition(objDef)
        var objTy = TypeSlot()
        objTy.kind = UInt8(TypeKindIndex(TypeKind.TYPE_CLASS))
        objTy.defId = objId
        objDef.typeId = types.InternType(objTy, [])
        types.SetDefinition(objId, objDef)
        pkg.AddDefinition(objId)
    }

    func Function(name: String, params: Array<ChirTypeId>, ret: ChirTypeId,
        isCFFI!: Bool = false, cfunc!: Bool = false): (ChirFuncArena, BlockId, Array<ValId>) {
        var row = FuncSlot()
        row.name = types.strings.Intern("@" + name)
        row.sourceName = types.strings.Intern(name)
        row.linkageName = row.sourceName
        row.packageName = types.strings.Intern(pkg.name)
        row.signature = CCPerfType(types, TypeKind.TYPE_FUNC, params.concat([ret]),
            flags: if (cfunc) { 2u16 } else { 0u16 })
        row.defined = true
        row.isCFFIWrapper = isCFFI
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

    func Value(body: ChirFuncArena, block: BlockId, kind: ExprKind, operands: Array<ValId>, ty: ChirTypeId,
        payload!: Array<UInt64> = []): ValId {
        let value = body.CreateValue(ARENA_LOCAL, ty)
        body.AppendExpr(block, kind, operands, result: value, payload: payload)
        return value
    }

    func FuncVal(body: ChirFuncArena, fn: ChirFuncArena): ValId {
        let id = fn.FunctionId()
        return body.CreateValue(ARENA_FUNCTION, types.ReadFunction(id).signature, meta: id)
    }

    func IntConst(body: ChirFuncArena, block: BlockId, n: UInt64): ValId {
        Value(body, block, ExprKind.CONSTANT, [ArenaOptLiteral(body, intTy, LiteralKind.INT, bits: n)], intTy)
    }

    func Allocate(body: ChirFuncArena, block: BlockId, ty: ChirTypeId): ValId {
        Value(body, block, ExprKind.ALLOCATE, [], ArenaOptRef(types, ty), payload: [UInt64(ty)])
    }

    func AddPlainArithmeticFunc(name: String, delta: UInt64): ChirFuncArena {
        let (body, entry, params) = Function(name, [intTy], intTy)
        let ret = Allocate(body, entry, intTy)
        body.SetGroupParameters(body.RootGroup(), params, returnValue: ret)
        let sum = Value(body, entry, ExprKind.ADD, [params[0], IntConst(body, entry, delta)], intTy, payload: [2u64])
        body.AppendExpr(entry, ExprKind.STORE, [sum, ret])
        body.AppendExpr(entry, ExprKind.EXIT, [])
        return body
    }

    func AddLambda(body: ChirFuncArena, block: BlockId, name: String): (ValId, BlockId, ValId) {
        let group = body.CreateGroup()
        let entry = body.CreateBlock(group)
        body.SetGroupEntry(group, entry)
        let nameId = UInt64(types.strings.Intern(name))
        let value = Value(body, block, ExprKind.LAMBDA, [], fnIntToInt,
            payload: [UInt64(fnIntToInt), nameId, nameId, 0u64, 0u64, ccPerfInvalid, ccPerfInvalid])
        body.SetOwnedGroups(body.ReadValue(value).defExpr, [group])
        let param = body.CreateValue(ARENA_PARAMETER, intTy, meta: 0)
        body.SetGroupParameters(group, [param])
        return (value, entry, param)
    }

    func FreezeAll(): Unit {
        for (id in 0..types.FunctionCount()) {
            if (let Some(body) <- pkg.GetBody(id)) { body.Freeze(verify: true) }
        }
    }

    func VerifyAll(): Unit {
        for (id in 0..types.FunctionCount()) {
            if (let Some(body) <- pkg.GetBody(id)) { ChirArenaVerifier.Verify(body) }
        }
    }

    func ClosureDefNames(prefix: String): ArrayList<String> {
        let names = ArrayList<String>()
        for (defId in pkg.definitions) {
            let name = types.ReadString(types.ReadDefinition(defId).name)
            if (name.startsWith(prefix)) { names.add(name) }
        }
        return names
    }
}

private func BuildRichClosurePackage(): CCPerfFixture {
    let f = CCPerfFixture()
    // 1. Plain lambda-free functions (untouched)
    for (i in 0..10) {
        f.AddPlainArithmeticFunc("plain_" + i.toString(), UInt64(i + 1))
    }

    // 2. Global target functions for escaping uses
    let targetA = f.AddPlainArithmeticFunc("globalTargetA", 7)
    let targetB = f.AddPlainArithmeticFunc("globalTargetB", 11)

    // 3. Higher-order function invoking closure parameter indirectly
    let (applyFn, applyEntry, applyParams) = f.Function("applyClosure", [f.fnIntToInt, f.intTy], f.intTy)
    let applyRet = f.Allocate(applyFn, applyEntry, f.intTy)
    applyFn.SetGroupParameters(applyFn.RootGroup(), applyParams, returnValue: applyRet)
    let applyRes = f.Value(applyFn, applyEntry, ExprKind.APPLY, [applyParams[0], applyParams[1]], f.intTy,
        payload: ccPerfApplyPayload)
    applyFn.AppendExpr(applyEntry, ExprKind.STORE, [applyRes, applyRet])
    applyFn.AppendExpr(applyEntry, ExprKind.EXIT, [])

    // 4. Function taking two closures to test duplicate non-direct operand conversion
    let (pairFn, pairEntry, pairParams) = f.Function("pairClosure", [f.fnIntToInt, f.fnIntToInt, f.intTy], f.intTy)
    let pairRet = f.Allocate(pairFn, pairEntry, f.intTy)
    pairFn.SetGroupParameters(pairFn.RootGroup(), pairParams, returnValue: pairRet)
    let p1 = f.Value(pairFn, pairEntry, ExprKind.APPLY, [pairParams[0], pairParams[2]], f.intTy,
        payload: ccPerfApplyPayload)
    let p2 = f.Value(pairFn, pairEntry, ExprKind.APPLY, [pairParams[1], p1], f.intTy,
        payload: ccPerfApplyPayload)
    pairFn.AppendExpr(pairEntry, ExprKind.STORE, [p2, pairRet])
    pairFn.AppendExpr(pairEntry, ExprKind.EXIT, [])

    // 5. Caller passing global functions as first-class closures
    let (escGlobal, escEntry, escParams) = f.Function("escapeGlobals", [f.intTy], f.intTy)
    let escRet = f.Allocate(escGlobal, escEntry, f.intTy)
    escGlobal.SetGroupParameters(escGlobal.RootGroup(), escParams, returnValue: escRet)
    let r1 = f.Value(escGlobal, escEntry, ExprKind.APPLY,
        [f.FuncVal(escGlobal, applyFn), f.FuncVal(escGlobal, targetA), escParams[0]], f.intTy,
        payload: ccPerfApplyPayload)
    let r2 = f.Value(escGlobal, escEntry, ExprKind.APPLY,
        [f.FuncVal(escGlobal, pairFn), f.FuncVal(escGlobal, targetB), f.FuncVal(escGlobal, targetB), r1], f.intTy,
        payload: ccPerfApplyPayload)
    escGlobal.AppendExpr(escEntry, ExprKind.STORE, [r2, escRet])
    escGlobal.AppendExpr(escEntry, ExprKind.EXIT, [])

    // 6. Multiple functions with escaping & non-escaping lambdas (including mutable capture)
    for (k in 0..6) {
        let (host, entry, params) = f.Function("lambdaHost_" + k.toString(), [f.intTy], f.intTy)
        let hostRet = f.Allocate(host, entry, f.intTy)
        host.SetGroupParameters(host.RootGroup(), params, returnValue: hostRet)
        let mutSlot = f.Allocate(host, entry, f.intTy)
        host.AppendExpr(entry, ExprKind.STORE, [params[0], mutSlot])
        let (lamVal, lamEntry, lamParam) = f.AddLambda(host, entry, "_CLhost_" + k.toString())
        let lamRet = f.Allocate(host, lamEntry, f.intTy)
        host.SetGroupParameters(host.ReadBlock(lamEntry).group, [lamParam], returnValue: lamRet)
        let loaded = f.Value(host, lamEntry, ExprKind.LOAD, [mutSlot], f.intTy)
        let added = f.Value(host, lamEntry, ExprKind.ADD, [loaded, lamParam], f.intTy, payload: [2u64])
        host.AppendExpr(lamEntry, ExprKind.STORE, [added, mutSlot])
        host.AppendExpr(lamEntry, ExprKind.STORE, [added, lamRet])
        host.AppendExpr(lamEntry, ExprKind.EXIT, [])
        let called = if (k % 2 == 0) {
            f.Value(host, entry, ExprKind.APPLY,
                [f.FuncVal(host, applyFn), lamVal, f.IntConst(host, entry, UInt64(k + 3))], f.intTy,
                payload: ccPerfApplyPayload)
        } else {
            f.Value(host, entry, ExprKind.APPLY,
                [lamVal, f.IntConst(host, entry, UInt64(k + 5))], f.intTy,
                payload: ccPerfApplyPayload)
        }
        host.AppendExpr(entry, ExprKind.STORE, [called, hostRet])
        host.AppendExpr(entry, ExprKind.EXIT, [])
    }

    // 7. Function storing a closure into a local slot (exercises ReconcileABI STORE)
    let (storeFn, storeEntry, storeParams) = f.Function("storeClosure", [f.intTy], f.intTy)
    let storeRet = f.Allocate(storeFn, storeEntry, f.intTy)
    storeFn.SetGroupParameters(storeFn.RootGroup(), storeParams, returnValue: storeRet)
    let fnSlot = f.Allocate(storeFn, storeEntry, f.fnIntToInt)
    storeFn.AppendExpr(storeEntry, ExprKind.STORE, [f.FuncVal(storeFn, targetA), fnSlot])
    let loadedFn = f.Value(storeFn, storeEntry, ExprKind.LOAD, [fnSlot], f.fnIntToInt)
    let storeCall = f.Value(storeFn, storeEntry, ExprKind.APPLY, [loadedFn, storeParams[0]], f.intTy,
        payload: ccPerfApplyPayload)
    storeFn.AppendExpr(storeEntry, ExprKind.STORE, [storeCall, storeRet])
    storeFn.AppendExpr(storeEntry, ExprKind.EXIT, [])

    // 8. Function with a NULL literal of CJ function type (exercises ARENA_LITERAL retyping)
    let (litFn, litEntry, litParams) = f.Function("nullFuncLiteral", [f.intTy], f.fnIntToInt)
    let litRet = f.Allocate(litFn, litEntry, f.fnIntToInt)
    litFn.SetGroupParameters(litFn.RootGroup(), litParams, returnValue: litRet)
    let nullLit = ArenaOptLiteral(litFn, f.fnIntToInt, LiteralKind.NULL)
    let nullVal = f.Value(litFn, litEntry, ExprKind.CONSTANT, [nullLit], f.fnIntToInt)
    litFn.AppendExpr(litEntry, ExprKind.STORE, [nullVal, litRet])
    litFn.AppendExpr(litEntry, ExprKind.EXIT, [])

    f.FreezeAll()
    return f
}

private func IsBodyFrozen(body: ChirFuncArena): Bool {
    try {
        body.CreateBlock(body.RootGroup())
        return false
    } catch (_: IllegalStateException) {
        return true
    }
}

@Test
class ArenaClosureConvPerfTest {
    @TestCase
    func globalFunctionUsesConvertWithoutRebuildingGlobalUseIndex(): Unit {
        let f = CCPerfFixture()
        let directOnly = f.AddPlainArithmeticFunc("directOnlyTarget", 1)
        let escaping = f.AddPlainArithmeticFunc("escapingTarget", 2)
        let compilerAdded = f.AddPlainArithmeticFunc("_CCskipMe", 3)
        let (cffiFn, cffiEntry, cffiParams) = f.Function("cffiTarget", [f.intTy], f.intTy, isCFFI: true)
        let cffiRet = f.Allocate(cffiFn, cffiEntry, f.intTy)
        cffiFn.SetGroupParameters(cffiFn.RootGroup(), cffiParams, returnValue: cffiRet)
        cffiFn.AppendExpr(cffiEntry, ExprKind.STORE, [cffiParams[0], cffiRet])
        cffiFn.AppendExpr(cffiEntry, ExprKind.EXIT, [])

        let (applyFn, applyEntry, applyParams) = f.Function("invokeCb", [f.fnIntToInt, f.intTy], f.intTy)
        let applyRet = f.Allocate(applyFn, applyEntry, f.intTy)
        applyFn.SetGroupParameters(applyFn.RootGroup(), applyParams, returnValue: applyRet)
        let applyCall = f.Value(applyFn, applyEntry, ExprKind.APPLY, [applyParams[0], applyParams[1]], f.intTy,
            payload: ccPerfApplyPayload)
        applyFn.AppendExpr(applyEntry, ExprKind.STORE, [applyCall, applyRet])
        applyFn.AppendExpr(applyEntry, ExprKind.EXIT, [])

        // Caller with direct call to directOnly + escaping ref to escaping + direct call to compilerAdded & cffiFn
        let (caller, entry, params) = f.Function("caller", [f.intTy], f.intTy)
        let ret = f.Allocate(caller, entry, f.intTy)
        caller.SetGroupParameters(caller.RootGroup(), params, returnValue: ret)
        let d1 = f.Value(caller, entry, ExprKind.APPLY, [f.FuncVal(caller, directOnly), params[0]], f.intTy,
            payload: ccPerfApplyPayload)
        let d2 = f.Value(caller, entry, ExprKind.APPLY, [f.FuncVal(caller, compilerAdded), d1], f.intTy,
            payload: ccPerfApplyPayload)
        let d3 = f.Value(caller, entry, ExprKind.APPLY, [f.FuncVal(caller, cffiFn), d2], f.intTy,
            payload: ccPerfApplyPayload)
        let e1 = f.Value(caller, entry, ExprKind.APPLY,
            [f.FuncVal(caller, applyFn), f.FuncVal(caller, escaping), d3], f.intTy,
            payload: ccPerfApplyPayload)
        caller.AppendExpr(entry, ExprKind.STORE, [e1, ret])
        caller.AppendExpr(entry, ExprKind.EXIT, [])

        f.FreezeAll()
        @Assert(f.pkg.UsesNeedRebuild())

        let _ = ArenaClosureConversion.RunOnPackage(f.pkg, jobs: 4)

        @Expect(f.pkg.UsesNeedRebuild())
        // Only escapingTarget should get a $Cf global wrapper class; directOnlyTarget must not.
        let cfNames = f.ClosureDefNames("$Cf")
        @Assert(cfNames.size, 1)
        @Expect(cfNames[0].contains("escapingTarget"))
        // Verify direct call to directOnly stayed ARENA_FUNCTION while escaping operand was wrapped.
        var directTargetCalls = 0
        var wrappedAllocations = 0
        for (expr in 0..caller.ExprCount()) {
            if (caller.IsDeleted(expr)) { continue }
            let kind = ArenaKind(caller, expr)
            if (kind == ExprKind.APPLY) {
                let callee = caller.Operand(expr, 0)
                if (ArenaValueTag(callee) == ARENA_FUNCTION &&
                    caller.ReadValue(callee).meta == directOnly.FunctionId()) {
                    directTargetCalls++
                }
                if (ArenaValueTag(callee) == ARENA_FUNCTION &&
                    caller.ReadValue(callee).meta == applyFn.FunctionId()) {
                    @Expect(ArenaValueTag(caller.Operand(expr, 1)) != ARENA_FUNCTION)
                }
            } else if (kind == ExprKind.ALLOCATE) {
                let ty = UInt32(caller.WordAt(caller.Payload(expr), 0))
                let row = f.types.ReadType(ty)
                if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_CLASS)) &&
                    f.types.ReadString(f.types.ReadDefinition(row.defId).name).startsWith("$Cf")) {
                    wrappedAllocations++
                }
            }
        }
        @Expect(directTargetCalls, 1)
        @Expect(wrappedAllocations, 1)
        f.VerifyAll()

        f.pkg.EnsureGlobalUses()
        @Expect(!f.pkg.UsesNeedRebuild())
    }

    @TestCase
    func serialAndParallelClosureConversionProduceIdenticalArenaIR(): Unit {
        let opts = GlobalOptions()
        opts.SetOptimizationLevel(OptimizationLevel.O2)

        let serial = BuildRichClosurePackage()
        let parallel = BuildRichClosurePackage()

        let serialRes = ArenaClosureConversion.RunOnPackage(serial.pkg, opts: opts, jobs: 1)
        let parallelRes = ArenaClosureConversion.RunOnPackage(parallel.pkg, opts: opts, jobs: 8)

        serial.VerifyAll()
        parallel.VerifyAll()

        @Expect(parallel.types.DefinitionCount(), serial.types.DefinitionCount())
        @Expect(parallel.types.FunctionCount(), serial.types.FunctionCount())
        @Expect(parallel.types.TypeCount(), serial.types.TypeCount())
        @Expect(parallelRes.unfrozenBodies, serialRes.unfrozenBodies)
        @Expect(parallelRes.refrozenBodies, serialRes.refrozenBodies)

        let serialText = ChirArenaPrinter.PrintPackage(serial.pkg.ToWirePackage())
        let parallelText = ChirArenaPrinter.PrintPackage(parallel.pkg.ToWirePackage())
        @Expect(parallelText, serialText)
    }

    @TestCase
    func untouchedLambdaFreeBodiesSkipUnfreezeAndMutatedBodiesRefreezeAndVerify(): Unit {
        let f = CCPerfFixture()
        let untouched = Array<ChirFuncArena>(4, { i => f.AddPlainArithmeticFunc("untouched_" + i.toString(), UInt64(i + 1)) })

        // Mutated body 1: indirect closure call
        let (indirectFn, indirectEntry, indirectParams) = f.Function("mutatedIndirect", [f.fnIntToInt, f.intTy], f.intTy)
        let indRet = f.Allocate(indirectFn, indirectEntry, f.intTy)
        indirectFn.SetGroupParameters(indirectFn.RootGroup(), indirectParams, returnValue: indRet)
        let indCall = f.Value(indirectFn, indirectEntry, ExprKind.APPLY, [indirectParams[0], indirectParams[1]], f.intTy,
            payload: ccPerfApplyPayload)
        indirectFn.AppendExpr(indirectEntry, ExprKind.STORE, [indCall, indRet])
        indirectFn.AppendExpr(indirectEntry, ExprKind.EXIT, [])

        // Mutated body 2: escaping lambda with capture
        let (lamHost, lamEntry, lamParams) = f.Function("mutatedLambda", [f.intTy], f.intTy)
        let lamHostRet = f.Allocate(lamHost, lamEntry, f.intTy)
        lamHost.SetGroupParameters(lamHost.RootGroup(), lamParams, returnValue: lamHostRet)
        let (lamVal, childEntry, childParam) = f.AddLambda(lamHost, lamEntry, "_CLlazyTest")
        let childRet = f.Allocate(lamHost, childEntry, f.intTy)
        lamHost.SetGroupParameters(lamHost.ReadBlock(childEntry).group, [childParam], returnValue: childRet)
        let sum = f.Value(lamHost, childEntry, ExprKind.ADD, [lamParams[0], childParam], f.intTy, payload: [2u64])
        lamHost.AppendExpr(childEntry, ExprKind.STORE, [sum, childRet])
        lamHost.AppendExpr(childEntry, ExprKind.EXIT, [])
        let resVal = f.Value(lamHost, lamEntry, ExprKind.APPLY,
            [f.FuncVal(lamHost, indirectFn), lamVal, f.IntConst(lamHost, lamEntry, 5)], f.intTy,
            payload: ccPerfApplyPayload)
        lamHost.AppendExpr(lamEntry, ExprKind.STORE, [resVal, lamHostRet])
        lamHost.AppendExpr(lamEntry, ExprKind.EXIT, [])

        let originalFuncs = f.types.FunctionCount()
        f.FreezeAll()
        let epochsBefore = Array<UInt64>(untouched.size, { i => untouched[i].MutationEpoch() })
        let mutatedEpochsBefore = [indirectFn.MutationEpoch(), lamHost.MutationEpoch()]

        let res = ArenaClosureConversion.RunOnPackage(f.pkg, jobs: 4)

        // Exactly the 2 mutated bodies were unfrozen; the 4 untouched lambda-free bodies skipped unfreeze & re-freeze.
        @Expect(res.unfrozenBodies, 2)
        let newFuncs = Int64(f.types.FunctionCount() - originalFuncs)
        @Assert(newFuncs > 0)
        @Expect(res.refrozenBodies, 2 + newFuncs)

        // Untouched bodies kept exact mutation epoch and remained frozen.
        for (i in 0..untouched.size) {
            @Expect(untouched[i].MutationEpoch(), epochsBefore[i])
            @Expect(IsBodyFrozen(untouched[i]), true)
        }
        // Mutated bodies actually mutated, re-froze, and pass verifier.
        @Expect(indirectFn.MutationEpoch() > mutatedEpochsBefore[0], true)
        @Expect(lamHost.MutationEpoch() > mutatedEpochsBefore[1], true)
        @Expect(IsBodyFrozen(indirectFn), true)
        @Expect(IsBodyFrozen(lamHost), true)
        for (id in originalFuncs..f.types.FunctionCount()) {
            if (let Some(body) <- f.pkg.GetBody(id)) {
                @Expect(IsBodyFrozen(body), true)
            }
        }
        f.VerifyAll()
    }

    @TestCase
    func demotedSpecializedBaseStillTriggersReconcileABI(): Unit {
        DemotedSpecializedBaseCase(annotateAutoEnv: true)
    }

    // Same name, same parent and ABSTRACT, but no AutoEnv annotation: the pass must not
    // classify the definition as a specialized closure base by name alone.
    @TestCase
    func sameNameAbstractChildWithoutAutoEnvIsNotReconciled(): Unit {
        DemotedSpecializedBaseCase(annotateAutoEnv: false)
    }

    private func DemotedSpecializedBaseCase(annotateAutoEnv!: Bool): Unit {
        let f = CCPerfFixture()
        // Pre-existing generic base & specialized base with the exact name "$CiF0llE"
        // that Base((Int64) -> Int64) will re-synthesize via AddClass, demoting preCi's
        // ccDefFlagClosure bit while keeping ccDefFlagSpecialized set.
        var preCgDef = DefSlot()
        preCgDef.kind = 2
        preCgDef.name = f.types.strings.Intern("$PreCgParent")
        preCgDef.sourceName = preCgDef.name
        preCgDef.packageName = f.types.strings.Intern("imported.pkg")
        let preCgId = f.types.ReserveDefinition(preCgDef)
        var preCgTyRow = TypeSlot()
        preCgTyRow.kind = UInt8(TypeKindIndex(TypeKind.TYPE_CLASS))
        preCgTyRow.defId = preCgId
        preCgDef.typeId = f.types.InternType(preCgTyRow, [])
        f.types.SetDefinition(preCgId, preCgDef)
        f.pkg.AddDefinition(preCgId)

        var preCiDef = DefSlot()
        preCiDef.kind = 2
        preCiDef.name = f.types.strings.Intern("$CiF0llE")
        preCiDef.sourceName = preCiDef.name
        preCiDef.packageName = f.types.strings.Intern("imported.pkg")
        preCiDef.superClass = preCgDef.typeId
        preCiDef.parents = f.types.StoreDeclarationIds([preCgDef.typeId])
        preCiDef.attrBits |= ArenaAttr(Attribute.ABSTRACT)
        let preCiId = f.types.ReserveDefinition(preCiDef)
        var preCiTyRow = TypeSlot()
        preCiTyRow.kind = UInt8(TypeKindIndex(TypeKind.TYPE_CLASS))
        preCiTyRow.defId = preCiId
        preCiDef.typeId = f.types.InternType(preCiTyRow, [])
        f.types.SetDefinition(preCiId, preCiDef)
        f.pkg.AddDefinition(preCiId)
        if (annotateAutoEnv) {
            // Same sidecar shape ArenaClosureConversion.AddClass writes for closure classes.
            var preCiExtra = WireDeclExtra()
            preCiExtra.annotations = f.pkg.wireMetadata.annotations.Append([
                ArenaAnnotationSlot(CHIRFB_ANNOTATION_IS_AUTO_ENV_CLASS, 1)])
            f.pkg.wireMetadata.defs[preCiId] = preCiExtra
        }

        let preCgRef = ArenaOptRef(f.types, preCgDef.typeId)
        let preCiRef = ArenaOptRef(f.types, preCiDef.typeId)

        // Plain non-closure holder class with member 0 typed as Ref($PreCgParent) (non-specialized).
        var holderDef = DefSlot()
        holderDef.kind = 2
        holderDef.name = f.types.strings.Intern("PlainHolder")
        holderDef.sourceName = holderDef.name
        holderDef.packageName = f.types.strings.Intern(f.pkg.name)
        let holderId = f.types.ReserveDefinition(holderDef)
        var holderTyRow = TypeSlot()
        holderTyRow.kind = UInt8(TypeKindIndex(TypeKind.TYPE_CLASS))
        holderTyRow.defId = holderId
        holderDef.typeId = f.types.InternType(holderTyRow, [])
        var fieldMember = ArenaMemberSlot()
        fieldMember.typeId = preCgRef
        fieldMember.name = f.types.strings.Intern("cb")
        fieldMember.linkageName = fieldMember.name
        fieldMember.owner = holderId
        holderDef.members = f.types.StoreDeclarationIds([f.types.AddMember(fieldMember)])
        f.types.SetDefinition(holderId, holderDef)
        f.pkg.AddDefinition(holderId)
        let holderRef = ArenaOptRef(f.types, holderDef.typeId)

        // Function 1: triggers Base((Int64) -> Int64) -> AddClass("$CiF0llE"), demoting preCiId.
        let (triggerFn, triggerEntry, triggerParams) = f.Function("triggerDemotion", [f.fnIntToInt], f.intTy)
        let triggerRet = f.Allocate(triggerFn, triggerEntry, f.intTy)
        triggerFn.SetGroupParameters(triggerFn.RootGroup(), triggerParams, returnValue: triggerRet)
        let called = f.Value(triggerFn, triggerEntry, ExprKind.APPLY,
            [triggerParams[0], f.IntConst(triggerFn, triggerEntry, 1)], f.intTy, payload: ccPerfApplyPayload)
        triggerFn.AppendExpr(triggerEntry, ExprKind.STORE, [called, triggerRet])
        triggerFn.AppendExpr(triggerEntry, ExprKind.EXIT, [])

        // Function 2: ONLY closure-like value in this body has the demoted preCiRef type
        // (ccReconcileClosure cleared, ccReconcileSpecialized still set).
        // ReconcileField must rewrite the FIELD result from preCiRef to preCgRef.
        let (readerFn, readerEntry, readerParams) = f.Function("readDemotedField", [holderRef], f.intTy)
        let readerRet = f.Allocate(readerFn, readerEntry, f.intTy)
        readerFn.SetGroupParameters(readerFn.RootGroup(), readerParams, returnValue: readerRet)
        let fieldVal = f.Value(readerFn, readerEntry, ExprKind.FIELD, [readerParams[0]], preCiRef, payload: [0u64])
        readerFn.AppendExpr(readerEntry, ExprKind.STORE, [f.IntConst(readerFn, readerEntry, 0), readerRet])
        readerFn.AppendExpr(readerEntry, ExprKind.EXIT, [])

        // Inputs as the pass sees them before conversion.
        @Assert(f.pkg.IsAutoEnvClass(preCiId), annotateAutoEnv)
        @Assert((f.types.ReadDefinition(preCiId).attrBits & ArenaAttr(Attribute.ABSTRACT)) != 0, true)
        @Assert(f.types.ReadDefinition(preCiId).superClass, preCgDef.typeId)
        @Assert(readerFn.ReadValue(fieldVal).typeId, preCiRef)

        f.FreezeAll()
        let _ = ArenaClosureConversion.RunOnPackage(f.pkg, jobs: 4)

        // Verify a new "$CiF0llE" was synthesized (demoting preCiId).
        var ciCount = 0
        for (defId in 0..f.types.DefinitionCount()) {
            if (f.types.ReadString(f.types.ReadDefinition(defId).name) == "$CiF0llE") { ciCount++ }
        }
        @Assert(ciCount, 2)

        if (annotateAutoEnv) {
            // ReconcileField must have run on readDemotedField and rewritten fieldVal to preCgRef.
            @Expect(readerFn.ReadValue(fieldVal).typeId, preCgRef)
        } else {
            // Not a closure class: the FIELD result keeps its declared type.
            @Expect(readerFn.ReadValue(fieldVal).typeId, preCiRef)
        }
        f.VerifyAll()
    }
}
