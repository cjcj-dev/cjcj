package cjcj::sema

import std.collection.*
import cjcj::ast.*
import cjcj::lex.TokenKind

// An executed call or property access on the way from one body to another.
private class ConstructorDependency {
    ConstructorDependency(
        let site: Node,
        let callee: FuncBody,
        let fromField!: Bool,
        let call!: Option<CallExpr> = None,
        let defaultParam!: Option<FuncParam> = None
    ) {}
}

// Follow only calls whose implementation is known in this compilation. Reading a function value, including a lambda
// stored in a field, does not execute its body.
private func GetCalledBody(base: Expr): Option<FuncBody> {
    var expr = UnwrapParenExpr(base)
    let aliases = HashSet<Node>()
    while (let Some(variable) <- expr.GetTarget().flatMap({ decl => decl as VarDecl })) {
        if (variable.isVar || !aliases.add(variable)) { return None }
        expr = UnwrapParenExpr(variable.initializer ?? return None)
    }
    if (let Some(lambda) <- (expr as LambdaExpr)) {
        return lambda.funcBody
    }
    let target = expr.GetTarget().flatMap({ decl => decl as FuncDecl }) ?? return None
    if (target.TestAttr(Attribute.IMPORTED) || target.IsOpen()) { return None }
    return target.funcBody
}

private func IsDeferredCode(node: Node): Bool {
    return node.astKind == ASTKind.FUNC_DECL || node.astKind == ASTKind.LAMBDA_EXPR ||
        node.astKind == ASTKind.ANNOTATION
}

private func StopsWalk(walker: Walker): Bool {
    return walker.Walk() == VisitAction.STOP_NOW
}

private func IsLoop(node: Node): Bool {
    return node.astKind == ASTKind.WHILE_EXPR || node.astKind == ASTKind.DO_WHILE_EXPR ||
        node.astKind == ASTKind.FOR_IN_EXPR
}

// A throw in a protected block can be handled locally, but one in a handler or finally block can still escape.
private func MayThrowFromBody(body: Block, pending: ArrayList<FuncBody>): Bool {
    let protectedBlocks = HashSet<Node>()
    return StopsWalk(Walker(body, visitPre: { node: Node =>
        if (protectedBlocks.contains(node) || IsDeferredCode(node)) { return VisitAction.SKIP_CHILDREN }
        if (let Some(attempt) <- (node as TryExpr) && !attempt.catchBlocks.isEmpty() &&
            let Some(block) <- attempt.tryBlock) {
            protectedBlocks.add(block)
        }
        let call = node as CallExpr
        if (node.astKind == ASTKind.THROW_EXPR || (call.isSome() && IsNothingTyped(node))) {
            return VisitAction.STOP_NOW
        }
        if (let Some(callee) <- call.flatMap({ value => value.baseFunc }).flatMap(GetCalledBody)) {
            pending.add(callee)
        }
        VisitAction.WALK_CHILDREN
    }))
}

private func IsNothingTyped(node: Node): Bool {
    return node.GetTy().map({ ty => ty.IsNothing() }) ?? false
}

private func MayExitThroughCall(call: CallExpr): Bool {
    if (IsNothingTyped(call)) { return true }
    let pending = ArrayList<FuncBody>()
    if (let Some(callee) <- call.baseFunc.flatMap(GetCalledBody)) { pending.add(callee) }
    let visited = HashSet<Node>()
    while (!pending.isEmpty()) {
        let callee = pending.remove(at: pending.size - 1)
        let body = callee.body ?? continue
        if (visited.add(callee) && MayThrowFromBody(body, pending)) { return true }
    }
    return false
}

private func MayExitBlock(statement: Node): Bool {
    let nestedLoops = HashSet<Node>()
    return StopsWalk(Walker(statement, visitPre: { node: Node =>
        if (node.astKind == ASTKind.FUNC_DECL || node.astKind == ASTKind.LAMBDA_EXPR) {
            return VisitAction.SKIP_CHILDREN
        }
        if (IsLoop(node)) { nestedLoops.add(node) }
        let exits = if (let Some(jump) <- (node as JumpExpr)) {
            // A jump consumed by a loop inside this statement cannot bypass the next statement.
            !(jump.refLoop.map({ loop => nestedLoops.contains(loop) }) ?? false)
        } else if (let Some(call) <- (node as CallExpr)) {
            MayExitThroughCall(call)
        } else {
            node.astKind == ASTKind.RETURN_EXPR || node.astKind == ASTKind.THROW_EXPR
        }
        if (exits) { VisitAction.STOP_NOW } else { VisitAction.WALK_CHILDREN }
    }))
}

private func MarkConditional(conditional: HashSet<Node>, node: Option<Node>): Unit {
    if (let Some(value) <- node) { conditional.add(value) }
}

