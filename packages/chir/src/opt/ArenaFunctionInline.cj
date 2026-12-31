package cjcj::chir.opt

import cjcj::chir.*
import cjcj::basic.OptRemarks
import std.collection.*
import std.sort.sort
import cjcj::option.{OptimizationLevel, enumIndex}

protected func ArenaOptRef(types: ChirTypeArena, base: ChirTypeId): ChirTypeId {
    var row = TypeSlot()
    row.kind = UInt8(TypeKindIndex(TypeKind.TYPE_REFTYPE))
    return types.ResolveOptType(row, [base])
}

protected func ArenaOptLiteral(body: ChirFuncArena, typeId: ChirTypeId, kind: LiteralKind, bits!: UInt64 = 0): ValId {
    let types = (body.Types() as ChirTypeArena).getOrThrow()
    var row = ConstSlot()
    row.typeId = typeId
    row.kind = UInt8(LiteralKindIndex(kind))
    row.bits = bits
    return body.CreateValue(ARENA_LITERAL, typeId, meta: types.InternConstant(row))
}

func ArenaOptFunctionNamed(types: ChirTypeReader, fn: FuncSlot, packageName: String,
    ownerName: String, name: String): Bool {
    if (fn.sourceName == ARENA_INVALID_ID || fn.packageName == ARENA_INVALID_ID ||
        types.ReadString(fn.sourceName) != name || types.ReadString(fn.packageName) != packageName) { return false }
    if (fn.owner == ARENA_INVALID_ID) { return ownerName.isEmpty() }
    let owner = types.ReadDefinition(fn.owner)
    return owner.sourceName != ARENA_INVALID_ID && types.ReadString(owner.sourceName) == ownerName
}

private func ArenaSetFuncAttr(types: ChirTypeArena, id: FuncId, attr: Attribute): Unit {
    var row = types.ReadFunction(id)
    let index = AttributeIndex(attr)
    let mask = 1u64 << UInt64(index % 64)
    if (index < 64) {
        if ((row.attrBits & mask) != 0) { return }
        row.attrBits |= mask
    } else {
        if ((row.attrHigh & mask) != 0) { return }
        row.attrHigh |= mask
    }
    types.SetFunction(id, row)
}

private func ArenaIsConstructorFunc(types: ChirTypeReader, fn: FuncSlot): Bool {
    return !IsStaticInitFunc(types, fn) &&
        (fn.kind == UInt8(FuncKindIndex(FuncKind.CLASS_CONSTRUCTOR)) ||
        fn.kind == UInt8(FuncKindIndex(FuncKind.STRUCT_CONSTRUCTOR)) ||
        fn.kind == UInt8(FuncKindIndex(FuncKind.PRIMAL_CLASS_CONSTRUCTOR)) ||
        fn.kind == UInt8(FuncKindIndex(FuncKind.PRIMAL_STRUCT_CONSTRUCTOR))) &&
        !ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.STATIC)
}

func ArenaIsGenericOrThisType(types: ChirTypeReader, id: ChirTypeId): Bool {
    if (id == ARENA_INVALID_ID) { return false }
    let row = types.ReadType(id)
    if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC)) ||
        row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_THIS))) { return true }
    for (i in 0..row.argLen) {
        if (ArenaIsGenericOrThisType(types, types.TypeArgument(id, i))) { return true }
    }
    return false
}

func ArenaIsScalarType(types: ChirTypeReader, id: ChirTypeId): Bool {
    if (id == ARENA_INVALID_ID) { return false }
    let kind = ArenaWireTypeKind(types.ReadType(id).kind)
    let idx = TypeKindIndex(kind)
    return (idx >= TypeKindIndex(TypeKind.TYPE_INT8) && idx <= TypeKindIndex(TypeKind.TYPE_FLOAT64)) ||
        kind == TypeKind.TYPE_BOOLEAN || kind == TypeKind.TYPE_RUNE
}

public struct ArenaInlinePolicy {
    public let optimizationLevel: OptimizationLevel
    public let arrayLambdaOpt: Bool
    public let dedupThrowHelpers: Bool
    // A negative value selects the deterministic level-based default.
    public let fuelBudget: Int64
    // `fuel` is kept as a short spelling for integrations that expose policy
    // knobs directly to users.
    public let fuel: Int64
    // CHIR has no serialized ALWAYS_INLINE attribute. Feature wiring can
    // supply forced inline requests here without allocating declaration metadata.
    public let alwaysInline: Array<FuncId>
    // Profile-guided hot functions (from PGO/AutoFDO). Calls to or hot loop
    // calls inside these functions receive priority and boosted inline budgets.
    public let hotFuncs: Array<FuncId>
    public let hotThresholdScale: Int64

    public init(optimizationLevel!: OptimizationLevel = OptimizationLevel.O2, alwaysInline!: Array<FuncId> = [],
        arrayLambdaOpt!: Bool = false, dedupThrowHelpers!: Bool = true,
        fuelBudget!: Int64 = -1, fuel!: Int64 = -1,
        hotFuncs!: Array<FuncId> = [], hotThresholdScale!: Int64 = 1) {
        this.optimizationLevel = optimizationLevel
        this.alwaysInline = alwaysInline
        this.arrayLambdaOpt = arrayLambdaOpt
        this.dedupThrowHelpers = dedupThrowHelpers
        this.fuelBudget = fuelBudget
        this.fuel = fuel
        this.hotFuncs = hotFuncs
        this.hotThresholdScale = hotThresholdScale
    }

    public func CallerFuel(): Int64 {
        let selected = if (fuelBudget >= 0) { fuelBudget } else { fuel }
        if (selected >= 0) { return selected }
        ArenaInlineFuelFor(optimizationLevel)
    }
}

// Type arguments are interned before their parent, and neither their IDs nor the kind changes.
private func ArenaInlineConcreteTypes(types: ChirTypeArena): Array<Bool> {
    let concrete = Array<Bool>(Int64(types.TypeCount()), repeat: false)
    for (i in 0..concrete.size) {
        let id = UInt32(i)
        let row = types.ReadType(id)
        if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_THIS)) ||
            row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))) { continue }
        concrete[i] = true
        for (j in 0..row.argLen) {
            if (!concrete[Int64(types.TypeArgument(id, j))]) {
                concrete[i] = false
                break
            }
        }
    }
    return concrete
}

private let LOOP_INLINE_PRIORITY = 1_000_000i64
private let PROFILE_HOT_INLINE_PRIORITY = 2_000_000i64

public class ArenaFunctionInline {
    private let pkg: ChirArenaPackage
    private let policy: ArenaInlinePolicy
    private let forced: HashSet<FuncId>
    private let profileHot: HashSet<FuncId>
    private let hotScale: Int64
    private let frozen: HashSet<FuncId>
    private let effects = ArenaOptEffectMap()
    private let concreteTypes: Array<Bool>
    private let graph: ArenaCallGraph
    private let jobs: Int64
    private let arrayInitUnit: ChirTypeId
    private let throwHelperCache = HashMap<String, FuncId>()
    private let fallbackByCaller: Array<ArrayList<ArenaInlineFallback>>

    public init(pkg: ChirArenaPackage, policy!: ArenaInlinePolicy = ArenaInlinePolicy(), jobs!: Int64 = 1) {
        this.pkg = pkg
        this.policy = policy
        this.jobs = jobs
        forced = HashSet<FuncId>(policy.alwaysInline)
        profileHot = HashSet<FuncId>(policy.hotFuncs)
        hotScale = max(1i64, min(policy.hotThresholdScale, 4i64))
        frozen = HashSet<FuncId>(pkg.srcCodeImportedFuncs)
        for (id in pkg.localFrozenFuncs) { frozen.add(id) }
        arrayInitUnit = if (policy.arrayLambdaOpt) {
            ArenaSmallOptType(pkg.typeArena, TypeKind.TYPE_UNIT)
        } else { ARENA_INVALID_ID }
        concreteTypes = ArenaInlineConcreteTypes(pkg.typeArena)
        graph = ArenaCallGraph(pkg, directOnly: true, jobs: jobs)
        fallbackByCaller = Array<ArrayList<ArenaInlineFallback>>(Int64(pkg.typeArena.FunctionCount()),
            { _ => ArrayList<ArenaInlineFallback>() })
    }

    public func GetEffectMap(): ArenaOptEffectMap { effects }

    // Entries are ordered by stable arena IDs, so parallel workers cannot
    // change the order seen by opt-remarks consumers.
    public func GetFallbackDiagnostics(): ArrayList<ArenaInlineFallback> {
        let out = ArrayList<ArenaInlineFallback>()
        for (entries in fallbackByCaller) { for (entry in entries) { out.add(entry) } }
        sort(out, by: { a: ArenaInlineFallback, b: ArenaInlineFallback =>
            if (a.caller != b.caller) { a.caller.compare(b.caller) }
            else if (a.callee != b.callee) { a.callee.compare(b.callee) }
            else if (a.site != b.site) { a.site.compare(b.site) }
            else { ArenaInlineFallbackReasonIndex(a.reason).compare(ArenaInlineFallbackReasonIndex(b.reason)) }
        })
        out
    }

    public func GetFallbacks(): ArrayList<ArenaInlineFallback> { GetFallbackDiagnostics() }

