package cjcj::ast

import cjcj::utils.CJC_NULLPTR_CHECK
import std.collection.*

public class DeclHash {
    public var instVar: UInt64 = 0
    public var virt: UInt64 = 0
    public var sig: UInt64 = 0
    public var srcUse: UInt64 = 0
    public var bodyHash: UInt64 = 0
    public var gvid: Int64 = 0
    public init() {}
}

public open class Decl <: Node & Hashable & Equatable<Decl> {
    private var storedModifiers: Option<ArrayList<Modifier>> = None
    public prop modifiers: ArrayList<Modifier> {
        get() {
            if (let Some(value) <- storedModifiers) {
                return value
            }
            return synchronized(LazyFieldLock()) {
                if (let Some(value) <- storedModifiers) {
                    value
                } else {
                    RequirePrivateBodySyntax(this)
                    let value = ArrayList<Modifier>(0)
                    storedModifiers = Some(value)
                    value
                }
            }
        }
    }

    public func HasModifiers(): Bool { GetModifiersOrNone().isSome() }

    public func HasNonEmptyModifiers(): Bool {
        if (let Some(value) <- GetModifiersOrNone()) {
            return !value.isEmpty()
        }
        return false
    }

    public func GetModifiersOrNone(): Option<ArrayList<Modifier>> {
        return storedModifiers
    }

    public func ClearModifiers(): Unit {
        RequirePrivateBodySyntax(this)
        if (!IsParallelBodySemaActive()) {
            if (let Some(value) <- storedModifiers) {
                value.clear()
                storedModifiers = None
            }
            return
        }
        synchronized(LazyFieldLock()) {
            if (let Some(value) <- storedModifiers) {
                value.clear()
                storedModifiers = None
            }
        }
    }

    private var storedAnnotations: Option<ArrayList<Annotation>> = None
    public prop annotations: ArrayList<Annotation> {
        get() {
            if (let Some(value) <- storedAnnotations) {
                return value
            }
            return synchronized(LazyFieldLock()) {
                if (let Some(value) <- storedAnnotations) {
                    value
                } else {
                    RequirePrivateBodySyntax(this)
                    let value = ArrayList<Annotation>(0)
                    storedAnnotations = Some(value)
                    value
                }
            }
        }
    }

    public func HasAnnotations(): Bool { GetAnnotationsOrNone().isSome() }

    public func HasNonEmptyAnnotations(): Bool {
        if (let Some(value) <- GetAnnotationsOrNone()) {
            return !value.isEmpty()
        }
        return false
    }

    public func GetAnnotationsOrNone(): Option<ArrayList<Annotation>> {
        return storedAnnotations
    }

    public func ClearAnnotations(): Unit {
        RequirePrivateBodySyntax(this)
        if (!IsParallelBodySemaActive()) {
            if (let Some(value) <- storedAnnotations) {
                value.clear()
                storedAnnotations = None
            }
            return
        }
        synchronized(LazyFieldLock()) {
            if (let Some(value) <- storedAnnotations) {
                value.clear()
                storedAnnotations = None
            }
        }
    }

    private static let bodyAnnotationsArray = BodyField<Decl, Option<ArrayLit>>(
        { node, value => node.storedAnnotationsArray = value })
    private var storedAnnotationsArray: Option<ArrayLit> = None
    public mut prop annotationsArray: Option<ArrayLit> {
        get() { return bodyAnnotationsArray.Read(this, storedAnnotationsArray) }
        set(value) { if (!bodyAnnotationsArray.Write(this, this, value)) { storedAnnotationsArray = value } }
    }
    public var identifier: SrcIdentifier = SrcIdentifier()
    public var generic: Option<Generic> = None
    public var identifierForLsp: String = ""
    public var keywordPos: Position = INVALID_POSITION
    public var rawMangleName: String = ""
    private var hashOpt: Option<DeclHash> = None

    public func GetHashOrNone(): Option<DeclHash> {
        return hashOpt
    }

    public func CopyHashFrom(source: DeclHash): Unit {
        RequirePrivateBodySyntax(this)
        let value = DeclHash()
        value.instVar = source.instVar
        value.virt = source.virt
        value.sig = source.sig
        value.srcUse = source.srcUse
        value.bodyHash = source.bodyHash
        value.gvid = source.gvid
        if (!IsParallelBodySemaActive()) {
            hashOpt = Some(value)
            return
        }
        synchronized(LazyFieldLock()) {
            hashOpt = Some(value)
        }
    }

    public mut prop hash: DeclHash {
        get() {
            if (let Some(value) <- hashOpt) {
                return value
            }
            return synchronized(LazyFieldLock()) {
                if (let Some(value) <- hashOpt) {
                    value
                } else {
                    RequirePrivateBodySyntax(this)
                    let value = DeclHash()
                    hashOpt = Some(value)
                    value
                }
            }
        }
        set(value) {
            RequirePrivateBodySyntax(this)
            if (!IsParallelBodySemaActive()) {
                hashOpt = Some(value)
                return
            }
            synchronized(LazyFieldLock()) { hashOpt = Some(value) }
        }
    }

