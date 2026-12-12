package cjcj::chir

import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.SourceManager as BasicSourceManager
import cjcj::utils.OverflowStrategy
import cjcj::utils.OverflowStrategyIndex
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

private let optAbsent = UInt64(ARENA_INVALID_ID)

class OptBodyFixture {
    let body: ChirFuncArena
    let id: FuncId
    let group: GroupId
    let entry: BlockId
    let params: Array<ValId>

    init(pkg: ChirArenaPackage, id: FuncId, paramTypes: Array<ChirTypeId>) {
        this.id = id
        let arena = ChirFuncArena(pkg.typeArena, functionId: id)
        body = arena
        group = body.CreateGroup()
        entry = body.CreateBlock(group)
        body.SetRootGroup(group)
        body.SetGroupEntry(group, entry)
        params = Array<ValId>(paramTypes.size, { i =>
            arena.CreateValue(ARENA_PARAMETER, paramTypes[i], meta: UInt32(i))
        })
        body.SetGroupParameters(group, params)
        pkg.AddFunctionBody(id, body)
    }

    func Value(typeId: ChirTypeId): ValId { body.CreateValue(ARENA_LOCAL, typeId) }
    func Block(): BlockId { body.CreateBlock(group) }
    func Target(block: BlockId): ValId { body.ReadBlock(block).value }
    func Exit(block: BlockId, args!: Array<ValId> = []): ExprId { body.AppendExpr(block, ExprKind.EXIT, args) }
    func Jump(from: BlockId, to: BlockId): ExprId { body.AppendExpr(from, ExprKind.GOTO, [Target(to)]) }
    func Ref(id: FuncId): ValId { body.CreateValue(ARENA_FUNCTION, body.Types().ReadFunction(id).signature, meta: id) }

    func Apply(block: BlockId, fn: FuncId, args!: Array<ValId> = [], result!: ValId = ARENA_INVALID_ID,
        generics!: Array<ChirTypeId> = []): ExprId {
        body.AppendExpr(block, ExprKind.APPLY, [Ref(fn)].concat(args), result: result,
            payload: [body.StoreIds(generics).Pack(), optAbsent, 0u64])
    }

    func Invoke(fn: FuncId, obj: ValId, receiver: ChirTypeId, result: ValId, staticCall!: Bool = false): ExprId {
        let kind = if (staticCall) { ExprKind.INVOKESTATIC } else { ExprKind.INVOKE }
        body.AppendExpr(entry, kind, [Ref(fn), obj], result: result, payload: [0u64, UInt64(receiver), 0u64, 1u64, 0u64])
    }

    func Count(kind: ExprKind): Int64 {
        var count = 0i64
        for (expr in 0..body.ExprCount()) {
            if (!body.IsDeleted(expr) && ArenaExprKind(body.ReadExpr(expr).kind) == kind) { count++ }
        }
        return count
    }

    func First(kind: ExprKind): ExprId {
        for (expr in 0..body.ExprCount()) {
            if (!body.IsDeleted(expr) && ArenaExprKind(body.ReadExpr(expr).kind) == kind) { return expr }
        }
        return ARENA_INVALID_ID
    }

    func Verify(): Unit { body.Freeze(verify: true) }
}

private func OptFixtureType(types: ChirTypeArena, kind: TypeKind, args!: Array<ChirTypeId> = [],
    def!: DefId = ARENA_INVALID_ID): ChirTypeId {
    var row = TypeSlot()
    row.kind = UInt8(TypeKindIndex(kind))
    row.defId = def
    if (kind == TypeKind.TYPE_RAWARRAY) { row.auxBits = 1 }
    return types.InternType(row, args)
}

class OptPackageFixture {
    let types: ChirTypeArena
    let pkg: ChirArenaPackage
    let unit: ChirTypeId
    let int: ChirTypeId
    let bool: ChirTypeId

    init() {
        let arena = ChirTypeArena()
        types = arena
        pkg = ChirArenaPackage(arena, name: "phase5d")
        unit = OptFixtureType(arena, TypeKind.TYPE_UNIT)
        int = OptFixtureType(arena, TypeKind.TYPE_INT64)
        bool = OptFixtureType(arena, TypeKind.TYPE_BOOLEAN)
    }

    func Ty(kind: TypeKind, args!: Array<ChirTypeId> = [], def!: DefId = ARENA_INVALID_ID): ChirTypeId {
        OptFixtureType(types, kind, args: args, def: def)
    }

    func Decl(name: String, params: Array<ChirTypeId>, ret: ChirTypeId, pkgName!: String = "phase5d",
        owner!: DefId = ARENA_INVALID_ID, attrs!: UInt64 = 0, kind!: FuncKind = FuncKind.DEFAULT,
        defined!: Bool = false, generics!: Array<ChirTypeId> = []): FuncId {
        var fn = FuncSlot()
        fn.name = types.strings.Intern(name)
        fn.sourceName = fn.name
        fn.packageName = types.strings.Intern(pkgName)
        fn.signature = Ty(TypeKind.TYPE_FUNC, args: params.concat([ret]))
        fn.owner = owner
        fn.kind = UInt8(FuncKindIndex(kind))
        fn.attrBits = attrs
        fn.defined = defined
        fn.linkage = UInt8(CHIRFB_LINKAGE_INTERNAL)
        fn.genericParams = types.StoreDeclarationIds(generics)
        return types.AddFunction(fn)
    }

    func Fn(name: String, params!: Array<ChirTypeId> = [], ret!: ChirTypeId = ARENA_INVALID_ID,
        pkgName!: String = "phase5d", owner!: DefId = ARENA_INVALID_ID, attrs!: UInt64 = 0,
        kind!: FuncKind = FuncKind.DEFAULT, generics!: Array<ChirTypeId> = []): OptBodyFixture {
        let finalRet = if (ret == ARENA_INVALID_ID) { unit } else { ret }
        OptBodyFixture(pkg, Decl(name, params, finalRet, pkgName: pkgName, owner: owner, attrs: attrs, kind: kind,
            defined: true, generics: generics), params)
    }

    func Nominal(name: String, pkgName!: String = "phase5d", kind!: TypeKind = TypeKind.TYPE_CLASS,
        interfaceDef!: Bool = false, attrs!: UInt64 = 0, parents!: Array<ChirTypeId> = []): ChirTypeId {
        var def = DefSlot()
        def.name = types.strings.Intern(name)
        def.sourceName = def.name
        def.packageName = types.strings.Intern(pkgName)
        if (kind == TypeKind.TYPE_CLASS) { def.kind = 2 }
        def.isInterface = interfaceDef
        def.attrBits = attrs
        def.parents = types.StoreDeclarationIds(parents)
        let id = types.ReserveDefinition(def)
        def.typeId = Ty(kind, def: id)
        types.SetDefinition(id, def)
        pkg.definitions.add(id)
        return def.typeId
    }

    func Table(owner: ChirTypeId, parent: ChirTypeId, slot: FuncId, implementation: FuncId,
        attrs!: UInt64 = 0): Unit {
        let id = types.ReadType(owner).defId
        let fn = types.ReadFunction(slot)
        var method = ArenaVirtualMethodSlot()
        method.attrBits = attrs
        method.name = fn.sourceName
        method.signature = fn.signature
        method.implementation = implementation
        var table = ArenaVTableSlot()
        table.parent = parent
        table.methods = types.StoreDeclarationIds([types.AddVirtualMethod(method)])
        types.UpdateDefVTable(id, [types.AddVTable(table)])
    }

    func Member(owner: ChirTypeId, name: String, typeId: ChirTypeId): Unit {
        let id = types.ReadType(owner).defId
        var def = types.ReadDefinition(id)
        var member = ArenaMemberSlot()
        member.name = types.strings.Intern(name)
        member.typeId = typeId
        member.owner = id
        def.members = types.StoreDeclarationIds([types.AddMember(member)])
        types.SetDefinition(id, def)
    }
}

private func OptTestAttr(attr: Attribute): UInt64 { 1u64 << AttributeIndex(attr) }

func OptWireBytes(pkg: ChirArenaPackage): Array<UInt8> {
    let data = ChirArenaSerializer.Serialize(pkg.ToWirePackage())
    try {
        return Array<UInt8>(data.size, { i => unsafe { data.GetBufferPointer().read(i) } })
    } finally {
        data.close()
    }
}

@Test
class ArenaPhase5DOptTest {
    @TestCase
    func callGraphOrdersDisconnectedAndRecursiveComponentsBottomUp(): Unit {
        let f = OptPackageFixture()
        let top = f.Fn("top")
        let left = f.Fn("left")
        let right = f.Fn("right")
        let leaf = f.Fn("leaf")
        let self = f.Fn("self")
        top.Apply(top.entry, left.id)
        top.Apply(top.entry, left.id)
        left.Apply(left.entry, right.id)
        right.Apply(right.entry, left.id)
        right.Apply(right.entry, leaf.id)
        self.Apply(self.entry, self.id)
        for (fn in [top, left, right, leaf, self]) {
            fn.Exit(fn.entry)
            fn.Verify()
        }
        let graph = ArenaCallGraph(f.pkg)
        let direct = ArenaCallGraph(f.pkg, directOnly: true, jobs: 4)
        @Expect(direct.DirectBottomUpSCCs(), graph.DirectBottomUpSCCs())
        @Expect(direct.IsDirectRecursive(self.id))
        @Expect(direct.IsDirectRecursive(right.id))
        @Expect(!direct.IsDirectRecursive(leaf.id))
        @Expect(direct.DirectCallCount(left.id), 3u32)
        @Expect(graph.Callees(top.id), [left.id])
        @Expect(graph.DirectCallCount(left.id), 3u32)
        @Expect(graph.Component(left.id), graph.Component(right.id))
        @Expect(graph.IsRecursive(self.id))
        @Expect(graph.IsRecursive(right.id))
        @Expect(!graph.IsRecursive(leaf.id))
        @Expect(graph.Component(leaf.id) < graph.Component(left.id))
        @Expect(graph.Component(left.id) < graph.Component(top.id))
        @Expect(graph.BottomUpSCCs().size, 4)
    }

    // Edge lists exist only for functions that call something. A call-free body and
    // a pure callee must look the same as before in both graph modes and for every
    // job count.
    @TestCase
    func callGraphLeavesEdgeFreeFunctionsWithoutLists(): Unit {
        let f = OptPackageFixture()
        let caller = f.Fn("caller")
        let quiet = f.Fn("quiet")
        let callee = f.Fn("callee")
        caller.Apply(caller.entry, callee.id)
        for (fn in [caller, quiet, callee]) {
            fn.Exit(fn.entry)
            fn.Verify()
        }
        let graph = ArenaCallGraph(f.pkg)
        let jobCounts: Array<Int64> = [1, 4]
        for (jobs in jobCounts) {
            let direct = ArenaCallGraph(f.pkg, directOnly: true, jobs: jobs)
            @Expect(direct.DirectBottomUpSCCs(), graph.DirectBottomUpSCCs())
            @Expect(direct.Callees(caller.id), [callee.id])
            @Expect(direct.Callees(quiet.id).isEmpty())
            @Expect(direct.Callees(callee.id).isEmpty())
            @Expect(!direct.IsDirectRecursive(quiet.id))
            @Expect(direct.DirectCallCount(callee.id), 1u32)
        }
        @Expect(graph.Callees(caller.id), [callee.id])
        @Expect(graph.Callees(quiet.id).isEmpty())
        @Expect(graph.Callees(callee.id).isEmpty())
        @Expect(!graph.IsRecursive(quiet.id))
        @Expect(graph.BottomUpSCCs().size, 3)
    }

    @TestCase
    func callGraphIncludesVirtualAndSpawnTargets(): Unit {
        let f = OptPackageFixture()
        let iface = f.Nominal("I", interfaceDef: true)
        let cls = f.Nominal("C", parents: [iface])
        let slot = f.Decl("run", [iface], f.unit, owner: f.types.ReadType(iface).defId)
        let method = f.Fn("run", params: [cls], owner: f.types.ReadType(cls).defId)
        let worker = f.Fn("worker")
        let caller = f.Fn("caller", params: [iface])
        f.Table(cls, iface, slot, method.id)
        caller.Invoke(slot, caller.params[0], iface, caller.Value(f.unit))
        caller.body.AppendExpr(caller.entry, ExprKind.SPAWN, [caller.Ref(worker.id)], payload: [UInt64(worker.id), optAbsent])
        for (fn in [method, worker, caller]) { fn.Exit(fn.entry); fn.Verify() }
        let direct = ArenaCallGraph(f.pkg, directOnly: true, jobs: 4)
        @Expect(direct.Callees(caller.id).isEmpty())
        @Expect(direct.BottomUpSCCs().isEmpty())
        let graph = ArenaCallGraph(f.pkg)
        @Expect(direct.DirectBottomUpSCCs(), graph.DirectBottomUpSCCs())
        for (id in [method.id, worker.id, caller.id]) {
            @Expect(direct.IsDirectRecursive(id), graph.IsDirectRecursive(id))
            @Expect(direct.DirectCallCount(id), graph.DirectCallCount(id))
        }
        @Expect(graph.Callees(caller.id).contains(method.id))
        @Expect(graph.Callees(caller.id).contains(worker.id))
        @Expect(graph.Component(method.id) < graph.Component(caller.id))
    }

