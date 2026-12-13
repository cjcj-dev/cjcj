package cjcj::chir

import cjcj::ast.IsExternalForeign

import std.collection.*
import cjcj::ast.ASTKind
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.Decl as AstDecl
import cjcj::ast.FuncDecl as AstFuncDecl
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.MakeRange as BasicMakeRange
import cjcj::basic.Position as BasicPosition
import cjcj::basic.Range as BasicRange
import cjcj::utils.{ANY_NAME, CJC_ABORT, CJC_ASSERT, CJC_NULLPTR_CHECK, CORE_PACKAGE_NAME, FileUtil, OBJECT_NAME}

// C++: CHIR/Utils/Utils.h:119.
public let GV_PKG_INIT_ONCE_FLAG: String = "$has_applied_pkg_init_func"

public func GetNameOfDefinedPackage(funcDecl: AstFuncDecl): String {
    if (let Some(outerDecl) <- funcDecl.outerDecl) {
        if (let Some(genericDecl) <- outerDecl.genericDecl) {
            return genericDecl.fullPackageName
        }
    }
    if (let Some(genericDecl) <- funcDecl.genericDecl) {
        return genericDecl.fullPackageName
    }
    return funcDecl.fullPackageName
}

public func IsCoreObject(def: CustomTypeDef): Bool {
    return CheckCustomTypeDefIsExpected(def, CORE_PACKAGE_NAME, OBJECT_NAME)
}

public func IsCoreAny(def: CustomTypeDef): Bool {
    return CheckCustomTypeDefIsExpected(def, CORE_PACKAGE_NAME, ANY_NAME)
}

public func IsClosureConversionEnvClass(def: ClassDef): Bool {
    return def.Get<IsAutoEnvClass, Bool>()
}

public func IsCapturedClass(def: ClassDef): Bool {
    return def.Get<IsCapturedClassInCC, Bool>()
}

public func GetFuncTypeFromAutoEnvBaseDef(autoEnvBaseDef: ClassDef): (String, FuncType) {
    let methods = autoEnvBaseDef.GetMethods()
    CJC_ASSERT(methods.size == 1)
    return (methods[0].GetSrcCodeIdentifier(), methods[0].GetFuncType().getOrThrow())
}

public func GetFuncTypeWithoutThisPtrFromAutoEnvBaseType(autoEnvBaseType: ClassType): (ArrayList<Type>, Type) {
    let typeArgs = autoEnvBaseType.GetGenericArgs()
    if (typeArgs.isEmpty()) {
        let (_, funcType) = GetFuncTypeFromAutoEnvBaseDef(autoEnvBaseType.GetClassDef())
        let paramTypes = funcType.GetParamTypes()
        paramTypes.remove(at: 0)
        return (paramTypes, funcType.GetReturnType())
    }
    let paramTypes = ArrayList<Type>()
    var idx: Int64 = 0
    while (idx < typeArgs.size - 1) {
        paramTypes.add(typeArgs[idx])
        idx++
    }
    return (paramTypes, typeArgs[typeArgs.size - 1])
}

public func GetBuiltinTypeWithVTable(ty: BuiltinType, builder: CHIRBuilder): BuiltinType {
    if (ty.IsCPointer()) {
        return builder.context.GetCPointerTy(builder.context.GetUnitTy())
    }
    return ty
}

public func TryGetFromCache<T>(key: String, cache: HashMap<String, Value>): Option<T> where T <: Value {
    let value = cache.get(key) ?? return None
    return value as T
}

public func AdjustVarInitType(funcType: FuncType, outerDecl: AstDecl, builder: CHIRBuilder,
    chirType: CHIRType): FuncType {
    let params = funcType.GetParamTypes()
    let paramsTy = ArrayList<Type>()
    let thisTy = chirType.TranslateType(outerDecl.GetTy().getOrThrow())
    if (outerDecl.astKind == ASTKind.STRUCT_DECL) {
        paramsTy.add(builder.context.GetRefTy(thisTy))
    } else {
        paramsTy.add(thisTy)
    }
    for (param in params) {
        paramsTy.add(param)
    }
    return builder.context.GetFuncTy(paramsTy, funcType.GetReturnType())
}

public type OptEffectCHIRMap = HashMap<Value, HashSet<Value>>