    public func RunOnPackage(): Int64 {
        let types = pkg.typeArena
        for (entries in fallbackByCaller) { entries.clear() }
        let bodies = pkg.SnapshotBodies()
        let preserve = Array<Bool>(Int64(types.FunctionCount()), repeat: false)
        types.WithReadOnlyTypes({ =>
            ArenaForEachFunction(pkg, jobs, { id, body =>
                preserve[Int64(id)] = HasThrowBoundary(id, body)
            })
        })
        for (i in 0..preserve.size) {
            if (preserve[i]) { ArenaSetFuncAttr(types, UInt32(i), Attribute.NO_INLINE) }
        }

        let finished = Array<Bool>(preserve.size, repeat: false)
        let allowTransitive = enumIndex(policy.optimizationLevel) >= enumIndex(OptimizationLevel.O2)
        let hasCaller = Array<Bool>(preserve.size, repeat: false)
        var changed = 0i64
        let positions = Array<Int64>(preserve.size, repeat: -1)
        for (wave in InlineWaves(hasCaller)) {
            let ids = ArrayList<FuncId>()
            for (component in wave) {
                for (id in component) {
                    if (Int64(id) < bodies.size && bodies[Int64(id)].isSome()) { ids.add(id) }
                }
            }
            sort(ids)
            let results = Array<Int64>(ids.size, repeat: 0)
            let outlines = Array<Option<ArrayList<(BlockId, Array<ExprId>, ArrayList<ValId>)>>>(ids.size, repeat: None)
            let width = min(jobs, ids.size)
            let localEffects = Array<ArenaOptEffectMap>(width, { _ => ArenaOptEffectMap() })
            let visit = { index: Int64, local: ArenaOptEffectMap =>
                let id = ids[index]
                let body = bodies[Int64(id)].getOrThrow()
                let caller = types.ReadFunction(id)
                if (caller.kind == UInt8(FuncKindIndex(FuncKind.ANNOFACTORY_FUNC)) ||
                    (caller.sourceName != ARENA_INVALID_ID && types.ReadString(caller.sourceName) == "$toAny")) {
                    return
                }
                var budgetCount = 0i64
                var expr = 0u32
                var transitive = 0i64
                let fuel = ArenaInlineFuelController(policy.CallerFuel())
                for (depth in 0..3) {
                    let end = body.ExprCount()
                    if (expr == end) { break }
                    let candidates = InlineCandidates(body, expr, end, fuel, bodies, finished)
                    expr = end
                    for ((current, priority) in candidates) {
                        if (body.IsDeleted(current)) { continue }
                        if (depth != 0 && (transitive >= 32 ||
                            !CanRevisit(body, current, finished, allowTransitive))) { continue }
                        let (didInline, counted) = TryInlineInternal(body, current, budgetCount, false,
                            hot: priority >= LOOP_INLINE_PRIORITY, localEffects: Some(local),
                            waveBodies: Some(bodies), fuel: Some(fuel),
                            fallbacks: Some(fallbackByCaller[Int64(id)]))
                        if (didInline) {
                            fuel.Invalidate(id)
                            results[index]++
                            if (counted) { budgetCount++ }
                            if (depth != 0) { transitive++ }
                        }
                    }
                }
                if (hasCaller[Int64(id)] && graph.IsDirectRecursive(id) && allowTransitive &&
                    enumIndex(policy.optimizationLevel) < enumIndex(OptimizationLevel.Os) &&
                    !frozen.contains(id) && caller.signature != ARENA_INVALID_ID && !Blacklisted(types, caller)) {
                    results[index] += ArenaInlineRecursiveBaseCase(body, caller)
                }
                outlines[index] = FindThrowConstructions(id, body)
                if (results[index] != 0 && outlines[index].isNone()) {
                    body.Freeze(verify: ChirArenaVerifier.ShouldVerifyByDefault())
                    body.Unfreeze()
                }
            }
            if (width == 0) { continue }
            // Different SCCs at this depth only depend on finished waves.
            // Within a cycle InlinePriority reads the current callee size, so
            // preserve the old ascending function order inside each component.
            for (i in 0..ids.size) { positions[Int64(ids[i])] = i }
            ArenaRunSlotWorkers(wave.size, width, { w =>
                { k: Int64 =>
                    let component = wave[k]
                    if (component.size > 1) { sort(component) }
                    for (id in component) {
                        let i = positions[Int64(id)]
                        if (i >= 0) { visit(i, localEffects[w]) }
                    }
                }
            })
            for (local in localEffects) { effects.Merge(local) }
            for (i in 0..ids.size) {
                let id = ids[i]
                let body = bodies[Int64(id)].getOrThrow()
                if (let Some(plans) <- outlines[i]) {
                    for ((block, suffix, captures) in plans) {
                        OutlineThrowConstruction(id, body, block, suffix, captures)
                    }
                    body.Freeze(verify: ChirArenaVerifier.ShouldVerifyByDefault())
                    body.Unfreeze()
                }
                if (results[i] != 0 || outlines[i].isSome()) {
                    if (!preserve[Int64(id)] && HasThrowBoundary(id, body)) {
                        ArenaSetFuncAttr(types, id, Attribute.NO_INLINE)
                    }
                    ArenaOptClearWirePredecessors(pkg, body)
                }
                if (allowTransitive && PreserveSharedCallbackBody(id, body)) {
                    ArenaSetFuncAttr(types, id, Attribute.NO_INLINE)
                }
                changed += results[i]
                finished[Int64(id)] = true
            }
        }
        if (changed != 0) { pkg.MarkGlobalUsesDirty() }
        return changed
    }

    // LLVM decides whether to inline before lowering managed reads and GC
    // statepoints. Duplicating large bodies with several field callbacks also
    // duplicates their barriers and live roots, with no direct callback to bind.
    private func PreserveSharedCallbackBody(id: FuncId, body: ChirFuncArena): Bool {
        if (graph.DirectCallCount(id) < 2 || body.ExprCount() <= 96 || forced.contains(id) ||
            frozen.contains(id) || FitsInlineSize(body, 96, countDebug: false)) { return false }
        var callbacks = 0
        for (expr in 0..body.ExprCount()) {
            if (body.IsDeleted(expr) || ArenaKind(body, expr) != ExprKind.APPLY) { continue }
            let callee = body.Operand(expr, 0)
            if (ArenaValueTag(callee) != ARENA_LOCAL) { continue }
            let load = body.ReadValue(callee).defExpr
            if (load == ARENA_INVALID_ID || ArenaKind(body, load) != ExprKind.LOAD) { continue }
            let field = body.ReadValue(body.Operand(load, 0)).defExpr
            if (field != ARENA_INVALID_ID && ArenaKind(body, field) == ExprKind.GET_ELEMENT_REF) {
                callbacks++
                if (callbacks == 2) { return true }
            }
        }
        return false
    }

    private func InlineWaves(hasCaller: Array<Bool>): ArrayList<ArrayList<Array<FuncId>>> {
        let levels = Array<Int64>(hasCaller.size, repeat: -1)
        let waves = ArrayList<ArrayList<Array<FuncId>>>()
        for (component in graph.DirectBottomUpSCCs()) {
            var level = 0i64
            for (id in component) {
                for (callee in graph.Callees(id)) {
                    let i = Int64(callee)
                    // A self edge can keep an otherwise unused body alive.
                    // Only expand recursion with a direct caller outside its SCC.
                    if (levels[i] >= 0) { hasCaller[i] = true }
                    level = max(level, levels[i] + 1)
                }
            }
            // All external callees already have a level. Edges within this SCC still have -1.
            for (id in component) { levels[Int64(id)] = level }
            if (level == waves.size) { waves.add(ArrayList<Array<FuncId>>()) }
            waves[level].add(component)
        }
        return waves
    }

    // Guard expansion can push a small single-use dispatcher over the backend
    // inline threshold. Keep it in its caller, with a bounded budget for arms
    // that have no other direct call site. TryInline still checks legality.
    func InlineGuardedDispatch(guarded: ArrayList<(ChirFuncArena, ArrayList<ExprId>)>,
        changedBodies: HashSet<FuncId>): Unit {
        pkg.MarkGlobalUsesDirty()
        pkg.EnsureGlobalUses(jobs: jobs)
        let uses = pkg.funcUses
        for ((dispatch, arms) in guarded) {
            let id = dispatch.FunctionId()
            let sites = uses.get(id) ?? continue
            if (sites.size != 1 || graph.IsDirectRecursive(id) || !FitsInlineSize(dispatch, 128, countDebug: false)) {
                continue
            }
            let (callerId, call) = sites[0]
            let caller = pkg.GetBody(callerId) ?? continue
            if (caller.IsDeleted(call) || ArenaKind(caller, call) != ExprKind.APPLY ||
                ArenaValueTag(caller.Operand(call, 0)) != ARENA_FUNCTION ||
                caller.ReadValue(caller.Operand(call, 0)).meta != id) { continue }
            for (arm in arms) {
                if (dispatch.IsDeleted(arm)) { continue }
                let target = dispatch.ReadValue(dispatch.Operand(arm, 0)).meta
                let source = pkg.GetBody(target) ?? continue
                if (graph.DirectCallCount(target) == 1 && FitsInlineSize(source, 384, countDebug: false) &&
                    FitsInlineSize(dispatch, 512, countDebug: false)) {
                    if (TryInline(dispatch, arm, force: true)) { changedBodies.add(id) }
                }
            }
            dispatch.Freeze(verify: ChirArenaVerifier.ShouldVerifyByDefault())
            dispatch.Unfreeze()
            if (TryInline(caller, call, force: true)) {
                changedBodies.add(callerId)
                caller.Freeze(verify: ChirArenaVerifier.ShouldVerifyByDefault())
                caller.Unfreeze()
            }
        }
    }

    // This entry point also serves the ArrayList-specific inliner. Forced
    // requests still obey legality, NO_INLINE and the recursive-cycle guard.
    func TryInline(body: ChirFuncArena, expr: ExprId, count!: Int64 = 0, force!: Bool = false,
        localEffects!: Option<ArenaOptEffectMap> = None): Bool {
        TryInlineInternal(body, expr, count, force, localEffects: localEffects)[0]
    }

