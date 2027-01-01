package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::utils.{CJC_ABORT, CJC_ASSERT, CJC_ASSERT_WITH_MSG}

internal func IntegerTypeName(bitWidth: UInt32): String {
    return match (bitWidth) {
        case 1u32 => "i1"
        case 8u32 => "i8"
        case 16u32 => "i16"
        case 32u32 => "i32"
        case 64u32 => "i64"
        case _ => "i" + bitWidth.toString()
    }
}

private func GetCodeGenTypeName(llvmType: LLVMTypeRef): String {
    if (unsafe { LLVMGetTypeKind(llvmType) } == 10) {
        if (unsafe { LLVMIsLiteralStruct(llvmType) } != 0) {
            return ""
        }
        return LLVMCStringToString(unsafe { LLVMGetStructName(llvmType) }) ?? ""
    }
    return ""
}

internal func GetTypeName(cgType: ArenaCGType): String {
    let llvmType = cgType.GetLLVMType()
    let llvmKind = if (llvmType.isNull()) { -1i32 } else { unsafe { LLVMGetTypeKind(llvmType) } }
    let name = match (llvmKind) {
        case 8 => IntegerTypeName(unsafe { LLVMGetIntTypeWidth(llvmType) })
        case 1 => "half"
        case 2 => "float"
        case 3 => "double"
        case 18 => "bfloat"
        case 10 => GetCodeGenTypeName(llvmType)
        case 12 =>
            if (cgType.kind != TypeKind.TYPE_FUNC) {
                let baseType = cgType.GetPointeeCGType().getOrThrow().GetLLVMType()
                if (unsafe { LLVMGetTypeKind(baseType) } == 10) {
                    GetCodeGenTypeName(baseType)
                } else {
                    LLVMConsumeMessage(unsafe { LLVMPrintTypeToString(llvmType) })
                }
            } else {
                LLVMConsumeMessage(unsafe { LLVMPrintTypeToString(llvmType) })
            }
        case _ => LLVMConsumeMessage(unsafe { LLVMPrintTypeToString(llvmType) })
    }
    CJC_ASSERT(!name.isEmpty())
    if (name == "Unit.Type") {
        return "Unit"
    }
    return name
}

private func NameFunctionParam(function: LLVMValueRef, paramName: ArrayList<String>): Unit {
    var idx: Int64 = 0
    while (idx < paramName.size) {
        let value = unsafe { LLVMGetParam(function, UInt32(idx)) }
        let currentName = paramName[idx]
        try (nameCString = unsafe { LibC.mallocCString(currentName) }.asResource()) {
            unsafe { LLVMSetValueName2(value, nameCString.value, UIntNative(currentName.size)) }
        }
        idx++
    }
}

private func CreateMul(irBuilder: IRBuilder2, left: LLVMValueRef, right: LLVMValueRef): LLVMValueRef {
    return irBuilder.CreateBinary(ExprKind.MUL, left, right)
}

private func CreateAnd(irBuilder: IRBuilder2, left: LLVMValueRef, right: LLVMValueRef): LLVMValueRef {
    return irBuilder.CreateBinary(ExprKind.BITAND, left, right)
}

private func CreateLShr(irBuilder: IRBuilder2, left: LLVMValueRef, right: LLVMValueRef): LLVMValueRef {
    var result = LLVMNullValue()
    try (nameCString = unsafe { LibC.mallocCString("") }.asResource()) {
        result = unsafe { LLVMBuildLShr(irBuilder.GetBuilder().raw, left, right, nameCString.value) }
    }
    return result
}

