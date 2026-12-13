package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::utils.{CJC_ASSERT, CJC_ABORT}

private func ArenaSelectParentType(candidate: ArrayList<ArenaTypeRef>, callee: ArenaFunction, args: ArenaOperands,
    builder: ArenaCGDeclarations): ArenaTypeRef {
    CJC_ASSERT(!candidate.isEmpty())
    if (candidate.size == 1) {
        return candidate[0]
    }
    let classDef = candidate[0].GetClassDef()
    for (parentTy in candidate) { CJC_ASSERT(parentTy.GetClassDef() == classDef) }

    let offset: Int64 = if (callee.TestAttr(Attribute.STATIC)) { 0 } else { 1 }
    let argTypes = ArrayList<ArenaTypeRef>()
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
                let instType = SubstituteArenaType(paramTypes[paramIdx], res[1], builder)
                if (!ArenaParamEquivalent(instType, argTypes[paramIdx]) && !(relaxed &&
                    ArenaParamEquivalent(instType.GetDataType(builder), argTypes[paramIdx].GetDataType(builder)))) {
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
private func DescribeInstParentMismatch(candidate: ArrayList<ArenaTypeRef>, callee: ArenaFunction, argTypes: ArrayList<ArenaTypeRef>,
    paramTypes: ArrayList<ArenaTypeRef>, builder: ArenaCGDeclarations): String {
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
            text += (if (idx == 0) { "" } else { ", " }) + SubstituteArenaType(paramTypes[idx], res[1], builder).ToString()
            idx++
        }
        text += "]"
    }
    return text
}

func ArenaInstParentType(callee: ArenaFunction, args: ArenaOperands, thisType: Option<ArenaTypeRef>,
    builder: ArenaCGDeclarations): Option<ArenaTypeRef> {
    if (!callee.IsMemberFunc()) {
        return None
    }

    var calleeParentDef = callee.GetParentCustomTypeDef().getOrThrow()
    let thisTy = thisType ?? return calleeParentDef.GetType()

    let calleeParentTy = calleeParentDef.GetType().getOrThrow()
    if (!calleeParentTy.IsBuiltinType() && calleeParentDef.IsExtend()) {
        calleeParentDef = calleeParentTy.GetCustomTypeDef()
    }
    let derefThisType = thisTy.StripAllRefs()
    CJC_ASSERT(!(derefThisType.IsCustomType() && calleeParentDef.GetType().getOrThrow().IsBuiltinType()))
    let typeAndDefIsEquivalent = { ty: ArenaTypeRef, def: ArenaDefinition =>
        let typeDef = ty.GetCustomTypeDef()
        if (typeDef.id == def.id) {
            true
        } else if (let Some(defTy) <- def.GetType()) {
            ty == defTy || typeDef.GetIdentifier() == def.GetIdentifier()
        } else {
            typeDef.GetIdentifier() == def.GetIdentifier()
        }
    }

    if (let Some(customType) <- (derefThisType.AsCustomType())) {
        if (typeAndDefIsEquivalent(customType, calleeParentDef)) {
            return Some(derefThisType)
        }
    } else if (let Some(builtinType) <- (derefThisType.AsBuiltinType())) {
        if (builtinType.IsSameTypeKind(calleeParentDef.GetType().getOrThrow())) {
            return Some(derefThisType)
        }
    } else if (let Some(genericType) <- (derefThisType.AsGenericType())) {
        // A modal generic view can have no upper bounds. Use the typed receiver
        // to recover the declaring class or one of its instantiated parents.
        var lookupType: ArenaTypeRef = genericType
        if (!callee.TestAttr(Attribute.STATIC) && !args.isEmpty() &&
            (let Some(receiver) <- (args[0].GetType().getOrThrow().StripAllRefs().AsClassType())) &&
            genericType.GetUpperBounds().isEmpty()) {
            if (typeAndDefIsEquivalent(receiver, calleeParentDef)) {
                return Some(receiver)
            }
            lookupType = receiver
        }
        let genericParents = ArenaSuperTypes(lookupType, builder)
        let matchedGeneric = ArrayList<ArenaTypeRef>()
        for (parentTy in genericParents) {
            if (typeAndDefIsEquivalent(parentTy, calleeParentDef)) {
                matchedGeneric.add(parentTy)
            }
        }
        CJC_ASSERT(!matchedGeneric.isEmpty())
        return Some(ArenaSelectParentType(matchedGeneric, callee, args, builder))
    }

    let parentTypes = ArenaSuperTypes(derefThisType, builder)
    let matchedTypes = ArrayList<ArenaTypeRef>()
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

private func ArenaParamEquivalent(param: ArenaTypeRef, arg: ArenaTypeRef): Bool {
    if (param.IsEqual(arg) || arg.IsNothing()) { return true }
    for ((ty, base) in [(arg, param), (param, arg)]) {
        if (ty.IsRef() && ty.GetBaseType().IsBox() && ty.GetBaseType().GetBaseType().IsEqual(base)) { return true }
    }
    let sub = arg.StripAllRefs()
    let parent = param.StripAllRefs()
    return sub.IsAutoEnvInstBase() && parent.IsAutoEnvGenericBase() &&
        (sub.GetClassDef().GetSuperClassTy().map({ ty => ty.IsEqual(parent) }) ?? false)
}
