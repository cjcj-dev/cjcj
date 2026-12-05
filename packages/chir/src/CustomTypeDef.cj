package cjcj::chir

import std.collection.*
import std.sync.Mutex
import cjcj::basic.Linkage as BasicLinkage
import cjcj::utils.CJC_ASSERT

// Legacy getters expose mutable objects. Serialize first access so concurrent
// readers always receive the same object without a mutex allocation per node.
private let metadataInitMutex = Mutex()

public class MemberVarInfo {
    public var name: String
    public var rawMangledName: String
    public var ty: Type
    public var attributeInfo: AttributeInfo = AttributeInfo()
    public var loc: DebugLocation = DebugLocation()
    private var storedAnno: Option<AnnoInfo> = None
    public mut prop annoInfo: AnnoInfo {
        get() {
            synchronized(metadataInitMutex) {
                if (let Some(info) <- storedAnno) { return info }
                let info = AnnoInfo()
                storedAnno = Some(info)
                return info
            }
        }
        set(value) { synchronized(metadataInitMutex) { storedAnno = Some(value) } }
    }

    func ClearAnnoInfo(): Unit { synchronized(metadataInitMutex) { storedAnno = None } }

    func GetAnnoInfoIfPresent(): Option<AnnoInfo> {
        synchronized(metadataInitMutex) { return storedAnno }
    }
    public var initializerFunc: Option<Function> = None
    public var outerDef: Option<CustomTypeDef> = None
    public var isStatic: Bool
    public var isReadOnly: Bool

    public init(name: String, ty: Type, isStatic!: Bool = false, isReadOnly!: Bool = false,
        rawMangledName!: String = "") {
        this.name = name
        this.rawMangledName = rawMangledName
        this.ty = ty
        this.isStatic = isStatic
        this.isReadOnly = isReadOnly
        if (isStatic) {
            attributeInfo.Enable(Attribute.STATIC)
        }
        if (isReadOnly) {
            attributeInfo.Enable(Attribute.READONLY)
        }
    }

    public func TestAttr(attr: Attribute): Bool {
        return attributeInfo.Test(attr)
    }

    public func IsImmutable(): Bool {
        return isReadOnly || attributeInfo.Test(Attribute.READONLY) || attributeInfo.Test(Attribute.CONST)
    }
}

public class FuncSigInfo {
    public var funcName: String
    public var funcType: FuncType
    public let genericTypeParams: ArrayList<GenericType> = ArrayList<GenericType>(0)

    public init(funcType: FuncType, funcName!: String = "",
        genericTypeParams!: ArrayList<GenericType> = ArrayList<GenericType>()) {
        this.funcName = funcName
        this.funcType = funcType
        for (param in genericTypeParams) {
            this.genericTypeParams.add(param)
        }
    }

    public func GetGenericTypeParams(): ArrayList<GenericType> {
        let out = ArrayList<GenericType>()
        for (param in genericTypeParams) {
            out.add(param)
        }
        return out
    }

    public func ToStringBrief(): String {
        let genericTypeArgs = ArrayList<Type>()
        for (genericTypeParam in genericTypeParams) {
            genericTypeArgs.add(genericTypeParam)
        }
        return FuncCallType(funcType, funcName: funcName, genericTypeArgs: genericTypeArgs).ToString()
    }

    public func ToString(): String {
        var out = ToStringBrief()
        let constraints = GetGenericTypeConstaintsStr(genericTypeParams)
        if (!constraints.isEmpty()) {
            out += " " + constraints
        }
        return out
    }

    public func Dump(): Unit {
        println(ToString())
    }
}

public class FuncCallType {
    public var funcName: String
    public var funcType: FuncType
    public let genericTypeArgs: ArrayList<Type> = ArrayList<Type>(0)

    public init(funcType: FuncType, funcName!: String = "",
        genericTypeArgs!: ArrayList<Type> = ArrayList<Type>()) {
        this.funcName = funcName
        this.funcType = funcType
        for (arg in genericTypeArgs) {
            this.genericTypeArgs.add(arg)
        }
    }

    public func ToString(): String {
        let genericTypeText = TypeVecToString("<", genericTypeArgs, ">")
        let paramText = TypeVecToString("", funcType.GetParamTypes(), "")
        return "@" + funcName + genericTypeText + "(" + paramText + ") -> " +
            funcType.GetReturnType().ToString()
    }

    public func Dump(): Unit {
        println(ToString())
    }
}

public class VirtualMethodInfo {
    private var condition: FuncSigInfo
    private var instance: Option<Function>
    private let attr: AttributeInfo = AttributeInfo()
    private var originalType: FuncType
    private var parentType: Type
    private var returnType: Type

    public init(condition: FuncSigInfo, method: Function, attr: AttributeInfo, originalType: FuncType,
        parentType: Type, returnType: Type) {
        this(condition, Some(method), attr, originalType, parentType, returnType)
    }

    public init(condition: FuncSigInfo, method: Option<Function>, attr: AttributeInfo, originalType: FuncType,
        parentType: Type, returnType: Type) {
        this.condition = condition
        instance = method
        this.attr.CopyFrom(attr)
        this.originalType = originalType
        this.parentType = parentType
        this.returnType = returnType
    }

    public func GetAttributeInfo(): AttributeInfo {
        return AttributeInfo(attr)
    }

    public func GetCondition(): FuncSigInfo {
        return condition
    }

    public func GetGenericTypeParams(): ArrayList<GenericType> {
        return condition.GetGenericTypeParams()
    }

    public func GetInstParentType(): Type {
        return parentType
    }

    public func GetMethodInstRetType(): Type {
        return returnType
    }

    public func GetMethodName(): String {
        return condition.funcName
    }

    public func GetMethodSigType(): FuncType {
        return condition.funcType
    }

    public func GetOriginalFuncType(): FuncType {
        return originalType
    }

    public func GetVirtualMethod(): Option<Function> {
        return instance
    }

    public func ToString(indent: Int64): String {
        return IndentToString(indent) + condition.ToStringBrief() + " => " +
            instance.getOrThrow().GetIdentifier()
    }

    public func Dump(): Unit {
        println(ToString(0))
    }

    public func SetFuncName(newName: String): Unit {
        condition.funcName = newName
    }

    public func SetInstParentType(newParentTy: Type): Unit {
        parentType = newParentTy
    }