    public var toBeCompiled: Bool = false
    public var mangledName: String = ""
    public var moduleName: String = ""
    public var fullPackageName: String = ""
    public var outerDecl: Option<Decl> = None
    public var genericDecl: Option<Decl> = None
    public var linkage: Linkage = Linkage.EXTERNAL
    public var doNotExport: Bool = false
    public var isUsedImports: Bool = false
    public var specificImplementation: Option<Decl> = None
    private var storedDependencies: Option<ArrayList<Option<Decl>>> = None
    public prop dependencies: ArrayList<Option<Decl>> {
        get() {
            if (let Some(value) <- storedDependencies) {
                return value
            }
            return synchronized(LazyFieldLock()) {
                if (let Some(value) <- storedDependencies) {
                    value
                } else {
                    RequirePrivateBodySyntax(this)
                    let value = ArrayList<Option<Decl>>(0)
                    storedDependencies = Some(value)
                    value
                }
            }
        }
    }

    public func HasDependencies(): Bool { GetDependenciesOrNone().isSome() }

    public func HasNonEmptyDependencies(): Bool {
        if (let Some(value) <- GetDependenciesOrNone()) {
            return !value.isEmpty()
        }
        return false
    }

    public func GetDependenciesOrNone(): Option<ArrayList<Option<Decl>>> {
        return storedDependencies
    }

    public func ClearDependencies(): Unit {
        RequirePrivateBodySyntax(this)
        if (!IsParallelBodySemaActive()) {
            if (let Some(value) <- storedDependencies) {
                value.clear()
                storedDependencies = None
            }
            return
        }
        synchronized(LazyFieldLock()) {
            if (let Some(value) <- storedDependencies) {
                value.clear()
                storedDependencies = None
            }
        }
    }

    private static let bodyCheckFlag = BodyField<Decl, InheritanceVisitStatus>(
        { node, value => node.storedCheckFlag = value }, index: 47)
    private var storedCheckFlag: InheritanceVisitStatus = InheritanceVisitStatus.UNVISITED
    public mut prop checkFlag: InheritanceVisitStatus {
        get() { return bodyCheckFlag.Read(this, storedCheckFlag) }
        set(value) { if (!bodyCheckFlag.Write(this, this, value)) { storedCheckFlag = value } }
    }
    public var captureIndex: UInt64 = 0

    public init() {
        super(ASTKind.DECL)
    }

    public init(kind: ASTKind) {
        super(kind)
    }

    public operator func ==(right: Decl): Bool {
        return objectId == right.objectId
    }

    public operator func !=(right: Decl): Bool {
        return objectId != right.objectId
    }

    public func IsJavaForeign(): Bool { return TestAttr(Attribute.JAVA_FOREIGN) }
    public func IsJavaExport(): Bool { return TestAttr(Attribute.JAVA_EXPORT) }
    public func IsObjCForeign(): Bool { return TestAttr(Attribute.OBJ_C_FOREIGN) }
    public func IsObjCExport(): Bool { return TestAttr(Attribute.OBJ_C_EXPORT) }

    public func IsMemberDecl(): Bool {
        if (let Some(parent) <- outerDecl) {
            return parent.IsNominalDecl()
        }
        return false
    }

    public func HasAnno(anno: AnnotationKind): Bool {
        if (let Some(items) <- GetAnnotationsOrNone()) {
            for (item in items) {
                if (item.kind == anno) {
                    return true
                }
            }
        }
        return false
    }

    public open override func Clear(): Unit {
        checkFlag = InheritanceVisitStatus.UNVISITED
        super.Clear()
    }

    public open func GetMemberDecls(): ArrayList<Decl> {
        return ArrayList<Decl>(0)
    }

    public func GetMemberDeclPtrs(): ArrayList<Decl> {
        let results = ArrayList<Decl>(0)
        if (let Some(classDecl) <- (this as ClassDecl)) {
            CJC_NULLPTR_CHECK(classDecl.body)
            for (decl in classDecl.body.getOrThrow().decls) { results.add(decl) }
        } else if (let Some(interfaceDecl) <- (this as InterfaceDecl)) {
            CJC_NULLPTR_CHECK(interfaceDecl.body)
            for (decl in interfaceDecl.body.getOrThrow().decls) { results.add(decl) }
        } else if (let Some(structDecl) <- (this as StructDecl)) {
            CJC_NULLPTR_CHECK(structDecl.body)
            for (decl in structDecl.body.getOrThrow().decls) { results.add(decl) }
        } else if (let Some(enumDecl) <- (this as EnumDecl)) {
            for (constructor in enumDecl.constructors) { results.add(constructor) }
            for (decl in enumDecl.members) { results.add(decl) }
        } else if (let Some(extendDecl) <- (this as ExtendDecl)) {
            for (decl in extendDecl.members) { results.add(decl) }
        }
        return results
    }

    public func IsBuiltIn(): Bool {
        return astKind == ASTKind.BUILTIN_DECL
    }

    public func GetGeneric(): Option<Generic> {
        if (let Some(funcDecl) <- (this as FuncDecl)) {
            if (let Some(body) <- funcDecl.funcBody) {
                if (let Some(_) <- body.generic) {
                    return body.generic
                }
                if (let Some(parentEnum) <- body.parentEnum) {
                    if (funcDecl.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
                        return parentEnum.generic
                    }
                }
            }
        }
        if (let Some(varDecl) <- (this as VarDecl)) {
            if (let Some(outer) <- varDecl.outerDecl) {
                if (outer.astKind == ASTKind.ENUM_DECL) {
                    if (let Some(enumOuter) <- (outer as EnumDecl)) {
                        return enumOuter.generic
                    }
                }
            }
        }
        return generic
    }

    public func GetIdentifierPos(): Position {
        return GetMacroCallPos(identifier.Begin())
    }

