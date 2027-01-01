package cjcj::chir.bchir

import cjcj::chir.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::utils.{CJC_ABORT, CJC_ASSERT, OverflowStrategy}
import std.math.trunc

// Mirrors C++ BCHIRInterpreter.cpp:830-839.
private func IsTypecastOverflowForFloat(value: Float64, targetKind: TypeKind): Bool {
    if (value.isNaN() || value.isInf()) {
        return true
    }
    return match (targetKind) {
        case TypeKind.TYPE_INT8 => value < Float64(Int8.Min) || value > Float64(Int8.Max)
        case TypeKind.TYPE_INT16 => value < Float64(Int16.Min) || value > Float64(Int16.Max)
        case TypeKind.TYPE_INT32 => value < Float64(Int32.Min) || value > Float64(Int32.Max)
        // Float64(Int64.Max) rounds up to 2^63 (9223372036854775808.0), which exceeds Int64.Max.
        case TypeKind.TYPE_INT64 => value < -9223372036854775808.0 || value >= 9223372036854775808.0
        case TypeKind.TYPE_UINT8 => value < 0.0 || value > Float64(UInt8.Max)
        case TypeKind.TYPE_UINT16 => value < 0.0 || value > Float64(UInt16.Max)
        case TypeKind.TYPE_UINT32 => value < 0.0 || value > Float64(UInt32.Max)
        // Float64(UInt64.Max) rounds up to 2^64 (18446744073709551616.0), which exceeds UInt64.Max.
        case TypeKind.TYPE_UINT64 => value < 0.0 || value >= 18446744073709551616.0
        case _ => false
    }
}

private func FloatCastMinInt(targetKind: TypeKind): Int64 {
    return match (targetKind) {
        case TypeKind.TYPE_INT8 => Int64(Int8.Min)
        case TypeKind.TYPE_INT16 => Int64(Int16.Min)
        case TypeKind.TYPE_INT32 => Int64(Int32.Min)
        case TypeKind.TYPE_INT64 => Int64.Min
        case _ => 0
    }
}

private func FloatCastMaxInt(targetKind: TypeKind): Int64 {
    return match (targetKind) {
        case TypeKind.TYPE_INT8 => Int64(Int8.Max)
        case TypeKind.TYPE_INT16 => Int64(Int16.Max)
        case TypeKind.TYPE_INT32 => Int64(Int32.Max)
        case TypeKind.TYPE_INT64 => Int64.Max
        case TypeKind.TYPE_UINT8 => Int64(UInt8.Max)
        case TypeKind.TYPE_UINT16 => Int64(UInt16.Max)
        case TypeKind.TYPE_UINT32 => Int64(UInt32.Max)
        case TypeKind.TYPE_UINT64 => -1
        case _ => 0
    }
}

@OverflowWrapping
private func Float64Mod2Pow64(raw: Float64): Int64 {
    let bits = raw.toBits()
    let negative = (bits >> 63) != 0u64
    let exp = Int64((bits >> 52) & 0x7ffu64) - 1023
    let shift = exp - 52
    if (shift < 0) {
        return Int64(raw)
    }
    if (shift >= 64) {
        return 0
    }
    let mantissa = (1u64 << 52) | (bits & 0x000f_ffff_ffff_ffffu64)
    let mag = mantissa << UInt64(shift)
    let mod64 = if (negative) { 0u64 - mag } else { mag }
    return BCHIRCellFromUInt64(mod64)
}

private func FloatCastWrappingInt(raw: Float64, targetKind: TypeKind): Int64 {
    if (raw.isNaN() || raw.isInf()) {
        return 0
    }
    let truncated: Int64 = if (raw >= -9223372036854775808.0 && raw < 9223372036854775808.0) {
        Int64(raw)
    } else if (raw >= 0.0 && raw < 18446744073709551616.0) {
        BCHIRCellFromUInt64(UInt64(raw))
    } else {
        Float64Mod2Pow64(raw)
    }
    return OverflowChecker.IsTypecastOverflowForInt(truncated, targetKind, OverflowStrategy.WRAPPING).value
}