    public func SetOriginalFuncType(newFuncType: FuncType): Unit {
        originalType = newFuncType
    }

    public func SetVirtualMethod(newFunc: Option<Function>): Unit {
        instance = newFunc
    }

    public func UpdateInstanceAttributeInfo(): Unit {
        attr.CopyFrom(instance.getOrThrow())
    }

    public func UpdateMethodInfo(newInfo: VirtualMethodInfo): Unit {
        instance = newInfo.instance
        attr.CopyFrom(newInfo.attr)
        originalType = newInfo.originalType
        parentType = newInfo.parentType
        returnType = newInfo.returnType
    }

    public func ConvertPrivateType(convertFuncParamsAndRetType: (FuncType) -> FuncType,
        convertType: (Type) -> Type): Unit {
        condition.funcType = convertFuncParamsAndRetType(condition.funcType)
        if (let Some(fn) <- instance) {
            fn.SetType(convertFuncParamsAndRetType(fn.GetFuncType().getOrThrow()))
        }
        originalType = convertFuncParamsAndRetType(originalType)
        parentType = convertType(parentType)
        returnType = convertType(returnType)
    }

    public func FuncSigIsMatched(other: FuncSigInfo, builder: CHIRBuilder): Bool {
        let args = ArrayList<Type>()
        for (ty in other.genericTypeParams) { args.add(ty) }
        return FuncSigIsMatched(FuncCallType(other.funcType, funcName: other.funcName, genericTypeArgs: args),
            HashMap<Int64, Type>(), builder)
    }

    public func FuncSigIsMatched(other: FuncCallType, replaceTable: HashMap<Int64, Type>,
        builder: CHIRBuilder): Bool {
        if (condition.funcName != other.funcName) {
            return false
        }
        let genericParamTys = condition.funcType.GetParamTypes()
        let instArgTys = other.funcType.GetParamTypes()
        if (genericParamTys.size != instArgTys.size) {
            return false
        }
        let genericTypeParams = condition.GetGenericTypeParams()
        let funcInstTypeArgs = other.genericTypeArgs
        if (genericTypeParams.size != funcInstTypeArgs.size) {
            return false
        }
        let localReplaceTable = HashMap<Int64, Type>()
        for ((key, value) in replaceTable) {
            localReplaceTable[key] = value
        }
        var idx: Int64 = 0
        while (idx < genericTypeParams.size) {
            localReplaceTable[genericTypeParams[idx].objectId] = funcInstTypeArgs[idx]
            idx++
        }
        var paramIdx: Int64 = 0
        while (paramIdx < genericParamTys.size) {
            let declaredInstType = ReplaceRawGenericArgType(genericParamTys[paramIdx], localReplaceTable, builder)
            if (paramIdx == 0 && !TestAttr(Attribute.STATIC)) {
                if (declaredInstType.StripAllRefs().GetModalInfo() != instArgTys[0].StripAllRefs().GetModalInfo()) {
                    return false
                }
            } else if (!ParamTypeIsEquivalent(declaredInstType, instArgTys[paramIdx])) {
                return false
            }
            paramIdx++
        }
        return true
    }

    public func TestAttr(attr: Attribute): Bool {
        return this.attr.Test(attr)
    }
}

public class VTableInType {
    private var srcParentType: Option<ClassType> = None
    static let empty = VTableInType(sharedEmpty: true)
    private var sharedEmpty: Bool = false
    private let virtualMethods: ArrayList<VirtualMethodInfo> = ArrayList<VirtualMethodInfo>(0)

    public init() {}

    private init(sharedEmpty!: Bool) { this.sharedEmpty = sharedEmpty }

    public init(parentType: ClassType) {
        srcParentType = parentType
    }

    public init(parentType: ClassType, methods: ArrayList<VirtualMethodInfo>) {
        srcParentType = parentType
        for (method in methods) {
            virtualMethods.add(method)
        }
    }

    public func GetMethodNum(): Int64 {
        return virtualMethods.size
    }

    public func GetModifiableVirtualMethods(): ArrayList<VirtualMethodInfo> {
        if (sharedEmpty) { throw IllegalStateException("cannot modify a missing vtable") }
        return virtualMethods
    }

    public func GetSrcParentType(): Option<ClassType> {
        return srcParentType
    }

    public func GetVirtualMethods(): ArrayList<VirtualMethodInfo> {
        let out = ArrayList<VirtualMethodInfo>()
        for (method in virtualMethods) {
            out.add(method)
        }
        return out
    }

    public func AppendNewMethod(newMethod: VirtualMethodInfo): Unit {
        if (sharedEmpty) { throw IllegalStateException("cannot modify a missing vtable") }
        virtualMethods.add(newMethod)
    }

    public func ConvertPrivateType(convertFuncParamsAndRetType: (FuncType) -> FuncType,
        convertType: (Type) -> Type): Unit {
        if (let Some(parentTy) <- srcParentType) {
            srcParentType = (convertType(parentTy) as ClassType).getOrThrow()
        }
        for (method in virtualMethods) {
            method.ConvertPrivateType(convertFuncParamsAndRetType, convertType)
        }
    }

    public func IsEmpty(): Bool {
        return srcParentType.isNone()
    }

    public func ToString(indent: Int64): String {
        if (IsEmpty()) {
            return ""
        }
        var curIndent = indent
        var out = IndentToString(curIndent) + srcParentType.getOrThrow().ToString() + " {\n"
        curIndent++
        for (funcInfo in virtualMethods) {
            out += funcInfo.ToString(curIndent) + "\n"
        }
        curIndent--
        out += IndentToString(curIndent) + "}\n"
        return out
    }

    public func Dump(): Unit {
        print(ToString(0))
    }
}

public class VTableInDef {
    private var srcParentIndex: Option<HashMap<Int64, Int64>> = None
    private let vtables: ArrayList<VTableInType> = ArrayList<VTableInType>(0)

    public init() {}

    public func GetExpectedTypeVTable(srcParentType: ClassType): VTableInType {
        synchronized(metadataInitMutex) {
            if ((let Some(indices) <- srcParentIndex) && (let Some(index) <- indices.get(srcParentType.objectId))) {
                return vtables[index]
            }
            return VTableInType.empty
        }
    }

    public func GetModifiableTypeVTables(): ArrayList<VTableInType> {
        return vtables
    }

