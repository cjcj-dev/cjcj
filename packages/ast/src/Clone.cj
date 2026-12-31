package cjcj::ast

import std.collection.*
import std.sync.AtomicInt64

public func DefaultVisitFunc(source: Node, target: Node): Unit {
    let _ = source
    let _ = target
}

public func SetIsClonedSourceCode(source: Node, target: Node): Unit {
    let _ = source
    target.EnableAttr(Attribute.IS_CLONED_SOURCE_CODE)
}

func cloneIdentifier(source: Identifier): Identifier {
    return Identifier(source)
}

func cloneSrcIdentifier(source: SrcIdentifier): SrcIdentifier {
    return SrcIdentifier(source)
}

private func cloneComment(source: Comment): Comment {
    return Comment(source.style, source.kind, source.info)
}

private func cloneCommentGroup(source: CommentGroup): CommentGroup {
    let target = CommentGroup()
    for (comment in source.cms) {
        target.cms.add(cloneComment(comment))
    }
    return target
}

func CloneCommentGroups(source: CommentGroups): CommentGroups {
    let target = CommentGroups()
    for (group in source.leadingComments) {
        target.leadingComments.add(cloneCommentGroup(group))
    }
    for (group in source.innerComments) {
        target.innerComments.add(cloneCommentGroup(group))
    }
    for (group in source.trailingComments) {
        target.trailingComments.add(cloneCommentGroup(group))
    }
    return target
}

public func CopyBasicInfo(source: Node, target: Node): Unit {
    RequirePrivateBodySyntax(target)
    target.begin = source.begin
    target.end = source.end
    target.curMacroCall = source.curMacroCall
    target.isInMacroCall = source.isInMacroCall
    target.CopyCommentsFrom(source)
    CopyNodeScopeInfo(target, source)
}

// This function should be called in each node which inherit Node directly (the AST clone path).
// Unlike CopyBasicInfo it also carries the sema type and attributes, mirroring C++ AST/Clone.cpp:86-95
// CopyNodeField (private to the cloner).
func CopyNodeField(source: Node, target: Node): Unit {
    target.begin = source.begin
    target.end = source.end
    if (let Some(ty) <- source.GetTy()) { target.SetTy(ty) }
    target.resolvedMode = source.resolvedMode
    if ((let Some(fromExpr) <- (source as Expr)) && (let Some(toExpr) <- (target as Expr))) {
        toExpr.expectedLocalMode = fromExpr.expectedLocalMode
    }
    target.curMacroCall = source.curMacroCall
    target.isInMacroCall = source.isInMacroCall
    target.CopyCommentsFrom(source)
    CopyNodeScopeInfo(target, source)
    target.CloneAttrs(source)
}

public func CloneMacroInvocation(source: MacroInvocation): MacroInvocation {
    let target = MacroInvocation()
    target.macroCallDiagInfo.fullName = source.macroCallDiagInfo.fullName
    for (pos in source.fullNameDotPos) { target.fullNameDotPos.add(pos) }
    target.macroCallDiagInfo.identifier = source.macroCallDiagInfo.identifier
    target.macroCallDiagInfo.identifierPos = source.macroCallDiagInfo.identifierPos
    target.leftSquarePos = source.leftSquarePos
    for (token in source.attrs) { target.attrs.add(token) }
    target.rightSquarePos = source.rightSquarePos
    target.leftParenPos = source.leftParenPos
    for (token in source.args) { target.args.add(token) }
    target.rightParenPos = source.rightParenPos
    for (token in source.newTokens) { target.newTokens.add(token) }
    target.newTokensStr = source.newTokensStr
    target.isFuncParam = source.isFuncParam
    target.outerDeclIdent = source.outerDeclIdent
    target.parent = source.parent
    target.scopeKind = source.scopeKind
    target.exprKind = source.exprKind
    return target
}

