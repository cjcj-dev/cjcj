package cjcj::chir.opt

import cjcj::chir.*
import std.collection.*
import cjcj::mangle.{MANGLE_CANGJIE_PREFIX as CcManglePrefix, MANGLE_FUNC_PARAM_TYPE_PREFIX as CcParamManglePrefix, MANGLE_GLOBAL_VARIABLE_INIT_PREFIX as CcGlobalInitPrefix, MANGLE_VOID_TY_SUFFIX as CcVoidMangleSuffix, MangleName as CcMangleName}

// Zero-capture, non-generic closure environments are shared through one
// package-internal global (see AllocateEnv). Kept as a single switch so the
// optimization can be disabled in one place.
private let ccShareZeroCaptureEnvs = true

extend ArenaClosureConversionPass {
    func RewriteLambdaUses(body: ChirFuncArena, value: ValId, sig: ChirTypeId, fn: ValId, def: DefId,
        generics: Array<ChirTypeId>, captures: Array<ValId>, selfEnv: ValId, inside: HashSet<GroupId>,
        instantiated: Array<ChirTypeId>, liftCaptures: Bool): Unit {
        for (user in Users(body, value)) {
            if (body.IsDeleted(user)) { continue }
            let kind = ArenaKind(body, user)
            if (kind == ExprKind.GET_INSTANTIATE_VALUE) {
                let result = body.ReadExpr(user).result
                RewriteLambdaUses(body, result, ValueType(body, result), fn, def, generics, captures, selfEnv, inside,
                    Ids(body, ArenaSpan.Unpack(Word(body, user, 0))), liftCaptures)
                body.RemoveExpr(user)
                continue
            }
            let block = body.ReadLink(user).parent
            let recursive = inside.contains(body.ReadBlock(block).group)
            let direct = DirectCall(kind) && body.Operand(user, 0) == value
            let instArgs = if (direct && instantiated.size == 0) { Ids(body, ArenaSpan.Unpack(Word(body, user, 0))) }
                else { instantiated }
            let args = InstantiateTail(generics, instArgs)
            if (kind == ExprKind.DEBUGEXPR && def == ARENA_INVALID_ID) {
                ReplaceOperands(body, user, value, fn)
                continue
            }
            var escape = false
            for (i in (if (direct) { 1u32 } else { 0u32 })..body.FirstSuccessor(user)) {
                if (body.Operand(user, i) == value) { escape = true }
            }
            let env = if (selfEnv == ARENA_INVALID_ID && !escape || def == ARENA_INVALID_ID) { ARENA_INVALID_ID }
                else if (recursive && selfEnv != ARENA_INVALID_ID) { selfEnv }
                else { AllocateEnv(body, user, def, args, captures, types.ReadType(sig).modal) }
            if (escape) {
                let closure = if (env == ARENA_INVALID_ID) { fn } else { ClosureView(body, user, env, sig) }
                ReplaceOperands(body, user, value, closure, start: if (direct) { 1u32 } else { 0u32 })
            }
            if (direct) {
                let target = if (liftCaptures) { AppendArrays([fn], captures) }
                    else if (selfEnv == ARENA_INVALID_ID) { [fn] }
                    else { [fn, env] }
                let (thisType, superCall) = (Word(body, user, 1), Word(body, user, 2))
                Rewrite(body, user, kind, AppendArrays(target, Operands(body, user, start: 1)),
                    [body.StoreIds(args).Pack(), thisType, superCall])
            }
        }
    }

    func AllocateEnv(body: ChirFuncArena, user: ExprId, def: DefId, args: Array<ChirTypeId>,
        captures: Array<ValId>, mode: UInt8): ValId {
        let ty = ClassType(def, args, mode: mode)
        let block = body.ReadLink(user).parent
        if (captures.size == 0 && args.size == 0 && mode == 0 && CanShareEnv(body, def)) {
            let global = EnvSingleton(def, ty)
            let storage = body.CreateValue(ARENA_GLOBAL, types.ReadGlobal(global).typeId, meta: global)
            return Insert(body, block, user, ExprKind.LOAD, [storage], ty: Ref(ty))
        }
        return PopulateEnv(body, block, user, ty, captures)
    }

    // An environment without captured fields or type arguments is immutable and its
    // exact class (and TypeInfo) is fixed at compile time, so all uses may share one
    // instance. The instance is still built by an ordinary ALLOCATE (codegen writes the
    // TypeInfo header and the callable method slots) in an INTERNAL initializer that the
    // package initializer runs right after its once-flag store, i.e. before imported,
    // annotation or file initializers can create a closure. The global holding it has an
    // initializer function, so codegen emits it like a user global with a function
    // initializer (zero-initialized, tagged with its GC type metadata).
    // Fail closed: imported, const-evaluated or initializer hosts (which run once anyway),
    // debug/incremental/CJMP builds and packages without a recognizable package
    // initializer keep the per-use ALLOCATE.
    private func CanShareEnv(body: ChirFuncArena, def: DefId): Bool {
        if (!ccShareZeroCaptureEnvs || def == ARENA_INVALID_ID) { return false }
        let defRow = types.ReadDefinition(def)
        if (defRow.genericParams.len != 0) { return false }
        let host = body.FunctionId()
        let row = types.ReadFunction(host)
        if (ArenaHasAttr((row.attrBits, row.attrHigh), Attribute.CONST) || pkg.srcCodeImportedFuncs.contains(host) ||
            pkg.initFuncsForConstVar.contains(host) || host == pkg.initFunc ||
            row.kind == UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT))) {
            return false
        }
        if (let Some(ok) <- envSingletonProbe) { return ok }
        let ok = if (!opts.enableCompileDebug && !opts.enIncrementalCompilation && opts.commonPartCjos.isEmpty() &&
            (let Some(_) <- EnvSingletonInitSite())) { true } else { false }
        envSingletonProbe = Some(ok)
        return ok
    }

    // The expression right after `$has_applied_pkg_init_func = true` in the package initializer.
    private func EnvSingletonInitSite(): Option<(ChirFuncArena, BlockId, ExprId)> {
        let initFn = pkg.initFunc
        if (initFn == ARENA_INVALID_ID) { return None }
        let packageInit = pkg.GetBody(initFn) ?? return None
        for (expr in 0..packageInit.ExprCount()) {
            if (packageInit.IsDeleted(expr) || ArenaKind(packageInit, expr) != ExprKind.STORE) { continue }
            let location = packageInit.Operand(expr, 1)
            if (ArenaValueTag(location) != ARENA_GLOBAL) { continue }
            let flag = types.ReadGlobal(packageInit.ReadValue(location).meta)
            if (Name(flag.sourceName) != GV_PKG_INIT_ONCE_FLAG) { continue }
            let link = packageInit.ReadLink(expr)
            if (link.next == ARENA_INVALID_ID) { return None }
            return Some((packageInit, link.parent, link.next))
        }
        return None
    }

    private func EnvSingleton(def: DefId, ty: ChirTypeId): GlobalId {
        if (let Some(existing) <- envSingletons.get(ty)) { return existing }
        let name = StripGlobal(Name(types.ReadDefinition(def).name)) + "$singleton$P" + PackageSymbolTag()
        var row = GlobalSlot()
        row.name = types.strings.Intern("@" + name)
        row.sourceName = types.strings.Intern(name)
        row.linkageName = types.strings.Intern("")
        row.packageName = packageName
        row.typeId = Ref(Ref(ty))
        row.attrBits = ArenaAttr(Attribute.READONLY) | ArenaAttr(Attribute.COMPILER_ADD) |
            ArenaAttr(Attribute.NO_REFLECT_INFO)
        row.linkage = UInt8(LinkageToInt(Linkage.INTERNAL))
        let id = types.AddGlobal(row)
        pkg.globals.add(id)
        envSingletons[ty] = id
        envSingletonOrder.add((ty, id))
        return id
    }

    func EmitEnvSingletonInitializer(): Unit {
        if (envSingletonOrder.isEmpty()) { return }
        let (packageInit, block, before) = EnvSingletonInitSite() ??
            throw IllegalStateException("closure environment singletons need a package initializer")
        let name = "zero_capture_closure_envs$P" + PackageSymbolTag()
        let symbol = CcManglePrefix + CcGlobalInitPrefix + CcMangleName("default") + CcMangleName("0." + name) +
            CcParamManglePrefix + CcVoidMangleSuffix
        var fnRow = FuncSlot()
        fnRow.name = types.strings.Intern("@" + symbol)
        fnRow.sourceName = types.strings.Intern(symbol)
        fnRow.linkageName = types.strings.Intern("")
        fnRow.packageName = packageName
        fnRow.signature = FunctionType([], ArenaPrimitive(types, TypeKind.TYPE_VOID))
        fnRow.defined = true
        fnRow.kind = UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT))
        fnRow.attrBits = ArenaAttr(Attribute.NO_INLINE) | ArenaAttr(Attribute.NO_REFLECT_INFO) |
            ArenaAttr(Attribute.COMPILER_ADD)
        fnRow.linkage = UInt8(LinkageToInt(Linkage.INTERNAL))
        let initFn = types.AddFunction(fnRow)
        ArenaSetFunctionLinkage(pkg, initFn, fnRow.linkage)
        let (body, entry, _) = ArenaCreateFunctionBody(pkg, initFn)
        for ((ty, global) in envSingletonOrder) {
            let env = body.CreateValue(ARENA_LOCAL, Ref(ty))
            body.AppendExpr(entry, ExprKind.ALLOCATE, [], result: env, payload: [UInt64(ty)])
            var row = types.ReadGlobal(global)
            let storage = body.CreateValue(ARENA_GLOBAL, row.typeId, meta: global)
            body.AppendExpr(entry, ExprKind.STORE, [env, storage], result: body.CreateValue(ARENA_LOCAL, unit))
            row.initializerKind = 2
            row.initializer = initFn
            types.SetGlobal(global, row)
        }
        body.AppendExpr(entry, ExprKind.EXIT, [])
        pkg.AddFunctionBody(initFn, body)
        EnsureUnfrozen(packageInit)
        RecordChange(types.ReadFunction(pkg.initFunc))
        ArenaEmitCall(packageInit, block, initFn, [], before: before)
        pkg.MarkGlobalUsesDirty()
    }

    func PopulateEnv(body: ChirFuncArena, block: BlockId, before: ExprId, ty: ChirTypeId, fields: Array<ValId>): ValId {
        let env = Insert(body, block, before, ExprKind.ALLOCATE, [], ty: Ref(ty), payload: [UInt64(ty)])
        for (i in 0..fields.size) {
            Insert(body, block, before, ExprKind.STORE_ELEMENT_REF, [fields[i], env], payload: [UInt64(i)])
        }
        return env
    }

    func ClosureView(body: ChirFuncArena, user: ExprId, env: ValId, sig: ChirTypeId): ValId {
        let block = body.ReadLink(user).parent
        let expected = ConvertType(sig)
        return Adapt(body, block, user, env, expected)
    }
}