    public func GetTypeVTables(): ArrayList<VTableInType> {
        let out = ArrayList<VTableInType>()
        for (vtable in vtables) {
            out.add(vtable)
        }
        return out
    }

    public func ToString(indent: Int64): String {
        if (vtables.isEmpty()) {
            return ""
        }
        var curIndent = indent
        var out = IndentToString(curIndent) + "vtable {\n"
        curIndent++
        for (vtableInType in vtables) {
            out += vtableInType.ToString(curIndent)
        }
        curIndent--
        out += IndentToString(curIndent) + "}\n"
        return out
    }

    public func Dump(): Unit {
        print(ToString(0))
    }

    // Both Add overloads hold metadataInitMutex through publication AND the
    // corresponding index/list update. GenerateVTable builds an unpublished
    // table; operations on a borrowed mutable list require exclusive access.
    private func EnsureParentIndex(): HashMap<Int64, Int64> {
        if (let Some(indices) <- srcParentIndex) { return indices }
        let indices = HashMap<Int64, Int64>()
        srcParentIndex = Some(indices)
        return indices
    }

    @When[test]
    func HasParentIndex(): Bool { synchronized(metadataInitMutex) { return srcParentIndex.isSome() } }

    public func AddNewItemToTypeVTable(srcParent: ClassType, funcInfo: VirtualMethodInfo): Unit {
        synchronized(metadataInitMutex) {
            let indices = EnsureParentIndex()
            if (let Some(index) <- indices.get(srcParent.objectId)) {
                vtables[index].AppendNewMethod(funcInfo)
            } else {
                vtables.add(VTableInType(srcParent))
                indices[srcParent.objectId] = vtables.size - 1
                vtables[vtables.size - 1].AppendNewMethod(funcInfo)
            }
        }
    }

    public func AddNewItemToTypeVTable(srcParent: ClassType, funcInfos: ArrayList<VirtualMethodInfo>): Unit {
        synchronized(metadataInitMutex) {
            let indices = EnsureParentIndex()
            CJC_ASSERT(!indices.contains(srcParent.objectId))
            vtables.add(VTableInType(srcParent, funcInfos))
            indices[srcParent.objectId] = vtables.size - 1
        }
    }

    public func UpdateItemInTypeVTable(srcClassTy: ClassType, index: Int64, newFunc: Option<Function>,
        newParentTy: Option<Type>, newName: String): Unit {
        for (vtableIt in vtables) {
            let srcParentType = vtableIt.GetSrcParentType() ?? continue
            if (srcParentType != srcClassTy) {
                continue
            }
            let methodInfo = vtableIt.GetModifiableVirtualMethods()[index]
            methodInfo.SetVirtualMethod(newFunc)
            if (let Some(fn) <- newFunc) {
                methodInfo.SetOriginalFuncType(fn.GetFuncType().getOrThrow())
            }
            if (let Some(parentTy) <- newParentTy) {
                methodInfo.SetInstParentType(parentTy)
            }
            if (!newName.isEmpty()) {
                methodInfo.SetFuncName(newName)
            }
        }
    }

    public func ConvertPrivateType(convertFuncParamsAndRetType: (FuncType) -> FuncType,
        convertType: (Type) -> Type): Unit {
        // Exclusive conversion phase: the callback also rewrites the table contents.
        for (vtable in vtables) {
            vtable.ConvertPrivateType(convertFuncParamsAndRetType, convertType)
        }
        let indices = srcParentIndex ?? return ()
        let newTypeMap = HashMap<Int64, Int64>()
        for ((_, value) in indices) {
            let srcParentType = vtables[value].GetSrcParentType().getOrThrow()
            newTypeMap[srcParentType.objectId] = value
        }
        srcParentIndex = Some(newTypeMap)
    }
}

public class VTableSearchRes {
    public var instSrcParentType: Option<ClassType> = None
    public var halfInstSrcParentType: Option<ClassType> = None
    public var originalFuncType: Option<FuncType> = None
    public var instance: Option<Function> = None
    public var originalDef: Option<CustomTypeDef> = None
    public let genericTypeParams: ArrayList<GenericType> = ArrayList<GenericType>(0)
    public var attr: AttributeInfo = AttributeInfo()
    public var offset: UInt64 = 0u64

    public init() {}
}

private func MethodLookupName(method: Function): String {
    (method.GetWrappedRawMethod() ?? method).GetSrcCodeIdentifier()
}

// Method declarations and wrapper links are fixed while body workers run.
// Retain overload order and leave the signature and modal checks to the caller.
class BodyMethodIndex {
    private let methods = HashMap<Int64, HashMap<String, ArrayList<Function>>>()
    private let empty = ArrayList<Function>()

    init(pkg: Package) {
        for (def in pkg.GetAllCustomTypeDef()) {
            let names = HashMap<String, ArrayList<Function>>()
            for (method in def.GetMethods()) {
                let name = MethodLookupName(method)
                if (let Some(group) <- names.get(name)) { group.add(method) }
                else { names[name] = ArrayList<Function>([method]) }
            }
            methods[def.nodeId] = names
        }
    }

    func Find(def: CustomTypeDef, name: String): Option<ArrayList<Function>> {
        let names = methods.get(def.nodeId) ?? return None
        return Some(names.get(name) ?? empty)
    }
}

public open class CustomTypeDef <: Base & Hashable & Equatable<CustomTypeDef> {
    private let customKind: CustomDefKind
    public let packageName: String
    public let identifier: String
    private var srcCodeIdentifier: String
    public let genericTypeParams: ArrayList<GenericType> = ArrayList<GenericType>(0)
    public var customType: Option<CustomType> = None
    var genericDecl: Option<CustomTypeDef> = None
    private let instanceVars: ArrayList<MemberVarInfo> = ArrayList<MemberVarInfo>(0)
    private let staticVars: ArrayList<GlobalVar> = ArrayList<GlobalVar>(0)
    private let methods: ArrayList<Function> = ArrayList<Function>(0)
    public let implementedInterfaceTys: ArrayList<ClassType> = ArrayList<ClassType>(0)
    let extends: ArrayList<ExtendDef> = ArrayList<ExtendDef>(0)
    private var vtable: Option<VTableInDef> = None
    private var varInitializationFunc: Option<Function> = None
    private var annoInfo: Option<AnnoInfo> = None

