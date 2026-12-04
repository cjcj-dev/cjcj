package cjcj::utils

foreign {
    func strlen(str: CString): UIntNative
}

private struct SipState {
    var v0: UInt64
    var v1: UInt64
    var v2: UInt64
    var v3: UInt64

    init() {
        this.v0 = 0xdeadbeefu64 ^ 0x736f6d6570736575u64
        this.v1 = 0x12345678u64 ^ 0x646f72616e646f6du64
        this.v2 = 0xdeadbeefu64 ^ 0x6c7967656e657261u64
        this.v3 = 0x12345678u64 ^ 0x7465646279746573u64
    }

    @OverflowWrapping
    mut func round(): Unit {
        v0 += v1
        v1 = (v1 << 13u64) | (v1 >> 51u64)
        v1 ^= v0
        v0 = (v0 << 32u64) | (v0 >> 32u64)
        v2 += v3
        v3 = (v3 << 16u64) | (v3 >> 48u64)
        v3 ^= v2
        v0 += v3
        v3 = (v3 << 21u64) | (v3 >> 43u64)
        v3 ^= v0
        v2 += v1
        v1 = (v1 << 17u64) | (v1 >> 47u64)
        v1 ^= v2
        v2 = (v2 << 32u64) | (v2 >> 32u64)
    }

    @OverflowWrapping
    mut func compress(m: UInt64): Unit {
        v3 ^= m
        round()
        round()
        v0 ^= m
    }

    @OverflowWrapping
    mut func finish(): UInt64 {
        v2 ^= 0xffu64
        round()
        round()
        round()
        round()
        return v0 ^ v1 ^ v2 ^ v3
    }
}

public class SipHash {
    private static func SipHashWord(m: UInt64): UInt64 {
        var state = SipState()
        state.compress(m)
        return state.finish()
    }

    public static func GetHashValue(data: String): UInt64 {
        return GetHashValue(unsafe { data.rawData() })
    }

    public static func GetHashValue(bytes: Array<UInt8>): UInt64 {
        var state = SipState()
        let size = bytes.size
        var sizep: Int64 = 0
        while (sizep + 8 <= size) {
            let m = UInt64(bytes[sizep]) |
                (UInt64(bytes[sizep + 1]) << 8u64) |
                (UInt64(bytes[sizep + 2]) << 16u64) |
                (UInt64(bytes[sizep + 3]) << 24u64) |
                (UInt64(bytes[sizep + 4]) << 32u64) |
                (UInt64(bytes[sizep + 5]) << 40u64) |
                (UInt64(bytes[sizep + 6]) << 48u64) |
                (UInt64(bytes[sizep + 7]) << 56u64)
            state.compress(m)
            sizep += 8
        }
        let rem = size - sizep
        if (rem != 0) {
            var valueLeft = 0u64
            if (rem >= 7) {
                valueLeft |= UInt64(bytes[sizep + 6]) << 48u64
            }
            if (rem >= 6) {
                valueLeft |= UInt64(bytes[sizep + 5]) << 40u64
            }
            if (rem >= 5) {
                valueLeft |= UInt64(bytes[sizep + 4]) << 32u64
            }
            if (rem >= 4) {
                valueLeft |= UInt64(bytes[sizep + 3]) << 24u64
            }
            if (rem >= 3) {
                valueLeft |= UInt64(bytes[sizep + 2]) << 16u64
            }
            if (rem >= 2) {
                valueLeft |= UInt64(bytes[sizep + 1]) << 8u64
            }
            valueLeft |= UInt64(bytes[sizep])
            state.compress(valueLeft)
        }
        return state.finish()
    }

    public static func GetHashValue(data: CString): UInt64 {
        let length = Int64(unsafe { strlen(data) })
        return SipHash_2_4(data.getChars(), length)
    }

    public static func GetHashValue(data: Bool): UInt64 {
        return SipHashWord(if (data) { 1u64 } else { 0u64 })
    }

    public static func GetHashValue(data: UInt8): UInt64 {
        return SipHashWord(UInt64(data))
    }

    public static func GetHashValue(data: UInt16): UInt64 {
        return SipHashWord(UInt64(data))
    }

    public static func GetHashValue(data: UInt32): UInt64 {
        return SipHashWord(UInt64(data))
    }

    public static func GetHashValue(data: UInt64): UInt64 {
        return SipHashWord(data)
    }

    @OverflowWrapping
    public static func GetHashValue(data: Int8): UInt64 {
        return SipHashWord(UInt64(UInt8(data)))
    }

    @OverflowWrapping
    public static func GetHashValue(data: Int16): UInt64 {
        return SipHashWord(UInt64(UInt16(data)))
    }

    @OverflowWrapping
    public static func GetHashValue(data: Int32): UInt64 {
        return SipHashWord(UInt64(UInt32(data)))
    }

    @OverflowWrapping
    public static func GetHashValue(data: Int64): UInt64 {
        return SipHashWord(UInt64(data))
    }

    public static func GetHashValue(data: UIntNative): UInt64 {
        return SipHashWord(UInt64(data))
    }

    @OverflowWrapping
    public static func GetHashValue(data: IntNative): UInt64 {
        return SipHashWord(UInt64(UIntNative(data)))
    }

    public static func GetHashValue(data: Float32): UInt64 {
        return SipHashWord(UInt64(data.toBits()))
    }

    public static func GetHashValue(data: Float64): UInt64 {
        return SipHashWord(data.toBits())
    }

    private static func GetValueLeft(dataPointer: CPointer<UInt8>, sizeLeft: Int64): UInt64 {
        var valueLeft = 0u64
        if (sizeLeft <= 7) {
            if (sizeLeft >= 7) {
                valueLeft |= UInt64(unsafe { (dataPointer + 6).read() }) << 48u64
            }
            if (sizeLeft >= 6) {
                valueLeft |= UInt64(unsafe { (dataPointer + 5).read() }) << 40u64
            }
            if (sizeLeft >= 5) {
                valueLeft |= UInt64(unsafe { (dataPointer + 4).read() }) << 32u64
            }
            if (sizeLeft >= 4) {
                valueLeft |= UInt64(unsafe { (dataPointer + 3).read() }) << 24u64
            }
            if (sizeLeft >= 3) {
                valueLeft |= UInt64(unsafe { (dataPointer + 2).read() }) << 16u64
            }
            if (sizeLeft >= 2) {
                valueLeft |= UInt64(unsafe { (dataPointer + 1).read() }) << 8u64
            }
            if (sizeLeft >= 1) {
                valueLeft |= UInt64(unsafe { dataPointer.read() })
            }
        }
        return valueLeft
    }

    private static func SipHash_2_4(data: CPointer<UInt8>, size: Int64): UInt64 {
        var state = SipState()
        var sizep: Int64 = 0
        while (sizep + 8 <= size) {
            let m = unsafe { CPointer<UInt64>(data + sizep).read() }
            state.compress(m)
            sizep += 8
        }
        let rem = size - sizep
        if (rem != 0) {
            state.compress(GetValueLeft(unsafe { data + sizep }, rem))
        }
        return state.finish()
    }
}