// A call following a possible early exit is not on every path through the block.
private func MarkConditionalTail(block: Block, conditional: HashSet<Node>): Unit {
    var mayExit = false
    for (i in 0..block.body.size) {
        if (mayExit) {
            conditional.add(block.body[i])
        } else if (i + 1 < block.body.size) {
            mayExit = MayExitBlock(block.body[i])
        }
    }
}

// A factory can select different constructors for different inputs. Indirect cycles follow the condition or selector
// itself, but never assume that a particular branch runs.
private func IsConditionalCallSite(node: Node, conditional: HashSet<Node>): Bool {
    if (conditional.remove(node) || node.astKind == ASTKind.MATCH_CASE || node.astKind == ASTKind.MATCH_CASE_OTHER) {
        return true
    }
    if (let Some(block) <- (node as Block)) {
        MarkConditionalTail(block, conditional)
    } else if (let Some(attempt) <- (node as TryExpr)) {
        for (handler in attempt.catchBlocks) { conditional.add(handler) }
    } else if (let Some(branch) <- (node as IfExpr)) {
        MarkConditional(conditional, branch.thenBody.map({ body => body }))
        MarkConditional(conditional, branch.elseBody.map({ body => body }))
    } else if (let Some(loop) <- (node as WhileExpr)) {
        MarkConditional(conditional, loop.body.map({ body => body }))
    } else if (let Some(forIn) <- (node as ForInExpr)) {
        MarkConditional(conditional, forIn.patternGuard.map({ guard => guard }))
        MarkConditional(conditional, forIn.body.map({ body => body }))
    } else if (let Some(binary) <- (node as BinaryExpr) && (binary.op == TokenKind.AND ||
        binary.op == TokenKind.OR || binary.op == TokenKind.COALESCING)) {
        MarkConditional(conditional, binary.rightExpr.map({ right => right }))
    }
    return false
}

// `T.hook()` on a type parameter, or an unqualified `hook()` in an open type, can resolve to a redefinition. A call
// qualified by a concrete type keeps its declared target.
private func HasUncertainStaticTarget(site: Node, owner: Option<Decl>): Bool {
    let target = site.GetTarget() ?? return false
    if (!target.TestAttr(Attribute.STATIC)) { return false }
    if (let Some(access) <- (site as MemberAccess)) {
        return access.baseExpr.flatMap({ base => base.GetTy() }).map({ ty => ty.IsGeneric() }) ?? false
    }
    return (owner.map({ decl => decl.IsOpen() }) ?? false) && (target.outerDecl.map({ decl => decl.IsOpen() }) ?? false)
}

private func CallsParameter(body: FuncBody, param: FuncParam): Bool {
    let block = body.body ?? return false
    let conditional = HashSet<Node>()
    return StopsWalk(Walker(block, visitPre: { node: Node =>
        if (IsDeferredCode(node) || IsConditionalCallSite(node, conditional)) { return VisitAction.SKIP_CHILDREN }
        if (let Some(base) <- (node as CallExpr).flatMap({ call => call.baseFunc }) &&
            let Some(target) <- UnwrapParenExpr(base).GetTarget() && refEq(target, param)) {
            return VisitAction.STOP_NOW
        }
        VisitAction.WALK_CHILDREN
    }))
}

// Callbacks are resolved at the call site: a cached callee body can receive a different lambda at each use, and merely
// storing a closure does not execute it.
private func CollectCallbackDependencies(calls: ArrayList<ConstructorDependency>, edge: ConstructorDependency): Unit {
    let call = edge.call ?? return ()
    if (edge.callee.body.isNone() || edge.callee.paramLists.isEmpty()) { return }
    let params = edge.callee.paramLists[0].params
    let desugared = call.desugarArgs
    let argCount = desugared.map({ args => args.size }) ?? call.args.size
    for (i in 0..params.size where i < argCount) {
        let arg = if (let Some(args) <- desugared) { args[i] } else { Some(call.args[i]) }
        let expr = UnwrapParenExpr(arg.flatMap({ value => value.expr }) ?? continue)
        if (expr.astKind != ASTKind.LAMBDA_EXPR && expr.astKind != ASTKind.REF_EXPR) { continue }
        let callback = GetCalledBody(expr) ?? continue
        if (CallsParameter(edge.callee, params[i])) {
            calls.add(ConstructorDependency(expr, callback, fromField: edge.fromField, defaultParam: edge.defaultParam))
        }
    }
}

private func GetPropertyDependency(site: Node, owner: Option<Decl>): Option<FuncBody> {
    let property = site.GetTarget().flatMap({ decl => decl as PropDecl }) ?? return None
    // An overridable property may dispatch to a different implementation at runtime.
    if (property.TestAttr(Attribute.IMPORTED) || property.IsOpen() || HasUncertainStaticTarget(site, owner)) { return None }
    let accessors = if (site.TestAttr(Attribute.LEFT_VALUE)) { property.setters } else { property.getters }
    return if (accessors.isEmpty()) { None } else { accessors[0].funcBody }
}

