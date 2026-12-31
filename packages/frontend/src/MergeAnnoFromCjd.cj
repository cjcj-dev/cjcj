package cjcj::frontend

import cjcj::ast.*
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::utils.{CJC_ASSERT, STD_LIB_OPTION}
import cjcj::sema.TypeManager as CjdTypeManager
import cjcj::sema.{SameTy, GetTyFromASTDecl}
import std.collection.*

// Faithful port of C++ ExpandToAPILevel (Frontend/MergeAnnoFromCjd.cpp:27-60).
public func ExpandToAPILevel(invocation: MacroInvocation): Unit {
    let expandedDecl = invocation.decl.getOrThrow()
    for (anno in expandedDecl.annotations) {
        if (anno.identifier.Val() == "APILevel") {
            return
        }
    }
    let apilevelAnno = Annotation()
    apilevelAnno.identifier = SrcIdentifier("APILevel")
    var lastIdentifier = ""
    for (attr in invocation.attrs) {
        let kind = match (attr.kind) {
            case TokenKind.IDENTIFIER =>
                lastIdentifier = attr.Value()
                continue
            case TokenKind.STRING_LITERAL => LitConstKind.STRING
            case TokenKind.INTEGER_LITERAL => LitConstKind.INTEGER
            case TokenKind.BOOL_LITERAL => LitConstKind.BOOL
            case _ => continue
        }
        let value = CreateLitConstExpr(kind, attr.Value(), Ty.GetInitialTy())
        apilevelAnno.args.add(CreateFuncArg(value, lastIdentifier))
    }
    apilevelAnno.kind = AstAnnotationKind.CUSTOM
    expandedDecl.annotations.add(apilevelAnno)
}

// Resolve CJD spellings through the loaded package member tables. Those tables
// retain the original Decl for re-exports; neither a package alias nor an import
// alias changes that identity. Do not register the sidecar as a source package
// (that would replace the real import manager's per-file/source state).
func BindCjdTypeIdentities(source: Package, imports: ImportManager): Unit {
    let types = CjdTypeManager()
    let coreOption = imports.GetCoreDecl<EnumDecl>(STD_LIB_OPTION)
    for (file in source.files) {
        let scopes = ArrayList<Node>()
        let walker = Walker(file, visitPre: { node: Node =>
            scopes.add(node)
            VisitAction.WALK_CHILDREN
        }, visitPost: { node: Node =>
            if (let Some(typeNode) <- (node as Type)) {
                if (let Some(target) <- ResolveCjdTypeTarget(typeNode, file, source, imports, scopes)) {
                    typeNode.SetTarget(target)
                }
                if (let Some(thisType) <- (typeNode as ThisType)) {
                    var idx = scopes.size
                    while (idx > 0) {
                        idx--
                        if (let Some(owner) <- (scopes[idx] as ClassDecl)) {
                            if (let Some(target) <- ResolveCjdName(owner.identifier.Val(), file, source, imports)) {
                                if (let Some(actual) <- (target as ClassDecl)) {
                                    thisType.SetTy(types.GetClassThisTy(actual, []))
                                }
                            }
                            break
                        }
                    }
                } else if (let Some(semantic) <- CjdSemanticType(typeNode, types, coreOption: coreOption)) {
                    typeNode.SetTy(semantic)
                }
            }
            scopes.remove(at: scopes.size - 1)
            VisitAction.WALK_CHILDREN
        })
        walker.Walk()
    }
}

private func UniqueCjdTarget(decls: ArrayList<Decl>): Option<Decl> {
    var result: Option<Decl> = None
    for (decl in decls) {
        if (let Some(previous) <- result) {
            if (!refEq(previous, decl)) {
                return None
            }
        } else {
            result = decl
        }
    }
    return result
}

private func CjdPackageMember(packageName: String, name: String, imports: ImportManager): ArrayList<Decl> {
    if (let Some(pkg) <- imports.GetPackage(packageName)) {
        return imports.GetPackageMembersByName(pkg, name)
    }
    return ArrayList<Decl>()
}

