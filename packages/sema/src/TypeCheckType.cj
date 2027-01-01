package cjcj::sema

import std.collection.*
import cjcj::ast.*
import cjcj::sema.Interop.arktsSupportRefs
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.Range as BasicRange
import cjcj::modules.SemaImportManager

private func TypeCheckTypeRange(node: Node): BasicRange {
    var rangeEnd = node.end
    if (node.begin.fileID != node.end.fileID) {
        rangeEnd = node.begin + 1
    }
    return MakeRange(node.begin, rangeEnd)
}

private func TypeCheckTypeEmitRefactor(diag: BasicDiagnosticEngine, node: Node, kind: BasicDiagKindRefactor): Unit {
    let builder = DiagnoseRefactor(diag, kind, node)
    builder.Emit()
}

// C++ src/Sema/FFI/CFFICheck.cpp:317-324.
private func CheckCFuncParamType(diag: BasicDiagnosticEngine, typeNode: Type, actual!: Option<Ty> = None): Unit {
    let ty = actual ?? (typeNode.GetTy() ?? return ())
    if (!Ty.IsTyCorrect(ty)) { return }
    if (ty.IsUnit()) {
        diag.DiagnoseRefactor(BasicDiagKindRefactor.sema_cfunc_cannot_have_unit_args, typeNode.begin, typeNode.end).Emit()
    } else if (!Ty.IsMetCType(ty)) {
        diag.DiagnoseRefactor(BasicDiagKindRefactor.sema_invalid_cfunc_arg_type, typeNode.begin, typeNode.end).Emit()
    } else if (ty.HasGeneric()) {
        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_cfunc_type_cannot_be_generic, typeNode, "parameter").Emit()
    }
}

private func TypeCheckTypeCheckAccessLegality(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    typeNode: Type,
    target: Decl,
    clearTargetOnFail!: Bool = false,
    importManager!: Option<SemaImportManager> = None
): Bool {
    if (IsLegalAccess(tm, None, target, typeNode, importManager: importManager)) {
        return true
    }
    let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_invalid_access_control, typeNode, arguments: [target.identifier.Val()])
    builder.Emit()
    if (clearTargetOnFail) {
        typeNode.SetTarget(None)
    }
    typeNode.SetTy(TypeManager.GetInvalidTy())
    return false
}

private func TypeCheckTypeHasSameTy(values: ArrayList<Ty>, candidate: Ty): Bool {
    for (value in values) {
        if (SameTy(value, candidate)) {
            return true
        }
    }
    return false
}

public class VArrayReferenceCheckResult {
    public var hasReference: Bool = false
    public var reportType: String = ""

    public init() {}

    public init(hasReference: Bool, reportType: String) {
        this.hasReference = hasReference
        this.reportType = reportType
    }
}

