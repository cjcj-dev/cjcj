package cjcj::sema

import std.collection.*
import cjcj::ast.*

public func CheckOptionBox(typeManager: TypeManager, target: Ty, ty: Ty): Bool {
    if (typeManager.IsSubtype(ty, target)) {
        return true
    }
    if (!Ty.IsTyCorrect(target) || !target.IsCoreOptionType()) {
        return false
    }
    if (typeManager.IsTyEqual(ty, target)) {
        return true
    }
    var currentTarget = target
    while (Ty.IsTyCorrect(currentTarget) && currentTarget.IsCoreOptionType() && currentTarget.typeArgs.size == 1) {
        currentTarget = currentTarget.typeArgs[0]
        if (typeManager.IsTyEqual(ty, currentTarget)) { return true }
    }
    return false
}

public func GenerateTypeMappingForTypeAliasDecl(typeManager: TypeManager, tad: TypeAliasDecl): TypeSubst {
    let visited = HashSet<Decl>()
    return GenerateTypeMappingForTypeAliasDeclVisit(typeManager, tad, visited)
}

private func GenerateTypeMappingForTypeAliasDeclVisit(typeManager: TypeManager, tad: TypeAliasDecl,
    visited: HashSet<Decl>): TypeSubst {
    let syntax = tad.typeNode ?? return TypeSubst()
    if (!visited.add(tad)) { return TypeSubst() }
    let typeNode = UnwrapParenType(syntax)
    let ty = typeNode.GetTy() ?? return TypeSubst()
    if (!Ty.IsTyCorrect(ty)) { return TypeSubst() }
    let target = typeNode.GetTarget() ?? return TypeSubst()
    if (let Some(targetAlias) <- (target as TypeAliasDecl)) {
        let typeArgs = resolvedAliasArguments(GetSyntaxTypeArguments(typeNode)) ?? return TypeSubst()
        let nested = GenerateTypeMappingForTypeAliasDeclVisit(typeManager, targetAlias, visited)
        SubstituteTypeForTypeAliasTypeMapping(typeManager, targetAlias, typeArgs, nested)
        return nested
    }
    let mapping = TypeSubst()
    for (arg in ty.typeArgs) {
        if (let Some(genTy) <- (arg as GenericsTy)) { mapping.Put(genTy, genTy) }
    }
    return mapping
}

private func SubstituteTypeForTypeAliasTypeMapping(typeManager: TypeManager, tad: TypeAliasDecl,
    typeArgs: ArrayList<Ty>, mapping: TypeSubst): Unit {
    let generic = tad.generic ?? return ()
    if (generic.typeParameters.size != typeArgs.size) {
        return
    }
    let aliasParamMapping = TypeSubst()
    for (idx in 0..generic.typeParameters.size) {
        let genericParam = generic.typeParameters[idx]
        if (let Some(paramTy) <- genericParam.GetTy()) {
            if (let Some(genTy) <- (paramTy as GenericsTy)) {
                aliasParamMapping.Put(genTy, typeArgs[idx])
            }
        }
    }
    for (i in 0..mapping.entries.size) {
        mapping.entries.SetValueAt(i, typeManager.SubstituteTypeAliasInTy(mapping.entries.ValueAt(i),
            needSubstituteGeneric: true, typeMapping: aliasParamMapping))
    }
}

private func resolvedAliasArguments(syntax: Option<ArrayList<Type>>): Option<ArrayList<Ty>> {
    let args = syntax ?? return Some(ArrayList<Ty>(0))
    let resolved = ArrayList<Ty>(args.size)
    for (arg in args) {
        // An unresolved argument invalidates the entire positional mapping.
        resolved.add(arg.GetTy() ?? return None)
    }
    return Some(resolved)
}

public func GenerateTypeMappingForTypeAliasUse(typeManager: TypeManager, tad: TypeAliasDecl,
    usage: Type): TypeSubst {
    return aliasUseMapping(typeManager, tad, GetSyntaxTypeArguments(usage))
}

public func GenerateTypeMappingForTypeAliasUse(typeManager: TypeManager, tad: TypeAliasDecl,
    usage: NameReferenceExpr): TypeSubst {
    return aliasUseMapping(typeManager, tad, GetSyntaxTypeArguments(usage))
}

private func aliasUseMapping(typeManager: TypeManager, tad: TypeAliasDecl, args: Option<ArrayList<Type>>): TypeSubst {
    let syntax = tad.typeNode ?? return TypeSubst()
    let typeArgs = resolvedAliasArguments(args) ?? return TypeSubst()
    let direct = GenerateTypeMapping(tad, typeArgs)
    let target = UnwrapParenType(syntax).GetTarget() ?? return direct
    if (target.astKind != ASTKind.TYPE_ALIAS_DECL) { return direct }
    let mapping = GenerateTypeMappingForTypeAliasDecl(typeManager, tad)
    SubstituteTypeForTypeAliasTypeMapping(typeManager, tad, typeArgs, mapping)
    typeManager.mergeTypeSubst(mapping, direct)
    return mapping
}

// C++ src/Sema/TypeCheckUtil.cpp:894-917 GetLastTypeAliasTarget.
public func GetLastTypeAliasTarget(decl: TypeAliasDecl): TypeAliasDecl {
    return GetLastTypeAliasTargetVisit(decl, HashSet<Decl>())
}

private func GetLastTypeAliasTargetVisit(decl: TypeAliasDecl, visited: HashSet<Decl>): TypeAliasDecl {
    if (!visited.add(decl)) { return decl }
    let typeNode = decl.typeNode ?? return decl
    let target = UnwrapParenType(typeNode).GetTarget() ?? return decl
    let inner = (target as TypeAliasDecl) ?? return decl
    if (inner.typeNode.isNone()) { return decl }
    return GetLastTypeAliasTargetVisit(inner, visited)
}