private func ResolveCjdName(name: String, file: File, source: Package,
    imports: ImportManager): Option<Decl> {
    // A declaration in this package shadows imports.
    let local = CjdPackageMember(source.fullPackageName, name, imports)
    if (!local.isEmpty()) {
        return UniqueCjdTarget(local)
    }
    let candidates = ArrayList<Decl>()
    for (spec in file.imports) {
        if (spec.IsImportMulti()) {
            continue
        }
        let content = spec.content
        if (spec.IsImportAll()) {
            candidates.add(all: CjdPackageMember(content.GetPrefixPath(), name, imports))
            continue
        }
        let visibleName = if (spec.IsImportAlias()) { content.aliasName.Val() } else { content.identifier.Val() }
        if (visibleName != name) {
            continue
        }
        // Package imports and declaration imports have different producers.
        if (let Some(pkgDecl) <- imports.GetPackageDecl(content.GetImportedPackageName())) {
            candidates.add(pkgDecl)
        } else {
            candidates.add(all: CjdPackageMember(content.GetPrefixPath(), content.identifier.Val(), imports))
        }
    }
    if (candidates.isEmpty()) {
        candidates.add(all: CjdPackageMember("std.core", name, imports))
    }
    return UniqueCjdTarget(candidates)
}

private func CjdScopeGeneric(node: Node): Option<Generic> {
    match (node) {
        case body: FuncBody => body.generic
        case decl: Decl => decl.generic
        case _ => None
    }
}

private func ResolveCjdTypeTarget(typeNode: Type, file: File, source: Package,
    imports: ImportManager, scopes: ArrayList<Node>): Option<Decl> {
    if (let Some(refType) <- (typeNode as RefType)) {
        let name = refType.ref.identifier.Val()
        var idx = scopes.size
        while (idx > 0) {
            idx--
            if (let Some(generic) <- CjdScopeGeneric(scopes[idx])) {
                for (param in generic.typeParameters) {
                    if (param.identifier.Val() == name) {
                        return param
                    }
                }
            }
        }
        return ResolveCjdName(name, file, source, imports)
    }
    if (let Some(qualified) <- (typeNode as QualifiedType)) {
        let base = qualified.baseType ?? return None
        let target = ResolveCjdTypeTarget(base, file, source, imports, scopes) ?? return None
        if (let Some(pkgDecl) <- (target as PackageDecl)) {
            return UniqueCjdTarget(imports.GetPackageMembersByName(pkgDecl.srcPackage, qualified.field.Val()))
        }
        let members = ArrayList<Decl>()
        for (member in target.GetMemberDeclPtrs()) {
            if (member.identifier.Val() == qualified.field.Val()) {
                members.add(member)
            }
        }
        return UniqueCjdTarget(members)
    }
    return None
}

private func CjdVArraySize(varray: VArrayType): Option<Int64> {
    let constant = (varray.constantType ?? return None) as ConstantType ?? return None
    let literal = (constant.constantExpr ?? return None) as LitConstExpr ?? return None
    if (literal.kind != LitConstKind.INTEGER) { return None }
    // Match the Int64 range check in GetTyFromASTVArrayType for every literal base.
    let value = IntLiteral(literal.stringValue, TypeKind.TYPE_INT64)
    value.SetOutOfRange(CjdTypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64))
    if (value.IsOutOfRange()) { return None }
    return value.`Int64`()
}

