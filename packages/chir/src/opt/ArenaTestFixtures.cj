package cjcj::chir.opt

@When[test]
import cjcj::chir.*

@When[test]
protected class OptBodyFixture {
    protected let body: ChirFuncArena
    protected let id: FuncId
    protected let group: GroupId
    protected let entry: BlockId
    protected let params: Array<ValId>

    protected init(pkg: ChirArenaPackage, id: FuncId, paramTypes: Array<ChirTypeId>) {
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

    protected func Value(typeId: ChirTypeId): ValId { body.CreateValue(ARENA_LOCAL, typeId) }
    protected func Block(): BlockId { body.CreateBlock(group) }
    protected func Target(block: BlockId): ValId { body.ReadBlock(block).value }
    protected func Exit(block: BlockId, args!: Array<ValId> = []): ExprId { body.AppendExpr(block, ExprKind.EXIT, args) }
    protected func Jump(from: BlockId, to: BlockId): ExprId { body.AppendExpr(from, ExprKind.GOTO, [Target(to)]) }
    protected func Ref(id: FuncId): ValId { body.CreateValue(ARENA_FUNCTION, body.Types().ReadFunction(id).signature, meta: id) }

    protected func Apply(block: BlockId, fn: FuncId, args!: Array<ValId> = [], result!: ValId = ARENA_INVALID_ID,
        generics!: Array<ChirTypeId> = []): ExprId {
        body.AppendExpr(block, ExprKind.APPLY, [Ref(fn)].concat(args), result: result,
            payload: [body.StoreIds(generics).Pack(), UInt64(ARENA_INVALID_ID), 0u64])
    }

    protected func Invoke(fn: FuncId, obj: ValId, receiver: ChirTypeId, result: ValId, staticCall!: Bool = false): ExprId {
        let kind = if (staticCall) { ExprKind.INVOKESTATIC } else { ExprKind.INVOKE }
        body.AppendExpr(entry, kind, [Ref(fn), obj], result: result, payload: [0u64, UInt64(receiver), 0u64, 1u64, 0u64])
    }

    protected func Count(kind: ExprKind): Int64 {
        var count = 0i64
        for (expr in 0..body.ExprCount()) {
            if (!body.IsDeleted(expr) && ArenaExprKind(body.ReadExpr(expr).kind) == kind) { count++ }
        }
        return count
    }

    protected func First(kind: ExprKind): ExprId {
        for (expr in 0..body.ExprCount()) {
            if (!body.IsDeleted(expr) && ArenaExprKind(body.ReadExpr(expr).kind) == kind) { return expr }
        }
        return ARENA_INVALID_ID
    }

    protected func Verify(): Unit { body.Freeze(verify: true) }
}

@When[test]
private func OptFixtureType(types: ChirTypeArena, kind: TypeKind, args!: Array<ChirTypeId> = [],
    def!: DefId = ARENA_INVALID_ID): ChirTypeId {
    var row = TypeSlot()
    row.kind = UInt8(TypeKindIndex(kind))
    row.defId = def
    if (kind == TypeKind.TYPE_RAWARRAY) { row.auxBits = 1 }
    return types.InternType(row, args)
}

@When[test]
protected class OptPackageFixture {
    protected let types: ChirTypeArena
    protected let pkg: ChirArenaPackage
    protected let unit: ChirTypeId
    protected let int: ChirTypeId
    protected let bool: ChirTypeId

    protected init(pkgName!: String = "arenaopt") {
        let arena = ChirTypeArena()
        types = arena
        pkg = ChirArenaPackage(arena, name: pkgName)
        unit = OptFixtureType(arena, TypeKind.TYPE_UNIT)
        int = OptFixtureType(arena, TypeKind.TYPE_INT64)
        bool = OptFixtureType(arena, TypeKind.TYPE_BOOLEAN)
    }

    protected func Ty(kind: TypeKind, args!: Array<ChirTypeId> = [], def!: DefId = ARENA_INVALID_ID): ChirTypeId {
        OptFixtureType(types, kind, args: args, def: def)
    }

