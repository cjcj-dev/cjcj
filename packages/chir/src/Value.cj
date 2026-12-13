package cjcj::chir

import cjcj::basic.Linkage as BasicLinkage
import std.collection.*
import std.sort.*
import std.sync.Mutex

private let declarationLocks = Array<Mutex>(256, { _ => Mutex() })

public open class Value <: Base & Hashable & Equatable<Value> {
    private var ty: Option<Type>
    private var identifier: String
    private let kind: ValueKind

    public init(ty: Option<Type>, identifier: String, kind: ValueKind) {
        super(sharedAttributes: kind == ValueKind.KIND_GLOBALVAR || kind == ValueKind.KIND_FUNC)
        this.ty = ty
        this.identifier = identifier
        this.kind = kind
    }

    public operator func ==(right: Value): Bool {
        return nodeId == right.nodeId
    }

    public operator func !=(right: Value): Bool {
        return nodeId != right.nodeId
    }

    public override func hashCode(): Int64 {
        return nodeId.hashCode()
    }

    public func IsGlobal(): Bool { return kind == ValueKind.KIND_GLOBALVAR || kind == ValueKind.KIND_FUNC }
    public func IsLiteral(): Bool { return kind == ValueKind.KIND_LITERAL }

    public func IsGlobalVarWithInitializer(): Bool {
        if (let Some(globalVar) <- AsGlobalVar()) {
            return globalVar.GetInitializerValue().isSome() || globalVar.GetInitFunc().isSome()
        }
        return false
    }

    public func GetType(): Option<Type> {
        return ty
    }

    public func SetType(newType: Type): Unit {
        ty = newType
    }

    public open func GetSrcCodeIdentifier(): String {
        return ""
    }

    public func GetIdentifier(): String {
        return identifier
    }

    public func SetIdentifier(newIdentifier: String): Unit {
        identifier = newIdentifier
    }

    public func GetIdentifierWithoutPrefix(): String {
        if (identifier.size > 0) {
            return identifier[1..]
        }
        return identifier
    }

    public open func ToString(indent: Int64): String {
        let typeText = if (let Some(valueTy) <- ty) { valueTy.ToString() } else { "<none>" }
        return IndentToString(indent) + identifier + ": " + typeText
    }

    public open func AsParameter(): Option<Parameter> { return None }
    public open func AsFunction(): Option<Function> { return None }
    public open func AsGlobalVar(): Option<GlobalVar> { return None }
}

public class Parameter <: Value {
    public var paramDftValFunc: Option<Value> = None
    private var ownerFunc: Option<Function> = None
    private var srcCodeIdentifier: String = ""
    private var annoInfo: Option<AnnoInfo> = None

    public init(ty: Type, id: String, ownerFunc: Option<Function>) {
        super(ty, id, ValueKind.KIND_PARAMETER)
        this.ownerFunc = ownerFunc
        if (let Some(fn) <- ownerFunc) {
            if (!fn.TestAttr(Attribute.PREVIOUSLY_DESERIALIZED)) {
                fn.AddParam(this)
            }
        }
    }

    public override func AsParameter(): Option<Parameter> { return this }

    public override func GetSrcCodeIdentifier(): String {
        return srcCodeIdentifier
    }

    public func SetSrcCodeIdentifier(newName: String): Unit {
        srcCodeIdentifier = newName
    }

    public func GetOwnerFunc(): Option<Function> {
        return ownerFunc
    }

    public func SetOwnerFunc(owner: Function): Unit {
        ownerFunc = owner
    }

    func GetAnnoInfoIfPresent(): Option<AnnoInfo> {
        synchronized(declarationLocks[nodeId % declarationLocks.size]) { return annoInfo }
    }

    public func GetAnnoInfo(): AnnoInfo {
        synchronized(declarationLocks[nodeId % declarationLocks.size]) {
            if (annoInfo.isNone()) { annoInfo = Some(AnnoInfo()) }
            return annoInfo.getOrThrow()
        }
    }

    public func SetAnnoInfo(info: AnnoInfo): Unit {
        synchronized(declarationLocks[nodeId % declarationLocks.size]) { annoInfo = Some(info) }
    }

    public override func ToString(indent: Int64): String {
        let typeText = if (let Some(valueTy) <- GetType()) { valueTy.ToString() } else { "<none>" }
        var out = GetAnnoInfoIfPresent()?.ToString(indent: indent) ?? ""
        if (!out.isEmpty()) {
            out += "\n"
        }
        out += IndentToString(indent) + GetAttributeInfo().ToString() + GetIdentifier()
        if (!srcCodeIdentifier.isEmpty()) {
            out += "[" + srcCodeIdentifier + "]"
        }
        return out + ": " + typeText
    }
}