private func CjdSemanticType(node: Type, types: CjdTypeManager,
    coreOption!: Option<EnumDecl> = None): Option<Ty> {
    if (let Some(primitive) <- (node as PrimitiveType)) {
        return PrimitiveTy(primitive.kind)
    }
    if (let Some(paren) <- (node as ParenType)) {
        return CjdSemanticType(paren.innerType ?? return None, types, coreOption: coreOption)
    }
    if (let Some(tuple) <- (node as TupleType)) {
        let fields = ArrayList<Ty>()
        for (field in tuple.fieldTypes) {
            fields.add(CjdSemanticType(field, types, coreOption: coreOption) ?? return None)
        }
        return types.GetTupleTy(fields.toArray())
    }
    if (let Some(function) <- (node as FuncType)) {
        let params = ArrayList<Ty>()
        for (param in function.paramTypes) {
            params.add(CjdSemanticType(param, types, coreOption: coreOption) ?? return None)
        }
        let result = CjdSemanticType(function.retType ?? return None, types, coreOption: coreOption) ?? return None
        return types.GetFunctionTy(params.toArray(), result)
    }
    if (let Some(option) <- (node as OptionType)) {
        // Binding uses the loaded std.core declaration, independent of lexical
        // imports/shadowing. Later comparisons reuse only that declaration and
        // reconvert components, whose generic parameters may have been paired.
        let decl = if (let Some(core) <- coreOption) { core } else {
            let bound = node.GetTy() ?? return None
            if (!bound.IsCoreOptionType()) { return None }
            (bound as EnumTy).getOrThrow().declPtr ?? return None
        }
        var result = CjdSemanticType(option.componentType ?? return None, types, coreOption: coreOption) ?? return None
        if (option.questNum == 0u64) { return None }
        for (_ in 0u64..option.questNum) {
            result = types.GetEnumTy(decl, typeArgs: [result])
        }
        return result
    }
    if (let Some(varray) <- (node as VArrayType)) {
        let element = CjdSemanticType(varray.typeArgument ?? return None, types, coreOption: coreOption) ?? return None
        return types.GetVArrayTy(element, CjdVArraySize(varray) ?? return None)
    }
    let target = node.GetTarget() ?? return None
    if (let Some(param) <- (target as GenericParamDecl)) {
        if (Ty.IsTyCorrect(param.GetTy())) {
            return param.GetTy()
        }
        let ty = types.GetGenericsTy(param)
        param.SetTy(ty)
        return ty
    }
    let args = ArrayList<Ty>()
    let arguments = if (let Some(refType) <- (node as RefType)) {
        refType.typeArguments
    } else if (let Some(qualified) <- (node as QualifiedType)) {
        qualified.typeArguments
    } else {
        return None
    }
    for (arg in arguments) {
        args.add(CjdSemanticType(arg, types, coreOption: coreOption) ?? return None)
    }
    if (let Some(alias) <- (target as TypeAliasDecl)) {
        let count = if (let Some(generic) <- alias.generic) { generic.typeParameters.size } else { 0 }
        if (count != args.size || alias.TestAttr(Attribute.IN_REFERENCE_CYCLE)) {
            return None
        }
        return types.SubstituteTypeAliasInTy(types.GetTypeAliasTy(alias, args.toArray()))
    }
    if (let Some(builtin) <- (target as BuiltInDecl)) {
        // Builtins are identified by the loaded declaration's kind. VArray's
        // size is carried by VArrayType and is handled above, never guessed.
        if (builtin.IsType(BuiltInType.VARRAY)) { return None }
        let count = if (builtin.IsType(BuiltInType.CSTRING)) { 0 } else { 1 }
        if (args.size != count) { return None }
        let result = GetTyFromASTDecl(types, builtin, args)
        return if (Ty.IsTyCorrect(result)) { Some(result) } else { None }
    }
    if (let Some(decl) <- (target as ClassDecl)) {
        return types.GetClassTy(decl, args.toArray())
    }
    if (let Some(decl) <- (target as StructDecl)) {
        return types.GetStructTy(decl, args.toArray())
    }
    if (let Some(decl) <- (target as InterfaceDecl)) {
        return types.GetInterfaceTy(decl, args.toArray())
    }
    if (let Some(decl) <- (target as EnumDecl)) {
        return types.GetEnumTy(decl, typeArgs: args.toArray())
    }
    return None
}

private func IsSameCjdNominal(left: Type, right: Ty): Bool {
    let target = left.GetTarget() ?? return false
    if (let Some(param) <- (target as GenericParamDecl)) {
        let ty = param.GetTy() ?? return false
        return Ty.IsTyCorrect(ty) && SameTy(ty, right)
    }
    let other = Ty.GetDeclPtrOfTy(Some(right)) ?? return false
    refEq(target, other)
}

private func IsSameTypeArguments(left: ArrayList<Type>, right: ArrayList<Ty>): Bool {
    if (left.size != right.size) { return false }
    for ((index, arg) in left.iterator().enumerate()) {
        if (!IsSameType(arg, right[index])) { return false }
    }
    true
}