    public open func IsExportedDecl(): Bool {
        if (TestAnyAttr(Attribute.PUBLIC, Attribute.PROTECTED)) {
            return true
        }
        if (TestAttr(Attribute.INTERNAL)) {
            if (let Some(file) <- curFile) {
                if (let Some(pkg) <- file.curPackage) {
                    return !pkg.noSubPkg
                }
            }
            return true
        }
        if (TestAttr(Attribute.PRIVATE)) {
            return false
        }
        return true
    }

    public func IsConst(): Bool {
        if (let Some(varDecl) <- (this as VarDeclAbstract)) {
            return varDecl.isConst
        }
        if (let Some(funcDecl) <- (this as FuncDecl)) {
            return funcDecl.isConst
        }
        if (let Some(primaryCtor) <- (this as PrimaryCtorDecl)) {
            return primaryCtor.isConst
        }
        return false
    }

    public func GetDesugarDecl(): Option<FuncDecl> {
        if (let Some(macroDecl) <- (this as MacroDecl)) {
            return macroDecl.desugarDecl
        }
        if (let Some(mainDecl) <- (this as MainDecl)) {
            return mainDecl.desugarDecl
        }
        if (let Some(funcParam) <- (this as FuncParam)) {
            return funcParam.desugarDecl
        }
        return None
    }

    public func IsCommonOrSpecific(): Bool {
        return TestAttr(Attribute.COMMON) || TestAttr(Attribute.SPECIFIC)
    }

    public func IsCommonMatchedWithSpecific(): Bool {
        if (!TestAttr(Attribute.COMMON)) {
            return false
        }
        if (let Some(_) <- specificImplementation) {
            return true
        }
        return false
    }

    public func GetGenericsCount(): Int64 {
        if (!TestAttr(Attribute.GENERIC)) {
            return 0
        }
        if (let Some(node) <- GetGeneric()) {
            return node.typeParameters.size
        }
        return 0
    }
}

public open class InheritableDecl <: Decl & Hashable & Equatable<InheritableDecl> {
    public var upperBoundPos: Position = INVALID_POSITION
    public let inheritedTypes: ArrayList<Type> = ArrayList<Type>(0)

    public init(kind: ASTKind) {
        super(kind)
    }

    public operator func ==(right: InheritableDecl): Bool {
        return objectId == right.objectId
    }

    public operator func !=(right: InheritableDecl): Bool {
        return objectId != right.objectId
    }

    public func GetSuperInterfaceTys(): ArrayList<InterfaceTy> {
        let out = ArrayList<InterfaceTy>(0)
        for (typeNode in inheritedTypes) {
            if (let Some(ty) <- typeNode.GetTy()) {
                if (let Some(interfaceTy) <- (ty as InterfaceTy)) {
                    addInterfaceTyUnique(out, interfaceTy)
                }
            }
        }
        return out
    }

    public func GetStableSuperInterfaceTys(): ArrayList<InterfaceTy> {
        let out = ArrayList<InterfaceTy>(0)
        for (interfaceTy in GetSuperInterfaceTys()) {
            insertInterfaceTyByName(out, interfaceTy)
        }
        return out
    }

    public func GetAllSuperDecls(obtainSpecific!: Bool = false): ArrayList<ClassLikeDecl> {
        let out = ArrayList<ClassLikeDecl>(0)
        let workList = ArrayList<InheritableDecl>(0)
        if (let Some(selfClassLike) <- (this as ClassLikeDecl)) {
            out.add(selfClassLike)
            workList.add(selfClassLike)
        } else {
            workList.add(this)
        }
        var workIdx: Int64 = 0
        while (workIdx < workList.size) {
            let current = workList[workIdx]
            workIdx++
            for (typeNode in current.inheritedTypes) {
                if (!Ty.IsTyCorrect(typeNode.GetTy())) {
                    continue
                }
                let ty = typeNode.GetTy().getOrThrow()
                var declPtr: Option<ClassLikeDecl> = None
                if (obtainSpecific && (ty.IsClass() || ty.IsInterface())) {
                    if (let Some(resolved) <- Ty.GetDeclPtrOfTy(Some(ty))) {
                        declPtr = resolved as ClassLikeDecl
                    }
                } else if (let Some(classTy) <- (ty as ClassTy)) {
                    if (let Some(decl) <- classTy.declPtr) {
                        declPtr = decl as ClassLikeDecl
                    }
                } else if (let Some(interfaceTy) <- (ty as InterfaceTy)) {
                    if (let Some(decl) <- interfaceTy.declPtr) {
                        declPtr = decl as ClassLikeDecl
                    }
                }
                if (let Some(resolvedDecl) <- declPtr) {
                    if (!containsClassLikeDecl(out, resolvedDecl)) {
                        workList.add(resolvedDecl)
                        out.add(resolvedDecl)
                    }
                }
            }
        }
        return out
    }
}

private func addInterfaceTyUnique(values: ArrayList<InterfaceTy>, ty: InterfaceTy): Unit {
    for (value in values) {
        if (sameInterfaceTy(value, ty)) {
            return
        }
    }
    values.add(ty)
}

private func insertInterfaceTyByName(values: ArrayList<InterfaceTy>, ty: InterfaceTy): Unit {
    var idx: Int64 = 0
    while (idx < values.size) {
        if (sameInterfaceTyForStableOrder(values[idx], ty)) {
            return
        }
        if (CompTyByNames(ty, values[idx])) {
            values.add(ty, at: idx)
            return
        }
        idx++
    }
    values.add(ty)
}