public func TypeCheckTypeCheckReferenceTypeLegality(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    typeNode: Type,
    importManager!: Option<SemaImportManager> = None
): Bool {
    if (typeNode.TestAttr(Attribute.TOOL_ADD)) {
        return true
    }
    let typeArgs = GetSyntaxTypeArguments(typeNode)
    if (let Some(args) <- typeArgs) {
        for (arg in args) {
            let _ = TypeCheckTypeCheckReferenceTypeLegality(diag, tm, arg, importManager: importManager)
        }
    }
    if (typeNode.astKind == ASTKind.REF_TYPE) {
        if (let Some(refType) <- (typeNode as RefType)) {
            let _ = CheckRefType(diag, tm, refType, importManager: importManager)
        }
    } else if (typeNode.astKind == ASTKind.QUALIFIED_TYPE) {
        if (let Some(qualifiedType) <- (typeNode as QualifiedType)) {
            let _ = TypeCheckTypeCheckQualifiedType(diag, tm, qualifiedType, importManager: importManager)
        }
    } else if (typeNode.astKind == ASTKind.TUPLE_TYPE) {
        if (let Some(tupleType) <- (typeNode as TupleType)) {
            let _ = TypeCheckTypeCheckTupleType(diag, tupleType)
        }
    } else if (typeNode.astKind == ASTKind.FUNC_TYPE) {
        if (let Some(funcType) <- (typeNode as FuncType)) {
            let _ = TypeCheckTypeCheckFuncType(diag, tm, funcType, importManager: importManager)
        }
    } else if (typeNode.astKind == ASTKind.PAREN_TYPE) {
        if (let Some(parenType) <- (typeNode as ParenType)) {
            if (let Some(inner) <- parenType.innerType) {
                let _ = TypeCheckTypeCheckReferenceTypeLegality(diag, tm, inner, importManager: importManager)
            }
        }
    } else if (typeNode.astKind == ASTKind.OPTION_TYPE) {
        if (let Some(optionType) <- (typeNode as OptionType)) {
            let _ = TypeCheckTypeCheckOptionType(diag, tm, optionType, importManager: importManager)
        }
    } else if (typeNode.astKind == ASTKind.VARRAY_TYPE) {
        if (let Some(varrayType) <- (typeNode as VArrayType)) {
            TypeCheckTypeCheckVArrayType(diag, tm, varrayType)
        }
    }
    var hasInvalidTy = !Ty.IsTyCorrect(typeNode.GetTy())
    if (let Some(args) <- typeArgs) {
        for (arg in args) {
            if (!Ty.IsTyCorrect(arg.GetTy())) {
                hasInvalidTy = true
            }
        }
    }
    if (!hasInvalidTy && !(typeArgs?.isEmpty() ?? true) && typeNode.GetTarget().flatMap({ target => target as TypeAliasDecl }).isSome()) {
        hasInvalidTy = !CheckExpandedAliasConstraints(diag, tm, typeNode, typeArgs.getOrThrow())
    }
    if (hasInvalidTy) {
        typeNode.SetTy(TypeManager.GetInvalidTy())
    }
    return !hasInvalidTy
}

// Types nested in an alias expansion have no syntax node of their own, so check their constraints here.
private func CheckExpandedAliasConstraints(diag: BasicDiagnosticEngine, tm: TypeManager, typeNode: Type,
    typeArgs: ArrayList<Type>): Bool {
    let checked = HashSet<Ptr<Ty>>()
    // Explicit arguments have already been checked at their own source locations.
    for (arg in typeArgs) {
        checked.add(Ptr<Ty>(arg.GetTy().getOrThrow()))
    }
    let expanded = typeNode.GetTy().getOrThrow()
    // CheckRefTypeWithRealTarget already checks the root of an unqualified alias.
    let pending = ArrayList<Ty>(expanded.typeArgs)
    if (typeNode.astKind == ASTKind.QUALIFIED_TYPE) {
        pending.add(expanded)
    }
    let checker = TypeCheckerImpl(typeManager: tm, diag: Some(diag))
    while (!pending.isEmpty()) {
        let ty = pending.remove(at: pending.size - 1)
        if (!Ty.IsTyCorrect(ty) || ty.typeArgs.isEmpty() || !checked.add(Ptr<Ty>(ty))) {
            continue
        }
        if (let Some(decl) <- Ty.GetDeclPtrOfTy(ty)) {
            if (decl.GetGeneric().isSome() && !checker.CheckGenericDeclInstantiation(decl, ty.typeArgs, typeNode)) {
                return false
            }
        }
        pending.add(all: ty.typeArgs)
    }
    return true
}

public func TypeCheckTypeCheckOptionType(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    optionType: OptionType,
    importManager!: Option<SemaImportManager> = None
): Bool {
    if (let Some(desugar) <- optionType.desugarType) {
        return TypeCheckTypeCheckReferenceTypeLegality(diag, tm, desugar, importManager: importManager)
    }
    return true
}

public func TypeCheckTypeCheckVArrayWithRefType(ty: Ty): VArrayReferenceCheckResult {
    return TypeCheckTypeCheckVArrayWithRefType(TypeManager(), ty)
}

