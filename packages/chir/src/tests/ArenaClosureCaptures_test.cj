package cjcj::chir.tests

import cjcj::chir.*
import cjcj::chir.bchir.{BCHIR, BCHIRInterpreter, BCHIRLinker, CHIR2BCHIR}
import cjcj::chir.opt.ArenaClosureConversion
import cjcj::chir.ser.{ChirArenaDeserializer, ChirArenaSerializer}
import cjcj::ast.ASTMode
import cjcj::ast.PrimitiveTy as AstPrimitiveTy
import cjcj::ast.TypeKind as AstTypeKind
import cjcj::option.{GlobalOptions, OptimizationLevel}
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.SourceManager as BasicSourceManager
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::utils.{OverflowStrategy, OverflowStrategyIndex}

// A function owning `var v: T` that an escaping lambda reads and the function later reassigns, so
// ClosureConversion must box `v`. `capturedModal` is the modal of T (official !2370 inputs).
private class ModalCaptureFixture {
    let arena: ChirArenaPackage
    let fn: FuncId

    init(copyable: Bool, capturedModal: ModalInfo) {
        let f = ArenaCCFixture()
        arena = f.pkg
        let base = if (copyable) { f.intType } else { f.Ref(f.Class("Holder")) }
        let valueTy = f.types.WithModal(base, UInt8(capturedModal.HashIndex()))
        let (body, entry, params) = f.Define("capture", f.Signature([valueTy, valueTy], f.unit))
        fn = body.FunctionId()
        f.types.SetPackageInitFuncIds(fn, fn)
        let captured = f.Allocate(body, entry, valueTy)
        f.Result(body, entry, ExprKind.STORE, [params[0], captured], f.unit)
        f.StoreEscapingClosure(body, entry, captured, valueTy, "_CN13modal_capture7captureEL_E")
        f.Result(body, entry, ExprKind.STORE, [params[1], captured], f.unit)
        body.AppendExpr(entry, ExprKind.EXIT, [])
        ArenaClosureConversion.RunOnPackage(arena)
    }
}

@Test
class ArenaModalClosureBoxTest {
    private func BoxMode(f: ModalCaptureFixture): UInt8 {
        let arena = f.arena
        let body = arena.GetBody(f.fn).getOrThrow()
        let boxes = ArrayList<ChirTypeId>()
        for (id in 0..body.ExprCount() where !body.IsDeleted(id) && ArenaKind(body, id) == ExprKind.ALLOCATE) {
            let ty = UInt32(body.WordAt(body.Payload(id), 0))
            let row = arena.typeArena.ReadType(ty)
            if (row.defId == ARENA_INVALID_ID) { continue }
            let def = arena.typeArena.ReadDefinition(row.defId)
            if (!ArenaSymbolName(arena.typeArena, def.sourceName).startsWith("$Captured_")) { continue }
            let result = body.ReadExpr(id).result
            @Expect(arena.typeArena.TypeArgument(body.ReadValue(result).typeId, 0), ty)
            @Expect(arena.typeArena.ReadType(def.typeId).modal, 0u8)
            boxes.add(ty)
        }
        @Assert(boxes.size, 1)
        body.Freeze(verify: true)
        return arena.typeArena.ReadType(boxes[0]).modal
    }
    @TestCase
    func captureBoxFollowsLocalityOfNonCopyableValue(): Unit {
        for (mode in [CHIRMode.NONE, CHIRMode.MUST, CHIRMode.MAYBE]) {
            @Expect(BoxMode(ModalCaptureFixture(false, ModalInfo(mode))), UInt8(ModalInfo(mode).HashIndex()))
        }
    }

    @TestCase
    func copyableModalCaptureOpensNoRegion(): Unit {
        @Expect(BoxMode(ModalCaptureFixture(true, ModalInfo(CHIRMode.MAYBE))), 0u8)
    }

    @TestCase
    func withModalInternsAndRestoresIdentity(): Unit {
        let f = ArenaCCFixture()
        let types = f.types
        let clsTy = f.Class("Holder")
        let must = types.WithModal(clsTy, 2)
        @Expect(must, types.WithModal(clsTy, 2))
        @Expect(must != clsTy)
        @Expect(types.WithModal(must, 0), clsTy)
        @Expect(types.ReadType(clsTy).modal, 0u8)
        @Expect(types.ReadType(must).modal, 2u8)
        let refMust = types.WithModal(types.GetRefTy(clsTy), 2)
        @Expect(refMust, types.GetRefTy(must))
        @Expect(types.TypeArgument(refMust, 0), must)
        let maybeInt = types.WithModal(f.intType, 1)
        @Expect(ArenaTypeName(types, maybeInt), "Int64 @local?")
        @Expect(types.ReadType(maybeInt).modal, 1u8)
        @Expect(types.WithModal(maybeInt, 0), f.intType)
    }

