package cjcj::sema

import std.collection.ArrayList
import std.sync.SyncCounter
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::utils.{TaskQueue, TaskResult}

private func MakeTypedParam(name: String, ty: Ty, isNamed!: Bool = false, hasInitial!: Bool = false,
    mode!: ASTMode = ASTMode.NOT): FuncParam {
    let param = FuncParam()
    param.identifier = SrcIdentifier(name)
    param.isNamedParam = isNamed
    param.SetTy(ty)
    if (hasInitial) { param.EnableAttr(Attribute.HAS_INITIAL) }
    if (mode != ASTMode.NOT) {
        let tn = RefType()
        tn.SetTy(ty)
        tn.modal = Some(ASTModalInfo(mode, INVALID_POSITION, INVALID_POSITION, INVALID_POSITION))
        tn.resolvedMode = mode
        param.typeNode = Some(tn)
    }
    return param
}

private func MakeConcreteFuncDecl(tm: TypeManager, name: String, params: Array<FuncParam>, retTy: Ty,
    retMode!: ASTMode = ASTMode.NOT, outerDecl!: Option<Decl> = None, isGeneric!: Bool = false): FuncDecl {
    let fd = FuncDecl()
    fd.identifier = SrcIdentifier(name)
    fd.scopeName = "a"
    fd.EnableAttr(Attribute.IS_CHECK_VISITED)
    if (isGeneric) { fd.EnableAttr(Attribute.GENERIC) }
    fd.outerDecl = outerDecl
    let paramList = FuncParamList()
    let paramTys = ArrayList<Ty>(params.size)
    let paramModes = Array<ASTMode>(params.size, repeat: ASTMode.NOT)
    for (i in 0..params.size) {
        paramList.params.add(params[i])
        paramTys.add(params[i].GetTy().getOrThrow())
        if ((let Some(tn) <- params[i].typeNode) && (let Some(m) <- tn.modal)) {
            paramModes[i] = m.local
        }
    }
    let body = FuncBody()
    body.funcDecl = Some(fd)
    body.paramLists.add(paramList)
    fd.funcBody = Some(body)
    let cfg = FuncTyConfig()
    cfg.paramModes = paramModes
    cfg.retMode = retMode
    let funcTy = tm.GetFunctionTy(paramTys.toArray(), retTy, cfg: cfg)
    fd.SetTy(funcTy)
    body.SetTy(funcTy)
    return fd
}

private func MakePositionalCall(name: String, argTys: Array<Ty>, typeArgTys!: Array<Ty> = [],
    baseReceiver!: Option<(String, Ty)> = None): CallExpr {
    let ce = CallExpr()
    ce.scopeName = "a"
    if (let Some((baseName, baseTy)) <- baseReceiver) {
        let baseExpr = RefExpr()
        baseExpr.ref.identifier = SrcIdentifier(baseName)
        baseExpr.SetTy(baseTy)
        let ma = MemberAccess()
        ma.baseExpr = Some(baseExpr)
        ma.field = SrcIdentifier(name)
        for (tArg in typeArgTys) {
            let tn = RefType()
            tn.SetTy(tArg)
            ma.typeArguments.add(tn)
        }
        ce.baseFunc = Some(ma)
    } else {
        let re = RefExpr()
        re.ref.identifier = SrcIdentifier(name)
        for (tArg in typeArgTys) {
            let tn = RefType()
            tn.SetTy(tArg)
            re.typeArguments.add(tn)
        }
        ce.baseFunc = Some(re)
    }
    for (ty in argTys) {
        let arg = FuncArg()
        let expr = RefExpr()
        expr.SetTy(ty)
        arg.expr = Some(expr)
        arg.SetTy(ty)
        ce.args.add(arg)
    }
    return ce
}