private func sameInterfaceTy(left: InterfaceTy, right: InterfaceTy): Bool {
    return Ptr<InterfaceTy>(left) == Ptr<InterfaceTy>(right)
}

private func sameInterfaceTyForStableOrder(left: InterfaceTy, right: InterfaceTy): Bool {
    return !CompTyByNames(left, right) && !CompTyByNames(right, left)
}

private func containsClassLikeDecl(values: ArrayList<ClassLikeDecl>, decl: ClassLikeDecl): Bool {
    for (value in values) {
        if (SameDecl(value, decl)) {
            return true
        }
    }
    return false
}

private func extendTypeArgsAllExported(decl: ExtendDecl): Bool {
    if (let Some(extended) <- decl.extendedType) {
        let typeArgs = match (extended) {
            case refType: RefType => refType.GetTypeArgumentsOrNone()
            case qualified: QualifiedType => qualified.GetTypeArgumentsOrNone()
            case _ => Some(extended.GetTypeArgs())
        }
        if (let Some(args) <- typeArgs) {
            for (typeArg in args) {
                if (let Some(target) <- typeArg.GetTarget()) {
                    if (!target.IsExportedDecl()) {
                        return false
                    }
                }
            }
        }
    }
    return true
}

private func extendUpperBoundsAllExported(decl: ExtendDecl): Bool {
    if (let Some(generic) <- decl.generic) {
        var allExported = true
        for (constraint in generic.genericConstraints) {
            for (upperBound in constraint.upperBounds) {
                if (let Some(target) <- upperBound.GetTarget()) {
                    allExported = target.IsExportedDecl() && allExported
                }
            }
        }
        return allExported
    }
    return true
}

private func hasExportedInheritedInterface(decl: ExtendDecl): Bool {
    for (inheritedType in decl.inheritedTypes) {
        if (let Some(target) <- inheritedType.GetTarget()) {
            if (target.IsExportedDecl()) {
                return true
            }
        }
    }
    return false
}

private func isExtendMemberExported(decl: Decl, baseExported: Bool): Bool {
    if (let Some(outer) <- decl.outerDecl) {
        if (outer.astKind != ASTKind.EXTEND_DECL) {
            return baseExported
        }
        if (let Some(extendDecl) <- (outer as ExtendDecl)) {
            if (let Some(extendedDecl) <- Ty.GetDeclPtrOfTy(extendDecl.GetTy())) {
                if (extendedDecl.fullPackageName == extendDecl.fullPackageName) {
                    return baseExported
                }
            } else {
                return baseExported
            }
            if (extendDecl.inheritedTypes.isEmpty()) {
                return false
            }
            return baseExported && decl.TestAttr(Attribute.INTERFACE_IMPL)
        }
    }
    return baseExported
}

private func isOpenMemberDecl(decl: Decl, hasBodyOrAccessor: Bool): Bool {
    if (let Some(outer) <- decl.outerDecl) {
        if (!outer.IsOpen() || decl.TestAttr(Attribute.STATIC)) {
            return false
        }
    } else {
        return false
    }
    if (decl.TestAnyAttr(Attribute.OPEN, Attribute.ABSTRACT)) {
        return true
    }
    return !decl.TestAttr(Attribute.IMPORTED) && !hasBodyOrAccessor
}

private func modifierPrefix(modifiers: Option<ArrayList<Modifier>>): String {
    var out = ""
    if (let Some(items) <- modifiers) {
        for (modifier in items) {
            let text = modifier.ToString()
            if (!text.isEmpty()) {
                out += text + " "
            }
        }
    }
    return out
}

private func joinFuncParamLists(values: ArrayList<FuncParamList>): String {
    let parts = ArrayList<String>(0)
    for (value in values) {
        parts.add(value.ToString())
    }
    return JoinStrings(parts, " ")
}

private func joinGenericConstraints(values: ArrayList<GenericConstraint>): String {
    let parts = ArrayList<String>(0)
    for (value in values) {
        parts.add(value.ToString())
    }
    return JoinStrings(parts, ", ")
}

private func declBlockString(values: ArrayList<Decl>): String {
    var out = "{"
    for (decl in values) {
        out += "\n" + decl.ToString()
    }
    if (!values.isEmpty()) {
        out += "\n"
    }
    out += "}"
    return out
}

public enum BuiltInType {
    | ARRAY
    | POINTER
    | CSTRING
    | CFUNC
    | VARRAY
}

public class BuiltInDecl <: Decl {
    public var builtinType: BuiltInType = BuiltInType.ARRAY

    public init(builtinType: BuiltInType) {
        super(ASTKind.BUILTIN_DECL)
        this.builtinType = builtinType
    }

    public func IsType(expected: BuiltInType): Bool {
        return builtinType == expected
    }
}

private func BuiltInTypeIndex(kind: BuiltInType): Int64 {
    return match (kind) {
        case BuiltInType.ARRAY => 0
        case BuiltInType.POINTER => 1
        case BuiltInType.CSTRING => 2
        case BuiltInType.CFUNC => 3
        case BuiltInType.VARRAY => 4
    }
}

extend BuiltInType <: Equatable<BuiltInType> {
    public operator func ==(right: BuiltInType): Bool {
        return BuiltInTypeIndex(this) == BuiltInTypeIndex(right)
    }

    public operator func !=(right: BuiltInType): Bool {
        return !(this == right)
    }
}