    @TestCase
    func translateResolvedModeFromAstType(): Unit {
        let types = ChirTypeArena()
        let chirType = ArenaCHIRType(types)
        let astInt = AstPrimitiveTy(AstTypeKind.TYPE_INT64)
        @Expect(chirType.TranslateType(astInt, ASTMode.NOT), types.GetInt64Ty())
        @Expect(types.ReadType(chirType.TranslateType(astInt, ASTMode.FULL)).modal, 2u8)
        @Expect(types.ReadType(chirType.TranslateType(astInt, ASTMode.HALF)).modal, 1u8)
        @Expect(chirType.TranslateType(astInt), types.GetInt64Ty())
    }
}

private class CapturedReturnFixture {
    let arena: ChirArenaPackage
    let body: ChirFuncArena
    let exceptionalId: BlockId
    let capturedId: ValId

    init(captureReturn: Bool, debug: Bool) {
        let f = ArenaCCFixture()
        arena = f.pkg
        let types = f.types
        let clsTy = f.Class("Receiver")
        let refTy = f.Ref(clsTy)
        let boolTy = types.GetBoolTy()
        let sig = f.Signature([refTy, refTy, boolTy, boolTy], refTy)
        let (ctor, entry, params) = f.Define("Receiver.init", sig)
        body = ctor
        let id = ctor.FunctionId()
        var fn = types.ReadFunction(id)
        fn.kind = UInt8(FuncKindIndex(FuncKind.CLASS_CONSTRUCTOR))
        fn.sourceName = types.InternString("init")
        fn.owner = types.ReadType(clsTy).defId
        types.SetFunction(id, fn)
        types.AddDefMethod(fn.owner, id)
        types.SetPackageInitFuncIds(id, id)

        let slot = f.Allocate(body, entry, refTy)
        body.SetGroupParameters(body.RootGroup(), params, returnValue: slot)
        f.Result(body, entry, ExprKind.STORE, [params[0], slot], f.unit)
        capturedId = if (captureReturn) { slot } else { f.Allocate(body, entry, refTy) }
        if (!captureReturn) { f.Result(body, entry, ExprKind.STORE, [params[0], capturedId], f.unit) }
        f.StoreEscapingClosure(body, entry, capturedId, refTy, "_CN17captured_receiver15captureReceiverEL_E")

        let choose = body.CreateBlock(body.RootGroup())
        let first = body.CreateBlock(body.RootGroup())
        let second = body.CreateBlock(body.RootGroup())
        exceptionalId = body.CreateBlock(body.RootGroup())
        body.AppendExpr(entry, ExprKind.BRANCH, [params[2], body.ReadBlock(first).value,
            body.ReadBlock(choose).value], payload: [0u64])
        body.AppendExpr(choose, ExprKind.BRANCH, [params[3], body.ReadBlock(second).value,
            body.ReadBlock(exceptionalId).value], payload: [0u64])
        for (block in [first, second]) {
            f.Result(body, block, ExprKind.STORE, [params[1], capturedId], f.unit)
            body.AppendExpr(block, ExprKind.EXIT, [])
        }
        body.AppendExpr(exceptionalId, ExprKind.RAISE_EXCEPTION, [params[0]])
        let opts = GlobalOptions()
        opts.enableCompileDebug = debug
        ArenaClosureConversion.RunOnPackage(arena, opts: opts)
    }
}

@Test
class ArenaCapturedConstructorReturnTest {
    private func CheckReturn(body: ChirFuncArena): Unit {
        let group = body.ReadGroup(body.RootGroup())
        let slot = group.returnValue
        @Expect(ArenaKind(body, body.ReadValue(slot).defExpr), ExprKind.ALLOCATE)
        let updated = body.IdAt(ArenaSpan(start: group.paramStart, len: group.paramLen), 1)
        var exits = 0i64
        var writes = 0i64
        for (block in 0..body.BlockCount()) {
            let term = body.ReadBlock(block).lastExpr
            if (term == ARENA_INVALID_ID || ArenaKind(body, term) != ExprKind.EXIT) { continue }
            exits++
            let copy = body.ReadLink(term).prev
            @Assert(ArenaKind(body, copy), ExprKind.STORE)
            @Expect(body.Operand(copy, 1), slot)
            let load = body.ReadValue(body.Operand(copy, 0)).defExpr
            @Assert(ArenaKind(body, load), ExprKind.LOAD)
            let field = body.ReadValue(body.Operand(load, 0)).defExpr
            @Assert(ArenaKind(body, field), ExprKind.GET_ELEMENT_REF)
            var expr = body.ReadBlock(block).firstExpr
            while (expr != term) {
                if (ArenaKind(body, expr) == ExprKind.STORE_ELEMENT_REF && body.Operand(expr, 0) == updated) {
                    @Expect(body.Operand(expr, 1), body.Operand(field, 0))
                    writes++
                }
                expr = body.ReadLink(expr).next
            }
        }
        @Expect(exits, 2)
        @Expect(writes, 2)
        body.Freeze(verify: true)
    }

