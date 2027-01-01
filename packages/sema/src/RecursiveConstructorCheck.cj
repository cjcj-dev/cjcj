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

private func IsNothingTyped(node: Node): Bool {
    return node.GetTy().map({ ty => ty.IsNothing() }) ?? false
}

private func HasIntegerTy(node: Option<Expr>): Bool {
    return node.flatMap({ expr => expr.GetTy() }).map({ ty => ty.IsIntegerSubType() }) ?? false
}

private func CatchesEveryException(attempt: TryExpr): Bool {
    return attempt.catchPatterns.iterator().any({ pattern =>
        if (let Some(typed) <- (pattern as ExceptTypePattern)) {
            typed.types.iterator().any({ node =>
                let decl = node.GetTy().flatMap({ ty => ty as ClassTy }).flatMap({ ty => ty.declPtr }) ?? return false
                decl.identifier.Val() == "Exception" && decl.fullPackageName == "std.core"
            })
        } else {
            pattern.astKind == ASTKind.WILDCARD_PATTERN
        }
    })
}

// A return or jump that leaves root. A jump consumed by a loop inside root cannot bypass what follows it.
private func HasJumpOut(root: Node): Bool {
    let nestedLoops = HashSet<Node>()
    return StopsWalk(Walker(root, visitPre: { node: Node =>
        if (node.astKind == ASTKind.FUNC_DECL || node.astKind == ASTKind.LAMBDA_EXPR) {
            return VisitAction.SKIP_CHILDREN
        }
        if (IsLoop(node)) { nestedLoops.add(node) }
        let exits = if (let Some(jump) <- (node as JumpExpr)) {
            !(jump.refLoop.map({ loop => nestedLoops.contains(loop) }) ?? false)
        } else {
            node.astKind == ASTKind.RETURN_EXPR
        }
        if (exits) { VisitAction.STOP_NOW } else { VisitAction.WALK_CHILDREN }
    }))
}

// Integer arithmetic throws on overflow or on a zero divisor. Overloaded operators are already desugared to calls.
private func MayRaiseInArithmetic(node: Node): Bool {
    if (let Some(binary) <- (node as BinaryExpr)) {
        let op = binary.op
        return op == TokenKind.PIPELINE || (HasIntegerTy(binary.leftExpr) && (op == TokenKind.ADD || op == TokenKind.SUB ||
            op == TokenKind.MUL || op == TokenKind.DIV || op == TokenKind.MOD || op == TokenKind.EXP ||
            op == TokenKind.LSHIFT || op == TokenKind.RSHIFT))
    }
    if (let Some(unary) <- (node as UnaryExpr)) {
        return unary.op == TokenKind.SUB && HasIntegerTy(unary.expr) &&
            !(unary.expr.map({ operand => UnwrapParenExpr(operand).astKind == ASTKind.LIT_CONST_EXPR }) ?? false)
    }
    if (let Some(assign) <- (node as AssignExpr)) { return assign.isCompound && HasIntegerTy(assign.leftValue) }
    return node.astKind == ASTKind.INC_OR_DEC_EXPR
}

// Expressions that can raise without a call in the source: bounds checks, conversions, allocation sizes, iteration.
private func MayRaiseImplicitly(node: Node): Bool {
    if (node.astKind == ASTKind.THROW_EXPR || node.astKind == ASTKind.PERFORM_EXPR || node.astKind == ASTKind.RESUME_EXPR ||
        node.astKind == ASTKind.ARRAY_EXPR || node.astKind == ASTKind.INTERPOLATION_EXPR ||
        node.astKind == ASTKind.SYNCHRONIZED_EXPR) {
        return true
    }
    if (let Some(subscript) <- (node as SubscriptExpr)) {
        return !(subscript.baseExpr.flatMap({ base => base.GetTy() }).map({ ty => ty.IsTuple() }) ?? false)
    }
    if (let Some(conversion) <- (node as TypeConvExpr)) {
        return conversion.GetTy().map({ ty => ty.IsIntegerSubType() || ty.IsRune() }) ?? true
    }
    if (let Some(range) <- (node as RangeExpr)) { return range.stepExpr.isSome() }
    if (let Some(attempt) <- (node as TryExpr)) { return !attempt.resourceSpec.isEmpty() || !attempt.handlers.isEmpty() }
    if (let Some(forIn) <- (node as ForInExpr)) {
        return !(forIn.inExpression.map({ range => UnwrapParenExpr(range).astKind == ASTKind.RANGE_EXPR }) ?? false)
    }
    return MayRaiseInArithmetic(node)
}

