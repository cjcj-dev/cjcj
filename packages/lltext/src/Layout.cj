package cjcj::lltext

import std.collection.*

// LLVM data layout gives separate ABI and preferred alignments, in bits.
// Keep both in bytes. Only ABI alignment participates in field placement.
private struct LLAlignment {
    let abi: UInt64
    let preferred: UInt64

    init(abi: UInt64, preferred: UInt64) {
        this.abi = abi
        this.preferred = preferred
    }
}

public class LLLayout <: LLObj {
    private let ptrBytes = HashMap<UInt32, (UInt64, LLAlignment)>()
    private let intAlign = HashMap<UInt32, LLAlignment>()
    private let floatAlign = HashMap<UInt64, LLAlignment>()
    private let vectorAlign = HashMap<UInt64, LLAlignment>()
    private var aggregate = LLAlignment(1, 8)

    public LLLayout(public let text: String) {
        ptrBytes[0] = (8, LLAlignment(8, 8))
        intAlign[8] = LLAlignment(1, 1)
        intAlign[16] = LLAlignment(2, 2)
        intAlign[32] = LLAlignment(4, 4)
        intAlign[64] = LLAlignment(4, 8)
        for (part in text.split("-")) {
            let fields = part.split(":")
            if (fields.size < 2) { continue }
            let head = fields[0]
            if (head.startsWith("p") && fields.size >= 3) {
                let space = if (head.size == 1) { 0u32 } else { UInt32(ParseNumber(head[1..])) }
                ptrBytes[space] = (ParseNumber(fields[1]) / 8, ParseAlignment(fields, 2))
            } else if (head == "a") {
                aggregate = ParseAlignment(fields, 1)
            } else if (head.startsWith("i")) {
                intAlign[UInt32(ParseNumber(head[1..]))] = ParseAlignment(fields, 1)
            } else if (head.startsWith("f")) {
                floatAlign[ParseNumber(head[1..])] = ParseAlignment(fields, 1)
            } else if (head.startsWith("v")) {
                vectorAlign[ParseNumber(head[1..])] = ParseAlignment(fields, 1)
            }
        }
    }

    private static func ParseAlignment(fields: Array<String>, index: Int64): LLAlignment {
        // a:0 means the aggregate adds no ABI alignment requirement.
        let abi = max(1u64, ParseNumber(fields[index]) / 8)
        let preferred = if (fields.size > index + 1) { ParseNumber(fields[index + 1]) / 8 } else { abi }
        return LLAlignment(abi, max(abi, preferred))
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

    public func Align(ty: LLType): UInt64 { Alignment(ty).abi }

    public func PrefAlign(ty: LLType): UInt64 { Alignment(ty).preferred }

    private func Alignment(ty: LLType): LLAlignment {
        return match (ty.kind) {
            case 8 => IntAlign(ty.bits)
            case 1 | 2 | 3 =>
                let bytes = StoreSize(ty)
                floatAlign.get(SizeBits(ty)) ?? LLAlignment(bytes, bytes)
            case 12 => (ptrBytes.get(ty.bits) ?? ptrBytes[0])[1]
            case 11 => Alignment(ty.elem.getOrThrow())
            case 13 =>
                if (let Some(explicitAlign) <- vectorAlign.get(SizeBits(ty))) { return explicitAlign }
                var a = 1u64
                let bytes = StoreSize(ty)
                while (a < bytes) { a *= 2 }
                LLAlignment(a, a)
            case 10 =>
                let fields = FieldAlignment(ty)
                LLAlignment(if (ty.packed) { 1u64 } else { max(fields, aggregate.abi) },
                    max(fields, aggregate.preferred))
            case _ => LLAlignment(1, 1)
        }
    }

    private func FieldAlignment(ty: LLType): UInt64 {
        var a = 1u64
        if (!ty.packed) {
            for (e in ty.elems) { a = max(a, Align(e)) }
        }
        return a
    }

    private func IntAlign(bits: UInt32): LLAlignment {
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
        return (offsets, AlignTo(offset, FieldAlignment(ty)))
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