    protected func Decl(name: String, params: Array<ChirTypeId>, ret: ChirTypeId, pkgName!: String = "arenaopt",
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

    protected func Fn(name: String, params!: Array<ChirTypeId> = [], ret!: ChirTypeId = ARENA_INVALID_ID,
        pkgName!: String = "arenaopt", owner!: DefId = ARENA_INVALID_ID, attrs!: UInt64 = 0,
        kind!: FuncKind = FuncKind.DEFAULT, generics!: Array<ChirTypeId> = []): OptBodyFixture {
        let finalRet = if (ret == ARENA_INVALID_ID) { unit } else { ret }
        OptBodyFixture(pkg, Decl(name, params, finalRet, pkgName: pkgName, owner: owner, attrs: attrs, kind: kind,
            defined: true, generics: generics), params)
    }

    protected func Nominal(name: String, pkgName!: String = "arenaopt", kind!: TypeKind = TypeKind.TYPE_CLASS,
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

    protected func Table(owner: ChirTypeId, parent: ChirTypeId, slot: FuncId, implementation: FuncId,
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

    protected func Member(owner: ChirTypeId, name: String, typeId: ChirTypeId): Unit {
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

@When[test]
protected func CleanupType(types: ChirTypeArena, kind: TypeKind, args!: Array<ChirTypeId> = []): ChirTypeId {
    var row = TypeSlot()
    row.kind = UInt8(TypeKindIndex(kind))
    return types.InternType(row, args)
}

@When[test]
protected class CleanupFixture {
    protected let types = ChirTypeArena()
    protected let pkg: ChirArenaPackage
    protected let nothing: ChirTypeId
    protected let unit: ChirTypeId
    protected let boolean: ChirTypeId
    protected let never: FuncId

    protected init() {
        pkg = ChirArenaPackage(types)
        nothing = CleanupType(types, TypeKind.TYPE_NOTHING)
        unit = CleanupType(types, TypeKind.TYPE_UNIT)
        boolean = CleanupType(types, TypeKind.TYPE_BOOLEAN)
        var fn = FuncSlot()
        fn.signature = CleanupType(types, TypeKind.TYPE_FUNC, args: [nothing])
        never = types.AddFunction(fn)
    }

    protected func Body(): ChirFuncArena {
        var fn = FuncSlot()
        fn.defined = true
        fn.signature = CleanupType(types, TypeKind.TYPE_FUNC, args: [unit])
        let id = types.AddFunction(fn)
        let body = ChirFuncArena(types, functionId: id)
        let group = body.CreateGroup()
        body.SetRootGroup(group)
        body.SetGroupEntry(group, body.CreateBlock(group))
        pkg.AddFunctionBody(id, body)
        return body
    }

    protected func Call(body: ChirFuncArena, block: BlockId, successors!: Array<ValId> = []): ExprId {
        let fn = body.CreateValue(ARENA_FUNCTION, types.ReadFunction(never).signature, meta: never)
        return body.AppendExpr(block, if (successors.isEmpty()) { ExprKind.APPLY } else { ExprKind.TRY_APPLY },
            [fn].concat(successors), result: body.CreateValue(ARENA_LOCAL, nothing),
            payload: [0u64, UInt64(ARENA_INVALID_ID), 0u64])
    }

    protected func BranchOnNot(body: ChirFuncArena, source!: SourceExpr = SourceExpr.OTHER): Unit {
        let yes = body.CreateBlock(body.RootGroup())
        let no = body.CreateBlock(body.RootGroup())
        let cond = body.CreateValue(ARENA_LOCAL, boolean)
        body.AppendExpr(0, ExprKind.NOT, [ArenaOptLiteral(body, boolean, LiteralKind.BOOL)], result: cond, payload: [0u64])
        body.AppendExpr(0, ExprKind.BRANCH, [cond, body.ReadBlock(yes).value, body.ReadBlock(no).value],
            payload: [UInt64(SourceExprIndex(source))])
        body.AppendExpr(yes, ExprKind.EXIT, [])
        Call(body, no)
        body.AppendExpr(no, ExprKind.EXIT, [])
    }

    protected func Verify(): Unit {
        for (id in 0..types.FunctionCount()) {
            if (let Some(body) <- pkg.GetBody(id)) { ChirArenaVerifier.Verify(body) }
        }
    }
}
