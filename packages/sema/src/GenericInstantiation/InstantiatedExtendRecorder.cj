package cjcj::sema.GenericInstantiation

import std.collection.ArrayList
import cjcj::ast.*
import cjcj::sema.*
import cjcj::utils.{CJC_ASSERT, InternalError, TaskQueue, TaskResult}

class InstantiatedExtendRecorder {
    private let typeManager: TypeManager
    private let promotion: Promotion

    init(typeManager: TypeManager, promotion: Promotion) {
        this.typeManager = typeManager
        this.promotion = promotion
    }

    public func Record(gim: GenericInstantiationManagerImpl, node: Node): Unit {
        Record(gim, node, GetNextWalkerID())
    }

    public func RecordParallel(gim: GenericInstantiationManagerImpl, roots: ArrayList<Node>,
        jobs: Int64): ArrayList<Ty> {
        let recordedTys = ArrayList<Ty>()
        if (roots.isEmpty()) { return recordedTys }
        let width = if (jobs > 1 && roots.size > 1 && typeManager.CanForkForBody()) {
            if (roots.size < jobs) { roots.size } else { jobs }
        } else {
            1
        }
        if (width <= 1) {
            let state = InstantiationWalkState(typeManager, localVisits: true)
            let beforeCount = typeManager.GetAllBoxedTys().size
            for (root in roots) {
                RecordInState(gim, root, state)
            }
            let allBoxed = typeManager.GetAllBoxedTys()
            for (i in beforeCount..allBoxed.size) {
                recordedTys.add(allBoxed[i])
            }
            return recordedTys
        }
        // Contiguous chunks preserve exact serial merge order into typeManager.
        let queue = TaskQueue(width)
        let workers = ArrayList<TaskResult<TypeManager>>(width)
        let total = roots.size
        let basePolicy = CurrentInstantiationPolicy()
        for (ordinal in 0..width) {
            let start = (ordinal * total) / width
            let end = ((ordinal + 1) * total) / width
            let state = InstantiationWalkState(typeManager.ForkForBodyLight(UInt64(ordinal)),
                localVisits: true, policy: basePolicy.Fork())
            workers.add(queue.AddTask<TypeManager>({ =>
                for (i in start..end) {
                    RecordInState(gim, roots[i], state)
                }
                state.typeManager
            }))
        }
        queue.RunAndWaitForAllTasksCompleted()
        for (worker in workers) {
            let workerTm = worker.get()
            for (ty in workerTm.GetAllBoxedTys()) {
                recordedTys.add(ty)
            }
            typeManager.MergeBodyUsage(workerTm)
        }
        return recordedTys
    }

    private func RecordInState(gim: GenericInstantiationManagerImpl, node: Node,
        state: InstantiationWalkState): Unit {
        let walkerBox = Box<Option<Walker>>(None)
        let walker = Walker(node, localVisits: true, visitPre: { current: Node =>
            let action = gim.CheckVisitedNodeInState(current, state)
            if (!action.isWalkChildren()) {
                return action
            }
            if (let Some(expr) <- (current as Expr)) {
                if (let Some(desugarExpr) <- expr.desugarExpr) {
                    let _ = walkerBox.value.getOrThrow().WalkNode(desugarExpr)
                    return VisitAction.SKIP_CHILDREN
                }
            }
            if (let Some(refExpr) <- (current as RefExpr)) {
                RecordExtendForRefExpr(gim, refExpr, state)
            } else if (let Some(memberAccess) <- (current as MemberAccess)) {
                RecordExtendForMemberAccess(memberAccess, state)
            }
            VisitAction.WALK_CHILDREN
        }, visitPost: { current: Node =>
            gim.PopStructContextInState(current, state)
        })
        walkerBox.value = walker
        let _ = walker.Walk()
    }

    private func Record(gim: GenericInstantiationManagerImpl, node: Node, recorderId: UInt32): Unit {
        if (let Some(pkg) <- (node as Package)) {
            for (file in pkg.files) {
                Record(gim, file, recorderId)
            }
            for (decl in pkg.srcImportedNonGenericDecls) {
                Record(gim, decl, recorderId)
            }
            return
        }
        let walkerBox = Box<Option<Walker>>(None)
        let walker = Walker(node, recorderId, visitPre: { current: Node =>
            let action = gim.CheckVisitedNode(current)
            if (!action.isWalkChildren()) {
                return action
            }
            if (let Some(expr) <- (current as Expr)) {
                if (let Some(desugarExpr) <- expr.desugarExpr) {
                    let _ = walkerBox.value.getOrThrow().WalkNode(desugarExpr)
                    return VisitAction.SKIP_CHILDREN
                }
            }
            if (let Some(refExpr) <- (current as RefExpr)) {
                RecordExtendForRefExpr(gim, refExpr, None)
            } else if (let Some(memberAccess) <- (current as MemberAccess)) {
                RecordExtendForMemberAccess(memberAccess, None)
            }
            VisitAction.WALK_CHILDREN
        }, visitPost: { current: Node =>
            gim.PopStructContext(current)
        })
        walkerBox.value = walker
        let _ = walker.Walk()
    }