public func GetInstMapFromCustomDefAndParent(def: CustomTypeDef,
    instMap: HashMap<Int64, (GenericType, Type)>, builder: CHIRBuilder): Unit {
    if (def.IsExtend()) {
        for (parentInterfaceTy in def.GetImplementedInterfaceTys()) {
            let parentInterfaceDef = parentInterfaceTy.GetCustomTypeDef()
            let parentInterfaceDefGenericParams = parentInterfaceDef.GetGenericTypeParams()
            let instParentInterfaceTy =
                (ReplaceRawGenericArgType(parentInterfaceTy, instMap, builder) as ClassType).getOrThrow()
            let parentInterfaceTypeGenericArgs = instParentInterfaceTy.GetGenericArgs()
            var idx: Int64 = 0
            while (idx < parentInterfaceDefGenericParams.size) {
                let genericParam = parentInterfaceDefGenericParams[idx]
                if (!instMap.contains(genericParam.objectId)) {
                    instMap[genericParam.objectId] = (genericParam, parentInterfaceTypeGenericArgs[idx])
                }
                idx++
            }
            parentInterfaceTy.GetInstMap(instMap, builder)
        }
    } else {
        (def.GetType().getOrThrow() as CustomType).getOrThrow().GetInstMap(instMap, builder)
    }
}

// C++: CHIR/Utils/Utils.cpp:1050-1127.
public func GetVisiableGenericTypes(value: Function, result: ArrayList<GenericType>): Unit {
    var insertIdx: Int64 = 0
    for (genericType in value.GetGenericTypeParams()) {
        result.add(genericType, at: insertIdx)
        insertIdx++
    }
    if (let Some(parentDef) <- value.GetParentCustomTypeDef()) {
        insertIdx = 0
        for (genericType in parentDef.GetGenericTypeParams()) {
            result.add(genericType, at: insertIdx)
            insertIdx++
        }
    }
}

// C++: CHIR/Utils/Utils.cpp:839-872.
public func GetOutDefDeclaredTypes(innerDef: Function): ArrayList<Type> {
    let visibleGenericTypes = ArrayList<GenericType>()
    GetVisiableGenericTypes(innerDef, visibleGenericTypes)
    let instArgs = ArrayList<Type>()
    for (genericType in visibleGenericTypes) {
        instArgs.add(genericType)
    }
    if (let Some(parentCustomTypeDef) <- innerDef.GetParentCustomTypeDef()) {
        if (let Some(extendDef) <- (parentCustomTypeDef as ExtendDef)) {
            var idx: Int64 = 0
            while (idx < extendDef.GetGenericTypeParams().size) {
                instArgs.remove(at: 0)
                idx++
            }
            let extendTypeArgs = extendDef.GetExtendedType().getOrThrow().GetTypeArgs()
            idx = 0
            for (typeArg in extendTypeArgs) {
                instArgs.add(typeArg, at: idx)
                idx++
            }
        }
    }
    return instArgs
}

private func GetMemberVarIndex(def: CustomTypeDef, varName: String): Int64 {
    let vars = def.GetAllInstanceVars()
    var idx = vars.size
    while (idx > 0) {
        idx--
        if (vars[idx].name == varName) {
            return idx
        }
    }
    CJC_ABORT()
    throw IllegalStateException("member variable is not available")
}

public func GetInstMemberTypeByName(rootType: CustomType, names: ArrayList<String>,
    builder: CHIRBuilder): Type {
    return GetInstMemberTypeByNameCheckingReadOnly(rootType, names, builder)[0]
}