    @TestCase
    func escapedReceiverPreservesBothNormalExitsAndException(): Unit {
        let fixture = CapturedReturnFixture(true, false)
        CheckReturn(fixture.body)
        let handler = fixture.body.ReadBlock(fixture.exceptionalId)
        @Expect(handler.exprCount, 1u32)
        @Expect(ArenaKind(fixture.body, handler.lastExpr), ExprKind.RAISE_EXCEPTION)
    }

    @TestCase
    func debugBoxAndSerializationPreserveReturnedReceiver(): Unit {
        let fixture = CapturedReturnFixture(true, true)
        CheckReturn(fixture.body)
        try (bytes = ChirArenaSerializer.Serialize(fixture.arena.ToWirePackage())) {
            let wire = ChirArenaDeserializer.Deserialize(bytes.GetBufferPointer(), bytes.size)
            let pkg = ChirArenaPackage.BuildFromWirePackage(wire)
            CheckReturn(pkg.GetBody(wire.initFunc).getOrThrow())
        }
    }

    @TestCase
    func ordinaryMutableCaptureStillEliminatesItsOldAllocation(): Unit {
        let fixture = CapturedReturnFixture(false, false)
        let body = fixture.body
        @Expect(body.ReadValue(fixture.capturedId).defExpr, ARENA_INVALID_ID)
        let group = body.ReadGroup(body.RootGroup())
        let slot = group.returnValue
        let initial = body.IdAt(ArenaSpan(start: group.paramStart, len: group.paramLen), 0)
        @Expect(ArenaKind(body, body.ReadValue(slot).defExpr), ExprKind.ALLOCATE)
        @Expect(body.ReadValue(slot).userLen, 1u32)
        @Expect(body.Operand(body.User(slot, 0), 0), initial)
        @Expect(body.ReadBlock(fixture.exceptionalId).exprCount, 1u32)
        body.Freeze(verify: true)
    }
}

@Test
class ArenaClosureZeroCaptureEnvSingletonTest {
    // Package initializer shaped like the translated one: `$has_applied_pkg_init_func = ...`
    // followed by the remaining initialization steps.
    private func PackageInit(f: ArenaCCFixture): (ChirFuncArena, FuncId) {
        let (body, entry, _) = f.Define("_CGP4test", f.Signature([], f.unit))
        var row = GlobalSlot()
        row.name = f.types.strings.Intern("@" + GV_PKG_INIT_ONCE_FLAG)
        row.sourceName = f.types.strings.Intern(GV_PKG_INIT_ONCE_FLAG)
        row.packageName = f.name
        row.typeId = f.Ref(f.intType)
        let flag = f.types.AddGlobal(row)
        f.pkg.globals.add(flag)
        let storage = body.CreateValue(ARENA_GLOBAL, row.typeId, meta: flag)
        f.Result(body, entry, ExprKind.STORE, [f.Int(body, entry, 1), storage], f.unit)
        let slot = f.Allocate(body, entry, f.unit)
        body.SetGroupParameters(body.RootGroup(), [], returnValue: slot)
        body.AppendExpr(entry, ExprKind.EXIT, [])
        f.types.SetPackageInitFuncIds(body.FunctionId(), ARENA_INVALID_ID)
        return (body, body.FunctionId())
    }

    private func IsClosureEnv(f: ArenaCCFixture, ty: ChirTypeId): Bool {
        let row = f.types.ReadType(ty)
        if (row.kind != UInt8(TypeKindIndex(TypeKind.TYPE_CLASS))) { return false }
        let name = f.types.ReadString(f.types.ReadDefinition(row.defId).name)
        return name.startsWith("$Cl") || name.startsWith("$Cf")
    }

    private func EnvAllocations(f: ArenaCCFixture, body: ChirFuncArena): Int64 {
        var count = 0
        for (expr in f.Instructions(body, ExprKind.ALLOCATE)) {
            if (IsClosureEnv(f, UInt32(body.WordAt(body.Payload(expr), 0)))) { count++ }
        }
        return count
    }

    private func SingletonLoads(f: ArenaCCFixture, body: ChirFuncArena): ArrayList<GlobalId> {
        let found = ArrayList<GlobalId>()
        for (expr in f.Instructions(body, ExprKind.LOAD)) {
            let source = body.Operand(expr, 0)
            if (ArenaValueTag(source) != ARENA_GLOBAL) { continue }
            let global = body.ReadValue(source).meta
            if (f.types.ReadString(f.types.ReadGlobal(global).sourceName).contains("$singleton$P")) { found.add(global) }
        }
        return found
    }