private func CastValueToTypeKind(value: InterpreterValue, sourceKind: TypeKind,
    targetKind: TypeKind, strategy: OverflowStrategy, is32BitPointer: Bool): Option<InterpreterValue> {
    if (sourceKind == TypeKind.TYPE_RUNE) {
        if (value.kind != InterpreterValueKind.IRUNE) {
            return None
        }
        if (targetKind == TypeKind.TYPE_UINT32) {
            return InterpreterValue.MakeUInt(InterpreterValueKind.IUINT32, TruncateUnsigned(value.GetInt(), 32))
        }
        if (targetKind == TypeKind.TYPE_UINT64) {
            return InterpreterValue.MakeUInt(InterpreterValueKind.IUINT64, value.GetInt())
        }
        return None
    }
    if (IsIntegerTypeKind(sourceKind) || sourceKind == TypeKind.TYPE_BOOLEAN) {
        if (let Some(raw) <- ValueAsInt(value)) {
            return CastIntegerToTypeKind(raw, sourceKind, targetKind, strategy, is32BitPointer)
        }
        return None
    }
    if (IsFloatTypeKind(sourceKind)) {
        if (value.IsFloatLike()) {
            return CastFloatToTypeKind(value.GetFloat(), targetKind, is32BitPointer)
        }
        return None
    }
    return None
}

private func ValueAsInt(value: InterpreterValue): Option<Int64> {
    if (value.IsIntLike() || value.kind == InterpreterValueKind.IRUNE) {
        return value.GetInt()
    }
    if (value.kind == InterpreterValueKind.IBOOL) {
        return if (value.GetBool()) { 1 } else { 0 }
    }
    return None
}

private func CastIntegerToTypeKind(raw: Int64, sourceKind: TypeKind, targetKind: TypeKind,
    strategy: OverflowStrategy, is32BitPointer: Bool): Option<InterpreterValue> {
    if (targetKind == TypeKind.TYPE_RUNE) {
        if (let Some(converted) <- CastIntegerToUnsigned(raw, sourceKind, TypeKind.TYPE_UINT32, strategy)) {
            return InterpreterValue.MakeRune(Rune(converted))
        }
        return None
    }
    if (IsIntegerTypeKind(targetKind)) {
        let sizedKind = SizedIntegerKind(targetKind, is32BitPointer)
        if (IsSignedIntegerTypeKind(targetKind)) {
            if (let Some(converted) <- CastIntegerToSigned(raw, sourceKind, sizedKind, strategy)) {
                return IntegerValueForTypeKind(targetKind, converted, is32BitPointer)
            }
            return None
        }
        if (let Some(converted) <- CastIntegerToUnsigned(raw, sourceKind, sizedKind, strategy)) {
            return IntegerValueForTypeKind(targetKind, converted, is32BitPointer)
        }
        return None
    }
    if (IsFloatTypeKind(targetKind)) {
        if (IsUnsignedIntegerTypeKind(sourceKind)) {
            let unsignedRaw = BCHIRUInt64FromCell(
                if (sourceKind == TypeKind.TYPE_UINT_NATIVE && is32BitPointer) { TruncateUnsigned(raw, 32) } else { raw })
            let converted = if (targetKind == TypeKind.TYPE_FLOAT32) { Float64(Float32(unsignedRaw)) }
                else { Float64(unsignedRaw) }
            return FloatValueForTypeKind(targetKind, converted)
        }
        // Round to the destination precision before widening for interpreter storage.
        let converted = if (targetKind == TypeKind.TYPE_FLOAT32) { Float64(Float32(raw)) } else { Float64(raw) }
        return FloatValueForTypeKind(targetKind, converted)
    }
    return None
}

private func CastIntegerToSigned(raw: Int64, sourceKind: TypeKind, targetKind: TypeKind,
    strategy: OverflowStrategy): Option<Int64> {
    let result = if (IsUnsignedIntegerTypeKind(sourceKind)) {
        if (raw < 0) {
            return None
        }
        OverflowChecker.IsTypecastOverflowForInt(UInt64(raw), targetKind, strategy)
    } else {
        OverflowChecker.IsTypecastOverflowForInt(raw, targetKind, strategy)
    }
    if (result.isOverflow && strategy == OverflowStrategy.THROWING) {
        return None
    }
    return result.value
}