public func GetInstMemberTypeByNameCheckingReadOnly(rootType: CustomType, names: ArrayList<String>,
    builder: CHIRBuilder): (Type, Bool) {
    if (names.isEmpty()) {
        CJC_ABORT()
        return (rootType, false)
    }
    let customTypeDef = rootType.GetCustomTypeDef()
    let idx = GetMemberVarIndex(customTypeDef, names[0])
    let isReadOnly = customTypeDef.GetAllInstanceVars()[idx].TestAttr(Attribute.READONLY)
    let memberTy = rootType.GetInstantiatedMemberTys(builder)[idx]
    if (names.size > 1) {
        let pureMemberTy = memberTy.StripAllRefs()
        if (pureMemberTy.IsNominal()) {
            let subNames = names.clone()
            subNames.remove(at: 0)
            let (memberType, isMemberReadOnly) = GetInstMemberTypeByNameCheckingReadOnly(
                (pureMemberTy as CustomType).getOrThrow(), subNames, builder)
            return (memberType, isReadOnly || isMemberReadOnly)
        } else if (pureMemberTy.IsGeneric()) {
            let subNames = names.clone()
            subNames.remove(at: 0)
            let (memberType, isMemberReadOnly) = GetInstMemberTypeByNameCheckingReadOnly(
                (pureMemberTy as GenericType).getOrThrow(), subNames, builder)
            return (memberType, isReadOnly || isMemberReadOnly)
        } else {
            CJC_ABORT()
        }
    }
    return (memberTy, isReadOnly)
}

public func GetInstMemberTypeByNameCheckingReadOnly(rootType: GenericType, names: ArrayList<String>,
    builder: CHIRBuilder): (Type, Bool) {
    var concreteType: Option<Type> = None
    for (upperBound in rootType.GetUpperBounds()) {
        let upperBoundCustomType = (upperBound.StripAllRefs() as CustomType).getOrThrow()
        if (upperBoundCustomType.GetCustomTypeDef().IsClassLike()) {
            if (concreteType.isNone()) {
                concreteType = upperBound
            } else if (upperBoundCustomType.IsEqualOrSubTypeOf(concreteType.getOrThrow(), builder)) {
                concreteType = upperBound
            }
        }
    }
    CJC_NULLPTR_CHECK(concreteType)
    return GetInstMemberTypeByNameCheckingReadOnly(
        (concreteType.getOrThrow().StripAllRefs() as CustomType).getOrThrow(), names, builder)
}

public func GetSuperTypesRecusively(subType: Type, builder: CHIRBuilder): ArrayList<ClassType> {
    let result = ArrayList<ClassType>()
    if (let Some(customType) <- (subType as CustomType)) {
        return customType.GetSuperTypesRecusively(builder)
    } else if (let Some(builtinType) <- (subType as BuiltinType)) {
        return builtinType.GetSuperTypesRecusively(builder)
    } else if (let Some(genericType) <- (subType as GenericType)) {
        for (upperBound in genericType.GetUpperBounds()) {
            let classType = (upperBound.StripAllRefs() as ClassType).getOrThrow()
            var containsClass = false
            for (item in result) {
                if (item == classType) {
                    containsClass = true
                    break
                }
            }
            if (!containsClass) {
                result.add(classType)
            }
            for (parent in GetSuperTypesRecusively(classType, builder)) {
                var containsParent = false
                for (item in result) {
                    if (item == parent) {
                        containsParent = true
                        break
                    }
                }
                if (!containsParent) {
                    result.add(parent)
                }
            }
        }
    } else {
        CJC_ABORT()
    }
    return result
}

public func ToPosInfo(loc: DebugLocation, isPrintFileName!: Bool = false): String {
    let beginPos = loc.GetBeginPos()
    let fileName = if (isPrintFileName) { FileUtil.GetFileName(loc.GetAbsPath()) + "," } else { "" }
    return " at [" + fileName + beginPos.line.toString() + "," + beginPos.column.toString() + "]"
}

public func ToPosition(loc: DebugLocation): BasicPosition {
    let begin = loc.GetBeginPos()
    return BasicPosition(UInt64(loc.GetFileID()), Int64(begin.line), Int64(begin.column))
}

public func ToRange(loc: DebugLocation): BasicRange {
    let begin = loc.GetBeginPos()
    let end = loc.GetEndPos()
    let beginPos = BasicPosition(UInt64(loc.GetFileID()), Int64(begin.line), Int64(begin.column))
    let endPos = BasicPosition(UInt64(loc.GetFileID()), Int64(end.line), Int64(end.column))
    return BasicMakeRange(beginPos, endPos)
}