public func TypeCheckTypeCheckVArrayWithRefType(tm: TypeManager, ty: Ty): VArrayReferenceCheckResult {
    let visited = ArrayList<Ty>()
    return TypeCheckTypeCheckVArrayWithRefType(tm, ty, visited)
}

private func TypeCheckTypeCheckVArrayWithRefType(
    tm: TypeManager,
    ty: Ty,
    visited: ArrayList<Ty>
): VArrayReferenceCheckResult {
    if (ty.IsStructArray() || ty.IsClassLike() || ty.IsArray() || ty.IsEnum() || ty.IsGeneric() ||
        (ty.IsFunc() && !ty.IsCFunc())) {
        return VArrayReferenceCheckResult(true, ty.String())
    }
    if (TypeCheckTypeHasSameTy(visited, ty)) {
        return VArrayReferenceCheckResult()
    }
    visited.add(ty)
    if (let Some(declPtr) <- Ty.GetDeclPtrOfTy(Some(ty))) {
        if (let Some(structDecl) <- (declPtr as StructDecl)) {
            let typeMapping = if (let Some(structDeclTy) <- structDecl.GetTy()) {
                Promotion(tm).GetPromoteTypeMapping(ty, structDeclTy)
            } else {
                MultiTypeSubst()
            }
            for (member in structDecl.GetMemberDecls()) {
                if (member.TestAttr(Attribute.STATIC) || member.astKind != ASTKind.VAR_DECL) {
                    continue
                }
                if (let Some(memberTy) <- member.GetTy()) {
                    let instantiatedMemberTy = tm.GetBestInstantiatedTy(memberTy, typeMapping)
                    let memberResult = TypeCheckTypeCheckVArrayWithRefType(tm, instantiatedMemberTy, visited)
                    if (memberResult.hasReference) {
                        return memberResult
                    }
                }
            }
        }
    } else if (ty.IsTuple()) {
        for (arg in ty.typeArgs) {
            let tupleResult = TypeCheckTypeCheckVArrayWithRefType(tm, arg, visited)
            if (tupleResult.hasReference) {
                return tupleResult
            }
        }
    }
    return VArrayReferenceCheckResult()
}

public func TypeCheckTypeCheckVArrayType(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    varrayType: VArrayType
): Bool {
    let _ = tm
    if (let None <- varrayType.typeArgument) {
        varrayType.SetTy(TypeManager.GetInvalidTy())
        return false
    }
    let typeArg = varrayType.typeArgument.getOrThrow()
    if (!Ty.IsTyCorrect(typeArg.GetTy())) {
        return false
    }
    let typeArgTy = typeArg.GetTy().getOrThrow()
    let result = TypeCheckTypeCheckVArrayWithRefType(tm, typeArgTy)
    if (result.hasReference) {
        let builder = DiagnoseRefactor(diag,
            BasicDiagKindRefactor.sema_varray_arg_type_with_reftype,
            typeArg,
            arguments: [typeArgTy.String()])
        builder.AddMainHintArguments([result.reportType])
        builder.Emit()
        return false
    }
    return true
}

// C++ src/Sema/TypeCheckType.cpp:135-149 TypeCheckerImpl::IsGenericTypeWithTypeArgs.
public func IsGenericTypeWithTypeArgs(typeNode: Type): Bool {
    if (let Some(refType) <- (typeNode as RefType)) {
        if (refType.IsGenericThisType()) {
            return true
        }
    }
    if (let Some(target) <- typeNode.GetTarget()) {
        if (!HasSyntaxTypeArguments(typeNode)) {
            if (let Some(_) <- target.GetGeneric()) {
                return false
            }
        }
        return true
    }
    return true
}

// C++ src/Sema/TypeCheckType.cpp:151-163 TypeCheckerImpl::CheckTypeParametersForAliasRef.
public func CheckTypeParametersForAliasRef(
    diag: BasicDiagnosticEngine,
    refType: RefType,
    aliasDecl: TypeAliasDecl
): Bool {
    var expected: Int64 = 0
    if (let Some(generic) <- aliasDecl.generic) {
        expected = generic.typeParameters.size
    }
    let size = refType.GetTypeArgumentsOrNone().map({ args => args.size }) ?? 0
    if (size != expected) {
        let builder = DiagnoseRefactor(diag,
            BasicDiagKindRefactor.sema_generic_argument_no_match,
            refType,
            TypeCheckTypeRange(refType))
        builder.Emit()
        return false
    }
    return true
}

