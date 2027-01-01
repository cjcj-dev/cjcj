package cjcj::codegen

import cjcj::chir.*
import cjcj::option.{ArchType, OptimizationLevel}
import std.collection.*
import cjcj::utils.{CJC_ASSERT, OverflowStrategy}

private class OverflowIntrinsicInfo {
    public let exprKind: ExprKind
    public let strategy: OverflowStrategy

    public init(exprKind: ExprKind, strategy: OverflowStrategy) {
        this.exprKind = exprKind
        this.strategy = strategy
    }
}

private class OverflowCalcAllocaInsts {
    public let base: LLVMValueRef
    public let acc: LLVMValueRef
    public let exp: LLVMValueRef

    public init(base: LLVMValueRef, acc: LLVMValueRef, exp: LLVMValueRef) {
        this.base = base
        this.acc = acc
        this.exp = exp
    }
}

private class StructInfo {
    public let alc: LLVMValueRef
    public let alcTy: LLVMTypeRef
    public let tys: ArrayList<LLVMTypeRef>

    public init(alc: LLVMValueRef, alcTy: LLVMTypeRef, tys: ArrayList<LLVMTypeRef>) {
        this.alc = alc
        this.alcTy = alcTy
        this.tys = tys
    }
}

func ArithmeticOverflowStrategy(expr: ArenaExpr, strategy: OverflowStrategy): OverflowStrategy {
    if (strategy != OverflowStrategy.THROWING ||
        (expr.Annotation(CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO) ?? 0) != 1) { return strategy }
    // Division by zero and invalid shift counts have their own exception semantics.
    return match (expr.GetOpKind()) {
        case ExprKind.ADD | ExprKind.SUB | ExprKind.MUL | ExprKind.NEG => OverflowStrategy.WRAPPING
        case _ => strategy
    }
}

public func GenerateTryUnaryExpression(irBuilder: IRBuilder2, expr: ArenaExpr): LLVMValueRef {
    let kind = expr.GetOpKind()
    let lhs = expr.Operand(0)
    let lhsValue = irBuilder.GetCGModule().GetMappedCGValue(lhs)
    let strategy = ArithmeticOverflowStrategy(expr, OverflowStrategy.THROWING)
    return GenerateOverflowUnary(irBuilder, strategy, kind, lhs, lhsValue.GetRawValue(), expr.ResultType())
}

public func GenerateOverflowIntrinsic(irBuilder: IRBuilder2, kind: IntrinsicKind, args: ArenaOperands,
    resultType: Option<ArenaTypeRef>): LLVMValueRef {
    let mapped = GetOverflowIntrinsicInfo(kind)
    if (let Some(info) <- mapped) {
        let exprKind = info.exprKind
        let strategy = info.strategy
        if (IsOverflowIncOrDec(kind)) {
            if (args.size != 1) {
                return LLVMNullValue()
            }
            return GenerateOverflowIncOrDec(irBuilder, strategy, exprKind, args[0], resultType)
        }
        if (exprKind == ExprKind.NEG) {
            if (args.size != 1) {
                return LLVMNullValue()
            }
            let argValue = irBuilder.GetCGModule().GetMappedCGValue(args[0]).GetRawValue()
            return GenerateOverflowUnary(irBuilder, strategy, exprKind, args[0], argValue, resultType)
        }
        if (args.size < 2) {
            return LLVMNullValue()
        }
        return GenerateOverflowBinary(irBuilder, strategy, exprKind, args[0], args[1], resultType)
    }
    return LLVMNullValue()
}

public func IsOverflowIntrinsic(kind: IntrinsicKind): Bool {
    return GetOverflowIntrinsicInfo(kind).isSome()
}

public func GenerateOverflowBinary(irBuilder: IRBuilder2, strategy: OverflowStrategy, kind: ExprKind,
    lhs: ArenaVal, rhs: ArenaVal, resultType: Option<ArenaTypeRef>): LLVMValueRef {
    let lhsValue = irBuilder.GetCGModule().GetMappedCGValue(lhs).GetRawValue()
    let rhsValue = irBuilder.GetCGModule().GetMappedCGValue(rhs).GetRawValue()
    if (strategy == OverflowStrategy.SATURATING) {
        let saturated = GenerateSaturatingBinaryIntOp(irBuilder, kind, lhs, lhsValue, rhsValue)
        if (!saturated.isNull()) {
            return saturated
        }
    }
    if (kind == ExprKind.DIV || kind == ExprKind.MOD) {
        return GenerateOverflowDivOrMod(irBuilder, strategy, kind, lhs, rhs, lhsValue, rhsValue, resultType)
    }
    if (strategy == OverflowStrategy.WRAPPING) {
        return GenerateOverflowWrappingArithmeticOp(irBuilder, kind, lhs, rhs, lhsValue, rhsValue, resultType)
    }
    if (strategy == OverflowStrategy.SATURATING) {
        return GenerateCheckedOverflowBinary(irBuilder, kind, lhs, lhsValue, rhsValue, resultType, strategy: strategy)
    }
    if (strategy == OverflowStrategy.CHECKED) {
        return GenerateCheckedOverflowBinary(irBuilder, kind, lhs, lhsValue, rhsValue, resultType,
            strategy: strategy)
    }
    if (strategy == OverflowStrategy.THROWING) {
        return GenerateThrowingBinaryIntOp(irBuilder, kind, lhs, rhs, lhsValue, rhsValue, resultType)
    }
    return LLVMNullValue()
}

private func GenerateOverflowIncOrDec(irBuilder: IRBuilder2, strategy: OverflowStrategy, kind: ExprKind,
    value: ArenaVal, resultType: Option<ArenaTypeRef>): LLVMValueRef {
    let valueRef = irBuilder.GetCGModule().GetMappedCGValue(value).GetRawValue()
    let oneValue = unsafe { LLVMConstInt(LLVMTypeOf(valueRef), 1u64, 0) }
    if (strategy == OverflowStrategy.WRAPPING) {
        return irBuilder.CreateBinaryTyped(kind, valueRef, oneValue, value.GetType(), resultType,
            name: ExprKindNameForIR(kind))
    }
    if (strategy == OverflowStrategy.SATURATING) {
        let saturated = GenerateSaturatingBinaryIntOp(irBuilder, kind, value, valueRef, oneValue)
        if (!saturated.isNull()) {
            return saturated
        }
    }
    if (strategy == OverflowStrategy.THROWING || strategy == OverflowStrategy.CHECKED ||
        strategy == OverflowStrategy.SATURATING) {
        return GenerateCheckedOverflowBinary(irBuilder, kind, value, valueRef, oneValue, resultType, strategy: strategy)
    }
    return LLVMNullValue()
}

public func GenerateOverflowUnary(irBuilder: IRBuilder2, strategy: OverflowStrategy, kind: ExprKind,
    operand: ArenaVal, operandValue: LLVMValueRef, resultType: Option<ArenaTypeRef>): LLVMValueRef {
    if (strategy == OverflowStrategy.WRAPPING) {
        return irBuilder.CreateUnaryTyped(kind, operandValue, operand.GetType(), name: ExprKindNameForIR(kind))
    }
    if (strategy == OverflowStrategy.SATURATING) {
        let saturated = GenerateSaturatingUnaryIntOp(irBuilder, kind, operand, operandValue)
        if (!saturated.isNull()) {
            return saturated
        }
        return GenerateCheckedOverflowUnary(irBuilder, kind, operand, operandValue, resultType, strategy: strategy)
    }
    if (strategy == OverflowStrategy.CHECKED) {
        return GenerateCheckedOverflowUnary(irBuilder, kind, operand, operandValue, resultType, strategy: strategy)
    }
    if (strategy == OverflowStrategy.THROWING) {
        return GenerateThrowingUnaryIntOp(irBuilder, kind, operand, operandValue, resultType)
    }
    return LLVMNullValue()
}