    public init(packageName: String, identifier: String) {
        this(packageName, identifier, identifier, CustomDefKind.TYPE_STRUCT)
    }

    public init(packageName: String, identifier: String, srcCodeIdentifier: String, kind: CustomDefKind) {
        super()
        this.customKind = kind
        this.packageName = packageName
        this.identifier = identifier
        this.srcCodeIdentifier = srcCodeIdentifier
    }

    public operator func ==(right: CustomTypeDef): Bool {
        return nodeId == right.nodeId
    }

    public operator func !=(right: CustomTypeDef): Bool {
        return nodeId != right.nodeId
    }

    public func GetCustomKind(): CustomDefKind {
        return customKind
    }

    public func GetIdentifier(): String {
        return identifier
    }

    public func GetIdentifierWithoutPrefix(): String {
        if (identifier.size > 0 && (identifier[0] == b'_' || identifier[0] == b'@')) {
            return identifier[1..]
        }
        return identifier
    }

    public func GetSrcCodeIdentifier(): String {
        return srcCodeIdentifier
    }

    public func SetSrcCodeIdentifier(name: String): Unit {
        srcCodeIdentifier = name
    }

    public func GetPackageName(): String {
        return packageName
    }

    public func GetFullName(): String {
        if (packageName.isEmpty()) {
            return identifier
        }
        return packageName + "." + identifier
    }

    public func AddGenericTypeParam(param: GenericType): Unit {
        genericTypeParams.add(param)
    }

    public open func GetType(): Option<Type> {
        if (let Some(ty) <- customType) {
            return ty
        }
        return None
    }

    public open func SetType(ty: CustomType): Unit {
        customType = ty
    }

    public open func GetGenericTypeParams(): ArrayList<GenericType> {
        let out = ArrayList<GenericType>()
        if ((this as ExtendDef).isSome()) {
            for (param in genericTypeParams) {
                out.add(param)
            }
            return out
        }
        if (TestAttr(Attribute.GENERIC)) {
            let customTy = (GetType().getOrThrow() as CustomType).getOrThrow()
            for (arg in customTy.GetGenericArgs()) {
                out.add((arg as GenericType).getOrThrow())
            }
        }
        return out
    }

    public func GetGenericTypeParamsRef(): ArrayList<GenericType> {
        return genericTypeParams
    }

    public func GetGenericTypeParamsOrStored(): ArrayList<GenericType> {
        let params = GetGenericTypeParams()
        // Some legacy shells store binders directly without marking the definition GENERIC.
        return if (params.isEmpty()) { GetGenericTypeParamsRef() } else { params }
    }

    public func IsGenericDef(): Bool {
        return !GetGenericTypeParams().isEmpty()
    }

    public open func IsClass(): Bool {
        if (!IsClassLike()) {
            return false
        }
        if (let Some(classDef) <- (this as ClassDef)) {
            return classDef.IsClass()
        }
        return false
    }

    public func IsClassLike(): Bool {
        return customKind == CustomDefKind.TYPE_CLASS
    }

    public func IsEnum(): Bool {
        return customKind == CustomDefKind.TYPE_ENUM
    }

    public func IsExtend(): Bool {
        return customKind == CustomDefKind.TYPE_EXTEND
    }

    public open func IsInterface(): Bool {
        if (!IsClassLike()) {
            return false
        }
        if (let Some(classDef) <- (this as ClassDef)) {
            return classDef.IsInterface()
        }
        return false
    }

    public func IsStruct(): Bool {
        return customKind == CustomDefKind.TYPE_STRUCT
    }

    public func AddImplementedInterfaceTy(interfaceTy: ClassType): Unit {
        let interfaceDef = interfaceTy.GetClassDef()
        CJC_ASSERT(interfaceDef.IsInterface())
        implementedInterfaceTys.add(interfaceTy)
    }

    public open func GetImplementedInterfaceDefs(): ArrayList<ClassDef> {
        let out = ArrayList<ClassDef>()
        for (interfaceTy in implementedInterfaceTys) {
            let interfaceDef = interfaceTy.GetClassDef()
            if (!ContainsClassDef(out, interfaceDef)) {
                out.add(interfaceDef)
            }
        }
        return out
    }

    public func GetImplementedInterfaceTys(): ArrayList<ClassType> {
        let out = ArrayList<ClassType>()
        for (interfaceTy in implementedInterfaceTys) {
            out.add(interfaceTy)
        }
        return out
    }

    public func GetImplementedInterfacesNum(): Int64 {
        return implementedInterfaceTys.size
    }

    public func GetSuperTypesInCurDef(): ArrayList<ClassType> {
        let out = ArrayList<ClassType>()
        if (let Some(classDef) <- (this as ClassDef)) {
            if (let Some(superClassTy) <- classDef.GetSuperClassTy()) {
                out.add(superClassTy)
            }
        }
        for (interfaceTy in implementedInterfaceTys) {
            out.add(interfaceTy)
        }
        return out
    }

    public func GetSuperTypesRecusively(builder: CHIRBuilder): ArrayList<ClassType> {
        let inheritanceList = ArrayList<ClassType>()
        for (interfaceTy in GetImplementedInterfaceTys()) {
            GetAllInstantiatedParentType(interfaceTy, builder, inheritanceList)
        }
        if (IsClassLike()) {
            let classDef = (this as ClassDef).getOrThrow()
            if (let Some(superClass) <- classDef.GetSuperClassTy()) {
                GetAllInstantiatedParentType(superClass, builder, inheritanceList)
            }
        }
        return inheritanceList
    }

    public func AddInstanceVar(info: MemberVarInfo): Unit {
        info.outerDef = this
        instanceVars.add(info)
    }

    public func GetInstanceVars(): ArrayList<MemberVarInfo> {
        return GetAllInstanceVars()
    }

    public func GetAllInstanceVars(): ArrayList<MemberVarInfo> {
        let out = ArrayList<MemberVarInfo>()
        if (let Some(classDef) <- (this as ClassDef)) {
            if (let Some(superDef) <- classDef.GetSuperClassDef()) {
                for (info in superDef.GetAllInstanceVars()) {
                    out.add(info)
                }
            }
        }
        for (info in instanceVars) {
            out.add(info)
        }
        return out
    }

    public func GetAllInstanceVarNum(): Int64 {
        return GetAllInstanceVars().size
    }

