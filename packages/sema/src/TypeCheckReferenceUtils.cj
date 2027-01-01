package cjcj::sema

import std.collection.*
import cjcj::ast.*
import cjcj::basic.Range as BasicRange

internal func TypeCheckReferenceRange(node: Node): BasicRange {
    var rangeEnd = node.end
    if (node.begin.fileID != node.end.fileID) {
        rangeEnd = node.begin + 1
    }
    return MakeRange(node.begin, rangeEnd)
}

internal func TypeCheckReferenceFieldRange(ma: MemberAccess): BasicRange {
    let beginPos = ma.field.Begin()
    if (!beginPos.IsZero()) {
        let endPos = ma.field.End()
        if (!endPos.IsZero()) {
            return MakeRange(beginPos, endPos)
        }
    }
    return TypeCheckReferenceRange(ma)
}

internal func TypeCheckReferenceAllFuncDecl(values: ArrayList<Option<Decl>>): Bool {
    if (values.isEmpty()) {
        return false
    }
    for (value in values) {
        if (!(value.map({ decl => decl is FuncDecl && decl.IsFunc() }) ?? false)) {
            return false
        }
    }
    return true
}

internal func TypeCheckReferenceAllMemberDecl(values: ArrayList<Decl>): Bool {
    if (values.isEmpty()) {
        return false
    }
    for (value in values) {
        if (!value.IsMemberDecl()) {
            return false
        }
    }
    return true
}

internal func TypeCheckReferenceFuncScopeLevel(funcDecl: FuncDecl): Int64 {
    if (funcDecl.TestAttr(Attribute.IMPORTED) && funcDecl.TestAttr(Attribute.GLOBAL)) {
        return -1
    }
    if (funcDecl.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
        return 0
    }
    return Int64(funcDecl.scopeLevel)
}

private func TypeCheckReferenceParamTys(tm: TypeManager, funcDecl: FuncDecl): ArrayList<Ty> {
    if (let Some(ty) <- funcDecl.GetTy()) {
        if (let Some(funcTy) <- (ty as FuncTy)) {
            let out = ArrayList<Ty>()
            for (paramTy in funcTy.paramTys) {
                out.add(paramTy)
            }
            return out
        }
    }
    return GetParamTys(funcDecl, typeManager: Some(tm))
}

internal func TypeCheckReferenceSameFuncSignature(tm: TypeManager, leftDecl: FuncDecl, rightDecl: FuncDecl): Bool {
    if (leftDecl.TestAttr(Attribute.GENERIC) != rightDecl.TestAttr(Attribute.GENERIC)) {
        return false
    }
    return tm.IsFuncParameterTypesIdentical(
        TypeCheckReferenceParamTys(tm, leftDecl), TypeCheckReferenceParamTys(tm, rightDecl))
}

private func TypeCheckReferenceSameFuncTarget(tm: TypeManager, left: FuncDecl, right: FuncDecl): Bool {
    return SameDecl(left, right) && TypeCheckReferenceSameFuncSignature(tm, left, right)
}

internal func TypeCheckReferenceSameTarget(tm: TypeManager, left: Decl, right: Decl): Bool {
    if (let Some(leftFunc) <- (left as FuncDecl)) {
        if (let Some(rightFunc) <- (right as FuncDecl)) {
            return TypeCheckReferenceSameFuncTarget(tm, leftFunc, rightFunc)
        }
    }
    return SameDecl(left, right)
}

internal func TypeCheckReferenceAddUniqueFunc(tm: TypeManager, values: ArrayList<FuncDecl>, decl: FuncDecl): Unit {
    for (value in values) {
        if (TypeCheckReferenceSameFuncTarget(tm, value, decl)) {
            return
        }
    }
    values.add(decl)
}

internal func TypeCheckReferenceNominalKindName(ty: Ty): String {
    if (ty.IsClass()) {
        return "class"
    }
    if (ty.IsInterface()) {
        return "interface"
    }
    if (ty.IsStruct()) {
        return "struct"
    }
    if (ty.IsEnum()) {
        return "enum"
    }
    return "type"
}

internal func TypeCheckReferenceDisplayTyName(ty: Ty): String {
    if (!ty.name.isEmpty()) {
        return ty.name + ty.PrintTypeArgs()
    }
    return ty.String()
}

internal func TypeCheckReferenceNeedPoint(str: String): Bool {
    let bytes = str.toArray()
    if (bytes.isEmpty()) {
        return false
    }
    let last = bytes[bytes.size - 1]
    return (last >= b'a' && last <= b'z') || (last >= b'A' && last <= b'Z') || (last >= b'0' && last <= b'9')
}

internal func TypeCheckReferenceGetCurInheritableDecl(ctx: ASTContext, scopeName: String): Option<InheritableDecl> {
    if (let Some(symbol) <- ScopeManager.GetCurSymbolByKind(SymbolKind.STRUCT, ctx, scopeName)) {
        if (let Some(node) <- symbol.node) {
            if (let Some(decl) <- (node as InheritableDecl)) {
                return Some(decl)
            }
        }
    }
    return None
}

private func TypeCheckReferenceGetFuncBodyOfNode(node: Node): Option<FuncBody> {
    if (let Some(funcDecl) <- (node as FuncDecl)) {
        return funcDecl.funcBody
    }
    if (let Some(lambdaExpr) <- (node as LambdaExpr)) {
        return lambdaExpr.funcBody
    }
    if (let Some(macroDecl) <- (node as MacroDecl)) {
        if (let Some(desugarDecl) <- macroDecl.desugarDecl) {
            return desugarDecl.funcBody
        }
        return macroDecl.funcBody
    }
    if (let Some(primaryCtor) <- (node as PrimaryCtorDecl)) {
        return primaryCtor.funcBody
    }
    return None
}

internal func TypeCheckReferenceGetCurFuncBody(ctx: ASTContext, scopeName: String): Option<FuncBody> {
    if (let Some(symbol) <- ScopeManager.GetCurSymbolByKind(SymbolKind.FUNC_LIKE, ctx, scopeName)) {
        if (let Some(node) <- symbol.node) {
            return TypeCheckReferenceGetFuncBodyOfNode(node)
        }
    }
    return None
}