public func ToRangeIfNotZero(loc: DebugLocation): (Bool, BasicRange) {
    let begin = loc.GetBeginPos()
    let end = loc.GetEndPos()
    let beginPos = BasicPosition(UInt64(loc.GetFileID()), Int64(begin.line), Int64(begin.column))
    let endPos = BasicPosition(UInt64(loc.GetFileID()), Int64(end.line), Int64(end.column))
    let range = BasicMakeRange(beginPos, endPos)
    if (!beginPos.IsZero() && !endPos.IsZero()) {
        return (true, range)
    }
    return (false, range)
}

public func GetDebugPos(expr: Base): (Bool, BasicRange) {
    let warningRange = ToRangeIfNotZero(expr.GetDebugLocationInfoForWarning())
    if (warningRange[0]) {
        return warningRange
    }
    return ToRangeIfNotZero(expr.GetDebugLocation())
}

public func IsCrossPackage(pos: BasicPosition, currentPackage: String, diag: BasicDiagnosticEngine): Bool {
    let source = diag.GetSourceManager().GetSource(pos.fileID)
    if (let Some(packageName) <- source.packageName) {
        if (currentPackage != packageName) {
            return true
        }
    }
    return false
}

public func CheckCustomTypeDefIsExpected(def: CustomTypeDef, packageName: String, defSrcCodeName: String): Bool {
    var pkgName = def.GetPackageName()
    if (let Some(genericDecl) <- def.GetGenericDecl()) {
        pkgName = genericDecl.GetPackageName()
    }
    return pkgName == packageName && def.GetSrcCodeIdentifier() == defSrcCodeName
}

// Managed class constructors forward the receiver returned by Object.init.
// Foreign entry points and value-type constructors retain their own ABI.
public func ConstructorReturnsReceiver(decl: AstFuncDecl): Bool {
    if (!decl.TestAttr(AstAttribute.CONSTRUCTOR) ||
        decl.TestAttr(AstAttribute.STATIC) || IsExternalForeign(decl)) {
        return false
    }
    let owner = decl.outerDecl ?? return false
    return owner.astKind == ASTKind.CLASS_DECL
}

public func ConstructorReturnsReceiver(fn: Function): Bool {
    return !fn.IsStaticInit() && !fn.TestAttr(Attribute.STATIC) && !fn.TestAttr(Attribute.FOREIGN) &&
        (fn.GetFuncKind() == FuncKind.CLASS_CONSTRUCTOR ||
            fn.GetFuncKind() == FuncKind.PRIMAL_CLASS_CONSTRUCTOR)
}

public func ReturnTypeShouldBeVoid(fn: Function): Bool {
    return fn.IsGVInit() || fn.IsFinalizer() ||
        (fn.IsConstructor() && !fn.TestAttr(Attribute.STATIC) && !ConstructorReturnsReceiver(fn))
}

public func GetMethodIdxInAutoEnvObject(methodName: String): UInt64 {
    var methodIdx = 0u64
    if (methodName == "$GenericVirtualFunc") {
        methodIdx = 0u64
    } else if (methodName == "$InstVirtualFunc") {
        methodIdx = 1u64
    } else {
        CJC_ABORT()
    }
    return methodIdx
}

public func MangleMethodName(methodName: String, funcTy: FuncType, omitFirstArg!: Bool = false): String {
    var res = methodName + "("
    let paramTys = funcTy.GetParamTypes()
    var idx = if (omitFirstArg) { 1 } else { 0 }
    while (idx < paramTys.size) {
        res += paramTys[idx].ToString() + " "
        idx++
    }
    res += ")"
    return res
}

public func JoinStrings(values: ArrayList<String>, delimiter: String): String {
    var out = ""
    var idx: Int64 = 0
    while (idx < values.size) {
        if (idx > 0) {
            out += delimiter
        }
        out += values[idx]
        idx++
    }
    return out
}

// C++: CHIR/Utils/Utils.cpp:1159-1177.
public func IsStructOrExtendMethod(value: Value): Bool {
    let functionValue = (value as Function) ?? return false
    let declaredParent = functionValue.GetParentCustomTypeDef() ?? return false
    if (declaredParent.GetCustomKind() == CustomDefKind.TYPE_STRUCT) {
        return true
    } else if (let Some(extendDef) <- (declaredParent as ExtendDef)) {
        if (let Some(extendedType) <- extendDef.GetExtendedType()) {
            return extendedType.IsStruct()
        }
    }
    return false
}