public class GenericParamDecl <: Decl {
    public var commaPos: Position = INVALID_POSITION

    public init() {
        super(ASTKind.GENERIC_PARAM_DECL)
    }

    public override func ToString(): String {
        return identifier.Val()
    }
}

public open class VarDeclAbstract <: Decl {
    public var typeNode: Option<Type> = None
    public var colonPos: Position = INVALID_POSITION
    private static let bodyInitializer = BodyField<VarDeclAbstract, Option<Expr>>(
        { node, value => node.storedInitializer = value }, index: 48,
        sema: ({ table, node => table.FindInitializer(node) }, { table, node, value => table.SetInitializer(node, value) }))
    private var storedInitializer: Option<Expr> = None
    func SetStoredInitializer(value: Option<Expr>): Unit { storedInitializer = value }
    public mut prop initializer: Option<Expr> {
        get() { return bodyInitializer.Read(this, storedInitializer) }
        set(value) { if (!bodyInitializer.Write(this, this, value)) { storedInitializer = value } }
    }
    public var assignPos: Position = INVALID_POSITION
    public var isVar: Bool = false
    public var isConst: Bool = false

    public init(kind: ASTKind) {
        super(kind)
    }
}

public open class VarDecl <: VarDeclAbstract {
    public var parentPattern: Option<Pattern> = None
    public var isIdentifierCompilerAdd: Bool = false
    public var isResourceVar: Bool = false
    public var isMemberParam: Bool = false

    public init() {
        super(ASTKind.VAR_DECL)
    }

    public init(kind: ASTKind) {
        super(kind)
    }

    public open override func ToString(): String {
        let keyword = if (isConst) { "const" } else if (isVar) { "var" } else { "let" }
        var out = keyword + " " + identifier.GetRawText()
        if (let Some(typeValue) <- typeNode) {
            out += ": " + typeValue.ToString()
        }
        if (let Some(initNode) <- initializer) {
            out += " = " + initNode.ToString()
        }
        return out
    }
}

public class VarWithPatternDecl <: VarDeclAbstract {
    public var irrefutablePattern: Option<Pattern> = None

    public init() {
        super(ASTKind.VAR_WITH_PATTERN_DECL)
    }
}

public open class FuncParam <: VarDecl {
    public var notMarkPos: Position = INVALID_POSITION
    public var assignment: Option<Expr> = None
    public var commaPos: Position = INVALID_POSITION
    public var desugarDecl: Option<FuncDecl> = None
    public var isNamedParam: Bool = false
    public var hasLetOrVar: Bool = false
    // The value parameter of a property setter. Its mode is the property mode.
    public var isPropSetterValue: Bool = false

    public init() {
        super(ASTKind.FUNC_PARAM)
    }

    public init(kind: ASTKind) {
        super(kind)
    }

    public open override func Clear(): Unit {
        super.Clear()
        DisableAttr(Attribute.HAS_INITIAL)
    }

    public open override func ToString(): String {
        var out = identifier.Val()
        if (isNamedParam) {
            out += "!"
        }
        if (let Some(value) <- typeNode) {
            out += ": " + value.ToString()
        }
        return out
    }
}

public class DummyBody <: Node {
    public init() {
        super(ASTKind.DUMMY_BODY)
    }
}

public class EnumDecl <: InheritableDecl {
    public var leftCurlPos: Position = INVALID_POSITION
    public var bodyScope: Option<DummyBody> = None
    public let constructors: ArrayList<Decl> = ArrayList<Decl>(0)
    public let bitOrPosVector: ArrayList<Position> = ArrayList<Position>(0)
    public let members: ArrayList<Decl> = ArrayList<Decl>(0)
    public var rightCurlPos: Position = INVALID_POSITION
    public var hasArguments: Bool = false
    public var hasEllipsis: Bool = false
    public var ellipsisPos: Position = INVALID_POSITION

    public init() {
        super(ASTKind.ENUM_DECL)
    }

    public override func GetMemberDecls(): ArrayList<Decl> {
        return members
    }
}

public class TypeAliasDecl <: Decl {
    public var assignPos: Position = INVALID_POSITION
    public var typeNode: Option<Type> = None

    public init() {
        super(ASTKind.TYPE_ALIAS_DECL)
    }

    public override func ToString(): String {
        var out = modifierPrefix(GetModifiersOrNone()) + "type " + identifier.Val()
        if (let Some(value) <- generic) {
            out += value.ToString()
        }
        CJC_NULLPTR_CHECK(typeNode)
        out += " = " + typeNode.getOrThrow().ToString()
        return out
    }
}

public class ThisParam <: FuncParam {}

public class FuncParamList <: Node {
    public var thisParam: Option<ThisParam> = None
    public var leftParenPos: Position = INVALID_POSITION
    public var receiverModal: Option<ASTModalInfo> = None
    public let params: ArrayList<FuncParam> = ArrayList<FuncParam>(0)
    public var rightParenPos: Position = INVALID_POSITION
    public var variadicArgIndex: UInt64 = 0
    private static let bodyHasVariableLenArg = BodyField<FuncParamList, Bool>(
        { node, value => node.storedHasVariableLenArg = value })
    private var storedHasVariableLenArg: Bool = false
    public mut prop hasVariableLenArg: Bool {
        get() { return bodyHasVariableLenArg.Read(this, storedHasVariableLenArg) }
        set(value) { if (!bodyHasVariableLenArg.Write(this, this, value)) { storedHasVariableLenArg = value } }
    }