private func IsConstructorBody(body: FuncBody): Bool {
    return body.funcDecl.map({ decl => IsInstanceConstructor(decl) }) ?? false
}

private func UsesDefaultArgument(call: CallExpr, param: FuncParam): Bool {
    for (arg in call.args where arg.name.Val() == param.identifier.Val()) { return false }
    return true
}

private class ConstructorFrame {
    var next: Int64 = 0
    ConstructorFrame(let body: FuncBody, let calls: ArrayList<ConstructorDependency>) {}
    prop current: ConstructorDependency {
        get() { calls[next - 1] }
    }
}

// The direct pass only follows constructor calls, in any branch. The indirect pass also follows helpers, callbacks and
// property accessors, but only on unconditional paths.
private class RecursiveCtorSearch {
    private let dependencies = HashMap<Node, ArrayList<ConstructorDependency>>()
    private let fields = HashMap<Node, ArrayList<ConstructorDependency>>()
    private let finished = HashSet<Node>()
    var hasIndirectCall = false

    RecursiveCtorSearch(private let directOnly!: Bool) {}

    func IsFinished(body: FuncBody): Bool { finished.contains(body) }

    private func CollectCalls(root: Node, calls: ArrayList<ConstructorDependency>, fromField!: Bool,
        owner!: Option<Decl>, param!: Option<FuncParam> = None): Unit {
        let conditional = HashSet<Node>()
        let _ = Walker(root, visitPre: { node: Node =>
            if ((!directOnly && IsConditionalCallSite(node, conditional)) || IsDeferredCode(node)) {
                return VisitAction.SKIP_CHILDREN
            }
            let call = node as CallExpr
            if (let Some(baseFunc) <- call.flatMap({ value => value.baseFunc })) {
                let base = UnwrapParenExpr(baseFunc)
                if (let Some(callee) <- GetCalledBody(base) && !HasUncertainStaticTarget(base, owner)) {
                    let edge = ConstructorDependency(base, callee, fromField: fromField, call: call, defaultParam: param)
                    calls.add(edge)
                    if (!directOnly) { CollectCallbackDependencies(calls, edge) }
                }
            } else if (let Some(accessor) <- GetPropertyDependency(node, owner)) {
                calls.add(ConstructorDependency(node, accessor, fromField: fromField, defaultParam: param))
            }
            VisitAction.WALK_CHILDREN
        }).Walk()
    }

    private func GetFieldCalls(typeDecl: Decl): ArrayList<ConstructorDependency> {
        if (let Some(calls) <- fields.get(typeDecl)) { return calls }
        let calls = ArrayList<ConstructorDependency>()
        for (member in typeDecl.GetMemberDecls() where !member.TestAttr(Attribute.STATIC)) {
            if (let Some(initializer) <- (member as VarDecl).flatMap({ variable => variable.initializer })) {
                CollectCalls(initializer, calls, fromField: true, owner: typeDecl)
            }
        }
        fields[typeDecl] = calls
        return calls
    }

    // Default expressions of helpers run at the call site, also when one default calls another helper.
    private func CollectHelperDefaults(calls: ArrayList<ConstructorDependency>): Unit {
        let expanded = HashMap<Node, ArrayList<Option<FuncParam>>>()
        var i = 0
        while (i < calls.size) {
            let edge = calls[i]
            i++
            let call = edge.call ?? continue
            if (IsConstructorBody(edge.callee) || edge.callee.paramLists.isEmpty()) { continue }
            for (param in edge.callee.paramLists[0].params) {
                let value = param.assignment ?? continue
                if (!UsesDefaultArgument(call, param)) { continue }
                let origins = expanded.get(param) ?? ArrayList<Option<FuncParam>>()
                expanded[param] = origins
                if (origins.iterator().any({ origin => SameParam(origin, edge.defaultParam) })) { continue }
                origins.add(edge.defaultParam)
                CollectCalls(value, calls, fromField: edge.fromField,
                    owner: edge.callee.funcDecl.flatMap({ decl => decl.outerDecl }), param: edge.defaultParam)
            }
        }
    }