    private func TryInlineInternal(body: ChirFuncArena, expr: ExprId, count: Int64, force: Bool,
        hot!: Bool = false, localEffects!: Option<ArenaOptEffectMap> = None,
        waveBodies!: Option<Array<Option<ChirFuncArena>>> = None,
        fuel!: Option<ArenaInlineFuelController> = None,
        fallbacks!: Option<ArrayList<ArenaInlineFallback>> = None): (Bool, Bool) {
        if (body.IsDeleted(expr)) { return (false, false) }
        let kind = ArenaExprKind(body.ReadExpr(expr).kind)
        if (kind != ExprKind.APPLY && kind != ExprKind.TRY_APPLY) { return (false, false) }
        let value = body.Operand(expr, 0)
        if (ArenaValueTag(value) != ARENA_FUNCTION) {
            return InlineMiss(body, expr, ARENA_INVALID_ID)
        }
        let target = body.ReadValue(value).meta
        if (target == body.FunctionId() || graph.IsDirectRecursive(target)) {
            RecordFallback(body, target, expr, ArenaInlineFallbackReason.CYCLE, fallbacks)
            return (false, false)
        }
        let callee: Option<ChirFuncArena> = if (let Some(bodies) <- waveBodies) {
            if (Int64(target) < bodies.size) { bodies[Int64(target)] } else { None }
        } else { pkg.GetBody(target) }
        let source = callee ?? return InlineMiss(body, expr, target)
        if (waveBodies.isNone() && HasThrowBoundary(target, source)) {
            ArenaSetFuncAttr(pkg.typeArena, target, Attribute.NO_INLINE)
            return InlineMiss(body, expr, target)
        }
        let types = pkg.typeArena
        let row = types.ReadFunction(target)
        if (row.signature == ARENA_INVALID_ID || Blacklisted(types, row)) { return InlineMiss(body, expr, target) }
        let parent = body.ReadBlock(body.ReadLink(expr).parent)
        if (parent.lastExpr != ARENA_INVALID_ID &&
            ArenaExprKind(body.ReadExpr(parent.lastExpr).kind) == ExprKind.RAISE_EXCEPTION) { return InlineMiss(body, expr, target) }
        let largeBlock = parent.exprCount >= 10000
        if (largeBlock && !FitsInlineSize(source, 8, countDebug: false)) {
            return InlineMiss(body, expr, target, reason: "too-large")
        }
        let arrayInitializer = ArenaOptFunctionNamed(types, row, "std.core", "", "arrayInitByFunction")
        // Preserve the constant-return pattern before substituting the callback into the helper loop.
        if (arrayInitializer && arrayInitUnit != ARENA_INVALID_ID &&
            ArenaSmallOpts.RewriteConstantArrayLambda(body, expr, arrayInitUnit, freshIntegerOnly: true)) {
            if (localEffects.isNone()) { pkg.MarkGlobalUsesDirty() }
            RecordChange(body, expr, target, localEffects)
            return (true, false)
        }
        if (arrayInitializer && !HasDirectCallback(source, body, expr)) { return InlineMiss(body, expr, target) }
        let optimizeSize = enumIndex(policy.optimizationLevel) >= enumIndex(OptimizationLevel.Os)
        let unlimited = force || forced.contains(target) || Whitelisted(source, row) ||
            (!optimizeSize && FitsInlineSize(source, if (frozen.contains(target)) { 16 } else { 8 }, countDebug: false))
        let fuelLimited = !force && !forced.contains(target)
        if (!unlimited && count >= (if (optimizeSize) { 20 } else { 64 })) {
            RecordFallback(body, target, expr, ArenaInlineFallbackReason.FUEL_EXHAUSTED, fallbacks)
            return (false, false)
        }
        if (!unlimited && !WithinCost(source, row, body, expr, hot,
            profileHot.contains(target) || (hot && profileHot.contains(body.FunctionId())))) {
            RecordFallback(body, target, expr, ArenaInlineFallbackReason.TOO_LARGE, fallbacks)
            return (false, false)
        }
        let inlineCost = if (let Some(controller) <- fuel) { controller.Cost(source) } else { 0i64 }
        if (fuelLimited) {
            if (let Some(controller) <- fuel) {
                if (!controller.CanAfford(inlineCost)) {
                    RecordFallback(body, target, expr, ArenaInlineFallbackReason.FUEL_EXHAUSTED, fallbacks)
                    return (false, false)
                }
            }
        }
        let root = source.RootGroup()
        if (root == ARENA_INVALID_ID) { return InlineMiss(body, expr, target) }
        let group = source.ReadGroup(root)
        if (group.entry == ARENA_INVALID_ID) { return InlineMiss(body, expr, target) }
        if (group.paramLen + 1 != body.FirstSuccessor(expr)) { return InlineMiss(body, expr, target) }
        let expansion = ArenaInlineExpansion(types, body, expr, source, concreteTypes)
        if (!expansion.Prepare()) { return InlineMiss(body, expr, target) }
        if (largeBlock && !expansion.CanInlineStraightLine()) { return InlineMiss(body, expr, target) }
        if (localEffects.isNone()) { pkg.MarkGlobalUsesDirty() }
        expansion.Run(straightLine: largeBlock)
        if (fuelLimited) {
            if (let Some(controller) <- fuel) { controller.Spend(inlineCost) }
        }
        RecordChange(body, expr, target, localEffects)
        return (true, !unlimited)
    }

    private func InlineMiss(body: ChirFuncArena, expr: ExprId, target: FuncId,
        reason!: String = "non-inlineable"): (Bool, Bool) {
        ArenaCallRemark(body, expr, target, "inline", false, reason)
        return (false, false)
    }

    private func RecordFallback(body: ChirFuncArena, target: FuncId, expr: ExprId,
        reason: ArenaInlineFallbackReason, fallbacks: Option<ArrayList<ArenaInlineFallback>>): Unit {
        if (OptRemarks.IsEnabled()) {
            let code = match (reason) {
                case ArenaInlineFallbackReason.CYCLE => "recursive"
                case ArenaInlineFallbackReason.TOO_LARGE => "too-large"
                case ArenaInlineFallbackReason.FUEL_EXHAUSTED => "fuel-exhausted"
            }
            ArenaCallRemark(body, expr, target, "inline", false, code)
        }
        if (let Some(entries) <- fallbacks) {
            let types = pkg.typeArena
            for (entry in entries) {
                if (entry.caller == body.FunctionId() && entry.callee == target && entry.site == expr &&
                    entry.reason == reason) { return }
            }
            entries.add(ArenaInlineFallback(
                ArenaInlineFunctionName(types, target),
                ArenaInlineFunctionName(types, body.FunctionId()), body.FunctionId(), target, expr,
                "ArenaFunctionInline", "quick-specialize", reason))
        }
    }

    private func InlineCandidates(body: ChirFuncArena, start: ExprId, end: ExprId,
        fuel: ArenaInlineFuelController, bodies: Array<Option<ChirFuncArena>>,
        finished: Array<Bool>): ArrayList<(ExprId, Int64)> {
        let candidates = ArrayList<(ExprId, Int64)>()
        for (id in start..end) {
            if (body.IsDeleted(id)) { continue }
            let kind = ArenaKind(body, id)
            if (kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY) { candidates.add((id, 0)) }
        }
        if (candidates.isEmpty() || (candidates.size == 1 && body.BlockCount() == 1)) { return candidates }
        let loops = ArenaInlineLoopBlocks(body)
        for (i in 0..candidates.size) {
            let id = candidates[i][0]
            candidates[i] = (id, InlinePriority(body, id, fuel, loops, bodies, finished, start != 0))
        }
        sort(candidates, by: { left: (ExprId, Int64), right: (ExprId, Int64) =>
            if (left[1] != right[1]) { right[1].compare(left[1]) } else { left[0].compare(right[0]) }
        })
        candidates
    }

    private func InlinePriority(body: ChirFuncArena, expr: ExprId,
        fuel: ArenaInlineFuelController, loops: Array<Bool>, bodies: Array<Option<ChirFuncArena>>,
        finished: Array<Bool>, transitive: Bool): Int64 {
        let value = body.Operand(expr, 0)
        if (ArenaValueTag(value) != ARENA_FUNCTION) { return 0 }
        let target = body.ReadValue(value).meta
        // Substitution can expose other components in this wave. CanRevisit
        // rejects such sites, so never read those bodies while sorting.
        let index = Int64(target)
        if (transitive && (index >= finished.size || !finished[index])) { return 0 }
        let source: Option<ChirFuncArena> = if (index < bodies.size) { bodies[index] } else { None }
        let size = if (let Some(callee) <- source) { fuel.Cost(callee) } else { 1i64 }
        let parent = Int64(body.ReadLink(expr).parent)
        let loop = parent < loops.size && loops[parent]
        let pgoHot = profileHot.contains(target) || (loop && profileHot.contains(body.FunctionId()))
        // Profile-hot and loop sites dominate under constrained fuel, then smaller callees.
        (if (pgoHot) { PROFILE_HOT_INLINE_PRIORITY } else { 0i64 }) +
            (if (loop) { LOOP_INLINE_PRIORITY } else { 0i64 }) + max(0i64, 100_000i64 - size)
    }

    private func RecordChange(body: ChirFuncArena, expr: ExprId, target: FuncId,
        localEffects: Option<ArenaOptEffectMap>): Unit {
        ArenaCallRemark(body, expr, target, "inline", true, "inlined")
        if (let Some(local) <- localEffects) {
            local.Record(target, body.FunctionId())
        } else {
            ArenaOptClearWirePredecessors(pkg, body)
            effects.Record(target, body.FunctionId())
        }
    }

    // Mark acyclic Nothing-returning exception-raising helpers NO_INLINE so
    // neither CHIR nor LLVM inlines cold throw frames into hot callers.
    private func HasThrowBoundary(id: FuncId, body: ChirFuncArena): Bool {
        let types = pkg.typeArena
        let row = types.ReadFunction(id)
        if (row.signature == ARENA_INVALID_ID) { return false }
        let sig = types.ReadType(row.signature)
        if (sig.argLen == 0 ||
            !ArenaOptKind(types, types.TypeArgument(row.signature, sig.argLen - 1), TypeKind.TYPE_NOTHING)) {
            return false
        }
        let root = body.RootGroup()
        if (root == ARENA_INVALID_ID) { return false }
        var current = body.ReadGroup(root).entry
        let visited = HashSet<BlockId>()
        while (current != ARENA_INVALID_ID) {
            if (!visited.add(current)) { return false }
            let term = body.ReadBlock(current).lastExpr
            if (term == ARENA_INVALID_ID || !body.IsTerminator(term)) { return false }
            let kind = ArenaExprKind(body.ReadExpr(term).kind)
            if (kind == ExprKind.RAISE_EXCEPTION) {
                if (body.OperandCount(term) != body.FirstSuccessor(term)) { return false }
                return true
            }
            if (kind != ExprKind.GOTO) { return false }
            let first = body.FirstSuccessor(term)
            if (body.OperandCount(term) - first != 1) { return false }
            let target = body.Operand(term, first)
            if (ArenaValueTag(target) != ARENA_BLOCK) { return false }
            current = body.ReadValue(target).meta
        }
        return false
    }

    // Outline cold exception-construction suffixes before LLVM creates
    // aggregate entry slots in the hot caller frame.
    private func FindThrowConstructions(callerId: FuncId, body: ChirFuncArena):
        Option<ArrayList<(BlockId, Array<ExprId>, ArrayList<ValId>)>> {
        let types = pkg.typeArena
        let row = types.ReadFunction(callerId)
        if (row.signature == ARENA_INVALID_ID) { return None }
        let sig = types.ReadType(row.signature)
        if (sig.argLen == 0) { return None }
        let retType = types.TypeArgument(row.signature, sig.argLen - 1)
        if (ArenaOptAttr(row.attrBits, row.attrHigh, Attribute.IMPORTED) ||
            row.genericDecl != ARENA_INVALID_ID || row.genericParams.len != 0 ||
            ArenaIsGenericOrThisType(types, row.signature) ||
            ArenaOptKind(types, retType, TypeKind.TYPE_NOTHING) || (sig.flags & 2) != 0) {
            return None
        }
        for (attr in [Attribute.NO_HEAP_ALLOC, Attribute.NO_WRITE_BARRIER, Attribute.NO_WRITE_BARRIER_REC,
            Attribute.NO_STACK_GROW, Attribute.SYSTEM_STACK, Attribute.FOREIGN]) {
            if (ArenaOptAttr(row.attrBits, row.attrHigh, attr)) { return None }
        }
        let root = body.RootGroup()
        if (root == ARENA_INVALID_ID) { return None }
        let rootSlot = body.ReadGroup(root)
        let blocks = ArenaSpan(start: rootSlot.blockStart, len: rootSlot.blockLen)
        var plans: Option<ArrayList<(BlockId, Array<ExprId>, ArrayList<ValId>)>> = None
        for (i in 0..blocks.len) {
            let block = body.IdAt(blocks, i)
            let bslot = body.ReadBlock(block)
            if ((bslot.flags & ARENA_LANDING_PAD) != 0 || bslot.exprCount < 4) { continue }
            let e3 = bslot.lastExpr
            if (e3 == ARENA_INVALID_ID || ArenaKind(body, e3) != ExprKind.RAISE_EXCEPTION ||
                body.OperandCount(e3) != body.FirstSuccessor(e3)) { continue }
            let e2 = body.ReadLink(e3).prev
            if (e2 == ARENA_INVALID_ID) { continue }
            let e1 = body.ReadLink(e2).prev
            if (e1 == ARENA_INVALID_ID) { continue }
            let e0 = body.ReadLink(e1).prev
            if (e0 == ARENA_INVALID_ID) { continue }
            let suffix = [e0, e1, e2, e3]
            if (!IsCompleteThrowConstruction(body, suffix)) { continue }
            let captures = ArrayList<ValId>()
            if (!CollectThrowCaptures(body, suffix, captures)) { continue }
            let found = plans ?? ArrayList<(BlockId, Array<ExprId>, ArrayList<ValId>)>()
            found.add((block, suffix, captures))
            plans = Some(found)
        }
        return plans
    }