private func GenerateThrowingBinaryIntOp(irBuilder: IRBuilder2, kind: ExprKind, lhs: ArenaVal, rhs: ArenaVal,
    lhsValue: LLVMValueRef, rhsValue: LLVMValueRef, resultType: Option<ArenaTypeRef>): LLVMValueRef {
    if (kind == ExprKind.DIV || kind == ExprKind.MOD) {
        return GenerateDivOrModThrowingOnZero(irBuilder, kind, lhs, Some(rhs), lhsValue, rhsValue, resultType)
    }
    if (kind == ExprKind.LSHIFT || kind == ExprKind.RSHIFT) {
        return GenerateCheckedShift(irBuilder, kind, lhs, rhs, lhsValue, rhsValue, resultType)
    }
    if (kind == ExprKind.ADD || kind == ExprKind.SUB || kind == ExprKind.MUL || kind == ExprKind.EXP) {
        return GenerateCheckedOverflowBinary(irBuilder, kind, lhs, lhsValue, rhsValue, resultType)
    }
    return irBuilder.CreateBinaryTyped(kind, lhsValue, rhsValue, lhs.GetType(), resultType,
        name: ExprKindNameForIR(kind))
}

private func GenerateThrowingUnaryIntOp(irBuilder: IRBuilder2, kind: ExprKind, operand: ArenaVal,
    operandValue: LLVMValueRef, resultType: Option<ArenaTypeRef>): LLVMValueRef {
    if (kind == ExprKind.NEG) {
        return GenerateCheckedOverflowUnary(irBuilder, kind, operand, operandValue, resultType)
    }
    return irBuilder.CreateUnaryTyped(kind, operandValue, operand.GetType(), name: ExprKindNameForIR(kind))
}

private func GenerateOverflowWrappingArithmeticOp(irBuilder: IRBuilder2, kind: ExprKind, lhs: ArenaVal, rhs: ArenaVal,
    lhsValue: LLVMValueRef, rhsValue: LLVMValueRef, resultType: Option<ArenaTypeRef>): LLVMValueRef {
    if (kind == ExprKind.NEG) {
        return HandleNegExpression(irBuilder, lhsValue)
    }
    if (kind == ExprKind.EXP) {
        return GenerateBinaryExpOperation(irBuilder,
            CGValue(lhsValue, irBuilder.GetCGModule().ResolveType(lhs.TypeId())),
            CGValue(rhsValue, irBuilder.GetCGModule().ResolveType(rhs.TypeId())))
    }
    return GenerateWrappingBinaryIntOp(irBuilder, kind, lhs, rhs, lhsValue, rhsValue, resultType)
}

private func GenerateWrappingBinaryIntOp(irBuilder: IRBuilder2, kind: ExprKind, lhs: ArenaVal, rhs: ArenaVal,
    lhsValue: LLVMValueRef, rhsValue: LLVMValueRef, resultType: Option<ArenaTypeRef>): LLVMValueRef {
    let rhsRawValue = MaybeCastShiftRHS(irBuilder, kind, lhs, rhs, rhsValue)
    return irBuilder.CreateBinaryTyped(kind, lhsValue, rhsRawValue, lhs.GetType(), resultType,
        name: ExprKindNameForIR(kind))
}

private func OverflowOpTag(kind: ExprKind): UInt64 {
    return match (kind) {
        case ExprKind.ADD => 1u64
        case ExprKind.SUB => 2u64
        case ExprKind.MUL => 3u64
        case _ => 0u64
    }
}

private func OverflowCallIRName(kind: ExprKind): String {
    return match (kind) {
        case ExprKind.ADD => "add.overflow"
        case ExprKind.SUB => "sub.overflow"
        case ExprKind.MUL => "mul.overflow"
        case ExprKind.NEG => "neg.overflow"
        case _ => ExprKindNameForIR(kind) + ".overflow"
    }
}

private func GenerateOverflowCheckedFunc(irBuilder: IRBuilder2, kind: ExprKind, lhs: ArenaVal,
    lhsValue: LLVMValueRef, rhsValue: LLVMValueRef): LLVMValueRef {
    let opKind = if (kind == ExprKind.NEG) { ExprKind.SUB } else { kind }
    let opTag = OverflowOpTag(opKind)
    if (opTag == 0u64) {
        return LLVMNullValue()
    }
    let cgMod = irBuilder.GetCGModule()
    let cgType = cgMod.ResolveType(lhs.TypeId())
    let operandType = cgType.GetLLVMType()
    let isSigned = IsSignedOverflowType(lhs.GetType())
    let (arg0, arg1) = if (kind == ExprKind.NEG) {
        (unsafe { LLVMConstInt(operandType, 0u64, 0) }, lhsValue)
    } else {
        (lhsValue, rhsValue)
    }
    let isInt = !operandType.isNull() && unsafe { LLVMGetTypeKind(operandType) } == BUILDER_LLVM_INTEGER_TYPE_KIND
    let (function, functionType) = if (isInt) {
        let bitWidth = unsafe { LLVMGetIntTypeWidth(operandType) }
        let cacheKey = (UInt64(bitWidth) << 4) | (if (isSigned) { 8u64 } else { 0u64 }) | opTag
        if (let Some(cached) <- cgMod.GetCachedOverflowIntrinsic(cacheKey)) {
            cached
        } else {
            let boolType = unsafe { LLVMInt1TypeInContext(irBuilder.GetLLVMContext().raw) }
            let returnType = irBuilder.CreateAnonymousStructType2(operandType, boolType)
            let paramPtr = irBuilder.operands.Copy2(operandType, operandType)
            let fnTy = unsafe { LLVMFunctionType(returnType, paramPtr, 2u32, 0) }
            let functionName = OverflowIntrinsicName(opKind, lhs.GetType()) + "." + IntegerTypeName(bitWidth)
            let fn = cgMod.GetOrInsertFunction(functionName, fnTy)
            cgMod.CacheOverflowIntrinsic(cacheKey, (fn, fnTy))
            (fn, fnTy)
        }
    } else {
        let intrinsicName = OverflowIntrinsicName(opKind, lhs.GetType())
        if (intrinsicName.isEmpty()) {
            return LLVMNullValue()
        }
        let boolType = unsafe { LLVMInt1TypeInContext(irBuilder.GetLLVMContext().raw) }
        let returnType = irBuilder.CreateAnonymousStructType2(operandType, boolType)
        let paramPtr = irBuilder.operands.Copy2(operandType, operandType)
        let fnTy = unsafe { LLVMFunctionType(returnType, paramPtr, 2u32, 0) }
        let functionName = intrinsicName + "." + GetTypeName(cgType)
        (cgMod.GetOrInsertFunction(functionName, fnTy), fnTy)
    }
    return irBuilder.CreateCall2(function, functionType, arg0, arg1, name: OverflowCallIRName(kind))
}

private func GenerateCheckedOverflowBinary(irBuilder: IRBuilder2, kind: ExprKind, lhs: ArenaVal,
    lhsValue: LLVMValueRef, rhsValue: LLVMValueRef, resultType: Option<ArenaTypeRef>,
    strategy!: OverflowStrategy = OverflowStrategy.THROWING): LLVMValueRef {
    if (kind == ExprKind.EXP) {
        return GenerateOverflowCheckPow(irBuilder, kind, lhs, lhsValue, rhsValue, resultType, strategy)
    }
    let overflowPair = GenerateOverflowCheckedFunc(irBuilder, kind, lhs, lhsValue, rhsValue)
    if (overflowPair.isNull()) {
        return irBuilder.CreateBinaryTyped(kind, lhsValue, rhsValue, lhs.GetType(), resultType,
            name: ExprKindNameForIR(kind))
    }
    let overflow = irBuilder.CreateExtractValue(overflowPair, 1u32)
    return EmitOverflowCheck(irBuilder, overflow, { => irBuilder.CreateExtractValue(overflowPair, 0u32) }, strategy,
        kind, lhs, lhsValue, rhsValue, resultType)
}

private func EmitPowerProduct(ir: IRBuilder2, checkedLhs: Option<ArenaVal>, a: LLVMValueRef, b: LLVMValueRef,
    earlierOverflow: LLVMValueRef): (LLVMValueRef, LLVMValueRef) {
    if (let Some(lhs) <- checkedLhs) {
        let pair = GenerateOverflowCheckedFunc(ir, ExprKind.MUL, lhs, a, b)
        let overflow = ir.CreateOr(earlierOverflow, ir.CreateExtractValue(pair, 1u32))
        return (ir.CreateExtractValue(pair, 0u32), overflow)
    }
    return (ir.CreateBinary(ExprKind.MUL, a, b), earlierOverflow)
}

