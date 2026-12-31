package cjcj::chir.translate

import cjcj::chir.*
import cjcj::ast.TypeSubst
import std.collection.*
import std.core.Box as CoreBox
import std.sort.*
import std.sync.AtomicInt64
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.Decl as AstDecl
import cjcj::ast.FuncDecl as AstFuncDecl
import cjcj::ast.GenericsTy as AstGenericsTy
import cjcj::ast.Node as AstNode
import cjcj::ast.Ty as AstTy
import cjcj::ast.VisitAction as AstVisitAction
import cjcj::ast.Walker as AstWalker

private func ArenaASTFunctionBodyEstimate(decl: AstDecl): Int64 {
    let fn = (decl as AstFuncDecl) ?? return 0
    let body = fn.funcBody ?? return 0
    let count = CoreBox<Int64>(0)
    AstWalker(body, localVisits: true, visitPre: { _: AstNode =>
        count.value++
        AstVisitAction.WALK_CHILDREN
    }).Walk()
    return count.value
}

extend ArenaAST2CHIR {
    private func DiscoverLoweringGenericBounds(root: AstNode, skipRootIds: HashSet<Int64>,
        sharedSeen!: Option<HashSet<Int64>> = None, localVisits!: Bool = false): Option<ArrayList<AstFuncDecl>> {
        let seen = sharedSeen ?? HashSet<Int64>()
        if (!seen.add(root.objectId)) { return None }
        let worklist = ArrayList<AstNode>([root])
        let found = CoreBox<Option<ArrayList<AstFuncDecl>>>(None)
        var idx: Int64 = 0
        while (idx < worklist.size) {
            let current = worklist[idx]
            idx++
            AstWalker(current, localVisits: localVisits || usesMono, visitPre: { node: AstNode =>
                if (let Some(fn) <- (node as AstFuncDecl)) {
                    if ((let Some(body) <- fn.funcBody) && (let Some(_) <- body.generic)) {
                        let list = if (let Some(existing) <- found.value) {
                            existing
                        } else {
                            let fresh = ArrayList<AstFuncDecl>()
                            found.value = Some(fresh)
                            fresh
                        }
                        list.add(fn)
                    }
                    if (fn.TestAttr(AstAttribute.GENERIC) && (let Some(lookup) <- clonesOf)) {
                        var insts = lookup(fn)
                        if (insts.isEmpty()) {
                            if (let Some(genericDecl) <- fn.genericDecl) {
                                insts = lookup(genericDecl)
                            }
                        }
                        for (inst in insts) {
                            if (skipRootIds.contains(inst.objectId)) { continue }
                            if (seen.add(inst.objectId)) { worklist.add(inst) }
                        }
                    }
                }
                return AstVisitAction.WALK_CHILDREN
            }).Walk()
        }
        return found.value
    }

    private func ApplyLoweringGenericBounds(fn: AstFuncDecl, seenGenericFuncs: HashSet<Int64>): Unit {
        if (!seenGenericFuncs.add(fn.objectId)) { return }
        if (let Some(body) <- fn.funcBody) {
            if (let Some(generic) <- body.generic) {
                // Instantiation retains the parameter declarations but substitutes their
                // types (e.g. T -> Int64). Only residual generic types have bounds to freeze.
                // Missing/invalid Sema types are still errors, not instantiated parameters.
                let genericTys = ArrayList<AstGenericsTy>()
                for (param in generic.typeParameters) {
                    let paramTy = RequireAstTy(param)
                    if (!AstTy.IsTyCorrect(paramTy)) {
                        throw IllegalStateException("lowering generic parameter has invalid Sema type: ${param.identifier.Val()}")
                    }
                    let _ = chirType.TranslateType(paramTy)
                    if (let Some(genericTy) <- (paramTy as AstGenericsTy)) {
                        genericTys.add(genericTy)
                    }
                }
                for (genericTy in genericTys) {
                    chirType.FillGenericArgType(genericTy)
                }
            }
        }
    }

    func TranslateFunctionBodies(arena: ChirArenaPackage,
        bodies: ArrayList<(AstDecl, FuncId, Option<TypeSubst>)>, workers: Int64): Unit {
        let workerCount = if (opts.disableLoweringConcurrency || opts.codegenDebugMode) { 1 } else { workers }
        let items = ArrayList<(AstDecl, FuncId, Option<TypeSubst>)>()
        let scheduled = HashSet<FuncId>()
        let rootIds = HashSet<Int64>()
        for ((decl, fn, activeSubst) in bodies) {
            let id = fn
            if (arena.HasBody(id) || !scheduled.add(id)) { continue }
            items.add((decl, fn, activeSubst))
            rootIds.add(decl.objectId)
        }
        let itemCount = items.size
        if (itemCount == 0) { return }
        let bodySizes = Array<Int64>(itemCount, repeat: 0)
        let seenGenericFuncs = HashSet<Int64>()
        if (workerCount > 1 && itemCount > 1) {
            let discovered = Array<Option<ArrayList<AstFuncDecl>>>(itemCount, repeat: None)
            // Specializations share their declaration AST. Estimate its size
            // once, in the worker already responsible for discovering bounds.
            let first = HashMap<Int64, Int64>()
            let source = Array<Int64>(itemCount, { i =>
                let key = items[i][0].objectId
                if (let Some(index) <- first.get(key)) { return index }
                first[key] = i
                i
            })
            ArenaRunSlotWorkers(itemCount, workerCount, { _ =>
                { i: Int64 =>
                    let decl = items[i][0]
                    if (source[i] == i) {
                        bodySizes[i] = ArenaASTFunctionBodyEstimate(decl)
                        discovered[i] = DiscoverLoweringGenericBounds(decl, rootIds, localVisits: true)
                    }
                }
            })
            for (i in 0..itemCount) {
                bodySizes[i] = bodySizes[source[i]]
                if (let Some(fns) <- discovered[i]) {
                    for (fnDecl in fns) { ApplyLoweringGenericBounds(fnDecl, seenGenericFuncs) }
                }
            }
        } else {
            let sharedSeen = HashSet<Int64>()
            for (i in 0..itemCount) {
                let decl = items[i][0]
                bodySizes[i] = ArenaASTFunctionBodyEstimate(decl)
                if (let Some(fns) <- DiscoverLoweringGenericBounds(decl, rootIds, sharedSeen: Some(sharedSeen))) {
                    for (fnDecl in fns) { ApplyLoweringGenericBounds(fnDecl, seenGenericFuncs) }
                }
            }
        }
        // LPT keeps the largest bodies visible first, while the cursor lets idle
        // workers claim the next body instead of waiting behind a static range.
        // The original item index remains the tie-break and output key.
        let schedule = Array<Int64>(itemCount, { i => i })
        sort(schedule, by: { left: Int64, right: Int64 =>
            if (bodySizes[left] != bodySizes[right]) {
                return bodySizes[right].compare(bodySizes[left])
            }
            return left.compare(right)
        }, stable: true)
        let slots = min(max(1, workerCount), itemCount)
        let baseExceptionType = ResolveBaseExceptionObjectType()
        let packageInit = arena.initFunc
        let names = ArenaBodyNames(arena.typeArena)
        let contexts = Array<ArenaBodyTranslationContext>(slots, { slot =>
            let ctx = ArenaBodyTranslationContext(arena.typeArena, chirType, isComputingAnnos,
                mono: mono.map({ registry => ArenaMonoFunctions(registry, UInt64(slot)) }))
            ctx
        })
        let output = Array<Option<ArenaBodyBuilder>>(itemCount, repeat: None)
        let owners = Array<Int64>(itemCount, repeat: -1)
        let errors = Array<Option<(Int64, Exception)>>(slots, repeat: None)
        let next = AtomicInt64(0)
        arena.WithMethodIndex({ =>
            ArenaRunSlotWorkers(slots, slots, { _ =>
                { slot: Int64 =>
                    let ctx = contexts[slot]
                    var current = -1i64
                    try {
                        while (true) {
                            let rank = next.fetchAdd(1)
                            if (rank >= itemCount) { break }
                            let i = schedule[rank]
                            current = i
                            ctx.mono?.manager.BeginBodySlot(i)
                            ctx.state.Reset()
                            let (decl, fn, subst) = items[i]
                            let body = ChirFuncArena(arena.typeArena, functionId: fn)
                            let emit = ArenaBodyBuilder(body, arena.typeArena, ctx.pool, names: names)
                            let translator = Translator(arena, ctx.chirType, globalCache, emit, fn, opts,
                                localConstVars, localConstFuncs, clonesOf, overrideSrcFuncResolver, packageInit,
                                baseExceptionType, ctx.state, ctx.mono, subst)
                            if (translator.Lower(decl)) {
                                output[i] = Some(emit)
                                owners[i] = slot
                            }
                        }
                    } catch (e: Exception) {
                        errors[slot] = Some((current, e))
                    }
                }
            })
        })
        for (error in errors) {
            if (let Some((index, failure)) <- error && index >= 0) {
                var firstIndex = index
                var firstFailure = failure
                for (other in errors) {
                    if (let Some((otherIndex, otherFailure)) <- other && otherIndex >= 0 && otherIndex < firstIndex) {
                        firstIndex = otherIndex
                        firstFailure = otherFailure
                    }
                }
                throw firstFailure
            }
        }
        let remaps = contexts.map({ ctx => ctx.pool.CommitTo(arena.typeArena) })
        for (i in 0..contexts.size) { chirType.MergeFrom(contexts[i].chirType, remaps[i]) }
        // Retyped literals can intern constants. Patch those bodies in the
        // original order, and leave only body-local writes for the workers.
        for (i in 0..itemCount) {
            if (let Some(emit) <- output[i] && emit.body.HasPendingLiteralRetypes()) {
                emit.body.PatchProvisionalIds(remaps[owners[i]])
            }
        }
        ArenaRunSlotWorkers(itemCount, workerCount, { _ =>
            { i: Int64 =>
                if (let Some(emit) <- output[i]) {
                    emit.body.PatchProvisionalIds(remaps[owners[i]])
                    emit.body.Freeze()
                }
            }
        })
        for (i in 0..itemCount) {
            if (let Some(emit) <- output[i]) {
                output[i] = None
                let body = emit.body
                let id = body.FunctionId()
                for ((block, term) in emit.maybeUnreachable) {
                    arena.maybeUnreachable[(UInt64(id) << 32) | UInt64(block)] = term
                }
                PublishBody(arena, body)
                directTranslatedCount++
            }
        }
    }

    func EmitInitializer(arena: ChirArenaPackage, fn: FuncId, lower: (Translator) -> Unit,
        unitSlot!: Bool = true, existing!: Option<ChirFuncArena> = None): Unit {
        let types = arena.typeArena
        let pool = ArenaLocalInternPool(types)
        let body = existing ?? ChirFuncArena(types, functionId: fn)
        let emit = ArenaBodyBuilder(body, types, pool)
        let worker = chirType.Fork(pool)
        let trans = Translator(arena, worker, globalCache, emit, fn, opts, localConstVars, localConstFuncs,
            clonesOf, overrideSrcFuncResolver, arena.initFunc, ResolveBaseExceptionObjectType(),
            ArenaFunctionValues(isComputingAnnos), mono, None)
        if (let Some(_) <- existing) {
            arena.DetachBody(fn)
            body.Unfreeze()
            trans.ResumeInitializer()
        } else {
            trans.BeginInitializer(unitSlot: unitSlot)
        }
        lower(trans)
        trans.FinishInitializer()
        let maps = pool.CommitTo(types)
        chirType.MergeFrom(worker, maps)
        body.PatchProvisionalIds(maps)
        for ((block, term) in emit.maybeUnreachable) {
            arena.maybeUnreachable[(UInt64(fn) << 32) | UInt64(block)] = term
        }
        var row = types.ReadFunction(fn)
        row.defined = true
        types.SetFunction(fn, row)
        PublishBody(arena, body)
        directTranslatedCount++
    }

    func PublishBody(arena: ChirArenaPackage, body: ChirFuncArena): Unit {
        if (chirWFC) {
            ChirArenaVerifier.Verify(body)
            VerifyArenaASTTerminators(body)
        }
        arena.AddFunctionBody(body.FunctionId(), body)
    }

    private func ResolveBaseExceptionObjectType(): Option<ChirTypeId> {
        let objectTy = types.GetObjectTy()
        if (objectTy != ARENA_INVALID_ID) { return types.GetRefTy(objectTy) }
        let anyTy = types.GetAnyTy()
        if (anyTy != ARENA_INVALID_ID) { return types.GetRefTy(anyTy) }
        // Standalone packages can provide their own exception root without
        // registering it as the core Object used by type queries.
        if (let Some(id) <- FindDefinition(arena, arena.name, "Object")) {
            let ty = types.ReadDefinition(id).typeId
            if (ty != ARENA_INVALID_ID && IsClass(types, ty)) { return types.GetRefTy(ty) }
        }
        return None
    }
}
