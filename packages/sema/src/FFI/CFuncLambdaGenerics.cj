package cjcj::sema.FFI

import std.collection.*
import cjcj::ast.*
import cjcj::sema.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine

private func IsCFuncLambda(node: Node): Bool {
    if (let Some(lambda) <- (node as LambdaExpr)) {
        return Ty.IsTyCorrect(lambda.GetTy()) && lambda.GetTy().getOrThrow().IsCFunc()
    }
    return false
}

// A CFunc lambda is lifted to a non-generic C function, so its body must not depend on an enclosing generic parameter.
public func CheckCFuncLambdaExternalGenerics(ctx: ASTContext, typeManager: TypeManager, diag: BasicDiagnosticEngine,
    root: Node): Unit {
    let visited = HashSet<Node>()
    func Visit(rootNode: Node): Unit {
        Walker(rootNode, visitPre: { node: Node =>
            if (!visited.add(node) || TypeCheckReferenceCheckLegalityIsSkip(node)) { return VisitAction.SKIP_CHILDREN }
            if (let Some(desugared) <- (node as Expr).flatMap({ expr => expr.desugarExpr })) {
                Visit(desugared)
                return VisitAction.SKIP_CHILDREN
            }
            if (IsCFuncLambda(node)) {
                CFuncLambdaGenericChecker(ctx, typeManager, diag, (node as LambdaExpr).getOrThrow()).Check()
            }
            return VisitAction.WALK_CHILDREN
        }).Walk()
    }
    Visit(root)
}

private class CFuncLambdaGenericChecker {
    private let internalParams = ArrayList<Decl>()
    private let reported = HashSet<String>()
    private let visited = HashSet<Node>()

    CFuncLambdaGenericChecker(let ctx: ASTContext, let typeManager: TypeManager,
        let diag: BasicDiagnosticEngine, let lambda: LambdaExpr) {}

    func Check(): Unit {
        let fn = lambda.funcBody ?? return ()
        Walker(fn, visitPre: { node: Node =>
            if (let Some(param) <- (node as GenericParamDecl)) {
                internalParams.add(param)
                if (let Some(generic) <- param.GetTy().flatMap({ ty => ty as GenericsTy }) &&
                    let Some(decl) <- generic.decl) { internalParams.add(decl) }
            }
            return VisitAction.WALK_CHILDREN
        }).Walk()
        for (list in fn.paramLists) {
            for (param in list.params) { Report(param, CollectNames(param.GetTy())) }
        }
        if (let Some(body) <- fn.body) { Analyze(body) }
        if (let Some(sig) <- lambda.GetTy().flatMap({ ty => ty as FuncTy })) {
            Report(lambda, CollectNames(sig.retTy))
        }
    }

    private func IsInternalParam(decl: Decl): Bool {
        return internalParams |> any { param => refEq(param, decl) }
    }

    private func Analyze(root: Node): Unit {
        Walker(root, visitPre: { node: Node =>
            // A nested CFunc lambda is checked against its own generic parameters.
            if (!visited.add(node) || TypeCheckReferenceCheckLegalityIsSkip(node) || IsCFuncLambda(node)) {
                return VisitAction.SKIP_CHILDREN
            }
            if (let Some(desugared) <- (node as Expr).flatMap({ expr => expr.desugarExpr })) {
                Analyze(desugared)
                return VisitAction.SKIP_CHILDREN
            }
            return if (CheckNode(node)) { VisitAction.SKIP_CHILDREN } else { VisitAction.WALK_CHILDREN }
        }).Walk()
    }