    private func IsCompleteThrowConstruction(body: ChirFuncArena, exprs: Array<ExprId>): Bool {
        if (ArenaExprKind(body.ReadExpr(exprs[0]).kind) != ExprKind.APPLY ||
            ArenaExprKind(body.ReadExpr(exprs[1]).kind) != ExprKind.ALLOCATE ||
            ArenaExprKind(body.ReadExpr(exprs[2]).kind) != ExprKind.APPLY) {
            return false
        }
        let types = pkg.typeArena
        let msgRes = body.ReadExpr(exprs[0]).result
        let allocRes = body.ReadExpr(exprs[1]).result
        let ctorRes = body.ReadExpr(exprs[2]).result
        if (msgRes == ARENA_INVALID_ID || allocRes == ARENA_INVALID_ID || ctorRes == ARENA_INVALID_ID) {
            return false
        }
        let aggregateTy = body.ReadValue(msgRes).typeId
        let allocTy = ArenaPayloadType(body, exprs[1])
        if ((!ArenaOptKind(types, aggregateTy, TypeKind.TYPE_STRUCT) &&
            !ArenaOptKind(types, aggregateTy, TypeKind.TYPE_TUPLE)) ||
            !ArenaOptKind(types, allocTy, TypeKind.TYPE_CLASS) ||
            ArenaIsGenericOrThisType(types, allocTy)) {
            return false
        }
        let ctorCallee = body.Operand(exprs[2], 0)
        if (ArenaValueTag(ctorCallee) != ARENA_FUNCTION) { return false }
        let ctorRow = types.ReadFunction(body.ReadValue(ctorCallee).meta)
        let ctorEnd = body.FirstSuccessor(exprs[2])
        if (!ArenaIsConstructorFunc(types, ctorRow) || ctorEnd < 2 || body.Operand(exprs[2], 1) != allocRes ||
            body.FirstSuccessor(exprs[3]) < 1 || body.Operand(exprs[3], 0) != ctorRes) {
            return false
        }
        var hasMsg = false
        for (i in 1u32..ctorEnd) {
            if (body.Operand(exprs[2], i) == msgRes) { hasMsg = true; break }
        }
        if (!hasMsg) { return false }
        for (call in [exprs[0], exprs[2]]) {
            if (ArenaValueTag(body.Operand(call, 0)) != ARENA_FUNCTION) { return false }
            let payload = ArenaCallPayload(body, body.Payload(call))
            let thisTy = payload.receiver
            if (thisTy != ARENA_INVALID_ID && ArenaIsGenericOrThisType(types, thisTy)) { return false }
            let instArgs = payload.typeArgs
            for (i in 0..instArgs.len) {
                if (ArenaIsGenericOrThisType(types, instArgs.At(body, i))) { return false }
            }
        }
        return true
    }

    private func CollectThrowCaptures(body: ChirFuncArena, exprs: Array<ExprId>, captures: ArrayList<ValId>): Bool {
        let types = pkg.typeArena
        let produced = HashSet<ValId>()
        let suffixSet = HashSet<ExprId>(exprs)
        let rootRet = body.ReadGroup(body.RootGroup()).returnValue
        for (expr in exprs) {
            let res = body.ReadExpr(expr).result
            if (res == ARENA_INVALID_ID) { continue }
            if (res == rootRet || ArenaIsGenericOrThisType(types, body.ReadValue(res).typeId)) { return false }
            produced.add(res)
            let row = body.ReadValue(res)
            for (i in 0..row.userLen) {
                if (!suffixSet.contains(body.User(res, i))) { return false }
            }
        }
        let available = HashSet<ValId>()
        for (expr in exprs) {
            for (i in 0..body.FirstSuccessor(expr)) {
                let operand = body.Operand(expr, i)
                if (available.contains(operand)) { continue }
                if (produced.contains(operand)) { return false }
                if (ArenaValueTag(operand) == ARENA_FUNCTION) { continue }
                let ty = body.ReadValue(operand).typeId
                if (!ArenaIsScalarType(types, ty)) { return false }
                if (!captures.contains(operand)) { captures.add(operand) }
            }
            let res = body.ReadExpr(expr).result
            if (res != ARENA_INVALID_ID) { available.add(res) }
        }
        return true
    }

    private func AppendAnnotationKey(body: ChirFuncArena, span: ArenaSpan): String {
        if (span.len == 0) { return "" }
        var out = ""
        for (i in 0u32..span.len) {
            let row = body.ReadAnnotation(span, i)
            if (row.kind == CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING) { continue }
            if (out.isEmpty()) { out = "[" }
            out += row.kind.toString() + ":" + (if (row.present) { "1" } else { "0" }) + ":"
            if (row.kind == ARENA_ANNOTATION_FACTORY_INFO) {
                let ids = ArenaSpan.Unpack(row.bits)
                out += "ids("
                for (j in 0u32..ids.len) {
                    if (j > 0u32) { out += "," }
                    out += body.IdAt(ids, j).toString()
                }
                out += ")"
            } else {
                out += row.bits.toString()
            }
            out += ";"
        }
        return if (out.isEmpty()) { "" } else { out + "]" }
    }

    private func ThrowConstructionKey(body: ChirFuncArena, exprs: Array<ExprId>, captures: ArrayList<ValId>,
        helperSig: ChirTypeId): Option<String> {
        let captureIndex = HashMap<ValId, Int64>()
        for (i in 0..captures.size) { captureIndex[captures[i]] = i }
        let producedIndex = HashMap<ValId, Int64>()
        var key = "sig:" + helperSig.toString()
        for (ei in 0..exprs.size) {
            let expr = exprs[ei]
            let row = body.ReadExpr(expr)
            let kind = ArenaExprKind(row.kind)
            let (elow, ehigh) = body.ExprAttributes(expr)
            key += "|k:" + row.kind.toString() + ",ea:" + elow.toString() + ":" + ehigh.toString() +
                ",ean:" + AppendAnnotationKey(body, body.ExprAnnotations(expr))
            if (row.result != ARENA_INVALID_ID) {
                let vrow = body.ReadValue(row.result)
                let (vlow, vhigh) = body.ValueAttributes(row.result)
                key += ",rt:" + vrow.typeId.toString() + ",rm:" + vrow.meta.toString() +
                    ",va:" + vlow.toString() + ":" + vhigh.toString() +
                    ",van:" + AppendAnnotationKey(body, body.ValueAnnotations(row.result))
            } else {
                key += ",rt:none"
            }
            key += ",ops:"
            let opCount = body.OperandCount(expr)
            for (i in 0u32..opCount) {
                if (i > 0u32) { key += "," }
                let op = body.Operand(expr, i)
                if (let Some(ci) <- captureIndex.get(op)) {
                    key += "c" + ci.toString()
                } else if (let Some(pi) <- producedIndex.get(op)) {
                    key += "r" + pi.toString()
                } else if (ArenaValueTag(op) == ARENA_FUNCTION) {
                    let vrow = body.ReadValue(op)
                    let (vlow, vhigh) = body.ValueAttributes(op)
                    let (vname, vsrc) = body.ValueNames(op)
                    let resolvedName = if (vname == ARENA_INVALID_ID) { pkg.typeArena.ReadFunction(vrow.meta).name } else { vname }
                    key += "f" + vrow.meta.toString() + ":" + vrow.typeId.toString() +
                        ":" + vlow.toString() + ":" + vhigh.toString() +
                        ":" + resolvedName.toString() + ":" + vsrc.toString()
                } else {
                    return None
                }
            }
            let span = body.Payload(expr)
            key += ",pl:" + span.len.toString()
            for (wi in 0u32..span.len) {
                let w = body.WordAt(span, wi)
                if (kind == ExprKind.APPLY && wi == 0u32) {
                    let instSpan = ArenaSpan.Unpack(w)
                    key += "[i:" + instSpan.len.toString()
                    for (ii in 0u32..instSpan.len) {
                        key += "," + body.IdAt(instSpan, ii).toString()
                    }
                    key += "]"
                } else {
                    key += "," + w.toString()
                }
            }
            if (row.result != ARENA_INVALID_ID) { producedIndex[row.result] = ei }
        }
        return Some(key)
    }