public abstract class GlobalValue <: Value {
    private var srcCodeIdentifier: String
    private var rawMangledName: String
    private var packageName: String
    internal var declaredParent: Option<CustomTypeDef> = None
    private var storedFeatures: Option<ArrayList<String>> = None
    private var annoInfo: Option<AnnoInfo> = None
    private var linkage: Linkage = Linkage.EXTERNAL

    public init(kind: ValueKind, ty: Option<Type>, identifier: String, srcCodeIdentifier: String,
        rawMangledName: String, packageName: String) {
        super(ty, identifier, kind)
        this.srcCodeIdentifier = srcCodeIdentifier
        this.rawMangledName = rawMangledName
        this.packageName = packageName
    }

    public func GetPackageName(): String {
        return packageName
    }

    public override func GetSrcCodeIdentifier(): String {
        return srcCodeIdentifier
    }

    public func SetSrcCodeIdentifier(name: String): Unit {
        srcCodeIdentifier = name
    }

    public func GetRawMangledName(): String {
        return rawMangledName
    }

    public func SetRawMangledName(name: String): Unit {
        rawMangledName = name
    }

    public func GetFeatures(): ArrayList<String> {
        return storedFeatures?.clone() ?? ArrayList<String>(0)
    }

    public func SetFeatures(newFeatures: ArrayList<String>): Unit {
        if (newFeatures.isEmpty()) {
            storedFeatures = None
            return
        }
        let features = ArrayList<String>(newFeatures.size)
        for (feature in newFeatures) {
            if (!features.contains(feature)) { features.add(feature) }
        }
        sort(features)
        storedFeatures = Some(features)
    }

    public func AddFeature(feature: String): Unit {
        let features = storedFeatures ?? ArrayList<String>(1)
        if (!features.contains(feature)) {
            features.add(feature)
            sort(features)
            storedFeatures = Some(features)
        }
    }

    public func GetParentCustomTypeDef(): Option<CustomTypeDef> {
        return declaredParent
    }

    public func SetOuterDeclaredOrExtendedDef(def: CustomTypeDef): Unit {
        declaredParent = def
    }

    public func IsSrcCodeImported(): Bool

    func GetAnnoInfoIfPresent(): Option<AnnoInfo> {
        synchronized(declarationLocks[nodeId % declarationLocks.size]) { return annoInfo }
    }

    public func GetAnnoInfo(): AnnoInfo {
        synchronized(declarationLocks[nodeId % declarationLocks.size]) {
            if (annoInfo.isNone()) { annoInfo = Some(AnnoInfo()) }
            return annoInfo.getOrThrow()
        }
    }

    public func SetAnnoInfo(info: AnnoInfo): Unit {
        synchronized(declarationLocks[nodeId % declarationLocks.size]) { annoInfo = Some(info) }
    }

    public func SetLinkage(value: Linkage): Unit {
        linkage = value
    }

    public func GetLinkage(): Linkage {
        return linkage
    }

    public func SetLinkTypeInfo(linkType: BasicLinkage): Unit {
        Set<LinkTypeInfo, BasicLinkage>(linkType)
    }

    public func GetLinkTypeInfo(): BasicLinkage {
        return Get<LinkTypeInfo, BasicLinkage>()
    }

    public func GlobalValueCommentToString(): String {
        let result = ArrayList<String>()
        result.add(BaseCommentToString())
        if (!srcCodeIdentifier.isEmpty()) {
            result.add("srcCodeIdentifier: " + srcCodeIdentifier)
        }
        if (!rawMangledName.isEmpty()) {
            result.add("rawMangledName: " + rawMangledName)
        }
        if (!packageName.isEmpty()) {
            result.add("packageName: " + packageName)
        }
        if (let Some(parent) <- declaredParent) {
            result.add("declaredParent: " + parent.GetIdentifier())
        }
        if (let Some(features) <- storedFeatures) {
            result.add("features: {" + JoinStrings(features, ", ") + "}")
        }
        return JoinStrings(result, ", ")
    }
}

// C++ include/cangjie/CHIR/AST2CHIR/AST2CHIR.h:465 annotationTargets keys by GlobalVar* identity. The
// Equatable/Hashable view exposes that pointer identity as the inherited nodeId.
public class GlobalVar <: GlobalValue & Hashable & Equatable<GlobalVar> {
    private var initializer: Option<Value> = None

