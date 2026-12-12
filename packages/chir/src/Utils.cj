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

// C++: CHIR/Utils/Utils.cpp:1034-1048.
public func GetTopLevelFunc(value: Value): Function {
    if (let Some(parameter) <- value.AsParameter()) {
        return parameter.GetTopLevelFunc().getOrThrow()
    } else if (let Some(localVar) <- value.AsLocalVar()) {
        return localVar.GetTopLevelFunc().getOrThrow()
    } else if (let Some(block) <- value.AsBlock()) {
        return block.GetTopLevelFunc().getOrThrow()
    } else if (let Some(blockGroup) <- value.AsBlockGroup()) {
        return blockGroup.GetTopLevelFunc().getOrThrow()
    }
    CJC_ABORT()
    throw IllegalStateException("GetTopLevelFunc called with unsupported value kind")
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

public func GetVisiableGenericTypes(value: LocalVar, result: ArrayList<GenericType>): Unit {
    let expr = value.GetExpr().getOrThrow()
    if (let Some(lambda) <- (expr as Lambda)) {
        var insertIdx: Int64 = 0
        for (genericType in lambda.GetGenericTypeParams()) {
            result.add(genericType, at: insertIdx)
            insertIdx++
        }
    }
    var curPos = expr.GetParentBlockGroup().getOrThrow()
    while (curPos.GetOwnerFunc().isNone()) {
        let ownedExpr = curPos.GetOwnerExpression().getOrThrow()
        if (let Some(lambda) <- (ownedExpr as Lambda)) {
            var insertIdx: Int64 = 0
            for (genericType in lambda.GetGenericTypeParams()) {
                result.add(genericType, at: insertIdx)
                insertIdx++
            }
            curPos = lambda.GetParentBlockGroup().getOrThrow()
        } else {
            curPos = ownedExpr.GetParentBlockGroup().getOrThrow()
        }
    }
    GetVisiableGenericTypes(curPos.GetOwnerFunc().getOrThrow(), result)
}

public func GetVisiableGenericTypes(value: Parameter, result: ArrayList<GenericType>): Unit {
    if (let Some(topLevelFunc) <- value.GetTopLevelFunc()) {
        GetVisiableGenericTypes(topLevelFunc, result)
    } else {
        GetVisiableGenericTypes(value.GetOwnerLambda().getOrThrow().GetResult().getOrThrow(), result)
    }
}

public func GetVisiableGenericTypes(value: BlockGroup, result: ArrayList<GenericType>): Unit {
    if (let Some(ownerFunc) <- value.GetOwnerFunc()) {
        GetVisiableGenericTypes(ownerFunc, result)
    } else {
        let parentLambda = (value.GetOwnerExpression().getOrThrow() as Lambda).getOrThrow()
        GetVisiableGenericTypes(parentLambda.GetResult().getOrThrow(), result)
    }
}

public func GetVisiableGenericTypes(value: Block, result: ArrayList<GenericType>): Unit {
    GetVisiableGenericTypes(value.GetParentBlockGroup().getOrThrow(), result)
}

public func GetVisiableGenericTypes(value: Value): ArrayList<GenericType> {
    let result = ArrayList<GenericType>()
    if (let Some(funcValue) <- value.AsFunction()) {
        GetVisiableGenericTypes(funcValue, result)
    } else if (let Some(block) <- value.AsBlock()) {
        GetVisiableGenericTypes(block, result)
    } else if (let Some(blockGroup) <- value.AsBlockGroup()) {
        GetVisiableGenericTypes(blockGroup, result)
    } else if (let Some(parameter) <- value.AsParameter()) {
        GetVisiableGenericTypes(parameter, result)
    } else if (let Some(localVar) <- value.AsLocalVar()) {
        GetVisiableGenericTypes(localVar, result)
    }
    return result
}

// C++: CHIR/Utils/Utils.cpp:839-872.
public func GetOutDefDeclaredTypes(innerDef: Value): ArrayList<Type> {
    let visibleGenericTypes = GetVisiableGenericTypes(innerDef)
    let instArgs = ArrayList<Type>()
    for (genericType in visibleGenericTypes) {
        instArgs.add(genericType)
    }
    var parentFunc = innerDef.AsFunction()
    if (parentFunc.isNone()) {
        parentFunc = Some(GetTopLevelFunc(innerDef))
    }
    if (let Some(parentCustomTypeDef) <- parentFunc.getOrThrow().GetParentCustomTypeDef()) {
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

private func GetInstParentType(candidate: ArrayList<ClassType>, callee: Function, args: ArrayList<Value>,
    builder: CHIRBuilder): ClassType {
    CJC_ASSERT(!candidate.isEmpty())
    if (candidate.size == 1) {
        return candidate[0]
    }
    let classDefs = HashSet<Int64>()
    for (parentTy in candidate) {
        classDefs.add(parentTy.GetClassDef().nodeId)
    }
    CJC_ASSERT(classDefs.size == 1)

    let offset: Int64 = if (callee.TestAttr(Attribute.STATIC)) { 0 } else { 1 }
    let argTypes = ArrayList<Type>()
    var argIdx = offset
    while (argIdx < args.size) {
        argTypes.add(args[argIdx].GetType().getOrThrow())
        argIdx++
    }
    let paramTypes = callee.GetFuncType().getOrThrow().GetParamTypes()
    if (!callee.TestAttr(Attribute.STATIC)) {
        paramTypes.remove(at: 0)
    }
    CJC_ASSERT(argTypes.size == paramTypes.size)
    // Pass 1 is the official exact match (Utils.cpp GetInstParentType @63bf237b). Pass 2 runs only when pass 1
    // finds nothing and compares each parameter by data type: a Local Mode argument carries an outermost modal
    // (`T @local!`) that the instantiated parameter of a candidate parent need not carry, which is the same
    // call-site/declaration split CustomTypeDef.GetExpectedFunc already resolves by data type.
    for (relaxed in [false, true]) {
        for (parentTy in candidate) {
            let res = parentTy.GetClassDef().GetType().getOrThrow().CalculateGenericTyMapping(parentTy)
            CJC_ASSERT(res[0])
            var argTypeMatched = true
            var paramIdx: Int64 = 0
            while (paramIdx < paramTypes.size) {
                let instType = ReplaceRawGenericArgType(paramTypes[paramIdx], res[1], builder)
                if (!ParamTypeIsEquivalent(instType, argTypes[paramIdx]) && !(relaxed &&
                    ParamTypeIsEquivalent(instType.GetDataType(builder), argTypes[paramIdx].GetDataType(builder)))) {
                    argTypeMatched = false
                    break
                }
                paramIdx++
            }
            if (argTypeMatched) {
                return parentTy
            }
        }
    }
    CJC_ABORT()
    throw IllegalStateException("instantiated parent type of callee is not available: " +
        DescribeInstParentMismatch(candidate, callee, argTypes, paramTypes, builder))
}

// Names every operand of the failed match so the failing call can be identified from the message alone.
private func DescribeInstParentMismatch(candidate: ArrayList<ClassType>, callee: Function, argTypes: ArrayList<Type>,
    paramTypes: ArrayList<Type>, builder: CHIRBuilder): String {
    var text = "callee=${callee.GetIdentifier()} type=${callee.GetFuncType().getOrThrow().ToString()} args=["
    var idx: Int64 = 0
    while (idx < argTypes.size) {
        text += (if (idx == 0) { "" } else { ", " }) + argTypes[idx].ToString()
        idx++
    }
    text += "]"
    for (parentTy in candidate) {
        let res = parentTy.GetClassDef().GetType().getOrThrow().CalculateGenericTyMapping(parentTy)
        text += " candidate=${parentTy.ToString()} params=["
        idx = 0
        while (idx < paramTypes.size) {
            text += (if (idx == 0) { "" } else { ", " }) + ReplaceRawGenericArgType(paramTypes[idx], res[1], builder).ToString()
            idx++
        }
        text += "]"
    }
    return text
}

public func GetInstParentType(instSubType: Type, genericParentType: Type, builder: CHIRBuilder): Type {
    if (!genericParentType.IsGenericRelated()) {
        return genericParentType
    }
    if (instSubType == genericParentType) {
        return genericParentType
    }
    let parentDerefType = genericParentType.StripAllRefs()
    var pair = parentDerefType.CalculateGenericTyMapping(instSubType)
    var res = pair[0]
    var replaceTable = pair[1]
    if (!res) {
        for (parent in GetSuperTypesRecusively(instSubType, builder)) {
            pair = parentDerefType.CalculateGenericTyMapping(parent)
            res = pair[0]
            replaceTable = pair[1]
            if (res) {
                break
            }
        }
    }
    CJC_ASSERT(res)
    return ReplaceRawGenericArgType(genericParentType, replaceTable, builder)
}

public func GetInstParentCustomTyOfCallee(value: Value, args: ArrayList<Value>, thisType: Option<Type>,
    builder: CHIRBuilder): Option<Type> {
    let callee = value.AsFunction() ?? return None
    if (!callee.IsMemberFunc()) {
        return None
    }

    var calleeParentDef = callee.GetParentCustomTypeDef().getOrThrow()
    let thisTy = thisType ?? return calleeParentDef.GetType()

    let calleeParentTy = calleeParentDef.GetType().getOrThrow()
    if (!calleeParentTy.IsBuiltinType() && calleeParentDef.IsExtend()) {
        calleeParentDef = (calleeParentTy as CustomType).getOrThrow().GetCustomTypeDef()
    }
    let derefThisType = thisTy.StripAllRefs()
    CJC_ASSERT(!(derefThisType.IsCustomType() && calleeParentDef.GetType().getOrThrow().IsBuiltinType()))
    let typeAndDefIsEquivalent = { ty: CustomType, def: CustomTypeDef =>
        let typeDef = ty.GetCustomTypeDef()
        if (typeDef.nodeId == def.nodeId) {
            true
        } else if (let Some(defTy) <- def.GetType()) {
            ty == defTy || typeDef.GetIdentifier() == def.GetIdentifier()
        } else {
            typeDef.GetIdentifier() == def.GetIdentifier()
        }
    }

    if (let Some(customType) <- (derefThisType as CustomType)) {
        if (typeAndDefIsEquivalent(customType, calleeParentDef)) {
            return Some(derefThisType)
        }
    } else if (let Some(builtinType) <- (derefThisType as BuiltinType)) {
        if (builtinType.IsSameTypeKind(calleeParentDef.GetType().getOrThrow())) {
            return Some(derefThisType)
        }
    } else if (let Some(genericType) <- (derefThisType as GenericType)) {
        // A modal generic view can have no upper bounds. Use the typed receiver
        // to recover the declaring class or one of its instantiated parents.
        var lookupType: Type = genericType
        if (!callee.TestAttr(Attribute.STATIC) && !args.isEmpty() &&
            (let Some(receiver) <- (args[0].GetType().getOrThrow().StripAllRefs() as ClassType)) &&
            genericType.GetUpperBounds().isEmpty()) {
            if (typeAndDefIsEquivalent(receiver, calleeParentDef)) {
                return Some(receiver)
            }
            lookupType = receiver
        }
        let genericParents = GetSuperTypesRecusively(lookupType, builder)
        let matchedGeneric = ArrayList<ClassType>()
        for (parentTy in genericParents) {
            if (typeAndDefIsEquivalent(parentTy, calleeParentDef)) {
                matchedGeneric.add(parentTy)
            }
        }
        CJC_ASSERT(!matchedGeneric.isEmpty())
        return Some(GetInstParentType(matchedGeneric, callee, args, builder))
    }

    let parentTypes = GetSuperTypesRecusively(derefThisType, builder)
    let matchedTypes = ArrayList<ClassType>()
    for (parentTy in parentTypes) {
        if (typeAndDefIsEquivalent(parentTy, calleeParentDef)) {
            matchedTypes.add(parentTy)
        }
    }
    if (matchedTypes.isEmpty()) {
        return Some(derefThisType)
    }
    return Some(GetInstParentType(matchedTypes, callee, args, builder))
}

public func ComputeUnsetVirtualMethodOffset(callee: Function, methodName: String): UInt64 {
    let def = callee.GetParentCustomTypeDef().getOrThrow()
    let defType = (def.GetType().getOrThrow() as ClassType).getOrThrow()
    let virtualMethods = def.GetDefVTable().GetExpectedTypeVTable(defType).GetVirtualMethods()
    var i: Int64 = 0
    while (i < virtualMethods.size) {
        let item = virtualMethods[i]
        if (let Some(method) <- item.GetVirtualMethod()) {
            if (method == callee && item.GetMethodName() == methodName) {
                return UInt64(i)
            }
        }
        i++
    }
    CJC_ABORT()
    throw IllegalStateException("virtual method offset is not available name=${methodName} owner=${defType.ToString()} callee=${callee.GetIdentifier()} type=${callee.GetFuncType().getOrThrow().ToString()}")
}

public func GetInstParentCustomTypeForApplyCallee(expr: Apply, builder: CHIRBuilder): Option<Type> {
    return GetInstParentCustomTyOfCallee(expr.GetCallee(), expr.GetArgs(), expr.GetThisType(), builder)
}

public func GetInstParentCustomTypeForAweCallee(expr: TryApply, builder: CHIRBuilder): Option<Type> {
    return GetInstParentCustomTyOfCallee(expr.GetCallee(), expr.GetArgs(), expr.GetThisType(), builder)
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

// Identity of the logical constructor receiver for definite-initialization and
// Reference access-strength checks. This is not a general alias analysis: only
// the compiler-owned return slot, casts and receiver-forwarding calls are admitted.
public func IsCurrentReceiver(value: Value, firstParam: Value): Bool {
    if (refEq(value, firstParam)) { return true }
    let fn: Option<Function> = if (let Some(param) <- firstParam.AsParameter()) { param.GetOwnerFunc() } else { None }
    if (let Some(owner) <- fn && owner.GetNumOfParams() > 0 && owner.GetParam(0) == firstParam) {
        return IsCurrentReceiver(value, firstParam, owner, owner.GetReturnValue())
    }
    return IsCurrentReceiver(value, firstParam, None, None)
}

public func IsCurrentReceiver(value: Value, firstParam: Parameter, fn: Function, returnSlot: Option<LocalVar>): Bool {
    return IsCurrentReceiver(value, firstParam, Some(fn), returnSlot)
}

private func IsCurrentReceiver(value: Value, firstParam: Value, fn: Option<Function>,
    returnSlot: Option<LocalVar>): Bool {
    if (refEq(value, firstParam)) {
        return true
    }
    let local = value.AsLocalVar() ?? return false
    let expr = local.GetExpr() ?? return false
    // A delegated `this(...)` passes the receiver through CastValueIfNeeded; for an exclave struct
    // constructor (`this @local!`) the parameter type differs from the plain RefTy, so the receiver
    // arrives as a CLASS_STATIC_CAST of the parameter (Translator.TranslateStructOrClassCtorCall).
    if (expr.GetExprKind() == ExprKind.CLASS_STATIC_CAST) {
        return IsCurrentReceiver(expr.GetOperand(0), firstParam, fn, returnSlot)
    }
    let owner = fn ?? return false
    if (!ConstructorReturnsReceiver(owner)) { return false }
    if (let Some(load) <- (expr as Load)) {
        let receiverSlot = returnSlot ?? return false
        return refEq(load.GetLocation(), receiverSlot)
    }
    let kind = expr.GetExprKind()
    if (kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY) {
        let callee = expr.GetOperand(0).AsFunction() ?? return false
        return ConstructorReturnsReceiver(callee) && expr.GetNumOfNonSuccessorOperands() > 1 &&
            IsCurrentReceiver(expr.GetOperand(1), firstParam, fn, returnSlot)
    }
    if (let Some(intrinsic) <- (expr as Intrinsic)) {
        return intrinsic.GetIntrinsicKind() == IntrinsicKind.REGISTER_FINALIZER &&
            IsCurrentReceiver(intrinsic.GetOperand(0), firstParam, fn, returnSlot)
    }
    return false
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

public func GetReachableSuccessors(block: Block): ArrayList<Block> {
    let successors = ArrayList<Block>()
    for (successor in block.GetSuccessors()) {
        if (!successor.TestAttr(Attribute.UNREACHABLE)) {
            successors.add(successor)
        }
    }
    return successors
}

private class VisitStackElem {
    public let block: Block
    public let successors: ArrayList<Block>

    public init(block: Block, successors: ArrayList<Block>) {
        this.block = block
        this.successors = successors
    }
}

public func TopologicalSort(entryBlock: Block): ArrayList<Block> {
    let result = ArrayList<Block>()
    if (entryBlock.TestAttr(Attribute.UNREACHABLE)) {
        return result
    }
    let visited = HashSet<Block>()
    let visitStack = ArrayList<VisitStackElem>()
    visited.add(entryBlock)
    visitStack.add(VisitStackElem(entryBlock, GetReachableSuccessors(entryBlock)))

    while (!visitStack.isEmpty()) {
        while (!visitStack[visitStack.size - 1].successors.isEmpty()) {
            let top = visitStack[visitStack.size - 1]
            let lastSuccessor = top.successors[top.successors.size - 1]
            top.successors.remove(at: top.successors.size - 1)
            if (!visited.contains(lastSuccessor)) {
                visited.add(lastSuccessor)
                visitStack.add(VisitStackElem(lastSuccessor, GetReachableSuccessors(lastSuccessor)))
            }
        }

        var shouldContinue = true
        while (shouldContinue && !visitStack.isEmpty()) {
            result.add(visitStack[visitStack.size - 1].block)
            visitStack.remove(at: visitStack.size - 1)
            shouldContinue = !visitStack.isEmpty() && visitStack[visitStack.size - 1].successors.isEmpty()
        }
    }
    result.reverse()
    return result
}
