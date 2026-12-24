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
        let ctxOff = BuildCandidateCallContextKey(tm, addFd, sig, callCtx)
        tm.localModeEnabled = false
        let ctxOnOff = BuildCandidateCallContextKey(tm, addFd, sig, callCtx)
        @Expect(ctxOff != ctxOnOff)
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
        @Expect(baseSig.callRetTy.objectId, baseTy.objectId)
        @Expect(subSig.callRetTy.objectId, subTy.objectId)
        @Expect(baseSig.callRetTy.objectId != subSig.callRetTy.objectId)

        // 4. Explicit generic syntax type arguments are part of the cache key.
        let genericFd = MakeConcreteFuncDecl(tm, "id", [MakeTypedParam("x", intTy)], intTy, isGeneric: true)
        let callNoTyArgs = MakePositionalCall("id", [intTy])
        let callIntTyArgs = MakePositionalCall("id", [intTy], typeArgTys: [intTy])
        let callBoolTyArgs = MakePositionalCall("id", [intTy], typeArgTys: [boolTy])
        let gBaseSig = GetOrBuildCandidateFuncSig(tm, genericFd).getOrThrow()
        let kNone = BuildCandidateCallContextKey(tm, genericFd, gBaseSig, BuildCallSiteSigContext(None, callNoTyArgs))
        let kInt = BuildCandidateCallContextKey(tm, genericFd, gBaseSig, BuildCallSiteSigContext(None, callIntTyArgs))
        let kBool = BuildCandidateCallContextKey(tm, genericFd, gBaseSig, BuildCallSiteSigContext(None, callBoolTyArgs))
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
        @Assert(warmSigA.callRetTy.objectId, tyA.objectId)
        @Assert(warmSigPos.baseSig.retMode == ASTMode.FULL)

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
                    if (sigMe.callRetTy.objectId == receiverTy.objectId) { matched++ }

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