    @TestCase
    func redundantLoadsHandleStaticMemberCallWithoutReceiver(): Unit {
        let f = OptPackageFixture()
        let owner = f.types.ReadType(f.Nominal("Mock")).defId
        let method = f.Decl("get", [], f.unit, owner: owner, attrs: OptTestAttr(Attribute.STATIC))
        let caller = f.Fn("caller", ret: f.int)
        let address = caller.Value(ArenaOptRef(f.types, f.int))
        let literal = ArenaOptLiteral(caller.body, f.int, LiteralKind.INT, bits: 7)
        caller.body.AppendExpr(caller.entry, ExprKind.ALLOCATE, [], result: address, payload: [UInt64(f.int)])
        caller.body.AppendExpr(caller.entry, ExprKind.STORE, [literal, address])
        caller.Apply(caller.entry, method)
        let result = caller.Value(f.int)
        let load = caller.body.AppendExpr(caller.entry, ExprKind.LOAD, [address], result: result)
        let exit = caller.Exit(caller.entry, args: [result])
        caller.Verify()
        caller.body.Unfreeze()

        @Expect(ArenaRedundantLoadElimination.Run(caller.body), 1)
        @Expect(caller.body.IsDeleted(load))
        @Expect(caller.body.Operand(exit, 0), literal)
        caller.Verify()
    }

    @TestCase
    func inliningKeepsCallerDebugAndUsesCallLocationInNestedGroups(): Unit {
        let f = OptPackageFixture()
        let callee = f.Fn("callee", params: [f.int])
        let calleeLoc = callee.body.EncodeLocation(
            DebugLocation("callee.cj", 1, Position(3, 1), Position(3, 2)))
        callee.body.AppendExpr(callee.entry, ExprKind.DEBUGEXPR, callee.params,
            result: callee.Value(f.unit), payload: [optAbsent], loc: calleeLoc)
        let closureTy = f.Ty(TypeKind.TYPE_FUNC, args: [f.int, f.unit])
        let child = callee.body.CreateGroup()
        let childEntry = callee.body.CreateBlock(child)
        callee.body.SetGroupEntry(child, childEntry)
        let param = callee.body.CreateValue(ARENA_PARAMETER, f.int, meta: 0)
        callee.body.SetGroupParameters(child, [param])
        callee.body.AppendExpr(childEntry, ExprKind.DEBUGEXPR, [param],
            result: callee.Value(f.unit), payload: [optAbsent], loc: calleeLoc)
        callee.body.AppendExpr(childEntry, ExprKind.EXIT, [], loc: calleeLoc)
        let lambda = callee.body.AppendExpr(callee.entry, ExprKind.LAMBDA, [], result: callee.Value(closureTy),
            payload: [UInt64(closureTy), optAbsent, optAbsent, 0u64, 0u64, optAbsent, optAbsent], loc: calleeLoc)
        callee.body.SetOwnedGroups(lambda, [child])
        callee.Exit(callee.entry)
        callee.Verify()

        let caller = f.Fn("caller", params: [f.int])
        let callerLoc = caller.body.EncodeLocation(
            DebugLocation("caller.cj", 2, Position(7, 1), Position(7, 2)))
        let callLoc = caller.body.EncodeLocation(
            DebugLocation("caller.cj", 2, Position(8, 1), Position(8, 2)))
        let debug = caller.body.AppendExpr(caller.entry, ExprKind.DEBUGEXPR, caller.params,
            result: caller.Value(f.unit), payload: [optAbsent], loc: callerLoc)
        let call = caller.Apply(caller.entry, callee.id, args: caller.params)
        caller.body.SetExprLocation(call, callLoc)
        caller.Exit(caller.entry)
        caller.Verify()

        @Assert(ArenaFunctionInline(f.pkg).RunOnPackage(), 1)
        caller.Verify()
        @Expect(callee.Count(ExprKind.DEBUGEXPR), 2)
        @Expect(caller.Count(ExprKind.DEBUGEXPR), 1)
        @Expect(caller.body.ReadExpr(debug).packedLoc, callerLoc)
        let clonedLambda = caller.First(ExprKind.LAMBDA)
        @Assert(clonedLambda != ARENA_INVALID_ID)
        @Expect(caller.body.ReadExpr(clonedLambda).packedLoc, callLoc)
        let clonedGroup = caller.body.IdAt(caller.body.OwnedGroups(clonedLambda), 0)
        let nestedExit = caller.body.ReadBlock(caller.body.ReadGroup(clonedGroup).entry).firstExpr
        @Expect(ArenaExprKind(caller.body.ReadExpr(nestedExit).kind), ExprKind.EXIT)
        @Expect(caller.body.ReadExpr(nestedExit).packedLoc, callLoc)
    }

    @TestCase
    func inlineSubstitutesNestedTrailingTypeArgumentAcrossCallSites(): Unit {
        let f = OptPackageFixture()
        let generic = f.Ty(TypeKind.TYPE_GENERIC)
        let pair = f.Ty(TypeKind.TYPE_TUPLE, args: [f.unit, generic])
        let wrapped = ArenaOptRef(f.types, pair)
        let callee = f.Fn("allocatePair", generics: [generic])
        let original = callee.body.AppendExpr(callee.entry, ExprKind.ALLOCATE, [], result: callee.Value(wrapped),
            payload: [UInt64(pair)])
        callee.Exit(callee.entry)
        let callers = [f.Fn("first"), f.Fn("second")]
        let args = [f.int, f.bool]
        for (i in 0..callers.size) {
            callers[i].Apply(callers[i].entry, callee.id, generics: [args[i]])
            callers[i].Exit(callers[i].entry)
        }
        let inliner = ArenaFunctionInline(f.pkg, jobs: 2)
        // Annotation types can also be interned after the inliner's type snapshot.
        let late = f.Ty(TypeKind.TYPE_FUNC, args: [generic, f.unit])
        callee.body.SetExprAnnotations(original, [ArenaAnnotationSlot(CHIRFB_ANNOTATION_OVERRIDE_SRC_FUNC_TYPE, UInt64(late))])
        @Assert(inliner.RunOnPackage(), 2)
        for (i in 0..callers.size) {
            let expected = f.Ty(TypeKind.TYPE_TUPLE, args: [f.unit, args[i]])
            let body = callers[i].body
            let alloc = callers[i].First(ExprKind.ALLOCATE)
            @Assert(alloc != ARENA_INVALID_ID)
            @Expect(body.WordAt(body.Payload(alloc), 0), UInt64(expected))
            @Expect(body.ReadValue(body.ReadExpr(alloc).result).typeId, ArenaOptRef(f.types, expected))
            let annotation = body.ReadAnnotation(body.ExprAnnotations(alloc), 0)
            @Expect(annotation.bits, UInt64(f.Ty(TypeKind.TYPE_FUNC, args: [args[i], f.unit])))
            callers[i].Verify()
        }
    }

    @TestCase
    func inlinesApplyAndSubstitutesGenericSlotAndResult(): Unit {
        let f = OptPackageFixture()
        var binder = TypeSlot()
        binder.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
        binder.binderId = 17
        let generic = f.types.InternType(binder, [])
        let callee = f.Fn("id", params: [generic], ret: generic, generics: [generic])
        let slot = callee.Value(ArenaOptRef(f.types, generic))
        callee.body.SetGroupParameters(callee.group, callee.params, returnValue: slot)
        callee.body.AppendExpr(callee.entry, ExprKind.ALLOCATE, [], result: slot, payload: [UInt64(generic)])
        callee.body.AppendExpr(callee.entry, ExprKind.STORE, [callee.params[0], slot])
        callee.Exit(callee.entry)
        callee.Verify()
        let caller = f.Fn("caller", params: [f.int], ret: f.int)
        let result = caller.Value(f.int)
        let call = caller.Apply(caller.entry, callee.id, args: caller.params, result: result, generics: [f.int])
        let exit = caller.Exit(caller.entry, args: [result])
        caller.Verify()
        let pass = ArenaFunctionInline(f.pkg)
        @Assert(pass.RunOnPackage(), 1)
        caller.Verify()
        @Expect(caller.body.IsDeleted(call))
        let loaded = caller.body.Operand(exit, 0)
        let load = caller.body.ReadValue(loaded).defExpr
        @Assert(ArenaExprKind(caller.body.ReadExpr(load).kind) == ExprKind.LOAD)
        let clonedSlot = caller.body.Operand(load, 0)
        @Expect(caller.body.ReadValue(clonedSlot).typeId, ArenaOptRef(f.types, f.int))
        @Expect(caller.body.ReadGroup(caller.group).returnValue, ARENA_INVALID_ID)
        let allocation = caller.body.ReadValue(clonedSlot).defExpr
        @Expect(caller.body.WordAt(caller.body.Payload(allocation), 0), UInt64(f.int))
        @Expect(caller.body.Operand(caller.First(ExprKind.STORE), 0), caller.params[0])
        @Expect(pass.GetEffectMap().AffectedBy(callee.id), [caller.id])
        @Expect(f.pkg.funcUses.get(callee.id).isNone())
        CheckPlainApplyExecution()
    }

    private func CheckPlainApplyExecution(): Unit {
        let ctx = CHIRContext()
        let builder = CHIRBuilder(ctx)
        let pkg = builder.CreatePackage("inline-parity")
        let intType = ctx.GetInt64Ty()
        let signature = ctx.GetFuncTy(ArrayList<Type>(), intType)
        let callee = builder.CreateFunction(signature, "number", packageName: pkg.GetName())
        let caller = builder.CreateFunction(signature, "run", packageName: pkg.GetName())
        pkg.SetPackageInitFunc(caller)
        pkg.SetPackageLiteralInitFunc(caller)
        for (fn in [callee, caller]) {
            let group = builder.CreateBlockGroup(fn)
            fn.InitBody(group)
            let entry = builder.CreateBlock(group)
            group.SetEntryBlock(entry)
            let slot = builder.CreateAllocate(ctx.GetRefTy(intType), intType, entry)
            entry.AppendExpression(slot)
            fn.SetReturnValue(slot.GetResult().getOrThrow())
            let value: Expression = if (refEq(fn, callee)) {
                builder.CreateConstant(intType, IntLiteral(23), entry)
            } else { builder.CreateApply(intType, callee, FuncCallContext(), entry) }
            entry.AppendExpression(value)
            entry.AppendExpression(builder.CreateStore(value.GetResult().getOrThrow(), slot.GetResult().getOrThrow(), entry))
            entry.AppendTerminator(builder.CreateExit(None, entry))
        }
        builder.MergeAllocatedInstance()
        let arena = ChirArenaPackage.BuildFromLegacyPackage(pkg)
        @Assert(ArenaFunctionInline(arena).RunOnPackage(), 1)
        let callerId = arena.FindFunctionId(caller).getOrThrow()
        arena.GetBody(callerId).getOrThrow().Freeze(verify: true)
        let direct = BCHIR()
        let sources = BasicSourceManager()
        CHIR2BCHIR.CompilePackage(arena.ToWirePackage(), direct, sources)
        @Expect(RunBchir(direct).GetInt(), 23i64)
    }

    private func RunBchir(code: BCHIR): InterpreterValue {
        let linked = BCHIRLinker().Run(ArrayList<BCHIR>([code]))
        let cells = linked.GetLinkedByteCode()
        for (i in 0..cells.Size()) {
            if (cells.GetMangledNameAnnotation(i) != "run" || cells.Get(i) != OpCodeIndex(OpCode.FRAME)) { continue }
            let execution = BCHIRInterpreter(linked, BasicDiagnosticEngine()).Run(baseIndex: i)
            if (let ISuccess(value) <- execution) { return value }
        }
        throw IllegalStateException("BCHIR fixture did not return a value")
    }

    @TestCase
    func inlinesTryApplyWithNestedCallAndPreservesLandingPad(): Unit {
        let f = OptPackageFixture()
        let external = f.Decl("mayThrow", [], f.unit)
        let callee = f.Fn("small", params: [f.int], ret: f.int)
        callee.Apply(callee.entry, external)
        callee.Exit(callee.entry, args: callee.params)
        callee.Verify()
        let caller = f.Fn("caller", params: [f.int], ret: f.int)
        let normal = caller.Block()
        let handler = caller.Block()
        caller.body.SetCatchTypes(handler, [f.int])
        let result = caller.Value(f.int)
        let call = caller.body.AppendExpr(caller.entry, ExprKind.TRY_APPLY,
            [caller.Ref(callee.id), caller.params[0], caller.Target(normal), caller.Target(handler)],
            result: result, payload: [0u64, optAbsent, 0u64])
        let exit = caller.Exit(normal, args: [result])
        caller.body.AppendExpr(handler, ExprKind.GET_EXCEPTION, [], result: caller.Value(f.int))
        caller.Exit(handler, args: caller.params)
        caller.Verify()
        @Assert(ArenaFunctionInline(f.pkg).RunOnPackage(), 1)
        caller.Verify()
        @Expect(caller.body.IsDeleted(call))
        @Expect(caller.body.ReadBlock(handler).flags & ARENA_LANDING_PAD, ARENA_LANDING_PAD)
        @Expect(caller.body.ReadBlock(handler).predLen, 1u32)
        @Expect(caller.body.IdAt(caller.body.CatchTypes(handler), 0), f.int)
        let nested = caller.First(ExprKind.TRY_APPLY)
        @Assert(nested != ARENA_INVALID_ID)
        @Expect(caller.body.Operand(nested, 2), caller.Target(handler))
        @Expect(caller.body.Operand(exit, 0) != result)
    }

    @TestCase
    func tryApplyInlineRefusesRuneNumericCastWithNaStrategy(): Unit {
        let f = OptPackageFixture()
        let int32 = f.Ty(TypeKind.TYPE_INT32)
        let rune = f.Ty(TypeKind.TYPE_RUNE)
        let overflow = f.Nominal("OverflowException")
        let callee = f.Fn("toRune", params: [int32], ret: rune)
        let converted = callee.Value(rune)
        callee.body.AppendExpr(callee.entry, ExprKind.NUMERIC_CAST, callee.params, result: converted, payload: [0u64])
        callee.Exit(callee.entry, args: [converted])
        callee.Verify()

        let caller = f.Fn("caller", params: [rune], ret: rune)
        let normal = caller.Block()
        let handler = caller.Block()
        caller.body.SetCatchTypes(handler, [overflow])
        let surrogate = ArenaOptLiteral(caller.body, int32, LiteralKind.INT, bits: 0xD800u64)
        let result = caller.Value(rune)
        let call = caller.body.AppendExpr(caller.entry, ExprKind.TRY_APPLY,
            [caller.Ref(callee.id), surrogate, caller.Target(normal), caller.Target(handler)],
            result: result, payload: [0u64, optAbsent, 0u64])
        caller.Exit(normal, args: [result])
        caller.Exit(handler, args: caller.params)
        caller.Verify()
        @Assert(ArenaFunctionInline(f.pkg).RunOnPackage(), 0)
        @Expect(!caller.body.IsDeleted(call))
        @Expect(caller.body.Operand(call, 3), caller.Target(handler))
        caller.Verify()
    }

