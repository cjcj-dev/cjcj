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

private func RecoverOperatorCallee(call: CallExpr): Option<MemberAccess> {
    if (call.callKind == CallKind.CALL_VARIADIC_FUNCTION) {
        RecoverFromVariadicCallExpr(call)
    }
    return call.baseFunc.flatMap({ base => base as MemberAccess })
}

public func RecoverToSubscriptExpr(se: SubscriptExpr): Unit {
    if ((let Some(desugar) <- se.desugarExpr) && (let Some(call) <- (desugar as CallExpr)) &&
        RecoverOperatorCallee(call).isSome()) {
        UnsetCallExprOfChild(se.baseExpr)
        for (index in se.indexExprs) {
            index.mapExpr = None
        }
        se.desugarExpr = None
    }
}

public func RecoverToUnaryExpr(ue: UnaryExpr): Unit {
    if ((let Some(desugar) <- ue.desugarExpr) && (let Some(call) <- (desugar as CallExpr)) &&
        RecoverOperatorCallee(call).isSome()) {
        UnsetCallExprOfChild(ue.expr)
        ue.desugarExpr = None
    }
}

public func RecoverToBinaryExpr(be: BinaryExpr): Unit {
    if (let Some(desugar) <- be.desugarExpr) {
        if (let Some(callExpr) <- (desugar as CallExpr)) {
            match (be.op) {
                case TokenKind.PIPELINE =>
                    if (!(callExpr.sourceExpr.map({ source => source == be }) ?? false)) { return }
                    UnsetCallExprOfChild(be.rightExpr)
                case TokenKind.COMPOSITION =>
                    if (!(callExpr.sourceExpr.map({ source => source == be }) ?? false)) { return }
                    UnsetCallExprOfChild(be.leftExpr)
                    UnsetCallExprOfChild(be.rightExpr)
                case _ =>
                    let member = RecoverOperatorCallee(callExpr)
                    if (member.isNone()) {
                        return
                    }
                    UnsetCallExprOfChild(be.leftExpr)
                    // The discarded call is kept for diagnostics. Detach its borrowed operands.
                    if (let Some(access) <- member) {
                        access.baseExpr = None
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
        if ((let Some(call) <- (desugar as CallExpr)) &&
            (let Some(subscript) <- (leftValue as SubscriptExpr)) &&
            RecoverOperatorCallee(call).isSome()) {
            for (index in subscript.indexExprs) {
                index.mapExpr = None
            }
            if (let Some(receiver) <- subscript.baseExpr) {
                receiver.mapExpr = None
                UnsetCallExprOfNode(receiver)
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
        if (callExpr.callKind == CallKind.CALL_VARIADIC_FUNCTION) {
            RecoverFromVariadicCallExpr(callExpr)
            if (callExpr.desugarExpr.isSome()) { return }
            ce.callKind = callExpr.callKind
        }
        if (ce.callKind == CallKind.CALL_VARIADIC_FUNCTION) {
            RecoverFromVariadicCallExpr(ce)
            return
        }
        if ((let Some(baseFunc) <- callExpr.baseFunc) &&
            (let Some(member) <- (baseFunc as MemberAccess)) && member.field == "()") {
            // The discarded call is kept for diagnostics. Detach its borrowed children.
            RequirePrivateBodySyntax(callExpr)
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
    if ((let Some(desugar) <- ce.desugarExpr) && (let Some(callExpr) <- (desugar as CallExpr)) &&
        (let Some(source) <- callExpr.sourceExpr) && source == ce) {
        ce.callKind = callExpr.callKind
        // Only a generated intermediate call can have ceded its callee to the packed call.
        if (ce.baseFunc.isNone()) {
            ce.baseFunc = callExpr.baseFunc
        }
        ce.desugarExpr = None
    }
}
