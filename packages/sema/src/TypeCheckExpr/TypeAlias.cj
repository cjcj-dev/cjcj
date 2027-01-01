package cjcj::sema.TypeCheckExpr

import std.collection.*
import cjcj::ast.*
import cjcj::sema.*

extend TypeChecker {
    private func SubstituteTypeForTypeAliasTypeMapping(tad: TypeAliasDecl, typeArgs: ArrayList<Ty>,
        typeMapping: TypeSubst): Unit {
        let generic = tad.generic ?? return ()
        let typeParameters = generic.typeParameters
        if (typeParameters.size != typeArgs.size) {
            return
        }
        let aliasParamMapping = TypeSubst()
        for (idx in 0..typeArgs.size) {
            if (let Some(ty) <- typeParameters[idx].GetTy() && Ty.IsTyCorrect(ty) &&
                Ty.IsTyCorrect(typeArgs[idx]) && let Some(declGenParam) <- (ty as GenericsTy)) {
                aliasParamMapping.Put(declGenParam, typeArgs[idx])
            }
        }
        for (mapIdx in 0..typeMapping.entries.size) {
            typeMapping.entries.SetValueAt(mapIdx, impl.typeManager.SubstituteTypeAliasInTy(
                typeMapping.entries.ValueAt(mapIdx), needSubstituteGeneric: true,
                typeMapping: aliasParamMapping))
        }
    }

    private func GenerateTypeMappingForTypeAliasDecl(tad: TypeAliasDecl): TypeSubst {
        return GenerateTypeMappingForTypeAliasDeclVisit(tad, HashSet<Decl>())
    }

    private func GenerateTypeMappingForTypeAliasDeclVisit(tad: TypeAliasDecl,
        visited: HashSet<Decl>): TypeSubst {
        let typeMapping = TypeSubst()
        let typeNode = tad.typeNode ?? return typeMapping
        if (visited.contains(tad)) {
            return typeMapping
        }
        visited.add(tad)
        let target = typeNode.GetTarget() ?? return typeMapping
        let ty = typeNode.GetTy() ?? return typeMapping
        if (!Ty.IsTyCorrect(ty)) {
            return typeMapping
        }
        let targetTad = if (target.astKind == ASTKind.TYPE_ALIAS_DECL && let Some(alias) <- (target as TypeAliasDecl)) {
            alias
        } else {
            // Parameters nested in arguments, as in `Box<Array<X>>`, must also survive the next alias substitution.
            for (genericTy in GetAllGenericTys(ty)) {
                typeMapping.Put(genericTy, genericTy)
            }
            return typeMapping
        }
        let nestedMapping = GenerateTypeMappingForTypeAliasDeclVisit(targetTad, visited)
        let typeArgs = ArrayList<Ty>()
        if (let Some(typeArguments) <- GetSyntaxTypeArguments(typeNode)) {
            for (typeArg in typeArguments) {
                typeArgs.add(typeArg.GetTy().getOrThrow())
            }
        }
        SubstituteTypeForTypeAliasTypeMapping(targetTad, typeArgs, nestedMapping)
        return nestedMapping
    }

    private func GenerateTypeMappingForTypeAliasUse(tad: TypeAliasDecl, usage: NameReferenceExpr): TypeSubst {
        let typeNode = tad.typeNode ?? return TypeSubst()
        let typeArgs = ArrayList<Ty>()
        if (let Some(typeArguments) <- GetSyntaxTypeArguments(usage)) {
            for (typeArg in typeArguments) {
                typeArgs.add(typeArg.GetTy().getOrThrow())
            }
        }
        let target = typeNode.GetTarget() ?? return GenerateTypeMapping(tad, typeArgs)
        if (target.astKind != ASTKind.TYPE_ALIAS_DECL) {
            return GenerateTypeMapping(tad, typeArgs)
        }
        let nestedMapping = GenerateTypeMappingForTypeAliasDecl(tad)
        SubstituteTypeForTypeAliasTypeMapping(tad, typeArgs, nestedMapping)
        let directMapping = GenerateTypeMapping(tad, typeArgs)
        for (mapIdx in 0..directMapping.entries.size) {
            nestedMapping.Put(directMapping.entries.KeyAt(mapIdx).value, directMapping.entries.ValueAt(mapIdx))
        }
        return nestedMapping
    }

    private func GetLastTypeAliasTarget(decl: TypeAliasDecl): TypeAliasDecl {
        return GetLastTypeAliasTargetVisit(decl, HashSet<Decl>())
    }

    private func GetLastTypeAliasTargetVisit(decl: TypeAliasDecl, visited: HashSet<Decl>): TypeAliasDecl {
        if (visited.contains(decl)) {
            return decl
        }
        visited.add(decl)
        if (let Some(typeNode) <- decl.typeNode && let Some(realTarget) <- typeNode.GetTarget() &&
            let Some(innerAlias) <- (realTarget as TypeAliasDecl) && innerAlias.typeNode.isSome()) {
            return GetLastTypeAliasTargetVisit(innerAlias, visited)
        }
        return decl
    }

    private func SubstituteTypeArguments(typeArguments: ArrayList<Type>, sourceType: Type,
        typeMapping: TypeSubst): Unit {
        if (!typeArguments.isEmpty()) {
            let file = typeArguments[0].curFile.getOrThrow()
            for (typeArgument in typeArguments) {
                AddToFileTrash(file, typeArgument)
            }
            typeArguments.clear()
        }
        if (let Some(sourceArgs) <- GetSyntaxTypeArguments(sourceType)) {
            for (sourceTypeArgument in sourceArgs) {
                let newTypeArg = (ASTCloner.Clone(sourceTypeArgument) as Type) ??
                    throw NoneValueException("Expected a cloned type argument")
                let substituted = if (let Some(newTy) <- newTypeArg.GetTy()) {
                    impl.typeManager.SubstituteTypeAliasInTy(newTy, needSubstituteGeneric: true,
                        typeMapping: typeMapping)
                } else {
                    TypeManager.GetInvalidTy()
                }
                newTypeArg.SetTy(substituted)
                if (let Some(intersectionTy) <- (substituted as IntersectionTy) && intersectionTy.tys.isEmpty()) {
                    continue
                }
                newTypeArg.EnableAttr(Attribute.COMPILER_ADD)
                typeArguments.add(newTypeArg)
            }
        }
    }

    private func SubstituteTypeArguments(tad: TypeAliasDecl, typeArguments: ArrayList<Type>,
        typeMapping: TypeSubst): Unit {
        if (!typeArguments.isEmpty() && typeArguments[0].TestAttr(Attribute.COMPILER_ADD)) {
            return
        }
        if (let Some(typeNode) <- tad.typeNode) {
            if (let Some(refType) <- (typeNode as RefType)) {
                SubstituteTypeArguments(typeArguments, refType, typeMapping)
            }
            if (let Some(qualifiedType) <- (typeNode as QualifiedType)) {
                SubstituteTypeArguments(typeArguments, qualifiedType, typeMapping)
            }
        }
    }


    // Omitted alias arguments are inference placeholders; explicitly supplied outer type variables stay as written.
    private func MarkOmittedAliasArguments(reference: NameReferenceExpr): Unit {
        for (arg in reference.typeArguments) {
            let ty = arg.GetTy() ?? continue
            if (Ty.IsTyCorrect(ty)) {
                arg.SetTy(impl.typeManager.SubstituteTypeAliasInTy(ty, needSubstituteGeneric: true))
            }
        }
    }

    internal func GetRealTarget(node: Expr, target: Option<Decl>): Option<Decl> {
        let decl = target ?? return None
        let alias = (decl as TypeAliasDecl) ?? return target
        if (alias.typeNode.isNone()) { return target }
        let innerAlias = GetLastTypeAliasTarget(alias)
        let innerType = innerAlias.typeNode ?? return target
        let realTarget = innerType.GetTarget() ?? return target
        if (realTarget is GenericParamDecl && IsNumericAliasCallee(impl.typeManager, alias, node)) {
            return target
        }
        if (let Some(reference) <- (node as NameReferenceExpr)) {
            let wasEmpty = !reference.HasNonEmptyTypeArguments()
            if (!wasEmpty || HasSyntaxTypeArguments(innerType)) {
                let mapping = GenerateTypeMappingForTypeAliasUse(alias, reference)
                SubstituteTypeArguments(innerAlias, reference.typeArguments, mapping)
                if (wasEmpty && alias.generic.isSome() && !mapping.IsEmpty()) {
                    MarkOmittedAliasArguments(reference)
                }
            }
            let _ = UpdateInstTysWithTypeArgs(reference)
            if (wasEmpty && reference.HasNonEmptyTypeArguments()) {
                reference.compilerAddedTyArgs = true
            }
        }
        return Some(realTarget)
    }
}
