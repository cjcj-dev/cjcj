package cjcj::sema.GenericInstantiation

import cjcj::ast.*
import cjcj::sema.*
import cjcj::utils.{CJC_ASSERT, InternalError}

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
        let walker = Walker(node, recorderId, visitPre: { current: Node =>
            RecordUsedExtendDecl(gim, current, recorderId)
        }, visitPost: { current: Node =>
            gim.PopStructContext(current)
        })
        let _ = walker.Walk()
    }

    private func RecordUsedExtendDecl(gim: GenericInstantiationManagerImpl, node: Node, recorderId: UInt32): VisitAction {
        let action = gim.CheckVisitedNode(node)
        if (!action.isWalkChildren()) {
            return action
        }
        if (let Some(expr) <- (node as Expr)) {
            if (let Some(desugarExpr) <- expr.desugarExpr) {
                Record(gim, desugarExpr, recorderId)
                return VisitAction.SKIP_CHILDREN
            }
        }
        if (let Some(refExpr) <- (node as RefExpr)) {
            RecordExtendForRefExpr(gim, refExpr)
        } else if (let Some(memberAccess) <- (node as MemberAccess)) {
            RecordExtendForMemberAccess(memberAccess)
        }
        return VisitAction.WALK_CHILDREN
    }

    private func RecordExtendForRefExpr(gim: GenericInstantiationManagerImpl, refExpr: RefExpr): Unit {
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
        let structDecl = if (let Some(value) <- gim.GetStructDeclByContext()) {
            value
        } else {
            return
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
        let promoteRes = promotion.Promote(baseTy, extendTy)
        if (promoteRes.IsEmpty()) {
            InternalError("generic instantiation failed")
            return
        }
        if (let Some(ed) <- (extendDecl as ExtendDecl)) {
            typeManager.RecordUsedGenericExtend(promoteRes.values[0], extendDecl: ed)
        }
    }

    private func RecordExtendForMemberAccess(memberAccess: MemberAccess): Unit {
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
        if (let Some(funcDecl) <- (target as FuncDecl)) {
            if (outerDecl.astKind == ASTKind.INTERFACE_DECL) {
                if (let Some(ed) <- FindImplementationExtend(typeManager, baseTy, funcDecl, memberAccess.matchedParentTy)) {
                    typeManager.RecordUsedGenericExtend(baseTy, extendDecl: ed)
                }
                return
            }
        }
        if (outerDecl.astKind == ASTKind.EXTEND_DECL) {
            let promoteRes = promotion.Promote(baseTy, outerDecl.GetTy().getOrThrow())
            if (promoteRes.IsEmpty()) {
                InternalError("generic instantiation failed")
                return
            }
            typeManager.RecordUsedGenericExtend(promoteRes.values[0], extendDecl: (outerDecl as ExtendDecl))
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
