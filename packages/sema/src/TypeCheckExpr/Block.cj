package cjcj::sema.TypeCheckExpr

import cjcj::ast.*
import cjcj::sema.*

extend TypeChecker {
    public func SynthesizeAndReplaceIdealTy(ctx: CheckerContext, node: Node): Bool {
        var valid = false
        try (ds = DiagSuppressor(impl.diag)) {
            valid = Ty.IsTyCorrect(SynthesizeNode(ctx.Ctx(), ctx.SynthPos(), node)) &&
                ReplaceIdealTy(impl.typeManager, node, diag: impl.diag) && !ds.HasError()
            ds.ReportDiag()
        }
        return valid
    }

    public func SynBlock(ctx: CheckerContext, b: Block): Ty {
        if (b.body.isEmpty()) {
            b.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
            return b.GetTy().getOrThrow()
        }
        var existInvalid = false
        for (idx in 0..b.body.size) {
            let exprPos = if (idx == b.body.size - 1 && ctx.SynthPos() != SynPos.UNUSED) {
                SynPos.IMPLICIT_RETURN
            } else { SynPos.UNUSED }
            existInvalid = !SynthesizeAndReplaceIdealTy(ctx.With(exprPos), b.body[idx]) || existInvalid
        }
        let lastNode = b.body[b.body.size - 1]
        if (existInvalid) {
            b.SetTy(TypeManager.GetInvalidTy())
        } else if (lastNode.IsDecl()) {
            b.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        } else {
            b.SetTy(lastNode.GetTy().getOrThrow())
        }
        return b.GetTy().getOrThrow()
    }

    public func ChkBlock(ctx: ASTContext, target: Ty, b: Block): Bool {
        let unitTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
        if (b.body.isEmpty()) {
            b.SetTy(unitTy)
            let ret = impl.typeManager.IsSubtype(b.GetTy().getOrThrow(), target)
            if (!ret && b.TestAttr(Attribute.UNSAFE)) {
                if (let Some(diag) <- impl.diag) { DiagMismatchedTypes(diag, b, target) }
            }
            return ret
        }
        var isWellTyped = true
        if (b.body.size > 1) {
            for (idx in 0..b.body.size - 1) {
                isWellTyped = SynthesizeAndReplaceIdealTy(
                    CheckerContext(ctx, SynPos.UNUSED), b.body[idx]) && isWellTyped
            }
        }
        var lastNode = b.body[b.body.size - 1]
        if (!b.TestAttr(Attribute.COMPILER_ADD) && lastNode.TestAttr(Attribute.COMPILER_ADD) &&
            lastNode.astKind == ASTKind.RETURN_EXPR) {
            if ((let Some(returnExpr) <- (lastNode as ReturnExpr)) && (let Some(innerExpr) <- returnExpr.expr)) {
                lastNode = innerExpr
            }
        }
        if (lastNode.IsDecl()) {
            let typeMatched = impl.typeManager.IsSubtype(unitTy, target)
            isWellTyped = SynthesizeAndReplaceIdealTy(
                CheckerContext(ctx, SynPos.IMPLICIT_RETURN), lastNode) && typeMatched && isWellTyped
            if (isWellTyped) {
                b.SetTy(unitTy)
                return true
            }
            b.SetTy(TypeManager.GetInvalidTy())
            if (!typeMatched) {
                if (let Some(diag2) <- impl.diag) {
                    DiagMismatchedTypesWithFoundTy(diag2, lastNode, target, unitTy,
                        note: "definitions and declarations are always of type 'Unit'")
                }
            }
            return false
        }
        if ((let Some(lastExpr) <- (lastNode as Expr)) && Check(ctx, target, lastExpr) && isWellTyped) {
            b.SetTy(lastExpr.GetTy().getOrThrow())
            return true
        }
        b.SetTy(TypeManager.GetInvalidTy())
        return false
    }

    internal func SynthesizeBlock(ctx: ASTContext, block: Block): Ty {
        return SynthesizeBlock(ctx, SynPos.NONE, block)
    }

    internal func SynthesizeBlock(ctx: ASTContext, pos: SynPos, block: Block): Ty {
        if (block.body.isEmpty()) {
            let unitTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
            block.SetTy(unitTy)
            return unitTy
        }
        MarkUnsafeBlockChildren(block)
        var existInvalid = false
        for (idx in 0..block.body.size) {
            let item = block.body[idx]
            let exprPos = if (idx == block.body.size - 1 && pos != SynPos.UNUSED) {
                SynPos.IMPLICIT_RETURN
            } else {
                SynPos.UNUSED
            }
            if (!SynthesizeAndReplaceIdealTy(ctx, exprPos, item)) {
                existInvalid = true
            }
        }
        let lastNode = block.body[block.body.size - 1]
        if (existInvalid) {
            block.SetTy(TypeManager.GetInvalidTy())
        } else if (lastNode.IsDecl()) {
            block.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        } else {
            block.SetTy(lastNode.GetTy() ?? TypeManager.GetInvalidTy())
        }
        return block.GetTy() ?? TypeManager.GetInvalidTy()
    }

    internal func SynthesizeAndReplaceIdealTy(ctx: ASTContext, pos: SynPos, node: Node): Bool {
        var valid = false
        try (ds = DiagSuppressor(impl.diag)) {
            valid = Ty.IsTyCorrect(SynthesizeNode(ctx, pos, node)) &&
                ReplaceIdealTy(impl.typeManager, node, diag: impl.diag) &&
                !ds.HasError()
            ds.ReportDiag()
        }
        return valid
    }

    internal func MarkUnsafeBlockChildren(block: Block): Unit {
        if (!block.TestAttr(Attribute.UNSAFE) && block.unsafePos.IsZero()) {
            return
        }
        block.EnableAttr(Attribute.UNSAFE)
        let walker = Walker(block, visitPre: { node: Node =>
            if (let Some(_) <- (node as CallExpr)) {
                node.EnableAttr(Attribute.UNSAFE)
            }
            if (let Some(expr) <- (node as OverloadableExpr)) {
                expr.EnableAttr(Attribute.UNSAFE)
            }
            if (let Some(_) <- (node as InlineAsmExpr)) {
                node.EnableAttr(Attribute.UNSAFE)
            }
            VisitAction.WALK_CHILDREN
        })
        let _ = walker.Walk()
    }

    internal func CheckBlock(ctx: ASTContext, target: Ty, block: Block): Bool {
        if (block.body.isEmpty()) {
            return this.ChkBlock(ctx, target, block)
        }
        MarkUnsafeBlockChildren(block)
        let unitTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
        var isWellTyped = true
        if (block.body.size > 1) {
            for (idx in 0..block.body.size - 1) {
                isWellTyped = SynthesizeAndReplaceIdealTy(ctx, SynPos.UNUSED, block.body[idx]) && isWellTyped
            }
        }
        if (let Some(lastNode) <- block.GetLastExprOrDecl()) {
            var nodeForCheck = lastNode
            if (!block.TestAttr(Attribute.COMPILER_ADD) && lastNode.TestAttr(Attribute.COMPILER_ADD) &&
                lastNode.astKind == ASTKind.RETURN_EXPR) {
                if (let Some(returnExpr) <- (lastNode as ReturnExpr)) {
                    if (let Some(innerExpr) <- returnExpr.expr) {
                        nodeForCheck = innerExpr
                    }
                }
            }
            if (nodeForCheck.IsDecl()) {
                let typeMatched = impl.typeManager.IsSubtype(unitTy, target)
                isWellTyped = SynthesizeAndReplaceIdealTy(ctx, SynPos.IMPLICIT_RETURN, nodeForCheck) && typeMatched &&
                    isWellTyped
                if (isWellTyped) {
                    block.SetTy(unitTy)
                    return true
                }
                if (!typeMatched) {
                    if (let Some(diagValue) <- impl.diag) {
                        DiagMismatchedTypesWithFoundTy(diagValue, nodeForCheck, target, unitTy,
                            note: "definitions and declarations are always of type 'Unit'")
                    }
                }
            } else {
                if (let Some(lastExpr) <- (nodeForCheck as Expr)) {
                    let checked = Check(ctx, target, lastExpr)
                    if (isWellTyped && checked) {
                        block.SetTy(lastExpr.GetTy() ?? TypeManager.GetInvalidTy())
                        return true
                    }
                }
            }
        }
        block.SetTy(TypeManager.GetInvalidTy())
        return false
    }

    internal func SynthesizeExclaveExpr(ctx: ASTContext, expr: ExclaveExpr): Ty {
        let block = expr.body.getOrThrow()
        let owner = GetCurFuncBody(ctx, expr.scopeName)
        var result: Ty = TypeManager.GetNothingTy()
        if ((let Some(body) <- owner) && (let Some(ty) <- body.GetTy()) && (let Some(ft) <- (ty as FuncTy))) {
            if (ft.retTy.kind == TypeKind.TYPE_QUEST) {
                let inferred = SynthesizeBlock(ctx, SynPos.EXPR_ARG, block)
                if (Ty.IsTyCorrect(inferred) && !inferred.HasQuestTy() && !inferred.HasIdealTy()) { result = inferred }
            } else if (body.funcDecl.map({ fd => fd.TestAttr(Attribute.CONSTRUCTOR) || fd.IsFinalizer() }) ?? false) {
                let _ = SynthesizeBlock(ctx, SynPos.EXPR_ARG, block)
            } else {
                if (let Some(slot) <- body.retType) {
                    SetExpectedResultMode(block, ExpectedReturnMode(body, slot))
                } else if (ft.retMode != ASTMode.NOT) {
                    SetExpectedResultMode(block, ft.retMode)
                }
                if (!CheckBlock(ctx, ft.retTy, block)) { result = TypeManager.GetInvalidTy() }
            }
        } else {
            let _ = SynthesizeBlock(ctx, SynPos.EXPR_ARG, block)
        }
        expr.SetTy(result)
        return FinishSynthesize(ctx, expr, result)
    }
}
