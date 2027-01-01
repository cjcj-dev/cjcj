package cjcj::sema.TypeCheckExpr

import std.collection.*
import cjcj::ast.*
import cjcj::sema.*
import cjcj::sema.Desugar.*

internal func GetChildBinaryExpr(child: Expr): Option<BinaryExpr> {
    if (let Some(binary) <- (child as BinaryExpr)) {
        if (let None <- binary.desugarExpr) {
            return Some(binary)
        }
    }
    if (let Some(parenExpr) <- (child as ParenExpr)) {
        if (let Some(innerExpr) <- parenExpr.expr) {
            if (let Some(innerBinary) <- (innerExpr as BinaryExpr)) {
                if (let None <- innerBinary.desugarExpr) {
                    return Some(innerBinary)
                }
            }
        }
    }
    return None
}

internal func HasInvalidChild(be: BinaryExpr): Bool {
    let stack = ArrayList<Node>()
    stack.add(be)
    while (!stack.isEmpty()) {
        let current = stack[stack.size - 1]
        stack.remove(at: stack.size - 1)
        if (let Some(expr) <- (current as Expr)) {
            if (let Some(desugar) <- expr.desugarExpr) {
                stack.add(desugar)
                continue
            }
        }
        if (current.TestAnyAttr(Attribute.IS_BROKEN, Attribute.HAS_BROKEN)) {
            return true
        }
        if (let Some(expr2) <- (current as Expr)) {
            if (expr2.IsReferenceExpr() && !Ty.IsInitialTy(expr2.GetTy())) {
                if ((let None <- expr2.GetTarget()) && !Ty.IsTyCorrect(expr2.GetTy())) {
                    return true
                }
                continue
            }
        }
        let children = current.Children()
        var idx = children.size
        while (idx > 0) {
            idx--
            stack.add(children[idx])
        }
    }
    return false
}

private func MarkOutermostBinaryExpr(setOutermost: Bool, node: Node): Unit {
    let shouldMark = Box<Bool>(setOutermost)
    let walker = Walker(node, visitPre: { current: Node =>
        if (let Some(binary) <- (current as BinaryExpr)) {
            if (shouldMark.value) {
                binary.EnableAttr(Attribute.IS_OUTERMOST)
            }
            if (let Some(leftExpr) <- binary.leftExpr) {
                MarkOutermostBinaryExpr(false, leftExpr)
            }
            if (let Some(rightExpr) <- binary.rightExpr) {
                MarkOutermostBinaryExpr(false, rightExpr)
            }
            shouldMark.value = true
            return VisitAction.SKIP_CHILDREN
        } else if (let Some(parenExpr) <- (current as ParenExpr)) {
            if (let Some(innerExpr) <- parenExpr.expr) {
                MarkOutermostBinaryExpr(shouldMark.value, innerExpr)
            }
            return VisitAction.SKIP_CHILDREN
        } else {
            shouldMark.value = true
        }
        return VisitAction.WALK_CHILDREN
    })
    let _ = walker.Walk()
}

public func MarkOutermostBinaryExpressions(pkg: Package): Unit {
    MarkOutermostBinaryExpr(true, pkg)
}

internal func SynBinaryLeafs(typeManager: TypeManager, be: BinaryExpr,
    synthesizer: Option<BinaryOperandSynthesizer>): Unit {
    let stack = ArrayList<Node>()
    stack.add(be)
    while (!stack.isEmpty()) {
        let current = stack[stack.size - 1]
        stack.remove(at: stack.size - 1)
        if (let Some(expr) <- (current as Expr)) {
            if (let Some(desugar) <- expr.desugarExpr) {
                stack.add(desugar)
                continue
            }
        }
        if (current.TestAnyAttr(Attribute.IS_BROKEN, Attribute.HAS_BROKEN) || (let Some(_) <- (current as Pattern))) {
            continue
        }
        var skipChildren = false
        if (let Some(callExpr) <- (current as CallExpr)) {
            if (let Some(baseFunc) <- callExpr.baseFunc) {
                SetIsNotAlone(baseFunc)
                if (let Some(nameRef) <- (baseFunc as NameReferenceExpr)) {
                    nameRef.callOrPattern = Some(callExpr)
                }
            }
        } else if (let Some(memberAccess) <- (current as MemberAccess)) {
            if (!IsFieldOperator(memberAccess.field.Val())) {
                let _ = SynBinaryOperand(typeManager, memberAccess, synthesizer)
                skipChildren = true
            }
        } else if (let Some(refExpr) <- (current as RefExpr)) {
            let _ = SynBinaryOperand(typeManager, refExpr, synthesizer)
        }
        if (!skipChildren) {
            let children = current.Children()
            var idx = children.size
            while (idx > 0) {
                idx--
                stack.add(children[idx])
            }
        }
    }
}