    public init() {
        super(ASTKind.FUNC_PARAM_LIST)
    }

    public override func ToString(): String {
        let parts = ArrayList<String>(0)
        for (param in params) {
            parts.add(param.ToString())
        }
        return "(" + JoinStrings(parts, ", ") + ")"
    }
}

public enum CaptureKind {
    | NO_CAPTURE
    | CAPTURE_VAR
    | TRANSITIVE_CAPTURE
}

public class FuncBody <: Node {
    public let paramLists: ArrayList<FuncParamList> = ArrayList<FuncParamList>(0)
    public var doubleArrowPos: Position = INVALID_POSITION
    public var colonPos: Position = INVALID_POSITION
    private static let bodyRetType = BodyField<FuncBody, Option<Type>>(
        { node, value => node.storedRetType = value }, index: 49)
    private var storedRetType: Option<Type> = None
    public mut prop retType: Option<Type> {
        get() { return bodyRetType.Read(this, storedRetType) }
        set(value) { if (!bodyRetType.Write(this, this, value)) { storedRetType = value } }
    }
    public var body: Option<Block> = None
    public var generic: Option<Generic> = None
    private static let bodyFuncDecl = BodyField<FuncBody, Option<FuncDecl>>(
        { node, value => node.storedFuncDecl = value }, index: 50)
    private var storedFuncDecl: Option<FuncDecl> = None
    public mut prop funcDecl: Option<FuncDecl> {
        get() { return bodyFuncDecl.Read(this, storedFuncDecl) }
        set(value) {
            if (SameBodyReference(funcDecl, value)) { return }
            if (!bodyFuncDecl.Write(this, this, value)) { storedFuncDecl = value }
        }
    }
    private static let bodyCapturedVars = BodyField<FuncBody, ArrayList<NameReferenceExpr>>(
        { node, value => WriteBackBodyList(node.storedCapturedVars, value) }, index: 51)
    private let storedCapturedVars = ArrayList<NameReferenceExpr>(0)
    public prop capturedVars: ArrayList<NameReferenceExpr> {
        get() { return MutableCapturedVars() }
    }

    func CopyCapturedVarsTo(target: FuncBody): Unit {
        target.MutableCapturedVars().add(all: bodyCapturedVars.Read(this, storedCapturedVars))
    }

    public func AddCapturedVar(expr: NameReferenceExpr): Unit {
        MutableCapturedVars().add(expr)
    }

    private func MutableCapturedVars(): ArrayList<NameReferenceExpr> {
        let results = CurrentBodyResults() ?? return storedCapturedVars
        return bodyCapturedVars.Edit(results, this, this,
            { => ArrayList<NameReferenceExpr>(storedCapturedVars.toArray()) }, { value => value }) ?? storedCapturedVars
    }
    public var outerFunc: Option<FuncBody> = None
    private static let bodyParentClassLike = BodyField<FuncBody, Option<ClassLikeDecl>>(
        { node, value => node.storedParentClassLike = value }, index: 52)
    private var storedParentClassLike: Option<ClassLikeDecl> = None
    public mut prop parentClassLike: Option<ClassLikeDecl> {
        get() { return bodyParentClassLike.Read(this, storedParentClassLike) }
        set(value) {
            if (SameBodyReference(parentClassLike, value)) { return }
            if (!bodyParentClassLike.Write(this, this, value)) { storedParentClassLike = value }
        }
    }
    private static let bodyParentStruct = BodyField<FuncBody, Option<StructDecl>>(
        { node, value => node.storedParentStruct = value }, index: 53)
    private var storedParentStruct: Option<StructDecl> = None
    public mut prop parentStruct: Option<StructDecl> {
        get() { return bodyParentStruct.Read(this, storedParentStruct) }
        set(value) {
            if (SameBodyReference(parentStruct, value)) { return }
            if (!bodyParentStruct.Write(this, this, value)) { storedParentStruct = value }
        }
    }
    private static let bodyParentEnum = BodyField<FuncBody, Option<EnumDecl>>(
        { node, value => node.storedParentEnum = value }, index: 54)
    private var storedParentEnum: Option<EnumDecl> = None
    public mut prop parentEnum: Option<EnumDecl> {
        get() { return bodyParentEnum.Read(this, storedParentEnum) }
        set(value) {
            if (SameBodyReference(parentEnum, value)) { return }
            if (!bodyParentEnum.Write(this, this, value)) { storedParentEnum = value }
        }
    }
    private static let bodyCaptureKind = BodyField<FuncBody, CaptureKind>(
        { node, value => node.storedCaptureKind = value })
    private var storedCaptureKind: CaptureKind = CaptureKind.NO_CAPTURE
    public mut prop captureKind: CaptureKind {
        get() { return bodyCaptureKind.Read(this, storedCaptureKind) }
        set(value) { if (!bodyCaptureKind.Write(this, this, value)) { storedCaptureKind = value } }
    }

    public init() {
        super(ASTKind.FUNC_BODY)
    }

    public override func Clear(): Unit {
        super.Clear()
        MutableCapturedVars().clear()
    }