    @TestCase
    func tryApplyInlineRefusesCalleeWithInnerTryApplyPreservingOuterCatch(): Unit {
        let f = OptPackageFixture()
        let parent = f.Nominal("Exception")
        let innerType = f.Nominal("A", parents: [parent])
        let outerType = f.Nominal("B", parents: [parent])
        let external = f.Decl("mayThrowB", [], f.unit)
        let callee = f.Fn("catchA")
        let innerNormal = callee.Block()
        let innerHandler = callee.Block()
        callee.body.SetCatchTypes(innerHandler, [innerType])
        callee.body.AppendExpr(callee.entry, ExprKind.TRY_APPLY,
            [callee.Ref(external), callee.Target(innerNormal), callee.Target(innerHandler)],
            payload: [0u64, optAbsent, 0u64])
        callee.Exit(innerNormal)
        callee.Exit(innerHandler)
        callee.Verify()

        let caller = f.Fn("catchB")
        let outerNormal = caller.Block()
        let outerHandler = caller.Block()
        caller.body.SetCatchTypes(outerHandler, [outerType])
        let call = caller.body.AppendExpr(caller.entry, ExprKind.TRY_APPLY,
            [caller.Ref(callee.id), caller.Target(outerNormal), caller.Target(outerHandler)],
            payload: [0u64, optAbsent, 0u64])
        caller.Exit(outerNormal)
        caller.Exit(outerHandler)
        caller.Verify()
        @Assert(ArenaFunctionInline(f.pkg).RunOnPackage(), 0)
        @Expect(!caller.body.IsDeleted(call))
        @Expect(caller.body.Operand(call, 2), caller.Target(outerHandler))
        @Expect(caller.body.ReadBlock(outerHandler).predLen, 1u32)
        @Expect(caller.body.IdAt(caller.body.CatchTypes(outerHandler), 0), outerType)
        caller.Verify()
    }

    @TestCase
    func inliningRejectsNoInlineAndRecursiveCalleesEvenWhenForced(): Unit {
        let f = OptPackageFixture()
        let forbid = f.Fn("forbid", attrs: OptTestAttr(Attribute.NO_INLINE))
        let recur = f.Fn("recur")
        let mutual = f.Fn("mutual")
        let caller = f.Fn("caller")
        recur.Apply(recur.entry, recur.id)
        recur.Apply(recur.entry, mutual.id)
        mutual.Apply(mutual.entry, recur.id)
        caller.Apply(caller.entry, forbid.id)
        caller.Apply(caller.entry, recur.id)
        for (fn in [forbid, recur, mutual, caller]) { fn.Exit(fn.entry); fn.Verify() }
        let policy = ArenaInlinePolicy(alwaysInline: [forbid.id, recur.id, mutual.id])
        @Expect(ArenaFunctionInline(f.pkg, policy: policy).RunOnPackage(), 0)
        @Expect(caller.Count(ExprKind.APPLY), 2)
        caller.Verify()
    }

    @TestCase
    func forcedInlineOverridesCostForTryApply(): Unit {
        let f = OptPackageFixture()
        let costly = f.Fn("costly")
        let literal = ArenaOptLiteral(costly.body, f.int, LiteralKind.INT, bits: 1)
        for (_ in 0..25) { costly.body.AppendExpr(costly.entry, ExprKind.CONSTANT, [literal], result: costly.Value(f.int)) }
        costly.Exit(costly.entry)
        costly.Verify()
        let caller = f.Fn("caller")
        let normal = caller.Block()
        let handler = caller.Block()
        caller.body.SetCatchTypes(handler, [f.int])
        caller.body.AppendExpr(caller.entry, ExprKind.TRY_APPLY, [caller.Ref(costly.id), caller.Target(normal),
            caller.Target(handler)], payload: [0u64, optAbsent, 0u64])
        caller.Exit(normal)
        caller.Exit(handler)
        caller.Verify()
        @Expect(ArenaFunctionInline(f.pkg).RunOnPackage(), 0)
        @Expect(ArenaFunctionInline(f.pkg, policy: ArenaInlinePolicy(alwaysInline: [costly.id])).RunOnPackage(), 1)
        caller.Verify()
        @Expect(caller.Count(ExprKind.TRY_APPLY), 0)
    }

    @TestCase
    func arrayListAddUsesOrdinaryInlineCost(): Unit {
        for (size in [0, 25]) {
            let f = OptPackageFixture()
            let list = f.Nominal("ArrayList", pkgName: "std.collection")
            let params = [ArenaOptRef(f.types, list), f.int]
            let add = f.Fn("add", params: params, pkgName: "std.collection", owner: f.types.ReadType(list).defId)
            let literal = ArenaOptLiteral(add.body, f.int, LiteralKind.INT, bits: 1)
            for (_ in 0..size) {
                add.body.AppendExpr(add.entry, ExprKind.CONSTANT, [literal], result: add.Value(f.int))
            }
            add.Exit(add.entry)
            add.Verify()

            let caller = f.Fn("appendTwice", params: params)
            let normal = caller.Block()
            let handler = caller.Block()
            let exception = f.Nominal("AppendFailure")
            caller.body.SetCatchTypes(handler, [exception])
            let direct = caller.Apply(caller.entry, add.id, args: caller.params)
            let throwing = caller.body.AppendExpr(caller.entry, ExprKind.TRY_APPLY,
                [caller.Ref(add.id)].concat(caller.params).concat([caller.Target(normal), caller.Target(handler)]),
                payload: [0u64, optAbsent, 0u64])
            caller.Exit(normal)
            caller.Exit(handler)
            caller.Verify()

            let shouldInline = size == 0
            @Expect(ArenaFunctionInline(f.pkg).RunOnPackage(), if (shouldInline) { 2 } else { 0 })
            @Expect(caller.body.IsDeleted(direct), shouldInline)
            @Expect(caller.body.IsDeleted(throwing), shouldInline)
            if (!shouldInline && !caller.body.IsDeleted(throwing)) {
                @Expect(caller.body.Operand(throwing, 3), caller.Target(normal))
                @Expect(caller.body.Operand(throwing, 4), caller.Target(handler))
                @Expect(caller.body.ReadBlock(handler).predLen, 1u32)
            }
            caller.Verify()
        }
    }

    @TestCase
    func tryApplyInlinePreservesClassAllocAndShiftExceptionsAndSkipsRawArrayAlloc(): Unit {
        let f = OptPackageFixture()
        let cls = f.Nominal("C")
        let callee = f.Fn("allocateAndShift", params: [f.int, f.int])
        callee.body.AppendExpr(callee.entry, ExprKind.ALLOCATE, [], result: callee.Value(ArenaOptRef(f.types, cls)),
            payload: [UInt64(cls)])
        callee.body.AppendExpr(callee.entry, ExprKind.LSHIFT, callee.params, result: callee.Value(f.int),
            payload: [2u64])
        callee.body.AppendExpr(callee.entry, ExprKind.RSHIFT, callee.params, result: callee.Value(f.int),
            payload: [4u64])
        callee.Exit(callee.entry)
        callee.Verify()

        let raw = f.Fn("allocateRaw", params: [f.int])
        let rawType = ArenaOptRef(f.types, f.Ty(TypeKind.TYPE_RAWARRAY, args: [f.int]))
        raw.body.AppendExpr(raw.entry, ExprKind.RAW_ARRAY_ALLOCATE, raw.params, result: raw.Value(rawType),
            payload: [UInt64(f.int)])
        raw.Exit(raw.entry)
        raw.Verify()

        let caller = f.Fn("caller", params: [f.int, f.int])
        let second = caller.Block()
        let success = caller.Block()
        let handler = caller.Block()
        caller.body.SetCatchTypes(handler, [cls])
        let firstCall = caller.body.AppendExpr(caller.entry, ExprKind.TRY_APPLY,
            [caller.Ref(callee.id)].concat(caller.params).concat([caller.Target(second), caller.Target(handler)]),
            payload: [0u64, optAbsent, 0u64])
        let secondCall = caller.body.AppendExpr(second, ExprKind.TRY_APPLY,
            [caller.Ref(raw.id), caller.params[0], caller.Target(success), caller.Target(handler)],
            payload: [0u64, optAbsent, 0u64])
        caller.Exit(success)
        caller.Exit(handler)
        caller.Verify()
        @Assert(ArenaFunctionInline(f.pkg).RunOnPackage(), 1)
        caller.Verify()
        @Expect(caller.body.IsDeleted(firstCall))
        @Expect(!caller.body.IsDeleted(secondCall))
        @Expect(caller.body.Operand(secondCall, 3), caller.Target(handler))
        @Expect(caller.Count(ExprKind.TRY_RAW_ARRAY_ALLOCATE), 0)
        for ((kind, payload) in [(ExprKind.TRY_ALLOCATE, UInt64(cls)), (ExprKind.TRY_LSHIFT, 2u64),
            (ExprKind.TRY_RSHIFT, 4u64)]) {
            let expr = caller.First(kind)
            @Assert(expr != ARENA_INVALID_ID)
            @Expect(caller.body.Operand(expr, caller.body.FirstSuccessor(expr) + 1), caller.Target(handler))
            @Expect(caller.body.WordAt(caller.body.Payload(expr), 0), payload)
        }
        @Expect(caller.body.ReadBlock(handler).predLen, 4u32)
    }

    @TestCase
    func genericInlineEliminatesIdentityCastToConcreteAndCastToGeneric(): Unit {
        let f = OptPackageFixture()
        let t = f.Ty(TypeKind.TYPE_GENERIC)
        let int32 = f.Ty(TypeKind.TYPE_INT32)
        let callee = f.Fn("convert", params: [t], ret: t, generics: [t])
        let concrete = callee.Value(f.int)
        callee.body.AppendExpr(callee.entry, ExprKind.CAST_TO_CONCRETE, callee.params, result: concrete)
        let generic = callee.Value(t)
        callee.body.AppendExpr(callee.entry, ExprKind.CAST_TO_GENERIC, [concrete], result: generic)
        let narrow = callee.Value(int32)
        callee.body.AppendExpr(callee.entry, ExprKind.CAST_TO_CONCRETE, [generic], result: narrow)
        let back = callee.Value(t)
        callee.body.AppendExpr(callee.entry, ExprKind.CAST_TO_GENERIC, [narrow], result: back)
        callee.Exit(callee.entry, args: [back])
        callee.Verify()

        let caller = f.Fn("caller", params: [f.int], ret: f.int)
        let result = caller.Value(f.int)
        caller.Apply(caller.entry, callee.id, args: caller.params, result: result, generics: [f.int])
        caller.Exit(caller.entry, args: [result])
        caller.Verify()
        @Assert(ArenaFunctionInline(f.pkg).RunOnPackage(), 1)
        caller.Verify()
        @Expect(caller.Count(ExprKind.CAST_TO_CONCRETE), 0)
        @Expect(caller.Count(ExprKind.CAST_TO_GENERIC), 0)
        @Expect(caller.Count(ExprKind.NUMERIC_CAST), 2)
        let first = caller.First(ExprKind.NUMERIC_CAST)
        @Assert(first != ARENA_INVALID_ID)
        @Expect(caller.body.Operand(first, 0), caller.params[0])
    }

    @TestCase
    func genericInlineUpdatesClonedReturnSlotWhenIdentityCastEliminated(): Unit {
        let f = OptPackageFixture()
        let t = f.Ty(TypeKind.TYPE_GENERIC)
        let intRef = ArenaOptRef(f.types, f.int)
        let callee = f.Fn("convert", params: [ArenaOptRef(f.types, t)], ret: f.int, generics: [t])
        let slot = callee.Value(intRef)
        callee.body.SetGroupParameters(callee.group, callee.params, returnValue: slot)
        callee.body.AppendExpr(callee.entry, ExprKind.CAST_TO_CONCRETE, callee.params, result: slot)
        callee.Exit(callee.entry)
        callee.Verify()

        let caller = f.Fn("caller", params: [intRef], ret: f.int)
        let result = caller.Value(f.int)
        caller.Apply(caller.entry, callee.id, args: caller.params, result: result, generics: [f.int])
        let exit = caller.Exit(caller.entry, args: [result])
        caller.Verify()
        @Assert(ArenaFunctionInline(f.pkg).RunOnPackage(), 1)
        caller.Verify()
        @Expect(caller.Count(ExprKind.CAST_TO_CONCRETE), 0)
        let load = caller.First(ExprKind.LOAD)
        @Assert(load != ARENA_INVALID_ID)
        @Expect(caller.body.Operand(load, 0), caller.params[0])
        @Expect(caller.body.Operand(exit, 0), caller.body.ReadExpr(load).result)
    }