    // Returns true if the children of the node need no further check.
    private func CheckNode(node: Node): Bool {
        if (node is PointerExpr || node is ArrayExpr || node is ArrayLit) {
            // An inferred element type may have no corresponding type syntax.
            Report(node, CollectNames(node.GetTy()))
        }
        if (let Some(ref) <- (node as NameReferenceExpr)) {
            if (let Some(target) <- ref.GetTarget()) {
                // A static variable is loaded from its global symbol, whatever type qualifies it.
                if (IsStaticVarOfNominalType(target)) {
                    return true
                }
                if (Report(ref, CollectStaticMemberNames(ref, target))) {
                    return true
                }
                if (target.TestAttr(Attribute.ENUM_CONSTRUCTOR) && Report(ref, CollectNames(ref.GetTy()))) {
                    return true
                }
                if (target is GenericParamDecl && !IsInternalParam(target)) {
                    return Report(ref, ArrayList<String>([target.identifier.Val()]))
                }
                if (!ref.HasNonEmptyTypeArguments() && ref.HasNonEmptyInstantiationTypes()) {
                    let names = ArrayList<String>()
                    for (ty in ref.instTys) { AddNames(ty, names) }
                    return Report(ref, names) && !(ref is MemberAccess)
                }
            }
        }
        return node is Type && Report(node, CollectNames(node.GetTy()))
    }

    private func Report(node: Node, names: ArrayList<String>): Bool {
        for (name in names where reported.add(name)) {
            DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_cfunc_cannot_capture_generic, node,
                arguments: [name]).Emit()
        }
        return !names.isEmpty()
    }

    private func CollectNames(ty: Option<Ty>): ArrayList<String> {
        let names = ArrayList<String>()
        AddNames(ty, names)
        return names
    }

    private func AddNames(ty: Option<Ty>, names: ArrayList<String>): Unit {
        if (!Ty.IsTyCorrect(ty)) {
            return
        }
        for (arg in ty.getOrThrow().GetGenericTyArgs()) {
            let decl = (arg as GenericsTy).flatMap({ generic => generic.decl })
            if (let Some(param) <- decl) {
                if (IsInternalParam(param)) {
                    continue
                }
            }
            let name = decl.map({ param => param.identifier.Val() }) ?? arg.String()
            if (!names.contains(name)) {
                names.add(name)
            }
        }
    }

    private func CollectStaticMemberNames(ref: NameReferenceExpr, target: Decl): ArrayList<String> {
        let names = ArrayList<String>()
        let decl: Decl = (target as FuncDecl).flatMap({ fd => fd.propDecl }) ?? target
        if (!decl.TestAttr(Attribute.STATIC) || !decl.IsFuncOrProp()) {
            return names
        }
        let outer = decl.outerDecl ?? return names
        if (!outer.IsNominalDecl() || !Ty.IsTyCorrect(outer.GetTy())) {
            return names
        }
        for (ty in ResolveParentTys(ref, outer.GetTy().getOrThrow())) {
            AddNames(ty, names)
        }
        if (!names.isEmpty()) {
            // The children of a reported reference are skipped, so include its explicit type arguments.
            for (typeNode in ref.typeArguments) {
                AddNames(typeNode.GetTy(), names)
            }
            for (ty in ref.instTys) { AddNames(ty, names) }
        }
        return names
    }

    // Explicit qualification keeps the written type; unqualified access promotes the enclosing type.
    private func ResolveParentTys(ref: NameReferenceExpr, outerTy: Ty): ArrayList<Ty> {
        let tys = ArrayList<Ty>()
        if (let Some(base) <- (ref as MemberAccess).flatMap({ ma => ma.baseExpr })) {
            if (Ty.IsTyCorrect(base.GetTy())) {
                tys.add(base.GetTy().getOrThrow())
                return tys
            }
        }
        if (let Some(current) <- GetCurInheritableDecl(ctx, ref.scopeName)) {
            if (Ty.IsTyCorrect(current.GetTy())) {
                for (ty in Promotion(typeManager).Promote(current.GetTy().getOrThrow(), outerTy).values) {
                    tys.add(ty)
                }
            }
        }
        if (tys.isEmpty() && Ty.IsTyCorrect(ref.matchedParentTy)) {
            tys.add(ref.matchedParentTy.getOrThrow())
        }
        return tys
    }
}

private func IsStaticVarOfNominalType(target: Decl): Bool {
    return target.astKind == ASTKind.VAR_DECL && target.TestAttr(Attribute.STATIC) &&
        !target.TestAttr(Attribute.ENUM_CONSTRUCTOR) && (target.outerDecl?.IsNominalDecl() ?? false)
}
