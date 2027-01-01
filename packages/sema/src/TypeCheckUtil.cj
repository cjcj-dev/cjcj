package cjcj::sema

import std.collection.*
import cjcj::ast.*
import cjcj::ast.AnnotationKind as AstAnnotationKind

public func IsAllFuncDecl(results: ArrayList<Decl>): Bool {
    for (result in results) {
        if (result.astKind != ASTKind.FUNC_DECL && result.astKind != ASTKind.MACRO_DECL) {
            return false
        }
    }
    return true
}

public func NeedSynOnUsed(target: Decl): Bool {
    if (target.IsTypeDecl() || target.astKind == ASTKind.FUNC_PARAM) { return false }
    let ty = target.GetTy() ?? return true
    return !Ty.IsTyCorrect(ty) || ty.HasQuestTy()
}

public class RealMemberDecl {
    public var isGetter: Bool
    public var decl: Decl

    public init(isGetter: Bool, decl: Decl) {
        this.isGetter = isGetter
        this.decl = decl
    }
}

// C++ src/Sema/Utils.cpp:349-365 TypeCheckUtil::GetCurFuncBody.
public func GetCurFuncBody(ctx: ASTContext, scopeName: String): Option<FuncBody> {
    let symbol = ScopeManager.GetCurSymbolByKind(SymbolKind.FUNC_LIKE, ctx, scopeName) ?? return None
    return match (symbol.node) {
        case Some(fd: FuncDecl) => fd.funcBody
        case Some(lambda: LambdaExpr) => lambda.funcBody
        case Some(macroDecl: MacroDecl) => macroDecl.desugarDecl.getOrThrow().funcBody
        case Some(ctor: PrimaryCtorDecl) => ctor.funcBody
        case _ => None
    }
}

// C++ src/Sema/TypeCheckUtil.h:222-226 TypeCheckUtil::GetCurInheritableDecl.
public func GetCurInheritableDecl(ctx: ASTContext, scopeName: String): Option<InheritableDecl> {
    let symbol = ScopeManager.GetCurSymbolByKind(SymbolKind.STRUCT, ctx, scopeName) ?? return None
    return (symbol.node ?? return None) as InheritableDecl
}

public func GetSyntaxTypeArguments(expr: Expr): Option<ArrayList<Type>> {
    if (let Some(reference) <- (expr as NameReferenceExpr)) {
        return reference.GetTypeArgumentsOrNone()
    }
    return None
}

public func GetSyntaxTypeArguments(node: Type): Option<ArrayList<Type>> {
    match (node) {
        case reference: RefType => reference.GetTypeArgumentsOrNone()
        case qualified: QualifiedType => qualified.GetTypeArgumentsOrNone()
        case _ => None
    }
}

public func HasSyntaxTypeArguments(expr: Expr): Bool {
    if (let Some(reference) <- (expr as NameReferenceExpr)) {
        return reference.HasNonEmptyTypeArguments()
    }
    return false
}

public func HasSyntaxTypeArguments(node: Type): Bool {
    return GetSyntaxTypeArguments(node).map({ args => !args.isEmpty() }) ?? false
}

public func NeedFurtherInstantiation(expr: Expr): Bool {
    if (let Some(args) <- GetSyntaxTypeArguments(expr)) {
        return NeedFurtherInstantiation(args)
    }
    return true
}

public func UpdateInstTysWithTypeArgs(expr: NameReferenceExpr): Bool {
    if (expr.HasNonEmptyInstantiationTypes()) {
        return true
    }
    let typeArgs = expr.GetTypeArgumentsOrNone() ?? return true
    if (HasIntersectionTy(typeArgs)) {
        return true
    }
    for (typeArg in typeArgs) {
        if (let Some(typeArgTy) <- typeArg.GetTy()) {
            expr.instTys.add(typeArgTy)
        } else {
            expr.ClearInstantiationTypes()
            return false
        }
    }
    return true
}

public func IsNestedInMutFunc(body: FuncBody, outer: FuncDecl): Bool {
    if (!outer.TestAttr(Attribute.MUT)) {
        return false
    }
    if (let Some(funcDecl) <- body.funcDecl) {
        if (SameDecl(funcDecl, outer)) {
            return false
        }
        // A default argument helper reads the receiver of its owning method directly.
        if (let Some(ownerFunc) <- funcDecl.ownerFunc) {
            return !SameDecl(ownerFunc, outer)
        }
    }
    return true
}