    @TestCase
    func zeroCaptureClosureAndFunctionValueShareOneInitializedEnvironment(): Unit {
        let f = ArenaCCFixture()
        let (packageInit, _) = PackageInit(f)
        let sig = f.Signature([f.intType], f.intType)
        let (target, targetEntry, targetParams) = f.Define("_C6target", sig)
        f.Return(target, target.RootGroup(), targetEntry, targetParams[0])
        let (body, entry, _) = f.Define("_C4host", sig)
        let (lambda, group, child, args) = f.Lambda(body, entry, "_CLzero", sig)
        f.Return(body, group, child, args[0])
        f.Result(body, entry, ExprKind.STORE, [lambda, f.Global(body, "lambdaSink", sig)], f.unit)
        let fnValue = f.Reference(body, target.FunctionId())
        f.Result(body, entry, ExprKind.STORE, [fnValue, f.Global(body, "functionSink", sig)], f.unit)
        f.Return(body, body.RootGroup(), entry, f.Int(body, entry, 0))
        f.Run()

        // No per-execution environment allocation remains in the host.
        @Expect(EnvAllocations(f, body), 0)
        let loads = SingletonLoads(f, body)
        @Assert(loads.size, 2)
        @Expect(loads[0] != loads[1])
        // Each singleton is created exactly once by an initializer called from package init
        // before the rest of package initialization.
        let calls = f.Instructions(packageInit, ExprKind.APPLY)
        @Assert(calls.size, 1)
        let initFn = packageInit.ReadValue(packageInit.Operand(calls[0], 0)).meta
        let flagStore = f.Instructions(packageInit, ExprKind.STORE)[0]
        @Expect(packageInit.ReadLink(flagStore).next, calls[0])
        for (global in loads) {
            let row = f.types.ReadGlobal(global)
            @Expect(row.initializerKind, 2u8)
            @Expect(row.initializer, initFn)
            @Expect(row.linkage, UInt8(LinkageToInt(Linkage.INTERNAL)))
        }
        let initBody = f.pkg.GetBody(initFn).getOrThrow()
        @Expect(EnvAllocations(f, initBody), 2)
        @Expect(SingletonLoads(f, initBody).size, 0)
        var stored = 0
        for (store in f.Instructions(initBody, ExprKind.STORE)) {
            let dest = initBody.Operand(store, 1)
            if (ArenaValueTag(dest) == ARENA_GLOBAL && loads.contains(initBody.ReadValue(dest).meta)) { stored++ }
        }
        @Expect(stored, 2)
    }

    @TestCase
    func capturingOrGenericClosuresKeepPerUseAllocation(): Unit {
        let f = ArenaCCFixture()
        let (packageInit, _) = PackageInit(f)
        let sig = f.Signature([f.intType], f.intType)
        let (body, entry, p) = f.Define("_C4host", sig)
        // Captures the host parameter through a local slot.
        let cell = f.Allocate(body, entry, f.intType)
        f.Result(body, entry, ExprKind.STORE, [p[0], cell], f.unit)
        f.StoreEscapingClosure(body, entry, cell, f.intType, "_CLcapture")
        // Generic lambda escaping through an instantiation.
        var row = TypeSlot()
        row.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
        row.binderId = f.types.ReserveBinder()
        row.nameId = f.types.strings.Intern("_CLgeneric_T")
        row.auxBits = UInt64(f.types.strings.Intern("T"))
        let generic = f.types.InternType(row, [])
        let (lambda, group, child, params) = f.Lambda(body, entry, "_CLgeneric", f.Signature([generic], generic),
            generics: [generic])
        f.Return(body, group, child, params[0])
        let inst = f.Result(body, entry, ExprKind.GET_INSTANTIATE_VALUE, [lambda], sig,
            payload: [body.StoreIds([f.intType]).Pack()])
        f.Result(body, entry, ExprKind.STORE, [inst, f.Global(body, "genericSink", sig)], f.unit)
        f.Return(body, body.RootGroup(), entry, p[0])
        f.Run()

        @Expect(EnvAllocations(f, body), 2)
        @Expect(SingletonLoads(f, body).size, 0)
        @Expect(f.Instructions(packageInit, ExprKind.APPLY).size, 0)
    }
}

@Test
class ArenaClosureDirectCaptureLiftTest {
    private func O2Opts(debug!: Bool = false): GlobalOptions {
        let opts = GlobalOptions()
        let _ = opts.SetOptimizationLevel(OptimizationLevel.O2)
        opts.enableCompileDebug = debug
        return opts
    }

    private func ClosureEnvCount(f: ArenaCCFixture): Int64 {
        var count = 0
        for (id in f.pkg.definitions) {
            let name = f.types.ReadString(f.types.ReadDefinition(id).name)
            if (name.startsWith("$Cl")) { count++ }
        }
        return count
    }