private func HandleBaseIsOne(irBuilder: IRBuilder2, base: LLVMValueRef): Unit {
    let codeGenOne = unsafe { LLVMConstInt(LLVMTypeOf(base), 1u64, 0) }
    let baseEqOne = irBuilder.CreateICmp(LLVMIntPredicate.EQ, base, codeGenOne)
    let blocks = ArrayList<String>()
    blocks.add("base.eq.one")
    blocks.add("base.neq.one")
    let created = irBuilder.CreateAndInsertBasicBlocks(blocks)
    CJC_ASSERT(created.size == 2)
    irBuilder.CreateCondBr(baseEqOne, created[0], created[1])
    irBuilder.SetInsertPoint(created[0])
    irBuilder.CreateRet(codeGenOne)
    irBuilder.SetInsertPoint(created[1])
}

private func HandleExponentIsZero(irBuilder: IRBuilder2, base: LLVMValueRef, exponent: LLVMValueRef): Unit {
    let expEqZero = irBuilder.CreateICmp(LLVMIntPredicate.EQ, exponent,
        unsafe { LLVMConstInt(LLVMTypeOf(exponent), 0u64, 0) })
    let blocks = ArrayList<String>()
    blocks.add("exp.eq.zero")
    blocks.add("exp.neq.zero")
    let created = irBuilder.CreateAndInsertBasicBlocks(blocks)
    CJC_ASSERT(created.size == 2)
    irBuilder.CreateCondBr(expEqZero, created[0], created[1])
    irBuilder.SetInsertPoint(created[0])
    irBuilder.CreateRet(unsafe { LLVMConstInt(LLVMTypeOf(base), 1u64, 0) })
    irBuilder.SetInsertPoint(created[1])
}

private func HandleExponentIsPositive(irBuilder: IRBuilder2, base: LLVMValueRef, exponent: LLVMValueRef,
    fastPowerFunc: LLVMValueRef, fastPowerFuncType: LLVMTypeRef): Unit {
    let codeGenOne = unsafe { LLVMConstInt(LLVMTypeOf(exponent), 1u64, 0) }
    let newExp = CreateLShr(irBuilder, exponent, codeGenOne)
    let callArgs = ArrayList<LLVMValueRef>()
    callArgs.add(base)
    callArgs.add(newExp)
    var tmp = irBuilder.CreateCall(fastPowerFunc, fastPowerFuncType, callArgs)
    tmp = CreateMul(irBuilder, tmp, tmp)
    let expIsOdd = irBuilder.CreateICmp(LLVMIntPredicate.EQ, CreateAnd(irBuilder, exponent, codeGenOne), codeGenOne)
    let blocks = ArrayList<String>()
    blocks.add("exp.is.odd")
    blocks.add("exp.is.even")
    let created = irBuilder.CreateAndInsertBasicBlocks(blocks)
    CJC_ASSERT(created.size == 2)
    irBuilder.CreateCondBr(expIsOdd, created[0], created[1])
    irBuilder.SetInsertPoint(created[0])
    irBuilder.CreateRet(CreateMul(irBuilder, base, tmp))
    irBuilder.SetInsertPoint(created[1])
    irBuilder.CreateRet(tmp)
}

private func CreateFastPowerCallForFloat64PowerFloat64(irBuilder: IRBuilder2, leftVal: CGValue,
    rightVal: CGValue): LLVMValueRef {
    let float64Type = leftVal.GetLLVMType()
    let paramTypes = ArrayList<LLVMTypeRef>()
    paramTypes.add(float64Type)
    paramTypes.add(float64Type)
    let functionType = ArenaCGType.GetCodeGenFunctionType(irBuilder.GetLLVMContext(), float64Type, paramTypes)
    let function = irBuilder.GetCGModule().GetOrInsertFunction("CJ_CORE_CPow", functionType)
    let args = ArrayList<LLVMValueRef>()
    args.add(leftVal.GetRawValue())
    args.add(rightVal.GetRawValue())
    return irBuilder.CreateCallOrInvoke(function, args)
}

