package cjcj::sema

import std.collection.*
import cjcj::ast.*
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::utils.CJC_ASSERT
import cjcj::utils.GET_TYPE_FOR_TYPE_PARAMETER_FUNC_NAME
import cjcj::utils.IS_SUBTYPE_TYPES_FUNC_NAME

public func IsAllFuncDecl(results: ArrayList<Decl>): Bool {
    for (result in results) {
        if (result.astKind != ASTKind.FUNC_DECL && result.astKind != ASTKind.MACRO_DECL) {
            return false
        }
    }
    return true
}

public func NeedSynOnUsed(target: Decl): Bool {
    return !target.IsTypeDecl() && target.astKind != ASTKind.FUNC_PARAM &&
        (!Ty.IsTyCorrect(target.GetTy()) || target.GetTy().getOrThrow().HasQuestTy())
}

public class RealMemberDecl {
    public var isGetter: Bool
    public var decl: Decl

    public init(isGetter: Bool, decl: Decl) {
        this.isGetter = isGetter
        this.decl = decl
    }
}

public class ParamTyAtIndex {
    public var ty: Ty
    public var index: Int64

    public init(ty: Ty, index: Int64) {
        this.ty = ty
        this.index = index
    }
}

// C++ src/Sema/Utils.cpp:349-365 TypeCheckUtil::GetCurFuncBody.
public func GetCurFuncBody(ctx: ASTContext, scopeName: String): Option<FuncBody> {
    if (let Some(symbol) <- ScopeManager.GetCurSymbolByKind(SymbolKind.FUNC_LIKE, ctx, scopeName)) {
        if (let Some(node) <- symbol.node) {
            if (let Some(funcDecl) <- (node as FuncDecl)) {
                return funcDecl.funcBody
            } else if (let Some(lambdaExpr) <- (node as LambdaExpr)) {
                return lambdaExpr.funcBody
            } else if (let Some(macroDecl) <- (node as MacroDecl)) {
                return macroDecl.desugarDecl.getOrThrow().funcBody
            } else if (let Some(primaryCtorDecl) <- (node as PrimaryCtorDecl)) {
                return primaryCtorDecl.funcBody
            }
        }
    }
    return None
}

// C++ src/Sema/TypeCheckUtil.h:222-226 TypeCheckUtil::GetCurInheritableDecl.
public func GetCurInheritableDecl(ctx: ASTContext, scopeName: String): Option<InheritableDecl> {
    if (let Some(symbol) <- ScopeManager.GetCurSymbolByKind(SymbolKind.STRUCT, ctx, scopeName)) {
        if (let Some(node) <- symbol.node) {
            return node as InheritableDecl
        }
    }
    return None
}

private class TypeCheckUtilBoolBox {
    public var value: Bool

    public init(value: Bool) {
        this.value = value
    }
}

public func GetIdealTypesByKind(kind: TypeKind): ArrayList<TypeKind> {
    let out = ArrayList<TypeKind>()
    if (kind == TypeKind.TYPE_IDEAL_INT) {
        out.add(TypeKind.TYPE_INT8)
        out.add(TypeKind.TYPE_INT16)
        out.add(TypeKind.TYPE_INT32)
        out.add(TypeKind.TYPE_INT_NATIVE)
        out.add(TypeKind.TYPE_INT64)
        out.add(TypeKind.TYPE_UINT8)
        out.add(TypeKind.TYPE_UINT16)
        out.add(TypeKind.TYPE_UINT32)
        out.add(TypeKind.TYPE_UINT64)
        out.add(TypeKind.TYPE_UINT_NATIVE)
    } else if (kind == TypeKind.TYPE_IDEAL_FLOAT) {
        out.add(TypeKind.TYPE_FLOAT16)
        out.add(TypeKind.TYPE_FLOAT32)
        out.add(TypeKind.TYPE_FLOAT64)
    }
    return out
}

private func GENERAL_ARITHMIC_INT_TYPE_MAP(): ArrayList<(TypeKind, TypeKind)> {
    let out = ArrayList<(TypeKind, TypeKind)>()
    out.add((TypeKind.TYPE_INT8, TypeKind.TYPE_INT8))
    out.add((TypeKind.TYPE_INT16, TypeKind.TYPE_INT16))
    out.add((TypeKind.TYPE_INT32, TypeKind.TYPE_INT32))
    out.add((TypeKind.TYPE_INT64, TypeKind.TYPE_INT64))
    out.add((TypeKind.TYPE_INT_NATIVE, TypeKind.TYPE_INT_NATIVE))
    out.add((TypeKind.TYPE_IDEAL_INT, TypeKind.TYPE_IDEAL_INT))
    out.add((TypeKind.TYPE_UINT8, TypeKind.TYPE_UINT8))
    out.add((TypeKind.TYPE_UINT16, TypeKind.TYPE_UINT16))
    out.add((TypeKind.TYPE_UINT32, TypeKind.TYPE_UINT32))
    out.add((TypeKind.TYPE_UINT64, TypeKind.TYPE_UINT64))
    out.add((TypeKind.TYPE_UINT_NATIVE, TypeKind.TYPE_UINT_NATIVE))
    return out
}

private func GENERAL_ARITHMIC_TYPE_MAP(): ArrayList<(TypeKind, TypeKind)> {
    let out = GENERAL_ARITHMIC_INT_TYPE_MAP()
    out.add((TypeKind.TYPE_FLOAT16, TypeKind.TYPE_FLOAT16))
    out.add((TypeKind.TYPE_FLOAT32, TypeKind.TYPE_FLOAT32))
    out.add((TypeKind.TYPE_FLOAT64, TypeKind.TYPE_FLOAT64))
    out.add((TypeKind.TYPE_IDEAL_FLOAT, TypeKind.TYPE_IDEAL_FLOAT))
    return out
}