    private func RunHostInt(f: ArenaCCFixture, hostName: String): Int64 {
        let code = BCHIR()
        CHIR2BCHIR.CompilePackage(f.pkg.ToWirePackage(), code, BasicSourceManager())
        let linked = BCHIRLinker().Run(ArrayList<BCHIR>([code]))
        let cells = linked.GetLinkedByteCode()
        var frame = 0
        while (frame < cells.Size() &&
            (cells.Get(frame) != OpCodeIndex(OpCode.FRAME) || cells.GetMangledNameAnnotation(frame) != hostName)) {
            frame++
        }
        @Assert(frame < cells.Size())
        match (BCHIRInterpreter(linked, BasicDiagnosticEngine()).Run(baseIndex: frame)) {
            case ISuccess(value) => return value.GetInt()
            case _ => throw IllegalStateException("BCHIR host execution did not return")
        }
    }

    @TestCase
    func directCallImmutableCapturesLiftToParamsWithoutEnvClass(): Unit {
        let f = ArenaCCFixture()
        let wrap = [UInt64(OverflowStrategyIndex(OverflowStrategy.WRAPPING))]
        let sig = f.Signature([f.intType], f.intType)
        let (body, entry, _) = f.Define("_C4host", f.Signature([], f.intType))
        let a = f.Int(body, entry, 10)
        let b = f.Int(body, entry, 20)
        // Named local func so InlineLambdas skips it and LiftLambda handles it.
        let (lambda, group, child, lParams) = f.Lambda(body, entry, "_CLadd", sig, localFunc: true)
        let ab = f.Result(body, child, ExprKind.ADD, [a, b], f.intType, payload: wrap)
        let sum = f.Result(body, child, ExprKind.ADD, [ab, lParams[0]], f.intType, payload: wrap)
        f.Return(body, group, child, sum)

        let c1 = f.Result(body, entry, ExprKind.APPLY, [lambda, f.Int(body, entry, 3)], f.intType, payload: ccCall)
        let root = body.RootGroup()
        let okBlock = body.CreateBlock(root)
        let errBlock = body.CreateBlock(root)
        let c2 = f.Result(body, entry, ExprKind.TRY_APPLY,
            [lambda, f.Int(body, entry, 7), body.ReadBlock(okBlock).value, body.ReadBlock(errBlock).value],
            f.intType, payload: ccCall)
        let total = f.Result(body, okBlock, ExprKind.ADD, [c1, c2], f.intType, payload: wrap)
        f.Return(body, root, okBlock, total)
        body.AppendExpr(errBlock, ExprKind.EXIT, [])

        f.Run(opts: O2Opts())
        @Expect(ClosureEnvCount(f), 0)
        @Expect(f.pkg.definitions.size, 0)
        let lifted = f.FindFunction("_CLadd")
        // Signature: (a: Int64, b: Int64, d: Int64) -> Int64 (3 params + 1 ret = 4 type args)
        @Expect(f.types.ReadType(f.types.ReadFunction(lifted).signature).argLen, 4u32)
        // Host only allocates its return slot (no env allocation at either call site).
        @Expect(f.Instructions(body, ExprKind.ALLOCATE).size, 1)
        let apply = f.Instructions(body, ExprKind.APPLY)[0]
        @Expect(body.ReadValue(body.Operand(apply, 0)).meta, lifted)
        @Expect(body.FirstSuccessor(apply), 4u32)
        let tryApply = f.Instructions(body, ExprKind.TRY_APPLY)[0]
        @Expect(body.ReadValue(body.Operand(tryApply, 0)).meta, lifted)
        @Expect(body.FirstSuccessor(tryApply), 4u32)
        // Runtime semantics: (10+20+3) + (10+20+7) = 33 + 37 = 70
        @Expect(RunHostInt(f, "_C4host"), 70)
    }