private func CreateFastPowerCallForFloat64PowerInt64(irBuilder: IRBuilder2, leftVal: CGValue,
    rightVal: CGValue): LLVMValueRef {
    let leftLLVMType = leftVal.GetLLVMType()
    let paramTypes = ArrayList<LLVMTypeRef>()
    paramTypes.add(leftLLVMType)
    paramTypes.add(rightVal.GetLLVMType())
    let functionType = ArenaCGType.GetCodeGenFunctionType(irBuilder.GetLLVMContext(), leftLLVMType, paramTypes)
    let function = irBuilder.GetCGModule().GetOrInsertFunction("CJ_CORE_FastPowerDoubleInt64", functionType)
    let args = ArrayList<LLVMValueRef>()
    args.add(leftVal.GetRawValue())
    args.add(rightVal.GetRawValue())
    return irBuilder.CreateCallOrInvoke(function, args)
}

// Exponents through eight need at most four multiplies. Only expand actual
// LLVM integer constants, so dynamic powers and floating-point calls stay intact.
func SmallPowerExponent(value: LLVMValueRef): Option<UInt64> {
    if (!IsConstantNonNegativeBelow(value, 9u64)) { return None }
    return Some(unsafe { LLVMConstIntGetZExtValue(value) })
}

private func CreateFastPowerCallForInt64PowerUInt64(irBuilder: IRBuilder2, leftVal: CGValue,
    rightVal: CGValue): LLVMValueRef {
    if (let Some(exponent) <- SmallPowerExponent(rightVal.GetRawValue())) {
        let (value, _) = EmitSmallIntegerPower(irBuilder, leftVal.GetRawValue(), exponent, None)
        return value
    }
    let lType = unsafe { LLVMTypeOf(leftVal.GetRawValue()) }
    let rType = unsafe { LLVMTypeOf(rightVal.GetRawValue()) }
    CJC_ASSERT(!lType.isNull() && unsafe { LLVMGetTypeKind(lType) } == 8)
    CJC_ASSERT(!rType.isNull() && unsafe { LLVMGetTypeKind(rType) } == 8)
    let leftCGType = leftVal.GetCGType().getOrThrow()
    let rightCGType = rightVal.GetCGType().getOrThrow()
    let funcMangledName = "fastPower_" + GetTypeName(leftCGType) + GetTypeName(rightCGType)
    let params = ArrayList<LLVMTypeRef>()
    params.add(lType)
    params.add(rType)
    let functionType = ArenaCGType.GetCodeGenFunctionType(irBuilder.GetLLVMContext(), lType, params)
    let cgMod = irBuilder.GetCGModule()
    let moduleHandle = cgMod.GetLLVMModule().getOrThrow()
    var function = LLVMNullValue()
    var created = false
    try (nameCString = unsafe { LibC.mallocCString(funcMangledName) }.asResource()) {
        function = unsafe { LLVMGetNamedFunction(moduleHandle.raw, nameCString.value) }
        if (function.isNull()) {
            function = unsafe { LLVMAddFunction(moduleHandle.raw, nameCString.value, functionType) }
            created = true
        }
    }
    if (created) {
        cgMod.SetExceptionIntrinsicPersonality(function)
        SetCangjieGC(function)
        AddLinkageTypeMetadata(function, LLVMLinkage.Internal, false)
        let names = ArrayList<String>()
        names.add("base")
        names.add("exponent")
        NameFunctionParam(function, names)
        let _ = irBuilder.CreateEntryBasicBlock(function, "entry")
        try (funcScope = CodeGenFunctionScope(irBuilder, function)) {
            let base = unsafe { LLVMGetParam(function, 0u32) }
            let exponent = unsafe { LLVMGetParam(function, 1u32) }
            HandleBaseIsOne(irBuilder, base)
            HandleExponentIsZero(irBuilder, base, exponent)
            HandleExponentIsPositive(irBuilder, base, exponent, function, functionType)
        }
    }
    let args = ArrayList<LLVMValueRef>()
    args.add(leftVal.GetRawValue())
    args.add(rightVal.GetRawValue())
    return irBuilder.CreateCallOrInvoke(function, args)
}

