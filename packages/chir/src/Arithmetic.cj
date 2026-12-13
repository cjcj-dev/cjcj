package cjcj::chir

public let B64: UInt64 = 64u64

public func SignExtend64(val: UInt64): Int64 {
    return SignExtend64(val, B64)
}

public func SignExtend64(val: UInt64, srcWidth: UInt64): Int64 {
    if (srcWidth == 0u64 || srcWidth > B64) {
        throw IllegalArgumentException("source width must be in 1..64")
    }
    let width = Int64(srcWidth)
    let mask = BitMaskForWidth(width)
    let truncated = val & mask
    let signBit = 1u64 << (srcWidth - 1u64)
    if ((truncated & signBit) == 0u64) {
        return Int64(truncated)
    }
    if (srcWidth == B64 && truncated == 0x8000000000000000u64) {
        return Int64.Min
    }
    let magnitude = ((truncated ^ mask) + 1u64) & mask
    return -Int64(magnitude)
}

private func CheckBitWidth(width: Int64): Unit {
    if (width <= 0 || width > 64) {
        throw IllegalArgumentException("bit width must be in 1..64")
    }
}

private func BitMaskForWidth(width: Int64): UInt64 {
    CheckBitWidth(width)
    if (width == 64) {
        return UInt64.Max
    }
    return (1u64 << UInt64(width)) - 1u64
}

public func BCHIRCellFromUInt64(value: UInt64): Int64 {
    if (value <= UInt64(Int64.Max)) {
        return Int64(value)
    }
    return -Int64(UInt64.Max - value) - 1
}

public func BCHIRUInt64FromCell(value: Int64): UInt64 {
    // Avoid checked signed-to-unsigned conversion and negating Int64.Min.
    return if (value >= 0) { UInt64(value) } else { UInt64.Max - UInt64(-(value + 1)) }
}