public func UnwrapParenExpr(expr: Expr): Expr {
    var current = expr
    while (let Some(paren) <- (current as ParenExpr)) {
        current = paren.expr ?? return current
    }
    return current
}

// Only member and subscript receivers can use parenthesized super.
public func SetReceiverIsNotAlone(baseExpr: Expr): Unit {
    SetIsNotAlone(if (IsThisOrSuper(baseExpr)) { UnwrapParenExpr(baseExpr) } else { baseExpr })
}

public func SetIsNotAlone(baseExpr: Expr): Unit {
    var inner = baseExpr
    var wrappedInParen = false
    while (let Some(paren) <- (inner as ParenExpr)) {
        if (let Some(expr) <- paren.expr) {
            inner = expr
            wrappedInParen = true
        } else {
            return
        }
    }
    // A parenthesized `super` is not a direct member access base, so keep it reported as a standalone `super`.
    if (wrappedInParen && let Some(ref) <- (inner as RefExpr) && ref.isSuper) {
        return
    }
    if (let Some(nameRef) <- (inner as NameReferenceExpr)) {
        nameRef.isAlone = false
    }
}

public func HasIntersectionTy(types: ArrayList<Type>): Bool {
    for (typeNode in types) {
        if (let Some(ty) <- typeNode.GetTy()) {
            if (ty.HasIntersectionTy()) {
                return true
            }
        }
    }
    return false
}

public func NeedFurtherInstantiation(types: ArrayList<Type>): Bool {
    return types.isEmpty() || HasIntersectionTy(types)
}

public func ReplaceTarget(node: Node, target: Option<Decl>, insertTarget!: Bool = true): Unit {
    if (let None <- target) {
        if (!Ty.IsTyCorrect(node.GetTy())) {
            node.SetTy(TypeManager.GetInvalidTy())
        }
    }
    let aliasDecl: Option<TypeAliasDecl> = if (let Some(value) <- target) {
        value as TypeAliasDecl
    } else {
        None
    }
    node.SetTarget(target)
    if (let Some(refExpr) <- (node as RefExpr)) {
        if (let Some(_) <- aliasDecl) {
            refExpr.aliasTarget = aliasDecl
        } else if (let None <- target) {
            refExpr.aliasTarget = None
        }
    } else if (let Some(memberAccess) <- (node as MemberAccess)) {
        if (let Some(_) <- aliasDecl) {
            memberAccess.aliasTarget = aliasDecl
        } else if (let None <- target) {
            memberAccess.aliasTarget = None
        }
    }
    if (let Some(symbol) <- node.symbol) {
        symbol.UnbindTarget()
        if (insertTarget && node.begin.fileID != 0) {
            symbol.target = target
        }
    }
}

public func ModifyTargetOfRef(refExpr: RefExpr, target: Decl, targets: ArrayList<Option<Decl>>): Unit {
    ReplaceTarget(refExpr, Some(target))
    let copiedTargets = ArrayList<Option<Decl>>()
    for (candidate in targets) {
        copiedTargets.add(candidate)
    }
    if (refExpr.ref.HasTargets()) { refExpr.ref.targets.clear() }
    for (candidate in copiedTargets) {
        refExpr.ref.targets.add(candidate)
    }
}

public func AddFuncTargetsForMemberAccess<T>(memberAccess: MemberAccess, targets: ArrayList<Option<T>>): Unit where T <: Decl {
    let copiedTargets = ArrayList<Option<T>>()
    for (decl in targets) {
        copiedTargets.add(decl)
    }
    memberAccess.ClearTargets()
    for (declOpt in copiedTargets) {
        if (let Some(decl) <- declOpt) {
            if (memberAccess.isPattern || decl.astKind == ASTKind.FUNC_DECL) {
                memberAccess.targets.add(Some((decl as FuncDecl).getOrThrow()))
            }
        }
    }
}

public func AddFuncTargetsForMemberAccess(memberAccess: MemberAccess, targets: ArrayList<Decl>): Unit {
    memberAccess.ClearTargets()
    for (decl in targets) {
        if (memberAccess.isPattern || decl.astKind == ASTKind.FUNC_DECL) {
            memberAccess.targets.add(Some((decl as FuncDecl).getOrThrow()))
        }
    }
}