// CJO loading can reconstruct a QualifiedType as RefType; the semantic type,
// not the reconstructed syntax kind, is the declaration's identity.
public func IsSameType(left: Type, right: Type): Bool {
    CJC_ASSERT(Ty.IsTyCorrect(right.GetTy()))
    return IsSameType(left, right.GetTy().getOrThrow())
}

// Faithful port of C++ IsSameType(Type, Ty) (Frontend/MergeAnnoFromCjd.cpp:128-234).
public func IsSameType(left: Type, rightTy: Ty): Bool {
    if (let Some(target) <- left.GetTarget() && target is TypeAliasDecl) {
        let expanded = CjdSemanticType(left, CjdTypeManager()) ?? return false
        return Ty.IsTyCorrect(expanded) && SameTy(expanded, rightTy)
    }
    match (left) {
        case _: ThisType =>
            let other = (rightTy as ClassThisTy) ?? return false
            let owner = Ty.GetDeclPtrOfTy(left.GetTy()) ?? return false
            let target = Ty.GetDeclPtrOfTy(Some(other)) ?? return false
            refEq(owner, target)
        case ref: RefType =>
            IsSameCjdNominal(ref, rightTy) && IsSameTypeArguments(ref.typeArguments, rightTy.typeArgs)
        case qualified: QualifiedType =>
            IsSameCjdNominal(qualified, rightTy) && IsSameTypeArguments(qualified.typeArguments, rightTy.typeArgs)
        case fn: FuncType =>
            let other = (rightTy as FuncTy) ?? return false
            rightTy.IsFunc() && IsSameTypeArguments(fn.paramTypes, other.paramTys) &&
                IsSameType(fn.retType.getOrThrow(), other.retTy)
        case tuple: TupleType =>
            rightTy.IsTuple() && IsSameTypeArguments(tuple.fieldTypes, rightTy.typeArgs)
        case option: OptionType =>
            if (option.questNum == 0u64) { return false }
            var component = rightTy
            for (_ in 0u64..option.questNum) {
                if (!component.IsCoreOptionType()) { return false }
                component = component.typeArgs[0]
            }
            IsSameType(option.componentType ?? return false, component)
        case array: VArrayType =>
            let other = (rightTy as VArrayTy) ?? return false
            rightTy.kind == TypeKind.TYPE_VARRAY && IsSameType(array.typeArgument.getOrThrow(), other.typeArgs[0]) &&
                (CjdVArraySize(array) ?? return false) == other.size
        case primitive: PrimitiveType =>
            let other = (rightTy as PrimitiveTy) ?? return false
            rightTy.IsPrimitive() && primitive.str == other.String()
        case paren: ParenType => IsSameType(paren.innerType ?? return false, rightTy)
        case _ => false
    }
}

// Faithful port of C++ IsSameGeneric (Frontend/MergeAnnoFromCjd.cpp:236-269).
public func IsSameGeneric(left: Generic, right: Generic): Bool {
    if (left.typeParameters.size != right.typeParameters.size) {
        return false
    }
    for ((index, param) in left.typeParameters.iterator().enumerate()) {
        let target = right.typeParameters[index]
        if (param.identifier.Val() != target.identifier.Val()) { return false }
        // Pair parameters before comparing their uses. The next candidate replaces a failed pairing.
        let targetTy = if (let Some(ty) <- target.GetTy() && Ty.IsTyCorrect(ty)) {
            ty
        } else {
            GenericsTy(target.identifier.Val(), target)
        }
        param.SetTy(targetTy)
    }
    let constraints = left.genericConstraints
    let others = right.genericConstraints
    if (constraints.isEmpty() != others.isEmpty() || constraints.size > others.size) { return false }
    for ((index, constraint) in constraints.iterator().enumerate()) {
        let other = others[index]
        if (!IsSameType(constraint.refType.getOrThrow(), other.refType.getOrThrow().GetTy().getOrThrow()) ||
            constraint.upperBounds.size != other.upperBounds.size) {
            return false
        }
        for ((i, bound) in constraint.upperBounds.iterator().enumerate()) {
            if (!IsSameType(bound, other.upperBounds[i].GetTy().getOrThrow())) { return false }
        }
    }
    true
}