private func GENERAL_RELATION_NUMERIC_TYPE_MAP(): ArrayList<(TypeKind, TypeKind)> {
    let out = ArrayList<(TypeKind, TypeKind)>()
    out.add((TypeKind.TYPE_INT8, TypeKind.TYPE_BOOLEAN))
    out.add((TypeKind.TYPE_INT16, TypeKind.TYPE_BOOLEAN))
    out.add((TypeKind.TYPE_INT32, TypeKind.TYPE_BOOLEAN))
    out.add((TypeKind.TYPE_INT64, TypeKind.TYPE_BOOLEAN))
    out.add((TypeKind.TYPE_INT_NATIVE, TypeKind.TYPE_BOOLEAN))
    out.add((TypeKind.TYPE_IDEAL_INT, TypeKind.TYPE_BOOLEAN))
    out.add((TypeKind.TYPE_UINT8, TypeKind.TYPE_BOOLEAN))
    out.add((TypeKind.TYPE_UINT16, TypeKind.TYPE_BOOLEAN))
    out.add((TypeKind.TYPE_UINT32, TypeKind.TYPE_BOOLEAN))
    out.add((TypeKind.TYPE_UINT64, TypeKind.TYPE_BOOLEAN))
    out.add((TypeKind.TYPE_UINT_NATIVE, TypeKind.TYPE_BOOLEAN))
    out.add((TypeKind.TYPE_FLOAT16, TypeKind.TYPE_BOOLEAN))
    out.add((TypeKind.TYPE_FLOAT32, TypeKind.TYPE_BOOLEAN))
    out.add((TypeKind.TYPE_FLOAT64, TypeKind.TYPE_BOOLEAN))
    out.add((TypeKind.TYPE_IDEAL_FLOAT, TypeKind.TYPE_BOOLEAN))
    out.add((TypeKind.TYPE_RUNE, TypeKind.TYPE_BOOLEAN))
    return out
}

private func EMPTY_KIND_MAP(): ArrayList<(TypeKind, TypeKind)> {
    return ArrayList<(TypeKind, TypeKind)>()
}

private func UNARY_EXPR_TYPE_MAP(op: TokenKind): ArrayList<(TypeKind, TypeKind)> {
    if (op == TokenKind.SUB) {
        return GENERAL_ARITHMIC_TYPE_MAP()
    } else if (op == TokenKind.NOT) {
        let out = GENERAL_ARITHMIC_INT_TYPE_MAP()
        out.add((TypeKind.TYPE_BOOLEAN, TypeKind.TYPE_BOOLEAN))
        return out
    } else if (op == TokenKind.BITNOT) {
        return GENERAL_ARITHMIC_INT_TYPE_MAP()
    } else if (op == TokenKind.INCR || op == TokenKind.DECR) {
        return GENERAL_ARITHMIC_INT_TYPE_MAP()
    }
    return EMPTY_KIND_MAP()
}

private func BINARY_EXPR_TYPE_MAP(op: TokenKind): ArrayList<(TypeKind, TypeKind)> {
    if (op == TokenKind.ADD || op == TokenKind.SUB || op == TokenKind.MUL || op == TokenKind.DIV) {
        return GENERAL_ARITHMIC_TYPE_MAP()
    } else if (op == TokenKind.MOD || op == TokenKind.LSHIFT || op == TokenKind.RSHIFT ||
        op == TokenKind.BITAND || op == TokenKind.BITXOR || op == TokenKind.BITOR) {
        return GENERAL_ARITHMIC_INT_TYPE_MAP()
    } else if (op == TokenKind.EXP) {
        let out = ArrayList<(TypeKind, TypeKind)>()
        out.add((TypeKind.TYPE_INT64, TypeKind.TYPE_INT64))
        out.add((TypeKind.TYPE_IDEAL_INT, TypeKind.TYPE_IDEAL_INT))
        out.add((TypeKind.TYPE_FLOAT64, TypeKind.TYPE_FLOAT64))
        out.add((TypeKind.TYPE_IDEAL_FLOAT, TypeKind.TYPE_IDEAL_FLOAT))
        return out
    } else if (op == TokenKind.EQUAL || op == TokenKind.NOTEQ) {
        let out = GENERAL_RELATION_NUMERIC_TYPE_MAP()
        out.add((TypeKind.TYPE_UNIT, TypeKind.TYPE_BOOLEAN))
        out.add((TypeKind.TYPE_BOOLEAN, TypeKind.TYPE_BOOLEAN))
        return out
    } else if (op == TokenKind.LT || op == TokenKind.LE || op == TokenKind.GT || op == TokenKind.GE) {
        return GENERAL_RELATION_NUMERIC_TYPE_MAP()
    } else if (op == TokenKind.AND || op == TokenKind.OR) {
        let out = ArrayList<(TypeKind, TypeKind)>()
        out.add((TypeKind.TYPE_BOOLEAN, TypeKind.TYPE_BOOLEAN))
        return out
    }
    return EMPTY_KIND_MAP()
}

private func SEMA_EXP_TYPES(leftKind: TypeKind, rightKind: TypeKind): Bool {
    if (leftKind == TypeKind.TYPE_INT64) {
        return rightKind == TypeKind.TYPE_UINT64
    }
    if (leftKind == TypeKind.TYPE_FLOAT64) {
        return rightKind == TypeKind.TYPE_FLOAT64 || rightKind == TypeKind.TYPE_INT64
    }
    return false
}

public func TypeMapToTys(m: ArrayList<(TypeKind, TypeKind)>, fromKey: Bool): TySet {
    let result = TySet()
    for (entry in m) {
        let operandKind = entry[0]
        let retKind = entry[1]
        let _ = result.Add(TypeManager.GetPrimitiveTy(if (fromKey) { operandKind } else { retKind }))
    }
    return result
}

public func GetBinaryOpTypeCandidates(op: TokenKind): ArrayList<(TypeKind, TypeKind)> {
    return BINARY_EXPR_TYPE_MAP(op)
}

public func GetUnaryOpTypeCandidates(op: TokenKind): ArrayList<(TypeKind, TypeKind)> {
    return UNARY_EXPR_TYPE_MAP(op)
}

private func TypeKindInMap(m: ArrayList<(TypeKind, TypeKind)>, kind: TypeKind): Bool {
    for (entry in m) {
        if (entry[0] == kind) {
            return true
        }
    }
    return false
}

public func IsUnaryOperator(op: TokenKind): Bool {
    return !UNARY_EXPR_TYPE_MAP(op).isEmpty()
}

public func IsBinaryOperator(op: TokenKind): Bool {
    return !BINARY_EXPR_TYPE_MAP(op).isEmpty()
}

public func IsBuiltinUnaryExpr(op: TokenKind, ty: Ty): Bool {
    let typeCandidate = UNARY_EXPR_TYPE_MAP(op)
    if (typeCandidate.isEmpty()) {
        return false
    }
    if (Ty.IsTyCorrect(ty) && TypeKindInMap(typeCandidate, ty.kind)) {
        return true
    }
    return false
}