    private func RecordExtendForRefExpr(gim: GenericInstantiationManagerImpl, refExpr: RefExpr,
        stateOpt: Option<InstantiationWalkState>): Unit {
        let target = if (let Some(value) <- refExpr.ref.target) {
            value
        } else {
            return
        }
        let ignored = !Ty.IsTyCorrect(refExpr.GetTy()) || target.IsBuiltIn() ||
            !target.TestAttr(Attribute.IN_EXTEND)
        if (ignored) {
            return
        }
        let extendDecl = if (let Some(value) <- target.outerDecl) {
            value
        } else {
            return
        }
        CJC_ASSERT(extendDecl.astKind == ASTKind.EXTEND_DECL)
        let structDecl = if (let Some(state) <- stateOpt) {
            gim.GetStructDeclByContextInState(state) ?? return ()
        } else {
            gim.GetStructDeclByContext() ?? return ()
        }
        let baseTy = if (let Some(value) <- GetDeclTy(structDecl)) {
            value
        } else {
            return
        }
        let extendTy = if (let Some(value) <- extendDecl.GetTy()) {
            value
        } else {
            return
        }
        if (!Ty.IsTyCorrect(baseTy) || !Ty.IsTyCorrect(extendTy) || baseTy.HasGeneric()) {
            return
        }
        let activePromotion = if (let Some(state) <- stateOpt) { state.promotion } else { promotion }
        let activeTm = if (let Some(state) <- stateOpt) { state.typeManager } else { typeManager }
        let promoteRes = activePromotion.Promote(baseTy, extendTy)
        if (promoteRes.IsEmpty()) {
            InternalError("generic instantiation failed")
            return
        }
        if (let Some(ed) <- (extendDecl as ExtendDecl)) {
            activeTm.RecordUsedGenericExtend(promoteRes.values[0], extendDecl: ed)
        }
    }

    private func RecordExtendForMemberAccess(memberAccess: MemberAccess,
        stateOpt: Option<InstantiationWalkState>): Unit {
        let target = if (let Some(value) <- memberAccess.GetTarget()) {
            value
        } else {
            return
        }
        let baseExpr = if (let Some(value) <- memberAccess.baseExpr) {
            value
        } else {
            return
        }
        let baseTy = if (let Some(value) <- baseExpr.GetTy()) {
            value
        } else {
            return
        }
        if (!Ty.IsTyCorrect(baseTy) || baseTy.HasGeneric()) {
            return
        }
        let outerDecl = if (let Some(value) <- target.outerDecl) {
            value
        } else {
            return
        }
        let activeTm = if (let Some(state) <- stateOpt) { state.typeManager } else { typeManager }
        if (let Some(funcDecl) <- (target as FuncDecl)) {
            if (outerDecl.astKind == ASTKind.INTERFACE_DECL) {
                if (let Some(ed) <- FindImplementationExtend(activeTm, baseTy, funcDecl, memberAccess.matchedParentTy)) {
                    activeTm.RecordUsedGenericExtend(baseTy, extendDecl: ed)
                }
                return
            }
        }
        if (outerDecl.astKind == ASTKind.EXTEND_DECL) {
            let activePromotion = if (let Some(state) <- stateOpt) { state.promotion } else { promotion }
            let promoteRes = activePromotion.Promote(baseTy, outerDecl.GetTy().getOrThrow())
            if (promoteRes.IsEmpty()) {
                InternalError("generic instantiation failed")
                return
            }
            activeTm.RecordUsedGenericExtend(promoteRes.values[0], extendDecl: (outerDecl as ExtendDecl))
        }
    }

}

func FindImplementationExtend(typeManager: TypeManager, ty: Ty, fd: FuncDecl, upperTy: Option<Ty>): Option<ExtendDecl> {
    let resolver = OverrideFunctionResolver(typeManager)
    let funcs = resolver.GetInstMemberFuncWithInstTyReadOnly(ty, fd.identifier.Val())
    var selectedExtend: Option<Decl> = None
    let baseTy = if (Ty.IsTyCorrect(upperTy)) { upperTy.getOrThrow() } else { ty }
    for (candidate in funcs) {
        let matchedInstTy = resolver.GetMatchedFuncInstTyByGivenTarget(candidate, fd, baseTy)
        if (!Ty.IsTyCorrect(matchedInstTy)) {
            continue
        }
        let baseDecl = candidate[0].outerDecl.getOrThrow()
        if (baseDecl.astKind != ASTKind.EXTEND_DECL) {
            continue
        }
        if (let Some(upperTyValue) <- upperTy) {
            if (Ty.IsTyCorrect(upperTyValue)) {
                if (let Some(inheritableDecl) <- (baseDecl as InheritableDecl)) {
                    var isImplemented = false
                    for (typeNode in inheritableDecl.inheritedTypes) {
                        if (let Some(inheritedTy) <- typeNode.GetTy()) {
                            if (typeManager.IsSubtype(inheritedTy, upperTyValue)) {
                                isImplemented = true
                                break
                            }
                        }
                    }
                    if (isImplemented) {
                        selectedExtend = baseDecl
                        break
                    }
                }
            }
        }
        selectedExtend = baseDecl
    }
    return selectedExtend.flatMap({ decl => decl as ExtendDecl })
}