    private func OutlineThrowConstruction(callerId: FuncId, body: ChirFuncArena, block: BlockId,
        exprs: Array<ExprId>, captures: ArrayList<ValId>): Unit {
        let types = pkg.typeArena
        var nothingRow = TypeSlot()
        nothingRow.kind = UInt8(TypeKindIndex(TypeKind.TYPE_NOTHING))
        let nothing = types.InternType(nothingRow, [])
        let sigArgs = Array<ChirTypeId>(captures.size + 1, { i =>
            if (i < captures.size) { body.ReadValue(captures[i]).typeId } else { nothing }
        })
        var sigRow = TypeSlot()
        sigRow.kind = UInt8(TypeKindIndex(TypeKind.TYPE_FUNC))
        let helperSig = types.InternType(sigRow, sigArgs)
        let dedupKey = if (policy.dedupThrowHelpers) {
            ThrowConstructionKey(body, exprs, captures, helperSig)
        } else {
            None<String>
        }
        var helperId = ARENA_INVALID_ID
        if (let Some(key) <- dedupKey) {
            if (let Some(existing) <- throwHelperCache.get(key)) {
                helperId = existing
            }
        }
        if (helperId == ARENA_INVALID_ID) {
            let callerRow = types.ReadFunction(callerId)
            let rawCaller = ArenaSymbolName(types, callerRow.name)
            let callerName = if (rawCaller.isEmpty()) { "fn" + callerId.toString() } else { rawCaller }
            let packageName = if (!pkg.name.isEmpty()) { pkg.name } else { ArenaSymbolName(types, callerRow.packageName) }
            // Inlining preserves source labels, but each block in the caller has a distinct arena ID.
            let helperBase = callerName + ".throw." + packageName + ".block." + block.toString()
            var helperRow = FuncSlot()
            helperRow.signature = helperSig
            helperRow.sourceSignature = helperSig
            helperRow.name = types.strings.Intern("@" + helperBase)
            helperRow.sourceName = types.strings.Intern("")
            helperRow.linkageName = types.strings.Intern("")
            helperRow.packageName = types.strings.Intern(packageName)
            helperRow.kind = UInt8(FuncKindIndex(FuncKind.DEFAULT))
            helperRow.linkage = UInt8(LinkageToInt(Linkage.INTERNAL))
            helperRow.defined = true
            helperRow.attrBits = ArenaAttr(Attribute.COMPILER_ADD) | ArenaAttr(Attribute.NO_INLINE) |
                ArenaAttr(Attribute.NO_REFLECT_INFO) | ArenaAttr(Attribute.NO_DEBUG_INFO)
            helperId = types.AddFunction(helperRow)
            ArenaSetFunctionLinkage(pkg, helperId, helperRow.linkage)
            let (helperBody, entry, helperParams) = ArenaCreateFunctionBody(pkg, helperId)
            let replacements = HashMap<ValId, ValId>()
            for (i in 0..captures.size) { replacements[captures[i]] = helperParams[i] }
            for (expr in exprs) {
                let kind = ArenaExprKind(body.ReadExpr(expr).kind)
                let operands = Array<ValId>(Int64(body.OperandCount(expr)), { i =>
                    let op = body.Operand(expr, UInt32(i))
                    if (let Some(rep) <- replacements.get(op)) { rep }
                    else if (ArenaValueTag(op) == ARENA_FUNCTION) {
                        let vrow = body.ReadValue(op)
                        let clonedFn = helperBody.CreateValue(ARENA_FUNCTION, vrow.typeId, meta: vrow.meta)
                        let (vlow, vhigh) = body.ValueAttributes(op)
                        let (vname, vsrc) = body.ValueNames(op)
                        helperBody.SetValueMetadata(clonedFn, vrow.typeId, vlow, vhigh, name: vname, sourceName: vsrc, loc: 0)
                        clonedFn
                    } else { op }
                })
                let span = body.Payload(expr)
                let words = Array<UInt64>(Int64(span.len), { i => body.WordAt(span, UInt32(i)) })
                if (kind == ExprKind.APPLY) {
                    let instSpan = ArenaSpan.Unpack(words[0])
                    let instIds = Array<UInt32>(Int64(instSpan.len), { i => body.IdAt(instSpan, UInt32(i)) })
                    words[0] = helperBody.StoreIds(instIds).Pack()
                }
                let srcRes = body.ReadExpr(expr).result
                let dstRes = if (srcRes == ARENA_INVALID_ID) { ARENA_INVALID_ID } else {
                    let vrow = body.ReadValue(srcRes)
                    let cloned = helperBody.CreateValue(ARENA_LOCAL, vrow.typeId, meta: vrow.meta)
                    let (vlow, vhigh) = body.ValueAttributes(srcRes)
                    let (vname, vsrc) = body.ValueNames(srcRes)
                    helperBody.SetValueMetadata(cloned, vrow.typeId, vlow, vhigh, name: vname, sourceName: vsrc, loc: 0)
                    let vannos = body.ValueAnnotations(srcRes)
                    if (vannos.len != 0) {
                        let copied = CopyAnnotationsCrossBody(body, helperBody, vannos)
                        if (!copied.isEmpty()) { helperBody.SetValueAnnotations(cloned, copied) }
                    }
                    replacements[srcRes] = cloned
                    cloned
                }
                let created = helperBody.AppendExpr(entry, kind, operands, result: dstRes, payload: words, loc: 0)
                let (elow, ehigh) = body.ExprAttributes(expr)
                if (elow != 0 || ehigh != 0) { helperBody.SetExprAttributes(created, elow, ehigh) }
                let eannos = body.ExprAnnotations(expr)
                if (eannos.len != 0) {
                    let copied = CopyAnnotationsCrossBody(body, helperBody, eannos)
                    if (!copied.isEmpty()) { helperBody.SetExprAnnotations(created, copied) }
                }
            }
            helperBody.Freeze(verify: ChirArenaVerifier.ShouldVerifyByDefault())
            helperBody.Unfreeze()
            pkg.AddFunctionBody(helperId, helperBody)
            if (let Some(key) <- dedupKey) {
                throwHelperCache[key] = helperId
            }
        }
        body.Unfreeze()
        let callLoc = body.ReadExpr(exprs[0]).packedLoc
        var idx = exprs.size
        while (idx > 0) {
            idx--
            body.RemoveExpr(exprs[idx])
        }
        let _ = ArenaEmitCall(body, block, helperId, captures.toArray(), loc: callLoc, resultType: nothing)
        body.AppendExpr(block, ExprKind.EXIT, [])
        pkg.MarkGlobalUsesDirty()
        ArenaOptClearWirePredecessors(pkg, body)
        effects.Record(helperId, callerId)
    }

    private func CopyAnnotationsCrossBody(src: ChirFuncArena, dst: ChirFuncArena,
        span: ArenaSpan): Array<ArenaAnnotationSlot> {
        let out = ArrayList<ArenaAnnotationSlot>()
        for (i in 0u32..span.len) {
            let row = src.ReadAnnotation(span, i)
            if (row.kind == CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING) {
                continue
            }
            let bits = if (row.kind == ARENA_ANNOTATION_FACTORY_INFO) {
                let ids = ArenaSpan.Unpack(row.bits)
                dst.StoreIds(Array<UInt32>(Int64(ids.len), { j => src.IdAt(ids, UInt32(j)) })).Pack()
            } else { row.bits }
            out.add(ArenaAnnotationSlot(row.kind, bits, present: row.present))
        }
        return out.toArray()
    }

    private func Blacklisted(types: ChirTypeReader, fn: FuncSlot): Bool {
        if (ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.NO_INLINE) ||
            ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.EXCLAVE) ||
            ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.SYSTEM_STACK) ||
            (types.ReadType(fn.signature).flags & 2) != 0 ||
            fn.kind == UInt8(FuncKindIndex(FuncKind.MACRO_FUNC)) ||
            fn.kind == UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT)) ||
            fn.kind == UInt8(FuncKindIndex(FuncKind.MAIN_ENTRY))) { return true }
        if (ArenaOptFunctionNamed(types, fn, "std.core", "Future", "init")) { return true }
        if (fn.packageName == ARENA_INVALID_ID || fn.sourceName == ARENA_INVALID_ID) { return false }
        let name = types.ReadString(fn.sourceName)
        let pkgName = types.ReadString(fn.packageName)
        return (pkgName == "std.fs" && name == "callNativeFunc") ||
            (pkgName == "std.overflow" && (name == "wrappingShl" || name == "wrappingShr"))
    }

    private func Whitelisted(body: ChirFuncArena, fn: FuncSlot): Bool {
        let types = body.Types()
        if (fn.kind == UInt8(FuncKindIndex(FuncKind.INSTANCEVAR_INIT)) ||
            ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.OBJ_C_FOREIGN)) { return true }
        if (fn.owner == ARENA_INVALID_ID || fn.sourceName == ARENA_INVALID_ID || fn.packageName == ARENA_INVALID_ID) {
            return false
        }
        let def = types.ReadDefinition(fn.owner)
        if (def.sourceName == ARENA_INVALID_ID) { return false }
        let name = types.ReadString(fn.sourceName)
        match ((types.ReadString(fn.packageName), types.ReadString(def.sourceName))) {
            case ("std.core", "Array") =>
                ["get", "set", "[]", "copyTo"].contains(name) || (ArenaIsConstructorFunc(types, fn) && FitsInlineSize(body, 96))
            case ("std.core", "Option") => ["getOrThrow", "isSome", "isNone", "getOrDefault"].contains(name)
            case ("std.core", "Rune") => name == "utf8Size"
            case ("std.core", "String") => name == "[]"
            case ("std.collection", "ArrayList") =>
                ["init", "get", "set", "[]", "checkRange", "remove"].contains(name)
            case ("std.collection", "HashSet") => name == "==" || name == "!="
            case _ => false
        }
    }

    private func WithinCost(body: ChirFuncArena, fn: FuncSlot, caller: ChirFuncArena, call: ExprId,
        hot: Bool, profileHotSite: Bool): Bool {
        let singleCaller = graph.DirectCallCount(body.FunctionId()) == 1
        var threshold = if (singleCaller) { 24i64 } else { 20i64 }
        let types = body.Types()
        if (enumIndex(policy.optimizationLevel) < enumIndex(OptimizationLevel.Os)) {
            if (ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.OPERATOR)) { threshold = 24 }
            if (profileHotSite && enumIndex(policy.optimizationLevel) >= enumIndex(OptimizationLevel.O2)) {
                let boosted = (if (singleCaller) { 48i64 } else { 36i64 }) * hotScale
                threshold = max(threshold, min(boosted, 96i64))
            }
            // Expose the backing storage and length to local scalar replacement.
            // Count the expanded initializer, including its inlined constructors.
            let result = caller.ReadExpr(call).result
            if (singleCaller && result != ARENA_INVALID_ID && !frozen.contains(body.FunctionId()) &&
                enumIndex(policy.optimizationLevel) >= enumIndex(OptimizationLevel.O2) &&
                fn.packageName == types.ReadFunction(caller.FunctionId()).packageName &&
                ArenaOptKind(types, caller.ReadValue(result).typeId, TypeKind.TYPE_STRUCT) &&
                FitsInlineSize(body, 96, countDebug: false)) {
                for (expr in 0..body.ExprCount()) {
                    if (!body.IsDeleted(expr) && ArenaKind(body, expr) == ExprKind.RAW_ARRAY_INIT_BY_VALUE) {
                        return true
                    }
                }
            }
            let signature = types.ReadType(fn.signature)
            // A small numeric helper in a loop can expose arithmetic across
            // calls. Keep aggregate copies and generic wrappers on the normal
            // budget, and charge the full expanded cost against caller fuel.
            var numeric = hot && enumIndex(policy.optimizationLevel) >= enumIndex(OptimizationLevel.O2) &&
                result != ARENA_INVALID_ID && IsNumeric(types, caller.ReadValue(result).typeId) &&
                fn.packageName == types.ReadFunction(caller.FunctionId()).packageName
            for (i in 0..(max(1u32, signature.argLen) - 1)) {
                let param = types.TypeArgument(fn.signature, i)
                numeric = numeric && IsNumeric(types, param)
                if (ArenaOptKind(types, param, TypeKind.TYPE_FUNC)) {
                    threshold = max(threshold, 40)
                    if (HasDirectCallback(body, caller, call)) { threshold = max(threshold, 96) }
                    break
                }
            }
            if (numeric) { threshold = max(threshold, if (singleCaller) { 40 } else { 32 }) }
        }
        FitsInlineSize(body, threshold, countDebug: false)
    }

    private func FitsInlineSize(body: ChirFuncArena, threshold: Int64, countDebug!: Bool = true): Bool {
        var size = 0i64
        for (id in 0..body.ExprCount()) {
            if (!body.IsDeleted(id) && (countDebug || ArenaKind(body, id) != ExprKind.DEBUGEXPR)) {
                size++
                if (size > threshold) { return false }
            }
        }
        return true
    }

    private func CanRevisit(body: ChirFuncArena, expr: ExprId, finished: Array<Bool>, automatic: Bool): Bool {
        if (body.IsDeleted(expr)) { return false }
        let kind = ArenaKind(body, expr)
        if (kind != ExprKind.APPLY && kind != ExprKind.TRY_APPLY) { return false }
        let callee = body.Operand(expr, 0)
        if (ArenaValueTag(callee) != ARENA_FUNCTION) { return false }
        let target = body.ReadValue(callee).meta
        // Substitution can expose edges absent from the original call graph.
        // A previous wave has finished writing any body this worker reads.
        return Int64(target) < finished.size && finished[Int64(target)] &&
            (automatic || ArenaOptFunctionNamed(body.Types(), body.Types().ReadFunction(target),
                "std.core", "", "arrayInitByFunction"))
    }

    private func HasDirectCallback(body: ChirFuncArena, caller: ChirFuncArena, call: ExprId): Bool {
        let root = body.RootGroup()
        if (root == ARENA_INVALID_ID) { return false }
        let group = body.ReadGroup(root)
        if (group.paramLen + 1 != caller.FirstSuccessor(call)) { return false }
        let params = ArenaSpan(start: group.paramStart, len: group.paramLen)
        for (i in 0..group.paramLen) {
            let actual = caller.Operand(call, i + 1)
            let actualRow = caller.ReadValue(actual)
            let def = actualRow.defExpr
            if (ArenaValueTag(actual) != ARENA_FUNCTION &&
                (def == ARENA_INVALID_ID || ArenaKind(caller, def) != ExprKind.LAMBDA)) { continue }
            let formal = body.IdAt(params, i)
            let param = body.ReadValue(formal)
            if (!ArenaOptKind(body.Types(), param.typeId, TypeKind.TYPE_FUNC)) { continue }
            // A direct application after substitution avoids allocating the callback
            // environment and gives LLVM a visible target, even inside a loop.
            for (j in 0..param.userLen) {
                let use = body.User(formal, j)
                let kind = ArenaKind(body, use)
                if ((kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY) && body.Operand(use, 0) == formal) {
                    return true
                }
            }
        }
        return false
    }
}

