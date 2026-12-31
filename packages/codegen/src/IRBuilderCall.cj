package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::option.{ArchType, EnvironmentType, OptimizationLevel}
import cjcj::utils.CJC_ASSERT

// Keep runtime attributes in one conservative table. Every entry here is a
// total metadata query that neither allocates, polls a safepoint, nor throws.
func ApplyPreciseRuntimeAttributes(function: LLVMValueRef, name: String): Unit {
    // These only load the kind and flag fields of a TypeInfo.
    let readsOnly = name == "CJ_MCC_IsInterface" || name == "CJ_MCC_IsClass" ||
        name == "CJ_MCC_IsPrimitive" || name == "CJ_MCC_IsStruct" ||
        name == "CJ_MCC_IsGeneric" || name == "CJ_MCC_IsTuple" ||
        name == "CJ_MCC_IsFunction" || name == "CJ_MCC_IsEnum" ||
        name == "CJ_MCC_IsBox"
    // The subtype checks are not `memory(read)`: on a cache miss they fill the
    // subtype cache and assign type UUIDs under a lock.
    let isQuery = readsOnly || name == "CJ_MCC_IsSubType" ||
        name == "CJ_MCC_IsTupleTypeOf" || name == "CJ_MCC_IsTypeInfoEqual"
    if (!isQuery) { return }
    if (readsOnly) { AddMemoryAttribute(function, MEMORY_READ) }
    AddFnAttr(function, "nofree")
    AddFnAttr(function, "nosync")
    AddFnAttr(function, "nounwind")
    AddFnAttr(function, "willreturn")
}

private let PLAIN_SAFE_REPRESENTATION_CONTRACT: String = "plain_safe"
private let PLAIN_SAFE_RETURN_CONTRACT: String = "cj.repr.ret"

// Upstream 1bac07c4 CJNativeIRBuilder.cpp:27-92.
private func IsIgnoredExprBetweenTailCallAndExit(expr: ArenaExpr, retValue: ArenaVal,
    applyResult: ArenaVal): Bool {
    if (expr.Kind() == ExprKind.DEBUGEXPR) {
        return true
    }
    if (expr.Kind() != ExprKind.STORE) {
        return false
    }
    let store = expr
    if (store.Operand(1) != retValue) {
        return false
    }
    let value = store.Operand(0)
    return value == applyResult || value.GetType().getOrThrow().IsUnit()
}

private func IsTailPositionApply(cgMod: CGModule, applyWrapper: ArenaExpr): Bool {
    let callerFunc = applyWrapper.TopLevelFunc()
    let retValue = cgMod.GetCodeGenReturnValue(callerFunc) ?? return false
    let applyExpr = applyWrapper
    let applyResult = applyExpr.Result().getOrThrow()
    var id = applyExpr.Next()
    var seenApplyResultStore = false
    while (id != ARENA_INVALID_ID) {
        let expr = applyExpr.state.ExpressionAt(id)
        if (expr.Kind() == ExprKind.EXIT) { return seenApplyResultStore }
        if (!IsIgnoredExprBetweenTailCallAndExit(expr, retValue, applyResult)) { return false }
        if (expr.Kind() == ExprKind.STORE) { seenApplyResultStore = true }
        id = expr.Next()
    }
    return false
}