    @TestCase
    func directCallMutableVarCaptureSharesSingleBoxWithoutEnvClass(): Unit {
        let f = ArenaCCFixture()
        let wrap = [UInt64(OverflowStrategyIndex(OverflowStrategy.WRAPPING))]
        let sig = f.Signature([f.intType], f.intType)
        let (body, entry, _) = f.Define("_C4host", f.Signature([], f.intType))
        let k = f.Int(body, entry, 5)
        let cell = f.Allocate(body, entry, f.intType)
        body.AppendExpr(entry, ExprKind.STORE, [f.Int(body, entry, 10), cell])
        let (lambda, group, child, lParams) = f.Lambda(body, entry, "_CLmut", sig, localFunc: true)
        let cur = f.Result(body, child, ExprKind.LOAD, [cell], f.intType)
        let step = f.Result(body, child, ExprKind.ADD, [lParams[0], k], f.intType, payload: wrap)
        let next = f.Result(body, child, ExprKind.ADD, [cur, step], f.intType, payload: wrap)
        body.AppendExpr(child, ExprKind.STORE, [next, cell])
        f.Return(body, group, child, next)

        // add(1): cell = 10 + 1 + 5 = 16
        let _ = f.Result(body, entry, ExprKind.APPLY, [lambda, f.Int(body, entry, 1)], f.intType, payload: ccCall)
        // Outer mutation between calls: cell = 16 + 100 = 116
        let mid = f.Result(body, entry, ExprKind.LOAD, [cell], f.intType)
        let bumped = f.Result(body, entry, ExprKind.ADD, [mid, f.Int(body, entry, 100)], f.intType, payload: wrap)
        body.AppendExpr(entry, ExprKind.STORE, [bumped, cell])
        // add(2): cell = 116 + 2 + 5 = 123
        let _ = f.Result(body, entry, ExprKind.APPLY, [lambda, f.Int(body, entry, 2)], f.intType, payload: ccCall)
        let finalVal = f.Result(body, entry, ExprKind.LOAD, [cell], f.intType)
        f.Return(body, body.RootGroup(), entry, finalVal)

        f.Run(opts: O2Opts())
        // No $Cl env class is generated; only the single $Captured_Int64 box exists.
        @Expect(ClosureEnvCount(f), 0)
        @Assert(f.FindDefinition("$Captured_Int64") != ARENA_INVALID_ID)
        // Host allocates only the $Captured_Int64 box once + its return slot (2 total).
        @Expect(f.Instructions(body, ExprKind.ALLOCATE).size, 2)
        @Expect(RunHostInt(f, "_C4host"), 123)
    }

    private func CheckModalVarEnvironments(count: Int64): Unit {
        let f = ArenaCCFixture()
        let localInt = f.types.WithModal(f.intType, UInt8(ModalInfo(CHIRMode.MAYBE).HashIndex()))
        let (body, entry, params) = f.Define("_C4host", f.Signature([localInt], f.intType))
        let cell = f.Allocate(body, entry, localInt)
        body.AppendExpr(entry, ExprKind.STORE, [params[0], cell])
        // Only the captured var has a mode. Each lambda is () -> Int64.
        let results = Array<ValId>(count, { i =>
            let (lambda, group, child, _) = f.Lambda(body, entry, "_CLmodalVar" + i.toString(),
                f.Signature([], f.intType), localFunc: true)
            let cur = f.Result(body, child, ExprKind.LOAD, [cell], localInt)
            let sum = f.Result(body, child, ExprKind.ADD, [cur, f.Int(body, child, 1)], f.intType,
                payload: [UInt64(OverflowStrategyIndex(OverflowStrategy.WRAPPING))])
            f.Return(body, group, child, sum)
            f.Result(body, entry, ExprKind.APPLY, [lambda], f.intType, payload: ccCall)
        })
        f.Return(body, body.RootGroup(), entry, results[count - 1])

        f.Run(opts: O2Opts())
        @Assert(f.FindDefinition("$Captured_Int64 @local?") != ARENA_INVALID_ID)
        @Expect(ClosureEnvCount(f), count)
    }

    @TestCase
    func directCallCopyableModalVarKeepsClosureEnvironment(): Unit {
        CheckModalVarEnvironments(1)
    }

    @TestCase
    func directCallsSharingCopyableModalVarKeepBothEnvironments(): Unit {
        CheckModalVarEnvironments(2)
    }