private func SameOptionalGenerics(left: Option<Generic>, right: Option<Generic>): Bool {
    match ((left, right)) {
        case (None, None) => true
        case (Some(lhs), Some(rhs)) => IsSameGeneric(lhs, rhs)
        case _ => false
    }
}

private func ExpandApiLevelDecl(decl: Decl): Decl {
    let invocation = match (decl) {
        case param: MacroExpandParam => param.invocation
        case expanded: MacroExpandDecl => expanded.invocation
        case _ => return decl
    }
    if (invocation.macroCallDiagInfo.identifier != "APILevel") { return decl }
    ExpandToAPILevel(invocation)
    let result = invocation.decl.getOrThrow()
    CopyBasicInfo(decl, result.annotations[result.annotations.size - 1])
    result
}

public func IsSameFuncByIdentifier(leftBody: FuncBody, rightBody: FuncBody): Bool {
    if (!SameOptionalGenerics(leftBody.generic, rightBody.generic)) { return false }
    let left = leftBody.paramLists[0].params
    let right = rightBody.paramLists[0].params
    if (left.size != right.size) { return false }
    for ((index, param) in left.iterator().enumerate()) {
        let expanded = (ExpandApiLevelDecl(param) as FuncParam).getOrThrow()
        let other = right[index]
        if (expanded.identifier.Val() != other.identifier.Val() ||
            !IsSameType(expanded.typeNode.getOrThrow(), other.GetTy().getOrThrow())) {
            return false
        }
    }
    let ty = rightBody.GetTy().getOrThrow()
    CJC_ASSERT(ty.IsFunc())
    let fn = (ty as FuncTy).getOrThrow()
    if (let Some(ret) <- leftBody.retType) { IsSameType(ret, fn.retTy) } else { true }
}

// Faithful port of C++ ColllectPattern (Frontend/MergeAnnoFromCjd.cpp:307-344).
public func ColllectPattern(pattern: Pattern, topDeclMapping: HashMap<Decl, Option<Decl>>,
    annos: ArrayList<Annotation>): Unit {
    match (pattern) {
        case varPattern: VarPattern =>
            let varDecl = varPattern.varDecl.getOrThrow()
            for (anno in annos) {
                varDecl.annotations.add((ASTCloner.Clone(anno) as Annotation).getOrThrow())
            }
            topDeclMapping.add(varDecl, None)
        case tuplePattern: TuplePattern =>
            for (child in tuplePattern.patterns) {
                ColllectPattern(child, topDeclMapping, annos)
            }
        case enumPattern: EnumPattern =>
            for (child in enumPattern.patterns) {
                ColllectPattern(child, topDeclMapping, annos)
            }
        case varOrEnumPattern: VarOrEnumPattern =>
            ColllectPattern(varOrEnumPattern.pattern.getOrThrow(), topDeclMapping, annos)
        case _ => ()
    }
}

// Faithful port of C++ IsSameDeclByIdentifier (Frontend/MergeAnnoFromCjd.cpp:346-419).
public func IsSameDeclByIdentifier(left: Decl, right: Decl): Bool {
    let leftIdentifier = if (left.astKind == ASTKind.PRIMARY_CTOR_DECL) { "init" } else { left.identifier.Val() }
    let leftKind = if (left.astKind == ASTKind.PRIMARY_CTOR_DECL) { ASTKind.FUNC_DECL } else { left.astKind }
    if (leftIdentifier != right.identifier.Val() || leftKind != right.astKind ||
        !SameOptionalGenerics(left.generic, right.generic)) {
        return false
    }
    match (left.astKind) {
        case ASTKind.FUNC_DECL | ASTKind.PRIMARY_CTOR_DECL =>
            let body = if (let Some(ctor) <- (left as PrimaryCtorDecl)) {
                ctor.funcBody
            } else {
                (left as FuncDecl).getOrThrow().funcBody
            }
            let other = (right as FuncDecl).getOrThrow()
            IsSameFuncByIdentifier(body.getOrThrow(), other.funcBody.getOrThrow())
        case ASTKind.EXTEND_DECL =>
            let lhs = (left as ExtendDecl).getOrThrow()
            let rhs = (right as ExtendDecl).getOrThrow()
            if (!IsSameType(lhs.extendedType.getOrThrow(), rhs.extendedType.getOrThrow()) ||
                lhs.inheritedTypes.size != rhs.inheritedTypes.size) { return false }
            for ((index, inherited) in lhs.inheritedTypes.iterator().enumerate()) {
                if (!IsSameType(inherited, rhs.inheritedTypes[index])) { return false }
            }
            true
        case ASTKind.MACRO_EXPAND_DECL =>
            let lhs = (left as MacroExpandDecl).getOrThrow().invocation.macroCallDiagInfo
            let rhs = (right as MacroExpandDecl).getOrThrow().invocation.macroCallDiagInfo
            lhs.fullName == rhs.fullName && lhs.identifier == rhs.identifier
        case ASTKind.VAR_DECL | ASTKind.PROP_DECL =>
            let lhs = (left as VarDecl).getOrThrow()
            let rhs = (right as VarDecl).getOrThrow()
            if (let Some(ty) <- lhs.typeNode) { IsSameType(ty, rhs.GetTy().getOrThrow()) } else { true }
        case _ => true
    }
}