    public func GetInstanceVar(index: Int64): MemberVarInfo {
        return GetAllInstanceVars()[index]
    }

    public func GetDirectInstanceVarNum(): Int64 {
        return instanceVars.size
    }

    public func GetDirectInstanceVar(index: Int64): MemberVarInfo {
        return instanceVars[index]
    }

    public func GetDirectInstanceVars(): ArrayList<MemberVarInfo> {
        let out = ArrayList<MemberVarInfo>()
        for (info in instanceVars) {
            out.add(info)
        }
        return out
    }

    public func SetDirectInstanceVars(vars: ArrayList<MemberVarInfo>): Unit {
        instanceVars.clear()
        for (info in vars) {
            AddInstanceVar(info)
        }
    }

    public func AddStaticMemberVar(variable: GlobalVar): Unit {
        staticVars.add(variable)
        variable.SetOuterDeclaredOrExtendedDef(this)
    }

    public func GetStaticMemberVars(): ArrayList<GlobalVar> {
        let out = ArrayList<GlobalVar>()
        for (variable in staticVars) {
            out.add(variable)
        }
        return out
    }

    public func SetStaticMemberVars(vars: ArrayList<GlobalVar>): Unit {
        for (variable in staticVars) {
            variable.declaredParent = None
        }
        for (variable in vars) {
            variable.declaredParent = this
        }
        staticVars.clear()
        staticVars.add(all: vars)
    }

    public func GetVarInitializationFunc(): Option<Function> {
        return varInitializationFunc
    }

    public func SetVarInitializationFunc(fn: Option<Function>): Unit {
        varInitializationFunc = fn
    }

    public func AddMethod(method: Function): Unit {
        methods.add(method)
        method.SetOuterDeclaredOrExtendedDef(this)
    }

    public func GetMethods(): ArrayList<Function> {
        return methods.clone()
    }

    public func SetMethods(items: ArrayList<Function>): Unit {
        for (method in methods) {
            method.declaredParent = None
        }
        for (item in items) {
            item.declaredParent = this
        }
        methods.clear()
        methods.add(all: items)
    }

    public func AddExtend(extendDef: ExtendDef): Unit {
        extends.add(extendDef)
    }

    public func GetExtends(): ArrayList<ExtendDef> {
        let out = ArrayList<ExtendDef>()
        for (extendDef in extends) {
            out.add(extendDef)
        }
        return out
    }

    public func GetDefVTable(): VTableInDef {
        synchronized(metadataInitMutex) {
            if (let Some(table) <- vtable) { return table }
            let table = VTableInDef()
            vtable = Some(table)
            return table
        }
    }

    func GetVTableIfPresent(): Option<VTableInDef> {
        synchronized(metadataInitMutex) { return vtable }
    }

    public func GetModifiableDefVTable(): VTableInDef {
        return GetDefVTable()
    }

    public func SetVTable(table: VTableInDef): Unit {
        synchronized(metadataInitMutex) { vtable = Some(table) }
    }

    public func UpdateVtableItem(srcClassTy: ClassType, index: Int64, newFunc: Option<Function>,
        newParentTy: Option<Type>, newName: String): Unit {
        let table = GetVTableIfPresent() ?? return ()
        table.UpdateItemInTypeVTable(srcClassTy, index, newFunc, newParentTy, newName)
    }

    public func AddVtableItem(srcClassTy: ClassType, info: VirtualMethodInfo): Unit {
        let table = GetVTableIfPresent() ?? return ()
        for (vtableIt in table.GetModifiableTypeVTables()) {
            let srcParentType = vtableIt.GetSrcParentType() ?? continue
            if (srcParentType == srcClassTy) {
                vtableIt.AppendNewMethod(info)
            }
        }
    }

    public func GetExpectedFunc(funcName: String, funcType: FuncType, isStatic: Bool,
        replaceTable: HashMap<GenericType, Type>, funcInstTypeArgs: ArrayList<Type>, builder: CHIRBuilder,
        checkAbstractMethod: Bool): Option<Function> {
        CJC_ASSERT(!funcName.isEmpty())
        let indexed = builder.bodyMethods.flatMap({ index => index.Find(this, funcName) })
        let candidates = indexed ?? methods
        let instParamTys = funcType.GetParamTypes()
        var foundFunc: Option<Function> = None
        // Pass 1 compares parameter types exactly. Pass 2 runs only when pass 1 finds nothing and ignores
        // the outermost modal of non-receiver parameters: a call-site type may carry a concrete argument
        // without the declared `@local!` (e.g. `K @local!` with K = UInt32), while the receiver modal,
        // which is what distinguishes local-mode overloads, is still compared exactly.
        for (relaxed in [false, true]) {
        if (foundFunc.isSome()) { break }
        for (method in candidates) {
            if (isStatic != method.TestAttr(Attribute.STATIC)) {
                continue
            }
            if (indexed.isNone() && MethodLookupName(method) != funcName) {
                continue
            }
            let originalFuncParamTys = method.GetFuncType().getOrThrow().GetParamTypes()
            if (originalFuncParamTys.size != instParamTys.size) {
                continue
            }
            let genericTypeParams = method.GetGenericTypeParams()
            if (genericTypeParams.size != funcInstTypeArgs.size) {
                continue
            }
            let localReplaceTable = HashMap<GenericType, Type>()
            for ((key, value) in replaceTable) {
                localReplaceTable[key] = value
            }
            var genericIdx: Int64 = 0
            while (genericIdx < genericTypeParams.size) {
                localReplaceTable[genericTypeParams[genericIdx]] = funcInstTypeArgs[genericIdx]
                genericIdx++
            }
            var matched = true
            var paramIdx: Int64 = 0
            while (paramIdx < originalFuncParamTys.size) {
                let instType = ReplaceRawGenericArgType(originalFuncParamTys[paramIdx], localReplaceTable, builder)
                if (!isStatic && paramIdx == 0) {
                    if (instType.StripAllRefs().GetModalInfo() != instParamTys[0].StripAllRefs().GetModalInfo()) {
                        matched = false
                        break
                    }
                } else if (!instParamTys[paramIdx].IsGeneric() && !instType.IsEqual(instParamTys[paramIdx]) &&
                    !(relaxed && DataTypesMatchIgnoringModal(instType, instParamTys[paramIdx], builder))) {
                    matched = false
                    break
                }
                paramIdx++
            }
            if (matched) {
                if (let Some(rawFunc) <- method.GetWrappedRawMethod()) {
                    if (let Some(rawParent) <- rawFunc.GetParentCustomTypeDef()) {
                        if (rawParent == this) {
                            foundFunc = rawFunc
                        } else {
                            foundFunc = method
                        }
                    } else {
                        foundFunc = method
                    }
                } else {
                    foundFunc = method
                }
                break
            }
        }
        }
        let result = foundFunc ?? return None
        if (!checkAbstractMethod && result.TestAttr(Attribute.ABSTRACT)) {
            return None
        }
        let _ = builder
        return result
    }