    @TestCase
    func directCallRecursiveLambdaForwardsLiftedCaptures(): Unit {
        let f = ArenaCCFixture()
        let wrap = [UInt64(OverflowStrategyIndex(OverflowStrategy.WRAPPING))]
        let boolTy = f.InternType(TypeKind.TYPE_BOOLEAN, [])
        let sig = f.Signature([f.intType], f.intType)
        let (body, entry, _) = f.Define("_C4host", f.Signature([], f.intType))
        let step = f.Int(body, entry, 10)
        let acc = f.Allocate(body, entry, f.intType)
        body.AppendExpr(entry, ExprKind.STORE, [f.Int(body, entry, 0), acc])

        let (rec, recGroup, recEntry, recParams) = f.Lambda(body, entry, "_CLrec", sig, localFunc: true)
        let retSlot = f.Allocate(body, recEntry, f.intType)
        body.SetGroupParameters(recGroup, recParams, returnValue: retSlot)
        let contBlock = body.CreateBlock(recGroup)
        let doneBlock = body.CreateBlock(recGroup)
        let cond = f.Result(body, recEntry, ExprKind.GT, [recParams[0], f.Int(body, recEntry, 0)], boolTy,
            payload: [UInt64(OverflowStrategyIndex(OverflowStrategy.NA))])
        body.AppendExpr(recEntry, ExprKind.BRANCH,
            [cond, body.ReadBlock(contBlock).value, body.ReadBlock(doneBlock).value],
            payload: [UInt64(SourceExprIndex(SourceExpr.OTHER))])
        // cont: acc += i + step; rec(i - 1)
        let cur = f.Result(body, contBlock, ExprKind.LOAD, [acc], f.intType)
        let delta = f.Result(body, contBlock, ExprKind.ADD, [recParams[0], step], f.intType, payload: wrap)
        let updated = f.Result(body, contBlock, ExprKind.ADD, [cur, delta], f.intType, payload: wrap)
        body.AppendExpr(contBlock, ExprKind.STORE, [updated, acc])
        let dec = f.Result(body, contBlock, ExprKind.SUB, [recParams[0], f.Int(body, contBlock, 1)], f.intType, payload: wrap)
        let recCall = f.Result(body, contBlock, ExprKind.APPLY, [rec, dec], f.intType, payload: ccCall)
        body.AppendExpr(contBlock, ExprKind.STORE, [recCall, retSlot])
        body.AppendExpr(contBlock, ExprKind.EXIT, [])
        let doneVal = f.Result(body, doneBlock, ExprKind.LOAD, [acc], f.intType)
        body.AppendExpr(doneBlock, ExprKind.STORE, [doneVal, retSlot])
        body.AppendExpr(doneBlock, ExprKind.EXIT, [])

        // Call rec(4): sum_{i=1..4} (i + 10) = (1+2+3+4) + 40 = 50
        let ans = f.Result(body, entry, ExprKind.APPLY, [rec, f.Int(body, entry, 4)], f.intType, payload: ccCall)
        f.Return(body, body.RootGroup(), entry, ans)

        f.Run(opts: O2Opts())
        @Expect(ClosureEnvCount(f), 0)
        let liftedId = f.FindFunction("_CLrec")
        let liftedBody = f.pkg.GetBody(liftedId).getOrThrow()
        let innerApply = f.Instructions(liftedBody, ExprKind.APPLY)[0]
        @Expect(liftedBody.ReadValue(liftedBody.Operand(innerApply, 0)).meta, liftedId)
        @Expect(ArenaValueTag(liftedBody.Operand(innerApply, 1)), ARENA_PARAMETER)
        @Expect(ArenaValueTag(liftedBody.Operand(innerApply, 2)), ARENA_PARAMETER)
        // Lifted recursive body only allocates its return slot (no env allocation).
        @Expect(f.Instructions(liftedBody, ExprKind.ALLOCATE).size, 1)
        @Expect(RunHostInt(f, "_C4host"), 50)
    }

    @TestCase
    func nestedDirectCallLambdasLiftBothWithoutEnvClasses(): Unit {
        let f = ArenaCCFixture()
        let wrap = [UInt64(OverflowStrategyIndex(OverflowStrategy.WRAPPING))]
        let sig = f.Signature([f.intType], f.intType)
        let (body, entry, _) = f.Define("_C4host", f.Signature([], f.intType))
        let base = f.Int(body, entry, 100)
        let (outer, outerGroup, outerEntry, outerParams) = f.Lambda(body, entry, "_CLouter", sig, localFunc: true)
        let (inner, innerGroup, innerEntry, innerParams) = f.Lambda(body, outerEntry, "_CLinner", sig, localFunc: true)
        let s1 = f.Result(body, innerEntry, ExprKind.ADD, [base, outerParams[0]], f.intType, payload: wrap)
        let s2 = f.Result(body, innerEntry, ExprKind.ADD, [s1, innerParams[0]], f.intType, payload: wrap)
        f.Return(body, innerGroup, innerEntry, s2)
        let rInner = f.Result(body, outerEntry, ExprKind.APPLY, [inner, f.Int(body, outerEntry, 5)], f.intType, payload: ccCall)
        f.Return(body, outerGroup, outerEntry, rInner)
        let rOuter = f.Result(body, entry, ExprKind.APPLY, [outer, f.Int(body, entry, 7)], f.intType, payload: ccCall)
        f.Return(body, body.RootGroup(), entry, rOuter)

        f.Run(opts: O2Opts())
        @Expect(ClosureEnvCount(f), 0)
        @Expect(f.pkg.definitions.size, 0)
        @Expect(RunHostInt(f, "_C4host"), 112)
    }

