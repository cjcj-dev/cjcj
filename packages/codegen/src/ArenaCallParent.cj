package cjcj::codegen

import std.collection.*
import cjcj::chir.*
import cjcj::utils.{CJC_ASSERT, CJC_ABORT}

private func ArenaSelectParentType(candidate: ArrayList<ClassType>, callee: Function, args: ArenaOperands,
    builder: CHIRBuilder): ClassType {
    CJC_ASSERT(!candidate.isEmpty())
    if (candidate.size == 1) {
        return candidate[0]
    }
    let classDef = candidate[0].GetClassDef()
    for (parentTy in candidate) { CJC_ASSERT(refEq(parentTy.GetClassDef(), classDef)) }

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

func ArenaInstParentType(callee: Function, args: ArenaOperands, thisType: Option<Type>,
    builder: CHIRBuilder): Option<Type> {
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
        return Some(ArenaSelectParentType(matchedGeneric, callee, args, builder))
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
    return Some(ArenaSelectParentType(matchedTypes, callee, args, builder))
}
