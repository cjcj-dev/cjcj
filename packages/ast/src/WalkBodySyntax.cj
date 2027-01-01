package cjcj::ast

private func WalkBodyChild<T>(walker: Walker, child: Option<T>): Unit where T <: Node {
    if (let Some(node) <- child) { let _ = walker.WalkNode(node) }
}

// Walker already visits direct clones such as while/try blocks and IfAvailable
// arguments. Add syntax Clone.cj copies that the normal semantic walk can skip.
private func WalkExtraBodyChildren(walker: Walker, node: Node): VisitAction {
    if (let Some(decl) <- (node as Decl)) {
        match (node.astKind) {
            case ASTKind.FUNC_DECL | ASTKind.MACRO_DECL | ASTKind.PRIMARY_CTOR_DECL | ASTKind.PROP_DECL |
                ASTKind.VAR_DECL | ASTKind.CLASS_DECL | ASTKind.STRUCT_DECL | ASTKind.INTERFACE_DECL => ()
            case _ =>
                if (let Some(modifiers) <- decl.GetModifiersOrNone()) {
                    for (modifier in modifiers) { let _ = walker.WalkNode(modifier) }
                }
        }
        match (node.astKind) {
            case ASTKind.CLASS_DECL | ASTKind.STRUCT_DECL | ASTKind.INTERFACE_DECL | ASTKind.ENUM_DECL |
                ASTKind.EXTEND_DECL | ASTKind.TYPE_ALIAS_DECL | ASTKind.BUILTIN_DECL => ()
            case _ => WalkBodyChild(walker, decl.generic)
        }
    }
    match (node) {
        case option: OptionType =>
            WalkBodyChild(walker, option.desugarType)
            WalkBodyChild(walker, option.componentType)
            return VisitAction.SKIP_CHILDREN
        case call: CallExpr =>
            if (call.desugarExpr.isSome() || call.desugarArgs.isSome()) {
                for (arg in call.args) {
                    if (walker.WalkNode(arg).isStopNow()) { return VisitAction.STOP_NOW }
                }
            }
            if (call.desugarArgs.isSome()) {
                for (arg in call.defaultArgs) {
                    if (walker.WalkNode(arg).isStopNow()) { return VisitAction.STOP_NOW }
                }
            }
        case cond: IfExpr =>
            if (!cond.hasElse) { WalkBodyChild(walker, cond.elseBody) }
        case lit: LitConstExpr =>
            if (lit.desugarExpr.isSome()) { WalkBodyChild(walker, lit.siExpr) }
        case ret: ReturnExpr =>
            if (ret.desugarExpr.isSome()) { WalkBodyChild(walker, ret.expr) }
        case chain: OptionalChainExpr =>
            if (chain.desugarExpr.isSome()) { WalkBodyChild(walker, chain.expr) }
        case sync: SynchronizedExpr =>
            if (sync.desugarExpr.isSome()) { WalkBodyChild(walker, sync.body) }
        case attempt: TryExpr =>
            if (attempt.desugarExpr.isSome()) {
                for (handler in attempt.handlers) {
                    WalkBodyChild(walker, handler.commandPattern)
                    WalkBodyChild(walker, handler.block)
                    WalkBodyChild(walker, handler.desugaredLambda)
                }
            }
        case matchExpr: MatchExpr =>
            if (matchExpr.matchMode) {
                for (other in matchExpr.matchCaseOthers) { let _ = walker.WalkNode(other) }
            } else {
                WalkBodyChild(walker, matchExpr.selector)
                for (branch in matchExpr.matchCases) { let _ = walker.WalkNode(branch) }
            }
        case pattern: VarPattern => WalkBodyChild(walker, pattern.desugarExpr)
        case pattern: TypePattern =>
            WalkBodyChild(walker, pattern.desugarExpr)
            WalkBodyChild(walker, pattern.desugarVarPattern)
        case params: FuncParamList => WalkBodyChild(walker, params.thisParam)
        case param: FuncParam =>
            if (param.astKind == ASTKind.FUNC_PARAM) { WalkBodyChild(walker, param.initializer) }
        case property: PropDecl => WalkBodyChild(walker, property.initializer)
        case enumDecl: EnumDecl => WalkBodyChild(walker, enumDecl.bodyScope)
        case extendDecl: ExtendDecl => WalkBodyChild(walker, extendDecl.bodyScope)
        case owner: ClassLikeDecl =>
            for (decl in owner.subDecls) { let _ = walker.WalkNode(decl) }
        case annotation: Annotation => WalkBodyChild(walker, annotation.condExpr)
        case macroExpr: MacroExpandExpr =>
            for (annotation in macroExpr.annotations) { let _ = walker.WalkNode(annotation) }
            for (modifier in macroExpr.modifiers) { let _ = walker.WalkNode(modifier) }
        case _ => ()
    }
    return VisitAction.WALK_CHILDREN
}

public func WalkBodySyntax(root: Node, visit: (Node) -> VisitAction, localVisits!: Bool = true): Unit {
    let active: Array<Option<Walker>> = [None]
    let walker = Walker(root, localVisits: localVisits, visitPre: { node: Node =>
        let action = visit(node)
        if (action.isWalkChildren()) { WalkExtraBodyChildren(active[0].getOrThrow(), node) } else { action }
    })
    active[0] = Some(walker)
    let _ = walker.Walk()
    active[0] = None
}
