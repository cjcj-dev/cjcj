package cjcj::chir.opt

import cjcj::chir.*
import cjcj::basic.OptRemarks
import cjcj::basic.Linkage as BasicLinkage
import std.collection.*
import std.sort.sort
import cjcj::option.{GetHardwareConcurrency, OptimizationLevel}

private class ArenaDevirtScratch {
    private var protectedValues: Option<HashSet<ValId>> = None

    func ProtectedValues(body: ChirFuncArena): HashSet<ValId> {
        if (let Some(values) <- protectedValues) { return values }
        let values = ArenaOptProtectedValues(body)
        protectedValues = Some(values)
        return values
    }
}

// Upper bound on speculative (guarded) sites per caller in open-world builds.
let ARENA_OPEN_WORLD_GUARDS_PER_CALLER = 8

// Bounds on revisiting the bodies that late inlining edited.
let ARENA_LATE_DEVIRT_ROUNDS = 2

let ARENA_LATE_DEVIRT_INLINES = 16

public class ArenaDevirtualization {
    public static func RunOnPackage(pkg: ChirArenaPackage, closedWorld!: Bool = false,
        jobs!: Int64 = Int64(GetHardwareConcurrency())): Int64 {
        let (changed, _) = RunOnPackageWithCandidates(pkg, closedWorld: closedWorld, jobs: jobs)
        return changed
    }

    // `changedBodies` receives every function whose body this pass edited.
    public static func RunOnPackageWithCandidates(pkg: ChirArenaPackage, instantiatedOnly!: Bool = false,
        closedWorld!: Bool = false, jobs!: Int64 = Int64(GetHardwareConcurrency()),
        inlineFrozen!: Bool = false, inlineDirect!: Bool = false,
        optimizationLevel!: OptimizationLevel = OptimizationLevel.O2,
        changedBodies!: HashSet<FuncId> = HashSet<FuncId>(),
        hotFuncs!: Array<FuncId> = []): (Int64, Bool) {
        let profileHot = HashSet<FuncId>(hotFuncs)
        let types = pkg.typeArena
        let candidates = Array<Option<ArrayList<ExprId>>>(Int64(types.FunctionCount()), repeat: None)
        types.WithReadOnlyTypes({ =>
            ArenaForEachFunction(pkg, jobs, { id, body =>
                if (instantiatedOnly) {
                    let fn = types.ReadFunction(id)
                    if (!ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.GENERIC_INSTANTIATED)) {
                        if (fn.owner == ARENA_INVALID_ID) { return }
                        let owner = types.ReadDefinition(fn.owner)
                        if (!ArenaOptAttr(owner.attrBits, owner.attrHigh, Attribute.GENERIC_INSTANTIATED)) { return }
                    }
                }
                candidates[Int64(id)] = DispatchCalls(body)
            })
        })
        if (!candidates.any({ calls => calls.isSome() })) { return (0, false) }