private func GenerateIntegerConvExpr(irBuilder: IRBuilder2, binOp: ArenaExpr,
    srcValue: LLVMValueRef): LLVMValueRef {
    let leftArg = binOp.Operand(0)
    let rightArg = binOp.Operand(1)

    let targetTy = leftArg.GetType().getOrThrow()
    let srcTy = rightArg.GetType().getOrThrow()
    let targetTyKind = irBuilder.GetTypeKindFromType(targetTy)
    let srcTyKind = irBuilder.GetTypeKindFromType(srcTy)
    // convert signed integer to signed integer.
    if (targetTy.IsInteger() && targetTy.IsSigned() &&
        srcTy.IsInteger() && srcTy.IsSigned()) {
        // target type is bigger than source type.
        if (TypeKindIndex(targetTyKind) > TypeKindIndex(srcTyKind)) {
            return irBuilder.CreateSExt(srcValue,
                irBuilder.GetCGModule().GetArenaCGType(targetTy).GetLLVMType())
        }
        // target type is smaller than source type.
        return irBuilder.CreateTrunc(srcValue,
            irBuilder.GetCGModule().GetArenaCGType(targetTy).GetLLVMType())
    }

    // convert unsigned integer to signed integer.
    if (targetTy.IsInteger() && targetTy.IsSigned()) {
        if (TypeKindIndex(targetTyKind) == TypeKindIndex(INTEGER_CONVERT_MAP.get(srcTyKind).getOrThrow())) {
            return srcValue
        }
        // Target type is bigger than source type.
        if (TypeKindIndex(targetTyKind) > TypeKindIndex(INTEGER_CONVERT_MAP.get(srcTyKind).getOrThrow())) {
            return irBuilder.CreateZExt(srcValue,
                irBuilder.GetCGModule().GetArenaCGType(targetTy).GetLLVMType())
        }
        // target type is smaller than source type.
        return irBuilder.CreateTrunc(srcValue,
            irBuilder.GetCGModule().GetArenaCGType(targetTy).GetLLVMType())
    }

    // convert signed integer to unsigned integer.
    if (srcTy.IsInteger() && srcTy.IsSigned()) {
        if (TypeKindIndex(INTEGER_CONVERT_MAP.get(targetTyKind).getOrThrow()) == TypeKindIndex(srcTyKind)) {
            return srcValue
        }
        // target type is bigger than source type.
        if (TypeKindIndex(INTEGER_CONVERT_MAP.get(targetTyKind).getOrThrow()) > TypeKindIndex(srcTyKind)) {
            return irBuilder.CreateZExt(srcValue,
                irBuilder.GetCGModule().GetArenaCGType(targetTy).GetLLVMType())
        }
        // target type is smaller than source type.
        return irBuilder.CreateTrunc(srcValue,
            irBuilder.GetCGModule().GetArenaCGType(targetTy).GetLLVMType())
    }

    // convert unsigned integer to unsigned integer.
    // target type is bigger than source type.
    if (TypeKindIndex(targetTyKind) > TypeKindIndex(srcTyKind)) {
        return irBuilder.CreateZExt(srcValue,
            irBuilder.GetCGModule().GetArenaCGType(targetTy).GetLLVMType())
    }
    // target type is smaller than source type.
    return irBuilder.CreateTrunc(srcValue,
        irBuilder.GetCGModule().GetArenaCGType(targetTy).GetLLVMType())
}