public func IsFuncReturnThisType(fd: FuncDecl): Bool {
    if (let Some(body) <- fd.funcBody) {
        if (let Some(retType) <- body.retType) {
            if (let Some(refType) <- (retType as RefType)) {
                return refType.ref.identifier.Val() == "This"
            }
        }
    }
    return false
}

public func CheckThisTypeCompatibility(parentFunc: FuncDecl, childFunc: FuncDecl): Bool {
    return !IsFuncReturnThisType(parentFunc) || IsFuncReturnThisType(childFunc)
}

public func HasMainDecl(pkg: Package): Bool {
    let walker = Walker(pkg, visitPre: { node: Node =>
        if (let Some(decl) <- (node as Decl)) {
            if (decl.astKind == ASTKind.MAIN_DECL) {
                return VisitAction.STOP_NOW
            }
            return VisitAction.SKIP_CHILDREN
        }
        VisitAction.WALK_CHILDREN
    })
    return walker.Walk().isStopNow()
}

public func MarkParamWithInitialValue(root: Node): Unit {
    let walker = Walker(root, visitPre: { node: Node =>
        if (let Some(param) <- (node as FuncParam)) {
            if (let Some(_) <- param.assignment) {
                param.EnableAttr(Attribute.HAS_INITIAL)
            }
        }
        VisitAction.WALK_CHILDREN
    })
    let _ = walker.Walk()
}

public func CanSkipDiag(node: Node): Bool {
    return !Ty.IsTyCorrect(node.GetTy())
}

public func IsNode1ScopeVisibleForNode2(node1: Node, node2: Node): Bool {
    let scopeName1 = GetScopeNameWithoutTail(node1.scopeName)
    let scopeName2 = GetScopeNameWithoutTail(node2.scopeName)
    return scopeName2.startsWith(scopeName1)
}

public func UnwrapParenType(node: Type): Type {
    var inner = node
    while (let Some(paren) <- (inner as ParenType)) { inner = paren.innerType ?? break }
    return inner
}

public func GetRealTarget(decl: Option<Decl>): Option<Decl> {
    if (let Some(value) <- decl) {
        // Hot path (every resolved RefType/RefExpr/MemberAccess): a non-alias decl resolves to itself, so skip the
        // visited-set allocation and the interpolated String key built by TypeCheckUtilDeclKey.
        if (!IsTypeAliasDeclForRealTarget(value)) {
            return decl
        }
        let visited = HashSet<String>()
        return Some(GetRealTargetVisit(value, visited))
    }
    return None
}

// C++ src/Sema/TypeCheckUtil.h:86-90 TypeCheckUtil::GetInstanationTys.
public func GetInstantiationTypesOrNone(expr: Expr): Option<ArrayList<Ty>> {
    if (let Some(refExpr) <- (expr as NameReferenceExpr)) {
        return refExpr.GetInstantiationTypesOrNone()
    }
    return None
}

public func GetInstanationTys(expr: Expr): ArrayList<Ty> {
    if (let Some(refExpr) <- (expr as NameReferenceExpr)) {
        return refExpr.instTys
    }
    return ArrayList<Ty>(0)
}

public func GetRealTarget(decl: Decl): Decl {
    if (!IsTypeAliasDeclForRealTarget(decl)) {
        return decl
    }
    let visited = HashSet<String>()
    return GetRealTargetVisit(decl, visited)
}

// Mirrors the `decl as TypeAliasDecl` test in GetRealTargetVisit: only alias decls can redirect, so any other decl is
// returned unchanged by the visit (first visit, empty set) and the fast path is result-identical.
func IsTypeAliasDeclForRealTarget(decl: Decl): Bool {
    return (decl as TypeAliasDecl).isSome()
}

private func GetRealTargetVisit(decl: Decl, visited: HashSet<String>): Decl {
    let key = TypeCheckUtilDeclKey(decl)
    if (visited.contains(key)) {
        return decl
    }
    visited.add(key)
    if (let Some(aliasDecl) <- (decl as TypeAliasDecl)) {
        if (!aliasDecl.TestAttr(Attribute.IN_REFERENCE_CYCLE)) {
            if (let Some(typeNode) <- aliasDecl.typeNode) {
                if (let Some(realTarget) <- UnwrapParenType(typeNode).GetTarget()) {
                    return GetRealTargetVisit(realTarget, visited)
                }
            }
        }
    }
    return decl
}