    public init(ty: Type, identifier: String, srcCodeIdentifier: String, rawMangledName: String, packageName: String) {
        super(ValueKind.KIND_GLOBALVAR, ty, identifier, srcCodeIdentifier, rawMangledName, packageName)
    }

    public operator func ==(right: GlobalVar): Bool {
        return nodeId == right.nodeId
    }

    public operator func !=(right: GlobalVar): Bool {
        return nodeId != right.nodeId
    }

    public override func AsGlobalVar(): Option<GlobalVar> { return this }

    public override func IsSrcCodeImported(): Bool {
        return TestAttr(Attribute.IMPORTED) && initializer.isSome()
    }

    public func IsLocalConst(): Bool {
        return TestAttr(Attribute.CONST) && TestAttr(Attribute.COMPILER_ADD)
    }

    public func GetInitializerValue(): Option<Value> {
        return initializer
    }

    public func SetInitializer(value: LiteralValue): Unit {
        initializer = value
    }

    public func GetInitializer(): Option<LiteralValue> {
        if (let Some(value) <- initializer) {
            return value as LiteralValue
        }
        return None
    }

    public func SetInitFunc(value: Function): Unit {
        initializer = value
    }

    func ClearInitializer(): Unit { initializer = None }

    public func GetInitFunc(): Option<Function> {
        if (let Some(value) <- initializer) {
            return value as Function
        }
        return None
    }

    public override func ToString(indent: Int64): String {
        var out = AddNewLineOrNot(GetAnnoInfo().ToString(indent: indent))
        out += IndentToString(indent) + GetAttributeInfo().ToString() + GetIdentifier() + ": " +
            GetType().getOrThrow().ToString()
        if (let Some(initValue) <- GetInitializer()) {
            out += " = " + initValue.ToString(0)
        } else if (let Some(fn) <- GetInitFunc()) {
            out += " = " + fn.GetIdentifier() + "()"
        }
        out += CommentToString(GlobalValueCommentToString())
        return out
    }
}

// C++ AnalysisWrapper.h:179 keys results by const Function* identity. The
// Equatable/Hashable view exposes that pointer identity as the inherited nodeId.
public class Function <: GlobalValue & Hashable & Equatable<Function> {
    private var funcKind: FuncKind = FuncKind.DEFAULT
    // Set while the translator has queued a definition for arena emission.
    protected var hasPendingBody: Bool = false
    private var params: Option<ArrayList<Parameter>> = None
    private var storedGenerics: Option<ArrayList<GenericType>> = None
    var genericDecl: Option<Function> = None
    private var paramDftValHostParam: Option<Parameter> = None
    var blockId: UInt64 = 0u64
    var blockGroupId: UInt64 = 0u64
    var localId: UInt64 = 0u64
    private var propLocation: DebugLocation = DebugLocation()
    var originalLambdaInfo: Option<FuncSigInfo> = None
    private var isCFFIWrapper: Bool = false

    public init(funcType: FuncType, identifier: String, srcCodeIdentifier: String, rawMangledName: String,
        packageName: String, genericTypeParams!: ArrayList<GenericType> = ArrayList<GenericType>(0)) {
        super(ValueKind.KIND_FUNC, funcType, identifier, srcCodeIdentifier, rawMangledName, packageName)
        if (!genericTypeParams.isEmpty()) { storedGenerics = Some(genericTypeParams.clone()) }
    }

    public operator func ==(right: Function): Bool {
        return nodeId == right.nodeId
    }

    public operator func !=(right: Function): Bool {
        return nodeId != right.nodeId
    }

    public override func AsFunction(): Option<Function> { return this }

    public func IsConstructor(): Bool {
        return (funcKind == FuncKind.CLASS_CONSTRUCTOR || funcKind == FuncKind.STRUCT_CONSTRUCTOR ||
            funcKind == FuncKind.PRIMAL_CLASS_CONSTRUCTOR || funcKind == FuncKind.PRIMAL_STRUCT_CONSTRUCTOR) &&
            !TestAttr(Attribute.STATIC)
    }

    public func IsFinalizer(): Bool { return funcKind == FuncKind.FINALIZER }
    public func IsGVInit(): Bool { return funcKind == FuncKind.GLOBALVAR_INIT }
    public func IsLambda(): Bool { return funcKind == FuncKind.LAMBDA }
    public func IsStaticInit(): Bool {
        return (funcKind == FuncKind.CLASS_CONSTRUCTOR || funcKind == FuncKind.STRUCT_CONSTRUCTOR) &&
            GetSrcCodeIdentifier() == "static.init"
    }