func EmitSmallIntegerPower(ir: IRBuilder2, base: LLVMValueRef, exponent: UInt64,
    checkedLhs: Option<ArenaVal>): (LLVMValueRef, LLVMValueRef) {
    if (exponent == 0) { return (unsafe { LLVMConstInt(LLVMTypeOf(base), 1u64, 0) }, ir.GetFalse()) }
    if (exponent == 1) { return (base, ir.GetFalse()) }
    let (half, earlierOverflow) = EmitSmallIntegerPower(ir, base, exponent / 2, checkedLhs)
    let (square, overflow) = EmitPowerProduct(ir, checkedLhs, half, half, earlierOverflow)
    if (exponent % 2 == 0) { return (square, overflow) }
    return EmitPowerProduct(ir, checkedLhs, square, base, overflow)
}

private func GenerateOverflowCheckPow(irBuilder: IRBuilder2, kind: ExprKind, lhs: ArenaVal, lhsValue: LLVMValueRef,
    rhsValue: LLVMValueRef, resultType: Option<ArenaTypeRef>,
    strategy: OverflowStrategy): LLVMValueRef {
    if (let Some(exponent) <- SmallPowerExponent(rhsValue)) {
        // For |base| >= 2, every intermediate has strictly smaller magnitude
        // than the final power. An earlier overflow therefore proves overflow
        // even if a later multiply of the wrapped result happens to fit.
        let (value, overflow) = EmitSmallIntegerPower(irBuilder, lhsValue, exponent, Some(lhs))
        return EmitOverflowCheck(irBuilder, overflow, { => value }, strategy, kind, lhs, lhsValue, rhsValue, resultType)
    }
    let elemLLVMType = unsafe { LLVMTypeOf(lhsValue) }
    let boolType = unsafe { LLVMInt1TypeInContext(irBuilder.GetLLVMContext().raw) }
    let pairTypes = ArrayList<LLVMTypeRef>()
    pairTypes.add(elemLLVMType)
    pairTypes.add(boolType)
    let pairType = irBuilder.CreateAnonymousStructType(pairTypes)
    let pairSlot = irBuilder.CreateEntryAlloca(pairType, name: "pow.ov")
    let valInfo = StructInfo(pairSlot, pairType, pairTypes)
    let blocks = irBuilder.CreateAndInsertBasicBlocks(MakeBlockNameList("pow.check.param", "pow.calc", "pow.end"))
    CJC_ASSERT(blocks.size == 3)
    irBuilder.CreateBr(blocks[0])

    irBuilder.SetInsertPoint(blocks[0])
    GenerateOverflowPowCheckParam(irBuilder, lhsValue, rhsValue, valInfo, blocks[1], blocks[2])

    irBuilder.SetInsertPoint(blocks[1])
    GenerateOverflowPowCalc(irBuilder, lhs, lhsValue, rhsValue, valInfo, blocks[2])
    irBuilder.CreateBr(blocks[2])

    irBuilder.SetInsertPoint(blocks[2])
    let overflowFlag = irBuilder.CreateLoad(boolType, irBuilder.CreateStructGEP(pairType, pairSlot, 1u32))
    return EmitOverflowCheck(irBuilder, overflowFlag,
        { => irBuilder.CreateLoad(elemLLVMType, irBuilder.CreateStructGEP(pairType, pairSlot, 0u32)) }, strategy, kind,
        lhs, lhsValue, rhsValue, resultType)
}

private func GenerateOverflowPowCheckParam(irBuilder: IRBuilder2, lhsValue: LLVMValueRef, rhsValue: LLVMValueRef,
    valInfo: StructInfo, powCalcBB: LLVMBasicBlockRef, powEndBB: LLVMBasicBlockRef): Unit {
    let elemLLVMType = unsafe { LLVMTypeOf(lhsValue) }
    let zeroValue = unsafe { LLVMConstInt(elemLLVMType, 0u64, 0) }
    let oneValue = unsafe { LLVMConstInt(elemLLVMType, 1u64, 0) }
    let negativeOneValue = unsafe { LLVMConstInt(elemLLVMType, UInt64.Max, 1) }
    let falseValue = irBuilder.GetFalse()
    let blockNames = ArrayList<String>()
    blockNames.add("base.eq.one")
    blockNames.add("base.neq.one")
    blockNames.add("base.eq.zero")
    blockNames.add("base.neq.zero")
    blockNames.add("base.eq.neg.one")
    let blocks = irBuilder.CreateAndInsertBasicBlocks(blockNames)
    CJC_ASSERT(blocks.size == 5)
    let baseEqOneCond = irBuilder.CreateOr(
        irBuilder.CreateICmp(LLVMIntPredicate.EQ, lhsValue, oneValue),
        irBuilder.CreateICmp(LLVMIntPredicate.EQ, rhsValue, zeroValue))
    irBuilder.CreateCondBr(baseEqOneCond, blocks[0], blocks[1])

    irBuilder.SetInsertPoint(blocks[0])
    irBuilder.CreateStore(oneValue, irBuilder.CreateStructGEP(valInfo.alcTy, valInfo.alc, 0u32))
    irBuilder.CreateStore(falseValue, irBuilder.CreateStructGEP(valInfo.alcTy, valInfo.alc, 1u32))
    irBuilder.CreateBr(powEndBB)

    irBuilder.SetInsertPoint(blocks[1])
    let baseEqZeroCond = irBuilder.CreateICmp(LLVMIntPredicate.EQ, lhsValue, zeroValue)
    irBuilder.CreateCondBr(baseEqZeroCond, blocks[2], blocks[3])

    irBuilder.SetInsertPoint(blocks[2])
    irBuilder.CreateStore(zeroValue, irBuilder.CreateStructGEP(valInfo.alcTy, valInfo.alc, 0u32))
    irBuilder.CreateStore(falseValue, irBuilder.CreateStructGEP(valInfo.alcTy, valInfo.alc, 1u32))
    irBuilder.CreateBr(powEndBB)

    irBuilder.SetInsertPoint(blocks[3])
    let baseEqNegOneCond = irBuilder.CreateICmp(LLVMIntPredicate.EQ, lhsValue, negativeOneValue)
    irBuilder.CreateCondBr(baseEqNegOneCond, blocks[4], powCalcBB)

    irBuilder.SetInsertPoint(blocks[4])
    GenerateOverflowPowCheckParamBaseEqNegOne(irBuilder, rhsValue, valInfo, powEndBB)
}

private func GenerateOverflowPowCheckParamBaseEqNegOne(irBuilder: IRBuilder2, rhsValue: LLVMValueRef,
    valInfo: StructInfo, powEndBB: LLVMBasicBlockRef): Unit {
    let elemLLVMType = valInfo.tys[0]
    let oneValue = unsafe { LLVMConstInt(elemLLVMType, 1u64, 0) }
    let negativeOneValue = unsafe { LLVMConstInt(elemLLVMType, UInt64.Max, 1) }
    let falseValue = irBuilder.GetFalse()
    let blocks = irBuilder.CreateAndInsertBasicBlocks(MakeBlockNameList("exp.is.odd", "exp.is.even"))
    CJC_ASSERT(blocks.size == 2)
    let expAndOne = irBuilder.CreateBinaryTyped(ExprKind.BITAND, rhsValue, oneValue, None, None, name: "and")
    let expIsOddCond = irBuilder.CreateICmp(LLVMIntPredicate.EQ, expAndOne, oneValue, name: "icmpeq")
    irBuilder.CreateCondBr(expIsOddCond, blocks[0], blocks[1])

    irBuilder.SetInsertPoint(blocks[0])
    irBuilder.CreateStore(negativeOneValue, irBuilder.CreateStructGEP(valInfo.alcTy, valInfo.alc, 0u32))
    irBuilder.CreateStore(falseValue, irBuilder.CreateStructGEP(valInfo.alcTy, valInfo.alc, 1u32))
    irBuilder.CreateBr(powEndBB)

    irBuilder.SetInsertPoint(blocks[1])
    irBuilder.CreateStore(oneValue, irBuilder.CreateStructGEP(valInfo.alcTy, valInfo.alc, 0u32))
    irBuilder.CreateStore(falseValue, irBuilder.CreateStructGEP(valInfo.alcTy, valInfo.alc, 1u32))
    irBuilder.CreateBr(powEndBB)
}

