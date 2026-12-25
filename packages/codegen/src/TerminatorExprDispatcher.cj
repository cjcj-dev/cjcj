package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::utils.CJC_ASSERT

public func HandleTerminatorExpression(irBuilder: IRBuilder2, chirExpr: ArenaExpr): LLVMValueRef {
    let kind = chirExpr.Kind()
    if (kind == ExprKind.GOTO) {
        return irBuilder.CreateBr(GetOrCreateTerminatorDest(irBuilder, chirExpr.Successor(0)))
    }
    if (kind == ExprKind.BRANCH) {
        let condition = irBuilder.GetCGModule().GetMappedCGValue(chirExpr.Operand(0))
        return irBuilder.CreateCondBr(condition.GetRawValue(), GetOrCreateTerminatorDest(irBuilder, chirExpr.Successor(0)),
            GetOrCreateTerminatorDest(irBuilder, chirExpr.Successor(1)))
    }
    if (kind == ExprKind.MULTIBRANCH) { return HandleMultiBranchTerminator(irBuilder, chirExpr) }
    if (kind == ExprKind.EXIT) {
        return HandleExitExpression(irBuilder, chirExpr)
    }
    if (kind == ExprKind.RAISE_EXCEPTION) {
        return HandleRaiseException(irBuilder, chirExpr)
    }
    if (IsCallLikeWithExceptionKind(kind)) {
        return HandleWithExceptionTerminator(irBuilder, chirExpr, { builder: IRBuilder2, expr: ArenaExpr =>
            if (expr.Kind() == ExprKind.TRY_APPLY) {
                return EmitCallLikeExpression(builder, expr)
            }
            return GenerateInvokeExpression(builder, expr)
        })
    }
    if (kind == ExprKind.TRY_NEG || chirExpr.IsTryBinary()) {
        return HandleWithExceptionTerminator(irBuilder, chirExpr, { builder: IRBuilder2, expr: ArenaExpr =>
            if (kind == ExprKind.TRY_NEG) { GenerateTryUnaryExpression(builder, expr) }
            else { HandleBinaryExpression(builder, expr) }
        })
    }
    if (kind == ExprKind.TRY_INTRINSIC) {
        return HandleWithExceptionTerminator(irBuilder, chirExpr, { builder: IRBuilder2, expr: ArenaExpr =>
            GenerateIntrinsic(builder, expr)
        })
    }
    if (kind == ExprKind.TRY_SPAWN) {
        return HandleWithExceptionTerminator(irBuilder, chirExpr, { builder: IRBuilder2, expr: ArenaExpr =>
            GenerateSpawn(builder, expr)
        })
    }
    if (kind == ExprKind.TRY_NUMERIC_CAST) {
        return HandleWithExceptionTerminator(irBuilder, chirExpr, { builder: IRBuilder2, expr: ArenaExpr =>
            GenerateTypeCast(builder, expr)
        })
    }
    if (kind == ExprKind.TRY_ALLOCATE) {
        return HandleWithExceptionTerminator(irBuilder, chirExpr, { builder: IRBuilder2, expr: ArenaExpr =>
            GenerateAllocate(builder, expr)
        })
    }
    if (kind == ExprKind.TRY_RAW_ARRAY_ALLOCATE) {
        return HandleWithExceptionTerminator(irBuilder, chirExpr, { builder: IRBuilder2, expr: ArenaExpr =>
            GenerateRawArrayAllocate(builder, expr)
        })
    }
    return LLVMNullValue()
}