private func CheckRefExprCheckTyArgs(refType: RefType, _: Decl): Bool {
    return !refType.HasNonEmptyTypeArguments()
}

// C++ src/Sema/TypeCheckerImpl.h:1702-1723 SubstituteTypeArguments<Type>.
public func SubstituteTypeArguments(tm: TypeManager, typeArguments: ArrayList<Type>, sourceType: Type,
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
                tm.SubstituteTypeAliasInTy(newTy, needSubstituteGeneric: true, typeMapping: typeMapping)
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

// C++ src/Sema/TypeChecker.cpp:690-703 TypeCheckerImpl::SubstituteTypeArguments.
public func SubstituteTypeArguments(tm: TypeManager, tad: TypeAliasDecl, typeArguments: ArrayList<Type>,
    typeMapping: TypeSubst): Unit {
    if (!typeArguments.isEmpty() && typeArguments[0].TestAttr(Attribute.COMPILER_ADD)) {
        return
    }
    if (let Some(typeNode) <- tad.typeNode) {
        if (let Some(refType) <- (typeNode as RefType)) {
            SubstituteTypeArguments(tm, typeArguments, refType, typeMapping)
        }
        if (let Some(qualifiedType) <- (typeNode as QualifiedType)) {
            SubstituteTypeArguments(tm, typeArguments, qualifiedType, typeMapping)
        }
    }
}

// C++ src/Sema/TypeCheckType.cpp:165-177 TypeCheckerImpl::HandleAliasForRefType.
private func HandleAliasForRefType(diag: BasicDiagnosticEngine, tm: TypeManager, refType: RefType,
    target: Option<Decl>, typeArgs: ArrayList<Type>): Option<Decl> {
    if (let None <- target) {
        return target
    }
    if (let None <- (target.getOrThrow() as TypeAliasDecl)) {
        return target
    }
    let aliasDecl = (target.getOrThrow() as TypeAliasDecl).getOrThrow()
    if (let None <- aliasDecl.typeNode) {
        return target
    }
    if (!CheckTypeParametersForAliasRef(diag, refType, aliasDecl)) {
        return target
    }
    let innerTypeAliasTarget = GetLastTypeAliasTarget(aliasDecl)
    if (let Some(realTarget) <- UnwrapParenType(innerTypeAliasTarget.typeNode.getOrThrow()).GetTarget()) {
        let typeMapping = GenerateTypeMappingForTypeAliasUse(tm, aliasDecl, refType)
        SubstituteTypeArguments(tm, innerTypeAliasTarget, typeArgs, typeMapping)
        return Some(realTarget)
    }
    return target
}

// C++ src/Sema/TypeCheckType.cpp:195-224 TypeCheckerImpl::CheckRefTypeWithRealTarget.
private func CheckRefTypeWithRealTarget(diag: BasicDiagnosticEngine, tm: TypeManager,
    refType: RefType): Bool {
    let sourceArgs = refType.GetTypeArgumentsOrNone() ?? return true
    let target = refType.ref.target ?? return true
    let aliasTarget = target as TypeAliasDecl
    var needsPrivateArgs = aliasTarget.isSome()
    if (!needsPrivateArgs) {
        // Constraint diagnostics treat these syntax arguments as explicit.
        for (typeNode in sourceArgs) {
            if (typeNode.TestAttr(Attribute.COMPILER_ADD)) {
                needsPrivateArgs = true
                break
            }
        }
    }
    let typeArgs = if (needsPrivateArgs) {
        // Keep alias expansion and attribute cleanup private.
        let clonedArgs = ArrayList<Type>(sourceArgs.size)
        for (typeNode in sourceArgs) {
            let cloned = (ASTCloner.Clone(typeNode) as Type).getOrThrow()
            cloned.DisableAttr(Attribute.COMPILER_ADD)
            clonedArgs.add(cloned)
        }
        clonedArgs
    } else {
        sourceArgs
    }
    let realTarget = HandleAliasForRefType(diag, tm, refType, Some(target), typeArgs)
    if ((let None <- realTarget) || typeArgs.isEmpty()) {
        return true
    }
    if (let Some(alias) <- aliasTarget) {
        let unusedTys = GetUnusedTysInTypeAlias(alias)
        var idx: Int64 = 0
        while (idx < typeArgs.size) {
            let typeArgTy = typeArgs[idx].GetTy()
            if (let Some(argTy) <- typeArgTy) {
                var unused = false
                for (unusedTy in unusedTys) {
                    if (SameTy(argTy, unusedTy)) {
                        unused = true
                        break
                    }
                }
                if (unused) {
                    typeArgs.remove(at: idx)
                    continue
                }
            }
            idx++
        }
    }
    let checker = TypeCheckerImpl(typeManager: tm, diag: Some(diag))
    let matched = checker.CheckGenericDeclInstantiation(realTarget.getOrThrow(), typeArgs, refType)
    if (!matched) {
        refType.SetTy(TypeManager.GetInvalidTy())
    }
    return matched
}

internal func RestoreArkTSSupportType(ref: RefType): Option<Decl> {
    let decl = arktsSupportRefs.get(ref) ?? return None
    if (ref.ref.target.isNone()) {
        ref.ref.target = decl
        ref.ref.targets.clear()
        ref.ref.targets.add(decl)
        if (decl is PackageDecl) {
            ref.SetTy(TypeManager.GetInvalidTy())
        } else if (ref.GetTypeArgumentsOrNone()?.isEmpty() ?? true) {
            ref.SetTy(decl.GetTy().getOrThrow())
        }
    }
    return Some(decl)
}

// C++ src/Sema/TypeCheckType.cpp:226-269 TypeCheckerImpl::CheckRefType.
public func CheckRefType(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    refType: RefType,
    importManager!: Option<SemaImportManager> = None
): Bool {
    if (let Some(support) <- RestoreArkTSSupportType(refType) && support is PackageDecl) { return true }
    if (let None <- refType.ref.target) {
        return true
    }
    let target = refType.ref.target.getOrThrow()
    if (!TypeCheckTypeCheckAccessLegality(diag, tm, refType, target, clearTargetOnFail: true,
        importManager: importManager)) {
        return false
    }
    if (let Some(builtinDecl) <- (target as BuiltInDecl)) {
        if (builtinDecl.IsType(BuiltInType.CFUNC)) {
            TypeCheckTypeCheckCFuncRefType(diag, tm, refType)
            return true
        }
    }
    if (!IsGenericTypeWithTypeArgs(refType)) {
        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_generic_type_without_type_argument, refType).Emit()
        refType.SetTy(TypeManager.GetInvalidTy())
        return false
    }
    if (CheckRefExprCheckTyArgs(refType, target)) {
        return true
    }
    return CheckRefTypeWithRealTarget(diag, tm, refType)
}