private func GenerateOverflowPowCalc(irBuilder: IRBuilder2, lhs: ArenaVal, lhsValue: LLVMValueRef,
    rhsValue: LLVMValueRef, valInfo: StructInfo, powEndBB: LLVMBasicBlockRef): Unit {
    let elemLLVMType = valInfo.tys[0]
    let rhsLLVMType = unsafe { LLVMTypeOf(rhsValue) }
    let oneValue = unsafe { LLVMConstInt(elemLLVMType, 1u64, 0) }
    let allocaInsts = OverflowCalcAllocaInsts(irBuilder.CreateEntryAlloca(elemLLVMType, name: "base"),
        irBuilder.CreateEntryAlloca(elemLLVMType, name: "acc"), irBuilder.CreateEntryAlloca(rhsLLVMType, name: "exp"))
    irBuilder.CreateStore(lhsValue, allocaInsts.base)
    irBuilder.CreateStore(rhsValue, allocaInsts.exp)
    irBuilder.CreateStore(oneValue, allocaInsts.acc)
    let blocks = irBuilder.CreateAndInsertBasicBlocks(MakeBlockNameList("while", "while.then", "while.end"))
    CJC_ASSERT(blocks.size == 3)
    irBuilder.CreateBr(blocks[0])

    irBuilder.SetInsertPoint(blocks[0])
    let expValue = irBuilder.CreateLoad(rhsLLVMType, allocaInsts.exp)
    let condValue = irBuilder.CreateICmp(LLVMIntPredicate.UGT, expValue, oneValue, name: "icmpugt")
    irBuilder.CreateCondBr(condValue, blocks[1], blocks[2])

    irBuilder.SetInsertPoint(blocks[1])
    GenerateOverflowCalcPowBody(irBuilder, lhs, rhsLLVMType, allocaInsts, valInfo, powEndBB)
    irBuilder.CreateBr(blocks[0])

    irBuilder.SetInsertPoint(blocks[2])
    let accValue = irBuilder.CreateLoad(elemLLVMType, allocaInsts.acc)
    let baseValue = irBuilder.CreateLoad(elemLLVMType, allocaInsts.base)
    let rightValue = GenerateOverflowCheckedFunc(irBuilder, ExprKind.MUL, lhs, accValue, baseValue)
    irBuilder.CreateStore(rightValue, valInfo.alc)
}

private func GenerateOverflowCalcPowBody(irBuilder: IRBuilder2, lhs: ArenaVal, rhsLLVMType: LLVMTypeRef,
    allocaInsts: OverflowCalcAllocaInsts, valInfo: StructInfo, powEndBB: LLVMBasicBlockRef): Unit {
    let elemLLVMType = valInfo.tys[0]
    let blocks = irBuilder.CreateAndInsertBasicBlocks(MakeBlockNameList("if.then", "if.end"))
    CJC_ASSERT(blocks.size == 2)
    let expValue = irBuilder.CreateLoad(rhsLLVMType, allocaInsts.exp)
    let oneValue = unsafe { LLVMConstInt(elemLLVMType, 1u64, 0) }
    let expAndOne = irBuilder.CreateBinaryTyped(ExprKind.BITAND, expValue, oneValue, None, None, name: "and")
    let condValue = irBuilder.CreateICmp(LLVMIntPredicate.EQ, expAndOne, oneValue, name: "icmpeq")
    irBuilder.CreateCondBr(condValue, blocks[0], blocks[1])

    irBuilder.SetInsertPoint(blocks[0])
    GenerateOverflowCalcMul(irBuilder, lhs, allocaInsts, true, valInfo, powEndBB)
    irBuilder.CreateBr(blocks[1])

    irBuilder.SetInsertPoint(blocks[1])
    let twoValue = unsafe { LLVMConstInt(elemLLVMType, 2u64, 0) }
    var newExpValue = LLVMNullValue()
    try (nameCString = unsafe { LibC.mallocCString("") }.asResource()) {
        newExpValue = unsafe { LLVMBuildUDiv(irBuilder.GetBuilder().raw, expValue, twoValue, nameCString.value) }
    }
    irBuilder.CreateStore(newExpValue, allocaInsts.exp)
    GenerateOverflowCalcMul(irBuilder, lhs, allocaInsts, false, valInfo, powEndBB)
}

private func GenerateOverflowCalcMul(irBuilder: IRBuilder2, lhs: ArenaVal, allocaInsts: OverflowCalcAllocaInsts,
    isOddExp: Bool, valInfo: StructInfo, powEndBB: LLVMBasicBlockRef): Unit {
    let blocks = irBuilder.CreateAndInsertBasicBlocks(MakeBlockNameList("if.then", "if.end"))
    CJC_ASSERT(blocks.size == 2)
    let baseValue = irBuilder.CreateLoad(valInfo.tys[0], allocaInsts.base)
    let leftValue = if (isOddExp) {
        irBuilder.CreateLoad(valInfo.tys[0], allocaInsts.acc)
    } else {
        baseValue
    }
    let rightValue = GenerateOverflowCheckedFunc(irBuilder, ExprKind.MUL, lhs, leftValue, baseValue)
    irBuilder.CreateStore(rightValue, valInfo.alc)
    let flagPtr = irBuilder.CreateStructGEP(valInfo.alcTy, valInfo.alc, 1u32)
    let condValue = irBuilder.CreateLoad(valInfo.tys[1], flagPtr)
    irBuilder.CreateCondBr(condValue, blocks[0], blocks[1])

    irBuilder.SetInsertPoint(blocks[0])
    irBuilder.CreateBr(powEndBB)

    irBuilder.SetInsertPoint(blocks[1])
    let retValuePtr = irBuilder.CreateStructGEP(valInfo.alcTy, valInfo.alc, 0u32)
    let retNewValue = irBuilder.CreateLoad(valInfo.tys[0], retValuePtr)
    if (isOddExp) {
        irBuilder.CreateStore(retNewValue, allocaInsts.acc)
    } else {
        irBuilder.CreateStore(retNewValue, allocaInsts.base)
    }
}

private func GenerateCheckedOverflowUnary(irBuilder: IRBuilder2, kind: ExprKind, operand: ArenaVal,
    operandValue: LLVMValueRef, resultType: Option<ArenaTypeRef>,
    strategy!: OverflowStrategy = OverflowStrategy.THROWING): LLVMValueRef {
    if (kind != ExprKind.NEG) {
        return irBuilder.CreateUnaryTyped(kind, operandValue, operand.GetType(), name: ExprKindNameForIR(kind))
    }
    let zeroValue = unsafe { LLVMConstInt(LLVMTypeOf(operandValue), 0u64, 0) }
    return GenerateCheckedOverflowBinary(irBuilder, ExprKind.SUB, operand, zeroValue, operandValue, resultType,
        strategy: strategy)
}

