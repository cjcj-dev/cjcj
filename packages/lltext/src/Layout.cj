package cjcj::lltext

import std.collection.*

/*
 * The subset of llvm::DataLayout CodeGen queries. Pointer sizes come from the
 * layout string; scalar alignments use LLVM's defaults with its i64/i128/f64
 * overrides applied.
 */
public class LLLayout <: LLObj {
    private let ptrBytes: HashMap<UInt32, (UInt64, UInt64)> = HashMap<UInt32, (UInt64, UInt64)>()
    private let intAlign: HashMap<UInt32, UInt64> = HashMap<UInt32, UInt64>()

    public LLLayout(public let text: String) {
        ptrBytes[0] = (8, 8)
        intAlign[8] = 1
        intAlign[16] = 2
        intAlign[32] = 4
        intAlign[64] = 4 // LLVM's default ABI alignment for i64 is 32 bits
        for (part in text.split("-")) {
            let fields = part.split(":")
            if (fields.size < 3) {
                continue
            }
            let head = fields[0]
            if (head.startsWith("p")) {
                let space = if (head.size == 1) { 0u32 } else { UInt32(ParseNumber(head[1..])) }
                ptrBytes[space] = (ParseNumber(fields[1]) / 8, ParseNumber(fields[2]) / 8)
            }
        }
        for (part in text.split("-")) {
            let fields = part.split(":")
            if (fields.size >= 2 && fields[0].size > 1 && fields[0].startsWith("i") && fields[0] != "ni") {
                intAlign[UInt32(ParseNumber(fields[0][1..]))] = ParseNumber(fields[1]) / 8
            }
        }
    }

    private static func ParseNumber(text: String): UInt64 {
        var value = 0u64
        for (b in text) {
            if (b >= b'0' && b <= b'9') {
                value = value * 10 + UInt64(b - b'0')
            }
        }
        return value
    }

    public func PtrSize(space: UInt32): UInt64 {
        return (ptrBytes.get(space) ?? ptrBytes[0])[0]
    }

    public func SizeBits(ty: LLType): UInt64 {
        return match (ty.kind) {
            case 8 => UInt64(ty.bits)
            case 1 => 16u64
            case 2 => 32u64
            case 3 => 64u64
            case 12 => PtrSize(ty.bits) * 8
            case 11 => AllocSize(ty.elem.getOrThrow()) * ty.count * 8
            case 13 => SizeBits(ty.elem.getOrThrow()) * ty.count
            case 10 => StructLayout(ty)[1] * 8
            case _ => 0u64
        }
    }

    public func StoreSize(ty: LLType): UInt64 {
        return (SizeBits(ty) + 7) / 8
    }

    public func AllocSize(ty: LLType): UInt64 {
        return AlignTo(StoreSize(ty), Align(ty))
    }

    public static func AlignTo(value: UInt64, align: UInt64): UInt64 {
        return (value + align - 1) / align * align
    }

    public func Align(ty: LLType): UInt64 {
        return match (ty.kind) {
            case 8 => IntAlign(ty.bits)
            case 1 => 2u64
            case 2 => 4u64
            case 3 => 8u64
            case 12 => (ptrBytes.get(ty.bits) ?? ptrBytes[0])[1]
            case 11 => Align(ty.elem.getOrThrow())
            case 13 =>
                var a = 1u64
                while (a < StoreSize(ty)) {
                    a *= 2
                }
                a
            case 10 =>
                var a = 1u64
                if (!ty.packed) {
                    for (e in ty.elems) {
                        let ea = Align(e)
                        if (ea > a) {
                            a = ea
                        }
                    }
                }
                a
            case _ => 1u64
        }
    }

    // Aggregates prefer 8 bytes under LLVM's default a:0:64.
    public func PrefAlign(ty: LLType): UInt64 {
        let abi = Align(ty)
        return if (ty.kind == TK_STRUCT && !ty.packed && abi < 8) { 8 } else { abi }
    }

    private func IntAlign(bits: UInt32): UInt64 {
        var best: Option<UInt32> = None
        var widest = 0u32
        for ((width, _) in intAlign) {
            if (width >= bits && width < (best ?? 0xFFFFFFFFu32)) {
                best = Some(width)
            }
            if (width > widest) {
                widest = width
            }
        }
        return intAlign[best ?? widest]
    }

    // (field offsets, size including tail padding)
    public func StructLayout(ty: LLType): (Array<UInt64>, UInt64) {
        let offsets = Array<UInt64>(ty.elems.size, repeat: 0)
        var offset = 0u64
        for (i in 0..ty.elems.size) {
            if (!ty.packed) {
                offset = AlignTo(offset, Align(ty.elems[i]))
            }
            offsets[i] = offset
            offset += AllocSize(ty.elems[i])
        }
        return (offsets, if (ty.packed) { offset } else { AlignTo(offset, Align(ty)) })
    }

    public func ElementAt(ty: LLType, offset: UInt64): Int64 {
        let offsets = StructLayout(ty)[0]
        var found = 0
        for (i in 0..offsets.size) {
            if (offsets[i] <= offset) {
                found = i
            }
        }
        return found
    }
}