private func HandleExitDebugInfo(irBuilder: IRBuilder2, exitExpr: ArenaExpr): Unit {
    let cgMod = irBuilder.GetCGModule()
    let cgCtx = cgMod.GetCGContext()
    if (!cgCtx.debugValue.isNull()) {
        CJC_ASSERT(cgCtx.GetCompileOptions().enableCompileDebug)
        let cgFunc = irBuilder.GetInsertCGFunction().getOrThrow()
        let thisValue = cgFunc.GetArgByIndexFromCHIR(0)
        let thisTy = exitExpr.state.ParameterAt(0).GetType().getOrThrow()
        let cgType = cgMod.GetArenaCGType(thisTy)
        let thisCGValue = CGValue(thisValue, cgType)
        let payload = irBuilder.GetPayloadFromObject(cgCtx.debugValue)
        irBuilder.CreateStore(CGValue(payload, cgType), thisCGValue)
    }
    if (let Some(cgFunc) <- irBuilder.GetInsertCGFunction()) {
        if (HasAttributeAtIndex(cgFunc.GetRawFunction(), UInt32.Max, HAS_WITH_TI_WRAPPER_ATTR)) {
            cgCtx.AddDebugLocOfRetExpr(cgFunc.GetRawFunction(), exitExpr.GetDebugLocation())
        }
    }
}

private func CreateRetFromSlot(irBuilder: IRBuilder2, parentFunc: ArenaFunction, retAddr: LLVMValueRef,
    retType: LLVMTypeRef): LLVMValueRef {
    let cgMod = irBuilder.GetCGModule()
    let cgFunc = irBuilder.GetInsertCGFunction().getOrThrow()
    let functionType = cgFunc.signature.LLVMType()
    var actualRetType = retType
    let llvmRetType = unsafe { LLVMGetReturnType(functionType) }
    if (cgFunc.signature.HasDirectAggregateResult()) {
        return irBuilder.CreateRet(irBuilder.BuildPlainLoad(llvmRetType, retAddr, "ret.value"))
    }
    if (!llvmRetType.isNull() && unsafe { LLVMGetTypeKind(llvmRetType) } == 0) {
        return irBuilder.CreateRetVoid()
    }
    let curLLVMFunc = cgFunc.GetRawFunction()
    if (HasAttributeAtIndex(curLLVMFunc, UInt32.Max, CFUNC_ATTR)) {
        let abi = cgMod.GetCABI(cgMod.ArenaTypeId(parentFunc.GetFuncType().getOrThrow()))
        let retVal = abi.ProcessRetValue(llvmRetType, retType, retAddr, irBuilder)
        return irBuilder.CreateRet(retVal)
    }
    if (parentFunc.GetOverrideSrcFuncType().isSome() && !HasAttributeAtIndex(curLLVMFunc, 1u32, "sret")) {
        actualRetType = llvmRetType
    }
    return irBuilder.CreateRet(irBuilder.CreateLoad(actualRetType, retAddr))
}

private func IsVoidLikeReturn(retTy: ArenaTypeRef): Bool {
    return retTy.IsUnit() || retTy.IsNothing() || retTy.IsVoid()
}

private func EmitDirectRet(irBuilder: IRBuilder2, ret: ArenaVal): LLVMValueRef {
    let retExpr = ret.DefExpr().getOrThrow()
    CJC_ASSERT(retExpr.Kind() == ExprKind.RAW_ARRAY_ALLOCATE)
    return irBuilder.CreateRet(irBuilder.GetCGModule().GetMappedCGValue(ret).GetRawValue())
}

private func HandleExitExpression(irBuilder: IRBuilder2, exitExpr: ArenaExpr): LLVMValueRef {
    let cgMod = irBuilder.GetCGModule()
    HandleExitDebugInfo(irBuilder, exitExpr)
    let parentFunc = exitExpr.TopLevelFunc()
    let retTy = parentFunc.GetReturnType().getOrThrow()
    if (IsVoidLikeReturn(retTy)) {
        return irBuilder.CreateRetVoid()
    }
    let ret = cgMod.GetCodeGenReturnValue(parentFunc).getOrThrow()
    if (retTy.IsRawArray()) {
        return EmitDirectRet(irBuilder, ret)
    }
    let retExpr = ret.DefExpr().getOrThrow()
    CJC_ASSERT(retExpr.Kind() == ExprKind.ALLOCATE)
    let retAddr = cgMod.GetMappedCGValue(ret).GetRawValue()
    let retType = cgMod.GetArenaCGType(ret.GetType().getOrThrow().GetTypeArgs()[0]).GetLLVMType()
    return CreateRetFromSlot(irBuilder, parentFunc, retAddr, retType)
}