    public override func ToString(): String {
        var out = ""
        if (let Some(value) <- generic) {
            out += value.ToString()
        }
        out += joinFuncParamLists(paramLists)
        if (let Some(value) <- retType) {
            if (!colonPos.IsZero()) {
                out += ": "
            } else if (!doubleArrowPos.IsZero()) {
                out += " => "
            }
            out += value.ToString()
        }
        if (let Some(value) <- generic) {
            if (!value.genericConstraints.isEmpty()) {
                out += " where " + joinGenericConstraints(value.genericConstraints)
            }
        }
        if (let Some(value) <- body) {
            out += " " + value.ToString()
        }
        return out
    }
}

public enum ConstructorCall {
    | NONE
    | OTHER_INIT
    | SUPER
}

public class FuncDecl <: Decl {
    public var leftParenPos: Position = INVALID_POSITION
    public var rightParenPos: Position = INVALID_POSITION
    public var funcBody: Option<FuncBody> = None
    public var ownerFunc: Option<FuncDecl> = None
    public var propDecl: Option<PropDecl> = None
    public var overflowStrategy: OverflowStrategy = OverflowStrategy.NA
    private static let bodyConstructorCall = BodyField<FuncDecl, ConstructorCall>(
        { node, value => node.storedConstructorCall = value })
    private var storedConstructorCall: ConstructorCall = ConstructorCall.NONE
    public mut prop constructorCall: ConstructorCall {
        get() { return bodyConstructorCall.Read(this, storedConstructorCall) }
        set(value) { if (!bodyConstructorCall.Write(this, this, value)) { storedConstructorCall = value } }
    }
    public var op: TokenKind = TokenKind.ILLEGAL
    public var variadicArgIndex: UInt64 = 0
    private static let bodyHasVariableLenArg = BodyField<FuncDecl, Bool>(
        { node, value => node.storedHasVariableLenArg = value })
    private var storedHasVariableLenArg: Bool = false
    public mut prop hasVariableLenArg: Bool {
        get() { return bodyHasVariableLenArg.Read(this, storedHasVariableLenArg) }
        set(value) { if (!bodyHasVariableLenArg.Write(this, this, value)) { storedHasVariableLenArg = value } }
    }
    public var isConst: Bool = false
    public var isSetter: Bool = false
    public var isGetter: Bool = false
    public var isInline: Bool = false
    public var isFastNative: Bool = false
    public var isReExportedOrRenamed: Bool = false
    public var isFrozen: Bool = false

    public init() {
        super(ASTKind.FUNC_DECL)
    }

    public func IsFinalizer(): Bool {
        return identifier == "~init"
    }

    public override func IsExportedDecl(): Bool {
        return isExtendMemberExported(this, super.IsExportedDecl())
    }

    public override func IsOpen(): Bool {
        if (let Some(outer) <- outerDecl) {
            if (!outer.IsOpen() || TestAttr(Attribute.STATIC)) {
                return false
            }
        } else {
            return false
        }
        if (TestAnyAttr(Attribute.OPEN, Attribute.ABSTRACT)) {
            return true
        }
        if (TestAttr(Attribute.IMPORTED)) {
            return false
        }
        if (let Some(_) <- funcBody.getOrThrow().body) {
            return false
        }
        return true
    }

    public override func ToString(): String {
        var out = modifierPrefix(GetModifiersOrNone()) + "func " + identifier.Val()
        if (let Some(body) <- funcBody) {
            out += body.ToString()
        }
        return out
    }
}

public class MacroDecl <: Decl {
    public var funcBody: Option<FuncBody> = None
    public var desugarDecl: Option<FuncDecl> = None

    public init() {
        super(ASTKind.MACRO_DECL)
    }
}

public class MainDecl <: Decl {
    public var funcBody: Option<FuncBody> = None
    public var desugarDecl: Option<FuncDecl> = None
    public var overflowStrategy: OverflowStrategy = OverflowStrategy.NA
    public var isFastNative: Bool = false

    public init() {
        super(ASTKind.MAIN_DECL)
    }
}

public class PrimaryCtorDecl <: Decl {
    public var funcBody: Option<FuncBody> = None
    public var overflowStrategy: OverflowStrategy = OverflowStrategy.NA
    public var hasVariableLenArg: Bool = false
    public var isFastNative: Bool = false
    public var isConst: Bool = false

    public init() {
        super(ASTKind.PRIMARY_CTOR_DECL)
        doNotExport = true
    }
}

public class PropDecl <: VarDecl {
    public var leftCurlPos: Position = INVALID_POSITION
    public let getters: ArrayList<FuncDecl> = ArrayList<FuncDecl>(0)
    public let setters: ArrayList<FuncDecl> = ArrayList<FuncDecl>(0)
    public var rightCurlPos: Position = INVALID_POSITION

    public init() {
        super(ASTKind.PROP_DECL)
    }

    public override func IsExportedDecl(): Bool {
        return isExtendMemberExported(this, super.IsExportedDecl())
    }

    public override func IsOpen(): Bool {
        return isOpenMemberDecl(this, !getters.isEmpty() || !setters.isEmpty())
    }
}

public class StructBody <: Node {
    public var leftCurlPos: Position = INVALID_POSITION
    public let decls: ArrayList<Decl> = ArrayList<Decl>(0)
    public var rightCurlPos: Position = INVALID_POSITION

    public init() {
        super(ASTKind.STRUCT_BODY)
    }

    public override func ToString(): String {
        return declBlockString(decls)
    }
}

public class StructDecl <: InheritableDecl {
    public var body: Option<StructBody> = None
    private var hasConstOrFrozenInit: Option<Bool> = None

    public init() {
        super(ASTKind.STRUCT_DECL)
    }