public func CloneGeneric(source: Generic): Generic {
    return CloneGeneric(source, DefaultVisitFunc)
}

public func CloneGeneric(source: Generic, visitFunc: (Node, Node) -> Unit): Generic {
    let target = Generic()
    for (typeParameter in source.typeParameters) {
        if (let Some(cloned) <- (ASTCloner.Clone(typeParameter, visitFunc) as GenericParamDecl)) {
            target.typeParameters.add(cloned)
        }
    }
    for (genericConstraint in source.genericConstraints) {
        if (let Some(cloned) <- (ASTCloner.Clone(genericConstraint, visitFunc) as GenericConstraint)) {
            target.genericConstraints.add(cloned)
        }
    }
    target.leftAnglePos = source.leftAnglePos
    target.rightAnglePos = source.rightAnglePos
    return target
}

public class ASTCloner {
    private static let cloneCount = AtomicInt64(0)

    public static func GetCloneCount(): Int64 { return cloneCount.load() }

    let targetAddr2targetAddr: ArrayList<(Node, (Node) -> Unit)> = ArrayList<(Node, (Node) -> Unit)>()
    let source2cloned: HashMap<Node, Node> = HashMap<Node, Node>()

    public init() {}

    public static func Clone(node: Node): Node {
        return Clone(node, DefaultVisitFunc)
    }

    // A body worker reads source facts through its overlay. Its visitor may edit the clone.
    public static func Clone(node: Node, visitFunc: (Node, Node) -> Unit): Node {
        RequireClonableBodyNode(node)
        cloneCount.fetchAdd(1)
        return ASTCloner().CloneWithRearrange(node, visitFunc)
    }

    static func RequireClonableBodyNode(node: Node): Unit {
        if ((let Some(results) <- CurrentBodyResults()) && !results.IsFresh(node) && IsTopLevelBodyRoot(node)) {
            throw BodySemaCloneException()
        }
    }

    private static func IsTopLevelBodyRoot(node: Node): Bool {
        return match (node) {
            case decl: FuncDecl => decl.ownerFunc.isNone() && decl.funcBody.isSome()
            case body: FuncBody => body.outerFunc.isNone() &&
                (body.funcDecl.map({ decl => decl.ownerFunc.isNone() }) ?? false)
            case _ => false
        }
    }
}