    private func GetCalls(body: FuncBody): ArrayList<ConstructorDependency> {
        if (let Some(calls) <- dependencies.get(body)) { return calls }
        let calls = ArrayList<ConstructorDependency>()
        dependencies[body] = calls
        let owner = body.funcDecl.flatMap({ decl => decl.outerDecl })
        let isConstructor = IsConstructorBody(body)
        if (isConstructor && let Some(typeDecl) <- owner) { calls.add(all: GetFieldCalls(typeDecl)) }
        if (let Some(block) <- body.body) { CollectCalls(block, calls, fromField: false, owner: owner) }
        if (isConstructor) {
            // Keep the parameter on each dependency so that an explicit argument can bypass its default.
            for (list in body.paramLists) {
                for (param in list.params) {
                    if (let Some(value) <- param.assignment) {
                        CollectCalls(value, calls, fromField: false, owner: owner,
                            param: if (directOnly) { None } else { param })
                    }
                }
            }
        }
        if (!directOnly) { CollectHelperDefaults(calls) }
        return calls
    }

    // A recursive helper is legal unless the cycle itself contains a constructor.
    private func GetCycle(stack: ArrayList<ConstructorFrame>, start: Int64): ArrayList<Node> {
        let path = ArrayList<Node>()
        var hasConstructor = false
        for (i in start..stack.size) {
            let frame = stack[i]
            let caller = if (i == start) { stack[stack.size - 1] } else { stack[i - 1] }
            if (let Some(param) <- frame.current.defaultParam &&
                !(caller.current.call.map({ call => UsesDefaultArgument(call, param) }) ?? false)) {
                return ArrayList<Node>()
            }
            if (IsConstructorBody(frame.body) && let Some(decl) <- frame.body.funcDecl) {
                hasConstructor = true
                path.add(decl)
            }
            path.add(frame.current.site)
        }
        if (!hasConstructor) { return ArrayList<Node>() }
        // A field initializer preceding its constructor is the better diagnostic location.
        let first = stack[start]
        if (IsConstructorBody(first.body) && first.current.fromField && let Some(decl) <- first.body.funcDecl &&
            (decl.TestAttr(Attribute.COMPILER_ADD) || first.current.site.begin < decl.begin)) {
            path.add(path.remove(at: 0))
        }
        path.add(path[0])
        return path
    }

    func FindCycle(root: FuncBody): ArrayList<Node> {
        let active = HashMap<Node, Int64>()
        let visited = HashSet<Node>()
        let stack = ArrayList<ConstructorFrame>()
        let enter = { body: FuncBody =>
            active[body] = stack.size
            visited.add(body)
            stack.add(ConstructorFrame(body, GetCalls(body)))
        }
        enter(root)
        var recursiveHelper = false
        while (!stack.isEmpty()) {
            let frame = stack[stack.size - 1]
            if (frame.next == frame.calls.size) {
                active.remove(frame.body)
                if (!recursiveHelper) { finished.add(frame.body) }
                stack.remove(at: stack.size - 1)
                continue
            }
            frame.next++
            let next = frame.current.callee
            if (directOnly && !IsConstructorBody(next)) {
                hasIndirectCall = true
                continue
            }
            if (let Some(start) <- active.get(next)) {
                let cycle = GetCycle(stack, start)
                if (!cycle.isEmpty()) {
                    finished.add(all: visited)
                    return cycle
                }
                // A later constructor may enter the same recursive group at a different member.
                recursiveHelper = true
            } else if (!finished.contains(next) && !visited.contains(next)) {
                enter(next)
            }
        }
        return ArrayList<Node>()
    }
}

private func SameParam(left: Option<FuncParam>, right: Option<FuncParam>): Bool {
    if (let Some(l) <- left && let Some(r) <- right) { return refEq(l, r) }
    return left.isNone() && right.isNone()
}

extend TypeCheckerImpl {
    // Direct cycles are reported per type, in declaration order. Constructors calling anything else wait until every
    // body of the package is resolved, because a helper can be declared later or in another file.
    public func CheckRecursiveConstructorCall(decls: ArrayList<Decl>): Unit {
        let search = RecursiveCtorSearch(directOnly: true)
        for (decl in decls where IsInstanceConstructor(decl)) {
            let body = (decl as FuncDecl).flatMap({ initDecl => initDecl.funcBody }) ?? continue
            search.hasIndirectCall = false
            let cycle = search.FindCycle(body)
            if (!cycle.isEmpty()) {
                if (let Some(diagValue) <- diag) { DiagRecursiveConstructorCall(diagValue, cycle) }
                return
            }
            if (search.hasIndirectCall) { pendingConstructorCalls.add(body) }
        }
    }

    internal func CheckPendingConstructorCalls(): Unit {
        if (pendingConstructorCalls.isEmpty()) { return }
        let search = RecursiveCtorSearch(directOnly: false)
        for (body in pendingConstructorCalls where !search.IsFinished(body)) {
            let cycle = search.FindCycle(body)
            if (!cycle.isEmpty() && let Some(diagValue) <- diag) { DiagRecursiveConstructorCall(diagValue, cycle) }
        }
        pendingConstructorCalls.clear()
    }
}