    public func GetFuncKind(): FuncKind { return funcKind }

    public func SetFuncKind(kind: FuncKind): Unit {
        funcKind = kind
    }

    public func GetGenericDecl(): Option<Function> { return genericDecl }
    public func SetGenericDecl(decl: Function): Unit { genericDecl = decl }

    public func AddGenericTypeParam(param: GenericType): Unit {
        GetGenericTypeParamsRef().add(param)
    }

    public func GetGenericTypeParams(): ArrayList<GenericType> {
        synchronized(declarationLocks[nodeId % declarationLocks.size]) {
            return storedGenerics?.clone() ?? ArrayList<GenericType>(0)
        }
    }

    func ResetGenericTypeParams(params: ArrayList<GenericType>): Unit {
        if (params.isEmpty() && storedGenerics.isNone()) { return }
        let list = GetGenericTypeParamsRef()
        list.clear()
        list.add(all: params)
    }

    public func GetGenericTypeParamsRef(): ArrayList<GenericType> {
        synchronized(declarationLocks[nodeId % declarationLocks.size]) {
            if (storedGenerics.isNone()) { storedGenerics = Some(ArrayList<GenericType>(0)) }
            return storedGenerics.getOrThrow()
        }
    }

    public func SetOriginalLambdaInfo(info: FuncSigInfo): Unit {
        if (funcKind != FuncKind.LAMBDA) {
            throw IllegalArgumentException("original lambda info requires lambda function")
        }
        originalLambdaInfo = info
    }

    public func GetOriginalLambdaType(): Option<FuncType> {
        if (funcKind == FuncKind.LAMBDA) {
            if (let Some(info) <- originalLambdaInfo) {
                return info.funcType
            }
            return None
        }
        return GetFuncType()
    }

    public func GetOriginalGenericTypeParams(): ArrayList<GenericType> {
        if (funcKind == FuncKind.LAMBDA) {
            if (let Some(info) <- originalLambdaInfo) {
                return info.GetGenericTypeParams()
            }
            return ArrayList<GenericType>()
        }
        return GetGenericTypeParams()
    }

    public func IsFastNative(): Bool { return TestAttr(Attribute.FAST_NATIVE) }
    public func SetFastNative(fastNative: Bool): Unit {
        if (fastNative) { EnableAttr(Attribute.FAST_NATIVE) } else { DisableAttr(Attribute.FAST_NATIVE) }
    }

    public func IsCFFIWrapper(): Bool { return isCFFIWrapper }
    public func SetCFFIWrapper(isWrapper: Bool): Unit {
        isCFFIWrapper = isWrapper
    }

    public func GetParamDftValHostParam(): Option<Parameter> { return paramDftValHostParam }
    public func GetParamDftValHostFunc(): Option<Function> {
        if (let Some(param) <- paramDftValHostParam) { return param.GetOwnerFunc() }
        return None
    }
    public func SetParamDftValHostParam(param: Parameter): Unit {
        paramDftValHostParam = param
        param.paramDftValFunc = this
    }
    public func ClearParamDftValHostFunc(): Unit {
        if ((let Some(param) <- paramDftValHostParam) && (let Some(fn) <- param.paramDftValFunc) && refEq(fn, this)) {
            param.paramDftValFunc = None
        }
        paramDftValHostParam = None
    }

    public func GenerateLocalId(): UInt64 {
        let id = localId
        localId++
        return id
    }

    public func GetPropLocation(): DebugLocation { return propLocation }
    public func SetPropLocation(loc: DebugLocation): Unit { propLocation = loc }

    public func GetNumOfParams(): Int64 { return params?.size ?? 0 }

    public func GetFuncType(): Option<FuncType> {
        if (let Some(ty) <- GetType()) {
            return ty as FuncType
        }
        return None
    }

    public func GetReturnType(): Option<Type> {
        if (let Some(funcTy) <- GetFuncType()) {
            return funcTy.GetReturnType()
        }
        return None
    }

    public func GetOverrideSrcFuncType(): Option<FuncType> { return Get<OverrideSrcFuncType, Option<FuncType>>() }
    public func SetOverrideSrcFuncType(funcTy: FuncType): Unit {
        Set<OverrideSrcFuncType, Option<FuncType>>(Some(funcTy))
    }
    public func ClearOverrideSrcFuncType(): Unit { Remove<OverrideSrcFuncType>() }