internal func TryResolveConstantInt(irBuilder: IRBuilder2, operand: Option<ArenaVal>,
    rawValue: LLVMValueRef): Option<LLVMValueRef> {
    if (!rawValue.isNull() && unsafe { LLVMSelfhostIsConstantInt(rawValue) } != 0) {
        return Some(rawValue)
    }
    if (!rawValue.isNull() && !unsafe { LLVMIsALoadInst(rawValue) }.isNull()) {
        let ptr = unsafe { LLVMGetOperand(rawValue, 0u32) }
        let gv = unsafe { LLVMIsAGlobalVariable(ptr) }
        if (!gv.isNull() && unsafe { LLVMIsGlobalConstant(gv) } != 0) {
            let initVal = unsafe { LLVMGetInitializer(gv) }
            if (!initVal.isNull() && unsafe { LLVMSelfhostIsConstantInt(initVal) } != 0 &&
                unsafe { LLVMTypeOf(initVal) }.toUIntNative() == unsafe { LLVMTypeOf(rawValue) }.toUIntNative()) {
                return Some(initVal)
            }
        }
    }
    if (let Some(val) <- operand) {
        if (let Some(def) <- val.DefExpr()) {
            if (def.Kind() == ExprKind.CONSTANT && def.OperandCount() >= 1) {
                let c = def.Operand(0)
                let slot = c.ConstSlot()
                if (slot.kind == 2u8 || slot.kind == 4u8) {
                    let ty = unsafe { LLVMTypeOf(rawValue) }
                    if (!ty.isNull()) {
                        return Some(unsafe { LLVMConstInt(ty, slot.bits, if (slot.kind == 2u8) { 1 } else { 0 }) })
                    }
                }
            }
            if (def.Kind() == ExprKind.NUMERIC_CAST && def.OperandCount() >= 1) {
                let src = def.Operand(0)
                let srcVal = irBuilder.GetCGModule().GetMappedCGValue(src).GetRawValue()
                if (let Some(srcConst) <- TryResolveConstantInt(irBuilder, Some(src), srcVal)) {
                    let dstTy = unsafe { LLVMTypeOf(rawValue) }
                    let srcTy = unsafe { LLVMTypeOf(srcConst) }
                    if (!dstTy.isNull() && !srcTy.isNull()) {
                        let srcW = unsafe { LLVMGetIntTypeWidth(srcTy) }
                        let dstW = unsafe { LLVMGetIntTypeWidth(dstTy) }
                        let bits = unsafe { LLVMConstIntGetZExtValue(srcConst) }
                        if (srcW <= 64u32 && dstW <= 64u32) {
                            let srcSigned = src.GetType().map({ t => t.IsSignedInteger() }) ?? false
                            if (dstW <= srcW) {
                                return Some(unsafe { LLVMConstInt(dstTy, bits, 0) })
                            }
                            if (!srcSigned) {
                                let mask = if (srcW == 64u32) { UInt64.Max } else { (1u64 << UInt64(srcW)) - 1u64 }
                                return Some(unsafe { LLVMConstInt(dstTy, bits & mask, 0) })
                            }
                        }
                    }
                }
            }
        }
    }
    return None
}

internal func IsConstantNonNegativeBelow(constantVal: LLVMValueRef, limit: UInt64): Bool {
    if (constantVal.isNull() || unsafe { LLVMSelfhostIsConstantInt(constantVal) } == 0) {
        return false
    }
    let ty = unsafe { LLVMTypeOf(constantVal) }
    if (ty.isNull()) { return false }
    let width = unsafe { LLVMGetIntTypeWidth(ty) }
    if (width == 0u32 || width > 64u32) { return false }
    let mask = if (width == 64u32) { UInt64.Max } else { (1u64 << UInt64(width)) - 1u64 }
    let signBit = 1u64 << UInt64(width - 1u32)
    let bits = unsafe { LLVMConstIntGetZExtValue(constantVal) } & mask
    return (bits & signBit) == 0u64 && bits < limit
}

internal func IsProvenInBoundsShiftCount(irBuilder: IRBuilder2, rhs: ArenaVal, rhsValue: LLVMValueRef,
    leftBitWidth: UInt64): Bool {
    if (let Some(c) <- TryResolveConstantInt(irBuilder, Some(rhs), rhsValue)) {
        if (IsConstantNonNegativeBelow(c, leftBitWidth)) { return true }
    }
    if (let Some(def) <- rhs.DefExpr()) {
        if (def.Kind() == ExprKind.BITAND && def.OperandCount() >= 2) {
            for (idx in 0..2) {
                let op = def.Operand(idx)
                let opRaw = irBuilder.GetCGModule().GetMappedCGValue(op).GetRawValue()
                if (let Some(c) <- TryResolveConstantInt(irBuilder, Some(op), opRaw)) {
                    if (IsConstantNonNegativeBelow(c, leftBitWidth)) { return true }
                }
            }
        }
    }
    return false
}

private func GenerateDivOrModThrowingOnZero(irBuilder: IRBuilder2, kind: ExprKind, lhs: ArenaVal,
    rhs: Option<ArenaVal>, lhsValue: LLVMValueRef, rhsValue: LLVMValueRef,
    resultType: Option<ArenaTypeRef>): LLVMValueRef {
    if (let Some(constRhs) <- TryResolveConstantInt(irBuilder, rhs, rhsValue)) {
        if (unsafe { LLVMSelfhostIsNullConstant(constRhs) } == 0) {
            return irBuilder.CreateBinaryTyped(kind, lhsValue, rhsValue, lhs.GetType(), resultType,
                name: ExprKindNameForIR(kind))
        }
    }
    let currentBlock = irBuilder.GetInsertBlock()
    if (currentBlock.isNull()) {
        return irBuilder.CreateBinaryTyped(kind, lhsValue, rhsValue, lhs.GetType(), resultType,
            name: ExprKindNameForIR(kind))
    }
    let parentFunction = unsafe { LLVMGetBasicBlockParent(currentBlock) }
    if (parentFunction.isNull()) {
        return irBuilder.CreateBinaryTyped(kind, lhsValue, rhsValue, lhs.GetType(), resultType,
            name: ExprKindNameForIR(kind))
    }
    let blocks = irBuilder.CreateAndInsertBasicBlocks(MakeBlockNameList("divisorIs0", "divisorIsNot0"))
    if (blocks.size < 2) {
        return LLVMNullValue()
    }
    let zeroValue = unsafe { LLVMConstInt(LLVMTypeOf(rhsValue), 0u64, 0) }
    let divisorIsZero = irBuilder.CreateICmp(LLVMIntPredicate.EQ, rhsValue, zeroValue, name: "div.zero")
    let divBr = irBuilder.CreateCondBr(divisorIsZero, blocks[0], blocks[1])
    irBuilder.AttachColdBranchWeights(divBr, true)
    irBuilder.SetInsertPoint(blocks[0])
    irBuilder.CreateOverflowOrArithmeticException("Divided by zero!", isOverflow: false)
    irBuilder.SetInsertPoint(blocks[1])
    return irBuilder.CreateBinaryTyped(kind, lhsValue, rhsValue, lhs.GetType(), resultType,
        name: ExprKindNameForIR(kind))
}

private func EmitCheckedDivOrMod(ir: IRBuilder2, kind: ExprKind, lhs: ArenaVal, rhs: ArenaVal, left: LLVMValueRef,
    right: LLVMValueRef, resultType: Option<ArenaTypeRef>, overflow: LLVMValueRef): LLVMValueRef {
    // Avoid LLVM sdiv/srem on MIN and -1, but let zero reach the throwing path.
    let safeRight = if (let Some(constRhs) <- TryResolveConstantInt(ir, Some(rhs), right) &&
        unsafe { LLVMSelfhostIsNullConstant(constRhs) } == 0) {
        let minusOne = unsafe { LLVMConstInt(LLVMTypeOf(right), UInt64.Max, 1) }
        if (!IsSignedOverflowType(lhs.GetType()) || constRhs.toUIntNative() != minusOne.toUIntNative()) {
            Some(constRhs)
        } else {
            Some(unsafe { LLVMConstInt(LLVMTypeOf(right), 1u64, 0) })
        }
    } else {
        None<LLVMValueRef>
    }
    let divisor = ir.CreateSelect(overflow, unsafe { LLVMConstInt(LLVMTypeOf(right), 1u64, 0) }, right)
    let value = if (safeRight.isSome()) {
        ir.CreateBinaryTyped(kind, left, divisor, lhs.GetType(), lhs.GetType(), name: ExprKindNameForIR(kind))
    } else {
        GenerateDivOrModThrowingOnZero(ir, kind, lhs, None, left, divisor, lhs.GetType())
    }
    let option = ir.GetCGModule().GetArenaCGType(resultType.getOrThrow())
    return EmitIntegerOption(ir, option, overflow, value)
}