func ArenaOptClearWirePredecessors(pkg: ChirArenaPackage, body: ChirFuncArena): Unit {
    let orders = pkg.wireMetadata.predecessorOrder
    if (orders.isEmpty()) { return }
    let prefix = UInt64(body.FunctionId()) << 32
    for (block in 0..body.BlockCount()) { orders.remove(prefix | UInt64(block)) }
}

func ArenaOptRetargetReturnSlots(body: ChirFuncArena, from: ValId, to: ValId): Unit {
    for (id in 0..body.GroupCount()) {
        let group = body.ReadGroup(id)
        if (group.returnValue == from) {
            body.SetGroupParameters(id, ArenaOptParameters(body, group), returnValue: to)
        }
    }
}

class ArenaInlineExpansion {
    private let types: ChirTypeArena
    private let dst: ChirFuncArena
    private let call: ExprId
    private let src: ChirFuncArena
    private let source: GroupSlot
    private let result: ValId
    private let resultType: ChirTypeId
    private let dataEnd: UInt32
    private let throwing: Bool
    private var concreteTypes: Array<Bool>
    private let bindings = HashMap<ChirTypeId, ChirTypeId>()
    private let mapped = HashMap<ValId, ValId>()
    private let argCasts: Array<ExprKind>
    private var clonedSlot = ARENA_INVALID_ID
    private var explicitSlot = ARENA_INVALID_ID
    private var unitResult = false
    private var used = false
    private var loadResult = false
    private var hasContextualTypes = false

    init(types: ChirTypeArena, dst: ChirFuncArena, call: ExprId, src: ChirFuncArena, concreteTypes: Array<Bool>) {
        this.concreteTypes = concreteTypes
        this.types = types
        this.dst = dst
        this.call = call
        this.src = src
        source = src.ReadGroup(src.RootGroup())
        result = dst.ReadExpr(call).result
        resultType = if (result == ARENA_INVALID_ID) { ARENA_INVALID_ID } else { dst.ReadValue(result).typeId }
        dataEnd = dst.FirstSuccessor(call)
        throwing = dst.IsTerminator(call)
        argCasts = Array<ExprKind>(Int64(source.paramLen), repeat: ExprKind.INVALID)
    }

    // Codegen reads the generic argument of GET_TYPE_BY_MANGLED_NAME from the first parameter of the enclosing
    // function, so the intrinsic is only valid in the function that declares it. C++ never meets this case here:
    // it imports the body of @Frozen functions only (AST2CHIR/Utils.cpp).
    private func UsesOwnTypeInfoParameter(): Bool {
        for (expr in 0..src.ExprCount()) {
            if (src.IsDeleted(expr)) { continue }
            let kind = ArenaKind(src, expr)
            if ((kind == ExprKind.INTRINSIC || kind == ExprKind.TRY_INTRINSIC) &&
                ArenaPayloadIntrinsic(src, expr) == IntrinsicKind.GET_TYPE_BY_MANGLED_NAME) {
                return true
            }
        }
        return false
    }