    @TestCase
    func devirtualizesInvokeForConcreteAndFinalReceivers(): Unit {
        let f = OptPackageFixture()
        let iface = f.Nominal("I", interfaceDef: true)
        let openType = f.Nominal("Open", parents: [iface], attrs: OptTestAttr(Attribute.VIRTUAL))
        let finalType = f.Nominal("Closed", parents: [iface], attrs: OptTestAttr(Attribute.FINAL))
        let ifaceRef = ArenaOptRef(f.types, iface)
        let openRef = ArenaOptRef(f.types, openType)
        let finalRef = ArenaOptRef(f.types, finalType)
        let slot = f.Decl("run", [ifaceRef], f.int, owner: f.types.ReadType(iface).defId)
        let impl = f.Decl("run", [openRef], f.int, owner: f.types.ReadType(openType).defId)
        let finalImpl = f.Decl("run", [finalRef], f.int, owner: f.types.ReadType(finalType).defId)
        f.Table(openType, iface, slot, impl)
        f.Table(finalType, iface, slot, finalImpl)
        let caller = f.Fn("caller", params: [finalRef])
        let allocated = caller.Value(openRef)
        caller.body.AppendExpr(caller.entry, ExprKind.ALLOCATE, [], result: allocated, payload: [UInt64(openType)])
        let a = caller.Value(f.int)
        let b = caller.Value(f.int)
        let x = caller.Invoke(slot, allocated, iface, a)
        let y = caller.Invoke(slot, caller.params[0], iface, b)
        caller.Exit(caller.entry, args: [b])
        caller.Verify()
        @Expect(ArenaTypeAnalysis(caller.body).ConcreteType(allocated), openType)
        @Assert(ArenaDevirtualization.RunOnPackage(f.pkg), 2)
        caller.Verify()
        @Expect(caller.body.IsDeleted(x) && caller.body.IsDeleted(y))
        @Expect(caller.Count(ExprKind.APPLY), 2)
        @Expect(caller.body.ReadValue(caller.body.Operand(caller.body.ReadValue(a).defExpr, 0)).meta, impl)
        @Expect(caller.body.ReadValue(caller.body.Operand(caller.body.ReadValue(b).defExpr, 0)).meta, finalImpl)
        @Expect(f.pkg.funcUses.get(slot).isNone())
    }

    @TestCase
    func typeAnalysisJoinsReachingStoresWithoutSpecializingAmbiguousReceiver(): Unit {
        let f = OptPackageFixture()
        let iface = f.Nominal("I", interfaceDef: true, attrs: OptTestAttr(Attribute.PRIVATE))
        let left = f.Nominal("Left", parents: [iface])
        let right = f.Nominal("Right", parents: [iface])
        let slot = f.Decl("run", [iface], f.int, owner: f.types.ReadType(iface).defId)
        let l = f.Decl("run", [left], f.int, owner: f.types.ReadType(left).defId)
        let r = f.Decl("run", [right], f.int, owner: f.types.ReadType(right).defId)
        f.Table(left, iface, slot, l)
        f.Table(right, iface, slot, r)
        let caller = f.Fn("caller", params: [f.bool, left, right])
        let addr = caller.Value(ArenaOptRef(f.types, iface))
        caller.body.AppendExpr(caller.entry, ExprKind.ALLOCATE, [], result: addr, payload: [UInt64(iface)])
        let thenBlock = caller.Block()
        let elseBlock = caller.Block()
        let join = caller.Block()
        caller.body.AppendExpr(caller.entry, ExprKind.BRANCH,
            [caller.params[0], caller.Target(thenBlock), caller.Target(elseBlock)], payload: [0u64])
        for ((block, value) in [(thenBlock, caller.params[1]), (elseBlock, caller.params[2])]) {
            let asInterface = caller.Value(iface)
            caller.body.AppendExpr(block, ExprKind.CLASS_STATIC_CAST, [value], result: asInterface)
            caller.body.AppendExpr(block, ExprKind.STORE, [asInterface, addr])
            let read = caller.Value(iface)
            caller.body.AppendExpr(block, ExprKind.LOAD, [addr], result: read)
            caller.Jump(block, join)
        }
        let recv = caller.Value(iface)
        caller.body.AppendExpr(join, ExprKind.LOAD, [addr], result: recv)
        let invoke = caller.body.AppendExpr(join, ExprKind.INVOKE, [caller.Ref(slot), recv], result: caller.Value(f.int),
            payload: [0u64, UInt64(iface), 0u64, 1u64, 0u64])
        caller.Exit(join)
        caller.Verify()
        let analysis = ArenaTypeAnalysis(caller.body)
        @Expect(analysis.ConcreteType(caller.body.ReadExpr(caller.First(ExprKind.LOAD)).result), left)
        @Expect(analysis.ConcreteType(recv), ARENA_INVALID_ID)
        @Expect(ArenaDevirtualization.RunOnPackage(f.pkg), 0)
        @Expect(!caller.body.IsDeleted(invoke))
        caller.Verify()
    }

    @TestCase
    func devirtualizesTryInvokeUsingClosedSingleImplementor(): Unit {
        let f = OptPackageFixture()
        let iface = f.Nominal("I", interfaceDef: true, attrs: OptTestAttr(Attribute.PRIVATE))
        let cls = f.Nominal("Only", parents: [iface])
        let slot = f.Decl("run", [iface], f.int, owner: f.types.ReadType(iface).defId)
        let method = f.Decl("run", [cls], f.int, owner: f.types.ReadType(cls).defId)
        f.Table(cls, iface, slot, method)
        let caller = f.Fn("caller", params: [iface])
        let normal = caller.Block()
        let handler = caller.Block()
        caller.body.SetCatchTypes(handler, [f.int])
        let result = caller.Value(f.int)
        caller.body.AppendExpr(caller.entry, ExprKind.TRY_INVOKE,
            [caller.Ref(slot), caller.params[0], caller.Target(normal), caller.Target(handler)],
            result: result, payload: [0u64, UInt64(iface), 0u64, 1u64, 0u64])
        caller.Exit(normal, args: [result])
        caller.Exit(handler)
        caller.Verify()
        @Assert(ArenaDevirtualization.RunOnPackage(f.pkg), 1)
        caller.Verify()
        let apply = caller.body.ReadValue(result).defExpr
        @Expect(ArenaExprKind(caller.body.ReadExpr(apply).kind) == ExprKind.TRY_APPLY)
        @Expect(caller.body.Operand(apply, 3), caller.Target(handler))
        @Expect(caller.body.ReadValue(caller.body.Operand(apply, 0)).meta, method)
    }

    @TestCase
    func devirtualizesStaticInvokeAndDropsRttiOperand(): Unit {
        let f = OptPackageFixture()
        let iface = f.Nominal("I", interfaceDef: true)
        let cls = f.Nominal("C", parents: [iface])
        let staticBit = OptTestAttr(Attribute.STATIC)
        let slot = f.Decl("staticRun", [], f.int, owner: f.types.ReadType(iface).defId, attrs: staticBit)
        let method = f.Decl("staticRun", [], f.int, owner: f.types.ReadType(cls).defId, attrs: staticBit)
        f.Table(cls, iface, slot, method, attrs: staticBit)
        let caller = f.Fn("caller")
        let rtti = caller.Value(f.int)
        caller.body.AppendExpr(caller.entry, ExprKind.GET_RTTI_STATIC, [], result: rtti, payload: [UInt64(cls)])
        let result = caller.Value(f.int)
        caller.Invoke(slot, rtti, iface, result, staticCall: true)
        caller.Exit(caller.entry)
        caller.Verify()
        @Assert(ArenaDevirtualization.RunOnPackage(f.pkg), 1)
        caller.Verify()
        let apply = caller.body.ReadValue(result).defExpr
        @Expect(ArenaExprKind(caller.body.ReadExpr(apply).kind) == ExprKind.APPLY)
        @Expect(caller.body.FirstSuccessor(apply), 1u32)
        @Expect(caller.body.ReadValue(caller.body.Operand(apply, 0)).meta, method)
    }

    @TestCase
    func devirtualizationRejectsMismatchedReceiverAndRequiresStaticBitForInvokeStatic(): Unit {
        let f = OptPackageFixture()
        let iface = f.Nominal("I", interfaceDef: true)
        let cls = f.Nominal("C", parents: [iface])
        let unrelated = f.Nominal("D")
        let staticCls = f.Nominal("StaticC", parents: [iface])
        let staticInstance = f.Nominal("StaticInstance", parents: [iface])
        let ifaceId = f.types.ReadType(iface).defId
        let clsRef = ArenaOptRef(f.types, cls)
        let staticInstanceRef = ArenaOptRef(f.types, staticInstance)
        let slot = f.Decl("run", [ArenaOptRef(f.types, iface)], f.int, owner: ifaceId)
        let wrong = f.Decl("run", [ArenaOptRef(f.types, unrelated)], f.int, owner: f.types.ReadType(cls).defId)
        f.Table(cls, iface, slot, wrong)
        let staticBit = OptTestAttr(Attribute.STATIC)
        let staticSlot = f.Decl("runStatic", [], f.int, owner: ifaceId, attrs: staticBit)
        let staticImpl = f.Decl("runStatic", [], f.int, owner: f.types.ReadType(staticCls).defId, attrs: staticBit)
        f.Table(staticCls, iface, staticSlot, staticImpl)
        let instanceImpl = f.Decl("run", [staticInstanceRef], f.int, owner: f.types.ReadType(staticInstance).defId)
        f.Table(staticInstance, iface, slot, instanceImpl, attrs: staticBit)

        let caller = f.Fn("caller", params: [clsRef, staticInstanceRef])
        let mismatch = caller.Invoke(slot, caller.params[0], iface, caller.Value(f.int))
        let instanceAtStaticSlot = caller.Invoke(slot, caller.params[1], iface, caller.Value(f.int))
        let rtti = caller.Value(f.int)
        caller.body.AppendExpr(caller.entry, ExprKind.GET_RTTI_STATIC, [], result: rtti, payload: [UInt64(staticCls)])
        let staticAtInstanceSlot = caller.Invoke(staticSlot, rtti, iface, caller.Value(f.int), staticCall: true)
        caller.Exit(caller.entry)
        caller.Verify()
        @Expect(ArenaDevirtualization.RunOnPackage(f.pkg), 0)
        for (expr in [mismatch, instanceAtStaticSlot, staticAtInstanceSlot]) { @Expect(!caller.body.IsDeleted(expr)) }
        @Expect(caller.Count(ExprKind.CLASS_STATIC_CAST), 0)
        caller.Verify()
    }

    @TestCase
    func arrayListFoldsStartReadFromThisMyData(): Unit {
        let f = OptPackageFixture()
        let array = f.Nominal("Array", pkgName: "std.core", kind: TypeKind.TYPE_STRUCT)
        let list = f.Nominal("ArrayList", pkgName: "std.collection")
        f.Member(array, "start", f.int)
        f.Member(list, "myData", array)
        let fn = f.Fn("[]", params: [list], pkgName: "std.collection", owner: f.types.ReadType(list).defId)
        let address = fn.Value(ArenaOptRef(f.types, array))
        fn.body.AppendExpr(fn.entry, ExprKind.GET_ELEMENT_REF, [fn.params[0]], result: address, payload: [0u64])
        let data = fn.Value(array)
        fn.body.AppendExpr(fn.entry, ExprKind.LOAD, [address], result: data)
        let result = fn.Value(f.int)
        let field = fn.body.AppendExpr(fn.entry, ExprKind.FIELD, [data], result: result, payload: [0u64])
        let exit = fn.Exit(fn.entry, args: [result])
        fn.Verify()
        @Assert(ArenaSmallOpts(f.pkg).RunArrayListOpt(), 1)
        fn.Verify()
        @Expect(fn.body.IsDeleted(field))
        @Expect(fn.body.Operand(exit, 0), result)
        let constant = fn.body.ReadValue(result).defExpr
        @Expect(ArenaExprKind(fn.body.ReadExpr(constant).kind) == ExprKind.CONSTANT)
        @Expect(f.types.ReadConstant(fn.body.ReadValue(fn.body.Operand(constant, 0)).meta).bits, 0u64)
    }

    @TestCase
    func arrayLambdaReplacesPureConstantClosureWithValueInitialization(): Unit {
        let f = OptPackageFixture()
        let rawTy = f.Ty(TypeKind.TYPE_RAWARRAY, args: [f.int])
        let closureTy = f.Ty(TypeKind.TYPE_FUNC, args: [f.int, f.int])
        let helper = f.Decl("arrayInitByFunction", [rawTy, closureTy], rawTy, pkgName: "std.core")
        let fn = f.Fn("caller", params: [f.int])
        let raw = fn.Value(rawTy)
        fn.body.AppendExpr(fn.entry, ExprKind.RAW_ARRAY_ALLOCATE, fn.params, result: raw, payload: [UInt64(f.int)])
        let (lambda, child, closure, value) = ArrayIntegerLambda(f, fn, closureTy, 17u64)
        let old = fn.Value(rawTy)
        let apply = fn.Apply(fn.entry, helper, args: [raw, closure], result: old)
        let exit = fn.Exit(fn.entry, args: [old])
        fn.Verify()
        let pass = ArenaSmallOpts(f.pkg)
        @Assert(pass.RunArrayLambdaOpt(), 1)
        fn.Verify()
        @Expect(fn.body.IsDeleted(apply))
        @Expect(fn.body.Operand(exit, 0), raw)
        let replacement = fn.First(ExprKind.RAW_ARRAY_INIT_BY_VALUE)
        @Assert(replacement != ARENA_INVALID_ID)
        @Expect(fn.body.Operand(replacement, 0), raw)
        @Expect(fn.body.Operand(replacement, 1), fn.params[0])
        @Expect(fn.body.Operand(replacement, 2) != value)
        @Expect(!f.pkg.funcUses.contains(helper))
        @Expect(pass.RunDeadCodeElimination() >= 1)
        fn.Verify()
        @Expect(fn.body.IsDeleted(lambda))
        @Expect((fn.body.ReadGroup(child).flags & ARENA_GROUP_FLAG_DELETED) != 0)
    }