private func GenerateCheckedShift(irBuilder: IRBuilder2, kind: ExprKind, lhs: ArenaVal, rhs: ArenaVal,
    lhsValue: LLVMValueRef, rhsValue: LLVMValueRef, resultType: Option<ArenaTypeRef>): LLVMValueRef {
    let bitWidth = UInt64(unsafe { LLVMGetIntTypeWidth(LLVMTypeOf(lhsValue)) })
    if (IsProvenInBoundsShiftCount(irBuilder, rhs, rhsValue, bitWidth)) {
        let castedRhs = MaybeCastShiftRHS(irBuilder, kind, lhs, rhs, rhsValue)
        return irBuilder.CreateBinaryTyped(kind, lhsValue, castedRhs, lhs.GetType(), resultType,
            name: ExprKindNameForIR(kind))
    }
    let currentBlock = irBuilder.GetInsertBlock()
    if (currentBlock.isNull()) {
        let castedRhs = MaybeCastShiftRHS(irBuilder, kind, lhs, rhs, rhsValue)
        return irBuilder.CreateBinaryTyped(kind, lhsValue, castedRhs, lhs.GetType(), resultType,
            name: ExprKindNameForIR(kind))
    }
    EmitShiftCountGuard(irBuilder, unsafe { LLVMTypeOf(lhsValue) }, rhsValue, rhs.GetType().getOrThrow().IsSigned())
    let castedRhs = MaybeCastShiftRHS(irBuilder, kind, lhs, rhs, rhsValue)
    return irBuilder.CreateBinaryTyped(kind, lhsValue, castedRhs, lhs.GetType(), resultType,
        name: ExprKindNameForIR(kind))
}

private func GenerateOverflowDivOrMod(irBuilder: IRBuilder2, strategy: OverflowStrategy, kind: ExprKind,
    lhs: ArenaVal, rhs: ArenaVal, lhsValue: LLVMValueRef, rhsValue: LLVMValueRef,
    resultType: Option<ArenaTypeRef>): LLVMValueRef {
    // Only zero and signed -1 require a guard. Compare uniqued LLVM constants
    // in the operand's own width so narrow signed integers keep their edge case.
    if (strategy != OverflowStrategy.CHECKED) {
        if (let Some(constRhs) <- TryResolveConstantInt(irBuilder, Some(rhs), rhsValue) &&
            unsafe { LLVMSelfhostIsNullConstant(constRhs) } == 0) {
            let minusOne = unsafe { LLVMConstInt(LLVMTypeOf(rhsValue), UInt64.Max, 1) }
            if (!IsSignedOverflowType(lhs.GetType()) || constRhs.toUIntNative() != minusOne.toUIntNative()) {
                return irBuilder.CreateBinaryTyped(kind, lhsValue, rhsValue, lhs.GetType(), resultType,
                    name: ExprKindNameForIR(kind))
            }
        }
    }
    if (!IsSignedOverflowType(lhs.GetType())) {
        if (strategy == OverflowStrategy.CHECKED) {
            return EmitCheckedDivOrMod(irBuilder, kind, lhs, rhs, lhsValue, rhsValue, resultType, irBuilder.GetFalse())
        }
        return GenerateDivOrModThrowingOnZero(irBuilder, kind, lhs, Some(rhs), lhsValue, rhsValue, resultType)
    }
    let elemLLVMType = unsafe { LLVMTypeOf(lhsValue) }
    let bitWidth = unsafe { LLVMGetIntTypeWidth(elemLLVMType) }
    let minBits = if (bitWidth >= 64u32) { 0x8000000000000000u64 } else { 1u64 << UInt64(bitWidth - 1u32) }
    let maxBits = if (bitWidth >= 64u32) { 0x7fffffffffffffffu64 } else {
        (1u64 << UInt64(bitWidth - 1u32)) - 1u64
    }
    let allBits = if (bitWidth >= 64u32) { UInt64.Max } else { (1u64 << UInt64(bitWidth)) - 1u64 }
    let minValue = unsafe { LLVMConstInt(elemLLVMType, minBits, 1) }
    let negativeOne = unsafe { LLVMConstInt(elemLLVMType, allBits, 1) }
    let overflowFlag = irBuilder.CreateAnd(
        irBuilder.CreateICmp(LLVMIntPredicate.EQ, lhsValue, minValue, name: "div.min"),
        irBuilder.CreateICmp(LLVMIntPredicate.EQ, rhsValue, negativeOne, name: "div.neg.one"))
    if (strategy == OverflowStrategy.CHECKED) {
        return EmitCheckedDivOrMod(irBuilder, kind, lhs, rhs, lhsValue, rhsValue, resultType, overflowFlag)
    }
    let expectedFlag = irBuilder.GenerateCallExpectFunction(overflowFlag, irBuilder.GetFalse())
    let blocks = irBuilder.CreateAndInsertBasicBlocks(MakeBlockNameList("normal", "overflow", "end"))
    CJC_ASSERT(blocks.size == 3)
    let divOverflowBr = irBuilder.CreateCondBr(expectedFlag, blocks[1], blocks[0])
    if (strategy == OverflowStrategy.THROWING) {
        irBuilder.AttachColdBranchWeights(divOverflowBr, true)
    }
    let resultSlot = irBuilder.CreateEntryAlloca(elemLLVMType)

    irBuilder.SetInsertPoint(blocks[0])
    if (kind == ExprKind.MOD && bitWidth == 64u32) {
        TryBypassSignedRemainder(irBuilder, lhsValue, rhsValue, resultSlot, blocks[2])
    }
    let normalValue = GenerateDivOrModThrowingOnZero(irBuilder, kind, lhs, Some(rhs), lhsValue, rhsValue, resultType)
    irBuilder.CreateStore(normalValue, resultSlot)
    irBuilder.CreateBr(blocks[2])

    irBuilder.SetInsertPoint(blocks[1])
    if (strategy == OverflowStrategy.THROWING && kind == ExprKind.DIV) {
        irBuilder.CreateOverflowOrArithmeticException(ExprKindNameForIR(kind))
    } else {
        let overflowValue = if (kind == ExprKind.MOD) {
            unsafe { LLVMConstInt(elemLLVMType, 0u64, 0) }
        } else if (strategy == OverflowStrategy.SATURATING) {
            unsafe { LLVMConstInt(elemLLVMType, maxBits, 1) }
        } else {
            minValue
        }
        irBuilder.CreateStore(overflowValue, resultSlot)
        irBuilder.CreateBr(blocks[2])
    }

    irBuilder.SetInsertPoint(blocks[2])
    return irBuilder.CreateLoad(elemLLVMType, resultSlot)
}

// A loop index is often already in range. Skip the variable-latency divide
// for 0 <= lhs < rhs. This implies rhs > 0, so zero and negative divisors
// still take the normal checked path. Keep constants for LLVM strength reduction.
private func TryBypassSignedRemainder(irBuilder: IRBuilder2, lhs: LLVMValueRef, rhs: LLVMValueRef,
    resultSlot: LLVMValueRef, endBlock: LLVMBasicBlockRef): Unit {
    let options = irBuilder.GetCGContext().GetCompileOptions()
    if (options.target.arch != ArchType.X86_64 ||
        (options.optimizationLevel != OptimizationLevel.O2 && options.optimizationLevel != OptimizationLevel.O3) ||
        unsafe { LLVMSelfhostIsConstantInt(rhs) } != 0) { return }

    let nonnegative = irBuilder.CreateICmp(LLVMIntPredicate.SGE, lhs, irBuilder.GetInt64(0))
    let smaller = irBuilder.CreateICmp(LLVMIntPredicate.SLT, lhs, rhs)
    let inRange = irBuilder.CreateBinary(ExprKind.BITAND, nonnegative, smaller, name: "rem.in.range")
    let compute = irBuilder.CreateAndInsertBasicBlock("rem.compute")
    irBuilder.CreateStore(lhs, resultSlot)
    irBuilder.CreateCondBr(inRange, endBlock, compute)
    irBuilder.SetInsertPoint(compute)

    // A capacity passed by value is invariant within this function. Avoid
    // adding another test to the loop for potentially changing divisors.
    if (unsafe { LLVMIsAArgument(rhs) }.isNull()) { return }
    let mask = irBuilder.CreateBinary(ExprKind.SUB, rhs, irBuilder.GetInt64(1), name: "rem.mask")
    let positive = irBuilder.CreateICmp(LLVMIntPredicate.SGT, rhs, irBuilder.GetInt64(0))
    let singleBit = irBuilder.CreateICmp(LLVMIntPredicate.EQ, irBuilder.CreateAnd(rhs, mask), irBuilder.GetInt64(0))
    let useMask = irBuilder.CreateAnd(nonnegative, irBuilder.CreateAnd(positive, singleBit))
    let fallback = irBuilder.CreateAndInsertBasicBlock("rem.divide")
    irBuilder.CreateStore(irBuilder.CreateAnd(lhs, mask), resultSlot)
    irBuilder.CreateCondBr(useMask, endBlock, fallback)
    irBuilder.SetInsertPoint(fallback)
}

