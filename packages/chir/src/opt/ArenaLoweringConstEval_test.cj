package cjcj::chir.opt

import cjcj::chir.*
import cjcj::chir.bchir.{BCHIR, BCHIRDefinition, BCHIRPushOpWithName, BCHIRSClassInfo}
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.SourceManager as BasicSourceManager
import cjcj::utils.OverflowStrategy

@Test
class ArenaLoweringConstEvalTest {
    @TestCase
    public func constEvalRewritesScalarGlobalAndDetachesInitializer(): Unit {
        let f = LoweringFixture()
        let (fn, block) = f.Define("answerInit")
        fn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        fn.EnableAttr(Attribute.CONST)
        let global = f.b.Global(f.c.GetRefTy(f.c.GetInt64Ty()), "answer")
        f.InitGlobal(global, fn)
        block.Store(f.Number(block, -67), global)
        f.Exit(block)
        let (packageInit, entry) = f.Define("packageInit")
        f.c.SetPackageInitFuncIds(packageInit.id, packageInit.id)
        entry.Apply(f.c.GetUnitTy(), fn)
        f.Exit(entry)
        let arena = f.Finish()
        let id = fn.id
        let globalId = global
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        ArenaConstEval(diag).RunOnPackage(arena, ArrayList<BCHIR>())
        let row = arena.typeArena.ReadGlobal(globalId)
        @Expect(row.initializerKind, 1u8)
        @Expect(arena.typeArena.ReadConstant(row.initializer).bits, BCHIRUInt64FromCell(-67i64))
        @Expect(arena.HasBody(id), false)
        let body = LoweringBody(arena, packageInit).Freeze(verify: true)
        @Expect(LoweringKinds(body, LoweringEntry(body)), [ExprKindIndex(ExprKind.EXIT)])
    }

    @TestCase
    public func constEvalScalarTryApplyRewritesToGotoNormalSuccessor(): Unit {
        let f = LoweringFixture()
        let (fn, block, global) = ScalarConstInitializer(f, "answer")
        block.Store(f.Number(block, 67), global)
        f.Exit(block)

        let (packageInit, entry) = f.Define("packageInit")
        f.c.SetPackageInitFuncIds(packageInit.id, f.pkg.literalInit)
        let group = entry.group
        let normal = group.Block()
        let exception = group.Block()
        entry.TryApply(f.c.GetUnitTy(), fn, ArenaCallContext(), normal, exception)
        f.Exit(normal)
        f.Exit(exception)

        let pkg = f.Finish()
        let body = LoweringBody(pkg, packageInit)
        let entryId = LoweringEntry(body)
        let before = body.ReadBlock(entryId).lastExpr
        @Assert(ArenaExprKind(body.ReadExpr(before).kind), ExprKind.TRY_APPLY)
        let first = body.FirstSuccessor(before)
        let normalId = body.ReadValue(body.Operand(before, first)).meta
        let exceptionId = body.ReadValue(body.Operand(before, first + 1)).meta
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        ArenaConstEval(diag).RunOnPackage(pkg, ArrayList<BCHIR>())

        let row = pkg.typeArena.ReadGlobal(global)
        @Assert(row.initializerKind, 1u8)
        @Expect(pkg.typeArena.ReadConstant(row.initializer).bits, 67u64)
        @Expect(!pkg.HasBody(fn.id))
        ChirArenaVerifier.Verify(body)
        let after = body.ReadBlock(entryId).lastExpr
        @Assert(after != ARENA_INVALID_ID)
        @Assert(ArenaExprKind(body.ReadExpr(after).kind), ExprKind.GOTO)
        @Expect(body.ReadValue(body.Operand(after, body.FirstSuccessor(after))).meta, normalId)
        @Expect(body.ReadBlock(normalId).predLen, 1u32)
        @Expect(body.Predecessor(normalId, 0), entryId)
        @Expect(body.ReadBlock(exceptionId).predLen, 0u32)
    }

    @TestCase
    public func scalarRewritePreservesSpawnPayload(): Unit {
        CheckScalarRewrite(ExprKind.SPAWN)
    }

    @TestCase
    public func scalarRewritePreservesTrySpawnPayload(): Unit {
        CheckScalarRewrite(ExprKind.TRY_SPAWN)
    }

    @TestCase
    public func scalarRewritePreservesWrappedRawMethod(): Unit {
        CheckScalarRewrite(ExprKind.APPLY)
    }

    private func CheckScalarRewrite(kind: ExprKind): Unit {
        let f = LoweringFixture()
        let (referenced, entry, global) = ScalarConstInitializer(f, "referenced")
        entry.Store(f.Number(entry, 41), global)
        f.Exit(entry)
        let (dead, deadEntry, deadGlobal) = ScalarConstInitializer(f, "unreferenced")
        deadEntry.Store(f.Number(deadEntry, 42), deadGlobal)
        f.Exit(deadEntry)
        let (host, block) = f.Define("loadScalars")
        block.Apply(f.c.GetUnitTy(), dead)
        block.Apply(f.c.GetUnitTy(), referenced)
        if (kind == ExprKind.APPLY) {
            // A direct callee occurrence alone is removable. A second reference in
            // its annotation requires the declaration to remain addressable.
            let call = block.Apply(f.c.GetUnitTy(), referenced)
            block.body.SetExprAnnotations(block.emit.DefExpr(call),
                [ArenaAnnotationSlot(CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD, UInt64(referenced.id))])
            f.Exit(block)
        } else {
            let value = f.Number(block, 0)
            if (kind == ExprKind.SPAWN) {
                block.emit.CreateSpawn(f.c.GetUnitTy(), value, block.id, closure: referenced.id)
                f.Exit(block)
            } else {
                let group = block.group
                let normal = group.Block()
                let failure = group.Block()
                block.emit.CreateTrySpawn(f.c.GetUnitTy(), value, normal.id, failure.id, block.id, closure: referenced.id)
                f.Exit(normal)
                f.Exit(failure)
            }
        }
        let pkg = f.Finish()
        let types = pkg.typeArena
        let target = referenced.id
        let unreferenced = dead.id
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        ArenaConstEval(diag).RunOnPackage(pkg, ArrayList<BCHIR>(), initFuncs: Some([target, unreferenced]), jobs: 8)
        @Assert(types.ReadGlobal(global).initializerKind, 1u8)
        @Expect(types.ReadGlobal(deadGlobal).initializerKind, 1u8)
        @Expect(!pkg.HasBody(unreferenced))
        @Assert(pkg.HasBody(target))
        let body = LoweringBody(pkg, host).Freeze(verify: true)
        @Expect(LoweringKinds(body, LoweringEntry(body))[0], ExprKindIndex(ExprKind.APPLY))
        @Expect(!pkg.funcUses.contains(unreferenced))
        @Expect(pkg.funcUses[target].size, if (kind == ExprKind.APPLY) { 3 } else { 2 })
    }