public func GetRealMemberDecl(decl: Decl): RealMemberDecl {
    if (let Some(funcDecl) <- (decl as FuncDecl)) {
        if (let Some(propDecl) <- funcDecl.propDecl) {
            return RealMemberDecl(funcDecl.isGetter, propDecl)
        }
    }
    return RealMemberDecl(false, decl)
}

public func GetUsedMemberDecl(decl: Decl, isGetter: Bool): Decl {
    if (let Some(propDecl) <- (decl as PropDecl)) {
        let funcs = if (isGetter) { propDecl.getters } else { propDecl.setters }
        if (!funcs.isEmpty()) {
            return funcs[0]
        }
    }
    return decl
}

public func DeclKindToString(decl: Decl): String {
    return match (decl.astKind) {
        case ASTKind.CLASS_DECL => "class"
        case ASTKind.ENUM_DECL => "enum"
        case ASTKind.EXTEND_DECL => "extend"
        case ASTKind.FUNC_DECL => "function"
        case ASTKind.FUNC_PARAM => "parameter"
        case ASTKind.INTERFACE_DECL => "interface"
        case ASTKind.MACRO_DECL => "macro"
        case ASTKind.MAIN_DECL => "main"
        case ASTKind.PACKAGE_DECL => "package"
        case ASTKind.PRIMARY_CTOR_DECL => "primary constructor"
        case ASTKind.PROP_DECL => "property"
        case ASTKind.STRUCT_DECL => "struct"
        case ASTKind.TYPE_ALIAS_DECL => "type alias"
        case ASTKind.VAR_DECL => "variable"
        case ASTKind.VAR_WITH_PATTERN_DECL => "variable"
        case _ => decl.identifier.Val()
    }
}

public func GetTypesStr(decls: ArrayList<Decl>): String {
    let seen = HashSet<String>()
    var res = ""
    for (decl in decls) {
        let text = ASTKindName(decl.astKind)
        if (!seen.contains(text)) {
            seen.add(text)
            res += text + " "
        }
    }
    return res
}

private func FindValidPropAccessor(classDecl: ClassDecl, isGetter: Bool, propertyDecl: PropDecl): Option<FuncDecl> {
    var current: Option<ClassDecl> = Some(classDecl)
    while (let Some(curClass) <- current) {
        for (member in curClass.GetMemberDecls()) {
            if (!(member is PropDecl)) { continue }
            let pd = (member as PropDecl).getOrThrow()
            if (pd.identifier != propertyDecl.identifier || PropertyMode(pd) != PropertyMode(propertyDecl)) {
                continue
            }
            let found = GetUsedMemberDecl(member, isGetter)
            if (let Some(funcDecl) <- (found as FuncDecl)) {
                return Some(funcDecl)
            }
        }
        current = curClass.GetSuperClassDecl()
    }
    return None
}

public func GetUsableGetterForProperty(propDecl: PropDecl): Option<FuncDecl> {
    if (!propDecl.getters.isEmpty()) {
        return Some(propDecl.getters[0])
    }
    if (let Some(outer) <- propDecl.outerDecl) {
        if (let Some(classDecl) <- (outer as ClassDecl)) {
            return FindValidPropAccessor(classDecl, true, propDecl)
        }
    }
    return None
}

// Property, subscript and dynamic setters pass the assigned value last.
// Only ordinary assignment evaluates it first. Rewritten compound updates
// can also have an '=' source, with SIDE_EFFECT marking the shared lvalue.
public func IsOrdinaryAssignmentCall(call: CallExpr): Bool {
    if (let Some(source) <- call.sourceExpr && let Some(assign) <- (source as AssignExpr)) {
        return !assign.isCompound && !call.TestAttr(Attribute.SIDE_EFFECT)
    }
    return false
}

public func GetUsableSetterForProperty(propDecl: PropDecl): Option<FuncDecl> {
    if (!propDecl.setters.isEmpty()) {
        return Some(propDecl.setters[0])
    }
    if (let Some(outer) <- propDecl.outerDecl) {
        if (let Some(classDecl) <- (outer as ClassDecl)) {
            return FindValidPropAccessor(classDecl, false, propDecl)
        }
    }
    return None
}