private func GenerateSaturatingBinaryIntOp(irBuilder: IRBuilder2, kind: ExprKind, lhs: ArenaVal,
    lhsValue: LLVMValueRef, rhsValue: LLVMValueRef): LLVMValueRef {
    if (kind != ExprKind.ADD && kind != ExprKind.SUB) {
        return LLVMNullValue()
    }
    let intrinsicName = SaturatingIntrinsicName(kind, lhs.GetType())
    if (intrinsicName.isEmpty()) {
        return LLVMNullValue()
    }
    let overloadedTypes = ArrayList<LLVMTypeRef>()
    overloadedTypes.add(unsafe { LLVMTypeOf(lhsValue) })
    let args = ArrayList<LLVMValueRef>()
    args.add(lhsValue)
    args.add(rhsValue)
    return irBuilder.CreateIntrinsicCall(intrinsicName, overloadedTypes, args, name: ExprKindNameForIR(kind) + ".sat")
}

private func SaturationLimit(ir: IRBuilder2, kind: ExprKind, lhs: ArenaVal,
    left: LLVMValueRef, right: LLVMValueRef): LLVMValueRef {
    let ty = unsafe { LLVMTypeOf(left) }
    if (!IsSignedOverflowType(lhs.GetType())) {
        let limit = if (kind == ExprKind.SUB) { 0u64 } else { UInt64.Max }
        return unsafe { LLVMConstInt(ty, limit, 0) }
    }
    let signBit = 1u64 << UInt64(unsafe { LLVMGetIntTypeWidth(ty) } - 1u32)
    let zero = unsafe { LLVMConstInt(ty, 0u64, 0) }
    let positive = match (kind) {
        case ExprKind.ADD => ir.CreateICmp(LLVMIntPredicate.SGT, left, zero)
        case ExprKind.SUB => ir.CreateICmp(LLVMIntPredicate.SGE, left, zero)
        case ExprKind.MUL =>
            let signs = ir.CreateBinary(ExprKind.BITXOR, left, right)
            ir.CreateICmp(LLVMIntPredicate.SGE, signs, zero)
        case _ =>
            CJC_ASSERT(kind == ExprKind.EXP)
            let expTy = unsafe { LLVMTypeOf(right) }
            let parity = ir.CreateAnd(right, unsafe { LLVMConstInt(expTy, 1u64, 0) })
            ir.CreateOr(ir.CreateICmp(LLVMIntPredicate.SGT, left, zero),
                ir.CreateICmp(LLVMIntPredicate.EQ, parity, unsafe { LLVMConstInt(expTy, 0u64, 0) }))
    }
    return ir.CreateSelect(positive, unsafe { LLVMConstInt(ty, signBit - 1u64, 0) },
        unsafe { LLVMConstInt(ty, signBit, 0) })
}

private func GenerateSaturatingUnaryIntOp(irBuilder: IRBuilder2, kind: ExprKind, operand: ArenaVal,
    operandValue: LLVMValueRef): LLVMValueRef {
    let _ = irBuilder
    if (kind == ExprKind.NEG) {
        if (let Some(operandTy) <- operand.GetType()) {
            if (operandTy.IsUnsignedInteger()) {
                return unsafe { LLVMConstInt(LLVMTypeOf(operandValue), 0u64, 0) }
            }
        }
    }
    return LLVMNullValue()
}

// Option consumers address both fields through a pointer. Keep just the
// destination slot and initialize the inactive payload like the None ctor.
func EmitIntegerOption(ir: IRBuilder2, option: ArenaCGType, none: LLVMValueRef, value: LLVMValueRef): LLVMValueRef {
    let slot = ir.CreateEntryAlloca(option)
    let zero = unsafe { LLVMConstInt(LLVMTypeOf(value), 0u64, 0) }
    ir.CreateStore(none, ir.CreateStructGEP(option.GetLLVMType(), slot, 0u32))
    ir.CreateStore(ir.CreateSelect(none, zero, value), ir.CreateStructGEP(option.GetLLVMType(), slot, 1u32))
    return slot
}

private func EmitOverflowCheck(irBuilder: IRBuilder2, overflowFlag: LLVMValueRef, loadValue: () -> LLVMValueRef,
    strategy: OverflowStrategy, kind: ExprKind, lhs: ArenaVal, lhsValue: LLVMValueRef, rhsValue: LLVMValueRef,
    returnType: Option<ArenaTypeRef>): LLVMValueRef {
    if (strategy == OverflowStrategy.CHECKED) {
        let option = irBuilder.GetCGModule().GetArenaCGType(returnType.getOrThrow())
        return EmitIntegerOption(irBuilder, option, overflowFlag, loadValue())
    }
    if (strategy == OverflowStrategy.SATURATING) {
        let limit = SaturationLimit(irBuilder, kind, lhs, lhsValue, rhsValue)
        return irBuilder.CreateSelect(overflowFlag, limit, loadValue())
    }
    if (irBuilder.GetInsertBlock().isNull()) { return loadValue() }
    let expectedFlag = irBuilder.GenerateCallExpectFunction(overflowFlag, irBuilder.GetFalse())
    let (normalBB, overflowBB) = irBuilder.CreateAndInsertBasicBlockPair("normal", "overflow")
    let overflowBr = irBuilder.CreateCondBr(expectedFlag, overflowBB, normalBB)
    irBuilder.SetInsertPoint(overflowBB)
    irBuilder.AttachColdBranchWeights(overflowBr, true)
    irBuilder.CreateOverflowOrArithmeticException(ExprKindNameForIR(kind))
    irBuilder.SetInsertPoint(normalBB)
    // Extract or load the non-overflowing result inside `normal` so LLVM sees
    // the value dominated by the guard and eliminates redundant IV overflow checks.
    return loadValue()
}

private func MaybeCastShiftRHS(irBuilder: IRBuilder2, kind: ExprKind, lhs: ArenaVal, rhs: ArenaVal,
    rhsValue: LLVMValueRef): LLVMValueRef {
    if (kind != ExprKind.LSHIFT && kind != ExprKind.RSHIFT) {
        return rhsValue
    }
    if (let Some(lhsTy) <- lhs.GetType()) {
        if (let Some(rhsTy) <- rhs.GetType()) {
            if (!lhsTy.IsEqual(rhsTy)) {
                let targetType = irBuilder.GetCGModule().GetArenaCGType(lhsTy).GetLLVMType()
                return CastValueToType(irBuilder, rhsValue, rhsTy, lhsTy, targetType)
            }
        }
    }
    return rhsValue
}

private func OverflowIntrinsicName(kind: ExprKind, ty: Option<ArenaTypeRef>): String {
    let prefix = if (IsSignedOverflowType(ty)) { "llvm.s" } else { "llvm.u" }
    if (kind == ExprKind.ADD) {
        return prefix + "add.with.overflow"
    }
    if (kind == ExprKind.SUB) {
        return prefix + "sub.with.overflow"
    }
    if (kind == ExprKind.MUL) {
        return prefix + "mul.with.overflow"
    }
    return ""
}

private func SaturatingIntrinsicName(kind: ExprKind, ty: Option<ArenaTypeRef>): String {
    let prefix = if (IsSignedOverflowType(ty)) { "llvm.s" } else { "llvm.u" }
    if (kind == ExprKind.ADD) {
        return prefix + "add.sat"
    }
    if (kind == ExprKind.SUB) {
        return prefix + "sub.sat"
    }
    return ""
}

private func IsSignedOverflowType(ty: Option<ArenaTypeRef>): Bool {
    if (let Some(valueTy) <- ty) {
        return valueTy.IsSignedInteger()
    }
    return false
}