    public func GetFuncIndexInVTable(funcCallType: FuncCallType, replaceTable: HashMap<Int64, Type>,
        builder: CHIRBuilder): ArrayList<VTableSearchRes> {
        let res = ArrayList<VTableSearchRes>()
        let candidateTypes = ArrayList<FuncType>()
        let table = GetVTableIfPresent() ?? return res
        for (vtableIt in table.GetTypeVTables()) {
            var methodIdx: Int64 = 0
            while (methodIdx < vtableIt.GetMethodNum()) {
                let funcInfo = vtableIt.GetVirtualMethods()[methodIdx]
                if (funcInfo.FuncSigIsMatched(funcCallType, replaceTable, builder)) {
                    let originalParentType = vtableIt.GetSrcParentType().getOrThrow()
                    let instSrcParentTy = ReplaceRawGenericArgType(originalParentType, replaceTable, builder)
                    let item = VTableSearchRes()
                    item.instSrcParentType = (instSrcParentTy as ClassType).getOrThrow()
                    item.halfInstSrcParentType = originalParentType
                    item.originalFuncType = funcInfo.GetOriginalFuncType()
                    item.instance = funcInfo.GetVirtualMethod()
                    item.originalDef = this
                    for (genericParam in funcInfo.GetGenericTypeParams()) {
                        item.genericTypeParams.add(genericParam)
                    }
                    item.attr = funcInfo.GetAttributeInfo()
                    item.offset = UInt64(methodIdx)
                    res.add(item)
                    let instTy = ReplaceRawGenericArgType(funcInfo.GetCondition().funcType, replaceTable, builder)
                    candidateTypes.add((instTy as FuncType).getOrThrow())
                }
                methodIdx++
            }
        }
        return GetWellMatchingResults(res, candidateTypes, builder)
    }

    // C++ CustomTypeDef::GetFuncIndexInVTable accepts GenericType* keys. This overload preserves that
    // interface for callers while the serialized-ID representation remains in the existing implementation.
    public func GetFuncIndexInVTable(funcCallType: FuncCallType, replaceTable: HashMap<GenericType, Type>,
        builder: CHIRBuilder): ArrayList<VTableSearchRes> {
        let idReplaceTable = HashMap<Int64, Type>()
        for ((genericTy, instTy) in replaceTable) {
            idReplaceTable[genericTy.objectId] = instTy
        }
        return GetFuncIndexInVTable(funcCallType, idReplaceTable, builder)
    }

    public func GetGenericDecl(): Option<CustomTypeDef> {
        return genericDecl
    }

    public func SetGenericDecl(decl: CustomTypeDef): Unit {
        genericDecl = decl
    }

    public func SetLinkTypeInfo(linkType: BasicLinkage): Unit {
        Set<LinkTypeInfo, BasicLinkage>(linkType)
    }

    public func CanBeInherited(): Bool {
        return IsInterface() || TestAttr(Attribute.VIRTUAL) || TestAttr(Attribute.ABSTRACT)
    }

    public func GetAnnoInfo(): AnnoInfo {
        synchronized(metadataInitMutex) {
            if (let Some(info) <- annoInfo) { return info }
            let info = AnnoInfo()
            annoInfo = Some(info)
            return info
        }
    }

    func ClearAnnoInfo(): Unit { synchronized(metadataInitMutex) { annoInfo = None } }

    func GetAnnoInfoIfPresent(): Option<AnnoInfo> {
        synchronized(metadataInitMutex) { return annoInfo }
    }

    public func SetAnnoInfo(info: AnnoInfo): Unit {
        synchronized(metadataInitMutex) { annoInfo = Some(info) }
    }

    protected open func AddExtraComment(): String {
        return ""
    }

    protected open func CustomTypeDefTitleToString(): String {
        let kind = if (IsInterface()) {
            "interface"
        } else if (IsClass()) {
            "class"
        } else if (IsStruct()) {
            "struct"
        } else if (IsEnum()) {
            "enum"
        } else if (IsExtend()) {
            "extend"
        } else {
            ""
        }
        return kind + " " + GetIdentifier() + TypeVecToString("<", GetGenericTypeParams(), ">")
    }

    protected func GenericInsArgsToString(ty: CustomType): String {
        return TypeVecToString("<", ty.GetGenericArgs(), ">", delimiter: ", ")
    }

    private func ParentToString(): String {
        let parentTys = GetSuperTypesInCurDef()
        if (parentTys.isEmpty()) {
            return ""
        }
        return " <: " + TypeVecToString("", parentTys, "", delimiter: " & ")
    }

    private func CommentToString(): String {
        let comments = ArrayList<String>()
        let baseComment = BaseCommentToString()
        if (!baseComment.isEmpty()) {
            comments.add(baseComment)
        }
        if (!GetSrcCodeIdentifier().isEmpty()) {
            comments.add("srcCodeIdentifier: " + GetSrcCodeIdentifier())
        }
        let params = GetGenericTypeParams()
        if (!params.isEmpty()) {
            let constraints = GetGenericTypeConstaintsStr(params)
            if (!constraints.isEmpty()) {
                comments.add("genericConstrains: " + constraints)
            }
        }
        if (let Some(decl) <- GetGenericDecl()) {
            comments.add("genericDecl: " + decl.GetIdentifier())
        }
        let extra = AddExtraComment()
        if (!extra.isEmpty()) {
            comments.add(extra)
        }
        return CommentToString(comments)
    }