extend ASTCloner {
    // Resolve back-references after visiting the whole tree. External targets stay unchanged.
    private func TargetAddrMapInsert<T>(from: Option<T>, target: (T) -> Unit): Unit where T <: Node {
        if (let Some(value) <- from) {
            targetAddr2targetAddr.add((value, { cloned: Node =>
                target((cloned as T) ?? throw IllegalStateException("Incompatible AST clone target"))
            }))
        }
    }

    func CloneNode(node: Node, visitFunc: (Node, Node) -> Unit): Node {
        RequireClonableBodyNode(node)
        let target: Node = match (node) {
            case ty: Type => CloneType(ty, visitFunc)
            case expr: Expr =>
                let cloned = CloneExpr(expr, visitFunc)
                if (cloned.astKind != ASTKind.INVALID_EXPR) { return cloned }
                cloned
            case decl: Decl => CloneDecl(decl, visitFunc)
            case pattern: Pattern => ClonePattern(pattern, visitFunc)
            case body: ClassBody => CloneClassBody(body, visitFunc)
            case body: StructBody => CloneStructBody(body, visitFunc)
            case body: InterfaceBody => CloneInterfaceBody(body, visitFunc)
            case constraint: GenericConstraint => CloneGenericConstraint(constraint, visitFunc)
            case body: FuncBody => CloneFuncBody(body, visitFunc)
            case params: FuncParamList => CloneFuncParamList(params, visitFunc)
            case arg: FuncArg =>
                if (let Some(cloned) <- source2cloned.get(arg)) { return cloned }
                let clonedArg = CloneFuncArg(arg, visitFunc)
                source2cloned[arg] = clonedArg
                clonedArg
            case arm: MatchCase => CloneMatchCase(arm, visitFunc)
            case arm: MatchCaseOther => CloneMatchCaseOther(arm, visitFunc)
            case anno: Annotation => CloneAnnotation(anno, visitFunc)
            case spec: ImportSpec => CloneImportSpec(spec, visitFunc)
            case _ =>
                let cloned = makeNode(node)
                CopyNodeField(node, cloned)
                copyCommon(node, cloned, visitFunc)
                copySpecific(node, cloned, visitFunc)
                cloned
        }
        visitFunc(node, target)
        target.EnableAttr(Attribute.COMPILER_ADD)
        return target
    }

    private static func IsThisMember(member: MemberAccess): Bool {
        let base = member.baseExpr ?? return false
        let refExpr = (base as RefExpr) ?? return false
        return refExpr.isThis
    }

    private func CollectReferences(from: Node, target: Node): Unit {
        match ((from, target)) {
            case (sourceDecl: Decl, targetDecl: Decl) =>
                source2cloned[sourceDecl] = targetDecl
                TargetAddrMapInsert(sourceDecl.outerDecl, { value: Decl => targetDecl.outerDecl = value })
                TargetAddrMapInsert(sourceDecl.genericDecl, { value: Decl => targetDecl.genericDecl = value })
            case (sourceExpr: Expr, targetExpr: Expr) =>
                source2cloned[sourceExpr] = targetExpr
                TargetAddrMapInsert(sourceExpr.sourceExpr, { value: Expr => targetExpr.sourceExpr = value })
                TargetAddrMapInsert(sourceExpr.mapExpr, { value: Expr => targetExpr.mapExpr = value })
            case (sourceBody: FuncBody, targetBody: FuncBody) =>
                source2cloned[sourceBody] = targetBody
                TargetAddrMapInsert(sourceBody.funcDecl, { value: FuncDecl => targetBody.funcDecl = value })
                TargetAddrMapInsert(sourceBody.outerFunc, { value: FuncBody => targetBody.outerFunc = value })
                TargetAddrMapInsert(sourceBody.parentClassLike,
                    { value: ClassLikeDecl => targetBody.parentClassLike = value })
                TargetAddrMapInsert(sourceBody.parentStruct, { value: StructDecl => targetBody.parentStruct = value })
                TargetAddrMapInsert(sourceBody.parentEnum, { value: EnumDecl => targetBody.parentEnum = value })
            case (sourcePattern: Pattern, targetPattern: Pattern) =>
                source2cloned[sourcePattern] = targetPattern
                TargetAddrMapInsert(sourcePattern.ctxExpr, { value: Expr => targetPattern.ctxExpr = value })
            case _ => ()
        }
        match ((from, target)) {
            case (sourceRefExpr: RefExpr, targetRefExpr: RefExpr) =>
                TargetAddrMapInsert(sourceRefExpr.ref.target, { value: Decl => targetRefExpr.ref.target = value })
                TargetAddrMapInsert(sourceRefExpr.callOrPattern,
                    { value: Node => targetRefExpr.callOrPattern = value })
            case (sourceArrayExpr: ArrayExpr, targetArrayExpr: ArrayExpr) =>
                TargetAddrMapInsert(sourceArrayExpr.initFunc,
                    { value: FuncDecl => targetArrayExpr.initFunc = value })
            case (sourceArrayLit: ArrayLit, targetArrayLit: ArrayLit) =>
                TargetAddrMapInsert(sourceArrayLit.initFunc, { value: FuncDecl => targetArrayLit.initFunc = value })
            case (sourceMember: MemberAccess, targetMember: MemberAccess) =>
                if (IsThisMember(sourceMember)) {
                    TargetAddrMapInsert(sourceMember.target, { value: Decl => targetMember.target = value })
                    TargetAddrMapInsert(sourceMember.callOrPattern,
                        { value: Node => targetMember.callOrPattern = value })
                    if (let Some(targets) <- sourceMember.GetTargetsOrNone()) {
                        for (idx in 0..targets.size) {
                            TargetAddrMapInsert(targets[idx],
                                { value: FuncDecl => targetMember.targets[idx] = Some(value) })
                        }
                    }
                }
            case (sourceForIn: ForInExpr, targetForIn: ForInExpr) =>
                TargetAddrMapInsert(sourceForIn.patternInDesugarExpr,
                    { value: Pattern => targetForIn.patternInDesugarExpr = value })
            case (sourceCall: CallExpr, targetCall: CallExpr) =>
                if (let Some(base) <- sourceCall.baseFunc && let Some(member) <- (base as MemberAccess) &&
                    !IsThisMember(member)) { return }
                TargetAddrMapInsert(sourceCall.resolvedFunction,
                    { value: FuncDecl => targetCall.resolvedFunction = value })
            case (sourceReturn: ReturnExpr, targetReturn: ReturnExpr) =>
                TargetAddrMapInsert(sourceReturn.refFuncBody,
                    { value: FuncBody => targetReturn.refFuncBody = value })
            case (sourceJump: JumpExpr, targetJump: JumpExpr) =>
                TargetAddrMapInsert(sourceJump.refLoop, { value: Expr => targetJump.refLoop = value })
            case (sourceRefType: RefType, targetRefType: RefType) =>
                TargetAddrMapInsert(sourceRefType.ref.target, { value: Decl => targetRefType.ref.target = value })
            case (sourceQualified: QualifiedType, targetQualified: QualifiedType) =>
                TargetAddrMapInsert(sourceQualified.target, { value: Decl => targetQualified.target = value })
            case (sourceFuncDecl: FuncDecl, targetFuncDecl: FuncDecl) =>
                TargetAddrMapInsert(sourceFuncDecl.ownerFunc,
                    { value: FuncDecl => targetFuncDecl.ownerFunc = value })
                TargetAddrMapInsert(sourceFuncDecl.propDecl, { value: PropDecl => targetFuncDecl.propDecl = value })
            case (sourceVarDecl: VarDecl, targetVarDecl: VarDecl) =>
                if (sourceVarDecl.astKind != ASTKind.VAR_DECL) { return }
                TargetAddrMapInsert(sourceVarDecl.parentPattern,
                    { value: Pattern => targetVarDecl.parentPattern = value })
            case _ => ()
        }
    }

    func CloneWithRearrange(node: Node, visitFunc: (Node, Node) -> Unit): Node {
        let collectMap = { from: Node, target: Node =>
            CollectReferences(from, target)
            visitFunc(from, target)
        }
        let targetNode = CloneNode(node, collectMap)
        for ((source, targetAddr) in targetAddr2targetAddr) {
            if (let Some(cloned) <- source2cloned.get(source)) {
                targetAddr(cloned)
            }
        }
        return targetNode
    }

    func cloneType(node: Option<Type>, visitFunc: (Node, Node) -> Unit): Option<Type> {
        if (let Some(value) <- node) {
            return CloneNode(value, visitFunc) as Type
        }
        return None
    }

    func clonePattern(node: Option<Pattern>, visitFunc: (Node, Node) -> Unit): Option<Pattern> {
        if (let Some(value) <- node) {
            return CloneNode(value, visitFunc) as Pattern
        }
        return None
    }

    func cloneBlock(node: Option<Block>, visitFunc: (Node, Node) -> Unit): Option<Block> {
        if (let Some(value) <- node) {
            return CloneNode(value, visitFunc) as Block
        }
        return None
    }

    func CloneFuncArg(source: FuncArg, visitFunc: (Node, Node) -> Unit): FuncArg {
        let target = FuncArg()
        CopyNodeField(source, target)
        copySpecific(source, target, visitFunc)
        target.EnableAttr(Attribute.COMPILER_ADD)
        return target
    }

    private func CloneAnnotation(source: Annotation, visitFunc: (Node, Node) -> Unit): Annotation {
        let target = Annotation()
        CopyNodeField(source, target)
        copySpecific(source, target, visitFunc)
        return target
    }

    private func CloneImportSpec(source: ImportSpec, visitFunc: (Node, Node) -> Unit): ImportSpec {
        let target = ImportSpec()
        CopyNodeField(source, target)
        copySpecific(source, target, visitFunc)
        return target
    }

    private func CloneMatchCase(source: MatchCase, visitFunc: (Node, Node) -> Unit): MatchCase {
        let target = MatchCase()
        CopyNodeField(source, target)
        copySpecific(source, target, visitFunc)
        target.EnableAttr(Attribute.COMPILER_ADD)
        return target
    }

    private func CloneMatchCaseOther(
        source: MatchCaseOther, visitFunc: (Node, Node) -> Unit): MatchCaseOther {
        let target = MatchCaseOther()
        CopyNodeField(source, target)
        copySpecific(source, target, visitFunc)
        target.EnableAttr(Attribute.COMPILER_ADD)
        return target
    }

    private static func makeNode(node: Node): Node {
        return match (node.astKind) {
            case ASTKind.FEATURE_ID => FeatureId()
            case ASTKind.FEATURES_SET => FeaturesSet()
            case ASTKind.FEATURES_DIRECTIVE => FeaturesDirective()
            case ASTKind.IMPORT_CONTENT => ImportContent()
            case ASTKind.PACKAGE_SPEC => PackageSpec()
            case ASTKind.FILE => File()
            case ASTKind.PACKAGE => Package()
            case ASTKind.MODIFIER => Modifier()
            case ASTKind.DUMMY_BODY => DummyBody()
            case ASTKind.GENERIC => Generic()
            case _ => InvalidExpr()
        }
    }

    func copyCommon(source: Node, target: Node, visitFunc: (Node, Node) -> Unit): Unit {
        if (let Some(sourceDecl) <- (source as Decl)) {
            if (let Some(targetDecl) <- (target as Decl)) {
                if (let Some(modifiers) <- sourceDecl.GetModifiersOrNone()) {
                    for (modifier in modifiers) {
                        if (let Some(cloned) <- (CloneNode(modifier, visitFunc) as Modifier)) { targetDecl.modifiers.add(cloned) }
                    }
                }
                if (let Some(annotations) <- sourceDecl.GetAnnotationsOrNone()) {
                    for (annotation in annotations) {
                        if (let Some(cloned) <- (CloneNode(annotation, visitFunc) as Annotation)) { targetDecl.annotations.add(cloned) }
                    }
                }
                if (let Some(array) <- sourceDecl.annotationsArray) {
                    targetDecl.annotationsArray = CloneNode(array, visitFunc) as ArrayLit
                }
                targetDecl.identifier = cloneSrcIdentifier(sourceDecl.identifier)
                targetDecl.generic = if (let Some(generic) <- sourceDecl.generic) {
                    CloneGeneric(generic, visitFunc)
                } else {
                    None
                }
                targetDecl.identifierForLsp = sourceDecl.identifierForLsp
                targetDecl.keywordPos = sourceDecl.keywordPos
                if (let Some(hash) <- sourceDecl.GetHashOrNone()) {
                    targetDecl.CopyHashFrom(hash)
                }
                targetDecl.toBeCompiled = sourceDecl.toBeCompiled
                targetDecl.moduleName = sourceDecl.moduleName
                targetDecl.fullPackageName = sourceDecl.fullPackageName
                targetDecl.outerDecl = sourceDecl.outerDecl
                targetDecl.genericDecl = sourceDecl.genericDecl
                targetDecl.linkage = sourceDecl.linkage
                targetDecl.doNotExport = sourceDecl.doNotExport
                targetDecl.isUsedImports = sourceDecl.isUsedImports
                targetDecl.specificImplementation = sourceDecl.specificImplementation
                if (let Some(dependencies) <- sourceDecl.GetDependenciesOrNone()) {
                    for (dependency in dependencies) { targetDecl.dependencies.add(dependency) }
                }
                targetDecl.checkFlag = sourceDecl.checkFlag
                targetDecl.captureIndex = sourceDecl.captureIndex
            }
        }

        if (let Some(sourcePattern) <- (source as Pattern)) {
            if (let Some(targetPattern) <- (target as Pattern)) {
                targetPattern.ctxExpr = sourcePattern.ctxExpr
            }
        }
    }

    // CloneNode dispatches Expr and Type directly. Only their auxiliary nodes reach this fallback.
    func copySpecific(source: Node, target: Node, visitFunc: (Node, Node) -> Unit): Unit {
        copyImportAndPackage(source, target, visitFunc)
        copyDecl(source, target, visitFunc)
        copyPattern(source, target, visitFunc)
        copyGeneric(source, target, visitFunc)
        copyExpressionChildren(source, target, visitFunc)
        copyMacro(source, target, visitFunc)
    }

    private func copyImportAndPackage(source: Node, target: Node, visitFunc: (Node, Node) -> Unit): Unit {
        if (let Some(src) <- (source as FeatureId)) {
            if (let Some(dst) <- (target as FeatureId)) {
                for (id in src.identifiers) { dst.identifiers.add(cloneIdentifier(id)) }
                for (pos in src.dotPoses) { dst.dotPoses.add(pos) }
            }
        }
        if (let Some(src) <- (source as FeaturesSet)) {
            if (let Some(dst) <- (target as FeaturesSet)) {
                dst.lCurlPos = src.lCurlPos
                for (item in src.content) { if (let Some(cloned) <- (CloneNode(item, visitFunc) as FeatureId)) { dst.content.add(cloned) } }
                for (pos in src.commaPoses) { dst.commaPoses.add(pos) }
                dst.rCurlPos = src.rCurlPos
            }
        }
        if (let Some(src) <- (source as FeaturesDirective)) {
            if (let Some(dst) <- (target as FeaturesDirective)) {
                for (annotation in src.annotations) { if (let Some(cloned) <- (CloneNode(annotation, visitFunc) as Annotation)) { dst.annotations.add(cloned) } }
                dst.featuresSet = if (let Some(set) <- src.featuresSet) { CloneNode(set, visitFunc) as FeaturesSet } else { None }
                dst.featuresPos = src.featuresPos
            }
        }
        if (let Some(src) <- (source as ImportContent)) {
            if (let Some(dst) <- (target as ImportContent)) {
                dst.kind = src.kind
                dst.hasDoubleColon = src.hasDoubleColon
                for (path in src.prefixPaths) { dst.prefixPaths.add(path) }
                for (pos in src.prefixPoses) { dst.prefixPoses.add(pos) }
                for (pos in src.prefixDotPoses) { dst.prefixDotPoses.add(pos) }
                dst.identifier = cloneIdentifier(src.identifier)
                dst.asPos = src.asPos
                dst.aliasName = cloneIdentifier(src.aliasName)
                dst.leftCurlPos = src.leftCurlPos
                for (item in src.items) { if (let Some(cloned) <- (CloneNode(item, visitFunc) as ImportContent)) { dst.items.add(cloned) } }
                for (pos in src.commaPoses) { dst.commaPoses.add(pos) }
                dst.rightCurlPos = src.rightCurlPos
                dst.isDecl = src.isDecl
            }
        }
        if (let Some(src) <- (source as ImportSpec)) {
            if (let Some(dst) <- (target as ImportSpec)) {
                dst.modifier = if (let Some(modifier) <- src.modifier) { CloneNode(modifier, visitFunc) as Modifier } else { None }
                dst.importPos = src.importPos
                if (let Some(content) <- (CloneNode(src.content, visitFunc) as ImportContent)) { dst.content = content }
                for (annotation in src.annotations) { if (let Some(cloned) <- (CloneNode(annotation, visitFunc) as Annotation)) { dst.annotations.add(cloned) } }
                dst.withImplicitExport = src.withImplicitExport
                dst.isCompilerInjectedImport = src.isCompilerInjectedImport
                dst.hidesFromNameLookup = src.hidesFromNameLookup
                dst.implicitDependencyPackage = src.implicitDependencyPackage
            }
        }
        if (let Some(src) <- (source as PackageSpec)) {
            if (let Some(dst) <- (target as PackageSpec)) {
                dst.modifier = if (let Some(modifier) <- src.modifier) { CloneNode(modifier, visitFunc) as Modifier } else { None }
                dst.macroPos = src.macroPos
                dst.packagePos = src.packagePos
                dst.hasDoubleColon = src.hasDoubleColon
                for (path in src.prefixPaths) { dst.prefixPaths.add(path) }
                for (pos in src.prefixPoses) { dst.prefixPoses.add(pos) }
                for (pos in src.prefixDotPoses) { dst.prefixDotPoses.add(pos) }
                dst.packageName = cloneIdentifier(src.packageName)
                dst.hasMacro = src.hasMacro
                dst.hasSpecific = src.hasSpecific
                dst.hasCommon = src.hasCommon
            }
        }
        if (let Some(src) <- (source as File)) {
            if (let Some(dst) <- (target as File)) {
                dst.fileName = src.fileName
                dst.filePath = src.filePath
                dst.fileHash = src.fileHash
                dst.feature = if (let Some(feature) <- src.feature) { CloneNode(feature, visitFunc) as FeaturesDirective } else { None }
                dst.packageSpec = if (let Some(pkgSpec) <- src.packageSpec) { CloneNode(pkgSpec, visitFunc) as PackageSpec } else { None }
                for (importSpec in src.imports) { if (let Some(cloned) <- (CloneNode(importSpec, visitFunc) as ImportSpec)) { dst.imports.add(cloned) } }
                for (decl in src.decls) { if (let Some(cloned) <- (CloneNode(decl, visitFunc) as Decl)) { dst.decls.add(cloned) } }
                for (node in src.trashBin) { dst.trashBin.add(CloneNode(node, visitFunc)) }
                dst.curPackage = src.curPackage
                dst.indexOfPackage = src.indexOfPackage
                dst.hasMacro = src.hasMacro
                dst.macroCallFilePath = src.macroCallFilePath
                dst.macroCallPosBase = src.macroCallPosBase
                for (node in src.originalMacroCallNodes) { dst.originalMacroCallNodes.add(CloneNode(node, visitFunc)) }
                for (decl in src.exportedInternalDecls) { if (let Some(cloned) <- (CloneNode(decl, visitFunc) as Decl)) { dst.exportedInternalDecls.add(cloned) } }
                dst.isCommon = src.isCommon
                dst.isSpecific = src.isSpecific
            }
        }
        if (let Some(src) <- (source as Package)) {
            if (let Some(dst) <- (target as Package)) {
                dst.fullPackageName = src.fullPackageName
                for (file in src.files) { if (let Some(cloned) <- (CloneNode(file, visitFunc) as File)) { dst.files.add(cloned) } }
                for (decl in src.genericInstantiatedDecls) { if (let Some(cloned) <- (CloneNode(decl, visitFunc) as Decl)) { dst.genericInstantiatedDecls.add(cloned) } }
                for (decl in src.srcImportedNonGenericDecls) { dst.srcImportedNonGenericDecls.add(decl) }
                for (decl in src.inlineFuncDecls) { dst.inlineFuncDecls.add(decl) }
                dst.accessible = src.accessible
                dst.hasSourceImportedDecl = src.hasSourceImportedDecl
                dst.isMacroPackage = src.isMacroPackage
                dst.noSubPkg = src.noSubPkg
                dst.needExported = src.needExported
                for (dep in src.GetAllDependentStdPkgs()) { dst.AddDependentStdPkg(dep) }
            }
        }
        if (let Some(src) <- (source as PackageDecl)) {
            if (let Some(dst) <- (target as PackageDecl)) {
                dst.srcPackage = src.srcPackage
            }
        }
    }

    private func copyExpressionChildren(source: Node, target: Node, visitFunc: (Node, Node) -> Unit): Unit {
        if (let Some(src) <- (source as MatchCase)) {
            if (let Some(dst) <- (target as MatchCase)) {
                for (pattern in src.patterns) { if (let Some(cloned) <- (CloneNode(pattern, visitFunc) as Pattern)) { dst.patterns.add(cloned) } }
                for (pos in src.bitOrPosVector) { dst.bitOrPosVector.add(pos) }
                dst.patternGuard = CloneExpr(src.patternGuard, visitFunc)
                dst.wherePos = src.wherePos
                dst.arrowPos = src.arrowPos
                dst.exprOrDecls = cloneBlock(src.exprOrDecls, visitFunc)
            }
        }
        if (let Some(src) <- (source as MatchCaseOther)) {
            if (let Some(dst) <- (target as MatchCaseOther)) {
                dst.matchExpr = CloneExpr(src.matchExpr, visitFunc)
                dst.arrowPos = src.arrowPos
                dst.exprOrDecls = cloneBlock(src.exprOrDecls, visitFunc)
            }
        }
        if (let Some(src) <- (source as FuncArg)) {
            if (let Some(dst) <- (target as FuncArg)) {
                dst.name = cloneSrcIdentifier(src.name)
                dst.colonPos = src.colonPos
                dst.expr = CloneExpr(src.expr, visitFunc)
                dst.commaPos = src.commaPos
                dst.withInout = src.withInout
                dst.inoutPos = src.inoutPos
            }
        }
    }

    private func copyMacro(source: Node, target: Node, visitFunc: (Node, Node) -> Unit): Unit {
        if (let Some(src) <- (source as MacroExpandDecl)) {
            if (let Some(dst) <- (target as MacroExpandDecl)) { dst.invocation = CloneMacroInvocation(src.invocation) }
        }
        if (let Some(src) <- (source as MacroExpandParam)) {
            if (let Some(dst) <- (target as MacroExpandParam)) { dst.invocation = CloneMacroInvocation(src.invocation) }
        }
        if (let Some(src) <- (source as Modifier)) {
            if (let Some(dst) <- (target as Modifier)) {
                dst.modifier = src.modifier
                dst.isExplicit = src.isExplicit
            }
        }
        if (let Some(src) <- (source as Annotation)) {
            if (let Some(dst) <- (target as Annotation)) {
                dst.isCompileTimeVisible = src.isCompileTimeVisible
                dst.kind = src.kind
                dst.identifier = cloneIdentifier(src.identifier)
                dst.lsquarePos = src.lsquarePos
                for (arg in src.args) { if (let Some(cloned) <- (CloneNode(arg, visitFunc) as FuncArg)) { dst.args.add(cloned) } }
                dst.rsquarePos = src.rsquarePos
                dst.overflowStrategy = src.overflowStrategy
                for (token in src.attrs) { dst.attrs.add(token) }
                for (pos in src.attrCommas) { dst.attrCommas.add(pos) }
                dst.definedPackage = src.definedPackage
                dst.condExpr = CloneExpr(src.condExpr, visitFunc)
                dst.target = src.target
                dst.runtimeVisible = src.runtimeVisible
                dst.baseExpr = CloneExpr(src.baseExpr, visitFunc)
                dst.wasmJsInfo = src.wasmJsInfo
            }
        }
    }
}
