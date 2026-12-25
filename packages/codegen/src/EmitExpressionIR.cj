package cjcj::codegen

import cjcj::chir.*


func EmitOneExpression(cgMod: CGModule, irBuilder: IRBuilder2, expr: ArenaExpr,
    block: LLVMBasicBlockRef, fn: ArenaFunction): LLVMValueRef {
    if (cgMod.GetCGContext().IsLineInfoEnabled() && let Some(di) <- cgMod.GetDIBuilder()) {
        let loc = di.CreateDILoc(block, expr.GetDebugLocation(), expr.Kind(), Some(fn))
        unsafe { LLVMSetCurrentDebugLocation2(irBuilder.GetBuilder().raw, loc) }
    }
    irBuilder.SetArenaExpression(expr)
    if (cgMod.GetCGContext().GetCompileOptions().enableCompileDebug) {
        irBuilder.CreateLoadInstForParameter(expr)
    }
    return DispatchExpression(irBuilder, expr)
}

func GetExpressionResult(cgMod: CGModule, irBuilder: IRBuilder2, chirExpr: ArenaExpr,
    resultValue: ArenaVal, rawRet: LLVMValueRef): CGValue {
    let sretResult = IsSRetResult(irBuilder, chirExpr, resultValue.id)
    let id = resultValue.TypeId()
    if (id == ARENA_INVALID_ID) { return CGValue(rawRet, None, isSRetArg: sretResult) }
    var resultType = cgMod.GetCGTypeForExpressionResult(id, chirExpr)
    var raw = rawRet
    if (chirExpr.IsApply() && let Some(fn) <- chirExpr.Operand(0).AsFunction() &&
        cgMod.GetCGContext().GetCGPkgContext().UsesSmallAggregateRegisterABI(fn.id) &&
        cgMod.GetOrInsertCGFunction(fn).signature.HasDirectAggregateResult() &&
        !CanUseRegisterAggregateValue(resultValue, cgMod)) {
        // Address-based consumers still receive ordinary initialized storage.
        // For TRY_APPLY, HandleWithExceptionTerminator has already terminated
        // normalDest with `br label %succ`; insert the store before that
        // terminator so the block remains valid LLVM IR.
        raw = irBuilder.CreateEntryAlloca(resultType, name: "call.result.addr")
        let insertBlock = irBuilder.GetInsertBlock()
        let terminator = if (insertBlock.isNull()) { LLVMNullValue() } else {
            unsafe { LLVMGetBasicBlockTerminator(insertBlock) }
        }
        if (!terminator.isNull()) {
            irBuilder.SetInsertPointBefore(terminator)
            irBuilder.CreateStore(rawRet, raw)
            irBuilder.SetInsertPoint(insertBlock)
        } else {
            irBuilder.CreateStore(rawRet, raw)
        }
    }
    let rawTy = unsafe { LLVMTypeOf(raw) }
    let kind = cgMod.GetArenaTypeLayouts().declarations.TypeRow(id).typeKind
    if (kind != TypeKind.TYPE_REFTYPE && kind != TypeKind.TYPE_GENERIC &&
        chirExpr.Kind() != ExprKind.INLINE_ASM &&
        !rawTy.isNull() && unsafe { LLVMGetTypeKind(rawTy) } == 12 &&
        !resultType.IsReference() && !resultType.IsOptionLikeRef()) {
        let refTy = cgMod.GetCGContext().declarations.GetRefTy(cgMod.BodyType(id))
        resultType = cgMod.GetArenaCGType(refTy, addrSpace: unsafe { LLVMGetPointerAddressSpace(rawTy) })
    }
    return cgMod.ValueFromProducer(raw, resultType, sretResult)
}

func CanUseRegisterAggregateValue(value: ArenaVal, cgMod: CGModule): Bool {
    let reader = value.state.reader
    for (i in 0..reader.ReadValue(value.id).userLen) {
        let use = value.state.ExpressionAt(reader.User(value.id, i))
        match (use.Kind()) {
            case ExprKind.FIELD | ExprKind.FIELD_BY_NAME => ()
            case ExprKind.STORE =>
                let addr = use.Operand(1)
                if (use.Operand(0).id != value.id || addr.DefExpr()?.Kind() != Some(ExprKind.ALLOCATE) ||
                    addr.GetType().map({ ty => ty.StripAllRefs().id }) != Some(value.TypeId())) { return false }
            case ExprKind.APPLY | ExprKind.TRY_APPLY =>
                let fn = use.Operand(0).AsFunction() ?? return false
                if (!cgMod.GetCGContext().GetCGPkgContext().UsesSmallAggregateRegisterABI(fn.id)) { return false }
                let sig = cgMod.GetOrInsertCGFunction(fn).signature
                for (j in 1..use.FirstSuccessor()) {
                    if (use.Operand(j).id == value.id && !sig.HasDirectAggregateParam(j - 1)) { return false }
                }
            case _ => return false
        }
    }
    return true
}

private func IsSRetResult(irBuilder: IRBuilder2, chirExpr: ArenaExpr, resultId: ValId): Bool {
    if (let Some(cgFunc) <- irBuilder.GetInsertCGFunction()) {
        if (!cgFunc.IsSRet()) {
            return false
        }
        if (let Some(value) <- chirExpr.state.ReturnValue()) { return value.id == resultId }
    }
    return false
}
