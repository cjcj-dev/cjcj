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
import cjcj::utils.{ANY_NAME, CJC_ABORT, CJC_ASSERT, CJC_NULLPTR_CHECK, CORE_PACKAGE_NAME, FileUtil, OBJECT_NAME,
    STD_LIB_FUTURE}
import std.sync.*

// C++ Analysis/Utils.cpp:17-45.
private let g_superClassMap: HashMap<Type, ArrayList<ClassType>> = HashMap<Type, ArrayList<ClassType>>()
private let g_mtx: Mutex = Mutex()

private func GetAllFathers(clsTy: ClassType, builder: CHIRBuilder): ArrayList<ClassType> {
    synchronized(g_mtx) {
        if (let Some(fathers) <- g_superClassMap.get(clsTy)) {
            return fathers.clone()
        }
        let tys = ArrayList<ClassType>()
        let fathers = ArrayList<ClassType>()
        tys.add(clsTy)
        fathers.add(clsTy)

        var index: Int64 = 0
        while (index < tys.size) {
            let ty = tys[index]
            index++

            for (superType in ty.GetImplementedInterfaceTys(builder)) {
                tys.add(superType)
                fathers.add(superType)
            }

            if (let Some(superType) <- ty.GetSuperClassTy(builder: builder)) {
                tys.add(superType)
                fathers.add(superType)
            }
        }
        g_superClassMap[clsTy] = fathers.clone()
        return fathers
    }
}

public let ANY_TYPE: String = "ANY_TYPE"
public let NOT_CARE: String = "NOT_CARE"
// C++: CHIR/Utils/Utils.h:119.
public let GV_PKG_INIT_ONCE_FLAG: String = "$has_applied_pkg_init_func"
private let STD_PACKAGE_PREFIX: String = "std."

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