    protected open func LocalVarToString(indent: Int64): String {
        var out = ""
        for (localVar in GetDirectInstanceVars()) {
            if (let Some(info) <- localVar.GetAnnoInfoIfPresent()) {
                out += AddNewLineOrNot(info.ToString(indent: indent))
            }
            out += IndentToString(indent) + localVar.attributeInfo.ToString()
            out += if (localVar.TestAttr(Attribute.READONLY)) { "let " } else { "var " }
            out += localVar.name + ": " + localVar.ty.ToString()
            let comments = ArrayList<String>()
            if (!localVar.loc.IsInvalidPos()) {
                comments.add("loc: " + localVar.loc.ToString())
            }
            if (let Some(initFunc) <- localVar.initializerFunc) {
                comments.add("initFunc: " + initFunc.GetIdentifier())
            }
            if (!localVar.rawMangledName.isEmpty()) {
                comments.add("rawMangledName: " + localVar.rawMangledName)
            }
            out += CommentToString(comments) + "\n"
        }
        return out
    }

    private func StaticVarToString(indent: Int64): String {
        var out = ""
        for (staticVar in GetStaticMemberVars()) {
            out += IndentToString(indent) + staticVar.SnapshotAttrs().ToString()
            out += if (staticVar.TestAttr(Attribute.READONLY)) { " let " } else { " var " }
            out += staticVar.GetIdentifier() + ": " + staticVar.GetType().getOrThrow().ToString() + "\n"
        }
        return out
    }

    private func MethodToString(indent: Int64): String {
        var out = ""
        for (method in GetMethods()) {
            out += IndentToString(indent) + method.SnapshotAttrs().ToString()
            out += " func " + method.GetIdentifier() + ": " + method.GetType().getOrThrow().ToString() + "\n"
        }
        return out
    }

    public open func ToString(indent: Int64): String {
        let childIndent = indent + 1
        var out = if (let Some(info) <- GetAnnoInfoIfPresent()) { AddNewLineOrNot(info.ToString(indent: indent)) } else { "" }
        out += IndentToString(indent) + SnapshotAttrs().ToString() + CustomTypeDefTitleToString()
        out += ParentToString() + " {" + AddNewLineOrNot(CommentToString())
        out += LocalVarToString(childIndent)
        out += StaticVarToString(childIndent)
        out += MethodToString(childIndent)
        if (let Some(table) <- GetVTableIfPresent()) { out += table.ToString(childIndent) }
        out += "\n"
        out += "}"
        return out
    }

    public func ToString(): String {
        return ToString(0)
    }

    public func Dump(): Unit {
        println(ToString())
    }
}

func GetType(definition: CustomTypeDef): Option<Type> {
    if ((definition as ExtendDef).isSome()) {
        return None
    }
    return definition.GetType()
}

private func GetWellMatchingResults(candidateRes: ArrayList<VTableSearchRes>, candidateTypes: ArrayList<FuncType>,
    builder: CHIRBuilder): ArrayList<VTableSearchRes> {
    if (candidateRes.size <= 1) {
        return candidateRes.clone()
    }
    CJC_ASSERT(candidateRes.size == candidateTypes.size)
    let candidateNum = candidateTypes.size
    let targetMark = ArrayList<Bool>()
    var markIdx: Int64 = 0
    while (markIdx < candidateNum) {
        targetMark.add(true)
        markIdx++
    }
    var idx: Int64 = 0
    while (idx < candidateNum) {
        if (!targetMark[idx]) {
            idx++
            continue
        }
        var nextIdx = idx + 1
        while (nextIdx < candidateNum) {
            if (!targetMark[nextIdx]) {
                nextIdx++
                continue
            }
            let iToJ = candidateTypes[idx].IsEqualOrInstantiatedTypeOf(candidateTypes[nextIdx], builder)
            let jToI = candidateTypes[nextIdx].IsEqualOrInstantiatedTypeOf(candidateTypes[idx], builder)
            if (iToJ && !jToI) {
                targetMark[nextIdx] = false
            } else if (!iToJ && jToI) {
                targetMark[idx] = false
                break
            }
            nextIdx++
        }
        idx++
    }
    let result = ArrayList<VTableSearchRes>()
    let instances = HashSet<Function>()
    var resIdx: Int64 = 0
    while (resIdx < candidateNum) {
        if (targetMark[resIdx]) {
            result.add(candidateRes[resIdx])
            let function = candidateRes[resIdx].instance.getOrThrow()
            instances.add(function.GetWrappedRawMethod() ?? function)
        }
        resIdx++
    }
    CJC_ASSERT(!result.isEmpty())
    CJC_ASSERT(instances.size == 1)
    return result
}

private func CollectGenericReplaceTable(mayBeGeneric: Type, instType: Type,
    replaceTable: HashMap<Int64, Type>): Unit {
    if (let Some(genericType) <- (mayBeGeneric as GenericType)) {
        if (!replaceTable.contains(genericType.objectId)) {
            replaceTable[genericType.objectId] = instType
        }
    } else {
        let genericTypeArgs = mayBeGeneric.GetTypeArgs()
        let instTypeArgs = instType.GetTypeArgs()
        if (genericTypeArgs.size != instTypeArgs.size) {
            return
        }
        var typeIdx: Int64 = 0
        while (typeIdx < genericTypeArgs.size) {
            CollectGenericReplaceTable(genericTypeArgs[typeIdx], instTypeArgs[typeIdx], replaceTable)
            typeIdx++
        }
    }
}