// Calls without a visible body that still cannot raise: building an enum value and the constructor of core Object,
// which every class calls implicitly.
private func IsHarmlessCall(base: Expr): Bool {
    let target = UnwrapParenExpr(base).GetTarget() ?? return false
    if (target.TestAttr(Attribute.ENUM_CONSTRUCTOR)) { return true }
    return IsInstanceConstructor(target) && (target.outerDecl.flatMap({ decl => decl.GetTy() }).map({ ty => ty.IsObject() }) ?? false)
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

private func AssignedTarget(node: Node): Option<Expr> {
    let assign = (node as AssignExpr) ?? return None
    if (assign.desugarExpr.isSome()) { return None }
    let target = assign.leftValue.map({ value => UnwrapParenExpr(value) }) ?? return None
    return if (target.GetTarget().map({ decl => decl.astKind == ASTKind.PROP_DECL }) ?? false) { target } else { None }
}

private func MarkConditional(conditional: HashSet<Node>, node: Option<Node>): Unit {
    if (let Some(value) <- node) { conditional.add(value) }
}

private func MarkConditionalParts(node: Node, conditional: HashSet<Node>): Unit {
    if (let Some(branch) <- (node as IfExpr)) {
        MarkConditional(conditional, branch.thenBody.map({ body => body }))
        MarkConditional(conditional, branch.elseBody.map({ body => body }))
    } else if (let Some(binary) <- (node as BinaryExpr) && (binary.op == TokenKind.AND ||
        binary.op == TokenKind.OR || binary.op == TokenKind.COALESCING)) {
        MarkConditional(conditional, binary.rightExpr.map({ right => right }))
    } else if (let Some(assign) <- (node as AssignExpr) && (assign.op == TokenKind.AND_ASSIGN ||
        assign.op == TokenKind.OR_ASSIGN)) {
        MarkConditional(conditional, assign.rightExpr.map({ right => right }))
    }
}

private func GetFieldInitializers(typeDecl: Decl): ArrayList<Expr> {
    let values = ArrayList<Expr>()
    for (member in typeDecl.GetMemberDecls() where !member.TestAttr(Attribute.STATIC)) {
        if (let Some(value) <- (member as VarDecl).flatMap({ variable => variable.initializer })) { values.add(value) }
    }
    return values
}

private func UsesDefaultArgument(call: CallExpr, param: FuncParam): Bool {
    for (arg in call.args where arg.name.Val() == param.identifier.Val()) { return false }
    return true
}

// Decides whether control can leave a piece of code before reaching what follows it. Code that is not visible in this
// compilation, or that can be replaced at runtime, is assumed to raise. Results are kept per body for one search.
private class ExitAnalysis {
    private let mayRaise = HashMap<Node, Bool>()

    // Whether evaluating node itself, without its children, can raise. Known callees are only recorded.
    private func RaisesAt(node: Node, owner: Option<Decl>, callees: ArrayList<FuncBody>): Bool {
        if ((node as Expr).flatMap({ expr => expr.desugarExpr }).isSome()) { return false }
        if (let Some(call) <- (node as CallExpr)) {
            if (IsNothingTyped(call)) { return true }
            let base = UnwrapParenExpr(call.baseFunc ?? return true)
            if (IsHarmlessCall(base)) { return false }
            let callee = GetCalledBody(base) ?? return true
            if (HasUncertainStaticTarget(base, owner)) { return true }
            callees.add(callee)
            return false
        }
        if (node.GetTarget().map({ decl => decl.astKind == ASTKind.PROP_DECL }) ?? false) {
            callees.add(GetPropertyDependency(node, owner) ?? return true)
            return false
        }
        return MayRaiseImplicitly(node)
    }

    private func RaisesIn(root: Node, owner: Option<Decl>, callees: ArrayList<FuncBody>): Bool {
        let protectedBlocks = HashSet<Node>()
        return StopsWalk(Walker(root, visitPre: { node: Node =>
            if (protectedBlocks.contains(node) || IsDeferredCode(node)) { return VisitAction.SKIP_CHILDREN }
            if (let Some(attempt) <- (node as TryExpr) && CatchesEveryException(attempt) &&
                let Some(block) <- attempt.tryBlock) {
                protectedBlocks.add(block)
            }
            if (RaisesAt(node, owner, callees)) { VisitAction.STOP_NOW } else { VisitAction.WALK_CHILDREN }
        }))
    }

    // Default arguments and field initializers also run when the body is called.
    private func RaisesInBody(body: FuncBody, callees: ArrayList<FuncBody>): Bool {
        let owner = body.funcDecl.flatMap({ decl => decl.outerDecl })
        let isConstructor = IsConstructorBody(body)
        if (let Some(block) <- body.body) {
            if (RaisesIn(block, owner, callees)) { return true }
        } else if (!isConstructor) {
            return true
        }
        for (list in body.paramLists) {
            for (param in list.params) {
                if (let Some(value) <- param.assignment && RaisesIn(value, owner, callees)) { return true }
            }
        }
        if (isConstructor && let Some(typeDecl) <- owner) {
            for (value in GetFieldInitializers(typeDecl)) {
                if (RaisesIn(value, owner, callees)) { return true }
            }
        }
        return false
    }

    // Reads every body reachable from root once, then spreads the raising ones to their callers. This settles all of
    // them at the same time, including recursive groups.
    private func MayRaise(root: FuncBody): Bool {
        if (let Some(known) <- mayRaise.get(root)) { return known }
        let reached = ArrayList<FuncBody>([root])
        let callers = HashMap<Node, ArrayList<FuncBody>>()
        let raising = ArrayList<FuncBody>()
        mayRaise[root] = false
        var i = 0
        while (i < reached.size) {
            let body = reached[i]
            i++
            let callees = ArrayList<FuncBody>()
            var raises = RaisesInBody(body, callees)
            for (callee in callees where !raises) {
                if (let Some(known) <- mayRaise.get(callee)) {
                    raises = known
                } else {
                    mayRaise[callee] = false
                    reached.add(callee)
                }
                let waiting = callers.get(callee) ?? ArrayList<FuncBody>()
                callers[callee] = waiting
                waiting.add(body)
            }
            if (raises) {
                mayRaise[body] = true
                raising.add(body)
            }
        }
        while (!raising.isEmpty()) {
            let callee = raising.remove(at: raising.size - 1)
            let waiting = callers.get(callee) ?? continue
            for (caller in waiting where !(mayRaise.get(caller) ?? false)) {
                mayRaise[caller] = true
                raising.add(caller)
            }
        }
        return mayRaise.get(root) ?? false
    }

    private func AnyMayRaise(callees: ArrayList<FuncBody>): Bool {
        for (callee in callees where MayRaise(callee)) { return true }
        return false
    }

    private func MayLeave(root: Node, owner: Option<Decl>): Bool {
        let callees = ArrayList<FuncBody>()
        return HasJumpOut(root) || RaisesIn(root, owner, callees) || AnyMayRaise(callees)
    }

    // A default argument runs before the callee, so the callee may never be entered.
    private func MayRaiseInDefaults(node: Node): Bool {
        let call = (node as CallExpr) ?? return false
        let callee = call.baseFunc.flatMap(GetCalledBody) ?? return false
        if (callee.paramLists.isEmpty()) { return false }
        let owner = callee.funcDecl.flatMap({ decl => decl.outerDecl })
        for (param in callee.paramLists[0].params) {
            if (let Some(value) <- param.assignment && UsesDefaultArgument(call, param) && MayLeave(value, owner)) { return true }
        }
        return false
    }

    private func VisitNode(node: Node, owner: Option<Decl>, visit: (Node) -> Unit): Bool {
        if (MayRaiseInDefaults(node)) { return true }
        visit(node)
        let callees = ArrayList<FuncBody>()
        return RaisesAt(node, owner, callees) || AnyMayRaise(callees)
    }

    // Loops and protected blocks: what they always run, and whether the code after them can be skipped.
    private func VisitRegion(node: Node, owner: Option<Decl>, visit: (Node) -> Unit): Option<Bool> {
        if (let Some(attempt) <- (node as TryExpr)) {
            if (attempt.desugarExpr.isSome()) { return None }
            for (resource in attempt.resourceSpec) {
                if (VisitAlways(resource, owner, visit)) { return true }
            }
            let leaves = attempt.tryBlock.map({ block => VisitAlways(block, owner, visit) }) ?? false
            // A finally block also runs after an exception.
            if (let Some(block) <- attempt.finallyBlock && VisitAlways(block, owner, visit)) { return true }
            return (leaves || MayRaiseImplicitly(attempt)) && MayLeave(attempt, owner)
        }
        if (let Some(loop) <- (node as WhileExpr)) {
            if (let Some(condition) <- loop.condExpr && VisitAlways(condition, owner, visit)) { return true }
            return MayLeave(loop, owner)
        }
        if (let Some(loop) <- (node as ForInExpr)) {
            if (let Some(source) <- loop.inExpression && VisitAlways(source, owner, visit)) { return true }
            return MayLeave(loop, owner)
        }
        if (let Some(loop) <- (node as DoWhileExpr)) {
            if (let Some(body) <- loop.body && VisitAlways(body, owner, visit)) { return MayLeave(loop, owner) }
            return loop.condExpr.map({ condition => VisitAlways(condition, owner, visit) }) ?? false
        }
        return None
    }

    // Visits the nodes that evaluating root always reaches, in evaluation order: arguments before their call. Stops at
    // the first point where control may leave root, and returns whether there is one. A factory can select different
    // constructors for different inputs, so conditions and selectors are followed, but never a particular branch.
    func VisitAlways(root: Node, owner: Option<Decl>, visit: (Node) -> Unit): Bool {
        let conditional = HashSet<Node>()
        let skipped = HashSet<Node>()
        return StopsWalk(Walker(root, visitPre: { node: Node =>
            if (IsDeferredCode(node)) {
                skipped.add(node)
                return VisitAction.SKIP_CHILDREN
            }
            let isConditional = conditional.contains(node) || node.astKind == ASTKind.MATCH_CASE ||
                node.astKind == ASTKind.MATCH_CASE_OTHER
            let region = if (isConditional) { Some(MayLeave(node, owner)) } else { VisitRegion(node, owner, visit) }
            if (let Some(leaves) <- region) {
                skipped.add(node)
                return if (leaves) { VisitAction.STOP_NOW } else { VisitAction.SKIP_CHILDREN }
            }
            MarkConditionalParts(node, conditional)
            // The target of an assignment is written after the value is computed.
            if (let Some(target) <- AssignedTarget(node)) { skipped.add(target) }
            return VisitAction.WALK_CHILDREN
        }, visitPost: { node: Node =>
            if (skipped.contains(node)) { return VisitAction.KEEP_DECISION }
            let leaves = VisitNode(node, owner, visit) ||
                (AssignedTarget(node).map({ target => VisitNode(target, owner, visit) }) ?? false)
            if (leaves) { VisitAction.STOP_NOW } else { VisitAction.KEEP_DECISION }
        }))
    }

    private func CallsParameter(body: FuncBody, param: FuncParam): Bool {
        let block = body.body ?? return false
        let calls = ArrayList<Node>()
        let _ = VisitAlways(block, body.funcDecl.flatMap({ decl => decl.outerDecl })) { node =>
            if (let Some(base) <- (node as CallExpr).flatMap({ call => call.baseFunc }) &&
                let Some(target) <- UnwrapParenExpr(base).GetTarget() && refEq(target, param)) {
                calls.add(node)
            }
        }
        return !calls.isEmpty()
    }

    // Callbacks are resolved at the call site: a cached callee body can receive a different lambda at each use, and merely
    // storing a closure does not execute it.
    func CollectCallbackDependencies(calls: ArrayList<ConstructorDependency>, edge: ConstructorDependency): Unit {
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
}

private class ConstructorFrame {
    var next: Int64 = 0
    ConstructorFrame(let body: FuncBody, let calls: ArrayList<ConstructorDependency>) {}
    prop current: ConstructorDependency {
        get() { calls[next - 1] }
    }
}

private class FieldCalls {
    FieldCalls(let calls: ArrayList<ConstructorDependency>, let mayLeave: Bool) {}
}

// The direct pass only follows constructor calls, in any branch. The indirect pass also follows helpers, callbacks and
// property accessors, but only on unconditional paths.
private class RecursiveCtorSearch {
    private let dependencies = HashMap<Node, ArrayList<ConstructorDependency>>()
    private let fields = HashMap<Node, FieldCalls>()
    private let exits = ExitAnalysis()
    private let finished = HashSet<Node>()
    var hasIndirectCall = false

    RecursiveCtorSearch(private let directOnly!: Bool) {}

    func IsFinished(body: FuncBody): Bool { finished.contains(body) }

    private func AddCall(node: Node, calls: ArrayList<ConstructorDependency>, fromField!: Bool, owner!: Option<Decl>,
        param!: Option<FuncParam>): Unit {
        let call = node as CallExpr
        if (let Some(baseFunc) <- call.flatMap({ value => value.baseFunc })) {
            let base = UnwrapParenExpr(baseFunc)
            if (let Some(callee) <- GetCalledBody(base) && !HasUncertainStaticTarget(base, owner)) {
                let edge = ConstructorDependency(base, callee, fromField: fromField, call: call, defaultParam: param)
                calls.add(edge)
                if (!directOnly) { exits.CollectCallbackDependencies(calls, edge) }
            }
        } else if (let Some(accessor) <- GetPropertyDependency(node, owner)) {
            calls.add(ConstructorDependency(node, accessor, fromField: fromField, defaultParam: param))
        }
    }

    // Returns whether the code after root may be skipped. The direct pass does not need to know.
    private func CollectCalls(root: Node, calls: ArrayList<ConstructorDependency>, fromField!: Bool,
        owner!: Option<Decl>, param!: Option<FuncParam> = None): Bool {
        let visit = { node: Node => AddCall(node, calls, fromField: fromField, owner: owner, param: param) }
        if (!directOnly) { return exits.VisitAlways(root, owner, visit) }
        return StopsWalk(Walker(root, visitPre: { node: Node =>
            if (IsDeferredCode(node)) { return VisitAction.SKIP_CHILDREN }
            visit(node)
            VisitAction.WALK_CHILDREN
        }))
    }

    // Initializers run in declaration order, before the constructor body.
    private func GetFieldCalls(typeDecl: Decl): FieldCalls {
        if (let Some(known) <- fields.get(typeDecl)) { return known }
        let calls = ArrayList<ConstructorDependency>()
        var mayLeave = false
        for (value in GetFieldInitializers(typeDecl) where !mayLeave) {
            mayLeave = CollectCalls(value, calls, fromField: true, owner: typeDecl)
        }
        let result = FieldCalls(calls, mayLeave)
        fields[typeDecl] = result
        return result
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
                let _ = CollectCalls(value, calls, fromField: edge.fromField,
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
        var mayLeave = false
        if (isConstructor && let Some(typeDecl) <- owner) {
            let initializers = GetFieldCalls(typeDecl)
            calls.add(all: initializers.calls)
            mayLeave = initializers.mayLeave
        }
        if (!mayLeave && let Some(block) <- body.body) {
            let _ = CollectCalls(block, calls, fromField: false, owner: owner)
        }
        if (isConstructor) {
            // Keep the parameter on each dependency so that an explicit argument can bypass its default.
            for (list in body.paramLists) {
                for (param in list.params) {
                    if (let Some(value) <- param.assignment) {
                        let _ = CollectCalls(value, calls, fromField: false, owner: owner,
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
