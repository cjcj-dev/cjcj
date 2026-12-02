package cjcj::codegen

import cjcj::chir.ExprMajorKind
import cjcj::chir.ExprId
import cjcj::chir.Expression
import cjcj::chir.Function
import cjcj::chir.LocalVar
import cjcj::chir.Type
import cjcj::chir.TypeKind

func PrepareExpressionBlock(cgMod: CGModule, irBuilder: IRBuilder2, fn: Function): Unit {
    let cgFunc = cgMod.GetOrInsertCGFunction(fn)
    irBuilder.SetInsertCGFunction(cgFunc)
    irBuilder.CreateGenericParaDeclare(cgFunc)
}

func EmitOneExpression(cgMod: CGModule, irBuilder: IRBuilder2, chirExpr: Expression,
    frozenBlock!: Option<(LLVMBasicBlockRef, Function)> = None, arenaExpr!: Option<ExprId> = None): LLVMValueRef {
    let chirExprWrapper = CHIRExprWrapper(chirExpr)
    if (chirExpr.GetParentBlock().isSome()) {
        EmitExpressionLocation(cgMod, irBuilder, chirExprWrapper, frozenBlock)
    }
    irBuilder.SetCHIRExpr(chirExprWrapper, arenaExpr: arenaExpr)
    if (cgMod.GetCGContext().GetCompileOptions().enableCompileDebug) {
        irBuilder.CreateLoadInstForParameter(chirExpr)
    }
    if (chirExpr.GetExprMajorKind() == ExprMajorKind.UNARY_EXPR ||
        chirExpr.GetExprMajorKind() == ExprMajorKind.BINARY_EXPR) {
        EmitExpressionLocation(cgMod, irBuilder, chirExprWrapper, frozenBlock)
    }
    return DispatchExpression(irBuilder, chirExpr)
}

private func EmitExpressionLocation(cgMod: CGModule, irBuilder: IRBuilder2, expr: CHIRExprWrapper,
    frozenBlock: Option<(LLVMBasicBlockRef, Function)>): Unit {
    if (let Some((block, fn)) <- frozenBlock) {
        if (cgMod.GetCGContext().IsLineInfoEnabled() && let Some(di) <- cgMod.GetDIBuilder()) {
            let node = expr.GetExpression()
            let loc = di.CreateDILoc(block, node.GetDebugLocation(), node.GetExprKind(), Some(fn))
            unsafe { LLVMSetCurrentDebugLocation2(irBuilder.GetBuilder().raw, loc) }
        }
    } else {
        irBuilder.EmitLocation(expr)
    }
}

func GetExpressionResult(cgMod: CGModule, irBuilder: IRBuilder2, chirExpr: Expression,
    resultValue: LocalVar, rawRet: LLVMValueRef): CGValue {
    var resultType = if (let Some(valueType) <- resultValue.GetType()) {
        cgMod.GetCGTypeForExpressionResult(valueType, chirExpr)
    } else {
        CGType(cgMod, cgMod.GetCGContext(), Type(TypeKind.TYPE_INVALID))
    }
    if (let Some(valueType) <- resultValue.GetType()) {
        if (ShouldUsePointerResultCGType(valueType, resultType, rawRet)) {
            let rawRetTy = unsafe { LLVMTypeOf(rawRet) }
            let addrspace = unsafe { LLVMGetPointerAddressSpace(rawRetTy) }
            let refTy = cgMod.GetCGContext().GetCHIRBuilder().context.GetRefTy(valueType)
            resultType = CGType.GetOrCreate(cgMod, refTy, extraInfo: TypeExtraInfo(addrspace))
        }
    }
    let sretResult = IsSRetResult(irBuilder, chirExpr, resultValue.nodeId)
    return cgMod.ValueFromProducer(rawRet, resultType, sretResult)
}

private func ShouldUsePointerResultCGType(valueType: Type, resultType: CGType, rawRet: LLVMValueRef): Bool {
    if (valueType.IsRef() || valueType.IsGeneric()) {
        return false
    }
    let rawRetTy = unsafe { LLVMTypeOf(rawRet) }
    if (rawRetTy.isNull() || unsafe { LLVMGetTypeKind(rawRetTy) } != 12) {
        return false
    }
    return !resultType.IsReference() && !IsOptionLikeRefCGType(resultType)
}

private func IsOptionLikeRefCGType(cgType: CGType): Bool {
    if (let Some(enumCGType) <- (cgType as CGEnumType)) {
        return enumCGType.IsOptionLikeRef()
    }
    return false
}

private func IsSRetResult(irBuilder: IRBuilder2, chirExpr: Expression, resultId: Int64): Bool {
    if (let Some(cgFunc) <- irBuilder.GetInsertCGFunction()) {
        if (!cgFunc.IsSRet()) {
            return false
        }
        if (let Some(topLevelFunc) <- chirExpr.GetTopLevelFunc()) {
            if (let Some(returnValue) <- irBuilder.GetCGModule().GetCodeGenReturnValue(topLevelFunc)) {
                return returnValue.nodeId == resultId
            }
        }
    }
    return false
}