    @TestCase
    func unsafeAndExcludedCasesStillUseClosureEnvClass(): Unit {
        // 1. Escaping closure (stored to global) -> must generate $Cl env class
        let esc = ArenaCCFixture()
        let sig = esc.Signature([], esc.intType)
        let (eb, ee, ep) = esc.Define("_C4host", esc.Signature([esc.intType], esc.intType))
        let (el, eg, ec, _) = esc.Lambda(eb, ee, "_CLesc", sig, localFunc: true)
        esc.Return(eb, eg, ec, ep[0])
        eb.AppendExpr(ee, ExprKind.STORE, [el, esc.Global(eb, "saved", sig)])
        esc.Return(eb, eb.RootGroup(), ee, esc.Result(eb, ee, ExprKind.APPLY, [el], esc.intType, payload: ccCall))
        esc.Run(opts: O2Opts())
        @Expect(ClosureEnvCount(esc), 1)

        // 2. SPAWN closure -> must generate $Cl env class
        let sp = ArenaCCFixture()
        let futureTy = sp.Ref(sp.Class("Future"))
        let spSig = sp.Signature([], sp.intType)
        let (sb, se, spParams) = sp.Define("_C4host", sp.Signature([sp.intType], futureTy))
        let (sl, sg, sc, _) = sp.Lambda(sb, se, "_CLspawn", spSig, localFunc: true)
        sp.Return(sb, sg, sc, spParams[0])
        let spawned = sp.Result(sb, se, ExprKind.SPAWN, [sl], futureTy, payload: [ccAbsent, ccAbsent])
        sp.Return(sb, sb.RootGroup(), se, spawned)
        sp.Run(opts: O2Opts())
        @Expect(ClosureEnvCount(sp), 1)

        // 3. Default-arg helper capturing outer value -> must keep env class
        let df = ArenaCCFixture()
        let dfSig = df.Signature([], df.intType)
        let hostSig = df.Signature([df.intType], df.intType)
        let (db, de, dp) = df.Define("_C4host", hostSig)
        let (dl, dg, dc, _) = df.Lambda(db, de, "_CLdef", dfSig, localFunc: true, hostParam: dp[0])
        df.Return(db, dg, dc, dp[0])
        db.SetParameterDefaultValue(dp[0], dl)
        df.Return(db, db.RootGroup(), de, df.Result(db, de, ExprKind.APPLY, [dl], df.intType, payload: ccCall))
        df.Run(opts: O2Opts())
        @Expect(ClosureEnvCount(df), 1)

        // 4. Modal capture -> must keep env class
        let md = ArenaCCFixture()
        var modalInt = md.types.ReadType(md.intType)
        modalInt.modal = 1u8
        let modalIntTy = md.types.InternType(modalInt, [])
        let (mb, me, mp) = md.Define("_C4host", md.Signature([modalIntTy], modalIntTy))
        let (ml, mg, mc, _) = md.Lambda(mb, me, "_CLmodal", md.Signature([], modalIntTy), localFunc: true)
        md.Return(mb, mg, mc, mp[0])
        md.Return(mb, mb.RootGroup(), me, md.Result(mb, me, ExprKind.APPLY, [ml], modalIntTy, payload: ccCall))
        md.Run(opts: O2Opts())
        @Expect(ClosureEnvCount(md), 1)

        // 5. Over capture cap (7 captures > 6) -> must keep env class
        let cap = ArenaCCFixture()
        let wrap = [UInt64(OverflowStrategyIndex(OverflowStrategy.WRAPPING))]
        let sevenInts = Array<ChirTypeId>(7, repeat: cap.intType)
        let (cb, ce, cp) = cap.Define("_C4host", cap.Signature(sevenInts, cap.intType))
        let (cl, cg, cc, _) = cap.Lambda(cb, ce, "_CLmany", cap.Signature([], cap.intType), localFunc: true)
        var acc = cp[0]
        for (i in 1..7) {
            acc = cap.Result(cb, cc, ExprKind.ADD, [acc, cp[i]], cap.intType, payload: wrap)
        }
        cap.Return(cb, cg, cc, acc)
        cap.Return(cb, cb.RootGroup(), ce, cap.Result(cb, ce, ExprKind.APPLY, [cl], cap.intType, payload: ccCall))
        cap.Run(opts: O2Opts())
        @Expect(ClosureEnvCount(cap), 1)

        // 6. Debug mode -> must keep env class ($env preserved for debugger)
        let dbg = ArenaCCFixture()
        let (gb, ge, gp) = dbg.Define("_C4host", dbg.Signature([dbg.intType], dbg.intType))
        let (gl, gg, gc, _) = dbg.Lambda(gb, ge, "_CLdbg", dbg.Signature([], dbg.intType), localFunc: true)
        dbg.Return(gb, gg, gc, gp[0])
        dbg.Return(gb, gb.RootGroup(), ge, dbg.Result(gb, ge, ExprKind.APPLY, [gl], dbg.intType, payload: ccCall))
        dbg.Run(opts: O2Opts(debug: true))
        @Expect(ClosureEnvCount(dbg), 1)

        // 7. O0 -> must keep env class
        let o0 = ArenaCCFixture()
        let (zb, ze, zp) = o0.Define("_C4host", o0.Signature([o0.intType], o0.intType))
        let (zl, zg, zc, _) = o0.Lambda(zb, ze, "_CLo0", o0.Signature([], o0.intType), localFunc: true)
        o0.Return(zb, zg, zc, zp[0])
        o0.Return(zb, zb.RootGroup(), ze, o0.Result(zb, ze, ExprKind.APPLY, [zl], o0.intType, payload: ccCall))
        o0.Run(opts: GlobalOptions())
        @Expect(ClosureEnvCount(o0), 1)
    }
}