private func CastIntegerToUnsigned(raw: Int64, sourceKind: TypeKind, targetKind: TypeKind,
    strategy: OverflowStrategy): Option<Int64> {
    let result = if (IsUnsignedIntegerTypeKind(sourceKind)) {
        if (raw < 0) {
            return None
        }
        OverflowChecker.IsTypecastOverflowForInt(UInt64(raw), targetKind, strategy)
    } else {
        OverflowChecker.IsTypecastOverflowForInt(raw, targetKind, strategy)
    }
    if (result.isOverflow && strategy == OverflowStrategy.THROWING) {
        return None
    }
    return result.value
}

private func CastFloatToTypeKind(raw: Float64, targetKind: TypeKind, is32BitPointer: Bool): Option<InterpreterValue> {
    if (IsIntegerTypeKind(targetKind)) {
        return IntegerValueForTypeKind(targetKind, Int64(raw), is32BitPointer)
    }
    if (IsFloatTypeKind(targetKind)) {
        return FloatValueForTypeKind(targetKind, raw)
    }
    return None
}

private func IntegerValueForTypeKind(targetKind: TypeKind, raw: Int64, is32BitPointer: Bool): Option<InterpreterValue> {
    return match (targetKind) {
        case TypeKind.TYPE_INT8 => InterpreterValue.MakeInt(InterpreterValueKind.IINT8, TruncateSigned(raw, 8))
        case TypeKind.TYPE_INT16 => InterpreterValue.MakeInt(InterpreterValueKind.IINT16, TruncateSigned(raw, 16))
        case TypeKind.TYPE_INT32 => InterpreterValue.MakeInt(InterpreterValueKind.IINT32, TruncateSigned(raw, 32))
        case TypeKind.TYPE_INT64 => InterpreterValue.MakeInt(InterpreterValueKind.IINT64, raw)
        case TypeKind.TYPE_INT_NATIVE => IValUtils.PrimitiveIntNat(raw, is32BitPointer: is32BitPointer)
        case TypeKind.TYPE_UINT8 => InterpreterValue.MakeUInt(InterpreterValueKind.IUINT8, TruncateUnsigned(raw, 8))
        case TypeKind.TYPE_UINT16 => InterpreterValue.MakeUInt(InterpreterValueKind.IUINT16, TruncateUnsigned(raw, 16))
        case TypeKind.TYPE_UINT32 => InterpreterValue.MakeUInt(InterpreterValueKind.IUINT32, TruncateUnsigned(raw, 32))
        case TypeKind.TYPE_UINT64 => InterpreterValue.MakeUInt(InterpreterValueKind.IUINT64, raw)
        case TypeKind.TYPE_UINT_NATIVE => IValUtils.PrimitiveUIntNat(raw, is32BitPointer: is32BitPointer)
        case _ => None
    }
}

private func FloatValueForTypeKind(targetKind: TypeKind, raw: Float64): Option<InterpreterValue> {
    return match (targetKind) {
        case TypeKind.TYPE_FLOAT16 => InterpreterValue.MakeFloat(InterpreterValueKind.IFLOAT16, raw)
        case TypeKind.TYPE_FLOAT32 => InterpreterValue.MakeFloat(InterpreterValueKind.IFLOAT32, raw)
        case TypeKind.TYPE_FLOAT64 => InterpreterValue.MakeFloat(InterpreterValueKind.IFLOAT64, raw)
        case _ => None
    }
}

func SizedIntegerKind(kind: TypeKind, is32BitPointer: Bool): TypeKind {
    return match (kind) {
        case TypeKind.TYPE_INT_NATIVE => if (is32BitPointer) { TypeKind.TYPE_INT32 } else { TypeKind.TYPE_INT64 }
        case TypeKind.TYPE_UINT_NATIVE => if (is32BitPointer) { TypeKind.TYPE_UINT32 } else { TypeKind.TYPE_UINT64 }
        case _ => kind
    }
}