    public override func GetMemberDecls(): ArrayList<Decl> {
        if (let Some(value) <- body) {
            return value.decls
        }
        return super.GetMemberDecls()
    }

    public func HasConstOrFrozenInit(): Bool {
        if (let Some(value) <- hasConstOrFrozenInit) {
            return value
        }
        CJC_NULLPTR_CHECK(body)
        let decls = body.getOrThrow().decls
        var has = false
        for (decl in decls) {
            if (decl.TestAttr(Attribute.CONSTRUCTOR) && (decl.IsConst() || decl.HasAnno(AnnotationKind.FROZEN))) {
                has = true
                break
            }
        }
        hasConstOrFrozenInit = has
        return has
    }
}

public class InterfaceBody <: Node {
    public var leftCurlPos: Position = INVALID_POSITION
    public let decls: ArrayList<Decl> = ArrayList<Decl>(0)
    public var rightCurlPos: Position = INVALID_POSITION

    public init() {
        super(ASTKind.INTERFACE_BODY)
    }

    public override func ToString(): String {
        return declBlockString(decls)
    }
}

public open class ClassLikeDecl <: InheritableDecl {
    public let subDecls: ArrayList<Decl> = ArrayList<Decl>(0)

    public init(kind: ASTKind) {
        super(kind)
    }
}

public class InterfaceDecl <: ClassLikeDecl {
    public var body: Option<InterfaceBody> = None

    public init() {
        super(ASTKind.INTERFACE_DECL)
    }

    public override func GetMemberDecls(): ArrayList<Decl> {
        if (let Some(value) <- body) {
            return value.decls
        }
        return super.GetMemberDecls()
    }

    public override func IsOpen(): Bool {
        return true
    }
}

public class ClassBody <: Node {
    public var leftCurlPos: Position = INVALID_POSITION
    public let decls: ArrayList<Decl> = ArrayList<Decl>(0)
    public var rightCurlPos: Position = INVALID_POSITION

    public init() {
        super(ASTKind.CLASS_BODY)
    }

    public override func ToString(): String {
        return declBlockString(decls)
    }
}

public class ClassDecl <: ClassLikeDecl {
    public var body: Option<ClassBody> = None
    private var hasConstOrFrozenInit: Option<Bool> = None

    public init() {
        super(ASTKind.CLASS_DECL)
    }

    public func GetSuperClassDecl(): Option<ClassDecl> {
        for (typeNode in inheritedTypes) {
            if (let Some(ty) <- typeNode.GetTy()) {
                if (let Some(classTy) <- (ty as ClassTy)) {
                    return classTy.decl
                }
            }
        }
        return None
    }

    public override func GetMemberDecls(): ArrayList<Decl> {
        if (let Some(value) <- body) {
            return value.decls
        }
        return super.GetMemberDecls()
    }

    public override func IsOpen(): Bool {
        return TestAnyAttr(Attribute.OPEN, Attribute.ABSTRACT)
    }

    public func HasConstOrFrozenInit(): Bool {
        if (let Some(value) <- hasConstOrFrozenInit) {
            return value
        }
        CJC_NULLPTR_CHECK(body)
        let decls = body.getOrThrow().decls
        var has = false
        for (decl in decls) {
            if (decl.TestAttr(Attribute.CONSTRUCTOR) && (decl.IsConst() || decl.HasAnno(AnnotationKind.FROZEN))) {
                has = true
                break
            }
        }
        hasConstOrFrozenInit = has
        return has
    }
}

public class ExtendDecl <: InheritableDecl {
    public var extendedType: Option<Type> = None
    public var wherePos: Position = INVALID_POSITION
    public var bodyScope: Option<DummyBody> = None
    public var leftCurlPos: Position = INVALID_POSITION
    public let members: ArrayList<Decl> = ArrayList<Decl>(0)
    public var rightCurlPos: Position = INVALID_POSITION

    public init() {
        super(ASTKind.EXTEND_DECL)
    }

    public override func GetMemberDecls(): ArrayList<Decl> {
        return members
    }

    public override func IsExportedDecl(): Bool {
        if (!extendTypeArgsAllExported(this)) {
            return false
        }
        let extendedDecl = Ty.GetInheritableDeclPtrOfTy(GetTy())
        let isInSamePkg = if (let Some(value) <- extendedDecl) {
            value.fullPackageName == fullPackageName
        } else {
            false
        }
        if (inheritedTypes.isEmpty()) {
            if (fullPackageName == "std.core") {
                return true
            }
            if (isInSamePkg) {
                if (let Some(value) <- extendedDecl) {
                    if (let Some(_) <- generic) {
                        return value.IsExportedDecl() && extendUpperBoundsAllExported(this)
                    }
                    return value.IsExportedDecl()
                }
            }
            return false
        }
        if (isInSamePkg) {
            if (let Some(value) <- extendedDecl) {
                return value.IsExportedDecl()
            }
        }
        let inheritedExported = hasExportedInheritedInterface(this)
        if (let Some(_) <- generic) {
            return inheritedExported && extendUpperBoundsAllExported(this)
        }
        return inheritedExported
    }
}

public class InvalidDecl <: Decl {
    public init(pos: Position) {
        super(ASTKind.INVALID_DECL)
        EnableAttr(Attribute.IS_BROKEN)
        begin = pos
        end = pos
        doNotExport = true
    }

    public override func ToString(): String {
        return "<invalid>"
    }
}