private func GetOverflowIntrinsicInfo(kind: IntrinsicKind): Option<OverflowIntrinsicInfo> {
    if (kind == IntrinsicKind.OVERFLOW_THROWING_ADD) { return Some(OverflowIntrinsicInfo(ExprKind.ADD, OverflowStrategy.THROWING)) }
    if (kind == IntrinsicKind.OVERFLOW_SATURATING_ADD) { return Some(OverflowIntrinsicInfo(ExprKind.ADD, OverflowStrategy.SATURATING)) }
    if (kind == IntrinsicKind.OVERFLOW_WRAPPING_ADD) { return Some(OverflowIntrinsicInfo(ExprKind.ADD, OverflowStrategy.WRAPPING)) }
    if (kind == IntrinsicKind.OVERFLOW_CHECKED_ADD) { return Some(OverflowIntrinsicInfo(ExprKind.ADD, OverflowStrategy.CHECKED)) }
    if (kind == IntrinsicKind.OVERFLOW_THROWING_SUB) { return Some(OverflowIntrinsicInfo(ExprKind.SUB, OverflowStrategy.THROWING)) }
    if (kind == IntrinsicKind.OVERFLOW_SATURATING_SUB) { return Some(OverflowIntrinsicInfo(ExprKind.SUB, OverflowStrategy.SATURATING)) }
    if (kind == IntrinsicKind.OVERFLOW_WRAPPING_SUB) { return Some(OverflowIntrinsicInfo(ExprKind.SUB, OverflowStrategy.WRAPPING)) }
    if (kind == IntrinsicKind.OVERFLOW_CHECKED_SUB) { return Some(OverflowIntrinsicInfo(ExprKind.SUB, OverflowStrategy.CHECKED)) }
    if (kind == IntrinsicKind.OVERFLOW_THROWING_MUL) { return Some(OverflowIntrinsicInfo(ExprKind.MUL, OverflowStrategy.THROWING)) }
    if (kind == IntrinsicKind.OVERFLOW_SATURATING_MUL) { return Some(OverflowIntrinsicInfo(ExprKind.MUL, OverflowStrategy.SATURATING)) }
    if (kind == IntrinsicKind.OVERFLOW_WRAPPING_MUL) { return Some(OverflowIntrinsicInfo(ExprKind.MUL, OverflowStrategy.WRAPPING)) }
    if (kind == IntrinsicKind.OVERFLOW_CHECKED_MUL) { return Some(OverflowIntrinsicInfo(ExprKind.MUL, OverflowStrategy.CHECKED)) }
    if (kind == IntrinsicKind.OVERFLOW_THROWING_DIV) { return Some(OverflowIntrinsicInfo(ExprKind.DIV, OverflowStrategy.THROWING)) }
    if (kind == IntrinsicKind.OVERFLOW_SATURATING_DIV) { return Some(OverflowIntrinsicInfo(ExprKind.DIV, OverflowStrategy.SATURATING)) }
    if (kind == IntrinsicKind.OVERFLOW_WRAPPING_DIV) { return Some(OverflowIntrinsicInfo(ExprKind.DIV, OverflowStrategy.WRAPPING)) }
    if (kind == IntrinsicKind.OVERFLOW_CHECKED_DIV) { return Some(OverflowIntrinsicInfo(ExprKind.DIV, OverflowStrategy.CHECKED)) }
    if (kind == IntrinsicKind.OVERFLOW_THROWING_MOD) { return Some(OverflowIntrinsicInfo(ExprKind.MOD, OverflowStrategy.THROWING)) }
    if (kind == IntrinsicKind.OVERFLOW_SATURATING_MOD) { return Some(OverflowIntrinsicInfo(ExprKind.MOD, OverflowStrategy.SATURATING)) }
    if (kind == IntrinsicKind.OVERFLOW_WRAPPING_MOD) { return Some(OverflowIntrinsicInfo(ExprKind.MOD, OverflowStrategy.WRAPPING)) }
    if (kind == IntrinsicKind.OVERFLOW_CHECKED_MOD) { return Some(OverflowIntrinsicInfo(ExprKind.MOD, OverflowStrategy.CHECKED)) }
    if (kind == IntrinsicKind.OVERFLOW_THROWING_POW) { return Some(OverflowIntrinsicInfo(ExprKind.EXP, OverflowStrategy.THROWING)) }
    if (kind == IntrinsicKind.OVERFLOW_SATURATING_POW) { return Some(OverflowIntrinsicInfo(ExprKind.EXP, OverflowStrategy.SATURATING)) }
    if (kind == IntrinsicKind.OVERFLOW_WRAPPING_POW) { return Some(OverflowIntrinsicInfo(ExprKind.EXP, OverflowStrategy.WRAPPING)) }
    if (kind == IntrinsicKind.OVERFLOW_CHECKED_POW) { return Some(OverflowIntrinsicInfo(ExprKind.EXP, OverflowStrategy.CHECKED)) }
    if (kind == IntrinsicKind.OVERFLOW_THROWING_NEG) { return Some(OverflowIntrinsicInfo(ExprKind.NEG, OverflowStrategy.THROWING)) }
    if (kind == IntrinsicKind.OVERFLOW_SATURATING_NEG) { return Some(OverflowIntrinsicInfo(ExprKind.NEG, OverflowStrategy.SATURATING)) }
    if (kind == IntrinsicKind.OVERFLOW_WRAPPING_NEG) { return Some(OverflowIntrinsicInfo(ExprKind.NEG, OverflowStrategy.WRAPPING)) }
    if (kind == IntrinsicKind.OVERFLOW_CHECKED_NEG) { return Some(OverflowIntrinsicInfo(ExprKind.NEG, OverflowStrategy.CHECKED)) }
    if (kind == IntrinsicKind.OVERFLOW_THROWING_INC) { return Some(OverflowIntrinsicInfo(ExprKind.ADD, OverflowStrategy.THROWING)) }
    if (kind == IntrinsicKind.OVERFLOW_SATURATING_INC) { return Some(OverflowIntrinsicInfo(ExprKind.ADD, OverflowStrategy.SATURATING)) }
    if (kind == IntrinsicKind.OVERFLOW_WRAPPING_INC) { return Some(OverflowIntrinsicInfo(ExprKind.ADD, OverflowStrategy.WRAPPING)) }
    if (kind == IntrinsicKind.OVERFLOW_CHECKED_INC) { return Some(OverflowIntrinsicInfo(ExprKind.ADD, OverflowStrategy.CHECKED)) }
    if (kind == IntrinsicKind.OVERFLOW_THROWING_DEC) { return Some(OverflowIntrinsicInfo(ExprKind.SUB, OverflowStrategy.THROWING)) }
    if (kind == IntrinsicKind.OVERFLOW_SATURATING_DEC) { return Some(OverflowIntrinsicInfo(ExprKind.SUB, OverflowStrategy.SATURATING)) }
    if (kind == IntrinsicKind.OVERFLOW_WRAPPING_DEC) { return Some(OverflowIntrinsicInfo(ExprKind.SUB, OverflowStrategy.WRAPPING)) }
    if (kind == IntrinsicKind.OVERFLOW_CHECKED_DEC) { return Some(OverflowIntrinsicInfo(ExprKind.SUB, OverflowStrategy.CHECKED)) }
    return None
}

private func IsOverflowIncOrDec(kind: IntrinsicKind): Bool {
    return kind == IntrinsicKind.OVERFLOW_THROWING_INC || kind == IntrinsicKind.OVERFLOW_SATURATING_INC ||
        kind == IntrinsicKind.OVERFLOW_WRAPPING_INC || kind == IntrinsicKind.OVERFLOW_CHECKED_INC ||
        kind == IntrinsicKind.OVERFLOW_THROWING_DEC || kind == IntrinsicKind.OVERFLOW_SATURATING_DEC ||
        kind == IntrinsicKind.OVERFLOW_WRAPPING_DEC || kind == IntrinsicKind.OVERFLOW_CHECKED_DEC
}

private func MakeBlockNameList(first: String, second: String): ArrayList<String> {
    let out = ArrayList<String>()
    out.add(first)
    out.add(second)
    return out
}

private func MakeBlockNameList(first: String, second: String, third: String): ArrayList<String> {
    let out = ArrayList<String>()
    out.add(first)
    out.add(second)
    out.add(third)
    return out
}

private func ExprKindNameForIR(kind: ExprKind): String {
    return match (kind) {
        case ExprKind.ADD => "add"
        case ExprKind.SUB => "sub"
        case ExprKind.MUL => "mul"
        case ExprKind.DIV => "div"
        case ExprKind.MOD => "mod"
        case ExprKind.EXP => "pow"
        case ExprKind.NEG => "neg"
        case ExprKind.LSHIFT => "shl"
        case ExprKind.RSHIFT => "shr"
        case _ => "op"
    }
}