private func IsIntegerTypeKind(kind: TypeKind): Bool {
    let idx = TypeKindIndex(kind)
    return idx >= TypeKindIndex(TypeKind.TYPE_INT8) && idx <= TypeKindIndex(TypeKind.TYPE_UINT_NATIVE)
}

private func IsSignedIntegerTypeKind(kind: TypeKind): Bool {
    let idx = TypeKindIndex(kind)
    return idx >= TypeKindIndex(TypeKind.TYPE_INT8) && idx <= TypeKindIndex(TypeKind.TYPE_INT_NATIVE)
}

func IsUnsignedIntegerTypeKind(kind: TypeKind): Bool {
    let idx = TypeKindIndex(kind)
    return idx >= TypeKindIndex(TypeKind.TYPE_UINT8) && idx <= TypeKindIndex(TypeKind.TYPE_UINT_NATIVE)
}

private func IsFloatTypeKind(kind: TypeKind): Bool {
    let idx = TypeKindIndex(kind)
    return idx >= TypeKindIndex(TypeKind.TYPE_FLOAT16) && idx <= TypeKindIndex(TypeKind.TYPE_FLOAT64)
}

private func TruncateUnsigned(raw: Int64, width: Int64): Int64 {
    if (width >= 64) {
        return raw
    }
    return raw & ((1 << width) - 1)
}

private func TruncateSigned(raw: Int64, width: Int64): Int64 {
    if (width >= 64) {
        return raw
    }
    let masked = TruncateUnsigned(raw, width)
    let signBit = 1 << (width - 1)
    if ((masked & signBit) != 0) {
        return masked - (1 << width)
    }
    return masked
}