@Test
public class CandidateSignatureCacheTest {
    @TestCase
    public func callCacheTracksFunctionShapeAndLiveParameters(): Unit {
        let tm = TypeManager()
        let intTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let boolTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN)
        let p = MakeTypedParam("x", intTy, isNamed: true)
        let fd = MakeConcreteFuncDecl(tm, "f", [p], intTy)
        let call = MakePositionalCall("f", [])
        let ctx = BuildCallSiteSigContext(None, call)
        let lookup = { => GetOrBuildCandidateCallSig(tm, None, call, fd, ctx).getOrThrow()[0] }
        let original = lookup()
        fd.hasVariableLenArg = true
        @Expect(lookup().hasVariableLenArg)
        fd.EnableAttr(Attribute.C)
        @Expect(lookup().isC)
        let params = fd.funcBody.getOrThrow().paramLists[0].params
        params.add(MakeTypedParam("y", boolTy))
        @Expect(lookup().ParamCount(), 2)
        @Expect(tm.GetCandidateSigCacheStats().callEntries, 4)
        params.remove(at: 1)
        fd.DisableAttr(Attribute.C)
        fd.hasVariableLenArg = false

        // Same declaration and FuncTy, but reordering now sees a default value.
        p.EnableAttr(Attribute.HAS_INITIAL)
        let impl = TypeCheckerImpl(typeManager: tm)
        let matched = impl.MatchFunctionForCall(None, ArrayList<FuncDecl>([fd]), call, Some(intTy))
        @Expect(matched[0].size, 1)
        @Expect(lookup().ParamHasInitial(0))
        @Expect(lookup().TailHasInitialFrom(0))
        @Expect(!original.ParamHasInitial(0))
        p.isNamedParam = false
        @Expect(!lookup().ParamIsNamed(0))
        p.SetTy(boolTy)
        @Expect(lookup().ParamTy(0).objectId, boolTy.objectId)
        @Expect(original.ParamTy(0).objectId, intTy.objectId)
    }

    @TestCase
    public func inPlaceReturnChangeFromInt64ToBoolInvalidatesBothSignatures(): Unit {
        let tm = TypeManager()
        let intTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let boolTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN)
        let fd = MakeConcreteFuncDecl(tm, "f", [], intTy)
        let call = MakePositionalCall("f", [])
        let ctx = BuildCallSiteSigContext(None, call)
        let lookup = { => GetOrBuildCandidateCallSig(tm, None, call, fd, ctx).getOrThrow() }
        let (original, initialCall) = lookup()
        @Assert(initialCall.callRetTy.objectId, intTy.objectId)

        original.fdTy.retTy = boolTy
        let (updated, updatedCall) = lookup()
        @Expect(updated.nonThisRetTy.getOrThrow().objectId, boolTy.objectId)
        @Expect(updatedCall.callRetTy.objectId, boolTy.objectId)
    }

    @TestCase
    public func inPlaceReturnChangeFromClassThisToInt64StopsUsingReceiver(): Unit {
        let tm = TypeManager()
        let intTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let base = ClassDecl()
        let baseTy = tm.GetClassTy(base, [])
        base.SetTy(baseTy)
        let fd = MakeConcreteFuncDecl(tm, "self", [], tm.GetClassThisTy(base, []), outerDecl: Some(base))
        let call = MakePositionalCall("self", [], baseReceiver: Some(("b", baseTy)))
        let ctx = BuildCallSiteSigContext(None, call)
        let lookup = { => GetOrBuildCandidateCallSig(tm, None, call, fd, ctx).getOrThrow() }
        let (original, initialCall) = lookup()
        @Assert(original.retIsClassThis)
        @Assert(initialCall.callRetTy.objectId, baseTy.objectId)

        original.fdTy.retTy = intTy
        let (updated, updatedCall) = lookup()
        @Expect(!updated.retIsClassThis)
        @Expect(updatedCall.callRetTy.objectId, intTy.objectId)
    }

    @TestCase
    public func receiverTypeIsReadAgainBetweenCandidates(): Unit {
        let tm = TypeManager()
        let base = ClassDecl()
        let baseTy = tm.GetClassTy(base, [])
        base.SetTy(baseTy)
        let sub = ClassDecl()
        let subTy = tm.GetClassTy(sub, [])
        sub.SetTy(subTy)
        let fd = MakeConcreteFuncDecl(tm, "self", [], tm.GetClassThisTy(base, []), outerDecl: Some(base))
        let call = MakePositionalCall("self", [], baseReceiver: Some(("b", baseTy)))
        let ctx = BuildCallSiteSigContext(None, call)
        let receiver = (call.baseFunc.getOrThrow() as MemberAccess).getOrThrow().baseExpr.getOrThrow()
        let lookup = { => GetOrBuildCandidateCallSig(tm, None, call, fd, ctx) }
        @Assert(lookup().getOrThrow()[1].callRetTy.objectId, baseTy.objectId)
        receiver.SetTy(subTy)
        @Expect(lookup().getOrThrow()[1].callRetTy.objectId, subTy.objectId)
        receiver.SetTy(TypeManager.GetQuestTy())
        @Expect(!ctx.IsContextCacheable())
        @Expect(lookup().isNone())
    }

    @TestCase
    public func questTypesNeverPopulateEitherCache(): Unit {
        let tm = TypeManager()
        let intTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let quest = TypeManager.GetQuestTy()
        let p = MakeTypedParam("x", intTy)
        let fd = MakeConcreteFuncDecl(tm, "f", [p], intTy)
        for (call in [MakePositionalCall("f", [intTy], baseReceiver: Some(("r", quest))),
            MakePositionalCall("f", [intTy], typeArgTys: [quest])]) {
            let ctx = BuildCallSiteSigContext(None, call)
            @Expect(!ctx.IsContextCacheable())
            @Expect(GetOrBuildCandidateCallSig(tm, None, call, fd, ctx).isNone())
        }
        let scope = ASTContext(Package("pending"))
        let owner = ClassDecl()
        owner.SetTy(quest)
        owner.scopeName = "a_gate"
        let gate = Symbol("gate", node: Some(owner))
        owner.symbol = Some(gate)
        scope.invertedIndex.Index(gate, withTrie: false)
        let scopedCall = MakePositionalCall("f", [intTy])
        scopedCall.scopeName = "a0gate"
        let scopedCtx = BuildCallSiteSigContext(Some(scope), scopedCall)
        @Assert(scopedCtx.curStructSym.isSome())
        @Expect(!scopedCtx.IsContextCacheable())
        @Expect(GetOrBuildCandidateCallSig(tm, Some(scope), scopedCall, fd, scopedCtx).isNone())

        let call = MakePositionalCall("f", [intTy])
        let ctx = BuildCallSiteSigContext(None, call)
        let pending = MakeConcreteFuncDecl(tm, "f", [p], quest)
        @Expect(GetOrBuildCandidateCallSig(tm, None, call, pending, ctx).isNone())
        p.SetTy(quest)
        @Expect(GetOrBuildCandidateCallSig(tm, None, call, fd, ctx).isNone())
        let outer = ClassDecl()
        outer.SetTy(quest)
        let staticFd = MakeConcreteFuncDecl(tm, "self", [], tm.GetClassThisTy(outer, []), outerDecl: Some(outer))
        staticFd.EnableAttr(Attribute.STATIC)
        let member = MakePositionalCall("self", [], baseReceiver: Some(("r", intTy)))
        let memberCtx = BuildCallSiteSigContext(None, member)
        @Assert(memberCtx.IsContextCacheable())
        @Expect(GetOrBuildCandidateCallSig(tm, None, member, staticFd, memberCtx).isNone())
        @Expect(tm.GetCandidateSigCacheStats().funcEntries, 0)
        @Expect(tm.GetCandidateSigCacheStats().callEntries, 0)
        p.SetTy(intTy)
        @Assert(GetOrBuildCandidateCallSig(tm, None, call, fd, ctx).isSome())
        @Expect(tm.GetCandidateSigCacheStats().funcEntries, 1)
        @Expect(tm.GetCandidateSigCacheStats().callEntries, 1)
    }

    @TestCase
    public func callKeyOwnsSyntaxTypeArgumentIds(): Unit {
        let tm = TypeManager()
        let intTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let boolTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN)
        let fd = MakeConcreteFuncDecl(tm, "f", [], intTy)
        let call = MakePositionalCall("f", [], typeArgTys: [intTy])
        let ctx = BuildCallSiteSigContext(None, call)
        @Assert(GetOrBuildCandidateCallSig(tm, None, call, fd, ctx).isSome())
        ctx.syntaxTypeArgIds[0] = boolTy.objectId
        let fresh = BuildCallSiteSigContext(None, call)
        @Assert(GetOrBuildCandidateCallSig(tm, None, call, fd, fresh).isSome())
        @Expect(tm.GetCandidateSigCacheStats().callHits, 1)
        @Expect(tm.GetCandidateSigCacheStats().callEntries, 1)
    }

    @TestCase
    public func cacheHitsOnRepeatedCallsAndIsolatesLocalModeThisTyAndTypeArgs(): Unit {
        let tm = TypeManager()
        let intTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let boolTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN)

        // 1. Repeated calls (named + default omitted) hit both func and contextual call caches.
        let addFd = MakeConcreteFuncDecl(tm, "add", [
            MakeTypedParam("x", intTy),
            MakeTypedParam("y", intTy, isNamed: true, hasInitial: true)
        ], intTy)
        let impl = TypeCheckerImpl(typeManager: tm)
        let call1 = MakePositionalCall("add", [intTy, intTy])
        call1.args[1].name = SrcIdentifier("y")
        let call2 = MakePositionalCall("add", [intTy])
        let cands = ArrayList<FuncDecl>([addFd])
        let before = tm.GetCandidateSigCacheStats()
        @Assert(before.callHits, 0)
        let r1 = impl.MatchFunctionForCall(None, cands, call1, Some(intTy))
        @Assert(r1[0].size, 1)
        let afterFirst = tm.GetCandidateSigCacheStats()
        @Expect(afterFirst.funcMisses, 1)
        @Expect(afterFirst.callMisses, 1)
        let r2 = impl.MatchFunctionForCall(None, cands, call2, Some(intTy))
        @Assert(r2[0].size, 1)
        let afterSecond = tm.GetCandidateSigCacheStats()
        @Expect(afterSecond.callHits >= 1)

        // Mutating the returned ArrayList<Ty> must never corrupt cached paramTys.
        let sig = GetOrBuildCandidateFuncSig(tm, addFd).getOrThrow()
        let callCtx = BuildCallSiteSigContext(None, call1)
        let copied = sig.CopyParamTysInArgsOrder(tm, call1, callCtx)
        @Assert(copied.size, 2)
        copied[0] = boolTy
        let copiedAgain = sig.CopyParamTysInArgsOrder(tm, call1, callCtx)
        @Assert(copiedAgain.size, 2)
        @Expect(copiedAgain[0].objectId, intTy.objectId)

        // 2. localModeEnabled is part of the cache key: toggling must not reuse stale entry.
        tm.localModeEnabled = true
        let localSig = GetOrBuildCandidateFuncSig(tm, addFd).getOrThrow()
        let ctxLocal = BuildCandidateCallContextKey(addFd, localSig, callCtx)
        tm.localModeEnabled = false
        let ctxOnOff = BuildCandidateCallContextKey(addFd, sig, callCtx)
        @Expect(ctxLocal != ctxOnOff)
        tm.localModeEnabled = true
        let statsBeforeToggle = tm.GetCandidateSigCacheStats()
        let _ = impl.MatchFunctionForCall(None, cands, call1, Some(intTy))
        let statsAfterToggle = tm.GetCandidateSigCacheStats()
        @Expect(statsAfterToggle.callMisses > statsBeforeToggle.callMisses)
        tm.localModeEnabled = false

        // 3. thisTy isolation: ClassThisTy return must resolve to each receiver's own class type.
        let baseDecl = ClassDecl()
        baseDecl.identifier = SrcIdentifier("Base")
        let baseTy = tm.GetClassTy(baseDecl, [])
        baseDecl.SetTy(baseTy)
        let subDecl = ClassDecl()
        subDecl.identifier = SrcIdentifier("Sub")
        let subTy = tm.GetClassTy(subDecl, [])
        subDecl.SetTy(subTy)
        let thisRetTy = tm.GetClassThisTy(baseDecl, [])
        let selfFd = MakeConcreteFuncDecl(tm, "selfRef", [], thisRetTy, outerDecl: Some(baseDecl))

        let callOnBase = MakePositionalCall("selfRef", [], baseReceiver: Some(("b", baseTy)))
        let callOnSub = MakePositionalCall("selfRef", [], baseReceiver: Some(("s", subTy)))
        let baseSig = GetOrBuildCandidateCallSig(tm, None, callOnBase, selfFd,
            BuildCallSiteSigContext(None, callOnBase)).getOrThrow()
        let subSig = GetOrBuildCandidateCallSig(tm, None, callOnSub, selfFd,
            BuildCallSiteSigContext(None, callOnSub)).getOrThrow()
        @Expect(baseSig[1].callRetTy.objectId, baseTy.objectId)
        @Expect(subSig[1].callRetTy.objectId, subTy.objectId)
        @Expect(baseSig[1].callRetTy.objectId != subSig[1].callRetTy.objectId)

        // 4. Explicit generic syntax type arguments are part of the cache key.
        let genericFd = MakeConcreteFuncDecl(tm, "id", [MakeTypedParam("x", intTy)], intTy, isGeneric: true)
        let callNoTyArgs = MakePositionalCall("id", [intTy])
        let callIntTyArgs = MakePositionalCall("id", [intTy], typeArgTys: [intTy])
        let callBoolTyArgs = MakePositionalCall("id", [intTy], typeArgTys: [boolTy])
        let gBaseSig = GetOrBuildCandidateFuncSig(tm, genericFd).getOrThrow()
        let kNone = BuildCandidateCallContextKey(genericFd, gBaseSig, BuildCallSiteSigContext(None, callNoTyArgs))
        let kInt = BuildCandidateCallContextKey(genericFd, gBaseSig, BuildCallSiteSigContext(None, callIntTyArgs))
        let kBool = BuildCandidateCallContextKey(genericFd, gBaseSig, BuildCallSiteSigContext(None, callBoolTyArgs))
        @Expect(kNone != kInt)
        @Expect(kInt != kBool)
        @Expect(kNone != kBool)
    }

    @TestCase
    public func concurrentWorkersSafelyShareParentSignatureCacheAndIsolateLocalMisses(): Unit {
        let parent = TypeManager()
        parent.localModeEnabled = true
        let intTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let boolTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN)

        let clsA = ClassDecl()
        clsA.identifier = SrcIdentifier("ClsA")
        let tyA = parent.GetClassTy(clsA, [])
        clsA.SetTy(tyA)
        let clsB = ClassDecl()
        clsB.identifier = SrcIdentifier("ClsB")
        let tyB = parent.GetClassTy(clsB, [])
        clsB.SetTy(tyB)

        let sharedPos = MakeConcreteFuncDecl(parent, "sharedPos", [
            MakeTypedParam("a", intTy, mode: ASTMode.FULL),
            MakeTypedParam("b", boolTy, isNamed: true, hasInitial: true)
        ], intTy, retMode: ASTMode.FULL)
        let sharedThis = MakeConcreteFuncDecl(parent, "me", [], parent.GetClassThisTy(clsA, []),
            outerDecl: Some(clsA))
        let workerOnly = MakeConcreteFuncDecl(parent, "workerOnly", [
            MakeTypedParam("x", intTy)
        ], boolTy)

        // Warm parent cache before launching parallel workers (mirrors coordinator barrier).
        let warmCallPos = MakePositionalCall("sharedPos", [intTy])
        let warmCallA = MakePositionalCall("me", [], baseReceiver: Some(("a", tyA)))
        let warmSigPos = GetOrBuildCandidateCallSig(parent, None, warmCallPos, sharedPos,
            BuildCallSiteSigContext(None, warmCallPos)).getOrThrow()
        let warmSigA = GetOrBuildCandidateCallSig(parent, None, warmCallA, sharedThis,
            BuildCallSiteSigContext(None, warmCallA)).getOrThrow()
        @Assert(warmSigA[1].callRetTy.objectId, tyA.objectId)
        @Assert(warmSigPos[0].retMode == ASTMode.FULL)
        @Assert(warmSigPos[0].ParamMode(0) == ASTMode.FULL)

        let parentSnapshotBefore = parent.GetCandidateSigCacheStats()
        let workers = 8
        let queue = TaskQueue(workers)
        let ready = SyncCounter(workers)
        let tasks = ArrayList<TaskResult<Int64>>()
        for (ordinal in 0..workers) {
            let workerTm = parent.ForkForBodyLight(UInt64(ordinal))
            tasks.add(queue.AddTask<Int64>({ =>
                let workerImpl = TypeCheckerImpl(typeManager: workerTm)
                ready.dec()
                ready.waitUntilZero()
                var matched: Int64 = 0
                for (_ in 0..100) {
                    let cPos = MakePositionalCall("sharedPos", [intTy])
                    let rPos = workerImpl.MatchFunctionForCall(None, ArrayList<FuncDecl>([sharedPos]), cPos, Some(intTy))
                    if (rPos[0].size == 1) { matched++ }

                    let receiverTy = if ((ordinal & 1) == 0) { tyA } else { tyB }
                    let cMe = MakePositionalCall("me", [], baseReceiver: Some(("r", receiverTy)))
                    let sigMe = GetOrBuildCandidateCallSig(workerTm, None, cMe, sharedThis,
                        BuildCallSiteSigContext(None, cMe)).getOrThrow()
                    if (sigMe[1].callRetTy.objectId == receiverTy.objectId) { matched++ }

                    let cW = MakePositionalCall("workerOnly", [intTy])
                    let rW = workerImpl.MatchFunctionForCall(None, ArrayList<FuncDecl>([workerOnly]), cW, Some(boolTy))
                    if (rW[0].size == 1) { matched++ }
                }
                let stats = workerTm.GetCandidateSigCacheStats()
                if (stats.callHits < 200) { return -1 }
                return matched
            }))
        }
        queue.RunAndWaitForAllTasksCompleted()
        for (task in tasks) {
            @Expect(task.get(), 300)
        }
        // Parent's own local cache maps were never mutated by workers.
        let parentSnapshotAfter = parent.GetCandidateSigCacheStats()
        @Expect(parentSnapshotAfter.callEntries, parentSnapshotBefore.callEntries)
        @Expect(parentSnapshotAfter.funcEntries, parentSnapshotBefore.funcEntries)
    }

    @TestCase
    public func cacheSkipsUncachedQuestAndPlaceholderCandidates(): Unit {
        let tm = TypeManager()
        let questTy = TypeManager.GetQuestTy()
        let intTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let questFd = MakeConcreteFuncDecl(tm, "pending", [MakeTypedParam("x", intTy)], questTy)
        @Expect(GetOrBuildCandidateFuncSig(tm, questFd).isNone())

        let placeholder = tm.AllocTyVar()
        let placeholderCall = MakePositionalCall("m", [intTy], baseReceiver: Some(("p", placeholder)))
        let ctx = BuildCallSiteSigContext(None, placeholderCall)
        @Expect(!ctx.IsContextCacheable())
        let concreteFd = MakeConcreteFuncDecl(tm, "m", [MakeTypedParam("x", intTy)], intTy)
        @Expect(GetOrBuildCandidateCallSig(tm, None, placeholderCall, concreteFd, ctx).isNone())
    }
}
