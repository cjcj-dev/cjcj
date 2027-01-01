package cjcj::sema.TypeCheckExpr

import std.collection.*
import cjcj::ast.*
import cjcj::sema.*

extend TypeChecker {
    private func SubstituteTypeForTypeAliasTypeMapping(tad: TypeAliasDecl, typeArgs: ArrayList<Ty>,
        typeMapping: TypeSubst): Unit {
        if (let None <- tad.generic) {
            return
        }
        let typeParameters = tad.generic.getOrThrow().typeParameters
        if (typeParameters.size != typeArgs.size) {
            return
        }
        let aliasParamMapping = TypeSubst()
        for (idx in 0..typeArgs.size) {
            if (Ty.IsTyCorrect(typeParameters[idx].GetTy()) && Ty.IsTyCorrect(typeArgs[idx])) {
                if (let Some(declGenParam) <- (typeParameters[idx].GetTy().getOrThrow() as GenericsTy)) {
                    aliasParamMapping.Put(declGenParam, typeArgs[idx])
                }
            }
        }
        var mapIdx: Int64 = 0
        while (mapIdx < typeMapping.entries.size) {
            typeMapping.entries.SetValueAt(mapIdx, impl.typeManager.SubstituteTypeAliasInTy(
                typeMapping.entries.ValueAt(mapIdx), needSubstituteGeneric: true,
                typeMapping: aliasParamMapping))
            mapIdx++
        }
    }

    private func GenerateTypeMappingForTypeAliasDecl(tad: TypeAliasDecl): TypeSubst {
        return GenerateTypeMappingForTypeAliasDeclVisit(tad, HashSet<Decl>())
    }

    private func GenerateTypeMappingForTypeAliasDeclVisit(tad: TypeAliasDecl,
        visited: HashSet<Decl>): TypeSubst {
        let typeMapping = TypeSubst()
        if (let None <- tad.typeNode) {
            return typeMapping
        }
        if (visited.contains(tad)) {
            return typeMapping
        }
        visited.add(tad)
        let typeNode = tad.typeNode.getOrThrow()
        if ((let None <- typeNode.GetTarget()) || !Ty.IsTyCorrect(typeNode.GetTy())) {
            return typeMapping
        }
        let target = typeNode.GetTarget().getOrThrow()
        if (target.astKind != ASTKind.TYPE_ALIAS_DECL) {
            // Parameters nested in arguments, as in `Box<Array<X>>`, must also survive the next alias substitution.
            for (genericTy in GetAllGenericTys(typeNode.GetTy().getOrThrow())) {
                typeMapping.Put(genericTy, genericTy)
            }
            return typeMapping
        }
        let targetTad = (target as TypeAliasDecl).getOrThrow()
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
        let typeMapping = TypeSubst()
        if (let None <- tad.typeNode) {
            return typeMapping
        }
        let typeArgs = ArrayList<Ty>()
        if (let Some(typeArguments) <- GetSyntaxTypeArguments(usage)) {
            for (typeArg in typeArguments) {
                typeArgs.add(typeArg.GetTy().getOrThrow())
            }
        }
        let target = tad.typeNode.getOrThrow().GetTarget()
        if ((let None <- target) || target.getOrThrow().astKind != ASTKind.TYPE_ALIAS_DECL) {
            return GenerateTypeMapping(tad, typeArgs)
        }
        let nestedMapping = GenerateTypeMappingForTypeAliasDecl(tad)
        SubstituteTypeForTypeAliasTypeMapping(tad, typeArgs, nestedMapping)
        let directMapping = GenerateTypeMapping(tad, typeArgs)
        var mapIdx: Int64 = 0
        while (mapIdx < directMapping.entries.size) {
            nestedMapping.Put(directMapping.entries.KeyAt(mapIdx).value, directMapping.entries.ValueAt(mapIdx))
            mapIdx++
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
        if (let Some(typeNode) <- decl.typeNode) {
            if (let Some(realTarget) <- typeNode.GetTarget()) {
                if (let Some(innerAlias) <- (realTarget as TypeAliasDecl)) {
                    if (innerAlias.typeNode.isSome()) {
                        return GetLastTypeAliasTargetVisit(innerAlias, visited)
                    }
                }
            }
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
                let newTypeArg = (ASTCloner.Clone(sourceTypeArgument) as Type).getOrThrow()
                newTypeArg.SetTy(if (let Some(newTy) <- newTypeArg.GetTy()) {
                    impl.typeManager.SubstituteTypeAliasInTy(newTy, needSubstituteGeneric: true,
                        typeMapping: typeMapping)
                } else {
                    TypeManager.GetInvalidTy()
                })
                if (let Some(intersectionTy) <- (newTypeArg.GetTy().getOrThrow() as IntersectionTy)) {
                    if (intersectionTy.tys.isEmpty()) {
                        continue
                    }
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

    private func HandleAlias(expr: Expr, targets: ArrayList<Decl>): Unit {
        var idx: Int64 = 0
        while (idx < targets.size) {
            if (let Some(aliasDecl) <- (targets[idx] as TypeAliasDecl)) {
                if (aliasDecl.typeNode.isSome()) {
                    let innerTypeAliasTarget = GetLastTypeAliasTarget(aliasDecl)
                    if (let Some(innerType) <- innerTypeAliasTarget.typeNode) {
                        if (let Some(realTarget) <- innerType.GetTarget()) {
                            if (realTarget is GenericParamDecl && IsNumericAliasCallee(impl.typeManager, aliasDecl, expr)) {
                                idx++
                                continue
                            }
                            targets[idx] = realTarget
                            if (let Some(reference) <- (expr as NameReferenceExpr)) {
                                let wasEmpty = !reference.HasNonEmptyTypeArguments()
                                if (!wasEmpty || HasSyntaxTypeArguments(innerType)) {
                                    let typeMapping = GenerateTypeMappingForTypeAliasUse(aliasDecl, reference)
                                    SubstituteTypeArguments(innerTypeAliasTarget, reference.typeArguments, typeMapping)
                                    if (wasEmpty && aliasDecl.generic.isSome() && !typeMapping.IsEmpty()) {
                                        MarkOmittedAliasArguments(reference)
                                    }
                                }
                                let _ = UpdateInstTysWithTypeArgs(reference)
                                if (wasEmpty && reference.HasNonEmptyTypeArguments()) {
                                    reference.compilerAddedTyArgs = true
                                }
                            }
                        }
                    }
                }
            }
            idx++
        }
    }

    internal func GetRealTarget(node: Expr, target: Option<Decl>): Option<Decl> {
        if (let None <- target) {
            return None
        }
        // HandleAlias only rewrites TypeAliasDecl entries; skip the per-call ArrayList for every other target.
        if ((target.getOrThrow() as TypeAliasDecl).isNone()) {
            return target
        }
        let targets = ArrayList<Decl>()
        targets.add(target.getOrThrow())
        HandleAlias(node, targets)
        return Some(targets[0])
    }
}