    func Prepare(concreteBody!: Bool = false): Bool {
        if (UsesOwnTypeInfoParameter()) { return false }
        let fn = types.ReadFunction(src.FunctionId())
        let payload = ArenaCallPayload(dst, dst.Payload(call))
        let signature = types.ReadType(fn.signature)
        if (signature.argLen == 0 || (signature.flags & 1) != 0 ||
            ArenaOptKind(types, types.TypeArgument(fn.signature, signature.argLen - 1), TypeKind.TYPE_NOTHING)) {
            return false
        }
        let args = payload.typeArgs
        if (args.len != fn.genericParams.len) { return false }
        for (i in 0..args.len) {
            bindings[types.DeclarationIdAt(fn.genericParams, i)] = args.At(dst, i)
        }
        var thisType = payload.receiver
        if (thisType == ARENA_INVALID_ID && fn.owner != ARENA_INVALID_ID &&
            !ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.STATIC) &&
            source.paramLen > 0 && dataEnd > 1) {
            thisType = dst.ReadValue(dst.Operand(call, 1)).typeId
        }
        let strippedThis = ArenaOptStripRefs(types, thisType)
        if (fn.owner != ARENA_INVALID_ID) {
            let owner = types.ReadDefinition(fn.owner)
            let pattern = if (owner.extendedType == ARENA_INVALID_ID) { owner.typeId } else { owner.extendedType }
            if (owner.genericParams.len != 0 &&
                (strippedThis == ARENA_INVALID_ID ||
                    !BindOwnerType(pattern, ArenaOptWithModal(types, strippedThis, 0)))) { return false }
        }
        if (concreteBody) {
            PrepareCloneTypes(ARENA_INVALID_ID)
            if (hasContextualTypes) { return false }
        } else if (!bindings.isEmpty() || strippedThis != ARENA_INVALID_ID) {
            // Explicit bindings take precedence, even if a caller supplied a concrete formal.
            for (id in bindings.keys()) {
                if (IsConcrete(id)) {
                    concreteTypes = []
                    break
                }
            }
            PrepareCloneTypes(strippedThis)
        }
        for (i in 0..source.paramLen) {
            let formal = src.ReadValue(src.IdAt(ArenaSpan(start: source.paramStart, len: source.paramLen), i)).typeId
            let actual = dst.ReadValue(dst.Operand(call, i + 1)).typeId
            let expected = ArenaOptSubstitute(types, formal, bindings)
            if (expected == actual || ArenaOptSameTypeIgnoringModal(types, actual, expected)) { continue }
            let cast = CastKind(actual, expected)
            if (throwing || cast == ExprKind.INVALID) { return false }
            argCasts[Int64(i)] = cast
        }
        return CheckExits()
    }

    private func PrepareCloneTypes(thisType: ChirTypeId): Unit {
        // CloneGroupInto consumes a flat map. Record only types reachable
        // from this body, including exception and annotation payloads.
        for (i in 0..src.ValueCount()) {
            let value = src.ValueIdAt(i)
            let row = src.ReadValue(value)
            RegisterType(row.typeId, thisType)
            if (ArenaValueTag(value) == ARENA_LITERAL) { RegisterType(types.ReadConstant(row.meta).typeId, thisType) }
            RegisterAnnotationTypes(src.ValueAnnotations(value), thisType)
        }
        for (block in 0..src.BlockCount()) {
            let span = src.CatchTypes(block)
            for (i in 0..span.len) { RegisterType(src.IdAt(span, i), thisType) }
        }
        for (expr in 0..src.ExprCount()) {
            if (src.IsDeleted(expr)) { continue }
            RegisterAnnotationTypes(src.ExprAnnotations(expr), thisType)
            let span = src.Payload(expr)
            match (ArenaOpcodePayload(ArenaExprKind(src.ReadExpr(expr).kind))) {
                case ArenaPayloadFormat.Type => RegisterType(UInt32(src.WordAt(span, 0)), thisType)
                case ArenaPayloadFormat.Apply | ArenaPayloadFormat.Dispatch =>
                    let call = ArenaCallPayload(src, span)
                    RegisterType(call.receiver, thisType)
                    RegisterTypeList(call.typeArgs, thisType)
                case ArenaPayloadFormat.Intrinsic | ArenaPayloadFormat.Instantiation =>
                    RegisterTypeList(ArenaTypeArgs(src.WordAt(span, 0)), thisType)
                case ArenaPayloadFormat.Lambda =>
                    let lambda = ArenaLambdaPayload(src, span)
                    RegisterType(lambda.signature, thisType)
                    RegisterTypeList(lambda.generics, thisType)
                case _ => ()
            }
        }
    }

    private func IsConcrete(id: ChirTypeId): Bool {
        return Int64(id) < concreteTypes.size && concreteTypes[Int64(id)]
    }

    private func RegisterType(id: ChirTypeId, thisType: ChirTypeId): Unit {
        if (id == ARENA_INVALID_ID || IsConcrete(id) || bindings.contains(id)) { return }
        let row = types.ReadType(id)
        if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC)) ||
            row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_THIS))) { hasContextualTypes = true }
        if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_THIS)) && thisType != ARENA_INVALID_ID) {
            bindings[id] = if (row.modal != 0) { ArenaOptWithModal(types, thisType, row.modal) } else { thisType }
            return
        }
        for (i in 0..row.argLen) { RegisterType(types.TypeArgument(id, i), thisType) }
        let next = ArenaOptSubstitute(types, id, bindings)
        if (next != id) { bindings[id] = next }
    }

    private func RegisterTypeList(args: ArenaTypeArgs, thisType: ChirTypeId): Unit {
        for (i in 0..args.len) { RegisterType(args.At(src, i), thisType) }
    }

    private func RegisterAnnotationTypes(span: ArenaSpan, thisType: ChirTypeId): Unit {
        for (i in 0..span.len) {
            let annotation = src.ReadAnnotation(span, i)
            if (annotation.kind == CHIRFB_ANNOTATION_OVERRIDE_SRC_FUNC_TYPE) {
                RegisterType(UInt32(annotation.bits), thisType)
            }
        }
    }

    private func BindOwnerType(pattern: ChirTypeId, actual: ChirTypeId): Bool {
        if (ArenaOptBind(types, pattern, actual, bindings)) { return true }
        let seen = HashSet<ChirTypeId>([actual])
        let work = ArrayList<ChirTypeId>([actual])
        while (!work.isEmpty()) {
            let current = work.remove(at: work.size - 1)
            let defId = types.ReadType(current).defId
            if (defId == ARENA_INVALID_ID) { continue }
            let def = types.ReadDefinition(defId)
            let localBindings = HashMap<ChirTypeId, ChirTypeId>()
            let defPattern = if (def.extendedType == ARENA_INVALID_ID) { def.typeId } else { def.extendedType }
            if (defPattern != ARENA_INVALID_ID && !ArenaOptBind(types, defPattern, current, localBindings)) {
                continue
            }
            let parents = ArrayList<ChirTypeId>()
            if (def.superClass != ARENA_INVALID_ID) { parents.add(def.superClass) }
            for (i in 0..def.parents.len) { parents.add(types.DeclarationIdAt(def.parents, i)) }
            for (i in 0..def.extendInterfaces.len) { parents.add(types.DeclarationIdAt(def.extendInterfaces, i)) }
            for (raw in parents) {
                if (raw == ARENA_INVALID_ID) { continue }
                let instantiated = ArenaOptStripRefs(types, ArenaOptSubstitute(types, raw, localBindings))
                let trial = HashMap<ChirTypeId, ChirTypeId>(bindings)
                if (ArenaOptBind(types, pattern, instantiated, trial)) {
                    for ((k, v) in trial) { bindings[k] = v }
                    return true
                }
                if (seen.add(instantiated)) { work.add(instantiated) }
            }
        }
        return false
    }

    private func CastKind(from: ChirTypeId, to: ChirTypeId): ExprKind {
        let fromBase = ArenaOptStripRefs(types, from)
        let toBase = ArenaOptStripRefs(types, to)
        let fromDepth = ArenaOptRefDepth(types, from)
        let toDepth = ArenaOptRefDepth(types, to)
        if (fromDepth == toDepth &&
            ArenaOptKind(types, fromBase, TypeKind.TYPE_CLASS) &&
            ArenaOptKind(types, toBase, TypeKind.TYPE_CLASS)) {
            return ExprKind.CLASS_STATIC_CAST
        }
        let fromGeneric = ArenaOptKind(types, fromBase, TypeKind.TYPE_GENERIC)
        let toGeneric = ArenaOptKind(types, toBase, TypeKind.TYPE_GENERIC)
        if (fromGeneric && toGeneric) { return ExprKind.INVALID }
        if (fromGeneric && (fromDepth == 0 || fromDepth == toDepth)) {
            return ExprKind.CAST_TO_CONCRETE
        }
        if (toGeneric && (toDepth == 0 || fromDepth == toDepth)) {
            return ExprKind.CAST_TO_GENERIC
        }
        return ExprKind.INVALID
    }

    private func CheckExits(): Bool {
        if (result != ARENA_INVALID_ID) {
            used = dst.ReadValue(result).userLen != 0
            // Stop at the first group returning the result instead of scanning every remaining group.
            if (!used) {
                for (group in 0..dst.GroupCount()) {
                    if (dst.ReadGroup(group).returnValue == result) {
                        used = true
                        break
                    }
                }
            }
        }
        unitResult = used && ArenaOptKind(types, resultType, TypeKind.TYPE_UNIT)
        if (used && !unitResult && source.returnValue != ARENA_INVALID_ID) {
            let ty = ArenaOptSubstitute(types, src.ReadValue(source.returnValue).typeId, bindings)
            loadResult = ArenaOptKind(types, ty, TypeKind.TYPE_REFTYPE)
            let valueType = if (loadResult) { types.TypeArgument(ty, 0) } else { ty }
            if (valueType != resultType && !ArenaOptSameTypeIgnoringModal(types, valueType, resultType) &&
                (throwing || CastKind(valueType, resultType) == ExprKind.INVALID)) {
                return false
            }
        }
        if (throwing && used && source.returnValue == ARENA_INVALID_ID &&
            ArenaOptKind(types, resultType, TypeKind.TYPE_CLASS)) {
            return false
        }
        // An ordinary call already unwinds out of this function. For TRY_APPLY
        // every escaping throw in the callee must acquire the caller's handler.
        for (expr in 0..src.ExprCount()) {
            if (src.IsDeleted(expr)) { continue }
            let kind = ArenaExprKind(src.ReadExpr(expr).kind)
            if (throwing && ThrowingForm(src, expr, kind, substitute: true) == ExprKind.INVALID) { return false }
            let block = src.ReadBlock(src.ReadLink(expr).parent)
            if (block.group != src.RootGroup()) { continue }
            if (kind == ExprKind.EXIT && used && !unitResult && source.returnValue == ARENA_INVALID_ID) {
                let exitTy = ArenaOptSubstitute(types, src.ReadValue(src.Operand(expr, 0)).typeId, bindings)
                if (src.FirstSuccessor(expr) != 1 ||
                    (exitTy != resultType && !ArenaOptSameTypeIgnoringModal(types, exitTy, resultType))) {
                    return false
                }
            }
        }
        return true
    }

    func CanInlineStraightLine(): Bool {
        if (throwing || used || source.returnValue != ARENA_INVALID_ID || source.blockLen != 1) { return false }
        let block = src.ReadBlock(source.entry)
        if (block.predLen != 0 || block.lastExpr == ARENA_INVALID_ID || (block.flags & ARENA_LANDING_PAD) != 0 ||
            ArenaKind(src, block.lastExpr) != ExprKind.EXIT) { return false }
        var expr = block.firstExpr
        while (expr != ARENA_INVALID_ID) {
            if (src.OwnedGroups(expr).len != 0) { return false }
            expr = src.ReadLink(expr).next
        }
        return true
    }

    func Run(straightLine!: Bool = false): Unit {
        dst.Unfreeze()
        let callRow = dst.ReadExpr(call)
        let callerBlock = dst.ReadLink(call).parent
        let targetGroup = dst.ReadBlock(callerBlock).group
        let continuation = if (straightLine) { ARENA_INVALID_ID } else { dst.CreateBlock(targetGroup) }
        let entry = dst.CreateBlock(targetGroup)
        let handler = if (throwing) { dst.Operand(call, dataEnd + 1) } else { ARENA_INVALID_ID }
        if (throwing) {
            dst.AppendExpr(continuation, ExprKind.GOTO, [dst.Operand(call, dataEnd)], loc: callRow.packedLoc)
        } else if (!straightLine) {
            MoveSuffix(dst.ReadLink(call).next, continuation)
        }
        for (i in 0..source.paramLen) {
            let param = src.IdAt(ArenaSpan(start: source.paramStart, len: source.paramLen), i)
            let actual = dst.Operand(call, i + 1)
            let expected = ArenaOptSubstitute(types, src.ReadValue(param).typeId, bindings)
            let kind = argCasts[Int64(i)]
            if (kind == ExprKind.INVALID) { mapped[param] = actual }
            else {
                let adapted = dst.CreateValue(ARENA_LOCAL, expected)
                dst.InsertBefore(call, kind, [actual], result: adapted, loc: callRow.packedLoc)
                mapped[param] = adapted
            }
        }
        if (source.returnValue != ARENA_INVALID_ID) {
            let slot = src.ReadValue(source.returnValue)
            let ty = ArenaOptSubstitute(types, slot.typeId, bindings)
            clonedSlot = dst.CreateValue(ARENA_LOCAL, ty, meta: slot.meta)
            let (low, high) = src.ValueAttributes(source.returnValue)
            let (name, sourceName) = src.ValueNames(source.returnValue)
            let srcLoc = src.ValueLocation(source.returnValue)
            let loc = if (srcLoc == 0) { 0u64 } else { dst.EncodeLocation(src.DecodeLocation(srcLoc)) }
            dst.SetValueMetadata(clonedSlot, ty, low, high, name: name, sourceName: sourceName, loc: loc)
            mapped[source.returnValue] = clonedSlot
        } else if (used && !unitResult) {
            explicitSlot = dst.CreateValue(ARENA_LOCAL, ArenaOptRef(types, resultType))
            dst.InsertBefore(call, ExprKind.ALLOCATE, [], result: explicitSlot, payload: [UInt64(resultType)])
            loadResult = true
        }
        let first = dst.ExprCount()
        ChirArenaClone.CloneGroupInto(src, src.RootGroup(), dst, entry, mapped, typeMap: Some(bindings))
        // A graft into a group with no return slot may install the cloned slot.
        // The slot belongs to the inline expansion, so restore the caller ABI.
        if (clonedSlot != ARENA_INVALID_ID && dst.ReadGroup(targetGroup).returnValue == clonedSlot) {
            let g = dst.ReadGroup(targetGroup)
            dst.SetGroupParameters(targetGroup, ArenaOptParameters(dst, g))
        }
        let end = dst.ExprCount()
        for (expr in first..end) {
            let kind = ArenaExprKind(dst.ReadExpr(expr).kind)
            if (kind == ExprKind.DEBUGEXPR) {
                dst.RemoveExpr(expr)
                continue
            }
            if (kind == ExprKind.INTRINSIC || kind == ExprKind.TRY_INTRINSIC) {
                PreserveBoundsLocation(expr)
            }
            dst.SetExprLocation(expr, callRow.packedLoc)
            if (!bindings.isEmpty() && (kind == ExprKind.CAST_TO_CONCRETE || kind == ExprKind.CAST_TO_GENERIC ||
                kind == ExprKind.CLASS_STATIC_CAST)) {
                clonedSlot = ArenaOptFixInstantiatedCast(types, dst, expr, kind, clonedSlot: clonedSlot)
                continue
            }
            let block = dst.ReadLink(expr).parent
            if (dst.ReadBlock(block).group != targetGroup) { continue }
            let row = dst.ReadExpr(expr)
            if (kind == ExprKind.EXIT) {
                if (straightLine) { continue }
                if (explicitSlot != ARENA_INVALID_ID) {
                    dst.InsertBefore(expr, ExprKind.STORE, [dst.Operand(expr, 0), explicitSlot], loc: row.packedLoc)
                }
                ArenaOptRewrite(dst, expr, ExprKind.GOTO, [dst.ReadBlock(continuation).value], [])
            } else if (throwing) {
                RedirectThrow(expr, kind, handler, targetGroup)
            }
        }
        if (straightLine) {
            // Move the cloned body rather than the potentially huge caller suffix.
            dst.RemoveExpr(dst.ReadBlock(entry).lastExpr)
            var expr = dst.ReadBlock(entry).firstExpr
            while (expr != ARENA_INVALID_ID) {
                let next = dst.ReadLink(expr).next
                dst.MoveExpr(expr, callerBlock, before: call)
                expr = next
            }
            dst.RemoveBlock(entry)
            dst.RemoveExpr(call)
            return
        }
        if (used) {
            let replacement = ResultAt(continuation, callRow.packedLoc)
            dst.ReplaceUses(result, replacement)
            ArenaOptRetargetReturnSlots(dst, result, replacement)
        }
        dst.RemoveExpr(call)
        dst.AppendExpr(callerBlock, ExprKind.GOTO, [dst.ReadBlock(entry).value], loc: callRow.packedLoc)
    }

    private func PreserveBoundsLocation(expr: ExprId): Unit {
        let intrinsic = ArenaPayloadIntrinsic(dst, expr)
        let loc = dst.ReadExpr(expr).packedLoc
        let warning = CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING
        if ((intrinsic == IntrinsicKind.VARRAY_GET || intrinsic == IntrinsicKind.VARRAY_SET) && loc != 0 &&
            ArenaAnnotationBits(dst, dst.ExprAnnotations(expr), warning, 0) == 0) {
            ArenaSetExprAnnotation(dst, expr, warning, loc)
        }
    }

    private func MoveSuffix(first: ExprId, to: BlockId): Unit {
        var expr = first
        while (expr != ARENA_INVALID_ID) {
            let next = dst.ReadLink(expr).next
            dst.MoveExpr(expr, to)
            expr = next
        }
    }

    private func ResultAt(block: BlockId, loc: UInt64): ValId {
        if (unitResult) {
            let value = dst.CreateValue(ARENA_LOCAL, resultType)
            let literal = ArenaOptLiteral(dst, resultType, LiteralKind.UNIT)
            Place(block, ExprKind.CONSTANT, [literal], value, loc)
            return value
        }
        let slot = if (clonedSlot != ARENA_INVALID_ID) { clonedSlot } else { explicitSlot }
        var value = slot
        var currentType = dst.ReadValue(slot).typeId
        if (loadResult) {
            currentType = types.TypeArgument(currentType, 0)
            value = dst.CreateValue(ARENA_LOCAL, currentType)
            Place(block, ExprKind.LOAD, [slot], value, loc)
        }
        if (currentType == resultType || ArenaOptSameTypeIgnoringModal(types, currentType, resultType)) { return value }
        let adapted = dst.CreateValue(ARENA_LOCAL, resultType)
        // Put the conversion after the load, before the continuation body.
        if (loadResult) {
            let next = dst.ReadLink(dst.ReadValue(value).defExpr).next
            if (next != ARENA_INVALID_ID) {
                dst.InsertBefore(next, CastKind(currentType, resultType), [value], result: adapted, loc: loc)
                return adapted
            }
        }
        if (loadResult) { dst.AppendExpr(block, CastKind(currentType, resultType), [value], result: adapted, loc: loc) }
        else { Place(block, CastKind(currentType, resultType), [value], adapted, loc) }
        return adapted
    }

    private func Place(block: BlockId, kind: ExprKind, operands: Array<ValId>, value: ValId, loc: UInt64): Unit {
        let first = dst.ReadBlock(block).firstExpr
        if (first == ARENA_INVALID_ID) { dst.AppendExpr(block, kind, operands, result: value, loc: loc) }
        else { dst.InsertBefore(first, kind, operands, result: value, loc: loc) }
    }

    private func RedirectThrow(expr: ExprId, kind: ExprKind, handler: ValId, group: GroupId): Unit {
        let replacement = ThrowingForm(dst, expr, kind)
        ArenaRequire(replacement != ExprKind.INVALID, "inline exception preflight disagrees with clone")
        if (replacement == kind) { return }
        let success = dst.CreateBlock(group)
        MoveSuffix(dst.ReadLink(expr).next, success)
        let operands = ArenaOptOperands(dst, expr).concat([dst.ReadBlock(success).value, handler])
        let words = ArenaOptWords(dst, expr)
        if (replacement == ExprKind.TRY_APPLY) { words[2] = 0 }
        ArenaOptRewrite(dst, expr, replacement, operands, words)
    }

    // INVALID rejects the call before changing its CFG. Existing exception
    // terminators need handler composition to preserve the caller's catches.
    private func ThrowingForm(body: ChirBodyReader, expr: ExprId, kind: ExprKind,
        substitute!: Bool = false): ExprKind {
        return match (kind) {
            case ExprKind.APPLY =>
                let value = body.Operand(expr, 0)
                let raw = body.ReadValue(value).typeId
                let signature = if (substitute) { ArenaOptSubstitute(types, raw, bindings) } else { raw }
                if (ArenaValueTag(value) == ARENA_FUNCTION) {
                    let row = types.ReadFunction(body.ReadValue(value).meta)
                    if (ArenaOptAttr(row.attrBits, row.attrHigh, Attribute.DOES_NOT_THROW)) { return kind }
                    if (ArenaOptAttr(row.attrBits, row.attrHigh, Attribute.FOREIGN)) { return ExprKind.INVALID }
                }
                if (signature == ARENA_INVALID_ID || (types.ReadType(signature).flags & 2) != 0 ||
                    ArenaCallPayload(body, body.Payload(expr)).isSuperCall) {
                    ExprKind.INVALID
                }
                else { ExprKind.TRY_APPLY }
            case ExprKind.INVOKE => ExprKind.TRY_INVOKE
            case ExprKind.INTRINSIC => ArenaInlineIntrinsicThrowingForm(body, expr)
            case ExprKind.ALLOCATE =>
                let raw = ArenaPayloadType(body, expr)
                let allocated = if (substitute) { ArenaOptSubstitute(types, raw, bindings) } else { raw }
                if (ArenaOptKind(types, allocated, TypeKind.TYPE_CLASS)) { ExprKind.TRY_ALLOCATE }
                else if (ArenaOptKind(types, allocated, TypeKind.TYPE_THIS) || IsGenericRelated(types, allocated)) {
                    ExprKind.INVALID
                }
                else { kind }
            case ExprKind.LSHIFT => ExprKind.TRY_LSHIFT
            case ExprKind.RSHIFT => ExprKind.TRY_RSHIFT
            case ExprKind.DIV | ExprKind.MOD =>
                // BCHIR's exception form forces THROWING. Keep the call if
                // changing strategy could also change signed overflow behavior.
                if (body.WordAt(body.Payload(expr), 0) != 3u64) { return ExprKind.INVALID }
                if (kind == ExprKind.DIV) { ExprKind.TRY_DIV } else { ExprKind.TRY_MOD }
            case ExprKind.NEG | ExprKind.ADD | ExprKind.SUB | ExprKind.MUL | ExprKind.EXP =>
                if (body.WordAt(body.Payload(expr), 0) != 3u64) { return kind }
                match (kind) {
                    case ExprKind.NEG => ExprKind.TRY_NEG
                    case ExprKind.ADD => ExprKind.TRY_ADD
                    case ExprKind.SUB => ExprKind.TRY_SUB
                    case ExprKind.MUL => ExprKind.TRY_MUL
                    case _ => ExprKind.TRY_EXP
                }
            case ExprKind.NUMERIC_CAST =>
                let raw = body.ReadValue(body.ReadExpr(expr).result).typeId
                let target = if (substitute) { ArenaOptSubstitute(types, raw, bindings) } else { raw }
                if (ArenaOptKind(types, target, TypeKind.TYPE_RUNE)) { return ExprKind.INVALID }
                if (body.WordAt(body.Payload(expr), 0) == 3u64) { ExprKind.INVALID } else { kind }
            case ExprKind.CLASS_STATIC_CAST =>
                if (substitute && IsGenericRelated(types, body.ReadValue(body.Operand(expr, 0)).typeId)) {
                    ExprKind.INVALID
                } else { kind }
            case ExprKind.GOTO | ExprKind.BRANCH | ExprKind.MULTIBRANCH | ExprKind.EXIT |
                ExprKind.NOT | ExprKind.BITNOT | ExprKind.BITAND | ExprKind.BITOR | ExprKind.BITXOR |
                ExprKind.LT | ExprKind.GT | ExprKind.LE | ExprKind.GE | ExprKind.EQUAL | ExprKind.NOTEQUAL |
                ExprKind.AND | ExprKind.OR | ExprKind.LOAD | ExprKind.STORE | ExprKind.GET_ELEMENT_REF |
                ExprKind.STORE_ELEMENT_REF | ExprKind.CONSTANT | ExprKind.DEBUGEXPR |
                ExprKind.TUPLE | ExprKind.FIELD | ExprKind.INSTANCEOF |
                ExprKind.UNBOX_TO_VALUE | ExprKind.UNBOX_TO_REF |
                ExprKind.GET_EXCEPTION => kind
            case _ => ExprKind.INVALID
        }
    }
}

func ArenaInlineIntrinsicThrowingForm(body: ChirBodyReader, expr: ExprId): ExprKind {
    return match (ArenaPayloadIntrinsic(body, expr)) {
        case IntrinsicKind.ARRAY_GET | IntrinsicKind.ARRAY_SET | IntrinsicKind.VARRAY_GET |
            IntrinsicKind.VARRAY_SET |
            IntrinsicKind.ARRAY_ACQUIRE_RAW_DATA | IntrinsicKind.ARRAY_RELEASE_RAW_DATA => ExprKind.TRY_INTRINSIC
        case IntrinsicKind.ARRAY_SIZE | IntrinsicKind.ARRAY_GET_UNCHECKED |
            IntrinsicKind.ARRAY_SET_UNCHECKED | IntrinsicKind.ARRAY_GET_REF_UNCHECKED |
            IntrinsicKind.BEGIN_CATCH => ExprKind.INTRINSIC
        case _ => ExprKind.INVALID
    }
}