private func TypeCheckTypeCheckCFuncRefType(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    refType: RefType
): Unit {
    let _ = tm
    let args = refType.GetTypeArgumentsOrNone() ?? return ()
    if (args.size != 1) {
        return
    }
    if (let Some(fn) <- refType.GetTy().flatMap({ t => t as FuncTy })) {
        CheckResolvedCFuncSignature(diag, args[0], fn)
    }
}

public func CheckResolvedCFuncSignature(diag: BasicDiagnosticEngine, argument: Type, fn: FuncTy): Unit {
    let syntax = UnwrapParenType(argument) as FuncType
    for (i in 0..fn.paramTys.size) {
        let site = if (let Some(ft) <- syntax) { ft.paramTypes[i] } else { argument }
        CheckCFuncParamType(diag, site, actual: fn.paramTys[i])
    }
    let ret = syntax.flatMap({ ft => ft.retType }) ?? argument
    let _ = TypeCheckTypeCheckCFuncReturnType(diag, ret, actual: fn.retTy)
}

public func TypeCheckTypeCheckQualifiedType(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    qualifiedType: QualifiedType,
    importManager!: Option<SemaImportManager> = None
): Bool {
    if (let None <- qualifiedType.target) {
        return true
    }
    var valid = true
    if (!TypeCheckTypeCheckAccessLegality(diag, tm, qualifiedType, qualifiedType.target.getOrThrow(),
        importManager: importManager)) {
        valid = false
    }
    if (!IsGenericTypeWithTypeArgs(qualifiedType)) {
        TypeCheckTypeEmitRefactor(diag, qualifiedType, BasicDiagKindRefactor.sema_generic_type_without_type_argument)
        qualifiedType.SetTarget(None)
        qualifiedType.SetTy(TypeManager.GetInvalidTy())
        return false
    }
    if (Ty.IsTyCorrect(qualifiedType.GetTy()) &&
        (let Some(args) <- qualifiedType.GetTypeArgumentsOrNone()) && !args.isEmpty()) {
        let checker = TypeCheckerImpl(typeManager: tm, diag: Some(diag))
        if (!checker.CheckGenericDeclInstantiation(
            qualifiedType.target.getOrThrow(), args, qualifiedType)) {
            qualifiedType.SetTy(TypeManager.GetInvalidTy())
            return false
        }
    }
    return valid
}