public func GetUsableGetterSetterForProperty(propDecl: PropDecl): (Option<FuncDecl>, Option<FuncDecl>) {
    return (GetUsableGetterForProperty(propDecl), GetUsableSetterForProperty(propDecl))
}

public func CountOptionNestedLevel(ty: Ty): Int64 {
    var level: Int64 = 0
    var current: Option<Ty> = Some(ty)
    while (let Some(currentTy) <- current) {
        if (!currentTy.IsCoreOptionType() || currentTy.typeArgs.size != 1) {
            break
        }
        level++
        current = Some(currentTy.typeArgs[0])
    }
    return level
}

public func UnboxOptionType(ty: Ty): Ty {
    var current = ty
    while (Ty.IsTyCorrect(current) && current.IsCoreOptionType() && current.typeArgs.size == 1) {
        current = current.typeArgs[0]
    }
    return current
}

public func GetFullInheritedTy(`extend`: ExtendDecl): String {
    var fullType = PosSearchApi.PosToStr(`extend`.begin)
    for (interfaceType in `extend`.inheritedTypes) {
        fullType += interfaceType.GetTy().getOrThrow().String()
    }
    return fullType
}

public func GetFuncTargets(node: Node): ArrayList<Option<FuncDecl>> {
    let out = ArrayList<Option<FuncDecl>>()
    if (let Some(refExpr) <- (node as RefExpr)) {
        if (let Some(targets) <- refExpr.ref.GetTargetsOrNone()) {
            for (target in targets) {
                if (let Some(decl) <- target) {
                    if (let Some(funcDecl) <- (decl as FuncDecl)) {
                        out.add(Some(funcDecl))
                    }
                }
            }
        }
    } else if (let Some(memberAccess) <- (node as MemberAccess)) {
        if (let Some(targets) <- memberAccess.GetTargetsOrNone()) {
            for (target in targets) {
                out.add(target)
            }
        }
    }
    return out
}

public func FindModifier(decl: Decl, kind: TokenKind): Option<Modifier> {
    var found: Option<Modifier> = None
    if (let Some(modifiers) <- decl.GetModifiersOrNone()) {
        for (modifier in modifiers) {
            if (modifier.modifier == kind) {
                found = Some(modifier)
            }
        }
    }
    return found
}

public func FindFirstAnnotation(decl: Decl, kind: AstAnnotationKind): Option<Annotation> {
    if (let Some(annotations) <- decl.GetAnnotationsOrNone()) {
        for (annotation in annotations) {
            if (annotation.kind == kind) {
                return Some(annotation)
            }
        }
    }
    return None
}

public func IsEnumCtorWithoutTypeArgs(expr: Expr, target: Option<Decl>): Bool {
    if (let Some(decl) <- target) {
        if (!decl.TestAttr(Attribute.ENUM_CONSTRUCTOR) || (let None <- decl.GetGeneric())) {
            return false
        }
        if (let Some(refExpr) <- (expr as RefExpr)) {
            return !refExpr.HasNonEmptyTypeArguments()
        }
        if (let Some(memberAccess) <- (expr as MemberAccess)) {
            if (let Some(baseExpr) <- memberAccess.baseExpr) {
                if (baseExpr.IsReferenceExpr()) {
                    return NeedFurtherInstantiation(baseExpr) && !memberAccess.HasNonEmptyTypeArguments()
                }
            }
        }
    }
    return false
}

public func IsQuestableNode(node: Node): Bool {
    return node.astKind == ASTKind.FUNC_ARG || node.astKind == ASTKind.PAREN_EXPR ||
        node.astKind == ASTKind.LAMBDA_EXPR || node.astKind == ASTKind.CALL_EXPR ||
        node.astKind == ASTKind.TRAIL_CLOSURE_EXPR
}