    public func GetWrappedRawMethod(): Option<Function> { return Get<WrappedRawMethod, Option<Function>>() }
    public func SetWrappedRawMethod(method: Function): Unit { Set<WrappedRawMethod, Option<Function>>(Some(method)) }
    public func AddParam(param: Parameter): Unit {
        if (params.isNone()) { params = Some(ArrayList<Parameter>(1)) }
        params.getOrThrow().add(param)
        param.SetOwnerFunc(this)
    }

    public func RemoveParams(): Unit {
        params = None
    }

    public func GetParam(index: Int64): Parameter {
        return params.getOrThrow()[index]
    }

    public func GetParams(): ArrayList<Parameter> {
        return params?.clone() ?? ArrayList<Parameter>(0)
    }

    public func GetParentCustomTypeOrExtendedType(): Option<Type> {
        if (let Some(def) <- GetParentCustomTypeDef()) {
            return def.GetType()
        }
        return None
    }

    public func GetOuterDeclaredOrExtendedDef(): Option<CustomTypeDef> {
        let declaredParent = GetParentCustomTypeDef() ?? return None
        if (let Some(extendDef) <- (declaredParent as ExtendDef)) {
            if (let Some(extendedType) <- extendDef.GetExtendedType()) {
                if (let Some(customTy) <- (extendedType as CustomType)) {
                    return customTy.GetCustomTypeDef()
                }
            }
            return None
        }
        return declaredParent
    }

    public func IsMemberFunc(): Bool {
        return GetParentCustomTypeDef().isSome()
    }

    public func IsStructMethod(): Bool {
        if (let Some(outerDef) <- GetOuterDeclaredOrExtendedDef()) {
            return outerDef.IsStruct()
        }
        return false
    }

    public func IsInExtend(): Bool {
        if (let Some(def) <- GetParentCustomTypeDef()) {
            return def.GetCustomKind() == CustomDefKind.TYPE_EXTEND
        }
        return false
    }

    public func IsCFunc(): Bool {
        if (let Some(valueTy) <- GetType()) {
            return valueTy.IsCFunc()
        }
        return false
    }

    public func IsPureAbstract(): Bool {
        return TestAttr(Attribute.ABSTRACT) && !hasPendingBody
    }

    public override func IsSrcCodeImported(): Bool {
        return TestAttr(Attribute.IMPORTED) && hasPendingBody
    }

    public override func ToString(indent: Int64): String {
        var out = AddNewLineOrNot(GetAnnoInfo().ToString(indent: indent))
        out += IndentToString(indent) + GetAttributeInfo().ToString()
        if (IsFastNative()) {
            out += "[fastNative] "
        }
        if (IsCFFIWrapper()) {
            out += "[CFFIWrapper] "
        }
        let genericTypeParams = GetGenericTypeParams()
        let params = GetParams()
        out += "Func " + GetIdentifier() + TypeVecToString("<", genericTypeParams, ">") + "("
        for (param in params) {
            out += "\n" + param.ToString(indent + 1)
        }
        if (!params.isEmpty()) {
            out += "\n" + IndentToString(indent)
        }
        out += "): " + GetReturnType().getOrThrow().ToString()
        let comments = ArrayList<String>()
        let globalValueComment = GlobalValueCommentToString()
        if (!globalValueComment.isEmpty()) {
            comments.add(globalValueComment)
        }
        let genericConstraints = GetGenericTypeConstaintsStr(genericTypeParams)
        if (!genericConstraints.isEmpty()) {
            comments.add(genericConstraints)
        }
        if (funcKind != FuncKind.DEFAULT) {
            comments.add("kind: " + FuncKindName(funcKind))
        }
        if (let Some(genericFunction) <- genericDecl) {
            comments.add("genericDecl: " + genericFunction.GetIdentifier())
        }
        if (let Some(hostFunction) <- GetParamDftValHostFunc()) {
            comments.add("paramDftValHostFunc: " + hostFunction.GetIdentifier())
        }
        if (funcKind == FuncKind.LAMBDA) {
            comments.add("originalLambdaInfo: " + originalLambdaInfo.getOrThrow().ToString())
        }
        if (!propLocation.IsInvalidPos()) {
            comments.add("propLoc: " + propLocation.ToString())
        }
        out += CommentToString(comments)
        return out
    }
}