// Throws ArithmeticException unless 0 <= count < width of shiftedType, and leaves
// the builder in the block of the valid count. A negative count is an unsigned
// value above every width, so one comparison guards the shift. The sign, which
// only selects the message, is tested after that comparison failed.
func EmitShiftCountGuard(irBuilder: IRBuilder2, shiftedType: LLVMTypeRef, count: LLVMValueRef,
    signedCount: Bool): Unit {
    let bitWidth = UInt64(unsafe { LLVMGetIntTypeWidth(shiftedType) })
    // A literal in range needs no guard, nor the exception helpers and their messages.
    // Zero extension keeps a negative literal of any count type above the width.
    if (unsafe { LLVMSelfhostIsConstantInt(count) } != 0 && unsafe { LLVMConstIntGetZExtValue(count) } < bitWidth) {
        return
    }
    let countType = unsafe { LLVMTypeOf(count) }
    // The width is at most 64, so it is representable in every count type.
    let width = unsafe { LLVMConstInt(countType, bitWidth, 0) }
    let names = ArrayList<String>()
    if (signedCount) {
        names.add(GenNameForBB("shift.overshift"))
        names.add(GenNameForBB("shift.negative"))
    }
    names.add(GenNameForBB("shift.too.large"))
    names.add(GenNameForBB("shift.ok"))
    let blocks = irBuilder.CreateAndInsertBasicBlocks(names)
    let tooLarge = blocks[blocks.size - 2]
    let ok = blocks[blocks.size - 1]
    let outOfRange = irBuilder.CreateICmp(LLVMIntPredicate.UGE, count, width, name: "shift.range.check")
    let rangeBr = irBuilder.CreateCondBr(outOfRange, blocks[0], ok)
    irBuilder.AttachColdBranchWeights(rangeBr, true)

    if (signedCount) {
        irBuilder.SetInsertPoint(blocks[0])
        let zero = unsafe { LLVMConstInt(countType, 0u64, 0) }
        let isNegative = irBuilder.CreateICmp(LLVMIntPredicate.SLT, count, zero, name: "shift.negative.check")
        irBuilder.CreateCondBr(isNegative, blocks[1], tooLarge)

        irBuilder.SetInsertPoint(blocks[1])
        irBuilder.CreateOverflowOrArithmeticException("Overshift: Negative shift count!", isOverflow: false)
    }

    irBuilder.SetInsertPoint(tooLarge)
    irBuilder.CreateOverflowOrArithmeticException(
        "Overshift: Value of right operand is greater than or equal to the width of left operand!", isOverflow: false)

    irBuilder.SetInsertPoint(ok)
}

private func EmitDirectBitShift(irBuilder: IRBuilder2, binOp: ArenaExpr, lValue: CGValue,
    rValue: CGValue): LLVMValueRef {
    let rConvValue = GenerateIntegerConvExpr(irBuilder, binOp, rValue.GetRawValue())
    if (binOp.GetOpKind() == ExprKind.LSHIFT) {
        return irBuilder.CreateBinaryTyped(ExprKind.LSHIFT, lValue.GetRawValue(), rConvValue, None, None, name: "shl")
    }
    if (binOp.GetOpKind() == ExprKind.RSHIFT) {
        let opTy = binOp.Result().getOrThrow().GetType().getOrThrow()
        let shiftName = if (opTy.IsInteger() && opTy.IsSigned()) { "ashr" } else { "lshr" }
        return irBuilder.CreateBinaryTyped(ExprKind.RSHIFT, lValue.GetRawValue(), rConvValue, Some(opTy), Some(opTy),
            name: shiftName)
    }
    CJC_ABORT()
    return LLVMNullValue()
}

private func GenerateOverShiftCheck(irBuilder: IRBuilder2, binOp: ArenaExpr, lValue: CGValue,
    rValue: CGValue): LLVMValueRef {
    let leftTy = lValue.GetCGType().getOrThrow().GetLLVMType()
    let leftWidth = UInt64(unsafe { LLVMGetIntTypeWidth(leftTy) })
    if (!IsProvenInBoundsShiftCount(irBuilder, binOp.Operand(1), rValue.GetRawValue(), leftWidth)) {
        EmitShiftCountGuard(irBuilder, leftTy, rValue.GetRawValue(), binOp.Operand(1).GetType().getOrThrow().IsSigned())
    }
    return EmitDirectBitShift(irBuilder, binOp, lValue, rValue)
}