        // Resolving the parents of a concrete factory return can intern types.
        let factoryReturns = ArenaFactoryReturns(pkg)
        let tables = types.WithReadOnlyTypes({ =>
            ArenaDispatchTables(types, forResolution: true, metadata: Some(pkg.wireMetadata))
        })
        let name = types.strings.Intern(pkg.name)
        let calls = Array<Option<ArrayList<ExprId>>>(candidates.size, repeat: None)
        let bodies = pkg.SnapshotBodies()
        types.RunTypeWorkers(bodies.size, jobs, { i, subtypes =>
            if (let Some(sites) <- candidates[i]) {
                calls[i] = Some(Run(bodies[i].getOrThrow(), sites, tables, closedWorld, name, subtypes, factoryReturns))
            }
        }, { i, maps =>
            let body = bodies[i].getOrThrow()
            if (body.hasProvisionalIds) {
                body.PatchProvisionalIds(maps)
                VerifyEdits(body)
            }
        })
        var changed = 0i64
        var hadCandidates = false
        let frozen = ArenaFrozenInstances(pkg)
        let callers = ArrayList<(ChirFuncArena, ArrayList<ExprId>)>()
        let directCallers = ArrayList<(ChirFuncArena, ArrayList<ExprId>)>()
        let guarded = ArrayList<(ChirFuncArena, ArrayList<ExprId>)>()
        for (i in 0..calls.size) {
            let edits = calls[i] ?? continue
            hadCandidates = true
            // Expand only in the late pass, after ordinary CHA and inlining.
            // Snapshot loop membership before splitting blocks for the guards.
            let arms = ArrayList<ExprId>()
            if (inlineDirect && pkg.nativeTypeGuards) {
                let body = pkg.GetBody(UInt32(i)).getOrThrow()
                let caller = types.ReadFunction(UInt32(i))
                if (!ArenaOptAttr(caller.attrBits, caller.attrHigh, Attribute.CONST) &&
                    !ArenaOptAttr(caller.attrBits, caller.attrHigh, Attribute.IMPORTED)) {
                    var guardSubtypes: Option<HashMap<UInt64, Bool>> = None
                    var arrayTypes: Option<ArenaLocalArrayElementTypes> = None
                    let hotSites = HashSet<ExprId>()
                    let sites = candidates[i].getOrThrow()
                    let callerIsProfileHot = profileHot.contains(UInt32(i))
                    if (optimizationLevel == OptimizationLevel.O2 || optimizationLevel == OptimizationLevel.O3) {
                        let loops = ArenaInlineLoopBlocks(body)
                        for (expr in sites where !body.IsDeleted(expr)) {
                            if (callerIsProfileHot || loops[Int64(body.ReadLink(expr).parent)]) {
                                hotSites.add(expr)
                            }
                        }
                    }
                    // Visit hot (loop / profile-hot) sites before cold sites so
                    // cold calls earlier in the caller cannot exhaust armBudget.
                    let orderedSites = ArrayList<ExprId>()
                    for (expr in sites) {
                        if (hotSites.contains(expr)) { orderedSites.add(expr) }
                    }
                    for (expr in sites) {
                        if (!hotSites.contains(expr)) { orderedSites.add(expr) }
                    }
                    for (expr in orderedSites) {
                        let hot = hotSites.contains(expr)
                        let armBudget = if (hot) { 12 } else { ARENA_OPEN_WORLD_GUARDS_PER_CALLER }
                        if (!closedWorld && arms.size >= armBudget) { continue }
                        if (body.IsDeleted(expr)) { continue }
                        let site = ArenaKind(body, expr)
                        if (site != ExprKind.INVOKE && site != ExprKind.TRY_INVOKE) { continue }
                        var (targets, exhaustive) = tables.GuardTargets(body, expr, name, closedWorld, hot, pkg)
                        var valid = if (tables.InterfaceSite(body, expr)) {
                            !targets.isEmpty()
                        } else if (closedWorld) {
                            targets.size >= 2
                        } else {
                            targets.size == 1
                        }
                        if (!valid || (hot && !exhaustive && targets.size >= 2)) {
                            let st = guardSubtypes ?? HashMap<UInt64, Bool>()
                            guardSubtypes = Some(st)
                            let at = arrayTypes ?? ArenaLocalArrayElementTypes(body,
                                ArenaTypeAnalysis(body, subtypes: st, factoryReturns: factoryReturns), st)
                            arrayTypes = Some(at)
                            let elemTypes = at.ElementTypes(body.Operand(expr, 1))
                            if (elemTypes.size >= 2 && elemTypes.size <= 4) {
                                let exactArms = tables.ExactSetGuardTargets(body, expr, elemTypes, name,
                                    closedWorld, st)
                                if (exactArms.size == elemTypes.size) {
                                    targets = exactArms
                                    exhaustive = true
                                    valid = true
                                }
                            }
                        }
                        if (!valid) { continue }
                        if (!profileHot.isEmpty() && targets.size >= 2) {
                            let prioritized = ArrayList<ArenaGuardArm>()
                            for (arm in targets) {
                                if (profileHot.contains(arm.target)) { prioritized.add(arm) }
                            }
                            if (!prioritized.isEmpty() && prioritized.size < targets.size) {
                                for (arm in targets) {
                                    if (!profileHot.contains(arm.target)) { prioritized.add(arm) }
                                }
                                targets = prioritized
                            }
                        }
                        if (!closedWorld) {
                            if (arms.size + targets.size > armBudget) { continue }
                            // An exported body must not acquire a package-local symbol reference.
                            if (pkg.FunctionLinkTypeInfo(UInt32(i)) != BasicLinkage.INTERNAL) {
                                var local = false
                                for (arm in targets) {
                                    if (pkg.FunctionLinkTypeInfo(arm.target) == BasicLinkage.INTERNAL) { local = true }
                                }
                                if (local) { continue }
                            }
                        }
                        GuardDispatch(body, expr, targets, arms, exhaustive: exhaustive)
                        if (OptRemarks.IsEnabled()) {
                            OptRemarks.Record("devirt", true, ArenaRemarkName(types, body.FunctionId()),
                                "guarded", "targets=${targets.size} site=${expr}")
                        }
                    }
                    if (!arms.isEmpty()) {
                        edits.add(all: arms)
                    }
                }
            }
            changed += edits.size
            if (edits.isEmpty()) { continue }
            let body = pkg.GetBody(UInt32(i)).getOrThrow()
            ArenaOptClearWirePredecessors(pkg, body)
            changedBodies.add(UInt32(i))
            let armIndex = HashMap<ExprId, Int64>()
            for (k in 0..arms.size) { armIndex[arms[k]] = k }
            let specialized = ArrayList<ExprId>()
            let direct = ArrayList<ExprId>()
            for (expr in edits) {
                if (let Some(monoApply) <- frozen.FindExistingMono(body, expr)) {
                    if (let Some(k) <- armIndex.get(expr)) { arms[k] = monoApply }
                    if (inlineDirect) { direct.add(monoApply) }
                } else if (let Some(apply) <- frozen.Specialize(body, expr, tables)) {
                    if (let Some(k) <- armIndex.get(expr)) { arms[k] = apply }
                    specialized.add(apply)
                } else if (inlineDirect && pkg.GetBody(body.ReadValue(body.Operand(expr, 0)).meta).isSome()) {
                    direct.add(expr)
                }
            }
            if (!arms.isEmpty()) { guarded.add((body, arms)) }
            if (!specialized.isEmpty()) { callers.add((body, specialized)) }
            if (!direct.isEmpty()) { directCallers.add((body, direct)) }
        }
        let frozenSubtypes = HashMap<UInt64, Bool>()
        for (id in frozen.functions) {
            let body = pkg.GetBody(id).getOrThrow()
            let sites = DispatchCalls(body) ?? continue
            let edits = Run(body, sites, tables, closedWorld, name, frozenSubtypes, factoryReturns).size
            if (edits != 0) { changedBodies.add(id) }
            changed += edits
        }
        if (inlineFrozen && (!callers.isEmpty() || !directCallers.isEmpty())) {
            let inliner = ArenaFunctionInline(pkg, policy: ArenaInlinePolicy(optimizationLevel: optimizationLevel,
                alwaysInline: frozen.functions.toArray(), hotFuncs: hotFuncs), jobs: jobs)
            for (id in frozen.functions) {
                let body = pkg.GetBody(id).getOrThrow()
                for (expr in 0..body.ExprCount()) {
                    if (inliner.TryInline(body, expr)) { changedBodies.add(id) }
                }
                body.Freeze(verify: ChirArenaVerifier.ShouldVerifyByDefault())
                body.Unfreeze()
            }
            let edited = MapPassInputs<(ChirFuncArena, ArrayList<ExprId>), Bool>(callers, jobs, { caller =>
                let (body, expressions) = caller
                let effects = ArenaOptEffectMap()
                var changed = false
                for (expr in expressions) {
                    if (inliner.TryInline(body, expr, localEffects: Some(effects))) { changed = true }
                }
                if (changed) {
                    body.Freeze(verify: ChirArenaVerifier.ShouldVerifyByDefault())
                    body.Unfreeze()
                }
                changed
            })
            for (i in 0..edited.size) {
                if (edited[i]) {
                    ArenaOptClearWirePredecessors(pkg, callers[i][0])
                    changedBodies.add(callers[i][0].FunctionId())
                }
            }
            // A callee can also contain edited sites. Clone these bodies serially.
            if (!guarded.isEmpty()) { inliner.InlineGuardedDispatch(guarded, changedBodies) }
            for ((body, expressions) in directCallers) {
                let effects = ArenaOptEffectMap()
                var inlined = 0i64
                for (expr in expressions) {
                    if (inlined >= 64) { break }
                    if (inliner.TryInline(body, expr, count: inlined, localEffects: Some(effects))) { inlined++ }
                }
                if (inlined != 0) {
                    changedBodies.add(body.FunctionId())
                    body.Freeze(verify: ChirArenaVerifier.ShouldVerifyByDefault())
                    body.Unfreeze()
                    ArenaOptClearWirePredecessors(pkg, body)
                }
            }
            if (inlineDirect) {
                changed += RevisitInlined(pkg, inliner, changedBodies, { body, sites =>
                    let rawEdits = Run(body, sites, tables, closedWorld, name, frozenSubtypes, factoryReturns)
                    let rewritten = ArrayList<ExprId>(rawEdits.size)
                    for (expr in rawEdits) {
                        rewritten.add(frozen.FindExistingMono(body, expr) ?? expr)
                    }
                    rewritten
                })
            }
        }
        if (changed != 0) { pkg.MarkGlobalUsesDirty() }
        return (changed, hadCandidates)
    }

    // A callee inlined by the late pass can contain a dispatch whose receiver
    // only the caller knows. No later pass resolves it, so revisit the edited
    // bodies, serially and in id order, for a bounded number of rounds.
    private static func RevisitInlined(pkg: ChirArenaPackage, inliner: ArenaFunctionInline, changedBodies: HashSet<FuncId>,
        resolve: (ChirFuncArena, ArrayList<ExprId>) -> ArrayList<ExprId>): Int64 {
        var changed = 0i64
        var work = ArrayList<FuncId>(changedBodies.toArray())
        sort(work)
        for (_ in 0..ARENA_LATE_DEVIRT_ROUNDS) {
            let next = ArrayList<FuncId>()
            for (id in work) {
                let body = pkg.GetBody(id) ?? continue
                let sites = DispatchCalls(body) ?? continue
                let edits = resolve(body, sites)
                if (edits.isEmpty()) { continue }
                changed += edits.size
                let effects = ArenaOptEffectMap()
                var inlined = 0i64
                for (expr in edits) {
                    if (inlined >= ARENA_LATE_DEVIRT_INLINES) { break }
                    if (inliner.TryInline(body, expr, count: inlined, localEffects: Some(effects))) { inlined++ }
                }
                if (inlined != 0) {
                    VerifyEdits(body)
                    next.add(id)
                }
                ArenaOptClearWirePredecessors(pkg, body)
            }
            if (next.isEmpty()) { break }
            work = next
        }
        return changed
    }

    private static func GuardDispatch(body: ChirFuncArena, expr: ExprId, targets: ArrayList<ArenaGuardArm>,
        edits: ArrayList<ExprId>, exhaustive!: Bool = false): Unit {
        let types = (body.Types() as ChirTypeArena).getOrThrow()
        if (targets.isEmpty() || (exhaustive && targets.size < 2)) { return }
        let row = body.ReadExpr(expr)
        let result = body.ReadValue(row.result)
        let used = result.userLen != 0
        if (ArenaOptKind(types, result.typeId, TypeKind.TYPE_NOTHING) ||
            (used && ArenaOptKind(types, result.typeId, TypeKind.TYPE_UNIT)) ||
            ArenaOptProtectedValues(body).contains(row.result)) { return }
        // Fail closed: every guarded direct call must pass the rewrite verifier
        // against its proven leaf receiver before the CFG is touched.
        let verified = HashMap<UInt64, Bool>()
        for (arm in targets) {
            if (arm.target == ARENA_INVALID_ID || UInt64(arm.target) >= UInt64(types.FunctionCount()) ||
                arm.concrete == ARENA_INVALID_ID ||
                !VerifyDevirtRewrite(types, body, expr, arm.target, arm.concrete, false, verified)) {
                return
            }
        }
        body.Unfreeze()
        var test = body.ReadLink(expr).parent
        let group = body.ReadBlock(test).group
        // A TRY_INVOKE terminates its block. Every arm and any fallback keep the
        // original exception successor. A dead result lets each arm reuse the
        // original normal successor; a used one gets a per-arm success block
        // that stores into the merge slot, and `join` loads it before falling
        // through to the original normal successor.
        let throwing = body.IsTerminator(expr)
        let successor = body.FirstSuccessor(expr)
        let normal = if (throwing) { body.Operand(expr, successor) } else { ARENA_INVALID_ID }
        let join = if (throwing && !used) { ARENA_INVALID_ID } else { body.CreateBlock(group) }
        let loc = row.packedLoc
        let slot = if (used) {
            let address = body.CreateValue(ARENA_LOCAL, ArenaOptRef(types, result.typeId))
            body.InsertBefore(expr, ExprKind.ALLOCATE, [], result: address, payload: [UInt64(result.typeId)], loc: loc)
            let merged = body.CreateValue(ARENA_LOCAL, result.typeId)
            body.AppendExpr(join, ExprKind.LOAD, [address], result: merged, loc: loc)
            body.ReplaceUses(row.result, merged)
            address
        } else { ARENA_INVALID_ID }
        if (throwing && used) { body.AppendExpr(join, ExprKind.GOTO, [normal], loc: loc) }
        let finish = { block: BlockId, value: ValId =>
            if (used) { body.AppendExpr(block, ExprKind.STORE, [value, slot], loc: loc) }
            body.AppendExpr(block, ExprKind.GOTO, [body.ReadBlock(join).value], loc: loc)
        }
        while (body.ReadLink(expr).next != ARENA_INVALID_ID) {
            body.MoveExpr(body.ReadLink(expr).next, join)
        }
        let receiver = body.Operand(expr, 1)
        let args = ArenaOptOperands(body, expr)
        let fallback = if (exhaustive) {
            body.RemoveExpr(expr)
            ARENA_INVALID_ID
        } else {
            let fb = body.CreateBlock(group)
            body.MoveExpr(expr, fb)
            if (!throwing) {
                finish(fb, row.result)
            } else if (used) {
                let landed = body.CreateBlock(group)
                body.ReplaceSuccessor(expr, 0, landed)
                finish(landed, row.result)
            }
            fb
        }
        let bool = ArenaSmallOptType(types, TypeKind.TYPE_BOOLEAN)
        // RTTI is an unmanaged TypeInfo pointer. Use its actual representation
        // for equality, since the Unit placeholder for static dispatch would
        // make all comparisons fold to true.
        var pointer = TypeSlot()
        pointer.kind = UInt8(TypeKindIndex(TypeKind.TYPE_CPOINTER))
        let rtti = types.InternType(pointer, [ArenaSmallOptType(types, TypeKind.TYPE_VOID)])
        let actual = body.CreateValue(ARENA_LOCAL, rtti)
        body.AppendExpr(test, ExprKind.GET_RTTI, [receiver], result: actual, loc: loc)
        for (i in 0..targets.size) {
            let arm = targets[i]
            let fn = types.ReadFunction(arm.target)
            let concrete = arm.concrete
            let isLastExhaustive = exhaustive && i + 1 == targets.size
            let hit = if (isLastExhaustive) {
                test
            } else {
                let hitBlock = body.CreateBlock(group)
                let miss = if (!exhaustive && i + 1 == targets.size) { fallback } else { body.CreateBlock(group) }
                let expected = body.CreateValue(ARENA_LOCAL, rtti)
                body.AppendExpr(test, ExprKind.GET_RTTI_STATIC, [], result: expected, payload: [UInt64(concrete)],
                    loc: loc)
                let matches = body.CreateValue(ARENA_LOCAL, bool)
                body.AppendExpr(test, ExprKind.EQUAL, [actual, expected], result: matches, payload: [0u64], loc: loc)
                body.AppendExpr(test, ExprKind.BRANCH, [matches, body.ReadBlock(hitBlock).value,
                    body.ReadBlock(miss).value], payload: [0u64], loc: loc)
                test = miss
                hitBlock
            }
            args[0] = body.CreateValue(ARENA_FUNCTION, fn.signature, meta: arm.target)
            let selfTy = types.TypeArgument(fn.signature, 0)
            let leafRefTy = ArenaOptRef(types, concrete)
            let receiverTy = body.ReadValue(receiver).typeId
            if (selfTy == leafRefTy) {
                args[1] = body.CreateValue(ARENA_LOCAL, selfTy)
                body.AppendExpr(hit, ExprKind.CLASS_STATIC_CAST, [receiver], result: args[1], loc: loc)
            } else if (receiverTy == selfTy) {
                args[1] = receiver
            } else {
                let leafCast = body.CreateValue(ARENA_LOCAL, leafRefTy)
                body.AppendExpr(hit, ExprKind.CLASS_STATIC_CAST, [receiver], result: leafCast, loc: loc)
                args[1] = body.CreateValue(ARENA_LOCAL, selfTy)
                body.AppendExpr(hit, ExprKind.CLASS_STATIC_CAST, [leafCast], result: args[1], loc: loc)
            }
            let value = body.CreateValue(ARENA_LOCAL, result.typeId)
            let landed = if (throwing && used) { body.CreateBlock(group) } else { ARENA_INVALID_ID }
            if (throwing) { args[Int64(successor)] = if (used) { body.ReadBlock(landed).value } else { normal } }
            let kind = if (throwing) { ExprKind.TRY_APPLY } else { ExprKind.APPLY }
            edits.add(body.AppendExpr(hit, kind, args, result: value,
                payload: [0u64, UInt64(concrete), 0u64], loc: loc))
            if (!throwing) { finish(hit, value) } else if (used) { finish(landed, value) }
        }
        body.Freeze(verify: ChirArenaVerifier.ShouldVerifyByDefault())
        body.Unfreeze()
    }

    private static func DispatchCalls(body: ChirFuncArena): Option<ArrayList<ExprId>> {
        var calls: Option<ArrayList<ExprId>> = None
        for (expr in 0..body.ExprCount()) {
            let row = body.ReadExpr(expr)
            if ((row.flags & ARENA_DELETED) != 0 || !ArenaOptDispatch(ArenaExprKind(row.kind))) { continue }
            let sites = calls ?? ArrayList<ExprId>()
            sites.add(expr)
            calls = Some(sites)
        }
        return calls
    }

    private static func Run(body: ChirFuncArena, calls: ArrayList<ExprId>, tables: ArenaDispatchTables,
        closedWorld: Bool, packageName: StrId,
        subtypes: HashMap<UInt64, Bool>, factoryReturns: HashMap<FuncId, ChirTypeId>): ArrayList<ExprId> {
        let edits = ArrayList<ExprId>()
        let scratch = ArenaDevirtScratch()
        let facts = ArenaTypeAnalysis(body, subtypes: subtypes, factoryReturns: factoryReturns)
        let arrayTypes = ArenaLocalArrayElementTypes(body, facts, subtypes)
        for (expr in calls) {
            if (let Some(edit) <- ResolveCall(body, expr, facts, arrayTypes, tables, closedWorld, packageName,
                subtypes, scratch)) {
                edits.add(edit)
                if (OptRemarks.IsEnabled()) {
                    ArenaCallRemark(body, expr, body.ReadValue(body.Operand(edit, 0)).meta, "devirt", true, "direct-call")
                }
            } else if (OptRemarks.IsEnabled()) {
                // PossibleTargets starts with the fallback declaration, which may be abstract.
                let targets = tables.PossibleTargets(body, expr)
                var reason = "unknown-receiver"
                for (i in 2..targets.size where targets[i] != targets[1]) {
                    reason = "multiple-targets"
                    break
                }
                ArenaCallRemark(body, expr, targets[0], "devirt", false, reason)
            }
        }
        if (!edits.isEmpty() && !body.hasProvisionalIds) { VerifyEdits(body) }
        return edits
    }

    private static func VerifyEdits(body: ChirFuncArena): Unit {
        body.Freeze(verify: ChirArenaVerifier.ShouldVerifyByDefault())
        body.Unfreeze()
    }

    private static func ResolveCall(body: ChirFuncArena, expr: ExprId, analysis: ArenaTypeAnalysis,
        arrayTypes: ArenaLocalArrayElementTypes, tables: ArenaDispatchTables, closedWorld: Bool,
        packageName: StrId, subtypes: HashMap<UInt64, Bool>, scratch: ArenaDevirtScratch): Option<ExprId> {
        let kind = ArenaExprKind(body.ReadExpr(expr).kind)
        let staticCall = kind == ExprKind.INVOKESTATIC || kind == ExprKind.TRY_INVOKESTATIC
        let value = body.Operand(expr, 1)
        if (!staticCall && (let Some(apply) <- ResolveBoxedCall(body, expr, value, tables, subtypes, scratch))) {
            return apply
        }
        let base = ArenaOptValueType(body.Types(), body.ReadValue(value).typeId)
        if (!staticCall && base == ARENA_INVALID_ID) { return None }
        var concrete = if (!staticCall) { analysis.ConcreteType(value) } else {
            let def = body.ReadValue(value).defExpr
            if (def == ARENA_INVALID_ID || ArenaExprKind(body.ReadExpr(def).kind) != ExprKind.GET_RTTI_STATIC) {
                return None
            }
            ArenaOptStripRefs(body.Types(), ArenaPayloadType(body, def))
        }
        var (callee, receiver) = tables.Resolve(body, expr, concrete, base, closedWorld, packageName, subtypes)
        if (!staticCall && concrete == ARENA_INVALID_ID && (callee == ARENA_INVALID_ID || receiver == ARENA_INVALID_ID)) {
            let elemTypes = arrayTypes.ElementTypes(value)
            if (elemTypes.size == 1) {
                concrete = elemTypes[0]
                let (elemCallee, elemReceiver) = tables.Resolve(body, expr, concrete, base, closedWorld,
                    packageName, subtypes)
                callee = elemCallee
                receiver = elemReceiver
            } else if (elemTypes.size > 1) {
                var sharedCallee = ARENA_INVALID_ID
                var sharedReceiver = ARENA_INVALID_ID
                var uniform = true
                for (elemTy in elemTypes) {
                    let (c, r) = tables.Resolve(body, expr, elemTy, base, closedWorld, packageName, subtypes)
                    if (c == ARENA_INVALID_ID || r == ARENA_INVALID_ID ||
                        (sharedCallee != ARENA_INVALID_ID && (c != sharedCallee || r != sharedReceiver))) {
                        uniform = false
                        break
                    }
                    sharedCallee = c
                    sharedReceiver = r
                }
                if (uniform && sharedCallee != ARENA_INVALID_ID) {
                    callee = sharedCallee
                    receiver = sharedReceiver
                }
            }
        }
        if (!staticCall && concrete == ARENA_INVALID_ID && (callee == ARENA_INVALID_ID || receiver == ARENA_INVALID_ID)) {
            // Inlining leaves `cast<Base -> I>(value)` in front of the call. The
            // operand's static type can prove a target that `I` alone cannot.
            let bound = ArenaReceiverBound(body, subtypes).Of(value)
            if (bound != ARENA_INVALID_ID && bound != base) {
                let (narrowCallee, narrowReceiver) = tables.Resolve(body, expr, concrete, bound, closedWorld,
                    packageName, subtypes)
                callee = narrowCallee
                receiver = narrowReceiver
            }
        }
        if (callee == ARENA_INVALID_ID || receiver == ARENA_INVALID_ID) { return None }
        // Generic owner parameters bind against the declaring ancestor. This in a
        // specialized body binds against the concrete receiver of the dispatch.
        let thisType = if (concrete == ARENA_INVALID_ID) { receiver } else { concrete }
        return Rewrite(body, expr, callee, receiver, thisType, staticCall, subtypes)
    }

    private static func ResolveBoxedCall(body: ChirFuncArena, expr: ExprId, boxed: ValId,
        tables: ArenaDispatchTables, subtypes: HashMap<UInt64, Bool>,
        scratch: ArenaDevirtScratch): Option<ExprId> {
        let value = body.ReadValue(boxed)
        let box = value.defExpr
        if (box == ARENA_INVALID_ID || ArenaExprKind(body.ReadExpr(box).kind) != ExprKind.BOX) {
            return None
        }
        let input = body.Operand(box, 0)
        let receiver = body.ReadValue(input).typeId
        let receiverKind = ArenaWireTypeKind(body.Types().ReadType(receiver).kind)
        if (!ArenaOptIsValueKind(receiverKind) || ArenaOptGeneric(body.Types(), receiver)) { return None }
        let target = tables.ResolveBoxedValue(body, expr, receiver, value.typeId)
        if (target == ARENA_INVALID_ID) { return None }
        let removeBox = value.userLen == 1 && !scratch.ProtectedValues(body).contains(boxed)
        let apply = Rewrite(body, expr, target, receiver, receiver, false, subtypes,
            boxedInput: Some(input), readBox: !removeBox) ?? return None
        if (removeBox) { body.RemoveExpr(box) }
        return apply
    }

    private static func Rewrite(body: ChirFuncArena, expr: ExprId, target: FuncId, receiver: ChirTypeId,
        thisType: ChirTypeId, staticCall: Bool, subtypes: HashMap<UInt64, Bool>,
        boxedInput!: Option<ValId> = None, readBox!: Bool = false): Option<ExprId> {
        let types = (body.Types() as ChirTypeArena).getOrThrow()
        if (!VerifyDevirtRewrite(types, body, expr, target, receiver, staticCall, subtypes)) { return None }
        let fn = types.ReadFunction(target)
        if (fn.signature == ARENA_INVALID_ID) { return None }
        let sig = types.ReadType(fn.signature)
        let generics = ArenaCallPayload(body, body.Payload(expr)).typeArgs
        let firstArg = if (staticCall) { 2u32 } else { 1u32 }
        let dataEnd = body.FirstSuccessor(expr)
        if (sig.argLen != dataEnd - firstArg + 1 || generics.len != fn.genericParams.len) { return None }
        let bindings = HashMap<ChirTypeId, ChirTypeId>()
        for (i in 0..generics.len) {
            bindings[types.DeclarationIdAt(fn.genericParams, i)] = generics.At(body, i)
        }
        if (fn.owner != ARENA_INVALID_ID) {
            let owner = types.ReadDefinition(fn.owner)
            let pattern = if (owner.extendedType == ARENA_INVALID_ID) { owner.typeId } else { owner.extendedType }
            if (owner.genericParams.len != 0 && !ArenaOptBind(types, pattern, receiver, bindings)) { return None }
        }
        let result = body.ReadExpr(expr).result
        let arguments = Array<ChirTypeId>(Int64(dataEnd - firstArg), repeat: ARENA_INVALID_ID)
        let conversions = Array<ExprKind>(arguments.size, repeat: ExprKind.INVALID)
        for (i in firstArg..dataEnd) {
            let expected = ArenaOptSubstitute(types, types.TypeArgument(fn.signature, i - firstArg), bindings)
            if (i == firstArg && (let Some(input) <- boxedInput)) {
                // Only by-value entries can use this rewrite. Other uses may
                // mutate the boxed copy, so read it at the original call site.
                if (expected != body.ReadValue(input).typeId) { return None }
                if (readBox) {
                    arguments[0] = expected
                    conversions[0] = ExprKind.UNBOX_TO_VALUE
                }
                continue
            }
            let actual = body.ReadValue(body.Operand(expr, i)).typeId
            let at = Int64(i - firstArg)
            arguments[at] = expected
            if (actual == expected) { continue }
            let self = !staticCall && i == firstArg
            let from = ArenaOptValueType(types, actual)
            let to = ArenaOptValueType(types, expected)
            let cast = if (self && from != ARENA_INVALID_ID && to != ARENA_INVALID_ID &&
                ArenaOptKind(types, from, TypeKind.TYPE_CLASS) && ArenaOptKind(types, to, TypeKind.TYPE_CLASS) &&
                (actual == from) == (expected == to) && ArenaCachedSubtype(types, receiver, to, subtypes)) {
                ExprKind.CLASS_STATIC_CAST
            } else { ArenaDevirtConversion(types, actual, expected) }
            if (cast == ExprKind.INVALID) { return None }
            conversions[at] = cast
        }
        let expectedRet = ArenaOptSubstitute(types, types.TypeArgument(fn.signature, sig.argLen - 1), bindings)
        var resultCast = ExprKind.INVALID
        if (result != ARENA_INVALID_ID) {
            let declared = body.ReadValue(result).typeId
            if (declared != expectedRet) {
                resultCast = ArenaDevirtConversion(types, expectedRet, declared)
                if (resultCast == ExprKind.INVALID) { return None }
            }
        }
        body.Unfreeze()
        let loc = body.ReadExpr(expr).packedLoc
        let callee = body.CreateValue(ARENA_FUNCTION, fn.signature, meta: target)
        let args = ArrayList<ValId>([callee])
        for (i in firstArg..body.OperandCount(expr)) { args.add(body.Operand(expr, i)) }
        if (!readBox && (let Some(input) <- boxedInput)) { args[1] = input }
        for (i in 0..conversions.size) {
            if (conversions[i] == ExprKind.INVALID) { continue }
            let converted = body.CreateValue(ARENA_LOCAL, arguments[i])
            body.InsertBefore(expr, conversions[i], [args[i + 1]], result: converted, loc: loc)
            args[i + 1] = converted
        }
        let throwing = body.IsTerminator(expr)
        let kind = if (throwing) { ExprKind.TRY_APPLY } else { ExprKind.APPLY }
        let payload = [generics.span.Pack(), UInt64(thisType), 0u64]
        if (resultCast == ExprKind.INVALID) { return Some(ArenaOptRewrite(body, expr, kind, args.toArray(), payload)) }

        let callResult = body.CreateValue(ARENA_LOCAL, expectedRet)
        let next = body.ReadLink(expr).next
        let block = body.ReadLink(expr).parent
        var success: BlockId = ARENA_INVALID_ID
        var continuation: ValId = ARENA_INVALID_ID
        if (throwing) {
            success = body.CreateBlock(body.ReadBlock(block).group)
            continuation = args[arguments.size + 1]
            args[arguments.size + 1] = body.ReadBlock(success).value
        }
        let apply = ArenaOptRewrite(body, expr, kind, args.toArray(), payload, resultOverride: Some(callResult))
        if (throwing) {
            body.AppendExpr(success, resultCast, [callResult], result: result, loc: loc)
            body.AppendExpr(success, ExprKind.GOTO, [continuation], loc: loc)
        } else if (next != ARENA_INVALID_ID) {
            body.InsertBefore(next, resultCast, [callResult], result: result, loc: loc)
        } else {
            body.AppendExpr(block, resultCast, [callResult], result: result, loc: loc)
        }
        return Some(apply)
    }
}