public func IsCoreFuture(def: CustomTypeDef): Bool {
    return CheckCustomTypeDefIsExpected(def, CORE_PACKAGE_NAME, STD_LIB_FUTURE)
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

// Generic AutoEnv arguments carry the data types. Their call-site modes are
// declared on the virtual method slots (after the implicit receiver).
func GetClosureCallType(base: ClassType, builder: CHIRBuilder): FuncType {
    let (params, ret) = GetFuncTypeWithoutThisPtrFromAutoEnvBaseType(base)
    if (base.GetGenericArgs().isEmpty()) {
        return builder.context.GetFuncTy(params, ret, modal: base.GetModalInfo())
    }
    let (_, method) = GetFuncTypeFromAutoEnvBaseDef(base.GetClassDef())
    CJC_ASSERT(method.GetNumOfParams() == params.size + 1)
    for (i in 0..params.size) {
        params[i] = builder.WithModal(params[i], method.GetParamType(i + 1).StripAllRefs().GetModalInfo())
    }
    let result = builder.WithModal(ret, method.GetReturnType().StripAllRefs().GetModalInfo())
    return builder.context.GetFuncTy(params, result, modal: base.GetModalInfo())
}

public func GetBuiltinTypeWithVTable(ty: BuiltinType, builder: CHIRBuilder): BuiltinType {
    if (ty.IsCPointer()) {
        return builder.context.GetCPointerTy(builder.context.GetUnitTy())
    }
    return ty
}

public func IsEnumSelectorType(ty: Type): Bool {
    return ty.GetTypeKind() == TypeKind.TYPE_UINT32 || ty.GetTypeKind() == TypeKind.TYPE_BOOLEAN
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

public class FuncInfo {
    public let funcName: String
    public let parentTy: String
    public let params: Array<String>
    public let returnTy: String
    public let pkgName: String

    public init(funcName: String, parentTy: String, params: Array<String>, returnTy: String, pkgName: String) {
        this.funcName = funcName
        this.parentTy = parentTy
        this.params = params
        this.returnTy = returnTy
        this.pkgName = pkgName
    }
}

public func MergeEffectMap(from: OptEffectCHIRMap, to: OptEffectCHIRMap): Unit {
    for ((value, fromValues) in from) {
        if (let Some(toValues) <- to.get(value)) {
            for (affected in fromValues) {
                toValues.add(affected)
            }
        } else {
            let values = HashSet<Value>()
            for (affected in fromValues) {
                values.add(affected)
            }
            to[value] = values
        }
    }
}

public class GenericTypeConvertor {
    private let instMap: HashMap<GenericType, Type>
    private let builder: CHIRBuilder

    public init(instMap: HashMap<GenericType, Type>, builder: CHIRBuilder) {
        this.instMap = instMap
        this.builder = builder
    }

    public func ConvertToInstantiatedType(ty: Type): Type {
        return ReplaceRawGenericArgType(ty, instMap, builder)
    }
}

// C++: CHIR/Utils/Utils.cpp:751-769.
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

public func GetInstMapFromCurDefToCurType(curType: CustomType): HashMap<GenericType, Type> {
    let genericTypeArgs = curType.GetCustomTypeDef().GetGenericTypeParams()
    let instTypeArgs = curType.GetTypeArgs()
    if (!genericTypeArgs.isEmpty()) {
        CJC_ASSERT(genericTypeArgs.size == instTypeArgs.size)
    }
    let replaceTable = HashMap<GenericType, Type>()
    var idx: Int64 = 0
    while (idx < genericTypeArgs.size) {
        replaceTable[genericTypeArgs[idx]] = instTypeArgs[idx]
        idx++
    }
    return replaceTable
}

public func GetInstMapFromCurDefAndExDefToCurType(curType: CustomType): HashMap<GenericType, Type> {
    let replaceTable = GetInstMapFromCurDefToCurType(curType)
    for (extendDef in curType.GetCustomTypeDef().GetExtends()) {
        let tempTable = extendDef.GetExtendedType().getOrThrow().CalculateGenericTyMapping(curType)[1]
        for ((key, value) in tempTable) {
            if (!replaceTable.contains(key)) {
                replaceTable[key] = value
            }
        }
    }
    return replaceTable
}

public func ReplaceThisTypeToConcreteType(ty: Type, concreteType: Type, builder: CHIRBuilder): Type {
    let derefType = ty.StripAllRefs()
    if (derefType.IsThis()) {
        return builder.context.WithModal(concreteType, derefType.modal)
    }
    let newArgs = ArrayList<Type>()
    for (argTy in ty.GetTypeArgs()) {
        newArgs.add(ReplaceThisTypeToConcreteType(argTy, concreteType, builder))
    }
    return CreateNewTypeWithArgs(ty, newArgs, builder)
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

public func IsExpectedFunction(fn: Function, funcInfo: FuncInfo): Bool {
    return CheckFuncName(fn, funcInfo) && CheckParentTy(fn, funcInfo) && CheckParametersTy(fn, funcInfo) &&
        CheckReturnTy(fn, funcInfo) && CheckPkgName(fn, funcInfo)
}

public func PrintOptInfo(expr: Expression, debug: Bool, optName: String): Unit {
    if (!debug) {
        return
    }
    let position = expr.GetDebugLocation().GetBeginPos()
    let strPos = "in the line:" + position.line.toString() + " and the column:" + position.column.toString()
    let message = "The " + expr.GetExprKindName() + " node " + strPos + ", was optimized by " + optName
    println(message)
}

public func IsSTDFunction(fn: Function): Bool {
    return fn.GetPackageName().startsWith(STD_PACKAGE_PREFIX)
}

private func CheckFuncName(fn: Function, funcInfo: FuncInfo): Bool {
    return fn.GetSrcCodeIdentifier() == funcInfo.funcName
}

private func CheckParentTy(fn: Function, funcInfo: FuncInfo): Bool {
    if (funcInfo.parentTy == NOT_CARE) {
        return true
    }
    if (let Some(parentTy) <- fn.GetParentCustomTypeOrExtendedType()) {
        if (funcInfo.parentTy == ANY_TYPE) {
            return true
        }
        if (let Some(customTy) <- (parentTy as CustomType)) {
            return customTy.GetCustomTypeDef().GetSrcCodeIdentifier() == funcInfo.parentTy
        }
        return parentTy.ToSrcCodeString() == funcInfo.parentTy
    }
    return funcInfo.parentTy.isEmpty()
}

private func CheckParametersTy(fn: Function, funcInfo: FuncInfo): Bool {
    if (let Some(funcTy) <- fn.GetFuncType()) {
        let paramTys = funcTy.GetParamTypes()
        if (fn.IsMemberFunc() && !fn.TestAttr(Attribute.STATIC) && !paramTys.isEmpty()) {
            paramTys.remove(at: 0)
        }
        var needToMatchArgsNum = true
        let loopCnt = if (funcInfo.params.size < paramTys.size) { funcInfo.params.size } else { paramTys.size }
        var idx: Int64 = 0
        while (idx < loopCnt) {
            let expectedTy = funcInfo.params[idx]
            if (expectedTy == ANY_TYPE) {
                idx++
                continue
            }
            if (expectedTy == NOT_CARE) {
                needToMatchArgsNum = false
                break
            }
            if (expectedTy != paramTys[idx].ToSrcCodeString()) {
                return false
            }
            idx++
        }
        if (funcInfo.params.size > loopCnt && funcInfo.params[loopCnt] == NOT_CARE) {
            needToMatchArgsNum = false
        }
        if (needToMatchArgsNum && funcInfo.params.size != paramTys.size) {
            return false
        }
        return true
    }
    return funcInfo.params.isEmpty()
}

private func CheckReturnTy(fn: Function, funcInfo: FuncInfo): Bool {
    if (funcInfo.returnTy == NOT_CARE || funcInfo.returnTy == ANY_TYPE) {
        return true
    }
    if (let Some(returnTy) <- fn.GetReturnType()) {
        return returnTy.ToSrcCodeString() == funcInfo.returnTy
    }
    return false
}

private func CheckPkgName(fn: Function, funcInfo: FuncInfo): Bool {
    if (funcInfo.pkgName == NOT_CARE || funcInfo.pkgName == ANY_TYPE) {
        return true
    }
    return fn.GetPackageName() == funcInfo.pkgName
}

public func IsGetOrThrowFunction(expr: Expression): Bool {
    // Both Apply and TryApply carry the callee at operand 0 and the first argument at operand 1
    // (upstream Analysis/Utils.cpp IsGetOrThrowFunction accepts ApplyBase, cangjie_compiler !2344).
    let kind = expr.GetExprKind()
    if ((kind != ExprKind.APPLY && kind != ExprKind.TRY_APPLY) || expr.GetNumOfOperands() == 0) {
        return false
    }
    if (let Some(callee) <- expr.GetOperand(0).AsFunction()) {
        let getOrThrowInfo = FuncInfo("getOrThrow", NOT_CARE, [NOT_CARE], NOT_CARE, "std.core")
        return IsExpectedFunction(callee, getOrThrowInfo)
    }
    return false
}

// C++ Analysis/Utils.cpp:133-149.
public func LeastCommonSuperClass(ty1: ClassType, ty2: ClassType, builder: CHIRBuilder): Option<ClassType> {
    let allFathers1 = GetAllFathers(ty1, builder)
    let allFathers2 = GetAllFathers(ty2, builder)

    let allFathersSet = HashSet<Type>()
    for (father in allFathers1) {
        allFathersSet.add(father)
    }

    for (ty in allFathers2) {
        if (allFathersSet.contains(ty)) {
            return Some(ty)
        }
    }
    return None
}

public func ReplaceUsesWithWrapper(curFunc: Value, apply: Option<Apply>, wrapperFunc: Value,
    isForeign!: Bool = false): Unit {
    for (user in curFunc.GetUsers()) {
        if (let Some(wrapperApply) <- apply) {
            if (refEq(user, wrapperApply)) {
                continue
            }
        }
        if (user.GetExprKind() == ExprKind.APPLY) {
            let applyNode = (user as Apply).getOrThrow()
            if (!isForeign && refEq(applyNode.GetCallee(), curFunc)) {
                continue
            }
        }
        if (user.GetExprKind() == ExprKind.TRY_APPLY) {
            let applyNode = (user as TryApply).getOrThrow()
            if (!isForeign && refEq(applyNode.GetCallee(), curFunc)) {
                continue
            }
        }
        user.ReplaceOperand(curFunc, wrapperFunc)
    }
}

public func IsStructEnum(typeValue: Type): Bool {
    if (let Some(enumTy) <- (typeValue as EnumType)) {
        return !enumTy.GetEnumDef().GetCtors().isEmpty()
    }
    return false
}

public func GetFuncParams(funcBody: BlockGroup): ArrayList<Parameter> {
    if (let Some(fn) <- funcBody.GetOwnerFunc()) {
        return fn.GetParams()
    }
    let lambdaExpr = (funcBody.GetOwnerExpression().getOrThrow() as Lambda).getOrThrow()
    return lambdaExpr.GetParams()
}

public func GetReturnValue(funcBody: BlockGroup): Option<LocalVar> {
    if (let Some(fn) <- funcBody.GetOwnerFunc()) {
        return fn.GetReturnValue()
    }
    let lambdaExpr = (funcBody.GetOwnerExpression().getOrThrow() as Lambda).getOrThrow()
    return lambdaExpr.GetReturnValue()
}

public func GetFuncType(funcBody: BlockGroup): Option<FuncType> {
    if (let Some(fn) <- funcBody.GetOwnerFunc()) {
        return fn.GetFuncType()
    }
    let lambdaExpr = (funcBody.GetOwnerExpression().getOrThrow() as Lambda).getOrThrow()
    return lambdaExpr.GetFuncType()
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

public func GetCalleeInSrcParentType(callee: Function, methodName: String, expectedOffset: Option<UInt64>): Function {
    let def = callee.GetParentCustomTypeDef().getOrThrow()
    var srcParentDef: Option<ClassDef> = None
    var offset: Int64 = 0
    for (typeVtable in def.GetDefVTable().GetTypeVTables()) {
        let virtualMethods = typeVtable.GetVirtualMethods()
        var i: Int64 = 0
        var found = false
        while (i < virtualMethods.size) {
            let item = virtualMethods[i]
            let methodMatch = if (let Some(method) <- item.GetVirtualMethod()) {
                method == callee
            } else {
                false
            }
            let offsetMatch = if (let Some(expected) <- expectedOffset) {
                UInt64(i) == expected
            } else {
                true
            }
            if (methodMatch && item.GetMethodName() == methodName && offsetMatch) {
                srcParentDef = Some(typeVtable.GetSrcParentType().getOrThrow().GetClassDef())
                offset = i
                found = true
                break
            }
            i++
        }
        if (found) {
            break
        }
    }
    let parentDef = srcParentDef.getOrThrow()
    if (def.IsClass()) {
        if (let Some(classTy) <- (def.GetType().getOrThrow() as ClassType)) {
            if (parentDef.nodeId == classTy.GetClassDef().nodeId) {
                return callee
            }
        }
    }
    let srcParentType = (parentDef.GetType().getOrThrow() as ClassType).getOrThrow()
    let parentMethods = parentDef.GetDefVTable().GetExpectedTypeVTable(srcParentType).GetVirtualMethods()
    CJC_ASSERT(offset < parentMethods.size)
    return parentMethods[offset].GetVirtualMethod().getOrThrow()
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

// C++: CHIR/Utils/Utils.cpp:301-319.
public func AddExpressionsToGlobalInitFunc(initFunc: Function, insertExpr: ArrayList<Expression>): Unit {
    let visitAction: VisitExprActionFunc = { expr =>
        if (expr.GetExprKind() != ExprKind.STORE) {
            return VisitResult.CONTINUE
        }
        let storeNode = (expr as Store).getOrThrow()
        if (storeNode.GetLocation().GetSrcCodeIdentifier() != GV_PKG_INIT_ONCE_FLAG) {
            return VisitResult.CONTINUE
        }
        let parent = expr.GetParentBlock().getOrThrow()
        let exprs = parent.GetExpressions()
        for (item in insertExpr) {
            item.MoveBefore(exprs[exprs.size - 1])
        }
        return VisitResult.STOP
    }
    Visitor.Visit(initFunc, visitAction)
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
        let apply = ApplyBase(expr)
        let callee = apply.GetCallee().AsFunction() ?? return false
        let args = apply.GetArgs()
        return ConstructorReturnsReceiver(callee) && !args.isEmpty() &&
            IsCurrentReceiver(args[0], firstParam, fn, returnSlot)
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

public func RequiredResultType(expr: Expression): Type {
    if (let Some(resultTy) <- expr.GetResultType()) {
        return resultTy
    }
    throw IllegalArgumentException("expression clone requires a result type: " + expr.GetExprKindName())
}

public func IsApplyToLambda(expr: Expression): Option<Lambda> {
    if (expr.GetExprKind() != ExprKind.APPLY && expr.GetExprKind() != ExprKind.TRY_APPLY) {
        return None
    }
    if (expr.GetNumOfOperands() == 0) {
        throw IllegalStateException("IsApplyToLambda expected at least one operand")
    }
    if (let Some(callee) <- expr.GetOperand(0).AsLocalVar()) {
        let calleeExpr = callee.GetExpr() ??
            throw IllegalStateException("IsApplyToLambda expected callee expression")
        return calleeExpr as Lambda
    }
    return None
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

public func IsInitialisingMemberVar(functionValue: Function, store: StoreElementRef): Option<Int64> {
    let location = store.GetLocation()
    if (functionValue.IsConstructor() || functionValue.GetFuncKind() == FuncKind.INSTANCEVAR_INIT) {
        let paths = store.GetPath()
        if (IsCurrentReceiver(location, functionValue.GetParam(0)) && paths.size == 1) {
            return Int64(paths[0])
        }
    }
    return None
}

public func TryGetInstanceVarInitFromApply(expr: Expression): Option<Function> {
    if (expr.GetExprKind() == ExprKind.APPLY) {
        if (let Some(applyExpr) <- (expr as Apply)) {
            let callee = applyExpr.GetCallee()
            if (callee.IsFuncWithBody()) {
                if (let Some(fn) <- callee.AsFunction()) {
                    if (fn.IsInstanceVarInit()) {
                        return fn
                    }
                }
            }
        }
    }
    return None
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

public func GetLambdaCapturedVarsRecursively(lambda: Lambda): ArrayList<Value> {
    let capturedVars = ArrayList<Value>()
    let visitedLambdas = ArrayList<Lambda>()
    CollectLambdaCapturedVarsRecursively(lambda, capturedVars, visitedLambdas)
    return capturedVars
}

private func CollectLambdaCapturedVarsRecursively(lambda: Lambda, capturedVars: ArrayList<Value>,
    visitedLambdas: ArrayList<Lambda>): Unit {
    for (visited in visitedLambdas) {
        if (refEq(visited, lambda)) {
            return
        }
    }
    visitedLambdas.add(lambda)
    if (let Some(lambdaBody) <- lambda.GetBody()) {
        VisitLambdaBodyForCapturedVars(lambdaBody, capturedVars, visitedLambdas)
    }
    for (captured in lambda.GetCapturedVariables()) {
        var hasCaptured = false
        for (value in capturedVars) {
            if (refEq(value, captured)) {
                hasCaptured = true
                break
            }
        }
        if (IsRefValue(captured) && !hasCaptured) {
            capturedVars.add(captured)
        }
    }
}

private func VisitLambdaBodyForCapturedVars(body: BlockGroup, capturedVars: ArrayList<Value>,
    visitedLambdas: ArrayList<Lambda>): Unit {
    for (block in body.GetBlocksRef()) {
        for (expr in block.GetExpressionsRef()) {
            if (let Some(appliedLambda) <- IsApplyToLambda(expr)) {
                CollectLambdaCapturedVarsRecursively(appliedLambda, capturedVars, visitedLambdas)
            }
            for (group in expr.GetBlockGroups()) {
                VisitLambdaBodyForCapturedVars(group, capturedVars, visitedLambdas)
            }
        }
    }
}

private func IsRefValue(value: Value): Bool {
    if (let Some(ty) <- value.GetType()) {
        return ty.IsRef()
    }
    return false
}

// Upstream 6e125215 Utils.cpp:729-770.
public func GetInstMapFromApply(apply: ApplyBase, builder: CHIRBuilder): HashMap<GenericType, Type> {
    var instMap = HashMap<GenericType, Type>()
    let callee = apply.GetCallee()
    let typeArgs = apply.GetInstantiatedTypeArgs()
    if (let Some(local) <- callee.AsLocalVar()) {
        let lambda = (local.GetExpr().getOrThrow() as Lambda).getOrThrow()
        let generics = lambda.GetGenericTypeParams()
        CJC_ASSERT(generics.size == typeArgs.size)
        for (i in 0..generics.size) { instMap[generics[i]] = typeArgs[i] }
        return instMap
    }
    let fn = callee.AsFunction() ?? return instMap
    if (let Some(def) <- fn.GetParentCustomTypeDef()) {
        if (def.IsGenericDef()) {
            let parentTy = apply.GetInstParentCustomTyOfCallee(builder).getOrThrow()
            if (let Some(ex) <- (def as ExtendDef)) {
                let mapping = ex.GetExtendedType().getOrThrow().CalculateGenericTyMapping(parentTy)
                CJC_ASSERT(mapping[0])
                instMap = mapping[1]
            } else {
                instMap = GetInstMapFromCurDefToCurType((parentTy as CustomType).getOrThrow())
            }
        }
    }
    let generics = fn.GetGenericTypeParams()
    CJC_ASSERT(generics.size == typeArgs.size)
    for (i in 0..generics.size) { if (!instMap.contains(generics[i])) { instMap[generics[i]] = typeArgs[i] } }
    return instMap
}

// Upstream e242ecf4 Utils.cpp:1753-1755. TryApply is FuncCallWithException, not FuncCall.
public func AddTypeCastForReturnVal(expr: Expression, expectedTy: Type, builder: CHIRBuilder): Unit {
    CJC_ASSERT(expr.IsApply() || expr.IsTryApply())
    let result = expr.GetResult().getOrThrow()
    if (result.GetType().getOrThrow() == expectedTy) { return }
    if (expr.IsTerminator()) {
        for (user in result.GetUsers()) {
            let (cast, expressions) = TypeCastOrBoxIfNeeded(result, expectedTy, builder, user.GetParentBlock().getOrThrow())
            for (expression in expressions) { expression.MoveBefore(user) }
            user.ReplaceOperand(result, cast)
        }
    } else {
        let (cast, expressions) = TypeCastOrBoxIfNeeded(result, expectedTy, builder, expr.GetParentBlock().getOrThrow())
        var insertAfter = expr
        for (expression in expressions) {
            expression.MoveAfter(insertAfter)
            insertAfter = expression
        }
        for (user in result.GetUsers()) {
            if (!expressions.contains(user)) { user.ReplaceOperand(result, cast) }
        }
    }
}
