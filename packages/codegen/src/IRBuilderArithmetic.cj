package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::utils.{CJC_ABORT, CJC_ASSERT, IsDebugAssertEnabled, InternalError}

internal func SignedInt64Bits(value: Int64): UInt64 {
    if (value >= 0) {
        return UInt64(value)
    }
    return 0x8000000000000000u64 + UInt64(value - Int64.Min)
}

extend IRBuilder2 {
    public func CreateICmp(predicate: LLVMIntPredicate, left: LLVMValueRef, right: LLVMValueRef,
        name!: String = ""): LLVMValueRef {
        if (name.isEmpty()) {
            return unsafe { LLVMBuildICmp(builder.raw, LLVMIntPredicateValue(predicate), left, right, EMPTY_CSTRING) }
        }
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildICmp(builder.raw, LLVMIntPredicateValue(predicate), left, right, nameCString.value) }
        }
        return result
    }

    public func CreateAnd(left: LLVMValueRef, right: LLVMValueRef): LLVMValueRef {
        return unsafe { LLVMBuildAnd(builder.raw, left, right, EMPTY_CSTRING) }
    }

    public func CreateOr(left: LLVMValueRef, right: LLVMValueRef): LLVMValueRef {
        return unsafe { LLVMBuildOr(builder.raw, left, right, EMPTY_CSTRING) }
    }

    public func CreateFCmpOLT(left: LLVMValueRef, right: LLVMValueRef, name!: String = ""): LLVMValueRef {
        if (name.isEmpty()) {
            return unsafe {
                LLVMBuildFCmp(builder.raw, LLVMRealPredicateValue(LLVMRealPredicate.OLT), left, right, EMPTY_CSTRING)
            }
        }
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe {
                LLVMBuildFCmp(builder.raw, LLVMRealPredicateValue(LLVMRealPredicate.OLT), left, right,
                    nameCString.value)
            }
        }
        return result
    }

    public func CreateFCmpUNE(left: LLVMValueRef, right: LLVMValueRef, name!: String = ""): LLVMValueRef {
        if (name.isEmpty()) {
            return unsafe {
                LLVMBuildFCmp(builder.raw, LLVMRealPredicateValue(LLVMRealPredicate.UNE), left, right, EMPTY_CSTRING)
            }
        }
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe {
                LLVMBuildFCmp(builder.raw, LLVMRealPredicateValue(LLVMRealPredicate.UNE), left, right,
                    nameCString.value)
            }
        }
        return result
    }

    public func CreateBinary(kind: ExprKind, left: LLVMValueRef, right: LLVMValueRef, name!: String = ""): LLVMValueRef {
        return CreateBinaryTyped(kind, left, right, None, None, name: name)
    }

    public func CreateBinaryTyped(kind: ExprKind, left: LLVMValueRef, right: LLVMValueRef,
        operandType: Option<Type>, resultType: Option<Type>, name!: String = ""): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            let compareType = if (operandType.isSome()) { operandType } else { resultType }
            if (IsFloatOperand(compareType)) {
                result = match (kind) {
                    case ExprKind.ADD => unsafe { LLVMBuildFAdd(builder.raw, left, right, nameCString.value) }
                    case ExprKind.SUB => unsafe { LLVMBuildFSub(builder.raw, left, right, nameCString.value) }
                    case ExprKind.MUL => unsafe { LLVMBuildFMul(builder.raw, left, right, nameCString.value) }
                    case ExprKind.DIV => unsafe { LLVMBuildFDiv(builder.raw, left, right, nameCString.value) }
                    case ExprKind.MOD => unsafe { LLVMBuildFRem(builder.raw, left, right, nameCString.value) }
                    case ExprKind.EQUAL => unsafe { LLVMBuildFCmp(builder.raw, LLVMRealPredicateValue(LLVMRealPredicate.OEQ), left, right, nameCString.value) }
                    case ExprKind.NOTEQUAL => unsafe { LLVMBuildFCmp(builder.raw, LLVMRealPredicateValue(LLVMRealPredicate.ONE), left, right, nameCString.value) }
                    case ExprKind.LT => unsafe { LLVMBuildFCmp(builder.raw, LLVMRealPredicateValue(LLVMRealPredicate.OLT), left, right, nameCString.value) }
                    case ExprKind.LE => unsafe { LLVMBuildFCmp(builder.raw, LLVMRealPredicateValue(LLVMRealPredicate.OLE), left, right, nameCString.value) }
                    case ExprKind.GT => unsafe { LLVMBuildFCmp(builder.raw, LLVMRealPredicateValue(LLVMRealPredicate.OGT), left, right, nameCString.value) }
                    case ExprKind.GE => unsafe { LLVMBuildFCmp(builder.raw, LLVMRealPredicateValue(LLVMRealPredicate.OGE), left, right, nameCString.value) }
                    case _ => LLVMNullValue()
                }
            } else {
                result = match (kind) {
                    case ExprKind.ADD => unsafe { LLVMBuildAdd(builder.raw, left, right, nameCString.value) }
                    case ExprKind.SUB => unsafe { LLVMBuildSub(builder.raw, left, right, nameCString.value) }
                    case ExprKind.MUL => unsafe { LLVMBuildMul(builder.raw, left, right, nameCString.value) }
                    case ExprKind.DIV => if (IsUnsignedOperand(compareType)) {
                        unsafe { LLVMBuildUDiv(builder.raw, left, right, nameCString.value) }
                    } else {
                        unsafe { LLVMBuildSDiv(builder.raw, left, right, nameCString.value) }
                    }
                    case ExprKind.MOD => if (IsUnsignedOperand(compareType)) {
                        unsafe { LLVMBuildURem(builder.raw, left, right, nameCString.value) }
                    } else {
                        unsafe { LLVMBuildSRem(builder.raw, left, right, nameCString.value) }
                    }
                    case ExprKind.LSHIFT => unsafe { LLVMBuildShl(builder.raw, left, right, nameCString.value) }
                    case ExprKind.RSHIFT => if (IsUnsignedOperand(compareType)) {
                        unsafe { LLVMBuildLShr(builder.raw, left, right, nameCString.value) }
                    } else {
                        unsafe { LLVMBuildAShr(builder.raw, left, right, nameCString.value) }
                    }
                    case ExprKind.BITAND | ExprKind.AND => unsafe { LLVMBuildAnd(builder.raw, left, right, nameCString.value) }
                    case ExprKind.BITOR | ExprKind.OR => unsafe { LLVMBuildOr(builder.raw, left, right, nameCString.value) }
                    case ExprKind.BITXOR => unsafe { LLVMBuildXor(builder.raw, left, right, nameCString.value) }
                    case ExprKind.EQUAL => unsafe { LLVMBuildICmp(builder.raw, LLVMIntPredicateValue(LLVMIntPredicate.EQ), left, right, nameCString.value) }
                    case ExprKind.NOTEQUAL => unsafe { LLVMBuildICmp(builder.raw, LLVMIntPredicateValue(LLVMIntPredicate.NE), left, right, nameCString.value) }
                    case ExprKind.LT => unsafe { LLVMBuildICmp(builder.raw, LLVMIntPredicateValue(SelectLessThanPredicate(compareType)), left, right, nameCString.value) }
                    case ExprKind.LE => unsafe { LLVMBuildICmp(builder.raw, LLVMIntPredicateValue(SelectLessEqualPredicate(compareType)), left, right, nameCString.value) }
                    case ExprKind.GT => unsafe { LLVMBuildICmp(builder.raw, LLVMIntPredicateValue(SelectGreaterThanPredicate(compareType)), left, right, nameCString.value) }
                    case ExprKind.GE => unsafe { LLVMBuildICmp(builder.raw, LLVMIntPredicateValue(SelectGreaterEqualPredicate(compareType)), left, right, nameCString.value) }
                    case _ => LLVMNullValue()
                }
            }
        }
        return result
    }

    public func CreateUnary(kind: ExprKind, value: LLVMValueRef, name!: String = ""): LLVMValueRef {
        return CreateUnaryTyped(kind, value, None, name: name)
    }

    public func CreateUnaryTyped(kind: ExprKind, value: LLVMValueRef, operandType: Option<Type>, name!: String = ""): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = match (kind) {
                case ExprKind.NEG => if (IsFloatOperand(operandType)) {
                    unsafe { LLVMBuildFNeg(builder.raw, value, nameCString.value) }
                } else {
                    unsafe { LLVMBuildNeg(builder.raw, value, nameCString.value) }
                }
                case ExprKind.NOT | ExprKind.BITNOT => unsafe { LLVMBuildNot(builder.raw, value, nameCString.value) }
                case _ => LLVMNullValue()
            }
        }
        return result
    }

    public func CreateNullValue(ty: Type): LLVMValueRef {
        let cgType = CGType.GetOrCreate(cgMod, ty)
        let llvmTy = cgType.GetLLVMType()
        if (GetInsertBlock().isNull()) {
            return unsafe { LLVMConstNull(llvmTy) }
        }
        if (cgType.GetSize().isNone()) {
            let typeInfo = CreateTypeInfo(ty)
            return CallAllocaGenericWithTypeInfoAndSize(ty, typeInfo, GetLayoutSize_32(ty))
        }
        if (ty.IsUnit()) {
            return cgMod.GenerateUnitTypeValue()
        }
        let llvmKind = unsafe { LLVMGetTypeKind(llvmTy) }
        if (llvmKind == BUILDER_LLVM_STRUCT_TYPE_KIND) {
            let allocaInst = CreateEntryAlloca(llvmTy)
            if (!IsTypeContainsRef(llvmTy)) {
                CreateMemsetStructWith0(allocaInst)
            }
            return allocaInst
        }
        if (llvmKind == BUILDER_LLVM_ARRAY_TYPE_KIND) {
            let allocaInst = CreateEntryAlloca(llvmTy)
            let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
            let sizeOf2G: UInt64 = 2147483647u64
            let typeSize = cgMod.GetTypeSize(llvmTy)
            var idx: UInt64 = 0u64
            while (idx + sizeOf2G < typeSize) {
                let dataPtr = CreateGEP(llvmTy, allocaInst,
                    ArrayList<LLVMValueRef>([GetInt64(0), unsafe {
                        LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw), idx, 0)
                    }]))
                CreateMemSet(dataPtr, unsafe { LLVMConstInt(i8Type, 0u64, 0) },
                    unsafe { LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw), sizeOf2G, 0) }, align: 1u32)
                idx += sizeOf2G
            }
            let dataPtr = CreateGEP(llvmTy, allocaInst,
                ArrayList<LLVMValueRef>([GetInt64(0), unsafe {
                    LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw), idx, 0)
                }]))
            CreateMemSet(dataPtr, unsafe { LLVMConstInt(i8Type, 0u64, 0) },
                unsafe { LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw), typeSize - idx, 0) }, align: 1u32)
            return allocaInst
        }
        return unsafe { LLVMConstNull(llvmTy) }
    }

    func CreateLiteralValue(value: ArenaVal, ty: Type): LLVMValueRef {
        let literal = value.ConstSlot()
        return match (literal.kind) {
            case 0 => CreateNullValue(ty)
            case 1 => if (literal.bits == 0) { GetFalse() } else { GetTrue() }
            case 2 | 4 =>
                unsafe { LLVMConstInt(CGType.GetOrCreate(cgMod, ty).GetLLVMType(), literal.bits,
                    if (literal.kind == 2) { 1 } else { 0 }) }
            case 3 => unsafe { LLVMConstReal(CGType.GetOrCreate(cgMod, ty).GetLLVMType(), Float64.fromBits(literal.bits)) }
            case 5 =>
                let string = value.state.reader.Types().ReadString(UInt32(literal.bits))
                if (ty.IsMustLocalRegion()) { CreateLocalStringLiteral(string) } else { CreateStringLiteral(string) }
            case 6 => cgMod.GenerateUnitTypeValue()
            case _ => throw IllegalStateException("invalid CHIR constant kind")
        }
    }

    public func CreateLiteralValue(literal: LiteralValue, resultType: Type): LLVMValueRef {
        if (literal.IsUnitLit()) {
            return cgMod.GenerateUnitTypeValue()
        }
        if (literal.IsNullLit()) {
            return CreateNullValue(resultType)
        }
        if (let Some(boolLiteral) <- (literal as BoolLiteral)) {
            return if (boolLiteral.value) { GetTrue() } else { GetFalse() }
        }
        if (let Some(intLiteral) <- (literal as IntLiteral)) {
            let intTy = CGType.GetOrCreate(cgMod, resultType).GetLLVMType()
            return unsafe { LLVMConstInt(intTy, SignedInt64Bits(intLiteral.value), 1) }
        }
        if (let Some(floatLiteral) <- (literal as FloatLiteral)) {
            let floatTy = CGType.GetOrCreate(cgMod, resultType).GetLLVMType()
            return unsafe { LLVMConstReal(floatTy, floatLiteral.value) }
        }
        if (let Some(runeLiteral) <- (literal as RuneLiteral)) {
            let runeTy = CGType.GetOrCreate(cgMod, resultType).GetLLVMType()
            return unsafe { LLVMConstInt(runeTy, UInt64(UInt32(runeLiteral.value)), 0) }
        }
        if (let Some(stringLiteral) <- (literal as StringLiteral)) {
            if (resultType.IsMustLocalRegion()) { return CreateLocalStringLiteral(stringLiteral.value) }
            return CreateStringLiteral(stringLiteral.value)
        }
        CJC_ABORT()
        return LLVMNullValue()
    }

    public func CreateDefaultLiteralValue(literal: LiteralValue): LLVMValueRef {
        if (let Some(boolLiteral) <- (literal as BoolLiteral)) {
            return if (boolLiteral.value) { GetTrue() } else { GetFalse() }
        }
        if (let Some(intLiteral) <- (literal as IntLiteral)) {
            return unsafe { LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw), SignedInt64Bits(intLiteral.value), 1) }
        }
        if (let Some(floatLiteral) <- (literal as FloatLiteral)) {
            return unsafe { LLVMConstReal(LLVMDoubleTypeInContext(GetLLVMContext().raw), floatLiteral.value) }
        }
        if (let Some(runeLiteral) <- (literal as RuneLiteral)) {
            return unsafe {
                LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), UInt64(UInt32(runeLiteral.value)), 0)
            }
        }
        if (let Some(stringLiteral) <- (literal as StringLiteral)) {
            return CreateStringLiteral(stringLiteral.value)
        }
        return unsafe { LLVMConstNull(LLVMInt8TypeInContext(GetLLVMContext().raw)) }
    }

    public func CreateBitCast(value: LLVMValueRef, destType: LLVMTypeRef, name!: String = "bitcast"): LLVMValueRef {
        var result = LLVMNullValue()
        if (name.isEmpty() || (!nameAddressTemporaries && name == "bitcast")) {
            result = unsafe { LLVMBuildBitCast(builder.raw, value, destType, EMPTY_CSTRING) }
        } else {
            try (nameCString = InstructionName(name)) {
                result = unsafe { LLVMBuildBitCast(builder.raw, value, destType, nameCString.value) }
            }
        }
        if (let Some(basePtr) <- GetCGContext().GetBasePtrOf(value)) {
            if (IsDebugAssertEnabled()) {
                CJC_ASSERT((GetPointerAddressSpace(value) ?? 0u32) == 1u32)
            }
            GetCGContext().SetBasePtr(result, basePtr)
        }
        if (GetCGContext().IsProvenHeapSlot(value) &&
            (GetPointerAddressSpace(value) ?? 0u32) == 1u32 &&
            (GetPointerAddressSpace(result) ?? 0u32) == 1u32 &&
            unsafe { LLVMIsAAddrSpaceCastInst(result) }.isNull()) {
            GetCGContext().MarkProvenHeapSlot(result)
        }
        return result
    }

    public func CreateTrunc(value: LLVMValueRef, destType: LLVMTypeRef, name!: String = "trunc"): LLVMValueRef {
        if (name.isEmpty()) {
            return unsafe { LLVMBuildTrunc(builder.raw, value, destType, EMPTY_CSTRING) }
        }
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildTrunc(builder.raw, value, destType, nameCString.value) }
        }
        return result
    }

    public func CreateZExt(value: LLVMValueRef, destType: LLVMTypeRef, name!: String = "zext"): LLVMValueRef {
        if (name.isEmpty()) {
            return unsafe { LLVMBuildZExt(builder.raw, value, destType, EMPTY_CSTRING) }
        }
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildZExt(builder.raw, value, destType, nameCString.value) }
        }
        return result
    }

    public func CreateZExtOrTrunc(value: LLVMValueRef, destType: LLVMTypeRef, name!: String = "zextortrunc"): LLVMValueRef {
        let valueType = unsafe { LLVMTypeOf(value) }
        let valueWidth = unsafe { LLVMGetIntTypeWidth(valueType) }
        let destWidth = unsafe { LLVMGetIntTypeWidth(destType) }
        if (valueWidth == destWidth) {
            return value
        }
        if (valueWidth < destWidth) {
            return CreateZExt(value, destType, name: name)
        }
        return CreateTrunc(value, destType, name: name)
    }

    public func CreateSExt(value: LLVMValueRef, destType: LLVMTypeRef, name!: String = "sext"): LLVMValueRef {
        if (name.isEmpty()) {
            return unsafe { LLVMBuildSExt(builder.raw, value, destType, EMPTY_CSTRING) }
        }
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildSExt(builder.raw, value, destType, nameCString.value) }
        }
        return result
    }

    public func CreateSExtOrTrunc(value: LLVMValueRef, destType: LLVMTypeRef,
        name!: String = "sextortrunc"): LLVMValueRef {
        let valueWidth = unsafe { LLVMGetIntTypeWidth(LLVMTypeOf(value)) }
        let destWidth = unsafe { LLVMGetIntTypeWidth(destType) }
        if (valueWidth == destWidth) {
            return value
        }
        if (valueWidth < destWidth) {
            return CreateSExt(value, destType, name: name)
        }
        return CreateTrunc(value, destType, name: name)
    }

    public func CreateFPTrunc(value: LLVMValueRef, destType: LLVMTypeRef, name!: String = "fptrunc"): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildFPTrunc(builder.raw, value, destType, nameCString.value) }
        }
        return result
    }

    public func CreateFPExt(value: LLVMValueRef, destType: LLVMTypeRef, name!: String = "fpext"): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildFPExt(builder.raw, value, destType, nameCString.value) }
        }
        return result
    }

    public func CreateFPToUI(value: LLVMValueRef, destType: LLVMTypeRef, name!: String = "fptoui"): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildFPToUI(builder.raw, value, destType, nameCString.value) }
        }
        return result
    }

    public func CreateFPToSI(value: LLVMValueRef, destType: LLVMTypeRef, name!: String = "fptosi"): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildFPToSI(builder.raw, value, destType, nameCString.value) }
        }
        return result
    }

    public func CreateUIToFP(value: LLVMValueRef, destType: LLVMTypeRef, name!: String = "uitofp"): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildUIToFP(builder.raw, value, destType, nameCString.value) }
        }
        return result
    }

    public func CreateSIToFP(value: LLVMValueRef, destType: LLVMTypeRef, name!: String = "sitofp"): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildSIToFP(builder.raw, value, destType, nameCString.value) }
        }
        return result
    }

    public func CreatePtrToInt(value: LLVMValueRef, destType: LLVMTypeRef, name!: String = "ptrtoint"): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildPtrToInt(builder.raw, value, destType, nameCString.value) }
        }
        // baseprop: keep base across integer relay so CreateIntToPtr can restore it.
        if (let Some(basePtr) <- GetTrackedBasePtr(value)) {
            TrackBasePtr(result, basePtr)
        }
        return result
    }

    public func CreateIntToPtr(value: LLVMValueRef, destType: LLVMTypeRef, name!: String = "inttoptr"): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildIntToPtr(builder.raw, value, destType, nameCString.value) }
        }
        // baseprop: integer→pointer cannot invent a base. Propagate if present;
        // dest addrspace(1) without base is an explicit ICE (no silent untracked managed ptr).
        if (let Some(basePtr) <- GetTrackedBasePtr(value)) {
            TrackBasePtr(result, basePtr)
        } else if (!destType.isNull() &&
            unsafe { LLVMGetTypeKind(destType) } == BUILDER_LLVM_POINTER_TYPE_KIND &&
            unsafe { LLVMGetPointerAddressSpace(destType) } == 1u32) {
            InternalError(
                "baseprop: CreateIntToPtr to addrspace(1) without tracked basePtr")
        }
        return result
    }

    public func CreatePointerCast(value: LLVMValueRef, destType: LLVMTypeRef, name!: String = "ptrcast"): LLVMValueRef {
        var result = LLVMNullValue()
        if (name.isEmpty()) {
            result = unsafe { LLVMSelfhostCreatePointerCast(builder.raw, value, destType, EMPTY_CSTRING) }
        } else {
            try (nameCString = InstructionName(name)) {
                result = unsafe { LLVMSelfhostCreatePointerCast(builder.raw, value, destType, nameCString.value) }
            }
        }
        if (let Some(basePtr) <- GetCGContext().GetBasePtrOf(value)) {
            if (IsDebugAssertEnabled()) {
                CJC_ASSERT((GetPointerAddressSpace(value) ?? 0u32) == 1u32)
            }
            GetCGContext().SetBasePtr(result, basePtr)
        }
        if (GetCGContext().IsProvenHeapSlot(value) &&
            (GetPointerAddressSpace(value) ?? 0u32) == 1u32 &&
            (GetPointerAddressSpace(result) ?? 0u32) == 1u32 &&
            unsafe { LLVMIsAAddrSpaceCastInst(result) }.isNull()) {
            GetCGContext().MarkProvenHeapSlot(result)
        }
        return result
    }

    public func CreateBitOrPointerCast(value: LLVMValueRef, destType: LLVMTypeRef,
        name!: String = ""): LLVMValueRef {
        let sourceType = unsafe { LLVMTypeOf(value) }
        if (unsafe { LLVMGetTypeKind(sourceType) } == BUILDER_LLVM_POINTER_TYPE_KIND &&
            unsafe { LLVMGetTypeKind(destType) } == BUILDER_LLVM_POINTER_TYPE_KIND) {
            return CreatePointerCast(value, destType, name: name)
        }
        return CreateBitCast(value, destType, name: name)
    }

    public func CreateAddrSpaceCast(value: LLVMValueRef, destType: LLVMTypeRef, name!: String = "addrspacecast"): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildAddrSpaceCast(builder.raw, value, destType, nameCString.value) }
        }
        return result
    }

    public func EmitVectorCompare32(arr1: LLVMValueRef, offset1: LLVMValueRef,
        arr2: LLVMValueRef, offset2: LLVMValueRef): LLVMValueRef {
        let context = GetLLVMContext().raw
        let i8Type = unsafe { LLVMInt8TypeInContext(context) }
        let i32Type = unsafe { LLVMInt32TypeInContext(context) }
        let arrayType = CGArrayType.GenerateArrayLayoutTypeInfo(GetCGContext(), ARRAY_LAYOUT_PREFIX + "UInt8", i8Type)
        let vectorType = unsafe { LLVMVectorType(i8Type, 32u32) }
        let vectorPtrType = unsafe { LLVMPointerType(vectorType, 1u32) }
        let arrayPtrType = unsafe { LLVMPointerType(arrayType, 1u32) }
        let indices1 = ArrayList<LLVMValueRef>([GetInt32(0), GetInt32(1), offset1])
        let ptr1 = CreateGEP(arrayType, CreateBitCast(GetPayloadFromObject(arr1), arrayPtrType), indices1)
        let vector1 = CreateLoad(vectorType, CreateBitCast(ptr1, vectorPtrType), name: "vec1")
        unsafe { LLVMSetAlignment(vector1, 1u32) }
        let indices2 = ArrayList<LLVMValueRef>([GetInt32(0), GetInt32(1), offset2])
        let ptr2 = CreateGEP(arrayType, CreateBitCast(GetPayloadFromObject(arr2), arrayPtrType), indices2)
        let vector2 = CreateLoad(vectorType, CreateBitCast(ptr2, vectorPtrType), name: "vec2")
        unsafe { LLVMSetAlignment(vector2, 1u32) }
        let compared = CreateICmp(LLVMIntPredicate.NE, vector1, vector2)
        let bitVector = CreateTrunc(compared, unsafe { LLVMVectorType(LLVMInt1TypeInContext(context), 32u32) })
        let bits = CreateBitCast(bitVector, i32Type)
        let result = CreateIntrinsicCallNoInvoke("llvm.cttz", ArrayList<LLVMTypeRef>([i32Type]),
            ArrayList<LLVMValueRef>([bits, GetFalse()]))
        return CreateZExt(result, unsafe { LLVMInt64TypeInContext(context) })
    }

    public func EmitVectorIndexByte32(arr: LLVMValueRef, offset: LLVMValueRef,
        byte: LLVMValueRef): LLVMValueRef {
        let context = GetLLVMContext().raw
        let i8Type = unsafe { LLVMInt8TypeInContext(context) }
        let i32Type = unsafe { LLVMInt32TypeInContext(context) }
        let arrayType = CGArrayType.GenerateArrayLayoutTypeInfo(GetCGContext(), ARRAY_LAYOUT_PREFIX + "UInt8", i8Type)
        let vectorType = unsafe { LLVMVectorType(i8Type, 32u32) }
        let vectorPtrType = unsafe { LLVMPointerType(vectorType, 1u32) }
        let arrayPtrType = unsafe { LLVMPointerType(arrayType, 1u32) }
        let indices = ArrayList<LLVMValueRef>([GetInt32(0), GetInt32(1), offset])
        let ptr = CreateGEP(arrayType, CreateBitCast(GetPayloadFromObject(arr), arrayPtrType), indices)
        let vector1 = CreateLoad(vectorType, CreateBitCast(ptr, vectorPtrType), name: "vec1")
        unsafe { LLVMSetAlignment(vector1, 1u32) }
        let poison = unsafe { LLVMGetPoison(vectorType) }
        var inserted = LLVMNullValue()
        try (name = InstructionName("")) {
            inserted = unsafe { LLVMBuildInsertElement(builder.raw, poison, byte, GetInt32(0), name.value) }
        }
        let maskValues = ArrayList<LLVMValueRef>()
        var index: Int64 = 0
        while (index < 32) {
            maskValues.add(GetInt32(0))
            index++
        }
        var vector2 = LLVMNullValue()
        try (maskPtr = LibC.malloc<LLVMValueRef>(count: maskValues.size).asResource(),
            name = InstructionName("vec2")) {
            var maskIndex: Int64 = 0
            while (maskIndex < maskValues.size) {
                unsafe { (maskPtr.value + maskIndex).write(maskValues[maskIndex]) }
                maskIndex++
            }
            let mask = unsafe { LLVMConstVector(maskPtr.value, UInt32(maskValues.size)) }
            vector2 = unsafe { LLVMBuildShuffleVector(builder.raw, inserted, poison, mask, name.value) }
        }
        let compared = CreateICmp(LLVMIntPredicate.EQ, vector1, vector2)
        let bitVector = CreateTrunc(compared, unsafe { LLVMVectorType(LLVMInt1TypeInContext(context), 32u32) })
        let bits = CreateBitCast(bitVector, i32Type)
        let result = CreateIntrinsicCallNoInvoke("llvm.cttz", ArrayList<LLVMTypeRef>([i32Type]),
            ArrayList<LLVMValueRef>([bits, GetFalse()]))
        return CreateZExt(result, unsafe { LLVMInt64TypeInContext(context) })
    }

    internal func CastIntegerToInt64(value: LLVMValueRef): LLVMValueRef {
        let valueType = unsafe { LLVMTypeOf(value) }
        let bitWidth = unsafe { LLVMGetIntTypeWidth(valueType) }
        if (bitWidth == 64u32) {
            return value
        }
        let int64Type = unsafe { LLVMInt64TypeInContext(GetLLVMContext().raw) }
        if (bitWidth < 64u32) {
            return CreateSExt(value, int64Type, name: "array.length.i64")
        }
        return CreateTrunc(value, int64Type, name: "array.length.i64")
    }

    private func IsFloatOperand(ty: Option<Type>): Bool {
        if (let Some(valueType) <- ty) {
            return valueType.IsFloat()
        }
        return false
    }

    private func IsUnsignedOperand(ty: Option<Type>): Bool {
        if (let Some(valueType) <- ty) {
            return valueType.IsUnsignedInteger()
        }
        return false
    }

    private func SelectLessThanPredicate(ty: Option<Type>): LLVMIntPredicate {
        return if (IsUnsignedOperand(ty)) { LLVMIntPredicate.ULT } else { LLVMIntPredicate.SLT }
    }

    private func SelectLessEqualPredicate(ty: Option<Type>): LLVMIntPredicate {
        return if (IsUnsignedOperand(ty)) { LLVMIntPredicate.ULE } else { LLVMIntPredicate.SLE }
    }

    private func SelectGreaterThanPredicate(ty: Option<Type>): LLVMIntPredicate {
        return if (IsUnsignedOperand(ty)) { LLVMIntPredicate.UGT } else { LLVMIntPredicate.SGT }
    }

    private func SelectGreaterEqualPredicate(ty: Option<Type>): LLVMIntPredicate {
        return if (IsUnsignedOperand(ty)) { LLVMIntPredicate.UGE } else { LLVMIntPredicate.SGE }
    }
}