public func GenerateBitwiseOperation(irBuilder: IRBuilder2, binExpr: ArenaExpr): LLVMValueRef {
    let cgMod = irBuilder.GetCGModule()
    let valLeft = cgMod.GetMappedCGValue(binExpr.Operand(0))
    let valRight = cgMod.GetMappedCGValue(binExpr.Operand(1))
    irBuilder.EmitLocation(binExpr)
    let kind = binExpr.GetOpKind()
    if (kind == ExprKind.BITAND) {
        return irBuilder.CreateBinaryTyped(kind, valLeft.GetRawValue(), valRight.GetRawValue(), None, None, name: "and")
    }
    if (kind == ExprKind.BITOR) {
        return irBuilder.CreateBinaryTyped(kind, valLeft.GetRawValue(), valRight.GetRawValue(), None, None, name: "or")
    }
    if (kind == ExprKind.BITXOR) {
        return irBuilder.CreateBinaryTyped(kind, valLeft.GetRawValue(), valRight.GetRawValue(), None, None, name: "xor")
    }
    if (kind == ExprKind.LSHIFT || kind == ExprKind.RSHIFT) {
        return GenerateOverShiftCheck(irBuilder, binExpr, valLeft, valRight)
    }
    CJC_ASSERT_WITH_MSG(false, "Unexpected CHIRBinaryExprKind: ${ExprKindIndex(kind)}\n")
    return LLVMNullValue()
}

public func GenerateArithmeticOperation(irBuilder: IRBuilder2, chirExpr: ArenaExpr): LLVMValueRef {
    if (chirExpr.OperandCount() < 2) {
        return LLVMNullValue()
    }
    let leftOperand = chirExpr.Operand(0)
    let rightOperand = chirExpr.Operand(1)
    let leftValue = irBuilder.GetCGModule().GetMappedCGValue(leftOperand)
    let rightValue = irBuilder.GetCGModule().GetMappedCGValue(rightOperand)
    let operandType = leftOperand.GetType()
    let resultType = chirExpr.ResultType()
    let kind = chirExpr.GetOpKind()
    return irBuilder.CreateBinaryTyped(kind, leftValue.GetRawValue(), rightValue.GetRawValue(), operandType, resultType,
        name: ExprKindName(chirExpr.GetOpKind()))
}

public func GenerateBinaryExpOperation(irBuilder: IRBuilder2, chirExpr: ArenaExpr): LLVMValueRef {
    let leftArg = chirExpr.Operand(0)
    let rightArg = chirExpr.Operand(1)
    let valLeft = irBuilder.GetCGModule().GetMappedCGValue(leftArg)
    let valRight = irBuilder.GetCGModule().GetMappedCGValue(rightArg)
    irBuilder.EmitLocation(chirExpr)
    return GenerateBinaryExpOperation(irBuilder, valLeft, valRight)
}

public func GenerateBinaryExpOperation(irBuilder: IRBuilder2, valLeft: CGValue, valRight: CGValue): LLVMValueRef {
    let leftType = valLeft.GetLLVMType()
    let rightType = valRight.GetLLVMType()
    let leftKind = if (leftType.isNull()) { -1i32 } else { unsafe { LLVMGetTypeKind(leftType) } }
    let rightKind = if (rightType.isNull()) { -1i32 } else { unsafe { LLVMGetTypeKind(rightType) } }
    if (leftKind == 3 && rightKind == 3) {
        return CreateFastPowerCallForFloat64PowerFloat64(irBuilder, valLeft, valRight)
    } else if (leftKind == 3 && rightKind == 8) {
        return CreateFastPowerCallForFloat64PowerInt64(irBuilder, valLeft, valRight)
    } else if (leftKind == 8 && rightKind == 8) {
        return CreateFastPowerCallForInt64PowerUInt64(irBuilder, valLeft, valRight)
    } else {
        CJC_ABORT()
        return LLVMNullValue()
    }
}