extend BCHIRInterpreter {
    // Mirrors C++ BCHIRInterpreter.cpp:817-828.
    private func CastOrRaiseExceptionForInt(opCode: OpCode, value: InterpreterValue, sourceKind: TypeKind,
        targetKind: TypeKind, strategy: OverflowStrategy, opIndex: Int64): Option<InterpreterValue> {
        let raw = ValueAsInt(value) ?? return None
        if (targetKind == TypeKind.TYPE_RUNE) {
            let codePoint: UInt64 = if (IsUnsignedIntegerTypeKind(sourceKind)) {
                BCHIRUInt64FromCell(raw)
            } else if (raw < 0) {
                UInt64.Max
            } else {
                UInt64(raw)
            }
            let invalid = codePoint > 0x10FFFFu64 || (codePoint >= 0xD800u64 && codePoint <= 0xDFFFu64)
            if (invalid) {
                DispatchOrRaiseOverflow(opCode, opIndex)
                return None
            }
            return InterpreterValue.MakeRune(Rune(UInt32(codePoint)))
        }
        let sizedKind = SizedIntegerKind(targetKind, is32BitPointer)
        let result = if (IsUnsignedIntegerTypeKind(sourceKind)) {
            let unsignedRaw = if (raw >= 0) { UInt64(raw) } else { UInt64.Max - UInt64(-(raw + 1)) }
            OverflowChecker.IsTypecastOverflowForInt(unsignedRaw, sizedKind, strategy)
        } else {
            OverflowChecker.IsTypecastOverflowForInt(raw, sizedKind, strategy)
        }
        if (result.isOverflow && strategy == OverflowStrategy.THROWING) {
            DispatchOrRaiseOverflow(opCode, opIndex)
            return None
        }
        return IntegerValueForTypeKind(targetKind, result.value, is32BitPointer)
    }

    // Mirrors C++ BCHIRInterpreter.cpp:841-855.
    private func CastOrRaiseExceptionForFloat(opCode: OpCode, value: InterpreterValue, targetKind: TypeKind,
        strategy: OverflowStrategy, opIndex: Int64): Option<InterpreterValue> {
        // Integer bounds apply after truncation toward zero, as in the native and Wasm backends.
        let raw = trunc(value.GetFloat())
        let sizedKind = SizedIntegerKind(targetKind, is32BitPointer)
        if (IsTypecastOverflowForFloat(raw, sizedKind)) {
            if (strategy == OverflowStrategy.SATURATING) {
                let saturated: Int64 = if (raw.isNaN()) {
                    0
                } else if (raw < 0.0) {
                    FloatCastMinInt(sizedKind)
                } else {
                    FloatCastMaxInt(sizedKind)
                }
                return IntegerValueForTypeKind(targetKind, saturated, is32BitPointer)
            }
            if (strategy == OverflowStrategy.WRAPPING) {
                let wrapped = FloatCastWrappingInt(raw, sizedKind)
                return IntegerValueForTypeKind(targetKind, wrapped, is32BitPointer)
            }
            DispatchOrRaiseOverflow(opCode, opIndex)
            return None
        }
        let converted = if (IsUnsignedIntegerTypeKind(targetKind)) {
            let unsignedValue = UInt64(raw)
            if (unsignedValue <= UInt64(Int64.Max)) {
                Int64(unsignedValue)
            } else {
                -1 - Int64(UInt64.Max - unsignedValue)
            }
        } else {
            Int64(raw)
        }
        return IntegerValueForTypeKind(targetKind, converted, is32BitPointer)
    }

    // Mirrors C++ BCHIRInterpreter.cpp:857-903.
    private func InterpretTypeCastForInt(opCode: OpCode, value: InterpreterValue, sourceKind: TypeKind,
        targetKind: TypeKind, strategy: OverflowStrategy, opIndex: Int64): Option<InterpreterValue> {
        if (IsIntegerTypeKind(targetKind) || targetKind == TypeKind.TYPE_RUNE) {
            return CastOrRaiseExceptionForInt(opCode, value, sourceKind, targetKind, strategy, opIndex)
        }
        if (IsFloatTypeKind(targetKind)) {
            return CastValueToTypeKind(value, sourceKind, targetKind, strategy, is32BitPointer)
        }
        FailWith(opIndex, "interpreter cannot perform integer typecast",
            BasicDiagKindRefactor.interp_cannot_interp_node, "InterpretTypeCastForInt")
        return None
    }

    // Mirrors C++ BCHIRInterpreter.cpp:905-950.
    private func InterpretTypeCastForFloat(opCode: OpCode, value: InterpreterValue, sourceKind: TypeKind,
        targetKind: TypeKind, strategy: OverflowStrategy, opIndex: Int64): Option<InterpreterValue> {
        if (IsIntegerTypeKind(targetKind)) {
            return CastOrRaiseExceptionForFloat(opCode, value, targetKind, strategy, opIndex)
        }
        if (IsFloatTypeKind(targetKind)) {
            return CastValueToTypeKind(value, sourceKind, targetKind, strategy, is32BitPointer)
        }
        FailWith(opIndex, "interpreter cannot perform float typecast",
            BasicDiagKindRefactor.interp_cannot_interp_node, "InterpretTypeCastForFloat")
        return None
    }

    // Mirrors C++ BCHIRInterpreter.cpp:952-1019.
    func InterpretTypeCast(opCode: OpCode, value: InterpreterValue, sourceKind: TypeKind,
        targetKind: TypeKind, strategy: OverflowStrategy, opIndex: Int64): Option<InterpreterValue> {
        if (sourceKind == TypeKind.TYPE_RUNE) {
            CJC_ASSERT(targetKind == TypeKind.TYPE_UINT32 || targetKind == TypeKind.TYPE_UINT64)
            return CastValueToTypeKind(value, sourceKind, targetKind, strategy, is32BitPointer)
        }
        if (IsIntegerTypeKind(sourceKind) || sourceKind == TypeKind.TYPE_BOOLEAN) {
            return InterpretTypeCastForInt(opCode, value, sourceKind, targetKind, strategy, opIndex)
        }
        if (IsFloatTypeKind(sourceKind)) {
            return InterpretTypeCastForFloat(opCode, value, sourceKind, targetKind, strategy, opIndex)
        }
        CJC_ABORT()
        return None
    }
}