public func TypeCheckTypeCheckTupleType(diag: BasicDiagnosticEngine, tupleType: TupleType): Bool {
    for (fieldType in tupleType.fieldTypes) {
        if (let Some(fieldTy) <- fieldType.GetTy()) {
            if (Ty.IsCTypeConstraint(fieldTy)) {
                TypeCheckTypeEmitRefactor(diag, fieldType, BasicDiagKindRefactor.sema_invalid_tuple_field_ctype)
                return false
            }
        }
    }
    return true
}

public func TypeCheckTypeCheckFuncType(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    funcType: FuncType,
    importManager!: Option<SemaImportManager> = None
): Bool {
    var valid = true
    for (paramType in funcType.paramTypes) {
        if (!TypeCheckTypeCheckReferenceTypeLegality(diag, tm, paramType, importManager: importManager)) {
            valid = false
        }
    }
    if (let Some(retType) <- funcType.retType) {
        if (!TypeCheckTypeCheckReferenceTypeLegality(diag, tm, retType, importManager: importManager)) {
            valid = false
        }
        if (funcType.isC && Ty.IsTyCorrect(retType.GetTy())) {
            if (!TypeCheckTypeCheckCFuncReturnType(diag, retType)) {
                valid = false
            }
        }
    } else {
        valid = false
    }
    if (funcType.isC) {
        for (paramType in funcType.paramTypes) {
            if (let Some(paramTy) <- paramType.GetTy()) {
                CheckCFuncParamType(diag, paramType)
                if (paramTy.IsUnit() || !Ty.IsMetCType(paramTy)) {
                    valid = false
                }
            }
        }
    }
    return valid
}

public func TypeCheckTypeCheckCFuncReturnType(diag: BasicDiagnosticEngine, typeNode: Type,
    actual!: Option<Ty> = None): Bool {
    let ty = actual ?? (typeNode.GetTy() ?? return false)
    if (!Ty.IsTyCorrect(ty)) { return false }
    if (!Ty.IsMetCType(ty)) {
        let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_invalid_cfunc_return_type,
            typeNode)
        builder.AddNote("return type is " + ty.String())
        builder.Emit()
        return false
    }
    if (ty.HasGeneric()) {
        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_cfunc_type_cannot_be_generic, typeNode, "return").Emit()
        return false
    }
    if (let Some(_) <- (ty as VArrayTy)) {
        let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_varray_in_cfunc,
            typeNode)
        builder.Emit()
        return false
    }
    return true
}