private func HandleMultiBranchTerminator(irBuilder: IRBuilder2, multiBranch: ArenaExpr): LLVMValueRef {
    if ((multiBranch.OperandCount() - multiBranch.FirstSuccessor()) == 0) {
        return LLVMNullValue()
    }
    let condValue = irBuilder.GetCGModule().GetMappedCGValue(multiBranch.Operand(0)).GetRawValue()
    let defaultDest = GetOrCreateTerminatorDest(irBuilder, multiBranch.Successor(0))
    let caseValues = multiBranch.IndexPath(start: 1)
    let caseCountHint = UInt32(caseValues.size)
    let switchValue = irBuilder.CreateSwitch(condValue, defaultDest, caseCountHint)
    let condType = unsafe { LLVMTypeOf(condValue) }
    var caseIdx: Int64 = 0
    while (caseIdx < caseValues.size && caseIdx + 1 < (multiBranch.OperandCount() - multiBranch.FirstSuccessor())) {
        let caseValue = unsafe { LLVMConstInt(condType, caseValues[caseIdx], 0) }
        irBuilder.AddSwitchCase(switchValue, caseValue, GetOrCreateTerminatorDest(irBuilder,
            multiBranch.Successor(1 + caseIdx)))
        caseIdx++
    }
    return switchValue
}

private func HandleRaiseException(irBuilder: IRBuilder2, chirExpr: ArenaExpr): LLVMValueRef {
    if (chirExpr.FirstSuccessor() == 0) {
        return irBuilder.CreateUnreachable()
    }
    irBuilder.CheckNoHeapAlloc("llvm.cj.throw.exception")
    let successors = chirExpr.OperandCount() - chirExpr.FirstSuccessor()
    let exceptionValue = irBuilder.GetCGModule().GetMappedCGValue(chirExpr.Operand(0))
    if (successors > 0) {
        let unwindDest = GetOrCreateTerminatorDest(irBuilder, chirExpr.Successor(0))
        try (scope = CodeGenUnwindBlockScope(irBuilder.GetCGModule(), unwindDest)) {
            irBuilder.CallExceptionIntrinsicThrow(exceptionValue.GetRawValue())
        }
    } else {
        irBuilder.CallExceptionIntrinsicThrow(exceptionValue.GetRawValue())
    }
    irBuilder.CreateUnreachable()
    return LLVMNullValue()
}

private func IsCallLikeWithExceptionKind(kind: ExprKind): Bool {
    return kind == ExprKind.TRY_APPLY || kind == ExprKind.TRY_INVOKE ||
        kind == ExprKind.TRY_INVOKESTATIC
}

private func HandleWithExceptionTerminator(irBuilder: IRBuilder2, chirExpr: ArenaExpr,
    emit: (IRBuilder2, ArenaExpr) -> LLVMValueRef): LLVMValueRef {
    let successors = chirExpr.OperandCount() - chirExpr.FirstSuccessor()
    if (successors < 2) {
        return emit(irBuilder, chirExpr)
    }
    let normalDest = GetOrCreateTerminatorDest(irBuilder, chirExpr.Successor(0))
    let unwindDest = GetOrCreateTerminatorDest(irBuilder, chirExpr.Successor(1))
    var result = LLVMNullValue()
    try (scope = CodeGenUnwindBlockScope(irBuilder.GetCGModule(), unwindDest)) {
        result = emit(irBuilder, chirExpr)
    }
    if (!normalDest.isNull()) {
        irBuilder.CreateBr(normalDest)
    }
    return result
}

private func GetOrCreateTerminatorDest(irBuilder: IRBuilder2, block: BlockId): LLVMBasicBlockRef {
    if (let Some(dest) <- irBuilder.GetCGModule().GetMappedBB(block)) {
        return dest
    }
    if (let Some(cgFunc) <- irBuilder.GetInsertCGFunction()) {
        return irBuilder.GetCGModule().CreateOrGetMappedBB(irBuilder, cgFunc.GetRawFunction(), block)
    }
    return LLVMNullBasicBlock()
}