public func GetFuncIndexInVTable(root: Type, funcCallType: FuncCallType,
    builder: CHIRBuilder): ArrayList<VTableSearchRes> {
    var result = ArrayList<VTableSearchRes>()
    if (let Some(genericTy) <- (root as GenericType)) {
        let upperBounds = genericTy.GetUpperBounds()
        CJC_ASSERT(!upperBounds.isEmpty())
        for (upperBound in upperBounds) {
            let upperClassType = ((upperBound as RefType).getOrThrow().GetBaseType() as ClassType).getOrThrow()
            result = GetFuncIndexInVTable(upperClassType, funcCallType, builder)
            if (!result.isEmpty()) {
                break
            }
        }
    } else if (let Some(customTy) <- (root as CustomType)) {
        let replaceTable = HashMap<Int64, Type>()
        let classInstArgs = customTy.GetTypeArgs()
        let classGenericArgs = customTy.GetCustomTypeDef().GetGenericTypeParams()
        if (!classGenericArgs.isEmpty()) {
            CJC_ASSERT(classInstArgs.size == classGenericArgs.size)
        }
        var genericIdx: Int64 = 0
        while (genericIdx < classGenericArgs.size) {
            replaceTable[classGenericArgs[genericIdx].objectId] = classInstArgs[genericIdx]
            genericIdx++
        }
        result = customTy.GetCustomTypeDef().GetFuncIndexInVTable(funcCallType, replaceTable, builder)
        if (!result.isEmpty()) {
            return result
        }
        for (extendDef in customTy.GetCustomTypeDef().GetExtends()) {
            replaceTable.clear()
            let extendedTyGenericArgs = extendDef.GetExtendedType().getOrThrow().GetTypeArgs()
            CJC_ASSERT(classInstArgs.size == extendedTyGenericArgs.size)
            var typeIdx: Int64 = 0
            while (typeIdx < classInstArgs.size) {
                CollectGenericReplaceTable(extendedTyGenericArgs[typeIdx], classInstArgs[typeIdx], replaceTable)
                typeIdx++
            }
            result = extendDef.GetFuncIndexInVTable(funcCallType, replaceTable, builder)
            if (!result.isEmpty()) {
                return result
            }
        }
    } else {
        let empty = HashMap<Int64, Type>()
        let extendDefs = root.GetExtends(builder)
        CJC_ASSERT(!extendDefs.isEmpty())
        for (extendDef in extendDefs) {
            result = extendDef.GetFuncIndexInVTable(funcCallType, empty, builder)
            if (!result.isEmpty()) {
                break
            }
        }
    }
    return result
}

public func TypeIsMatched(type1: Type, type2: Type): Bool {
    if (type1.GetTypeKind() != type2.GetTypeKind()) {
        return false
    }
    let typeArgs1 = type1.GetTypeArgs()
    let typeArgs2 = type2.GetTypeArgs()
    if (typeArgs1.size != typeArgs2.size) {
        return false
    }
    var typeIdx: Int64 = 0
    while (typeIdx < typeArgs1.size) {
        if (!TypeIsMatched(typeArgs1[typeIdx], typeArgs2[typeIdx])) {
            return false
        }
        typeIdx++
    }
    return true
}

public func VirMethodTypeIsMatched(type1: FuncType, type2: FuncType): Bool {
    let type1ParamTypes = type1.GetParamTypes()
    let type2ParamTypes = type2.GetParamTypes()
    if (type1ParamTypes.size != type2ParamTypes.size) {
        return false
    }
    var paramIdx: Int64 = 0
    while (paramIdx < type1ParamTypes.size) {
        if (!VirMethodParamTypeIsMatched(type1ParamTypes[paramIdx], type2ParamTypes[paramIdx])) {
            return false
        }
        paramIdx++
    }
    return VirMethodReturnTypeIsMatched(type1.GetReturnType(), type2.GetReturnType())
}

public func VirMethodParamTypeIsMatched(type1: Type, type2: Type): Bool {
    if ((type1.IsGeneric() || type1.IsRef() || type1.IsCJFunc()) &&
        (type2.IsGeneric() || type2.IsRef() || type2.IsCJFunc())) {
        return true
    }
    return TypeIsMatched(type1, type2)
}

public func VirMethodReturnTypeIsMatched(type1: Type, type2: Type): Bool {
    if (type1.IsGeneric() && type2.IsGeneric()) {
        return true
    }
    if ((type1.IsRef() || type1.IsCJFunc()) && (type2.IsRef() || type2.IsCJFunc())) {
        return true
    }
    return TypeIsMatched(type1, type2)
}

private func ContainsClassDef(values: ArrayList<ClassDef>, classDef: ClassDef): Bool {
    for (value in values) {
        if (value.nodeId == classDef.nodeId) {
            return true
        }
    }
    return false
}

public func ParamTypeIsEquivalent(paramType: Type, argType: Type): Bool {
    if (paramType.IsEqual(argType)) {
        return true
    }
    if (argType.IsNothing()) {
        return true
    }
    if (IsBoxRefTypeOf(argType, paramType) || IsBoxRefTypeOf(paramType, argType)) {
        return true
    }
    return MeetAutoEnvBase(argType.StripAllRefs(), paramType.StripAllRefs())
}

private func IsBoxRefTypeOf(ty: Type, baseType: Type): Bool {
    if (!ty.IsRef()) {
        return false
    }
    let refTy = (ty as RefType).getOrThrow()
    let boxType = refTy.GetBaseType()
    if (!boxType.IsBox()) {
        return false
    }
    return (boxType as BoxType).getOrThrow().GetBaseType().IsEqual(baseType)
}

private func MeetAutoEnvBase(subType: Type, superType: Type): Bool {
    if (!IsAutoEnvInstBase(subType) || !IsAutoEnvGenericBase(superType)) {
        return false
    }
    let subClassTy = (subType as ClassType) ?? return false
    let superClassTy = (superType as ClassType) ?? return false
    let subSuperTy = subClassTy.GetClassDef().GetSuperClassTy() ?? return false
    return subSuperTy.IsEqual(superClassTy)
}

// Type.cpp:80 IsAutoEnvInstBase = IsAutoEnvBase && argTys.empty();
// Type.cpp:71 IsAutoEnvBase = IsClosureConversionEnvClass(def) && def->TestAttr(ABSTRACT).
private func IsAutoEnvInstBase(ty: Type): Bool {
    if (let Some(customTy) <- (ty as CustomType)) {
        let def = customTy.GetCustomTypeDef()
        return def.Get<IsAutoEnvClass, Bool>() && def.TestAttr(Attribute.ABSTRACT) &&
            customTy.GetGenericArgs().isEmpty()
    }
    return false
}

// Type.cpp:85 IsAutoEnvGenericBase = IsAutoEnvBase && !argTys.empty().
private func IsAutoEnvGenericBase(ty: Type): Bool {
    if (let Some(customTy) <- (ty as CustomType)) {
        let def = customTy.GetCustomTypeDef()
        return def.Get<IsAutoEnvClass, Bool>() && def.TestAttr(Attribute.ABSTRACT) &&
            !customTy.GetGenericArgs().isEmpty()
    }
    return false
}

private func DataTypesMatchIgnoringModal(declared: Type, actual: Type, builder: CHIRBuilder): Bool {
    let actualData = actual.GetDataType(builder)
    return actualData.IsGeneric() || declared.GetDataType(builder).IsEqual(actualData)
}