    private func ScalarConstInitializer(f: LoweringFixture, name: String): (OptFn, OptBlock, GlobalId) {
        let (fn, entry) = f.Define(name + "Init")
        fn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        fn.EnableAttr(Attribute.CONST)
        let global = f.b.Global(f.c.GetRefTy(f.c.GetInt64Ty()), name)
        f.InitGlobal(global, fn)
        return (fn, entry, global)
    }

    @TestCase
    public func constEvalWireRoundTripPreservesNonNullConstValueAndSkipsUnrunInitializer(): Unit {
        let f = LoweringFixture()
        let def = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "_ConstCell")
        let cell = f.c.GetClassTy(def, [])
        let ref = f.c.GetRefTy(cell)
        f.b.SetNominalType(def, cell)
        f.b.Field(def, "value", f.c.GetInt64Ty())
        for ((name, number) in [("runInit", 67i64), ("unrunInit", 85i64)]) {
            let (fn, entry) = f.Define(name)
            fn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
            fn.EnableAttr(Attribute.CONST)
            let global = f.b.Global(f.c.GetRefTy(ref), name + "Storage")
            f.InitGlobal(global, fn)
            let value = entry.Allocate(ref, cell)
            let object = value
            entry.emit.CreateStoreElementRef(f.Number(entry, number), object, [0], entry.id)
            entry.Store(object, global)
            f.Exit(entry)
        }
        let wire = f.Finish().ToWirePackage()
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        for (explicitOrder in [false, true]) {
            let decoded = LoweringRoundTrip(wire)
            let pkg = ChirArenaPackage.BuildFromWirePackage(decoded)
            let run = LoweringFunctionNamed(decoded, "runInit")
            let unrun = LoweringFunctionNamed(decoded, "unrunInit")
            @Assert(pkg.initFuncsForConstVar.isEmpty())
            if (explicitOrder) { pkg.initFuncsForConstVar.add(run.FunctionId()) }
            pass.RunOnPackage(pkg, ArrayList<BCHIR>())
            let rewritten = pkg.GetBody(run.FunctionId()).getOrThrow()
            @Expect(!refEq(rewritten, run))
            let body = rewritten.Freeze(verify: true)
            let allocate = body.ReadBlock(LoweringEntry(body)).firstExpr
            let number = body.ReadLink(allocate).next
            let fieldStore = body.ReadLink(number).next
            let globalStore = body.ReadLink(fieldStore).next
            @Assert(ArenaExprKind(body.ReadExpr(allocate).kind), ExprKind.ALLOCATE)
            @Expect(ArenaConstOf(body, body.Operand(fieldStore, 0)).getOrThrow().bits, 67u64)
            @Expect(body.Operand(globalStore, 0), body.ReadExpr(allocate).result)
            @Expect(refEq(pkg.GetBody(unrun.FunctionId()).getOrThrow(), unrun), explicitOrder)
        }
    }

    private func ConstEvalDependencyFixture(call!: String = "", producerDispatch!: Bool = false):
        (LoweringFixture, OptFn, OptFn) {
        let f = LoweringFixture()
        let def = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "_ConstDependency")
        let cell = f.c.GetClassTy(def, [])
        let ref = f.c.GetRefTy(cell)
        f.b.SetNominalType(def, cell)
        f.b.Field(def, "value", f.c.GetInt64Ty())
        let a = f.b.Global(f.c.GetRefTy(ref), "A")
        let b = f.b.Global(f.c.GetRefTy(ref), "B")
        let (initA, entryA) = f.Define("initA")
        let (initB, entryB) = f.Define("initB")
        for ((global, fn) in [(a, initA), (b, initB)]) {
            f.InitGlobal(global, fn)
            fn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
            fn.EnableAttr(Attribute.CONST)
        }
        if (producerDispatch || call == "invoke" || call == "tryInvoke") {
            let (method, methodEntry) = f.Define("readVirtual", parameters: [ref])
            method.EnableAttr(Attribute.VIRTUAL)
            method.EnableAttr(Attribute.CONST)
            f.Method(def, method)
            f.Exit(methodEntry)
            let (helper, entry) = f.Define("dispatchB")
            helper.EnableAttr(Attribute.CONST)
            let receiver = entry.Allocate(ref, cell)
            let context = ArenaInvokeContext(helper.Ref(method), receiver, ArenaCallContext(thisType: Some(ref)))
            if (call == "tryInvoke") {
                let group = entry.group
                let success = group.Block()
                let failure = group.Block()
                entry.emit.CreateTryInvoke(f.c.GetUnitTy(), context, success.id, failure.id, entry.id)
                f.Exit(success)
                f.Exit(failure)
            } else {
                entry.emit.CreateInvoke(f.c.GetUnitTy(), context, entry.id)
                f.Exit(entry)
            }
            let caller = if (producerDispatch) { entryB } else { entryA }
            caller.Apply(f.c.GetUnitTy(), helper)
        }
        if (call == "functionArg") {
            let signature = f.c.GetFuncTy([], ref)
            let external = f.b.Declare(signature, "externalReadB")
            let (helper, entry) = f.Define("acceptFunction", parameters: [signature])
            helper.EnableAttr(Attribute.CONST)
            f.Exit(entry)
            let ctx = ArenaCallContext(args: [initA.Ref(external)])
            entryA.Apply(f.c.GetUnitTy(), helper, ctx)
        }
        let read: IrVal = if (call == "helper" || call == "callback") {
            let (helper, entry) = f.Define("readB", result: Some(ref))
            helper.EnableAttr(Attribute.CONST)
            let slot = entry.Allocate(f.c.GetRefTy(ref), ref)
            let result = slot
            entry.group.ReturnSlot(result)
            let load = entry.Load(ref, b)
            entry.Store(load, result)
            f.Exit(entry)
            if (call == "callback") {
                let callback = f.b.Declare(f.c.GetFuncTy([f.c.ReadFunction(helper.id).signature], ref),
                    "callNow")
                callback.EnableAttr(Attribute.IMPORTED)
                entryA.Apply(ref, callback, args: [initA.Ref(helper)])
            } else {
                entryA.Apply(ref, helper)
            }
        } else if (call == "unknown") {
            let external = f.b.Declare(f.c.GetFuncTy([], ref), "externalReadB")
            entryA.Apply(ref, external)
        } else {
            entryA.Load(ref, b)
        }
        entryA.Store(read, a)
        f.Exit(entryA)
        let allocate = entryB.Allocate(ref, cell)
        let object = allocate
        entryB.emit.CreateStoreElementRef(f.Number(entryB, 67), object, [0], entryB.id)
        entryB.Store(object, b)
        f.Exit(entryB)
        return (f, initA, initB)
    }

    private func ExpectConstDependency(pkg: ChirArenaPackage, id: FuncId): Unit {
        let body = pkg.GetBody(id).getOrThrow().Freeze(verify: true)
        let alloc = body.ReadBlock(LoweringEntry(body)).firstExpr
        @Assert(ArenaExprKind(body.ReadExpr(alloc).kind), ExprKind.ALLOCATE)
        let number = body.ReadLink(alloc).next
        let fieldStore = body.ReadLink(number).next
        let store = body.ReadLink(fieldStore).next
        @Expect(ArenaConstOf(body, body.Operand(fieldStore, 0)).getOrThrow().bits, 67u64)
        @Expect(body.Operand(store, 0), body.ReadExpr(alloc).result)
    }

    @TestCase
    public func constEvalWireOrderFollowsPackageInitDependencyWhenDirectoryReversed(): Unit {
        let (f, initA, initB) = ConstEvalDependencyFixture()
        let (fileInit, fileEntry) = f.Define("fileInit")
        fileInit.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        fileInit.EnableAttr(Attribute.INITIALIZER)
        fileEntry.Apply(f.c.GetUnitTy(), initB)
        f.Exit(fileEntry)
        let (packageInit, entry) = f.Define("packageInit")
        for (callee in [fileInit, initA]) {
            entry.Apply(f.c.GetUnitTy(), callee)
        }
        f.Exit(entry)
        f.c.SetPackageInitFuncIds(packageInit.id, f.pkg.literalInit)
        let wire = f.Finish().ToWirePackage()
        let initless = ChirArenaWirePackage(wire.name, wire.types, wire.functions, globals: wire.globals,
            definitions: wire.definitions, initFunc: ARENA_INVALID_ID)
        for (input in [wire, initless]) {
            let decoded = LoweringRoundTrip(input)
            let pkg = ChirArenaPackage.BuildFromWirePackage(decoded)
            let types = pkg.typeArena
            @Assert(pkg.initFuncsForConstVar.isEmpty())
            @Assert(decoded.globals.map({ id => ArenaSymbolName(types, types.ReadGlobal(id).name) }), ["A", "B"])
            let diag = BasicDiagnosticEngine()
            diag.SetSourceManager(BasicSourceManager())
            ArenaConstEval(diag).RunOnPackage(pkg, ArrayList<BCHIR>())
            ExpectConstDependency(pkg, LoweringFunctionNamed(decoded, "initA").FunctionId())
        }
    }

    @TestCase
    public func constEvalDirectImportAndNonLinearCfgPackageInitPreserveDependencyOrder(): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        for (nonLinear in [false, true]) {
            let (f, initA, initB) = ConstEvalDependencyFixture()
            let (packageInit, entry) = f.Define("packageInit")
            f.c.SetPackageInitFuncIds(packageInit.id, f.pkg.literalInit)
            if (nonLinear) {
                let group = entry.group
                let callA = group.Block()
                let callB = group.Block()
                entry.Jump(callB)
                callB.Apply(f.c.GetUnitTy(), initB)
                callB.Jump(callA)
                callA.Apply(f.c.GetUnitTy(), initA)
                f.Exit(callA)
                let wire = LoweringRoundTrip(ArenaExportWirePackage(f.Finish()))
                let pkg = ChirArenaPackage.BuildFromWirePackage(wire)
                @Assert(pkg.initFuncsForConstVar.isEmpty())
                pass.RunOnPackage(pkg, ArrayList<BCHIR>())
                ExpectConstDependency(pkg, LoweringFunctionNamed(wire, "initA").FunctionId())
            } else {
                for (fn in [initB, initA]) {
                    entry.Apply(f.c.GetUnitTy(), fn)
                }
                f.Exit(entry)
                let pkg = f.Finish()
                let idA = initA.id
                let idB = initB.id
                @Assert(pkg.initFuncsForConstVar.toArray(), [idA, idB])
                pass.RunOnPackage(pkg, ArrayList<BCHIR>())
                ExpectConstDependency(pkg, idA)
            }
        }
        for (call in ["helper", "unknown"]) {
            let (f, initA, initB) = ConstEvalDependencyFixture(call: call)
            let pkg = f.Finish()
            let idA = initA.id
            let idB = initB.id
            let original = LoweringBody(pkg, initA)
            let originalB = LoweringBody(pkg, initB)
            @Assert(pkg.initFunc, ARENA_INVALID_ID)
            @Assert(pkg.initFuncsForConstVar.toArray(), [idA, idB])
            pass.RunOnPackage(pkg, ArrayList<BCHIR>())
            if (call == "helper") {
                ExpectConstDependency(pkg, idA)
            } else {
                @Expect(refEq(LoweringBody(pkg, initA), original))
                @Expect(!refEq(LoweringBody(pkg, initB), originalB))
            }
        }
    }

    @TestCase
    public func constEvalTryApplyAndDiamondCfgPackageInitPreserveDependencyOrder(): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        for (shape in ["tryApply", "diamond", "empty"]) {
            let (f, initA, initB) = ConstEvalDependencyFixture()
            let (packageInit, entry) = f.Define("packageInit")
            f.c.SetPackageInitFuncIds(packageInit.id, f.pkg.literalInit)
            let group = entry.group
            if (shape == "tryApply") {
                let callA = group.Block()
                let success = group.Block()
                let failure = group.Block()
                entry.TryApply(f.c.GetUnitTy(), initB, ArenaCallContext(), callA, failure)
                callA.TryApply(f.c.GetUnitTy(), initA, ArenaCallContext(), success, failure)
                f.Exit(success)
                f.Exit(failure)
            } else if (shape == "diamond") {
                let join = group.Block()
                let callB = group.Block()
                let condition = entry.BoolConst(false)
                entry.Branch(condition, join, callB)
                callB.Apply(f.c.GetUnitTy(), initB)
                callB.Jump(join)
                join.Apply(f.c.GetUnitTy(), initA)
                f.Exit(join)
            } else {
                f.Exit(entry)
            }
            let pkg = f.Finish()
            let idA = initA.id
            @Assert(pkg.initFuncsForConstVar.toArray(), [idA, initB.id])
            // A fallback seeded only with B cannot mask a missed TRY_APPLY to A.
            if (shape == "tryApply") { pkg.initFuncsForConstVar.remove(at: 0) }
            let dependencies = ArrayList<BCHIR>()
            pass.RunOnPackage(pkg, dependencies)
            ExpectConstDependency(pkg, idA)
            @Expect(dependencies[0].initFuncsForConsts.toArray(), ["initB", "initA"])
        }
    }

    @TestCase
    public func constEvalUniformUnresolvedAndInvokeFilteringPreservesIndependentInit(): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        for (call in ["unknown", "invoke", "tryInvoke"]) {
            for (mode in ["packageInit", "explicit", "fallback"]) {
                let (f, initA, initB) = ConstEvalDependencyFixture(call: call)
                if (mode == "packageInit") {
                    let (packageInit, entry) = f.Define("packageInit")
                    for (fn in [initB, initA]) {
                        entry.Apply(f.c.GetUnitTy(), fn)
                    }
                    f.Exit(entry)
                    f.c.SetPackageInitFuncIds(packageInit.id, f.pkg.literalInit)
                }
                let pkg = f.Finish()
                let originalA = LoweringBody(pkg, initA)
                let originalB = LoweringBody(pkg, initB)
                let idB = originalB.FunctionId()
                let dependencies = ArrayList<BCHIR>()
                let explicit: Option<Array<FuncId>> = if (mode == "explicit") { Some([idB]) } else { None }
                pass.RunOnPackage(pkg, dependencies, initFuncs: explicit)
                @Expect(refEq(LoweringBody(pkg, initA), originalA))
                @Expect(!refEq(LoweringBody(pkg, initB), originalB))
                @Expect(dependencies[0].initFuncsForConsts.toArray(), ["initB"])
                @Expect(!dependencies[0].GetFunctions().any({ entry => entry.name == "initA" || entry.name == "dispatchB" }))
                ExpectConstDependency(pkg, idB)
            }
        }
    }

    @TestCase
    public func constEvalDiamondBranchTrueSkipsUntakenInitializer(): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        for (shape in ["true", "runtimeBranch", "runtimeSwitch", "conditionalOnly"]) {
            let f = LoweringFixture()
            let (initA, entryA, a) = ScalarConstInitializer(f, "a")
            let (initB, entryB, b) = ScalarConstInitializer(f, "b")
            entryA.Store(f.Number(entryA, 67), a)
            entryB.Store(f.Number(entryB, 85), b)
            f.Exit(entryA)
            f.Exit(entryB)
            let conditionType = if (shape == "runtimeSwitch") { f.c.GetInt64Ty() } else { f.c.GetBoolTy() }
            let (packageInit, entry) = f.Define("packageInit", parameters: [conditionType])
            f.c.SetPackageInitFuncIds(packageInit.id, f.pkg.literalInit)
            let group = entry.group
            let join = group.Block()
            let callB = group.Block()
            let condition: IrVal = if (shape == "true") {
                let literal = entry.BoolConst(true)
                literal
            } else {
                packageInit.Param(0)
            }
            if (shape == "runtimeSwitch") {
                entry.emit.CreateMultiBranch(condition, join.id, [1], [callB.id], entry.id)
            } else {
                entry.Branch(condition, join, callB)
            }
            callB.Apply(f.c.GetUnitTy(), initB)
            callB.Jump(join)
            if (shape != "conditionalOnly") {
                join.Apply(f.c.GetUnitTy(), initA)
            }
            f.Exit(join)

            let pkg = f.Finish()
            let originalB = LoweringBody(pkg, initB)
            let dependencies = ArrayList<BCHIR>()
            pass.RunOnPackage(pkg, dependencies)
            let expectA = shape != "conditionalOnly"
            @Expect(dependencies[0].initFuncsForConsts.toArray(), if (expectA) { ["aInit"] } else { [] })
            @Expect(pkg.typeArena.ReadGlobal(a).initializerKind,
                if (expectA) { 1u8 } else { 2u8 })
            @Expect(pkg.typeArena.ReadGlobal(b).initializerKind, 2u8)
            @Expect(refEq(LoweringBody(pkg, initB), originalB))
        }
    }

    @TestCase
    public func constEvalExcludesDependentConsumersFunctionArgOperandsAndAllowsDependencyImports(): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        for (mode in ["packageInit", "explicit", "fallback", "lateProducer", "unscheduledProducer", "functionArg"]) {
            let blockedProducer = mode == "packageInit" || mode == "explicit" || mode == "fallback"
            let call = if (mode == "functionArg") { "functionArg" } else { "helper" }
            let (f, initA, initB) = ConstEvalDependencyFixture(call: call, producerDispatch: blockedProducer)
            let (initC, entryC, c) = ScalarConstInitializer(f, "c")
            entryC.Store(f.Number(entryC, 23), c)
            f.Exit(entryC)
            if (mode == "packageInit" || mode == "unscheduledProducer") {
                let parameters: Array<ChirTypeId> = if (mode == "packageInit") { [] } else { [f.c.GetBoolTy()] }
                let (packageInit, entry) = f.Define("packageInit", parameters: parameters)
                f.c.SetPackageInitFuncIds(packageInit.id, f.pkg.literalInit)
                var join = entry
                if (mode == "packageInit") {
                    entry.Apply(f.c.GetUnitTy(), initB)
                } else {
                    let group = entry.group
                    join = group.Block()
                    let callB = group.Block()
                    entry.Branch(packageInit.Param(0), join, callB)
                    callB.Apply(f.c.GetUnitTy(), initB)
                    callB.Jump(join)
                }
                for (fn in [initA, initC]) {
                    join.Apply(f.c.GetUnitTy(), fn)
                }
                f.Exit(join)
            }

            let pkg = f.Finish()
            let originalA = LoweringBody(pkg, initA)
            let originalB = LoweringBody(pkg, initB)
            let idA = originalA.FunctionId()
            let idB = originalB.FunctionId()
            let idC = initC.id
            let explicit: Option<Array<FuncId>> = match (mode) {
                case "explicit" => Some([idB, idA, idC])
                case "lateProducer" => Some([idA, idB, idC])
                case "functionArg" => Some([idB, idC])
                case _ => None
            }
            let dependencies = ArrayList<BCHIR>()
            pass.RunOnPackage(pkg, dependencies, initFuncs: explicit)
            let evaluatesB = !blockedProducer && mode != "unscheduledProducer"
            let bchir = dependencies[0]
            @Expect(bchir.initFuncsForConsts.toArray(), if (evaluatesB) { ["initB", "cInit"] } else { ["cInit"] })
            @Expect(!bchir.GetFunctions().any({ fn => fn.name == "initA" }))
            @Expect(refEq(LoweringBody(pkg, initA), originalA))
            if (evaluatesB) {
                ExpectConstDependency(pkg, idB)
            } else {
                @Expect(refEq(LoweringBody(pkg, initB), originalB))
            }
            if (blockedProducer) {
                @Expect(!bchir.GetFunctions().any({ fn => fn.name == "initB" || fn.name == "dispatchB" ||
                    fn.name == "readB" }))
            }
            let row = pkg.typeArena.ReadGlobal(c)
            @Assert(row.initializerKind, 1u8)
            @Expect(pkg.typeArena.ReadConstant(row.initializer).bits, 23u64)
        }

        let f = LoweringFixture()
        let int = f.c.GetInt64Ty()
        let (initializer, entry, global) = ScalarConstInitializer(f, "imported")
        let imported = f.b.Declare(f.c.GetFuncTy([], int), "readDependency")
        imported.EnableAttr(Attribute.IMPORTED)
        let call = entry.Apply(int, imported)
        entry.Store(call, global)
        f.Exit(entry)
        let pkg = f.Finish()
        let dependency = BCHIR()
        dependency.packageName = "dependency"
        let bytecode = BCHIRDefinition()
        bytecode.PushOp(OpCode.DROP)
        bytecode.PushOp(OpCode.INT64)
        bytecode.Push8Bytes(67)
        bytecode.PushOp(OpCode.RETURN)
        dependency.AddFunction("readDependency", bytecode)
        let dependencies = ArrayList<BCHIR>([dependency])
        pass.RunOnPackage(pkg, dependencies)
        @Expect(dependencies[1].initFuncsForConsts.toArray(), ["importedInit"])
        @Expect(!pkg.HasBody(initializer.id))
        let row = pkg.typeArena.ReadGlobal(global)
        @Assert(row.initializerKind, 1u8)
        @Expect(pkg.typeArena.ReadConstant(row.initializer).bits, 67u64)
    }

    @TestCase
    public func constEvalExcludedTryApplyKeepsExceptionEdgeAndSkipsNormalOnlySuccessor(): Unit {
        let (f, _, initB) = ConstEvalDependencyFixture(producerDispatch: true)
        let (initC, entryC, c) = ScalarConstInitializer(f, "c")
        entryC.Store(f.Number(entryC, 23), c)
        f.Exit(entryC)
        let (packageInit, entry) = f.Define("packageInit")
        f.c.SetPackageInitFuncIds(packageInit.id, f.pkg.literalInit)
        let group = entry.group
        let normal = group.Block()
        let exception = group.Block()
        entry.TryApply(f.c.GetUnitTy(), initB, ArenaCallContext(), normal, exception)
        normal.Apply(f.c.GetUnitTy(), initC)
        f.Exit(normal)
        f.Exit(exception)

        let pkg = f.Finish()
        let body = LoweringBody(pkg, packageInit)
        let originalC = LoweringBody(pkg, initC)
        let dependencies = ArrayList<BCHIR>()
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        ArenaConstEval(diag).RunOnPackage(pkg, dependencies)
        @Expect(dependencies[0].initFuncsForConsts.isEmpty())
        @Assert(pkg.HasBody(originalC.FunctionId()))
        @Expect(refEq(LoweringBody(pkg, initC), originalC))
        @Expect(pkg.typeArena.ReadGlobal(c).initializerKind, 2u8)
        let term = body.ReadBlock(LoweringEntry(body)).lastExpr
        @Assert(ArenaExprKind(body.ReadExpr(term).kind), ExprKind.TRY_APPLY)
        let exc = body.ReadValue(body.Operand(term, body.FirstSuccessor(term) + 1)).meta
        @Expect(body.ReadBlock(exc).predLen, 1u32)
        ChirArenaVerifier.Verify(body)
    }

    @TestCase
    public func constEvalCrossPackagePlaceholderGlobalExcludesConsumer(): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        let dependencies = ArrayList<BCHIR>()
        let p = LoweringFixture(packageName: "producer")
        let int = p.c.GetInt64Ty()
        let ref = p.c.GetRefTy(int)
        let b = p.b.Global(p.c.GetRefTy(ref), "B", packageName: p.pkg.name)
        let (initB, entryB) = p.Define("initB")
        initB.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        initB.EnableAttr(Attribute.CONST)
        p.InitGlobal(b, initB)
        let external = p.b.Declare(p.c.GetFuncTy([], ref), "unresolvedProducer")
        let create = entryB.Apply(ref, external)
        entryB.Store(create, b)
        p.Exit(entryB)
        let literal = p.b.Global(ref, "literal", packageName: p.pkg.name)
        var literalRow = p.c.ReadGlobal(literal)
        literalRow.attrBits = ArenaAttr(Attribute.CONST)
        literalRow.initializerKind = 1
        literalRow.initializer = p.c.InternIntConstant(int, 67)
        p.c.SetGlobal(literal, literalRow)
        pass.RunOnPackage(p.Finish(), dependencies)
        @Expect(dependencies[0].GetGlobalVars().any({ entry => entry.name == "B" &&
            entry.definition.Get(0) == OpCodeIndex(OpCode.NULLPTR) &&
            entry.definition.GetMangledNameAnnotation(0) == "initB" }))

        let q = LoweringFixture(packageName: "consumer")
        let qInt = q.c.GetInt64Ty()
        let qRef = q.c.GetRefTy(qInt)
        let (initA, entryA) = q.Define("initA")
        initA.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        initA.EnableAttr(Attribute.CONST)
        let a = q.b.Global(q.c.GetRefTy(qRef), "A")
        q.InitGlobal(a, initA)
        let (initC, entryC, c) = ScalarConstInitializer(q, "c")
        for ((name, ty, entry, target) in [("B", qRef, entryA, a), ("literal", qInt, entryC, c)]) {
            let imported = q.b.Global(q.c.GetRefTy(ty), name, packageName: p.pkg.name)
            var importedRow = q.c.ReadGlobal(imported)
            importedRow.attrBits = ArenaAttr(Attribute.IMPORTED) | ArenaAttr(Attribute.CONST)
            q.c.SetGlobal(imported, importedRow)
            let load = entry.Load(ty, imported)
            entry.Store(load, target)
            q.Exit(entry)
        }
        let pkg = q.Finish()
        let originalA = LoweringBody(pkg, initA)
        pass.RunOnPackage(pkg, dependencies)
        @Expect(dependencies[1].initFuncsForConsts.toArray(), ["cInit"])
        @Expect(refEq(LoweringBody(pkg, initA), originalA))
        @Expect(pkg.typeArena.ReadGlobal(a).initializerKind, 2u8)
        @Expect(!pkg.HasBody(initC.id))
        let row = pkg.typeArena.ReadGlobal(c)
        @Assert(row.initializerKind, 1u8)
        @Expect(pkg.typeArena.ReadConstant(row.initializer).bits, 67u64)
    }

    @TestCase
    public func constEvalCrossPackageDepFuncPlaceholderExcludedAndEvaluatedScalarPropagates(): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        let dependencies = ArrayList<BCHIR>()
        let p = LoweringFixture(packageName: "producer")
        let int = p.c.GetInt64Ty()
        let def = p.b.Nominal(CustomDefKind.TYPE_CLASS, p.pkg.name, "_CrossPackageCell")
        let cell = p.c.GetClassTy(def, [])
        p.b.SetNominalType(def, cell)
        p.b.Field(def, "value", int)
        let ref = p.c.GetRefTy(cell)
        let b = p.b.Global(p.c.GetRefTy(ref), "B", packageName: p.pkg.name)
        let (initB, entryB) = p.Define("initB")
        initB.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        initB.EnableAttr(Attribute.CONST)
        p.InitGlobal(b, initB)
        let allocate = entryB.Allocate(ref, cell)
        let object = allocate
        entryB.emit.CreateStoreElementRef(p.Number(entryB, 67), object, [0], entryB.id)
        entryB.Store(object, b)
        p.Exit(entryB)

        let (_, entryS, s) = ScalarConstInitializer(p, "S")
        let sum = entryS.Binary(ExprKind.ADD, int, p.Number(entryS, 40), p.Number(entryS, 27))
        entryS.Store(sum, s)
        p.Exit(entryS)
        let (readB, bodyB) = p.Define("readB", result: Some(ref))
        let (readS, bodyS) = p.Define("readS", result: Some(int))
        let (readBAgain, bodyBAgain) = p.Define("readBAgain", result: Some(ref))
        let loadB = bodyB.Load(ref, b)
        let loadS = bodyS.Load(int, s)
        let callB = bodyBAgain.Apply(ref, readB)
        for ((fn, entry, ty, read) in [(readB, bodyB, ref, loadB),
            (readS, bodyS, int, loadS), (readBAgain, bodyBAgain, ref, callB)]) {
            fn.EnableAttr(Attribute.CONST)
            fn.EnableAttr(Attribute.PUBLIC)
            let slot = entry.Allocate(p.c.GetRefTy(ty), ty)
            let ret = slot
            entry.group.ReturnSlot(ret)
            let value = read
            entry.Store(value, ret)
            p.Exit(entry)
        }
        let producer = p.Finish()
        let originalB = LoweringBody(producer, initB)
        pass.RunOnPackage(producer, dependencies)
        @Expect(!refEq(LoweringBody(producer, initB), originalB))
        ExpectConstDependency(producer, initB.id)

        let q = LoweringFixture(packageName: "consumer")
        let qInt = q.c.GetInt64Ty()
        let qDef = q.b.Nominal(CustomDefKind.TYPE_CLASS, p.pkg.name, "_CrossPackageCell")
        q.DefAttr(qDef, Attribute.IMPORTED)
        let qCell = q.c.GetClassTy(qDef, [])
        q.b.SetNominalType(qDef, qCell)
        let qRef = q.c.GetRefTy(qCell)
        let (initA, entryA) = q.Define("initA")
        let (initIndirect, entryIndirect) = q.Define("initIndirect")
        let a = q.b.Global(q.c.GetRefTy(qRef), "A")
        let indirect = q.b.Global(q.c.GetRefTy(qRef), "Indirect")
        for ((fn, entry, target, name) in [(initA, entryA, a, "readB"),
            (initIndirect, entryIndirect, indirect, "readBAgain")]) {
            fn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
            fn.EnableAttr(Attribute.CONST)
            q.InitGlobal(target, fn)
            let reader = q.b.Declare(q.c.GetFuncTy([], qRef), name, packageName: p.pkg.name)
            reader.EnableAttr(Attribute.IMPORTED)
            reader.EnableAttr(Attribute.CONST)
            let call = entry.Apply(qRef, reader)
            entry.Store(call, target)
            q.Exit(entry)
        }
        let (initDirectS, entryDirectS, directS) = ScalarConstInitializer(q, "DirectS")
        let (initCallS, entryCallS, callS) = ScalarConstInitializer(q, "CallS")
        let importedS = q.b.Global(q.c.GetRefTy(qInt), "S", packageName: p.pkg.name)
        var importedRow = q.c.ReadGlobal(importedS)
        importedRow.attrBits = ArenaAttr(Attribute.IMPORTED) | ArenaAttr(Attribute.CONST)
        q.c.SetGlobal(importedS, importedRow)
        let importedReadS = q.b.Declare(q.c.GetFuncTy([], qInt), "readS", packageName: p.pkg.name)
        importedReadS.EnableAttr(Attribute.IMPORTED)
        importedReadS.EnableAttr(Attribute.CONST)
        let load = entryDirectS.Load(qInt, importedS)
        entryDirectS.Store(load, directS)
        q.Exit(entryDirectS)
        let call = entryCallS.Apply(qInt, importedReadS)
        entryCallS.Store(call, callS)
        q.Exit(entryCallS)
        let consumer = q.Finish()
        let originalA = LoweringBody(consumer, initA)
        let originalIndirect = LoweringBody(consumer, initIndirect)
        pass.RunOnPackage(consumer, dependencies)
        @Expect(refEq(LoweringBody(consumer, initA), originalA))
        @Expect(refEq(LoweringBody(consumer, initIndirect), originalIndirect))
        for (target in [a, indirect]) {
            @Expect(consumer.typeArena.ReadGlobal(target).initializerKind, 2u8)
        }
        for ((fn, target) in [(initDirectS, directS), (initCallS, callS)]) {
            @Expect(!consumer.HasBody(fn.id))
            let row = consumer.typeArena.ReadGlobal(target)
            @Assert(row.initializerKind, 1u8)
            @Expect(consumer.typeArena.ReadConstant(row.initializer).bits, 67u64)
        }
    }

    @TestCase
    public func constEvalCrossPackageDepFuncWithInvokeExcludedWhileSafeScalarFolds(): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        let className = "_CrossPackageDispatchCell"
        let dependency = BCHIR()
        dependency.packageName = "producer"
        let cellInfo = BCHIRSClassInfo()
        cellInfo.finalizerKnown = true
        cellInfo.vtable["get"] = "getImpl"
        dependency.AddSClass(className, cellInfo)
        let placeholder = BCHIRDefinition()
        BCHIRPushOpWithName(placeholder, OpCode.NULLPTR, "initB")
        dependency.AddGlobalVar("B", placeholder)
        let scalar = BCHIRDefinition()
        scalar.PushOp(OpCode.INT64)
        scalar.Push8Bytes(67)
        dependency.AddGlobalVar("S", scalar)
        for ((name, global) in [("getImpl", "B"), ("readS", "S")]) {
            let reader = BCHIRDefinition()
            reader.PushOp(OpCode.DROP)
            BCHIRPushOpWithName(reader, OpCode.GVAR, global)
            reader.PushCell(0)
            reader.PushOp(OpCode.DEREF)
            reader.PushOp(OpCode.RETURN)
            dependency.AddFunction(name, reader)
        }

        for (op in [OpCode.INVOKE, OpCode.INVOKE_EXC]) {
            let dispatch = BCHIRDefinition()
            dispatch.PushOp(OpCode.DROP)
            BCHIRPushOpWithName(dispatch, OpCode.ALLOCATE_CLASS, className)
            dispatch.PushCell(0)
            dispatch.PushCell(0)
            BCHIRPushOpWithName(dispatch, op, "get")
            dispatch.PushCell(1)
            dispatch.PushCell(0)
            if (op == OpCode.INVOKE_EXC) { dispatch.PushCell(dispatch.NextIndex() + 2) }
            dispatch.PushOp(OpCode.RETURN)
            if (op == OpCode.INVOKE_EXC) { dispatch.PushOp(OpCode.ABORT) }
            dependency.AddFunction("dispatch", dispatch)

            let q = LoweringFixture(packageName: "consumer")
            let def = q.b.Nominal(CustomDefKind.TYPE_CLASS, dependency.packageName, className)
            q.DefAttr(def, Attribute.IMPORTED)
            let cell = q.c.GetClassTy(def, [])
            q.b.SetNominalType(def, cell)
            let ref = q.c.GetRefTy(cell)
            let (initA, entryA) = q.Define("initA")
            initA.SetFuncKind(FuncKind.GLOBALVAR_INIT)
            initA.EnableAttr(Attribute.CONST)
            let a = q.b.Global(q.c.GetRefTy(ref), "A")
            q.InitGlobal(a, initA)
            let (initS, entryS, s) = ScalarConstInitializer(q, "resultS")
            for ((name, ty, entry, target) in [("dispatch", ref, entryA, a),
                ("readS", q.c.GetInt64Ty(), entryS, s)]) {
                let reader = q.b.Declare(q.c.GetFuncTy([], ty), name,
                    packageName: dependency.packageName)
                reader.EnableAttr(Attribute.IMPORTED)
                reader.EnableAttr(Attribute.CONST)
                let call = entry.Apply(ty, reader)
                entry.Store(call, target)
                q.Exit(entry)
            }
            let consumer = q.Finish()
            let originalA = LoweringBody(consumer, initA)
            let dependencies = ArrayList<BCHIR>([dependency])
            pass.RunOnPackage(consumer, dependencies)
            @Expect(dependencies[1].initFuncsForConsts.toArray(), ["resultSInit"])
            @Expect(refEq(LoweringBody(consumer, initA), originalA))
            @Expect(consumer.typeArena.ReadGlobal(a).initializerKind, 2u8)
            @Expect(!consumer.HasBody(initS.id))
            let row = consumer.typeArena.ReadGlobal(s)
            @Assert(row.initializerKind, 1u8)
            @Expect(consumer.typeArena.ReadConstant(row.initializer).bits, 67u64)
        }
    }

    @TestCase
    public func constEvalFunctionArgGlobalReadRespectsProducerScheduleOrder(): Unit {
        let dependency = BCHIR()
        dependency.packageName = "dependency"
        let bytecode = BCHIRDefinition()
        bytecode.SetNumArgs(1)
        bytecode.SetNumLVars(1)
        bytecode.PushOp(OpCode.LVAR_SET)
        bytecode.PushCell(0)
        bytecode.PushOp(OpCode.DROP)
        bytecode.PushOp(OpCode.LVAR)
        bytecode.PushCell(0)
        bytecode.PushOp(OpCode.APPLY)
        bytecode.PushCell(1)
        bytecode.PushOp(OpCode.RETURN)
        dependency.AddFunction("callNow", bytecode)
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        for (producerFirst in [false, true]) {
            let (f, initA, initB) = ConstEvalDependencyFixture(call: "callback")
            let pkg = f.Finish()
            let originalA = LoweringBody(pkg, initA)
            let idA = originalA.FunctionId()
            let idB = initB.id
            let dependencies = ArrayList<BCHIR>([dependency])
            pass.RunOnPackage(pkg, dependencies, initFuncs: Some(if (producerFirst) { [idB, idA] } else { [idA, idB] }))
            ExpectConstDependency(pkg, idB)
            if (producerFirst) {
                @Expect(dependencies[1].initFuncsForConsts.toArray(), ["initB", "initA"])
                ExpectConstDependency(pkg, idA)
            } else {
                @Expect(dependencies[1].initFuncsForConsts.toArray(), ["initB"])
                @Expect(refEq(LoweringBody(pkg, initA), originalA))
            }
        }
    }

    @TestCase
    public func constEvalNonConstLocalHelperExcludedWithoutAbortingIndependentInit(): Unit {
        let f = LoweringFixture()
        let (helper, helperEntry) = f.Define("ordinaryHelper")
        f.Exit(helperEntry)
        let (special, specialEntry) = f.Define("_CNat6String7toArrayHv")
        f.Exit(specialEntry)
        let (initA, entryA, a) = ScalarConstInitializer(f, "a")
        let (_, entryC, c) = ScalarConstInitializer(f, "c")
        for ((callee, entry, output) in [(helper, entryA, a), (special, entryC, c)]) {
            entry.Apply(f.c.GetUnitTy(), callee)
            entry.Store(f.Number(entry, 23), output)
            f.Exit(entry)
        }
        let pkg = f.Finish()
        let originalA = LoweringBody(pkg, initA)
        let dependencies = ArrayList<BCHIR>()
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        ArenaConstEval(diag).RunOnPackage(pkg, dependencies)
        @Expect(dependencies[0].initFuncsForConsts.toArray(), ["cInit"])
        @Expect(refEq(LoweringBody(pkg, initA), originalA))
        let row = pkg.typeArena.ReadGlobal(c)
        @Assert(row.initializerKind, 1u8)
        @Expect(pkg.typeArena.ReadConstant(row.initializer).bits, 23u64)
    }

    @TestCase
    public func constEvalDoesNotPublishPartialResultsAfterAnInitializerAborts(): Unit {
        let f = LoweringFixture()
        let (external, externalEntry) = f.Define("unsupportedConstCall", cfunc: true)
        external.EnableAttr(Attribute.CONST)
        f.Exit(externalEntry)
        for ((name, aborts) in [("completeInit", false), ("abortInit", true)]) {
            let (fn, entry) = f.Define(name)
            fn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
            fn.EnableAttr(Attribute.CONST)
            let global = f.b.Global(f.c.GetRefTy(f.c.GetInt64Ty()), name + "Storage")
            f.InitGlobal(global, fn)
            entry.Store(f.Number(entry, 67), global)
            if (aborts) { entry.Apply(f.c.GetUnitTy(), external) }
            f.Exit(entry)
        }
        let wire = LoweringRoundTrip(f.Finish().ToWirePackage())
        let pkg = ChirArenaPackage.BuildFromWirePackage(wire)
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        ArenaConstEval(diag).RunOnPackage(pkg, ArrayList<BCHIR>())
        for (id in pkg.globals) {
            let row = pkg.typeArena.ReadGlobal(id)
            @Expect(row.initializerKind, 2u8)
            let fn = pkg.typeArena.ReadFunction(row.initializer)
            let body = LoweringFunctionNamed(wire, ArenaSymbolName(pkg.typeArena, fn.name))
            @Expect(refEq(pkg.GetBody(row.initializer).getOrThrow(), body))
        }
    }

    @TestCase
    public func constEvalPreservesOverflowStrategyOnTryDiv(): Unit {
        let cases: Array<(String, OverflowStrategy, Int64, Int64, Option<Int64>)> = [
            ("wrapMinDivNeg1", OverflowStrategy.WRAPPING, Int64.Min, -1, Some(Int64.Min)),
            ("satMinDivNeg1", OverflowStrategy.SATURATING, Int64.Min, -1, Some(Int64.Max)),
            ("throwMinDivNeg1", OverflowStrategy.THROWING, Int64.Min, -1, None),
            ("wrapDivZero", OverflowStrategy.WRAPPING, 1, 0, None)
        ]
        for ((name, strategy, lhsVal, rhsVal, expected) in cases) {
            let f = LoweringFixture(packageName: "trydiv_" + name)
            let (fn, entry) = f.Define(name + "Init")
            fn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
            fn.EnableAttr(Attribute.CONST)
            let global = f.b.Global(f.c.GetRefTy(f.c.GetInt64Ty()), name + "Storage")
            f.InitGlobal(global, fn)
            let group = entry.group
            let success = group.Block()
            let errorBlock = group.Block()
            let div = entry.emit.CreateTryBinaryExpression(f.c.GetInt64Ty(), ExprKind.DIV, f.Number(entry, lhsVal),
                f.Number(entry, rhsVal), success.id, errorBlock.id, entry.id, overflowStrategy: strategy)
            success.Store(div, global)
            f.Exit(success)
            let exc = errorBlock.emit.CreateGetException(f.c.GetRefTy(f.c.GetInt64Ty()), errorBlock.id)
            errorBlock.emit.CreateRaiseException(exc, errorBlock.id)
            let (packageInit, pkgEntry) = f.Define("packageInit")
            f.c.SetPackageInitFuncIds(packageInit.id, packageInit.id)
            pkgEntry.Apply(f.c.GetUnitTy(), fn)
            f.Exit(pkgEntry)

            let arena = f.Finish()
            let globalId = global
            let diag = BasicDiagnosticEngine()
            diag.SetSourceManager(BasicSourceManager())
            ArenaConstEval(diag).RunOnPackage(arena, ArrayList<BCHIR>())
            let row = arena.typeArena.ReadGlobal(globalId)
            match (expected) {
                case Some(want) =>
                    @Expect(diag.GetErrorCount(), 0)
                    @Assert(row.initializerKind, 1u8)
                    @Expect(arena.typeArena.ReadConstant(row.initializer).bits, BCHIRUInt64FromCell(want))
                case None =>
                    @Expect(diag.GetErrorCount() > 0, true)
                    @Expect(row.initializerKind, 2u8)
            }
        }
    }
}