extend IRBuilder2 {
    public func CreateCall(callee: LLVMValueRef, calleeType: LLVMTypeRef, args: ArrayList<LLVMValueRef>,
        name!: String = ""): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            let argsPtr = operands.Copy(args)
            result = unsafe {
                LLVMSelfhostCreateCall(builder.raw, calleeType, callee, argsPtr, UInt32(args.size), nameCString.value)
            }
        }
        return result
    }

    public func CreateInvoke(callee: LLVMValueRef, calleeType: LLVMTypeRef, normalDest: LLVMBasicBlockRef,
        unwindDest: LLVMBasicBlockRef, args: ArrayList<LLVMValueRef>, name!: String = ""): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            let argsPtr = operands.Copy(args)
            result = unsafe {
                LLVMBuildInvoke2(builder.raw, calleeType, callee, argsPtr, UInt32(args.size),
                    normalDest, unwindDest, nameCString.value)
            }
        }
        return result
    }

    public func CreateCallOrInvoke(callee: LLVMValueRef, calleeType: LLVMTypeRef, args: ArrayList<LLVMValueRef>,
        name!: String = ""): LLVMValueRef {
        if (let Some(unwindBlock) <- GetCGContext().TopUnwindBlockStack()) {
            let currentBlock = unsafe { LLVMGetInsertBlock(builder.raw) }
            if (!currentBlock.isNull()) {
                let parentFunction = unsafe { LLVMGetBasicBlockParent(currentBlock) }
                if (!parentFunction.isNull()) {
                    let normalDest = CreateEntryBasicBlock(parentFunction, "normalDest")
                    unsafe { LLVMMoveBasicBlockAfter(normalDest, currentBlock) }
                    let invokeValue = CreateInvoke(callee, calleeType, normalDest, unwindBlock, args, name: name)
                    SetInsertPoint(normalDest)
                    return invokeValue
                }
            }
        }
        return CreateCall(callee, calleeType, args, name: name)
    }

    public func CreateCallOrInvoke(callee: LLVMValueRef, args: ArrayList<LLVMValueRef>,
        name!: String = ""): LLVMValueRef {
        let callBase = CreateCallOrInvoke(callee, unsafe { LLVMGlobalGetValueType(callee) }, args, name: name)
        if (unsafe { LLVMSelfhostFunctionHasStructRetAttr(callee) } != 0) {
            AddNoAliasAttribute(callBase)
            AddSRetAttribute(callBase, GetTypeAttributeValueAtIndex(callee, 1u32, "sret").getOrThrow())
        }
        return callBase
    }

    public func CreateCallOrInvoke(calleeType: ArenaCGFunctionSignature, callee: LLVMValueRef, args: ArrayList<CGValue>,
        name!: String = ""): LLVMValueRef {
        return CreateCallOrInvokeWithMethodTypeInfo(calleeType, callee, args, None, name: name)
    }

    public func CreateCallOrInvokeWithMethodTypeInfo(calleeType: ArenaCGFunctionSignature, callee: LLVMValueRef,
        args: ArrayList<CGValue>, methodTypeInfoArg: Option<LLVMValueRef>, name!: String = ""): LLVMValueRef {
        return CreateCallOrInvokeWithMethodTypeInfo(calleeType, callee, args, methodTypeInfoArg,
            ArrayList<ArenaTypeRef>(), name: name)
    }

    public func CreateCallOrInvokeWithMethodTypeInfo(calleeType: ArenaCGFunctionSignature, callee: LLVMValueRef,
        args: ArrayList<CGValue>, methodTypeInfoArg: Option<LLVMValueRef>, instTypeArgs: ArrayList<ArenaTypeRef>,
        thisTypeInfoArg!: Option<LLVMValueRef> = None, name!: String = ""): LLVMValueRef {
        return CreateCallOrInvokeWithMethodTypeInfo(calleeType, callee, args, methodTypeInfoArg, instTypeArgs,
            None, thisTypeInfoArg, name: name)
    }

    public func CreateCallOrInvokeWithMethodTypeInfoAndSRetTypeInfo(calleeType: ArenaCGFunctionSignature, callee: LLVMValueRef,
        args: ArrayList<CGValue>, methodTypeInfoArg: Option<LLVMValueRef>, sretTypeInfoArg: Option<LLVMValueRef>,
        name!: String = ""): LLVMValueRef {
        return CreateCallOrInvokeWithMethodTypeInfo(calleeType, callee, args, methodTypeInfoArg,
            ArrayList<ArenaTypeRef>(), sretTypeInfoArg, None, name: name)
    }

    private func CreateCallOrInvokeWithMethodTypeInfo(calleeType: ArenaCGFunctionSignature, callee: LLVMValueRef,
        args: ArrayList<CGValue>, methodTypeInfoArg: Option<LLVMValueRef>, instTypeArgs: ArrayList<ArenaTypeRef>,
        sretTypeInfoArg: Option<LLVMValueRef>, thisTypeInfoArg: Option<LLVMValueRef>,
        name!: String = ""): LLVMValueRef {
        let callArgs = TransformFuncArgs(calleeType, args, methodTypeInfoArg, instTypeArgs, sretTypeInfoArg,
            thisTypeInfoArg, name: name)
        let llvmCallArgs = TransformLLVMCallArgs(calleeType, callArgs, name: name)
        CallSetLocation()
        let funcType = calleeType.BodyType(cgMod)
        let retTy = funcType.GetReturnType()
        let callName = if (retTy.IsUnit() || retTy.IsNothing() || retTy.IsVoid() || calleeType.HasSRet()) {
            ""
        } else {
            name
        }
        let callType = calleeType.LLVMType()
        let callBase = CreateCallOrInvoke(callee, callType, llvmCallArgs, name: callName)
        // An opaque-pointer bitcast can return the declaration even for a specialized call ABI.
        let callsDeclaredSignature = !unsafe { LLVMIsAFunction(callee) }.isNull() &&
            unsafe { LLVMGlobalGetValueType(callee) }.toUIntNative() == callType.toUIntNative()
        if (callsDeclaredSignature && HasAttributeAtIndex(callee, UInt32.Max, HAS_WITH_TI_WRAPPER_ATTR)) {
            let currentExpression = chirExpr.getOrThrow()
            var applyExprWrapper: Option<ArenaExpr> = None
            if (let Some(applyExpr) <- currentExpression.OfKind(ExprKind.APPLY)) {
                applyExprWrapper = Some(applyExpr)
            } else if (let Some(tryApplyExpr) <- currentExpression.OfKind(ExprKind.TRY_APPLY)) {
                applyExprWrapper = Some(tryApplyExpr)
            }
            let applyWrapper = applyExprWrapper.getOrThrow()
            let caller = cgMod.GetOrInsertCGFunction(applyWrapper.TopLevelFunc())
            let calleeFunc = cgMod.GetOrInsertCGFunction(applyWrapper.Operand(0).AsFunction().getOrThrow())
            let thisParamType = applyWrapper.GetThisParam().getOrThrow().GetType().getOrThrow()
            cgMod.GetCGContext().AddCallBaseToReplace(CallBaseToReplaceInfo(callBase, caller, calleeFunc,
                thisParamType, applyWrapper.IsCalleeStructMutOrCtorMethod()))
        }
        if (funcType.IsCFunc()) {
            SetZExtAttrForCFunc(callBase, callType)
        }
        let isIndirectManagedRefResult = !funcType.IsCFunc() && calleeType.HasSRet() == false &&
            !callsDeclaredSignature && IsTypeContainsRef(unsafe { LLVMTypeOf(callBase) })
        if (isIndirectManagedRefResult) {
            AddStringAttributeAtIndex(callBase, 0u32, PLAIN_SAFE_RETURN_CONTRACT,
                attrValue: PLAIN_SAFE_REPRESENTATION_CONTRACT)
        }
        let retValue = GetReturnValue(calleeType, callBase, callArgs)
        if (isIndirectManagedRefResult) {
            return CreatePlainSafeRepresentationMarker(retValue)
        }
        return retValue
    }

    public func CreateCallOrInvoke(callee: CGFunction, args!: ArrayList<CGValue> = ArrayList<CGValue>(),
        name!: String = ""): LLVMValueRef {
        return CreateCallOrInvoke(callee.signature, callee.GetRawFunction(), args, name: name)
    }

    private func TransformLLVMCallArgs(calleeType: ArenaCGFunctionSignature, callArgs: ArrayList<LLVMValueRef>,
        name!: String = ""): ArrayList<LLVMValueRef> {
        if (!calleeType.HasSRet() || callArgs.isEmpty()) {
            return callArgs
        }
        let fixedArgs = ArrayList<LLVMValueRef>()
        for (arg in callArgs) {
            fixedArgs.add(arg)
        }
        let castName = if (name.isEmpty()) { "sret.arg" } else { name + ".sret.arg" }
        fixedArgs[0] = CreatePointerCast(fixedArgs[0], calleeType.args[0], name: castName)
        return fixedArgs
    }

    internal func GetLLVMFunctionParamType(functionType: LLVMTypeRef, paramIndex: UInt32): Option<LLVMTypeRef> {
        if (functionType.isNull()) {
            return None
        }
        let paramCount = unsafe { LLVMCountParamTypes(functionType) }
        if (paramIndex >= paramCount) {
            return None
        }
        var result: Option<LLVMTypeRef> = None
        try (paramTypes = LibC.malloc<LLVMTypeRef>(count: Int64(paramCount)).asResource()) {
            unsafe { LLVMGetParamTypes(functionType, paramTypes.value) }
            result = Some(unsafe { (paramTypes.value + Int64(paramIndex)).read() })
        }
        return result
    }

    private func ReuseCallerSRetForApply(applyWrapper: ArenaExpr, calleeType: ArenaCGFunctionSignature): Bool {
        if (GetCGContext().GetCompileOptions().optimizationLevel == OptimizationLevel.O0) {
            return false
        }
        let callerCGFunc = GetInsertCGFunction().getOrThrow()
        if (!callerCGFunc.IsSRet()) {
            return false
        }
        let callerSRetArg = unsafe { LLVMGetParam(GetInsertFunction(), 0u32) }
        let calleeSRetArgTy = calleeType.args[0]
        if (unsafe { LLVMTypeOf(callerSRetArg) }.toUIntNative() != calleeSRetArgTy.toUIntNative()) {
            return false
        }
        let callerStorage = GetTypeAttributeValueAtIndex(GetInsertFunction(), 1u32, "sret") ?? return false
        return callerStorage.toUIntNative() == calleeType.sret.toUIntNative() && IsTailPositionApply(cgMod, applyWrapper)
    }

    private func TransformFuncArgs(calleeType: ArenaCGFunctionSignature, args: ArrayList<CGValue>,
        methodTypeInfoArg: Option<LLVMValueRef>, instTypeArgs: ArrayList<ArenaTypeRef>,
        sretTypeInfoArg: Option<LLVMValueRef>, thisTypeInfoArg: Option<LLVMValueRef>,
        name!: String = ""): ArrayList<LLVMValueRef> {
        let callArgs = ArrayList<LLVMValueRef>()
        var applyExprWrapper: Option<ArenaExpr> = None
        var callExprWrapper: Option<ArenaExpr> = None
        if (let Some(exprWrapper) <- chirExpr) {
            let currentExpression = exprWrapper
            if (let Some(applyExpr) <- currentExpression.OfKind(ExprKind.APPLY)) {
                applyExprWrapper = Some(applyExpr)
            } else if (let Some(tryApplyExpr) <- currentExpression.OfKind(ExprKind.TRY_APPLY)) {
                applyExprWrapper = Some(tryApplyExpr)
            }
            if (let Some(callExpr) <- exprWrapper.AsCall()) {
                callExprWrapper = Some(callExpr)
            }
        }
        let funcType = calleeType.BodyType(cgMod)
        if (calleeType.HasSRet()) {
            let retCGType = cgMod.GetArenaCGType(funcType.GetReturnType())
            let canReuseCallerSRet = callExprWrapper.isSome() &&
                ReuseCallerSRetForApply(callExprWrapper.getOrThrow(), calleeType)
            if (canReuseCallerSRet) {
                callArgs.add(unsafe { LLVMGetParam(GetInsertFunction(), 0u32) })
            } else if (let Some(call) <- callExprWrapper && let Some(homes) <- call.state.homes && !funcType.IsCFunc() &&
                let Some(home) <- homes.TakeCallStorage(call, calleeType.sret)) {
                callArgs.add(home)
            } else {
                let temporary = CreateSRetAlloca(funcType.GetReturnType(), retCGType, sretTypeInfoArg, name: name)
                if (let Some(call) <- callExprWrapper && let Some(homes) <- call.state.homes) {
                    homes.StartLifetime(call, temporary)
                }
                callArgs.add(temporary)
            }
        }
        let realIndices = calleeType.GetRealArgIndices()
        var idx: Int64 = 0
        for (arg in args) {
            var allocatedOwner: Option<LLVMValueRef> = None
            let fixedArg = if (idx < realIndices.size) {
                let paramType = calleeType.GetParamType(cgMod, idx)
                let isThis = idx == 0 && applyExprWrapper.isSome() &&
                    applyExprWrapper.getOrThrow().IsCalleeStructInstanceMethod()
                let llvmVal = if (calleeType.HasDirectAggregateParam(idx)) {
                    let raw = arg.GetRawValue()
                    let rawType = unsafe { LLVMTypeOf(raw) }
                    if (unsafe { LLVMGetTypeKind(rawType) } == BUILDER_LLVM_POINTER_TYPE_KIND) {
                        BuildPlainLoad(paramType.GetLLVMType(), raw, "arg.value")
                    } else { raw }
                } else if (idx == 0 && calleeType.ReceiverNeedsValueCopy()) {
                    CreateReceiverValueCopy(arg, paramType)
                } else if (idx == 0 && calleeType.HasHeaderedValueReceiver() &&
                    calleeType.IsReceiverWrapper()) {
                    // A wrapper accepts the source header and makes the copy.
                    let raw = arg.GetRawValue()
                    if (GetTrackedBasePtr(raw).isNone() &&
                        unsafe { LLVMSelfhostIsAddrSpaceCastOperator(raw) } == 0 &&
                        (GetPointerAddressSpace(raw) ?? 0u32) == 1u32) {
                        raw
                    } else {
                        CreateReceiverValueCopy(arg, paramType)
                    }
                } else if (isThis) {
                    DoSimpleCast(arg, paramType, name)
                } else {
                    let (value, owner) = FixFuncArgAndOwner(arg, paramType, name: name)
                    allocatedOwner = owner
                    value
                }
                llvmVal
            } else {
                arg.GetRawValue()
            }
            let needsBasePtr = idx < realIndices.size &&
                calleeType.GetStructParamNeedsBasePtrIndices().contains(realIndices[idx])
            let owner: Option<LLVMValueRef> = if (needsBasePtr) {
                // Resolve the owner of the final argument, not of storage
                // that FixFuncArg may have copied into a new object.
                Some(allocatedOwner ?? GetTrackedBasePtr(fixedArg) ??
                    GetUntrackedFuncArgBasePtr(fixedArg))
            } else {
                None
            }
            let untrackedGlobalArg = needsBasePtr && allocatedOwner.isNone() &&
                GetTrackedBasePtr(fixedArg).isNone() && IsGlobalVariableBasePtr(fixedArg)
            let finalArg = if (untrackedGlobalArg && NeedsAArch64GlobalStructTag()) {
                TagAArch64GlobalStructPtr(fixedArg, owner.getOrThrow())
            } else {
                fixedArg
            }
            callArgs.add(finalArg)
            if (let Some(ownerVal) <- owner) {
                callArgs.add(ownerVal)
            }
            idx++
        }
        if (callExprWrapper.isNone() && chirExpr.isSome() &&
            chirExpr.getOrThrow().Kind() == ExprKind.VARRAY_BUILDER) {
            let varrayBuilder = chirExpr.getOrThrow()
            let autoEnvOfInitFunc = varrayBuilder.Operand(2)
            let autoEnvVal = cgMod.GetMappedCGValue(autoEnvOfInitFunc).GetRawValue()
            let typeInfoPtrType = ArenaCGType.GetOrCreateTypeInfoPtrType(GetLLVMContext())
            let typeInfo = CreateBitCast(GetTypeInfoFromObject(autoEnvVal), typeInfoPtrType)
            callArgs.add(typeInfo)
            return callArgs
        }
        let typeInfoPtrType = ArenaCGType.GetOrCreateTypeInfoPtrType(GetLLVMContext())
        for (instTy in instTypeArgs) {
            let typeInfo = CreateTypeInfo(instTy)
            callArgs.add(CreateBitCast(typeInfo, typeInfoPtrType,
                name: if (name.isEmpty()) { "generic.ti" } else { name + ".generic.ti" }))
        }
        if (calleeType.IsMethodType()) {
            if (let Some(callExpr) <- callExprWrapper) {
                callArgs.add(CreateOuterTypeInfo(callExpr, thisTypeInfoArg))
            } else if (let Some(overrideTypeInfo) <- methodTypeInfoArg) {
                if (calleeType.IsConstructorType() && !args.isEmpty()) {
                    callArgs.add(CreateOuterTypeInfoArg(args[0]) ?? overrideTypeInfo)
                } else {
                    callArgs.add(overrideTypeInfo)
                }
            } else if (!args.isEmpty()) {
                if (let Some(thisTypeInfo) <- CreateOuterTypeInfoArg(args[0])) {
                    callArgs.add(thisTypeInfo)
                }
            }
        }
        if (calleeType.IsStaticMethodType()) {
            var staticThisTypeInfoArg = thisTypeInfoArg
            if (staticThisTypeInfoArg.isNone()) {
                staticThisTypeInfoArg = methodTypeInfoArg
            }
            if (let Some(staticThisTypeInfo) <- staticThisTypeInfoArg) {
                callArgs.add(staticThisTypeInfo)
            } else {
                callArgs.add(unsafe { LLVMConstNull(ArenaCGType.GetOrCreateTypeInfoPtrType(GetLLVMContext())) })
            }
        }
        return callArgs
    }

    private func CreateOuterTypeInfo(callExprWrapper: ArenaExpr,
        thisTypeInfo: Option<LLVMValueRef>): LLVMValueRef {
        let outerCHIRType = callExprWrapper.GetOuterType(GetCGContext().declarations)
        let typeInfoPtrType = ArenaCGType.GetOrCreateTypeInfoPtrType(GetLLVMContext())

        let callExpression = callExprWrapper
        if (callExpression.OfKind(ExprKind.APPLY).isSome() || callExpression.OfKind(ExprKind.TRY_APPLY).isSome()) {
            return CreateBitCast(CreateTypeInfo(outerCHIRType), typeInfoPtrType)
        }

        let outerCHIRClassType = outerCHIRType
        if (callExprWrapper.IsCalleeStatic()) {
            if (GetCGContext().GetCGPkgContext().NeedOuterTypeInfo(outerCHIRClassType)) {
                let invokeStaticWrapper = callExprWrapper
                let backupBB = GetInsertBlock()
                let prepForVirtualCallBB = invokeStaticWrapper.state.prepForVirtualCallBB
                if (!prepForVirtualCallBB.isNull()) {
                    SetInsertPointBefore(unsafe { LLVMGetBasicBlockTerminator(prepForVirtualCallBB) })
                }
                let typeInfo = if (DeRef(callExprWrapper.GetThisType().getOrThrow()).IsThis()) {
                    thisTypeInfo.getOrThrow()
                } else {
                    CreateBitCast(CreateTypeInfo(callExprWrapper.GetThisType().getOrThrow()), typeInfoPtrType)
                }
                let methodOuterTypeArgs = ArrayList<LLVMValueRef>()
                methodOuterTypeArgs.add(typeInfo)
                methodOuterTypeArgs.add(CreateTypeInfo(outerCHIRType))
                methodOuterTypeArgs.add(GetInt64(Int64(invokeStaticWrapper.InvokeMethodOffset())))
                let outerType = CallIntrinsicMethodOuterType(methodOuterTypeArgs)
                if (!prepForVirtualCallBB.isNull()) {
                    GetCGContext().SetGetOuterTypeInst(GetInsertCGFunction().getOrThrow(), prepForVirtualCallBB,
                        outerType)
                    SetInsertPoint(backupBB)
                }
                return CreateBitCast(outerType, typeInfoPtrType)
            } else {
                return unsafe { LLVMConstNull(typeInfoPtrType) }
            }
        }

        let invokeWrapper = callExprWrapper
        if (DeRef(invokeWrapper.Operand(1).GetType().getOrThrow()).IsAutoEnv()) {
            return GetTypeInfoFromObject(cgMod.GetMappedCGValue(callExprWrapper.GetThisParam().getOrThrow()).GetRawValue())
        } else if (GetCGContext().GetCGPkgContext().NeedOuterTypeInfo(outerCHIRClassType)) {
            if (let Some((fusedExpr, fusedOuter)) <- fusedOuterTypeInfo) {
                if (fusedExpr == callExpression) {
                    // Same receiver TypeInfo, interface and method offset as the
                    // cj.get.method.outertype call below; already looked up.
                    fusedOuterTypeInfo = None
                    return CreateBitCast(fusedOuter, typeInfoPtrType)
                }
            }
            let backupBB = GetInsertBlock()
            let prepForVirtualCallBB = invokeWrapper.state.prepForVirtualCallBB
            if (!prepForVirtualCallBB.isNull()) {
                SetInsertPointBefore(unsafe { LLVMGetBasicBlockTerminator(prepForVirtualCallBB) })
            }
            let typeInfo = GetTypeInfoFromObject(
                cgMod.GetMappedCGValue(callExprWrapper.GetThisParam().getOrThrow()).GetRawValue())
            let methodOuterTypeArgs = ArrayList<LLVMValueRef>()
            methodOuterTypeArgs.add(typeInfo)
            methodOuterTypeArgs.add(CreateTypeInfo(outerCHIRType))
            methodOuterTypeArgs.add(GetInt64(Int64(invokeWrapper.InvokeMethodOffset())))
            let outerType = CallIntrinsicMethodOuterType(methodOuterTypeArgs)
            if (!prepForVirtualCallBB.isNull()) {
                GetCGContext().SetGetOuterTypeInst(GetInsertCGFunction().getOrThrow(), prepForVirtualCallBB, outerType)
                SetInsertPoint(backupBB)
            }
            return CreateBitCast(outerType, typeInfoPtrType)
        } else {
            return unsafe { LLVMConstNull(typeInfoPtrType) }
        }
    }

    private func DoSimpleCast(arg: CGValue, destType: ArenaCGType, name: String): LLVMValueRef {
        var raw = arg.GetRawValue()
        var rawTy = unsafe { LLVMTypeOf(raw) }
        let destPtrTy = destType.GetLLVMType()
        // A first-class aggregate (the SSA String of a local string literal, CreateLocalStringLiteral) has no
        // address; a struct passed by reference takes a spilled copy, as MaterializeAggSource does for
        // llvm.cj.gcwrite.struct. Passing the value itself mismatches the declared pointer parameter.
        var spilled = false
        if (!rawTy.isNull() && !destPtrTy.isNull() && unsafe { LLVMGetTypeKind(rawTy) } == 10 && // 10: LLVMStructTypeKind
            unsafe { LLVMGetTypeKind(destPtrTy) } == BUILDER_LLVM_POINTER_TYPE_KIND) {
            raw = MaterializeAggSource(raw)
            rawTy = unsafe { LLVMTypeOf(raw) }
            spilled = true
        }
        let argCGType = arg.GetCGType() ?? return raw
        if (!spilled && !argCGType.IsStructPtrType() && !argCGType.IsVArrayPtrType()) {
            return raw
        }
        if (rawTy.isNull() || unsafe { LLVMGetTypeKind(rawTy) } != BUILDER_LLVM_POINTER_TYPE_KIND ||
            unsafe { LLVMGetTypeKind(destPtrTy) } != BUILDER_LLVM_POINTER_TYPE_KIND) {
            return raw
        }
        let rawAddrspace = unsafe { LLVMGetPointerAddressSpace(rawTy) }
        let destAddrspace = destType.GetAddrSpace()
        if (rawAddrspace != destAddrspace) {
            return CreateAddrSpaceCast(raw, destPtrTy,
                name: if (name.isEmpty()) { "arg.cast" } else { name + ".arg.cast" })
        }
        return CreateBitCast(raw, destPtrTy, name: if (name.isEmpty()) { "arg.cast" } else { name + ".arg.cast" })
    }

    internal func FixFuncArg(arg: CGValue, destType: ArenaCGType, name!: String = ""): LLVMValueRef {
        return FixFuncArgAndOwner(arg, destType, name: name)[0]
    }

    private func NeedsAArch64GlobalStructTag(): Bool {
        let target = GetCGContext().GetCompileOptions().target
        return (target.arch == ArchType.AARCH64 || target.arch == ArchType.ARM64) &&
            target.env != EnvironmentType.ANDROID
    }

    private func TagAArch64GlobalStructPtr(value: LLVMValueRef, owner: LLVMValueRef): LLVMValueRef {
        let i64Ty = unsafe { LLVMInt64TypeInContext(GetLLVMContext().raw) }
        let ptrInt = CreatePtrToInt(value, i64Ty)
        let tagMask = unsafe { LLVMConstInt(i64Ty, 1u64 << 63, 0) }
        let tagged = CreateOr(ptrInt, tagMask)
        TrackBasePtr(tagged, owner)
        return CreateIntToPtr(tagged, unsafe { LLVMTypeOf(value) })
    }

    private func GetUntrackedFuncArgBasePtr(value: LLVMValueRef): LLVMValueRef {
        let refType = ArenaCGType.GetRefType(GetLLVMContext())
        // Distinguish global aggregate roots from plain stack storage across all
        // targets. Non-Android AArch64 additionally tags bit 63 on the pointer
        // itself (CompilerCalls.cpp:114); keeping $BP non-null (inttoptr(1))
        // ensures callees and post-inline barrier lowering still emit gcwrite.
        if (GetCGContext().GetCompileOptions().target.arch != ArchType.WASM32 &&
            IsGlobalVariableBasePtr(value)) {
            let intPtrTy = unsafe {
                LLVMIntTypeInContext(GetLLVMContext().raw, UInt32(GetPtrSize() * 8))
            }
            return unsafe { LLVMConstIntToPtr(LLVMConstInt(intPtrTy, 1u64, 0), refType) }
        }
        return unsafe { LLVMConstNull(refType) }
    }

    private func FixFuncArgAndOwner(arg: CGValue, destType: ArenaCGType,
        name!: String = ""): (LLVMValueRef, Option<LLVMValueRef>) {
        let raw = arg.GetRawValue()
        let rawTy = unsafe { LLVMTypeOf(raw) }
        let argCGType = arg.GetCGType() ?? return (raw, None)
        let destDerefType = destType.StripRefs()
        let isValueOrAddr0 = rawTy.isNull() || unsafe { LLVMGetTypeKind(rawTy) } != BUILDER_LLVM_POINTER_TYPE_KIND ||
            unsafe { LLVMGetPointerAddressSpace(rawTy) } == 0u32
        if ((isValueOrAddr0 || argCGType.IsOptionLikeRef()) && destDerefType.GetSize().isNone()) {
            let argDerefCGType = argCGType.StripRefs()
            let argTy = argDerefCGType.GetOriginal()
            let writeKind = RegionWriteKind(argTy)
            let objectValue = CallAllocaGeneric(argTy)
            let payloadPtr = GetPayloadFromObject(objectValue)
            if (argTy.IsStruct() && argDerefCGType.GetSize().isNone()) {
                // Only the runtime TypeInfo describes the reference slots of this payload.
                CallGCWriteGenericPayload(objectValue, raw, GetLayoutSize_32(argTy))
            } else if (argTy.IsStruct()) {
                let size = GetLayoutSize_Native(argTy)
                if (IsTypeContainsRef(argDerefCGType.GetLLVMType())) {
                    CallGCWriteAgg(argDerefCGType.GetLayoutType(),
                        ArrayList<LLVMValueRef>([objectValue, payloadPtr, raw, size]), writeKind: writeKind)
                } else {
                    CopyNoRefOrMemCpy(argDerefCGType.GetLLVMType(), payloadPtr, raw, size)
                }
            } else {
                let addr = CreateBitCast(payloadPtr, unsafe { LLVMPointerType(argDerefCGType.GetLLVMType(), 1u32) })
                let addrType = cgMod.GetArenaCGType(GetCGContext().declarations.GetRefTy(argTy),
                    addrSpace: 1u32)
                // The payload belongs to the box allocated above, not to a Reference.
                CreateTypedStoreForAddress(this, arg, CGValue(addr, addrType), strength: GCWriteStrength.STRONG,
                    writeKind: writeKind)
            }
            // Do not mark the header address as a headerless payload in the
            // general GEP provenance map. This owner belongs to this call.
            return (objectValue, Some(objectValue))
        }
        return (DoSimpleCast(arg, destType, name), None)
    }

    public func CreateReceiverCopyFromHeader(source: LLVMValueRef, recordType: ArenaTypeRef,
        isLocal!: Bool = false): LLVMValueRef {
        let typeInfo = GetTypeInfoFromObject(source)
        let size = GetSizeFromTypeInfo(typeInfo)
        let copy = CallAllocaGenericWithTypeInfoAndSize(recordType, typeInfo, size, isLocal: isLocal)
        // source is used after the allocating safepoint as a real GC base.
        // Derive its payload here so the statepoint sees the actual SSA chain.
        let payload = GetPayloadFromObject(source)
        CallGCReadGeneric(copy, source, payload, size)
        return copy
    }

    private func CreateReceiverValueCopy(arg: CGValue, destType: ArenaCGType): LLVMValueRef {
        let source = arg.GetRawValue()
        if ((GetPointerAddressSpace(source) ?? 0u32) == 0u32) {
            let recordCGType = arg.GetCGType().getOrThrow().StripRefs()
            let recordType = recordCGType.GetOriginal()
            if (recordType.IsStruct() && recordCGType.GetSize().isNone()) {
                let copy = CallAllocaGeneric(recordType)
                CallGCWriteGenericPayload(copy, source, GetLayoutSize_32(recordType))
                return copy
            }
            CJC_ASSERT(recordCGType.GetSize().isSome())
            var native = source
            let rawType = unsafe { LLVMTypeOf(source) }
            if (unsafe { LLVMGetTypeKind(rawType) } != BUILDER_LLVM_POINTER_TYPE_KIND) {
                native = CreateEntryAlloca(recordCGType.GetLLVMType(), name: "receiver.source")
                CreateStore(source, native)
            }
            // Native source references are in their real typed slot before the
            // allocation. Always allocate, including a concrete wrapper view.
            let copy = CallAllocaGeneric(recordType)
            let payload = GetPayloadFromObject(copy)
            let size = GetLayoutSize_Native(recordType)
            if (IsTypeContainsRef(recordCGType.GetLLVMType())) {
                CallGCWriteAgg(recordCGType.GetLayoutType(),
                    ArrayList<LLVMValueRef>([copy, payload, native, size]), writeKind: RegionWriteKind(recordType))
            } else {
                CopyNoRefOrMemCpy(recordCGType.GetLLVMType(), payload, native, size)
            }
            return copy
        }
        if (unsafe { LLVMSelfhostIsAddrSpaceCastOperator(source) } != 0) {
            let native = unsafe { LLVMSelfhostAddrSpaceCastOperatorGetOperand(source) }
            if ((GetPointerAddressSpace(native) ?? 1u32) == 0u32) {
                let nativeType = cgMod.ResolveType(arg.GetCGType().getOrThrow().id)
                return CreateReceiverValueCopy(CGValue(GetNativePayloadSource(source), nativeType), destType)
            }
        }
        let origArgType = arg.GetCGType().getOrThrow().GetOriginal()
        let recordType = origArgType.StripAllRefs()
        let isLocalArg = origArgType.IsLocalRegion() || recordType.IsLocalRegion()
        if (let Some(base) <- GetTrackedManagedBase(source)) {
            let typeInfo = CreateTypeInfo(recordType)
            let size = GetLayoutSize_32(recordType)
            let copy = CallAllocaGenericWithTypeInfoAndSize(recordType, typeInfo, size, isLocal: isLocalArg)
            // source is a genuine derived GC pointer; both it and base remain
            // SSA operands of the barrier after the allocation.
            CallGCReadGeneric(copy, base, source, size)
            return copy
        }
        // Unsized generic values use the established whole-header AS1 ABI.
        CJC_ASSERT(cgMod.GetArenaCGType(recordType).GetSize().isNone() ||
            IsFreshHeapAllocation(source))
        return CreateReceiverCopyFromHeader(source, recordType, isLocal: isLocalArg)
    }

    internal func StoreAggregateArgToSlot(raw: LLVMValueRef, slot: LLVMValueRef): LLVMValueRef {
        return CreateStore(raw, slot)
    }

    private func CreateOuterTypeInfoArg(thisArg: CGValue): Option<LLVMValueRef> {
        if (let Some(thisCGType) <- thisArg.GetCGType()) {
            let receiver = thisCGType.StripRefs()
            let thisTy = receiver.GetOriginal()
            if (thisTy.IsStruct() || thisTy.IsTuple() || thisTy.IsClass() || thisTy.IsEnum()) {
                if (receiver.IsDynamicGI()) {
                    return Some(CreatePointerCast(CreateTypeInfo(thisTy),
                        ArenaCGType.GetOrCreateTypeInfoPtrType(GetLLVMContext()), name: "this.ti"))
                }
                return Some(receiver.GetTypeInfo())
            }
        }
        return None
    }

    private func CreateSRetAlloca(retTy: ArenaTypeRef, retCGType: ArenaCGType, sretTypeInfoArg: Option<LLVMValueRef>,
        name!: String = ""): LLVMValueRef {
        let allocaName = if (name.isEmpty()) { "sret" } else { name + ".sret" }
        let resultTy = CurrentExpressionResultType() ?? retTy
        if (retCGType.GetSize().isSome()) {
            return CreateEntryAlloca(retCGType, name: allocaName)
        }
        return CreateSRetForUnknownSize(retTy, resultTy, sretTypeInfoArg, name: allocaName)
    }

    private func CurrentExpressionResultType(): Option<ArenaTypeRef> {
        if (let Some(exprWrapper) <- chirExpr) {
            if (let Some(resultTy) <- exprWrapper.ResultType()) {
                return Some(resultTy)
            }
        }
        return None
    }

    private func CreateSRetForUnknownSize(returnTy: ArenaTypeRef, resultTy: ArenaTypeRef, sretTypeInfoArg: Option<LLVMValueRef>,
        name!: String = "sret"): LLVMValueRef {
        let returnCGType = cgMod.GetArenaCGType(returnTy)
        if (let Some(genericResultTy) <- GetGenericSRetRuntimeType(returnTy, resultTy)) {
            return CreateSRetGeneric(returnCGType, genericResultTy, sretTypeInfoArg, name: name)
        }
        if (returnTy.IsGeneric()) {
            let slot = CreateEntryAlloca(returnCGType, name: name)
            CreateStore(unsafe { LLVMConstNull(ArenaCGType.GetRefType(GetLLVMContext())) }, slot)
            let resultCGType = cgMod.GetArenaCGType(resultTy)
            if (!resultCGType.IsReference()) {
                let storage = if (let Some(typeInfo) <- sretTypeInfoArg) {
                    CallAllocaGenericWithTypeInfo(resultTy, typeInfo)
                } else {
                    CallAllocaGeneric(resultTy)
                }
                CreateStore(storage, slot)
            }
            return slot
        }
        if (returnTy.IsStruct() || returnTy.IsTuple() || returnTy.IsEnum()) {
            return CallAllocaGeneric(resultTy)
        }
        return CreateEntryAlloca(returnCGType.GetLLVMType(), name: name)
    }

    private func GetGenericSRetRuntimeType(returnTy: ArenaTypeRef, resultTy: ArenaTypeRef): Option<ArenaTypeRef> {
        if (returnTy.IsGeneric() && resultTy.IsRef()) {
            if (let Some(boxTy) <- (resultTy.StripAllRefs().AsBoxType())) {
                return Some(boxTy.GetBaseType())
            }
        }
        if (resultTy.IsGeneric()) {
            return Some(resultTy)
        }
        return None
    }

    private func CreateSRetGeneric(returnCGType: ArenaCGType, resultTy: ArenaTypeRef, sretTypeInfoArg: Option<LLVMValueRef>,
        name!: String = "sret"): LLVMValueRef {
        let slot = CreateEntryAlloca(returnCGType, name: name)
        CreateStore(unsafe { LLVMConstNull(ArenaCGType.GetRefType(GetLLVMContext())) }, slot)
        let typeInfo = if (let Some(overrideTypeInfo) <- sretTypeInfoArg) {
            overrideTypeInfo
        } else {
            CreateTypeInfo(resultTy)
        }
        let blockNames = ArrayList<String>()
        blockNames.add("prepNRSRet")
        blockNames.add("end")
        let blocks = CreateAndInsertBasicBlocks(blockNames)
        if (blocks.size < 2) {
            return slot
        }
        CreateCondBr(CreateTypeInfoIsReferenceCall(resultTy), blocks[1], blocks[0])
        SetInsertPoint(blocks[0])
        CreateStore(CallAllocaGenericWithTypeInfo(resultTy, typeInfo), slot)
        CreateBr(blocks[1])
        SetInsertPoint(blocks[1])
        return slot
    }

    public func CallAllocaGeneric(chirTy: ArenaTypeRef, isLocal!: Bool = false): LLVMValueRef {
        let local = isLocal || chirTy.IsLocalRegion()
        let tyForInfo = chirTy.StripAllRefs()
        let typeInfoValue = CreateTypeInfo(tyForInfo)
        return CallAllocaGenericWithTypeInfo(tyForInfo, typeInfoValue, isLocal: local)
    }

    internal func CallAllocaGenericWithTypeInfo(chirTy: ArenaTypeRef, typeInfoValue: LLVMValueRef,
        isLocal!: Bool = false): LLVMValueRef {
        let local = isLocal || chirTy.IsLocalRegion()
        let tyForInfo = chirTy.StripAllRefs()
        let cgTy = cgMod.GetArenaCGType(tyForInfo)
        return CallAllocaGenericWithTypeInfoAndSize(tyForInfo, typeInfoValue,
            GetLayoutSize32ForAllocaGeneric(cgTy, typeInfoValue), isLocal: local)
    }

    public func CallAllocaGenericWithTypeInfoAndSize(chirTy: ArenaTypeRef, typeInfoValue: LLVMValueRef,
        size: LLVMValueRef, isLocal!: Bool = false): LLVMValueRef {
        let local = isLocal || chirTy.IsLocalRegion()
        let tyForInfo = chirTy.StripAllRefs()
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        let typeInfoArg = CreateBitCast(typeInfoValue, i8PtrType, name: "sret.ti")
        let args = ArrayList<LLVMValueRef>()
        args.add(typeInfoArg)
        args.add(size)
        let intrinsicName = if (local || tyForInfo.IsLocalRegion()) { "llvm.cj.alloca.local.generic" } else { ALLOCA_GENERIC_INTRINSIC_NAME }
        CheckNoHeapAlloc(intrinsicName)
        return CreateIntrinsicCall(intrinsicName, ArrayList<LLVMTypeRef>(), args,
            name: "sret.generic")
    }

    public func CallIntrinsicAllocaGeneric(parameters: ArrayList<LLVMValueRef>, isLocal!: Bool = false): LLVMValueRef {
        CJC_ASSERT(parameters.size == 2)
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        let args = ArrayList<LLVMValueRef>()
        args.add(CreateBitCast(parameters[0], i8PtrType, name: "alloca.generic.ti"))
        args.add(parameters[1])
        let intrinsicName = if (isLocal) { "llvm.cj.alloca.local.generic" } else { ALLOCA_GENERIC_INTRINSIC_NAME }
        CheckNoHeapAlloc(intrinsicName)
        return CreateIntrinsicCall(intrinsicName, ArrayList<LLVMTypeRef>(), args,
            name: "sret.generic")
    }

    internal func GetLayoutSize32ForAllocaGeneric(cgTy: ArenaCGType, typeInfoValue: LLVMValueRef): LLVMValueRef {
        if (let Some(staticSize) <- cgTy.GetSize()) {
            return unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), UInt64(staticSize), 0) }
        }
        return GetSizeFromTypeInfo(typeInfoValue)
    }

    private func GetReturnValue(calleeType: ArenaCGFunctionSignature, callBase: LLVMValueRef,
        callArgs: ArrayList<LLVMValueRef>): LLVMValueRef {
        let funcType = calleeType.BodyType(cgMod)
        let returnTy = funcType.GetReturnType()
        let returnCGType = cgMod.GetArenaCGType(returnTy)
        var retValue = callBase
        if (calleeType.HasSRet()) {
            calleeType.SetSRetAttributes(callBase)
            retValue = callArgs[0]
            let applyWrapper: Option<ArenaExpr> = if (let Some(expr) <- chirExpr) {
                expr.AsCall()
            } else {
                None
            }
            if (returnCGType.GetSize().isNone() &&
                (applyWrapper.isNone() || !ReuseCallerSRetForApply(applyWrapper.getOrThrow(), calleeType))) {
                let expression = chirExpr.getOrThrow()
                let resultTy = if (expression.Kind() == ExprKind.VARRAY_BUILDER) {
                    let varrayBuilder = expression
                    let varrayType = (varrayBuilder.Result().getOrThrow().GetType().getOrThrow() as
                        ArenaTypeRef).getOrThrow()
                    varrayType.GetElementType()
                } else {
                    expression.Result().getOrThrow().GetType().getOrThrow()
                }
                let resultCGType = cgMod.GetArenaCGType(resultTy)
                if (returnTy.IsGeneric()) {
                    retValue = CreateLoad(returnCGType.GetLLVMType(), retValue, name: "sret.load")
                }
                if (resultCGType.GetSize().isNone() && !resultTy.IsGeneric()) {
                    // CreateSRetForUnknownSize gave an unsized option its own fresh,
                    // headered result box. It already holds the whole value, even
                    // when T itself is an option. A bare T instead uses a pointer
                    // slot and must keep its separate copy after sret.load.
                    if (GetCGContext().GetCompileOptions().optimizationLevel == OptimizationLevel.O0 ||
                        !returnCGType.IsOptionLikeT() || !resultCGType.IsOptionLikeT() ||
                        resultTy.IsLocalRegion()) {
                        retValue = CopyUnknownSizeSRetReturn(retValue, resultTy)
                    }
                } else if (resultCGType.GetSize().isSome() && !resultCGType.IsReference()) {
                    let elementType = resultCGType.GetLLVMType()
                    let payload = GetPayloadFromObject(retValue)
                    let payloadType = unsafe { LLVMPointerType(elementType, 1u32) }
                    let typedPayload = CreateBitCast(payload, payloadType, name: "sret.payload")
                    return CreateLoad(elementType, typedPayload)
                }
            }
        }
        if (returnTy.IsUnit()) {
            retValue = cgMod.GenerateUnitTypeValue()
        }
        return retValue
    }

    private func CopyUnknownSizeSRetReturn(retValue: LLVMValueRef, resultTy: ArenaTypeRef): LLVMValueRef {
        let typeInfo = CreateTypeInfo(resultTy)
        let tmp = CallAllocaGenericWithTypeInfo(resultTy, typeInfo)
        CallAssignGeneric(tmp, retValue, typeInfo, isLocal: resultTy.IsLocalRegion())
        return tmp
    }

    // rt_obj takes CPointer<Unit> even where the intrinsic takes a managed
    // Object or Any. Both the intrinsic and the reset-failure path use this.
    internal func RuntimeObjectArgument(name: String, value: LLVMValueRef): LLVMValueRef {
        if ((name == "CJ_MCC_GetObjClass" || name == "CJ_MCC_GetTypeForAny") &&
            DirectRuntimeSymbol(name).isSome() && unsafe { LLVMGetPointerAddressSpace(LLVMTypeOf(value)) } != 0u32) {
            let ptr = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
            return RuntimeAddress(value, ptr)
        }
        return value
    }

    internal func GetOrInsertRuntimeFunction(name: String, functionType: LLVMTypeRef): LLVMValueRef {
        if (let Some(symbol) <- DirectRuntimeSymbol(name)) {
            let result = GetOrCreateCangjieRuntimeFunction(symbol, functionType, false, isLeaf: true)
            ApplyPreciseRuntimeAttributes(result, name)
            return result
        }
        if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
            var result = LLVMNullValue()
            try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
                result = unsafe { LLVMGetNamedFunction(moduleHandle.raw, nameCString.value) }
                if (result.isNull()) {
                    result = unsafe { LLVMAddFunction(moduleHandle.raw, nameCString.value, functionType) }
                }
            }
            ApplyPreciseRuntimeAttributes(result, name)
            return result
        }
        throw IllegalStateException("cannot create runtime function without an LLVM module")
    }

    internal func MakeFunctionType(returnType: LLVMTypeRef, paramTypes: ArrayList<LLVMTypeRef>): LLVMTypeRef {
        if (paramTypes.isEmpty()) {
            return unsafe { LLVMFunctionType(returnType, CPointer<LLVMTypeRef>(), 0u32, 0) }
        }
        var result = LLVMNullType()
        try (paramPtr = LibC.malloc<LLVMTypeRef>(count: paramTypes.size).asResource()) {
            var idx: Int64 = 0
            while (idx < paramTypes.size) {
                unsafe { (paramPtr.value + idx).write(paramTypes[idx]) }
                idx++
            }
            result = unsafe { LLVMFunctionType(returnType, paramPtr.value, UInt32(paramTypes.size), 0) }
        }
        return result
    }

    internal func MakeFunctionTypeFromArgs(returnType: LLVMTypeRef, args: ArrayList<LLVMValueRef>): LLVMTypeRef {
        let paramTypes = ArrayList<LLVMTypeRef>()
        for (arg in args) {
            paramTypes.add(unsafe { LLVMTypeOf(arg) })
        }
        return MakeFunctionType(returnType, paramTypes)
    }
}
