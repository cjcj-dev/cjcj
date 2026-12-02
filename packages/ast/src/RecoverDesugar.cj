package cjcj::ast

import std.collection.*
import std.sync.Mutex

// Recovery is also called through Expr methods, which do not take an ASTContext.
private let bodyTrashMutex = Mutex()
private let bodyTrashBuffers = HashMap<Int64, ArrayList<(File, Node)>>()

public func SetBodyTrashBuffer(buffer: Option<ArrayList<(File, Node)>>): Unit {
    synchronized(bodyTrashMutex) {
        let id = Thread.currentThread.id
        if (let Some(delta) <- buffer) { bodyTrashBuffers[id] = delta } else { bodyTrashBuffers.remove(id) }
    }
}

public func AddToFileTrash(file: File, node: Node): Unit {
    let buffer = synchronized(bodyTrashMutex) { bodyTrashBuffers.get(Thread.currentThread.id) }
    if (let Some(delta) <- buffer) { delta.add((file, node)) } else { file.trashBin.add(node) }
}


private func UnsetCallExprOfNode(expr: Expr): Unit {
    if (let Some(nameRef) <- (expr as NameReferenceExpr)) {
        nameRef.isAlone = true
        nameRef.callOrPattern = None
    }
}

private func UnsetCallExprOfChild(child: Option<Expr>): Unit {
    if (let Some(expr) <- child) {
        UnsetCallExprOfNode(expr)
    }
}

public func RecoverToSubscriptExpr(se: SubscriptExpr): Unit {
    if ((let Some(desugar) <- se.desugarExpr) && desugar is CallExpr) {
        UnsetCallExprOfChild(se.baseExpr)
        for (index in se.indexExprs) {
            index.mapExpr = None
        }
        se.desugarExpr = None
    }
}

public func RecoverToUnaryExpr(ue: UnaryExpr): Unit {
    if ((let Some(desugar) <- ue.desugarExpr) && desugar is CallExpr) {
        UnsetCallExprOfChild(ue.expr)
        ue.desugarExpr = None
    }
}

public func RecoverToBinaryExpr(be: BinaryExpr): Unit {
    if (let Some(desugar) <- be.desugarExpr) {
        if (let Some(callExpr) <- (desugar as CallExpr)) {
            match (be.op) {
                case TokenKind.PIPELINE => UnsetCallExprOfChild(be.rightExpr)
                case TokenKind.COMPOSITION =>
                    UnsetCallExprOfChild(be.leftExpr)
                    UnsetCallExprOfChild(be.rightExpr)
                case _ =>
                    UnsetCallExprOfChild(be.leftExpr)
                    // The discarded call is kept for diagnostics. Detach its borrowed operands.
                    if ((let Some(baseFunc) <- callExpr.baseFunc) &&
                        (let Some(member) <- (baseFunc as MemberAccess))) {
                        member.baseExpr = None
                    }
                    if (!callExpr.args.isEmpty()) {
                        callExpr.args[0].expr = None
                    }
                    if (let Some(file) <- be.curFile) {
                        AddToFileTrash(file, desugar)
                    }
            }
        }
        be.desugarExpr = None
    }
}

public func RecoverToAssignExpr(ae: AssignExpr): Unit {
    if ((let Some(desugar) <- ae.desugarExpr) && (let Some(leftValue) <- ae.leftValue)) {
        if (desugar is CallExpr && (let Some(subscript) <- (leftValue as SubscriptExpr))) {
            for (index in subscript.indexExprs) {
                index.mapExpr = None
            }
            if (let Some(base) <- subscript.baseExpr) {
                base.mapExpr = None
                UnsetCallExprOfNode(base)
            }
            ae.desugarExpr = None
        } else if (desugar is AssignExpr) {
            leftValue.mapExpr = None
            ae.desugarExpr = None
        }
    }
}

public func RecoverCallFromArrayExpr(ce: CallExpr): Unit {
    if ((let Some(desugar) <- ce.desugarExpr) && desugar is ArrayExpr) {
        ce.desugarExpr = None
    }
}

public func RecoverJArrayCtorCall(ce: CallExpr): Unit {
    RecoverCallFromArrayExpr(ce)
}

public func RecoverToCallExpr(ce: CallExpr): Unit {
    let desugar = ce.desugarExpr ?? return ()
    if (let Some(callExpr) <- (desugar as CallExpr)) {
        if (callExpr.desugarExpr.isSome()) {
            RecoverToCallExpr(callExpr)
            ce.callKind = callExpr.callKind
        }
        if (ce.callKind == CallKind.CALL_VARIADIC_FUNCTION) {
            RecoverFromVariadicCallExpr(ce)
            return
        }
        if ((let Some(baseFunc) <- callExpr.baseFunc) &&
            (let Some(member) <- (baseFunc as MemberAccess)) && member.field == "()") {
            // The discarded call is kept for diagnostics. Detach its borrowed children.
            member.baseExpr = None
            callExpr.args.clear()
            if (let Some(file) <- ce.curFile) {
                AddToFileTrash(file, desugar)
            }
            ce.desugarExpr = None
        }
    } else if (desugar is ArrayExpr || desugar is PointerExpr || desugar is TypeConvExpr) {
        ce.desugarExpr = None
    }
}

public func RecoverFromVariadicCallExpr(ce: CallExpr): Unit {
    if ((let Some(desugar) <- ce.desugarExpr) && (let Some(callExpr) <- (desugar as CallExpr))) {
        ce.callKind = callExpr.callKind
        // Only a generated intermediate call can have ceded its callee to the packed call.
        if (ce.baseFunc.isNone()) {
            ce.baseFunc = callExpr.baseFunc
        }
        ce.desugarExpr = None
    }
}