private func MoveCustomAnnotations(source: Decl, target: Decl): Unit {
    for (annotation in source.annotations where annotation.kind == AstAnnotationKind.CUSTOM) {
        target.annotations.add(annotation)
    }
    source.annotations.clear()
}

private func FindUnmatchedDecl(mapping: HashMap<Decl, Option<Decl>>, target: Decl): Option<Decl> {
    for ((source, paired) in mapping) {
        if (let None <- paired && IsSameDeclByIdentifier(source, target)) { return Some(source) }
    }
    None
}

private func MergeMatchingDecl(mapping: HashMap<Decl, Option<Decl>>, target: Decl): Unit {
    let source = FindUnmatchedDecl(mapping, target) ?? return ()
    mapping[source] = Some(target)
    MoveCustomAnnotations(source, target)
}

public func MergeTopLevelDecl(target: Package, source: Package,
    topDeclMapping: HashMap<Decl, Option<Decl>>): Unit {
    IterateToplevelDecls(source, { decl: Decl =>
        let expanded = ExpandApiLevelDecl(decl)
        if (expanded.astKind == ASTKind.MAIN_DECL) { return }
        if (let Some(pattern) <- (expanded as VarWithPatternDecl)) {
            ColllectPattern(pattern.irrefutablePattern.getOrThrow(), topDeclMapping, pattern.annotations)
        } else {
            topDeclMapping[expanded] = None
        }
    })
    IterateToplevelDecls(target, { decl: Decl =>
        if (decl.astKind != ASTKind.BUILTIN_DECL && decl.IsExportedDecl()) {
            MergeMatchingDecl(topDeclMapping, decl)
        }
    })
}

public func MergeMemberDecl(declPair: (Decl, Decl)): Unit {
    let memberMapping = HashMap<Decl, Option<Decl>>()
    for (member in declPair[0].GetMemberDeclPtrs()) {
        memberMapping[ExpandApiLevelDecl(member)] = None
    }
    for (member in declPair[1].GetMemberDeclPtrs()) {
        MergeMatchingDecl(memberMapping, member)
    }
    for ((source, paired) in memberMapping) {
        let target = paired ?? continue
        if (!source.IsFunc()) { continue }
        let sourceParams = (source as FuncDecl).getOrThrow().funcBody.getOrThrow().paramLists[0].params
        let targetParams = (target as FuncDecl).getOrThrow().funcBody.getOrThrow().paramLists[0].params
        for ((index, param) in sourceParams.iterator().enumerate()) {
            MoveCustomAnnotations(ExpandApiLevelDecl(param), targetParams[index])
        }
    }
}

// Faithful port of C++ MergeCusAnno (Frontend/MergeAnnoFromCjd.cpp:533-545).
public func MergeCusAnno(target: Package, source: Package): Unit {
    let topDeclMapping = HashMap<Decl, Option<Decl>>()
    MergeTopLevelDecl(target, source, topDeclMapping)
    for ((sourceDecl, targetDecl) in topDeclMapping) {
        if (let Some(targetDeclValue) <- targetDecl) {
            MergeMemberDecl((sourceDecl, targetDeclValue))
        }
    }
}