public func IsBuiltinBinaryExpr(op: TokenKind, leftTy: Ty, rightTy: Ty): Bool {
    let tys = ArrayList<Ty>()
    tys.add(leftTy)
    tys.add(rightTy)
    if (!Ty.AreTysCorrect(tys)) {
        return false
    }
    if (op == TokenKind.LSQUARE) {
        return leftTy.kind == TypeKind.TYPE_ARRAY && rightTy.kind == TypeKind.TYPE_INT64
    } else if (op == TokenKind.EXP) {
        return SEMA_EXP_TYPES(leftTy.kind, rightTy.kind)
    }
    let typeCandidate = BINARY_EXPR_TYPE_MAP(op)
    if (typeCandidate.isEmpty()) {
        return false
    }
    if (op == TokenKind.LSHIFT || op == TokenKind.RSHIFT) {
        return TypeKindInMap(typeCandidate, leftTy.kind) && TypeKindInMap(typeCandidate, rightTy.kind)
    } else if (leftTy == rightTy) {
        if (leftTy.kind == TypeKind.TYPE_UNIT && (op == TokenKind.EQUAL || op == TokenKind.NOTEQ)) {
            return true
        }
        if (TypeKindInMap(typeCandidate, leftTy.kind)) {
            return true
        }
    }
    return false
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

// Parentheses around `this` or `super` do not turn a member receiver into a standalone value.
public func SetReceiverIsNotAlone(baseExpr: Expr): Unit {
    if (let Some(receiver) <- GetThisOrSuper(baseExpr)) {
        receiver.isAlone = false
    } else {
        SetIsNotAlone(baseExpr)
    }
}

public func SetIsNotAlone(baseExpr: Expr): Unit {
    if (let Some(nameRef) <- (baseExpr as NameReferenceExpr)) {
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
    let found = TypeCheckUtilBoolBox(false)
    let walker = Walker(pkg, visitPre: { node: Node =>
        if (let Some(decl) <- (node as Decl)) {
            if (decl.astKind == ASTKind.MAIN_DECL) {
                found.value = true
                return VisitAction.STOP_NOW
            }
            return VisitAction.SKIP_CHILDREN
        }
        VisitAction.WALK_CHILDREN
    })
    let _ = walker.Walk()
    return found.value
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

public func IsOverloadableOperator(op: TokenKind): Bool {
    return op == TokenKind.ADD || op == TokenKind.BITAND || op == TokenKind.BITOR ||
        op == TokenKind.BITXOR || op == TokenKind.DIV || op == TokenKind.EQUAL ||
        op == TokenKind.EXP || op == TokenKind.GE || op == TokenKind.GT ||
        op == TokenKind.LE || op == TokenKind.LSHIFT || op == TokenKind.LSQUARE ||
        op == TokenKind.LT || op == TokenKind.MOD || op == TokenKind.MUL ||
        op == TokenKind.NOT || op == TokenKind.NOTEQ || op == TokenKind.RSHIFT ||
        op == TokenKind.SUB
}

public func CanSkipDiag(node: Node): Bool {
    return !Ty.IsTyCorrect(node.GetTy())
}

public func IsNode1ScopeVisibleForNode2(node1: Node, node2: Node): Bool {
    let scopeName1 = GetScopeNameWithoutTail(node1.scopeName)
    let scopeName2 = GetScopeNameWithoutTail(node2.scopeName)
    return scopeName2.startsWith(scopeName1)
}

public func IsFieldOperator(field: String): Bool {
    return field == "@" || field == "." || field == "[]" || field == "()" || field == "++" ||
        field == "--" || field == "?" || field == "!" || field == "-" || field == "**" ||
        field == "*" || field == "/" || field == "%" || field == "+" || field == "<<" ||
        field == ">>" || field == "<" || field == "<=" || field == ">" || field == ">=" ||
        field == "is" || field == "as" || field == "==" || field == "!=" || field == "&" ||
        field == "^" || field == "|" || field == ".." || field == "..=" || field == "&&" ||
        field == "||" || field == "??" || field == "~>" || field == "=" || field == "**=" ||
        field == "*=" || field == "/=" || field == "%/" || field == "+=" || field == "-=" ||
        field == "<<=" || field == ">>=" || field == "&=" || field == "^=" || field == "|="
}

public func InitializeFuncParamTy(param: FuncParam): Unit {
    if ((let Some(typeNode) <- param.typeNode) && (let Some(paramTy) <- typeNode.GetTy())) {
        param.SetTy(paramTy)
    }
}

private func GetFrozenParamTy(param: FuncParam): Ty {
    let ty = param.GetTy()
    if (Ty.IsInitialTy(ty)) { throw DeferBodyToSerialException() }
    return ty.getOrThrow()
}

public func GetFuncBodyParamTys(fb: FuncBody, typeManager!: Option<TypeManager> = None): ArrayList<Ty> {
    let out = ArrayList<Ty>()
    if (fb.paramLists.isEmpty()) {
        return out
    }
    let readOnly = typeManager.map({ tm => tm.IsBodyWorker() }) ?? false
    for (param in fb.paramLists[0].params) {
        if (!readOnly) { InitializeFuncParamTy(param) }
        out.add(if (readOnly) { GetFrozenParamTy(param) } else { param.GetTy() ?? TypeManager.GetInvalidTy() })
    }
    return out
}

public func GetParamTys(fd: FuncDecl, typeManager!: Option<TypeManager> = None): ArrayList<Ty> {
    if (fd.TestAttr(Attribute.IMPORTED)) {
        if (let Some(fdTy) <- fd.GetTy()) {
            if (let Some(funcTy) <- (fdTy as FuncTy)) {
                let importedParamTys = ArrayList<Ty>()
                for (paramTy in funcTy.paramTys) {
                    importedParamTys.add(paramTy)
                }
                return importedParamTys
            }
        }
    }
    if (let Some(body) <- fd.funcBody) {
        return GetFuncBodyParamTys(body, typeManager: typeManager)
    }
    return ArrayList<Ty>()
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

public func GetMemberDecl<T>(decl: Decl, identifier: String, paramTys: ArrayList<Ty>,
    typeManager: TypeManager): Option<T> where T <: Decl {
    for (member in decl.GetMemberDecls()) {
        if (member.identifier.Val() != identifier) {
            continue
        }
        var isSuitableDecl = true
        if (let Some(funcMember) <- (member as FuncDecl)) {
            let originalParamTys = (funcMember.GetTy().getOrThrow() as FuncTy).getOrThrow().paramTys
            if (originalParamTys.size != paramTys.size) {
                continue
            }
            var idx: Int64 = 0
            while (idx < paramTys.size) {
                if (originalParamTys[idx].IsObject() && paramTys[idx].IsClass()) {
                    idx++
                    continue
                }
                if (!typeManager.IsSubtype(paramTys[idx], originalParamTys[idx])) {
                    isSuitableDecl = false
                }
                idx++
            }
        }
        if (isSuitableDecl) {
            return member as T
        }
    }
    return None
}

public func FindInitDecl(decl: InheritableDecl, typeManager: TypeManager, valueArgs: ArrayList<Expr>,
    instTys!: ArrayList<Ty> = ArrayList<Ty>()): Option<(FuncDecl, Ty)> {
    let valueParamTys = ArrayList<Ty>()
    for (arg in valueArgs) {
        valueParamTys.add(arg.GetTy().getOrThrow())
    }
    return FindInitDecl(decl, typeManager, valueParamTys, instTys: instTys)
}

public func FindInitDecl(decl: InheritableDecl, typeManager: TypeManager, valueParamTys: ArrayList<Ty>,
    instTys!: ArrayList<Ty> = ArrayList<Ty>()): Option<(FuncDecl, Ty)> {
    let initFuncDecl = GetMemberDecl<FuncDecl>(decl, "init", valueParamTys, typeManager)
    if (let None <- initFuncDecl) {
        return None
    }
    let initDecl = initFuncDecl.getOrThrow()
    return Some((initDecl, typeManager.GetInstantiatedTy(initDecl.GetTy().getOrThrow(),
        GenerateTypeMapping(decl, instTys))))
}

// C++: Sema/TypeCheckUtil.cpp:1075-1096.
public func CreateInitCall(initDeclInfo: (FuncDecl, Ty), valueArgs: ArrayList<Expr>, curFile: File,
    instTys!: ArrayList<Ty> = ArrayList<Ty>()): CallExpr {
    let valueFuncArgs = ArrayList<FuncArg>()
    for (arg in valueArgs) {
        valueFuncArgs.add(CreateFuncArg(arg))
    }
    let call = CallExpr()
    let initDecl = initDeclInfo[0]
    let ty = initDeclInfo[1]
    let refExpr = CreateRefExpr(initDecl)
    refExpr.SetTy(ty)
    refExpr.curFile = curFile
    for (instTy in instTys) {
        refExpr.instTys.add(instTy)
    }
    call.baseFunc = refExpr
    call.curFile = curFile
    call.resolvedFunction = initDecl
    CJC_ASSERT(ty.IsFunc())
    call.SetTy((ty as FuncTy).getOrThrow().retTy)
    for (valueFuncArg in valueFuncArgs) {
        call.args.add(valueFuncArg)
    }
    return call
}

// C++: Sema/TypeCheckUtil.cpp:1098-1106.
public func CreateThrowException(exceptionDecl: ClassDecl, args: ArrayList<Expr>, curFile: File,
    typeManager: TypeManager): ThrowExpr {
    let throwExpr = ThrowExpr()
    throwExpr.expr = CreateInitCall(FindInitDecl(exceptionDecl, typeManager, args).getOrThrow(), args, curFile)
    throwExpr.SetTy(TypeManager.GetNothingTy())
    throwExpr.curFile = curFile
    return throwExpr
}

public func CreateGenericParamDecl(decl: Decl, name: String, typeManager: TypeManager): GenericParamDecl {
    let typeParam = GenericParamDecl()
    typeParam.identifier = SrcIdentifier(name)
    typeParam.SetTy(typeManager.GetGenericsTy(typeParam))
    typeParam.outerDecl = decl
    typeParam.fullPackageName = decl.fullPackageName
    return typeParam
}

public func CreateGenericParamDecl(decl: Decl, typeManager: TypeManager): GenericParamDecl {
    return CreateGenericParamDecl(decl, "T", typeManager)
}

public func GenerateGetTypeForTypeParamIntrinsic(pkg: Package, typeManager: TypeManager): FuncDecl {
    let file = pkg.files[0]
    let retTy = TypeManager.GetCStringTy()
    let funcTy = typeManager.GetFunctionTy(Array<Ty>(), retTy)
    let decl = FuncDecl()
    let funcBody = FuncBody()
    funcBody.paramLists.add(CreateFuncParamList(ArrayList<FuncParam>()))
    let retType = RefType()
    retType.SetTy(retTy)
    retType.EnableAttr(Attribute.COMPILER_ADD)
    funcBody.retType = retType
    let generic = Generic()
    generic.typeParameters.add(CreateGenericParamDecl(decl, typeManager))
    funcBody.generic = generic
    funcBody.SetTy(funcTy)

    decl.curFile = file
    decl.begin = file.begin
    decl.end = file.begin
    decl.identifier = SrcIdentifier(GET_TYPE_FOR_TYPE_PARAMETER_FUNC_NAME)
    decl.fullPackageName = pkg.fullPackageName
    decl.SetTy(funcTy)
    decl.funcBody = funcBody
    decl.EnableAttr(Attribute.INTRINSIC)
    decl.EnableAttr(Attribute.GENERIC)
    // The synthesized intrinsic is package-local: exporting it lets importers see a second
    // generated declaration with the same name (upstream TypeCheckUtil.cpp, cangjie_compiler !2363).
    decl.EnableAttr(Attribute.PRIVATE)
    decl.linkage = Linkage.INTERNAL
    decl.doNotExport = true

    file.decls.add(decl, at: 0)
    return decl
}

public func GenerateIsSubtypeTypesIntrinsic(pkg: Package, typeManager: TypeManager): FuncDecl {
    let file = pkg.files[0]
    let retTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN)
    let funcTy = typeManager.GetFunctionTy(Array<Ty>(), retTy)
    let decl = FuncDecl()
    let funcBody = FuncBody()
    funcBody.paramLists.add(CreateFuncParamList(ArrayList<FuncParam>()))
    let retType = RefType()
    retType.SetTy(retTy)
    funcBody.retType = retType
    let generic = Generic()
    generic.typeParameters.add(CreateGenericParamDecl(decl, "T1", typeManager))
    generic.typeParameters.add(CreateGenericParamDecl(decl, "T2", typeManager))
    funcBody.generic = generic
    funcBody.SetTy(funcTy)

    AddCurFile(decl, file: file)
    decl.begin = file.begin
    decl.end = file.begin
    decl.identifier = SrcIdentifier(IS_SUBTYPE_TYPES_FUNC_NAME)
    decl.fullPackageName = pkg.fullPackageName
    decl.SetTy(funcTy)
    decl.funcBody = funcBody
    decl.EnableAttr(Attribute.INTRINSIC)
    decl.EnableAttr(Attribute.GENERIC)
    decl.EnableAttr(Attribute.COMPILER_ADD)

    file.decls.add(decl, at: 0)
    return decl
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
    var keepGoing = true
    while (keepGoing) {
        keepGoing = false
        if (Ty.IsTyCorrect(current) && current.IsCoreOptionType() && current.typeArgs.size == 1) {
            current = current.typeArgs[0]
            keepGoing = true
        }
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

public func GetParamTyAccordingToArgName(fd: FuncDecl, argName: String,
    typeManager!: Option<TypeManager> = None): Option<ParamTyAtIndex> {
    if (argName.isEmpty()) {
        return None
    }
    if (let Some(body) <- fd.funcBody) {
        if (!body.paramLists.isEmpty()) {
            var idx: Int64 = 0
            while (idx < body.paramLists[0].params.size) {
                let param = body.paramLists[0].params[idx]
                if (param.identifier.Val() == argName) {
                    if (!fd.TestAttr(Attribute.IMPORTED) && (typeManager.map({ tm => tm.IsBodyWorker() }) ?? false)) {
                        return Some(ParamTyAtIndex(GetFrozenParamTy(param), idx))
                    }
                    if (let Some(typeNode) <- param.typeNode) {
                        if (let Some(typeTy) <- typeNode.GetTy()) {
                            return Some(ParamTyAtIndex(typeTy, idx))
                        }
                    }
                    if (let Some(paramTy) <- param.GetTy()) {
                        return Some(ParamTyAtIndex(paramTy, idx))
                    }
                    return Some(ParamTyAtIndex(TypeManager.GetInvalidTy(), idx))
                }
                idx++
            }
        }
    }
    return None
}

public func GetArgName(fd: FuncDecl, arg: FuncArg): String {
    if (arg.TestAttr(Attribute.IMPLICIT_ADD)) {
        if (let Some(body) <- fd.funcBody) {
            if (!body.paramLists.isEmpty() && !body.paramLists[0].params.isEmpty()) {
                let lastParam = body.paramLists[0].params[body.paramLists[0].params.size - 1]
                if (lastParam.isNamedParam) {
                    return lastParam.identifier.Val()
                }
            }
        }
        return ""
    }
    return if (arg.name.Empty()) { "" } else { arg.name.Val() }
}

public func GetCurrentGeneric(fd: FuncDecl, ce: CallExpr): Option<Generic> {
    if (let Some(body) <- fd.funcBody) {
        if (let Some(generic) <- body.generic) {
            return Some(generic)
        }
    }
    if (let Some(outer) <- fd.outerDecl) {
        if (IsTypeObjectCreation(fd, ce)) {
            return outer.GetGeneric()
        }
    }
    return None
}

// C++ src/Sema/TypeCheckUtil.cpp:693-724 GetTyVars.
public func GetTyVars(fd: FuncDecl, ce: CallExpr, ignoreContext: Bool): ArrayList<GenericsTy> {
    let result = ArrayList<GenericsTy>()
    if (let Some(generic) <- GetCurrentGeneric(fd, ce)) {
        for (typeParameter in generic.typeParameters) {
            if (let Some(genericTy) <- (typeParameter.GetTy().getOrThrow() as GenericsTy)) {
                result.add(genericTy)
            }
        }
    }
    var isMemberOfGenericType = false
    if (let Some(memberAccess) <- ((ce.baseFunc ?? return result) as MemberAccess)) {
        if (let Some(baseExpr) <- memberAccess.baseExpr) {
            let baseTarget = baseExpr.GetTarget()
            isMemberOfGenericType = fd.TestAttr(Attribute.STATIC) && fd.outerDecl.isSome() &&
                fd.outerDecl.getOrThrow().GetGeneric().isSome() && fd.outerDecl.getOrThrow().IsNominalDecl()
            isMemberOfGenericType = isMemberOfGenericType ||
                (baseTarget.isSome() && baseTarget.getOrThrow().GetGeneric().isSome() &&
                baseTarget.getOrThrow().TestAttr(Attribute.ENUM_CONSTRUCTOR))
        }
    }
    if (ignoreContext || !isMemberOfGenericType) {
        return result
    }
    for (typeParameter in fd.outerDecl.getOrThrow().GetGeneric().getOrThrow().typeParameters) {
        if (let Some(genericTy) <- (typeParameter.GetTy().getOrThrow() as GenericsTy)) {
            result.add(genericTy)
        }
    }
    return result
}

public func GetParamTysInArgsOrder(typeManager: TypeManager, ce: CallExpr, fd: FuncDecl): ArrayList<Ty> {
    let body = fd.funcBody ?? return ArrayList<Ty>(0)
    if (body.paramLists.isEmpty()) {
        return ArrayList<Ty>(0)
    }
    let params = body.paramLists[0].params
    var namedCoverage: Option<Array<Bool>> = None
    let tyInArgOrder = ArrayList<Ty>(ce.args.size)
    for (argIdx in 0..ce.args.size) {
        let argName = GetArgName(fd, ce.args[argIdx])
        if (argName.isEmpty()) {
            if (namedCoverage.isSome()) {
                return ArrayList<Ty>(0)
            }
            if (argIdx < params.size) {
                tyInArgOrder.add(params[argIdx].GetTy() ?? TypeManager.GetInvalidTy())
            } else if (fd.TestAttr(Attribute.C)) {
                tyInArgOrder.add(typeManager.GetCTypeTy())
            } else {
                return ArrayList<Ty>(0)
            }
        } else {
            let paramInfo = GetParamTyAccordingToArgName(fd, argName, typeManager: Some(typeManager)) ??
                return ArrayList<Ty>(0)
            let covered = if (let Some(existing) <- namedCoverage) {
                existing
            } else {
                let created = Array<Bool>(params.size, { i => i < argIdx || params[i].TestAttr(Attribute.HAS_INITIAL) })
                namedCoverage = Some(created)
                created
            }
            tyInArgOrder.add(paramInfo.ty)
            if (paramInfo.index < covered.size) {
                covered[paramInfo.index] = true
            }
        }
    }
    if (let Some(covered) <- namedCoverage) {
        for (hasTy in covered) {
            if (!hasTy) { return ArrayList<Ty>(0) }
        }
    } else {
        var index = ce.args.size
        while (index < params.size) {
            if (!params[index].TestAttr(Attribute.HAS_INITIAL)) { return ArrayList<Ty>(0) }
            index++
        }
    }
    return tyInArgOrder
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

private func IsTypeObjectCreation(fd: FuncDecl, ce: CallExpr): Bool {
    let isTypeNameCall = ce.callKind == CallKind.CALL_OBJECT_CREATION || ce.callKind == CallKind.CALL_STRUCT_CREATION
    return (isTypeNameCall && fd.TestAttr(Attribute.CONSTRUCTOR)) || fd.TestAttr(Attribute.ENUM_CONSTRUCTOR)
}

private func TypeCheckUtilDeclKey(decl: Decl): String {
    return "${ASTKindIndex(decl.astKind)}:${decl.fullPackageName}:${decl.identifier.Val()}:" +
        "${decl.begin.ToString()}:${decl.end.ToString()}"
}

// C2a: substitution-pack + generic-parameter helpers, 1:1 from C++.

// C++ src/Sema/TypeCheckUtil.cpp:723 HasTyVarsToSolve.
public func HasTyVarsToSolve(maps: SubstPack): Bool {
    var mapIdx: Int64 = 0
    while (mapIdx < maps.u2i.entries.size) {
        let ty = maps.u2i.entries.ValueAt(mapIdx)
        let solved = if (let Some(tv) <- (ty as GenericsTy)) {
            maps.inst.Get(tv).isSome()
        } else {
            false
        }
        if (!solved) {
            return true
        }
        mapIdx++
    }
    return false
}

// C++ src/Sema/TypeCheckUtil.cpp:733 HasUnsolvedTyVars.
public func HasUnsolvedTyVars(subst: TypeSubst, tyVars: ArrayList<GenericsTy>): Bool {
    for (tyVar in tyVars) {
        if (let None <- subst.Get(tyVar)) {
            return true
        }
        var mapIdx: Int64 = 0
        while (mapIdx < subst.entries.size) {
            if (subst.entries.ValueAt(mapIdx).Contains(tyVar)) {
                return true
            }
            mapIdx++
        }
    }
    return false
}

// C++ src/Sema/TypeCheckUtil.cpp:743 GetTyVarsToSolve.
public func GetTyVarsToSolve(maps: SubstPack): ArrayList<GenericsTy> {
    let ret = ArrayList<GenericsTy>()
    var mapIdx: Int64 = 0
    while (mapIdx < maps.u2i.entries.size) {
        let ty = maps.u2i.entries.ValueAt(mapIdx)
        if (let Some(tv) <- (ty as GenericsTy)) {
            if (let None <- maps.inst.Get(tv)) {
                ret.add(tv)
            }
        }
        mapIdx++
    }
    return ret
}

// C++ src/Sema/TypeCheckUtil.cpp:924 LessThanAll.
public func LessThanAll(ty: Ty, tys: TySet, lessThan: (Ty, Ty) -> Bool): Bool {
    for (element in tys.values) {
        if (!lessThan(ty, element)) {
            return false
        }
    }
    return true
}

// C++ src/Sema/TypeCheckUtil.cpp:930 FindSmallestTy.
public func FindSmallestTy(tys: TySet, lessThan: (Ty, Ty) -> Bool): Ty {
    if (tys.values.isEmpty()) {
        return TypeManager.GetNothingTy()
    }
    var bubble: Option<Ty> = None
    for (ty in tys.values) {
        if (let Some(bubbleTy) <- bubble) {
            if (lessThan(bubbleTy, ty)) {
                continue
            } else if (lessThan(ty, bubbleTy)) {
                bubble = Some(ty)
            } else {
                bubble = None
            }
        } else {
            bubble = Some(ty)
        }
    }
    if (let Some(bubbleTy2) <- bubble) {
        if (LessThanAll(bubbleTy2, tys, lessThan)) {
            return bubbleTy2
        }
    }
    return TypeManager.GetInvalidTy()
}

// C++ src/Sema/TypeCheckUtil.cpp:958-976 MemberMatchesSig.
private func MemberMatchesSig(member: Decl, sig: MemSig): Bool {
    if (member.identifier.Val() != sig.id) {
        return false
    }
    if (sig.isVarOrProp) {
        return member.astKind == ASTKind.VAR_DECL || member.astKind == ASTKind.PROP_DECL
    }
    let funcDecl = (member as FuncDecl) ?? return false
    let funcBody = funcDecl.funcBody ?? return false
    if (funcBody.paramLists.isEmpty()) {
        return false
    }
    let genArity = if (let Some(generic) <- funcDecl.GetGeneric()) {
        UInt64(generic.typeParameters.size)
    } else {
        0u64
    }
    return UInt64(funcBody.paramLists[0].params.size) == sig.arity &&
        (sig.genArity == 0u64 || genArity == sig.genArity)
}

// C++ src/Sema/TypeCheckUtil.cpp:978-990 GetDeclGenericParamVec.
private func GetDeclGenericParamVec(decl: Decl): ArrayList<GenericsTy> {
    let result = ArrayList<GenericsTy>()
    if (let Some(generic) <- decl.GetGeneric()) {
        for (typeParameter in generic.typeParameters) {
            if (let Some(typeParameterTy) <- typeParameter.GetTy()) {
                if (let Some(genericTy) <- (typeParameterTy as GenericsTy)) {
                    result.add(genericTy)
                }
            }
        }
    }
    return result
}

// C++ src/Sema/TypeCheckUtil.cpp:994-1006 CollectMemberParamCoverage.
private func CollectMemberParamCoverage(member: Decl, ownerGps: TySet, covered: TySet): Unit {
    let funcDecl = match (member as FuncDecl) {
        case Some(value) => value
        case None => return
    }
    let funcBody = match (funcDecl.funcBody) {
        case Some(value) => value
        case None => return
    }
    if (funcBody.paramLists.isEmpty()) {
        return
    }
    let ownerGpsVec = StaticToTyVars(ownerGps)
    for (param in funcBody.paramLists[0].params) {
        if (let Some(paramTy) <- param.GetTy()) {
            if (paramTy.HasGeneric()) {
                for (genericTy in paramTy.GetGenericTyArgs(ownerGpsVec)) {
                    covered.Add(genericTy)
                }
            }
        }
    }
}

// C++ src/Sema/TypeCheckUtil.cpp:1008-1025 CollectMemberResultCoverage.
private func CollectMemberResultCoverage(member: Decl, ownerGps: TySet, covered: TySet): Unit {
    var resultTy: Option<Ty> = None
    if (let Some(funcDecl) <- (member as FuncDecl)) {
        if (let Some(funcBody) <- funcDecl.funcBody) {
            if (let Some(retType) <- funcBody.retType) {
                resultTy = retType.GetTy()
            }
        }
    }
    if (!Ty.IsTyCorrect(resultTy) && (let Some(memberTy) <- member.GetTy()) && memberTy.IsFunc()) {
        resultTy = Some((memberTy as FuncTy).getOrThrow().retTy)
    }
    if (let None <- resultTy) {
        resultTy = member.GetTy()
    }
    if (let Some(value) <- resultTy) {
        if (value.HasGeneric()) {
            let ownerGpsVec = StaticToTyVars(ownerGps)
            for (genericTy in value.GetGenericTyArgs(ownerGpsVec)) {
                covered.Add(genericTy)
            }
        }
    }
}

// C++ src/Sema/TypeCheckUtil.cpp:1030-1048 DirectMemberCoverage.
private func DirectMemberCoverage(owner: Decl, memSigs: ArrayList<MemSig>,
    resultConstrainedMemSigs: HashSet<MemSig>, ownerGps: TySet, anyMatch: TypeCheckUtilBoolBox): TySet {
    let covered = TySet()
    for (member in owner.GetMemberDecls()) {
        for (sig in memSigs) {
            if (!MemberMatchesSig(member, sig)) {
                continue
            }
            anyMatch.value = true
            CollectMemberParamCoverage(member, ownerGps, covered)
            if (resultConstrainedMemSigs.contains(sig)) {
                CollectMemberResultCoverage(member, ownerGps, covered)
            }
        }
    }
    return covered
}

// C++ src/Sema/TypeCheckUtil.cpp:1050-1054 CoverageInput.
private class CoverageInput {
    let memSigs: ArrayList<MemSig>
    let resultConstrainedMemSigs: HashSet<MemSig>
    let tyMgr: TypeManager

    init(memSigs: ArrayList<MemSig>, resultConstrainedMemSigs: HashSet<MemSig>, tyMgr: TypeManager) {
        this.memSigs = memSigs
        this.resultConstrainedMemSigs = resultConstrainedMemSigs
        this.tyMgr = tyMgr
    }
}

// C++ src/Sema/TypeCheckUtil.cpp:1059-1064 CoverageContext.
private class CoverageContext {
    let input: CoverageInput
    let tyMgr: TypeManager
    let anyMatch: TypeCheckUtilBoolBox
    let covered: TySet

    init(input: CoverageInput, tyMgr: TypeManager, anyMatch: TypeCheckUtilBoolBox, covered: TySet) {
        this.input = input
        this.tyMgr = tyMgr
        this.anyMatch = anyMatch
        this.covered = covered
    }
}

// C++ src/Sema/TypeCheckUtil.cpp:1071-1100 CollectExtendCoverage.
private func CollectExtendCoverage(inheritableDecl: InheritableDecl, gpsVec: ArrayList<GenericsTy>,
    context: CoverageContext): Unit {
    for (extendDecl in context.tyMgr.GetDeclExtends(inheritableDecl)) {
        let extGpsVec = GetDeclGenericParamVec(extendDecl)
        let extGps = TySet()
        for (genericTy in extGpsVec) {
            extGps.Add(genericTy)
        }
        let extMatch = TypeCheckUtilBoolBox(false)
        let extCovered = DirectMemberCoverage(extendDecl, context.input.memSigs,
            context.input.resultConstrainedMemSigs, extGps, extMatch)
        if (!extMatch.value) {
            continue
        }
        context.anyMatch.value = true
        let extendedType = extendDecl.extendedType ?? continue
        let extTy = extendedType.GetTy() ?? continue
        var idx: Int64 = 0
        while (idx < gpsVec.size && idx < extTy.typeArgs.size) {
            let arg = extTy.typeArgs[idx]
            if (arg.HasGeneric()) {
                let need = arg.GetGenericTyArgs(extGpsVec)
                var allCovered = !need.isEmpty()
                for (genericTy2 in need) {
                    if (!extCovered.Contains(genericTy2)) {
                        allCovered = false
                        break
                    }
                }
                if (allCovered) {
                    context.covered.Add(gpsVec[idx])
                }
            }
            idx++
        }
    }
}

// C++ src/Sema/TypeCheckUtil.cpp:1106-1133 CollectSuperCoverage.
private func CollectSuperCoverage(inheritableDecl: InheritableDecl, gps: TySet, visited: HashSet<Decl>,
    context: CoverageContext): Unit {
    let gpsVec = StaticToTyVars(gps)
    for (inheritedType in inheritableDecl.inheritedTypes) {
        let superTy = inheritedType.GetTy() ?? continue
        let superDeclRaw = Ty.GetDeclOfTy(Some(superTy)) ?? continue
        let superDecl = (superDeclRaw as InheritableDecl) ?? continue
        if (visited.contains(superDecl)) {
            continue
        }
        visited.add(superDecl)
        let superMatch = TypeCheckUtilBoolBox(false)
        let superCovered = CoveredGenericsOf(superDecl, context.input, superMatch, visited)
        if (!superMatch.value) {
            continue
        }
        context.anyMatch.value = true
        let superGpsVec = GetDeclGenericParamVec(superDecl)
        var idx: Int64 = 0
        while (idx < superGpsVec.size && idx < superTy.typeArgs.size) {
            let arg = superTy.typeArgs[idx]
            if (superCovered.Contains(superGpsVec[idx]) && arg.HasGeneric()) {
                for (genericTy in arg.GetGenericTyArgs(gpsVec)) {
                    context.covered.Add(genericTy)
                }
            }
            idx++
        }
    }
}

// C++ src/Sema/TypeCheckUtil.cpp:1138-1153 CoveredGenericsOf.
private func CoveredGenericsOf(decl: Decl, input: CoverageInput, anyMatch: TypeCheckUtilBoolBox,
    visited: HashSet<Decl>): TySet {
    let gpsVec = GetDeclGenericParamVec(decl)
    let gps = TySet()
    for (genericTy in gpsVec) {
        gps.Add(genericTy)
    }
    let covered = DirectMemberCoverage(decl, input.memSigs, input.resultConstrainedMemSigs, gps, anyMatch)
    let inheritableDecl = (decl as InheritableDecl) ?? return covered
    let context = CoverageContext(input, input.tyMgr, anyMatch, covered)
    CollectExtendCoverage(inheritableDecl, gpsVec, context)
    CollectSuperCoverage(inheritableDecl, gps, visited, context)
    return covered
}

// C++ src/Sema/TypeCheckUtil.cpp:1160-1174 CanDetermineCandidate.
private func CanDetermineCandidate(candidate: Decl, memSigs: ArrayList<MemSig>,
    resultConstrainedMemSigs: HashSet<MemSig>, tyMgr: TypeManager): Bool {
    if (memSigs.isEmpty()) {
        return true
    }
    let gpsVec = GetDeclGenericParamVec(candidate)
    if (gpsVec.isEmpty()) {
        return true
    }
    let anyMatch = TypeCheckUtilBoolBox(false)
    let visited = HashSet<Decl>()
    visited.add(candidate)
    let input = CoverageInput(memSigs, resultConstrainedMemSigs, tyMgr)
    let covered = CoveredGenericsOf(candidate, input, anyMatch, visited)
    if (!anyMatch.value) {
        return true
    }
    for (genericTy in gpsVec) {
        if (!covered.Contains(genericTy)) {
            return false
        }
    }
    return true
}

// C++ src/Sema/TypeCheckUtil.cpp:1177-1219 TryEnforceCandidate.
public func TryEnforceCandidate(tv: GenericsTy, candidates: HashSet<Decl>, tyMgr: TypeManager,
    memSigs!: ArrayList<MemSig> = ArrayList<MemSig>(),
    resultConstrainedMemSigs!: HashSet<MemSig> = HashSet<MemSig>()): Unit {
    if (candidates.isEmpty()) {
        return
    }
    let declTys = TySet()
    for (decl in candidates) {
        if (let Some(declTy) <- decl.GetTy()) {
            declTys.Add(declTy)
        }
    }
    let promotion = Promotion(tyMgr)
    let isSuperDecl = { sup: Ty, sub: Ty =>
        !promotion.Promote(sub, sup).values.isEmpty()
    }
    let uniq = FindSmallestTy(declTys, isSuperDecl)
    if (resultConstrainedMemSigs.isEmpty() && Ty.IsTyCorrect(uniq)) {
        let _ = tyMgr.ConstrainByCtor(tv, uniq)
    } else {
        let sumTys = TySet()
        for (decl2 in candidates) {
            if (CanDetermineCandidate(decl2, memSigs, resultConstrainedMemSigs, tyMgr)) {
                if (let Some(declTy2) <- decl2.GetTy()) {
                    sumTys.Add(declTy2)
                }
            }
        }
        if (sumTys.IsEmpty() && !resultConstrainedMemSigs.isEmpty()) {
            sumTys.AddAll(declTys)
        }
        if (sumTys.IsEmpty()) {
            return
        }
        let tyArgs = ArrayList<GenericsTy>()
        tyMgr.constraints.GetOrCreate(tv).sum.softClear()
        for (sumTy in sumTys.values) {
            let _ = tyMgr.AddSumByCtor(tv, sumTy, tyArgs)
        }
    }
}

// C++ src/Sema/TypeCheckUtil.cpp:993 GetGenericParamsForDecl.
public func GetGenericParamsForDecl(decl: Decl): TySet {
    let ret = TySet()
    if (let Some(generic) <- decl.generic) {
        for (gp in generic.typeParameters) {
            if (let Some(ty) <- gp.GetTy()) {
                ret.Add(ty)
            }
        }
    }
    if (let Some(ed) <- (decl as ExtendDecl)) {
        if (let Some(extendedType) <- ed.extendedType) {
            if (let Some(target) <- extendedType.GetTarget()) {
                ret.AddAll(GetGenericParamsForDecl(GetRealTarget(target)))
            }
        }
    } else if (let Some(fd) <- (decl as FuncDecl)) {
        if (let Some(funcBody) <- fd.funcBody) {
            if (let Some(generic) <- funcBody.generic) {
                for (gp in generic.typeParameters) {
                    if (let Some(ty) <- gp.GetTy()) {
                        ret.Add(ty)
                    }
                }
            }
        }
    }
    if (let Some(outer) <- decl.outerDecl) {
        ret.AddAll(GetGenericParamsForDecl(outer))
    }
    return ret
}

// C++ src/Sema/TypeCheckUtil.cpp:1017 GetGenericParamsForTy.
public func GetGenericParamsForTy(ty: Ty): TySet {
    if (let Some(id) <- Ty.GetInheritableDeclPtrOfTy(Some(ty))) {
        return GetGenericParamsForDecl(id)
    }
    return TySet()
}

// C++ src/Sema/TypeCheckUtil.cpp:1025 GetGenericParamsForCall.
public func GetGenericParamsForCall(ce: CallExpr, fd: FuncDecl): TySet {
    let ret = GetGenericParamsForDecl(fd)
    var base: Option<Expr> = ce.baseFunc
    while (let Some(b) <- base) {
        if (let Some(bty) <- b.GetTy()) {
            ret.AddAll(GetGenericParamsForTy(bty))
        }
        if (let Some(ma) <- (b as MemberAccess)) {
            if (let Some(target) <- ma.target) {
                ret.AddAll(GetGenericParamsForDecl(target))
            }
            base = ma.baseExpr
        } else if (let Some(ce0) <- (b as CallExpr)) {
            base = ce0.baseFunc
        } else if (let Some(re) <- (b as RefExpr)) {
            if (let Some(target) <- re.ref.target) {
                ret.AddAll(GetGenericParamsForDecl(target))
            }
            base = None
        } else {
            base = None
        }
    }
    return ret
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