    private func ArrayIntegerLambda(f: OptPackageFixture, fn: OptBodyFixture, closureTy: ChirTypeId,
        bits: UInt64): (ExprId, GroupId, ValId, ValId) {
        let child = fn.body.CreateGroup()
        let block = fn.body.CreateBlock(child)
        fn.body.SetGroupEntry(child, block)
        let param = fn.body.CreateValue(ARENA_PARAMETER, f.int, meta: 0)
        let slot = fn.Value(ArenaOptRef(f.types, f.int))
        fn.body.SetGroupParameters(child, [param], returnValue: slot)
        fn.body.AppendExpr(block, ExprKind.ALLOCATE, [], result: slot, payload: [UInt64(f.int)])
        let value = fn.Value(f.int)
        fn.body.AppendExpr(block, ExprKind.CONSTANT, [ArenaOptLiteral(fn.body, f.int, LiteralKind.INT, bits: bits)],
            result: value)
        fn.body.AppendExpr(block, ExprKind.STORE, [value, slot])
        fn.Exit(block)
        let closure = fn.Value(closureTy)
        let lambda = fn.body.AppendExpr(fn.entry, ExprKind.LAMBDA, [], result: closure,
            payload: [UInt64(closureTy), optAbsent, optAbsent, 0u64, 0u64, optAbsent, optAbsent])
        fn.body.SetOwnedGroups(lambda, [child])
        (lambda, child, closure, value)
    }

    @TestCase
    func functionInliningPreservesFreshConstantArrayFill(): Unit {
        for ((enabled, escapes, expected) in [(true, false, 1i64), (true, true, 0i64), (false, false, 0i64)]) {
            let f = OptPackageFixture()
            let rawTy = ArenaOptRef(f.types, f.Ty(TypeKind.TYPE_RAWARRAY, args: [f.int]))
            let closureTy = f.Ty(TypeKind.TYPE_FUNC, args: [f.int, f.int])
            let helper = f.Fn("arrayInitByFunction", params: [rawTy, closureTy], ret: rawTy, pkgName: "std.core")
            let index = ArenaOptLiteral(helper.body, f.int, LiteralKind.INT)
            let item = helper.Value(f.int)
            helper.body.AppendExpr(helper.entry, ExprKind.APPLY, [helper.params[1], index], result: item,
                payload: [0u64, optAbsent, 0u64])
            helper.body.AppendExpr(helper.entry, ExprKind.INTRINSIC, [helper.params[0], index, item],
                result: helper.Value(f.unit), payload: [0u64, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.ARRAY_SET))])
            helper.Exit(helper.entry, args: [helper.params[0]])
            helper.Verify()

            let fn = f.Fn("caller", params: [f.int], ret: rawTy)
            let raw = fn.Value(rawTy)
            fn.body.AppendExpr(fn.entry, ExprKind.RAW_ARRAY_ALLOCATE, fn.params, result: raw,
                payload: [UInt64(f.int)])
            let (_, _, closure, _) = ArrayIntegerLambda(f, fn, closureTy, 0u64)
            if (escapes) {
                let consume = f.Decl("consume", [rawTy], f.unit)
                fn.Apply(fn.entry, consume, args: [raw])
            }
            let result = fn.Value(rawTy)
            fn.Apply(fn.entry, helper.id, args: [raw, closure], result: result)
            let exit = fn.Exit(fn.entry, args: [result])
            fn.Verify()