public func AcceptPlaceholderTarget(node: Node): Bool {
    return node.astKind == ASTKind.PATTERN || node.astKind == ASTKind.VAR_PATTERN ||
        node.astKind == ASTKind.CONST_PATTERN || node.astKind == ASTKind.TUPLE_PATTERN ||
        node.astKind == ASTKind.ENUM_PATTERN || node.astKind == ASTKind.VAR_OR_ENUM_PATTERN ||
        node.astKind == ASTKind.TYPE_PATTERN || node.astKind == ASTKind.EXCEPT_TYPE_PATTERN ||
        node.astKind == ASTKind.WILDCARD_PATTERN || node.astKind == ASTKind.CALL_EXPR ||
        node.astKind == ASTKind.PAREN_EXPR || node.astKind == ASTKind.MEMBER_ACCESS ||
        node.astKind == ASTKind.REF_EXPR || node.astKind == ASTKind.OPTIONAL_EXPR ||
        node.astKind == ASTKind.OPTIONAL_CHAIN_EXPR || node.astKind == ASTKind.MATCH_EXPR ||
        node.astKind == ASTKind.BLOCK || node.astKind == ASTKind.IF_EXPR ||
        node.astKind == ASTKind.TRY_EXPR || node.astKind == ASTKind.LAMBDA_EXPR ||
        node.astKind == ASTKind.TRAIL_CLOSURE_EXPR || node.astKind == ASTKind.SPAWN_EXPR ||
        node.astKind == ASTKind.MATCH_CASE || node.astKind == ASTKind.MATCH_CASE_OTHER ||
        node.astKind == ASTKind.FUNC_ARG || node.astKind == ASTKind.FUNC_BODY ||
        node.astKind == ASTKind.FUNC_PARAM
}

private func TypeCheckUtilDeclKey(decl: Decl): String {
    return "${ASTKindIndex(decl.astKind)}:${decl.fullPackageName}:${decl.identifier.Val()}:" +
        "${decl.begin.ToString()}:${decl.end.ToString()}"
}

// TypeCheckUtil.h: WorkForMembers dispatches property accessors.
public func WorkForMembers(decl: Decl, worker: (Decl) -> Unit): Unit {
    if (let Some(propertyDecl) <- (decl as PropDecl)) {
        for (getter in propertyDecl.getters) { worker(getter) }
        for (setter in propertyDecl.setters) { worker(setter) }
    } else {
        worker(decl)
    }
}

public func WorkForMembersOfDecl(decl: Decl, worker: (Decl) -> Unit): Unit {
    for (member in decl.GetMemberDecls()) {
        WorkForMembers(member, worker)
    }
}

public func IsCoreExternType(ty: Ty): Bool {
    if (ty.IsStruct() && ty.TypeArgCount() == 1 && let Some(decl) <- Ty.GetDeclOfTy(ty)) {
        return decl.identifier == "Extern" && decl.fullPackageName == "std.core"
    }
    return false
}

public func IsExternValue(expr: Expr): Bool {
    if (let Some(ty) <- expr.GetTy() && IsCoreExternType(ty)) {
        let target = GetRealTarget(expr.GetTarget())
        return !(target?.IsTypeDecl() ?? false)
    }
    return false
}

// Type names (including Extern<R>.getPayload) and the bound payload intrinsics
// retain ordinary static resolution.
public func DynamicExternReceiver(expr: Expr): Option<Expr> {
    if (expr.desugarExpr.isSome()) { return None }
    let base: Option<Expr> = match (expr) {
        case ma: MemberAccess where ma.target.isNone() && ma.field.Val() != "&&" && ma.field.Val() != "||" =>
            ma.baseExpr
        case se: SubscriptExpr where se.indexExprs.size == 1 => se.baseExpr
        case ce: CallExpr => ce.baseFunc
        case ae: AssignExpr => return DynamicExternReceiver(ae.leftValue ?? return None)
        case _ => None
    }
    if (let Some(receiver) <- base && IsExternValue(receiver)) { return receiver }
    return None
}

// Named arguments and omitted defaults use parameter order after resolution.
public func ExternArgumentAt(call: CallExpr, index: Int64): Option<FuncArg> {
    if (let Some(args) <- call.desugarArgs) {
        if (index < args.size) { return args[index] }
    } else if (index < call.args.size) {
        return call.args[index]
    }
    return None
}

public func ImplicitToExternOperand(expr: Expr): Option<Expr> {
    var value = expr.desugarExpr ?? return None
    if (let Some(block) <- (value as Block) && block.body.size == 1) {
        value = (block.body[0] as Expr) ?? return None
    }
    if (let Some(call) <- (value as CallExpr) && call.TestAttr(Attribute.IMPLICIT_ADD) &&
        let Some(fd) <- call.resolvedFunction && fd.identifier == "toExtern" && call.args.size == 1) {
        return call.args[0].expr
    }
    return None
}