            ArenaFunctionInline(f.pkg, policy: ArenaInlinePolicy(arrayLambdaOpt: enabled)).RunOnPackage()
            @Expect(fn.Count(ExprKind.RAW_ARRAY_INIT_BY_VALUE), expected)
            if (expected != 0) { @Expect(fn.body.Operand(exit, 0), raw) }
            fn.Verify()
        }
    }

    @TestCase
    func arrayZeroInitializationRemovesUnusedZeroAndDebug(): Unit {
        let f = OptPackageFixture()
        let element = ArenaOptRef(f.types, f.Nominal("C"))
        let raw = ArenaOptRef(f.types, f.Ty(TypeKind.TYPE_RAWARRAY, args: [element]))
        let fn = f.Fn("run", ret: element)
        let length = ArenaOptLiteral(fn.body, f.int, LiteralKind.INT, bits: 1)
        let fresh = fn.Value(raw)
        fn.body.AppendExpr(fn.entry, ExprKind.RAW_ARRAY_ALLOCATE, [length], result: fresh, payload: [UInt64(element)])
        let zero = fn.Value(element)
        let intrinsic = fn.body.AppendExpr(fn.entry, ExprKind.INTRINSIC, [], result: zero,
            payload: [0u64, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.OBJECT_ZERO_VALUE))])
        let debug = fn.body.AppendExpr(fn.entry, ExprKind.DEBUGEXPR, [zero], payload: [optAbsent])
        let initialization = fn.body.AppendExpr(fn.entry, ExprKind.RAW_ARRAY_INIT_BY_VALUE,
            [fresh, length, zero], result: fn.Value(f.unit))
        let index = ArenaOptLiteral(fn.body, f.int, LiteralKind.INT)
        let read = fn.Value(element)
        fn.body.AppendExpr(fn.entry, ExprKind.INTRINSIC, [fresh, index], result: read,
            payload: [0u64, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.ARRAY_GET_UNCHECKED))])
        let slot = fn.Value(ArenaOptRef(f.types, element))
        fn.body.SetGroupParameters(fn.group, [], returnValue: slot)
        fn.body.AppendExpr(fn.entry, ExprKind.ALLOCATE, [], result: slot, payload: [UInt64(element)])
        fn.body.AppendExpr(fn.entry, ExprKind.STORE, [read, slot])
        fn.Exit(fn.entry)
        fn.Verify()
        @Expect(ArenaSmallOpts(f.pkg).RunArrayLambdaOpt(), 1)
        fn.Verify()
        @Expect(fn.body.IsDeleted(initialization) && fn.body.IsDeleted(debug) && fn.body.IsDeleted(intrinsic))
        let code = BCHIR()
        CHIR2BCHIR.CompilePackage(f.pkg.ToWirePackage(), code, BasicSourceManager())
        @Expect(RunBchir(code).kind, InterpreterValueKind.INULLPTR)
    }

    @TestCase
    func zeroInitEliminationDropsFreshValueAndGenericArrayFills(): Unit {
        let f = OptPackageFixture()
        let record = f.Nominal("Record", kind: TypeKind.TYPE_STRUCT)
        for (element in [f.int, record, f.Ty(TypeKind.TYPE_GENERIC)]) {
            let raw = ArenaOptRef(f.types, f.Ty(TypeKind.TYPE_RAWARRAY, args: [element]))
            let fn = f.Fn("run" + element.toString())
            let length = ArenaOptLiteral(fn.body, f.int, LiteralKind.INT, bits: 1)
            let fresh = fn.Value(raw)
            fn.body.AppendExpr(fn.entry, ExprKind.RAW_ARRAY_ALLOCATE, [length], result: fresh, payload: [UInt64(element)])
            let zero = fn.Value(element)
            let intrinsic = fn.body.AppendExpr(fn.entry, ExprKind.INTRINSIC, [], result: zero,
                payload: [0u64, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.OBJECT_ZERO_VALUE))])
            let initialization = fn.body.AppendExpr(fn.entry, ExprKind.RAW_ARRAY_INIT_BY_VALUE,
                [fresh, length, zero], result: fn.Value(f.unit))
            fn.Exit(fn.entry)
            fn.Verify()
            @Expect(ArenaSmallOpts(f.pkg).RunArrayLambdaOpt(), 1)
            @Expect(fn.body.IsDeleted(initialization) && fn.body.IsDeleted(intrinsic))
            @Expect(fn.Count(ExprKind.RAW_ARRAY_ALLOCATE), 1)
            fn.Verify()
        }
    }

    @TestCase
    func zeroInitEliminationPreservesWriteToParameterAndAliasedArray(): Unit {
        let f = OptPackageFixture()
        let cls = f.Nominal("C")
        let element = ArenaOptRef(f.types, cls)
        let raw = ArenaOptRef(f.types, f.Ty(TypeKind.TYPE_RAWARRAY, args: [element]))
        let fn = f.Fn("caller", params: [raw])
        let length = fn.Value(f.int)
        fn.body.AppendExpr(fn.entry, ExprKind.CONSTANT, [ArenaOptLiteral(fn.body, f.int, LiteralKind.INT, bits: 1)],
            result: length)
        let fresh = fn.Value(raw)
        fn.body.AppendExpr(fn.entry, ExprKind.RAW_ARRAY_ALLOCATE, [length], result: fresh, payload: [UInt64(element)])
        let item = fn.Value(element)
        fn.body.AppendExpr(fn.entry, ExprKind.ALLOCATE, [], result: item, payload: [UInt64(cls)])
        let alias = fn.Value(raw)
        fn.body.AppendExpr(fn.entry, ExprKind.RAW_ARRAY_LITERAL_INIT, [fresh, item], result: alias)
        let zero = fn.Value(element)
        fn.body.AppendExpr(fn.entry, ExprKind.INTRINSIC, [], result: zero,
            payload: [0u64, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.OBJECT_ZERO_VALUE))])
        for (array in [fn.params[0], alias, fresh]) {
            fn.body.AppendExpr(fn.entry, ExprKind.RAW_ARRAY_INIT_BY_VALUE, [array, length, zero],
                result: fn.Value(f.unit))
        }
        fn.Exit(fn.entry)
        fn.Verify()
        @Expect(ArenaSmallOpts(f.pkg).RunArrayLambdaOpt(), 0)
        @Expect(fn.Count(ExprKind.RAW_ARRAY_INIT_BY_VALUE), 3)
        fn.Verify()
    }

    @TestCase
    func getRefToArrayElemSkipsUnusedArrayGetAndPreservesBchirExecution(): Unit {
        let f = OptPackageFixture()
        let element = ArenaOptRef(f.types, f.Nominal("C"))
        let raw = ArenaOptRef(f.types, f.Ty(TypeKind.TYPE_RAWARRAY, args: [element]))
        let fn = f.Fn("run")
        let length = ArenaOptLiteral(fn.body, f.int, LiteralKind.INT, bits: 1)
        let index = ArenaOptLiteral(fn.body, f.int, LiteralKind.INT)
        let array = fn.Value(raw)
        fn.body.AppendExpr(fn.entry, ExprKind.RAW_ARRAY_ALLOCATE, [length], result: array, payload: [UInt64(element)])
        let read = fn.Value(element)
        let get = fn.body.AppendExpr(fn.entry, ExprKind.INTRINSIC, [array, index], result: read,
            payload: [0u64, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.ARRAY_GET_UNCHECKED))])
        fn.Exit(fn.entry)
        fn.Verify()
        @Assert(fn.body.ReadValue(read).userLen, 0u32)

        let before = BCHIR()
        CHIR2BCHIR.CompilePackage(f.pkg.ToWirePackage(), before, BasicSourceManager())
        @Assert(RunBchir(before).kind, InterpreterValueKind.IUNIT)

        @Expect(ArenaSmallOpts(f.pkg).RunGetRefToArrayElem(), 0)
        fn.Verify()
        let after = BCHIR()
        CHIR2BCHIR.CompilePackage(f.pkg.ToWirePackage(), after, BasicSourceManager())
        let afterKind = try {
            RunBchir(after).kind
        } catch (_: IllegalStateException) {
            InterpreterValueKind.IINVALID
        }
        @Expect(afterKind, InterpreterValueKind.IUNIT)
        @Assert(!fn.body.IsDeleted(get))
        @Expect(fn.body.WordAt(fn.body.Payload(get), 1), UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.ARRAY_GET_UNCHECKED)))
    }

    @TestCase
    func arrayElementRefLoadsFieldAtOriginalSnapshot(): Unit {
        let f = OptPackageFixture()
        let item = f.Nominal("Item", kind: TypeKind.TYPE_STRUCT)
        f.Member(item, "number", f.int)
        let raw = f.Ty(TypeKind.TYPE_RAWARRAY, args: [item])
        let fn = f.Fn("caller", params: [raw, f.int])
        let element = fn.Value(item)
        let get = fn.body.AppendExpr(fn.entry, ExprKind.INTRINSIC, fn.params, result: element,
            payload: [0u64, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.ARRAY_GET_UNCHECKED))])
        let sideEffect = fn.Apply(fn.entry, f.Decl("mutate", [raw], f.unit), args: [fn.params[0]])
        let number = fn.Value(f.int)
        fn.body.AppendExpr(fn.entry, ExprKind.FIELD, [element], result: number, payload: [0u64])
        let exit = fn.Exit(fn.entry, args: [number])
        fn.Verify()
        @Assert(ArenaSmallOpts(f.pkg).RunGetRefToArrayElem(), 1)
        fn.Verify()
        @Expect(fn.body.IsDeleted(get))
        let load = fn.body.ReadValue(fn.body.Operand(exit, 0)).defExpr
        @Expect(fn.body.ReadLink(load).next, sideEffect)
        let address = fn.body.Operand(load, 0)
        let (low, high) = fn.body.ValueAttributes(address)
        @Expect(ArenaOptAttr(low, high, Attribute.READONLY))
        let indexed = fn.body.ReadValue(fn.body.Operand(fn.body.ReadValue(address).defExpr, 0)).defExpr
        @Expect(fn.body.WordAt(fn.body.Payload(indexed), 1), UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.ARRAY_GET_REF_UNCHECKED)))
    }

    @TestCase
    func redundantFutureBypassesConstructorButKeepsTrySpawnEdges(): Unit {
        let f = OptPackageFixture()
        let future = f.Nominal("Future", pkgName: "std.core")
        let owner = f.types.ReadType(future).defId
        let closure = f.Ty(TypeKind.TYPE_FUNC, args: [f.int])
        let ctor = f.Decl("init", [future, closure], future, pkgName: "std.core", owner: owner,
            kind: FuncKind.CLASS_CONSTRUCTOR)
        let execute = f.Decl("executeClosure", [closure], f.unit, pkgName: "std.core", owner: owner)
        f.types.AddDefMethod(owner, execute)
        let fn = f.Fn("caller", params: [closure])
        let allocOk = fn.Block()
        let initOk = fn.Block()
        let spawnOk = fn.Block()
        let error = fn.Block()
        fn.body.SetCatchTypes(error, [f.int])
        let allocated = fn.Value(future)
        let alloc = fn.body.AppendExpr(fn.entry, ExprKind.TRY_ALLOCATE, [fn.Target(allocOk), fn.Target(error)],
            result: allocated, payload: [UInt64(future)])
        let updated = fn.Value(future)
        let construction = fn.body.AppendExpr(allocOk, ExprKind.TRY_APPLY,
            [fn.Ref(ctor), allocated, fn.params[0], fn.Target(initOk), fn.Target(error)], result: updated,
            payload: [0u64, optAbsent, 0u64])
        let spawnExpr = fn.body.AppendExpr(initOk, ExprKind.TRY_SPAWN,
            [updated, fn.Target(spawnOk), fn.Target(error)], payload: [optAbsent, optAbsent])
        fn.Exit(spawnOk)
        fn.Exit(error)
        fn.Verify()
        @Assert(ArenaSmallOpts(f.pkg).RunRedundantFutureOpt(), 1)
        fn.Verify()
        @Expect(fn.body.IsDeleted(alloc) && fn.body.IsDeleted(construction))
        @Expect(fn.body.Operand(spawnExpr, 0), fn.params[0])
        @Expect(fn.body.Operand(spawnExpr, 2), fn.Target(error))
        @Expect(fn.body.ReadBlock(error).predLen, 1u32)
        @Expect(fn.body.WordAt(fn.body.Payload(spawnExpr), 0), UInt64(execute))
        let (ownerId, use) = f.pkg.funcUses.get(execute).getOrThrow()[0]
        @Expect(ownerId, fn.id)
        @Expect(use, spawnExpr)
    }

    @TestCase
    func dceRemovesPureChainAndKeepsEffectfulInstruction(): Unit {
        let f = OptPackageFixture()
        let fn = f.Fn("caller")
        let value = fn.Value(f.int)
        let constant = fn.body.AppendExpr(fn.entry, ExprKind.CONSTANT,
            [ArenaOptLiteral(fn.body, f.int, LiteralKind.INT, bits: 12)], result: value)
        let unused = fn.body.AppendExpr(fn.entry, ExprKind.NEG, [value], result: fn.Value(f.int), payload: [0u64])
        let effect = fn.Apply(fn.entry, f.Decl("effect", [], f.unit))
        fn.Exit(fn.entry)
        fn.Verify()
        @Assert(ArenaSmallOpts(f.pkg).RunDeadCodeElimination(), 2)
        fn.Verify()
        @Expect(fn.body.IsDeleted(constant) && fn.body.IsDeleted(unused) && !fn.body.IsDeleted(effect))
    }

    @TestCase
    func removesUnreachableCycleAfterFoldingConstantBranch(): Unit {
        let f = OptPackageFixture()
        let fn = f.Fn("caller")
        let live = fn.Block()
        let dead = fn.Block()
        let moreDead = fn.Block()
        let condition = ArenaOptLiteral(fn.body, f.bool, LiteralKind.BOOL, bits: 1)
        fn.body.AppendExpr(fn.entry, ExprKind.BRANCH, [condition, fn.Target(live), fn.Target(dead)], payload: [0u64])
        fn.Exit(live)
        fn.Jump(dead, moreDead)
        fn.Jump(moreDead, dead)
        fn.Verify()
        @Expect(ArenaSmallOpts(f.pkg).RunRemoveUnreachableBlocks() >= 5)
        fn.Verify()
        @Expect(fn.body.ReadBlock(dead).group, ARENA_INVALID_ID)
        @Expect(fn.body.ReadBlock(moreDead).group, ARENA_INVALID_ID)
        @Expect(fn.body.ReadGroup(fn.group).blockLen, 2u32)
    }

    @TestCase
    func multiBranchFoldingNormalizesNegativeInt8SelectorWidth(): Unit {
        let f = OptPackageFixture()
        let pass = ArenaSmallOpts(f.pkg)
        for ((kind, selectorBits, caseBits) in [
            (TypeKind.TYPE_INT8, UInt64.Max, 0xffu64), (TypeKind.TYPE_UINT8, 0xffu64, UInt64.Max),
            (TypeKind.TYPE_INT16, UInt64.Max, 0xffffu64), (TypeKind.TYPE_UINT16, 0xffffu64, UInt64.Max),
            (TypeKind.TYPE_INT32, UInt64.Max, 0xffffffffu64), (TypeKind.TYPE_UINT32, 0xffffffffu64, UInt64.Max),
            (TypeKind.TYPE_INT64, UInt64.Max, UInt64.Max), (TypeKind.TYPE_UINT64, UInt64.Max, UInt64.Max)
        ]) {
            let fn = f.Fn("switch" + TypeKindIndex(kind).toString())
            let fallback = fn.Block()
            let matched = fn.Block()
            let selector = ArenaOptLiteral(fn.body, f.Ty(kind), LiteralKind.INT, bits: selectorBits)
            fn.body.AppendExpr(fn.entry, ExprKind.MULTIBRANCH, [selector, fn.Target(fallback), fn.Target(matched)],
                payload: [1u64, caseBits])
            fn.Exit(fallback)
            fn.Exit(matched)
            fn.Verify()
            @Assert(pass.RunRemoveUnreachableBlocks() > 0)
            fn.Verify()
            let jump = fn.body.ReadBlock(fn.entry).lastExpr
            @Expect(ArenaExprKind(fn.body.ReadExpr(jump).kind) == ExprKind.GOTO)
            @Expect(fn.body.Operand(jump, 0), fn.Target(matched))
            @Expect(fn.body.ReadBlock(fallback).group, ARENA_INVALID_ID)
        }
    }

    @TestCase
    func multiBranchFoldingMatchesUIntNativeAt32Bits(): Unit {
        CheckNativeSwitchFolding(TypeKind.TYPE_UINT_NATIVE, 32, true)
    }

    @TestCase
    func multiBranchFoldingUsesDefaultForUIntNativeAt64Bits(): Unit {
        CheckNativeSwitchFolding(TypeKind.TYPE_UINT_NATIVE, 64, false)
    }

    @TestCase
    func multiBranchFoldingUsesTargetWidthForIntNative(): Unit {
        CheckNativeSwitchFolding(TypeKind.TYPE_INT_NATIVE, 32, true)
        CheckNativeSwitchFolding(TypeKind.TYPE_INT_NATIVE, 64, false)
    }

    private func CheckNativeSwitchFolding(kind: TypeKind, pointerBits: UInt64, matches: Bool): Unit {
        let f = OptPackageFixture()
        let fn = f.Fn("nativeSwitch")
        let fallback = fn.Block()
        let matched = fn.Block()
        let selector = ArenaOptLiteral(fn.body, f.Ty(kind), LiteralKind.INT, bits: 0xffffffffu64)
        fn.body.AppendExpr(fn.entry, ExprKind.MULTIBRANCH, [selector, fn.Target(fallback), fn.Target(matched)],
            payload: [1u64, UInt64.Max])
        fn.Exit(fallback)
        fn.Exit(matched)
        fn.Verify()
        @Assert(ArenaSmallOpts(f.pkg).RunRemoveUnreachableBlocks(pointerBits: pointerBits) > 0)
        fn.Verify()
        let jump = fn.body.ReadBlock(fn.entry).lastExpr
        @Assert(ArenaExprKind(fn.body.ReadExpr(jump).kind) == ExprKind.GOTO)
        @Expect(fn.body.Operand(jump, 0), fn.Target(if (matches) { matched } else { fallback }))
        @Expect(fn.body.ReadBlock(if (matches) { fallback } else { matched }).group, ARENA_INVALID_ID)
    }

    @TestCase
    func constEvalSkipsEmptyPackageOnlyWhenDependencyOutputIsDiscarded(): Unit {
        let f = OptPackageFixture()
        let fn = f.Fn("empty")
        fn.Exit(fn.entry)
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        let discarded = ArrayList<BCHIR>()
        pass.RunOnPackage(f.pkg, discarded, initFuncs: Some([]), skipWhenEmpty: true)
        @Expect(discarded.isEmpty())
        let dependencies = ArrayList<BCHIR>()
        pass.RunOnPackage(f.pkg, dependencies, initFuncs: Some([]))
        @Expect(dependencies.size, 1)
    }

    @TestCase
    func constEvalEmptyExplicitScheduleWithConstGlobalPreservesDependencyMode(): Unit {
        let f = OptPackageFixture()
        let initializer = f.Fn("initValue", attrs: OptTestAttr(Attribute.CONST), kind: FuncKind.GLOBALVAR_INIT)
        let value = ArenaOptLiteral(initializer.body, f.int, LiteralKind.INT, bits: 17)
        let global = StoreConstEvalGlobal(f, initializer, "value", value)
        f.pkg.initFuncsForConstVar.add(initializer.id)
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        let discarded = ArrayList<BCHIR>()
        pass.RunOnPackage(f.pkg, discarded, initFuncs: Some([]), skipWhenEmpty: true)
        @Assert(discarded.isEmpty())
        @Expect(f.types.ReadGlobal(global).initializerKind, 2u8)
        let dependencies = ArrayList<BCHIR>()
        pass.RunOnPackage(f.pkg, dependencies, initFuncs: Some([]))
        @Assert(dependencies.size, 1)
        @Expect(!dependencies[0].GetGlobalVars().isEmpty())
        @Expect(f.types.ReadGlobal(global).initializerKind, 2u8)
        pass.RunOnPackage(f.pkg, discarded, initFuncs: Some([initializer.id]), skipWhenEmpty: true)
        let row = f.types.ReadGlobal(global)
        @Assert(row.initializerKind, 1u8)
        @Expect(f.types.ReadConstant(row.initializer).bits, 17u64)
    }

    @TestCase
    func constEvalNativeMultiBranchMatchesAt32Bits(): Unit {
        CheckConstEvalNativeSwitch(true, 11)
    }

    @TestCase
    func constEvalNativeMultiBranchUsesDefaultAt64Bits(): Unit {
        CheckConstEvalNativeSwitch(false, 22)
    }

    private func CheckConstEvalNativeSwitch(is32BitPointer: Bool, expected: UInt64): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        for (kind in [TypeKind.TYPE_UINT_NATIVE, TypeKind.TYPE_INT_NATIVE]) {
            // Exercise truncation on the case key and on the selector independently.
            for ((selectorBits, caseBits) in [(0xffffffffu64, UInt64.Max), (UInt64.Max, 0xffffffffu64)]) {
                let f = OptPackageFixture()
                let native = f.Ty(kind)
                let select = f.Fn("select", params: [native], ret: f.int, attrs: OptTestAttr(Attribute.CONST))
                let fallback = select.Block()
                let matched = select.Block()
                let slot = select.Value(ArenaOptRef(f.types, f.int))
                select.body.SetGroupParameters(select.group, select.params, returnValue: slot)
                select.body.AppendExpr(select.entry, ExprKind.ALLOCATE, [], result: slot, payload: [UInt64(f.int)])
                select.body.AppendExpr(select.entry, ExprKind.MULTIBRANCH,
                    [select.params[0], select.Target(fallback), select.Target(matched)], payload: [1u64, caseBits])
                for ((block, bits) in [(matched, 11u64), (fallback, 22u64)]) {
                    let value = ArenaOptLiteral(select.body, f.int, LiteralKind.INT, bits: bits)
                    select.body.AppendExpr(block, ExprKind.STORE, [value, slot])
                    select.Exit(block)
                }
                select.Verify()

                let initializer = f.Fn("initResult", attrs: OptTestAttr(Attribute.CONST), kind: FuncKind.GLOBALVAR_INIT)
                let input = ArenaOptLiteral(initializer.body, native, LiteralKind.INT, bits: selectorBits)
                let result = initializer.Value(f.int)
                initializer.Apply(initializer.entry, select.id, args: [input], result: result)
                let global = StoreConstEvalGlobal(f, initializer, "result", result)
                ArenaConstEval(diag, is32BitPointer: is32BitPointer).RunOnPackage(f.pkg, ArrayList<BCHIR>(),
                    initFuncs: Some([initializer.id]), skipWhenEmpty: true)
                let row = f.types.ReadGlobal(global)
                @Assert(row.initializerKind, 1u8)
                @Expect(f.types.ReadConstant(row.initializer).bits, expected)
            }
        }
        @Expect(diag.GetErrorCount(), 0)
    }

    @TestCase
    func constEvalSchedulesNativeMultiBranchInitializerAtTargetWidth(): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        for (is32BitPointer in [true, false]) {
            let f = OptPackageFixture()
            let root = f.Fn("packageInit")
            let fallback = root.Block()
            let matched = root.Block()
            f.types.SetPackageInitFuncIds(root.id, ARENA_INVALID_ID)
            let selector = ArenaOptLiteral(root.body, f.Ty(TypeKind.TYPE_UINT_NATIVE), LiteralKind.INT,
                bits: 0xffffffffu64)
            root.body.AppendExpr(root.entry, ExprKind.MULTIBRANCH, [selector, root.Target(fallback), root.Target(matched)],
                payload: [1u64, UInt64.Max])
            for ((block, name, bits) in [(matched, "matched", 11u64), (fallback, "fallback", 22u64)]) {
                let initializer = f.Fn(name + "Init", attrs: OptTestAttr(Attribute.CONST), kind: FuncKind.GLOBALVAR_INIT)
                let value = ArenaOptLiteral(initializer.body, f.int, LiteralKind.INT, bits: bits)
                StoreConstEvalGlobal(f, initializer, name, value)
                root.Apply(block, initializer.id)
                root.Exit(block)
            }
            root.Verify()
            ArenaConstEval(diag, is32BitPointer: is32BitPointer).RunOnPackage(f.pkg, ArrayList<BCHIR>(),
                skipWhenEmpty: true)
            @Expect(f.types.ReadGlobal(f.pkg.globals[0]).initializerKind, if (is32BitPointer) { 1u8 } else { 2u8 })
            @Expect(f.types.ReadGlobal(f.pkg.globals[1]).initializerKind, if (is32BitPointer) { 2u8 } else { 1u8 })
        }
        @Expect(diag.GetErrorCount(), 0)
    }

    @TestCase
    func constEvalNativeMultiBranchKeepsFirstNormalizedKey(): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let cases = [2u64, 0xffffffffu64, UInt64.Max]
        for ((is32BitPointer, selectorBits, expected) in [(true, 0xffffffffu64, 11u64), (false, UInt64.Max, 22u64)]) {
            let f = OptPackageFixture()
            let native = f.Ty(TypeKind.TYPE_UINT_NATIVE)
            let select = f.Fn("select", params: [native], ret: f.int, attrs: OptTestAttr(Attribute.CONST))
            let fallback = select.Block()
            let first = select.Block()
            let second = select.Block()
            let slot = select.Value(ArenaOptRef(f.types, f.int))
            select.body.SetGroupParameters(select.group, select.params, returnValue: slot)
            select.body.AppendExpr(select.entry, ExprKind.ALLOCATE, [], result: slot, payload: [UInt64(f.int)])
            select.body.AppendExpr(select.entry, ExprKind.MULTIBRANCH,
                [select.params[0], select.Target(fallback), select.Target(first), select.Target(second)], payload: cases)
            for ((block, bits) in [(fallback, 33u64), (first, 11u64), (second, 22u64)]) {
                let value = ArenaOptLiteral(select.body, f.int, LiteralKind.INT, bits: bits)
                select.body.AppendExpr(block, ExprKind.STORE, [value, slot])
                select.Exit(block)
            }
            select.Verify()

            let root = f.Fn("packageInit")
            let defaultInit = root.Block()
            let firstInit = root.Block()
            let secondInit = root.Block()
            f.types.SetPackageInitFuncIds(root.id, ARENA_INVALID_ID)
            let selector = ArenaOptLiteral(root.body, native, LiteralKind.INT, bits: selectorBits)
            root.body.AppendExpr(root.entry, ExprKind.MULTIBRANCH,
                [selector, root.Target(defaultInit), root.Target(firstInit), root.Target(secondInit)], payload: cases)
            for ((block, name) in [(defaultInit, "fallback"), (firstInit, "first"), (secondInit, "second")]) {
                let initializer = f.Fn(name + "Init", attrs: OptTestAttr(Attribute.CONST), kind: FuncKind.GLOBALVAR_INIT)
                let input = ArenaOptLiteral(initializer.body, native, LiteralKind.INT, bits: selectorBits)
                let result = initializer.Value(f.int)
                initializer.Apply(initializer.entry, select.id, args: [input], result: result)
                StoreConstEvalGlobal(f, initializer, name, result)
                root.Apply(block, initializer.id)
                root.Exit(block)
            }
            root.Verify()

            // Scheduling chooses which global is initialized. The bytecode chooses its value.
            ArenaConstEval(diag, is32BitPointer: is32BitPointer).RunOnPackage(f.pkg, ArrayList<BCHIR>())
            let selected = if (is32BitPointer) { 1 } else { 2 }
            for (i in 0..f.pkg.globals.size) {
                let row = f.types.ReadGlobal(f.pkg.globals[i])
                if (i == selected) {
                    @Assert(row.initializerKind, 1u8)
                    @Expect(f.types.ReadConstant(row.initializer).bits, expected)
                } else {
                    @Expect(row.initializerKind, 2u8)
                }
            }
        }
        @Expect(diag.GetErrorCount(), 0)
    }

    @TestCase
    func interpreterNativeIntegersUseTargetWidth(): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let signed = 0xffffffffi64
        let unsigned = BCHIRCellFromUInt64(UInt64.Max)
        for (is32BitPointer in [true, false]) {
            let expectedSigned = if (is32BitPointer) { -1i64 } else { signed }
            let expectedUnsigned = if (is32BitPointer) { 0xffffffffu64 } else { UInt64.Max }
            @Expect(NormalizeIntegerForKind(InterpreterValueKind.IINTNAT, signed, is32BitPointer: is32BitPointer),
                expectedSigned)
            @Expect(BCHIRUInt64FromCell(NormalizeIntegerForKind(InterpreterValueKind.IUINTNAT, unsigned,
                is32BitPointer: is32BitPointer)), expectedUnsigned)
            @Expect(IValUtils.PrimitiveIntNat(signed, is32BitPointer: is32BitPointer).GetInt(), expectedSigned)
            @Expect(BCHIRUInt64FromCell(IValUtils.PrimitiveUIntNat(unsigned, is32BitPointer: is32BitPointer).GetInt()),
                expectedUnsigned)
            for ((op, raw, expected) in [(OpCode.INTNAT, signed, expectedSigned),
                (OpCode.UINTNAT, unsigned, BCHIRCellFromUInt64(expectedUnsigned))]) {
                let bchir = BCHIR()
                let code = bchir.GetLinkedByteCode()
                code.PushOp(op)
                code.Push8Bytes(raw)
                code.PushOp(OpCode.EXIT)
                let result = BCHIRInterpreter(bchir, diag, is32BitPointer: is32BitPointer).Run()
                if (let ISuccess(value) <- result) {
                    @Expect(value.GetInt(), expected)
                } else {
                    @Assert(false)
                }
                let initializer = BCHIRDefinition()
                initializer.PushOp(op)
                initializer.Push8Bytes(raw)
                bchir.AddGlobalVar("native", initializer)
                let linker = BCHIRLinker(is32BitPointer: is32BitPointer)
                let globals = linker.RunForConstEval(ArrayList<BCHIR>([bchir]))
                @Expect(globals[linker.GetGVARId("native")].GetInt(), expected)
            }
        }
        @Expect(diag.GetErrorCount(), 0)
    }

    @TestCase
    func interpreterNativeArithmeticUsesTargetWidth(): Unit {
        let nativeSigned = TypeKindIndex(TypeKind.TYPE_INT_NATIVE)
        let nativeUnsigned = TypeKindIndex(TypeKind.TYPE_UINT_NATIVE)
        let throwing = OverflowStrategyIndex(OverflowStrategy.THROWING)
        let plain = OverflowStrategyIndex(OverflowStrategy.NA)
        for ((literal, kind, raw, is32BitPointer, overflow) in [
            (OpCode.INTNAT, nativeSigned, -2147483648i64, true, true),
            (OpCode.INTNAT, nativeSigned, -2147483648i64, false, false),
            (OpCode.INT8, TypeKindIndex(TypeKind.TYPE_INT8), Int64(Int8.Min), false, true),
            (OpCode.INT16, TypeKindIndex(TypeKind.TYPE_INT16), Int64(Int16.Min), false, true),
            (OpCode.INT32, TypeKindIndex(TypeKind.TYPE_INT32), Int64(Int32.Min), false, true),
            (OpCode.INT64, TypeKindIndex(TypeKind.TYPE_INT64), Int64.Min, false, true),
            (OpCode.INTNAT, nativeSigned, Int64.Min, false, true),
            (OpCode.UINTNAT, nativeUnsigned, 0i64, false, false),
            (OpCode.UINTNAT, nativeUnsigned, -1i64, false, true)
        ]) {
            for (op in [OpCode.UN_NEG_EXC, OpCode.UN_NEG]) {
                let diag = BasicDiagnosticEngine()
                diag.SetSourceManager(BasicSourceManager())
                diag.DisableDiagnose()
                let args = if (op == OpCode.UN_NEG_EXC) { [kind, throwing, 0] } else { [kind, throwing] }
                let result = try {
                    RunIntegerOp([(literal, raw)], op, args, diag, is32BitPointer: is32BitPointer)
                } catch (_: OverflowException) {
                    INotRun
                }
                match (result) {
                    case ISuccess(value) =>
                        @Expect(overflow, false)
                        if (!overflow) { @Expect(value.GetInt(), -raw) }
                    case IException(_) => @Expect(overflow, true)
                    case _ => @Expect(false)
                }
                let diagnostics = diag.GetStoredDiags()
                @Expect(diagnostics.size, if (overflow) { 1 } else { 0 })
                for (error in diagnostics) {
                    @Expect(error.subDiags.size, 1)
                    for (note in error.subDiags) { @Expect(note.subDiagMessage, "OverflowException") }
                }
            }
        }

        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        for ((literal, kind) in [(OpCode.UINTNAT, TypeKind.TYPE_UINT_NATIVE), (OpCode.UINT64, TypeKind.TYPE_UINT64)]) {
            let typeCell = TypeKindIndex(kind)
            let max = (literal, BCHIRCellFromUInt64(UInt64.Max))
            let shift = RunIntegerOp([max, (OpCode.INT64, 1)], OpCode.BIN_RSHIFT,
                [typeCell, plain, TypeKindIndex(TypeKind.TYPE_INT64)], diag)
            if (let ISuccess(value) <- shift) { @Expect(value.GetInt(), 0x7fff_ffff_ffff_ffffi64) }
            else { @Expect(false) }
            let greater = RunIntegerOp([max, (literal, 0)], OpCode.BIN_GT, [typeCell, plain], diag)
            if (let ISuccess(value) <- greater) { @Expect(value.GetBool(), true) }
            else { @Expect(false) }
            for (floatKind in [TypeKind.TYPE_FLOAT32, TypeKind.TYPE_FLOAT64]) {
                let cast = RunIntegerOp([(literal, Int64.Min)], OpCode.TYPECAST,
                    [typeCell, TypeKindIndex(floatKind), plain], diag)
                if (let ISuccess(value) <- cast) { @Expect(value.GetFloat(), 9223372036854775808.0) }
                else { @Expect(false) }
            }
        }
        @Expect(diag.GetErrorCount(), 0)
    }

    private func RunIntegerOp(operands: Array<(OpCode, Int64)>, op: OpCode, args: Array<Int64>,
        diag: BasicDiagnosticEngine, is32BitPointer!: Bool = false): IResult {
        let bchir = BCHIR()
        let code = bchir.GetLinkedByteCode()
        for ((literal, raw) in operands) {
            code.PushOp(literal)
            if (BCHIRIsWideIntegerOp(literal)) { code.Push8Bytes(raw) }
            else { code.PushCell(raw) }
        }
        code.PushOp(op)
        for (arg in args) { code.PushCell(arg) }
        code.PushOp(OpCode.EXIT)
        return BCHIRInterpreter(bchir, diag, is32BitPointer: is32BitPointer).Run()
    }

    private func StoreConstEvalGlobal(f: OptPackageFixture, initializer: OptBodyFixture, name: String,
        value: ValId): GlobalId {
        var row = GlobalSlot()
        row.name = f.types.strings.Intern(name)
        row.sourceName = row.name
        row.packageName = f.types.strings.Intern(f.pkg.name)
        row.typeId = ArenaOptRef(f.types, f.int)
        row.attrBits = OptTestAttr(Attribute.CONST)
        row.initializerKind = 2
        row.initializer = initializer.id
        let global = f.types.AddGlobal(row)
        f.pkg.globals.add(global)
        let target = initializer.body.CreateValue(ARENA_GLOBAL, row.typeId, meta: global)
        initializer.body.AppendExpr(initializer.entry, ExprKind.STORE, [value, target])
        initializer.Exit(initializer.entry)
        initializer.Verify()
        return global
    }

    @TestCase
    func cfgMutationAfterWireImportClearsStaleWirePredecessorOrder(): Unit {
        let f = OptPackageFixture()
        let external = f.Decl("mayThrow", [], f.unit)
        let callee = f.Fn("callee")
        callee.Apply(callee.entry, external)
        callee.Apply(callee.entry, external)
        callee.Exit(callee.entry)
        callee.Verify()

        let caller = f.Fn("caller")
        let expand = caller.Block()
        let other = caller.Block()
        let done = caller.Block()
        let handler = caller.Block()
        caller.body.SetCatchTypes(handler, [f.int])
        let condition = ArenaOptLiteral(caller.body, f.bool, LiteralKind.BOOL, bits: 1)
        caller.body.AppendExpr(caller.entry, ExprKind.BRANCH,
            [condition, caller.Target(expand), caller.Target(other)], payload: [0u64])
        for ((block, target) in [(expand, callee.id), (other, external)]) {
            caller.body.AppendExpr(block, ExprKind.TRY_APPLY,
                [caller.Ref(target), caller.Target(done), caller.Target(handler)], payload: [0u64, optAbsent, 0u64])
        }
        caller.Exit(done)
        caller.Exit(handler)
        caller.Verify()
        let key = (UInt64(caller.id) << 32) | UInt64(handler)
        f.pkg.wireMetadata.predecessorOrder[key] =
            [caller.body.Predecessor(handler, 1), caller.body.Predecessor(handler, 0)]
        let bytes = OptWireBytes(f.pkg)

        for (runInline in [true, false]) {
            let imported = ChirArenaPackage.BuildFromWirePackage(ChirArenaDeserializer.Deserialize(bytes))
            let body = imported.GetBody(caller.id).getOrThrow()
            @Assert(imported.wireMetadata.predecessorOrder.contains(key))
            if (runInline) {
                @Expect(ArenaFunctionInline(imported).RunOnPackage(), 1)
                @Expect(body.ReadBlock(handler).predLen, 3u32)
            } else {
                @Expect(ArenaSmallOpts(imported).RunRemoveUnreachableBlocks() > 0)
                @Expect(body.ReadBlock(handler).predLen, 1u32)
            }
            @Expect(!imported.wireMetadata.predecessorOrder.contains(key))
            let roundtrip = ChirArenaDeserializer.Deserialize(OptWireBytes(imported))
            let output = roundtrip.functions[Int64(caller.id)]
            output.Freeze(verify: true)
            let pads = ArrayList<BlockId>()
            for (block in 0..output.BlockCount()) {
                if ((output.ReadBlock(block).flags & ARENA_LANDING_PAD) != 0) { pads.add(block) }
            }
            @Assert(pads.size, 1)
            @Expect(output.ReadBlock(pads[0]).predLen, if (runInline) { 3u32 } else { 1u32 })
        }
    }

    @TestCase
    func unitUnifyReusesOneEntryConstantAndKeepsCalls(): Unit {
        let f = OptPackageFixture()
        let fn = f.Fn("caller")
        let external = f.Decl("sideEffect", [], f.unit)
        let a = fn.Value(f.unit)
        let b = fn.Value(f.unit)
        let first = fn.Apply(fn.entry, external, result: a)
        let second = fn.Apply(fn.entry, external, result: b)
        let rtti = fn.Value(f.unit)
        fn.body.AppendExpr(fn.entry, ExprKind.GET_RTTI_STATIC, [], result: rtti, payload: [UInt64(f.int)])
        let use = fn.body.AppendExpr(fn.entry, ExprKind.TUPLE, [a, b, rtti],
            result: fn.Value(f.Ty(TypeKind.TYPE_TUPLE, args: [f.unit, f.unit, f.unit])))
        fn.Exit(fn.entry)
        fn.Verify()
        @Assert(ArenaSmallOpts(f.pkg).RunUnitUnify(), 2)
        fn.Verify()
        let value = fn.body.Operand(use, 0)
        @Expect(fn.body.Operand(use, 1), value)
        @Expect(fn.body.Operand(use, 2), rtti)
        @Expect(fn.body.ReadValue(value).defExpr, fn.body.ReadBlock(fn.entry).firstExpr)
        @Expect(!fn.body.IsDeleted(first) && !fn.body.IsDeleted(second))
    }

    @TestCase
    func unitToVoidUpdatesSignatureReturnSlotAndDirectCall(): Unit {
        let f = OptPackageFixture()
        let callee = f.Fn("globalInit", kind: FuncKind.GLOBALVAR_INIT)
        let slot = callee.Value(ArenaOptRef(f.types, f.unit))
        callee.body.SetGroupParameters(callee.group, [], returnValue: slot)
        let allocation = callee.body.AppendExpr(callee.entry, ExprKind.ALLOCATE, [], result: slot,
            payload: [UInt64(f.unit)])
        callee.body.AppendExpr(callee.entry, ExprKind.STORE, [ArenaOptLiteral(callee.body, f.unit, LiteralKind.UNIT), slot])
        callee.Exit(callee.entry)
        callee.Verify()
        let fn = f.Fn("caller")
        let result = fn.Value(f.unit)
        let call = fn.Apply(fn.entry, callee.id, result: result)
        let exit = fn.Exit(fn.entry, args: [result])
        fn.Verify()
        @Assert(ArenaSmallOpts(f.pkg).RunUnit2Void(), 1)
        fn.Verify()
        callee.Verify()
        let signature = f.types.ReadFunction(callee.id).signature
        @Expect(ArenaOptKind(f.types, f.types.TypeArgument(signature, 0), TypeKind.TYPE_VOID))
        @Expect(fn.body.ReadValue(fn.body.Operand(call, 0)).typeId, signature)
        @Expect(fn.body.Operand(exit, 0) != result)
        @Expect(callee.body.IsDeleted(allocation))
        @Expect(callee.body.ReadGroup(callee.group).returnValue, ARENA_INVALID_ID)
    }

    @TestCase
    func cancelBoxRoundTripPreservesUnboxedValue(): Unit {
        let f = OptPackageFixture()
        let fn = f.Fn("caller", params: [f.int])
        let boxed = fn.Value(f.Ty(TypeKind.TYPE_BOXTYPE, args: [f.int]))
        let box = fn.body.AppendExpr(fn.entry, ExprKind.BOX, fn.params, result: boxed)
        let result = fn.Value(f.int)
        let unbox = fn.body.AppendExpr(fn.entry, ExprKind.UNBOX_TO_VALUE, [boxed], result: result)
        let exit = fn.Exit(fn.entry, args: [result])
        fn.Verify()
        @Assert(ArenaSmallOpts(f.pkg).RunBoxOpt(), 1)
        fn.Verify()
        @Expect(fn.body.IsDeleted(box) && fn.body.IsDeleted(unbox))
        @Expect(fn.body.Operand(exit, 0), fn.params[0])
    }

    @TestCase
    func boxOptRetainsSharedBoxesAndTypeMismatches(): Unit {
        let f = OptPackageFixture()
        let fn = f.Fn("caller", params: [f.int])
        let boxTy = f.Ty(TypeKind.TYPE_BOXTYPE, args: [f.int])
        let shared = fn.Value(boxTy)
        let sharedBox = fn.body.AppendExpr(fn.entry, ExprKind.BOX, fn.params, result: shared)
        let first = fn.body.AppendExpr(fn.entry, ExprKind.UNBOX_TO_VALUE, [shared], result: fn.Value(f.int))
        let second = fn.body.AppendExpr(fn.entry, ExprKind.UNBOX_TO_VALUE, [shared], result: fn.Value(f.int))
        let other = fn.Value(boxTy)
        let otherBox = fn.body.AppendExpr(fn.entry, ExprKind.BOX, fn.params, result: other)
        let mismatch = fn.body.AppendExpr(fn.entry, ExprKind.UNBOX_TO_VALUE, [other], result: fn.Value(f.bool))
        fn.Exit(fn.entry)

        @Expect(ArenaSmallOpts(f.pkg).RunBoxOpt(), 0)
        for (expr in [sharedBox, first, second, otherBox, mismatch]) { @Expect(!fn.body.IsDeleted(expr)) }
        fn.Verify()
    }

    @TestCase
    func mergesLocatedBlocksAndBypassesSharedTrampolines(): Unit {
        let f = OptPackageFixture()
        let fn = f.Fn("caller", params: [f.bool])
        let body = fn.body
        let pivot = fn.Block()
        let trampoline = fn.Block()
        let loop = fn.Block()
        let exit = fn.Block()
        let loc = body.EncodeLocation(DebugLocation("merge.cj", 1, Position(2, 1), Position(2, 4)))
        for (block in [pivot, trampoline]) {
            body.SetValueMetadata(fn.Target(block), ARENA_INVALID_ID, 0, 0, loc: loc)
        }
        let tag = CHIRFB_ANNOTATION_SKIP_CHECK
        body.SetValueAnnotations(fn.Target(trampoline), [ArenaAnnotationSlot(tag, 1)])
        fn.Jump(fn.entry, pivot)
        // Both occurrences of the entry branch and the loop's conditional edge reach the trampoline.
        let branch = body.AppendExpr(pivot, ExprKind.BRANCH,
            [fn.params[0], fn.Target(trampoline), fn.Target(trampoline)], payload: [0u64])
        let loopBranch = body.AppendExpr(loop, ExprKind.BRANCH,
            [fn.params[0], fn.Target(trampoline), fn.Target(loop)], payload: [0u64])
        fn.Jump(trampoline, exit)
        fn.Exit(exit)
        fn.Verify()

        let pass = ArenaSmallOpts(f.pkg)
        @Expect(pass.RunMergeBlocks(), 2)
        @Expect(body.ReadLink(branch).parent, fn.entry)
        @Expect(body.ReadBlock(pivot).group, ARENA_INVALID_ID)
        @Expect(body.ReadBlock(trampoline).group, ARENA_INVALID_ID)
        @Expect(body.Operand(branch, 1), fn.Target(exit))
        @Expect(body.Operand(branch, 2), fn.Target(exit))
        @Expect(body.Operand(loopBranch, 1), fn.Target(exit))
        @Expect(body.Operand(loopBranch, 2), fn.Target(loop))
        @Expect(body.ReadBlock(exit).predLen, 2u32)
        @Expect(body.ReadBlock(exit).loc, loc)
        @Expect(ArenaAnnotationBits(body, body.ExprAnnotations(branch), tag, 0), 1u64)
        @Expect(pass.RunMergeBlocks(), 0)
        fn.Verify()
    }

    @TestCase
    func removesRedundantSharedReturns(): Unit {
        let f = OptPackageFixture()
        let fn = f.Fn("caller", params: [f.bool])
        let left = fn.Block()
        let right = fn.Block()
        let exit = fn.Block()
        fn.body.AppendExpr(fn.entry, ExprKind.BRANCH, [fn.params[0], fn.Target(left), fn.Target(right)], payload: [0u64])
        fn.Jump(left, exit)
        fn.Jump(right, exit)
        fn.Exit(exit)
        fn.Verify()
        let pass = ArenaSmallOpts(f.pkg)
        @Expect(pass.RunRedundantReturnRemoval(), 2)
        fn.Verify()
        @Expect(fn.Count(ExprKind.GOTO), 0)
        @Expect(pass.RunRemoveUnreachableBlocks() >= 2)
        fn.Verify()
        @Expect(fn.body.ReadBlock(exit).group, ARENA_INVALID_ID)
    }

    @TestCase
    func uselessFunctionPeelsPrivateChainAndKeepsPackageRoots(): Unit {
        let f = OptPackageFixture()
        let attrs = OptTestAttr(Attribute.PRIVATE)
        let top = f.Fn("caller", attrs: attrs)
        let leaf = f.Fn("leaf", attrs: attrs)
        let root = f.Fn("packageInit", attrs: attrs)
        f.types.SetPackageInitFuncIds(root.id, ARENA_INVALID_ID)
        top.Apply(top.entry, leaf.id)
        for (fn in [top, leaf, root]) { fn.Exit(fn.entry); fn.Verify() }
        @Expect(ArenaSmallOpts(f.pkg).RunUselessFuncElimination(), 2)
        @Expect(!f.pkg.HasBody(top.id) && !f.pkg.HasBody(leaf.id))
        @Expect(f.pkg.HasBody(root.id))
        @Expect(!f.types.ReadFunction(leaf.id).defined)
        @Expect(!f.pkg.funcUses.contains(leaf.id))
        root.Verify()
    }

    @TestCase
    func effectMapMergesAndFlattensCyclesWithoutSelfDependency(): Unit {
        let map = ArenaOptEffectMap()
        map.Record(0, 1)
        let other = ArenaOptEffectMap()
        other.Record(1, 2)
        other.Record(2, 0)
        map.Merge(other)
        let affected = map.AffectedBy(0)
        @Expect(affected.size, 2)
        @Expect(affected.contains(1u32) && affected.contains(2u32))
        @Expect(map.AffectedBy(3).isEmpty())
    }

    @TestCase
    func interpreterUnaryHonorsOverflowStrategyAndBitNotAtInt64Min(): Unit {
        let sat = OverflowStrategyIndex(OverflowStrategy.SATURATING)
        let wrap = OverflowStrategyIndex(OverflowStrategy.WRAPPING)
        let plain = OverflowStrategyIndex(OverflowStrategy.NA)
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())

        // Saturating signed negation of Int8.Min -> 127 (not wrapped -128)
        let sat8 = RunIntegerOp([(OpCode.INT8, Int64(Int8.Min))], OpCode.UN_NEG,
            [TypeKindIndex(TypeKind.TYPE_INT8), sat], diag)
        if (let ISuccess(v) <- sat8) { @Expect(v.GetInt(), 127i64) } else { @Expect(false) }

        // Saturating unsigned negation of UInt8(1) -> 0 (not wrapped 255)
        let satU8 = RunIntegerOp([(OpCode.UINT8, 1i64)], OpCode.UN_NEG,
            [TypeKindIndex(TypeKind.TYPE_UINT8), sat], diag)
        if (let ISuccess(v) <- satU8) { @Expect(v.GetInt(), 0i64) } else { @Expect(false) }

        // Saturating unsigned negation of UInt64(1) -> 0 (not UInt64.Max)
        let satU64 = RunIntegerOp([(OpCode.UINT64, 1i64)], OpCode.UN_NEG,
            [TypeKindIndex(TypeKind.TYPE_UINT64), sat], diag)
        if (let ISuccess(v) <- satU64) { @Expect(v.GetInt(), 0i64) } else { @Expect(false) }

        // Saturating signed negation of Int64.Min -> Int64.Max (must not throw host OverflowException)
        let sat64 = RunIntegerOp([(OpCode.INT64, Int64.Min)], OpCode.UN_NEG,
            [TypeKindIndex(TypeKind.TYPE_INT64), sat], diag)
        if (let ISuccess(v) <- sat64) { @Expect(v.GetInt(), Int64.Max) } else { @Expect(false) }

        // Wrapping signed negation of Int64.Min -> Int64.Min (must not throw host OverflowException)
        let wrap64 = RunIntegerOp([(OpCode.INT64, Int64.Min)], OpCode.UN_NEG,
            [TypeKindIndex(TypeKind.TYPE_INT64), wrap], diag)
        if (let ISuccess(v) <- wrap64) { @Expect(v.GetInt(), Int64.Min) } else { @Expect(false) }

        // Bitwise NOT of Int64.Min -> Int64.Max (must not throw host OverflowException)
        let not64 = RunIntegerOp([(OpCode.INT64, Int64.Min)], OpCode.UN_BITNOT,
            [TypeKindIndex(TypeKind.TYPE_INT64), plain], diag)
        if (let ISuccess(v) <- not64) { @Expect(v.GetInt(), Int64.Max) } else { @Expect(false) }

        @Expect(diag.GetErrorCount(), 0)
    }
}
