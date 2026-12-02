package cjcj::ast

import std.sync.AtomicInt64

public struct TyId <: Hashable & Equatable<TyId> {
    public static let INVALID = TyId(0xFFFF_FFFFu32)
    public let raw: UInt32

    public init(raw: UInt32) {
        this.raw = raw
    }

    public func hashCode(): Int64 { return Int64(raw) }
    public operator func ==(other: TyId): Bool { return raw == other.raw }
    public operator func !=(other: TyId): Bool { return raw != other.raw }
}

public struct TySlot {
    public static const C_FUNCTION: UInt16 = 1
    public static const CLOSURE: UInt16 = 2
    public static const VARIADIC: UInt16 = 4
    public static const NO_CAST: UInt16 = 8
    public static const CLASS_THIS: UInt16 = 16
    public static const REF_ENUM: UInt16 = 32
    public static const EXTERNAL: UInt16 = 64

    public let kind: UInt8
    public let flags: UInt16
    public let returnTyId: UInt32
    public let argStart: UInt32
    public let argLen: UInt32
    public let modeStart: UInt32
    public let modeLen: UInt32
    public let payload: UInt64

    public init(kind: UInt8, flags!: UInt16 = 0, returnTyId!: UInt32 = TyId.INVALID.raw,
        argStart!: UInt32 = 0, argLen!: UInt32 = 0, modeStart!: UInt32 = 0, modeLen!: UInt32 = 0,
        payload!: UInt64 = 0) {
        this.kind = kind
        this.flags = flags
        this.returnTyId = returnTyId
        this.argStart = argStart
        this.argLen = argLen
        this.modeStart = modeStart
        this.modeLen = modeLen
        this.payload = payload
    }
}

// The canonical store holds its mutex across lookup, append and publication.
// The built-in prefix is immutable and shared by all stores. Other IDs belong
// to one store generation and may be reused when that generation is cleared.
public class TyArena {
    private static let nextOwner = AtomicInt64(1)
    private static let builtins = InitBuiltins()
    private static let builtinSlots = Array<TySlot>(builtins.size, { i =>
        let kind = builtins[i].kindIndex
        TySlot(kind, payload: UInt64(kind))
    })

    public let owner = nextOwner.fetchAdd(1)
    private var slots: Array<TySlot> = []
    private var argPool: Array<UInt32> = []
    private var modePool: Array<UInt8> = []
    private var slotCount: Int64 = 0
    private var argCount: Int64 = 0
    private var modeCount: Int64 = 0

    private static func InitBuiltins(): Array<Ty> {
        let values: Array<Ty> = [
            InvalidTy(),
            PrimitiveTy(TypeKind.TYPE_UNIT),
            PrimitiveTy(TypeKind.TYPE_INT8),
            PrimitiveTy(TypeKind.TYPE_INT16),
            PrimitiveTy(TypeKind.TYPE_INT32),
            PrimitiveTy(TypeKind.TYPE_INT64),
            PrimitiveTy(TypeKind.TYPE_INT_NATIVE),
            PrimitiveTy(TypeKind.TYPE_IDEAL_INT),
            PrimitiveTy(TypeKind.TYPE_UINT8),
            PrimitiveTy(TypeKind.TYPE_UINT16),
            PrimitiveTy(TypeKind.TYPE_UINT32),
            PrimitiveTy(TypeKind.TYPE_UINT64),
            PrimitiveTy(TypeKind.TYPE_UINT_NATIVE),
            PrimitiveTy(TypeKind.TYPE_FLOAT16),
            PrimitiveTy(TypeKind.TYPE_FLOAT32),
            PrimitiveTy(TypeKind.TYPE_FLOAT64),
            PrimitiveTy(TypeKind.TYPE_IDEAL_FLOAT),
            PrimitiveTy(TypeKind.TYPE_RUNE),
            NothingTy(),
            PrimitiveTy(TypeKind.TYPE_BOOLEAN),
            AnyTy(), QuestTy(), CStringTy(), InitialTy()
        ]
        for (i in 0..values.size) {
            values[i].AttachArenaId(0, TyId(UInt32(i)))
        }
        return values
    }

    public static func Builtin(kind: TypeKind): Ty {
        let index = match (kind) {
            case TypeKind.TYPE_ANY => 20
            case TypeKind.TYPE_QUEST => 21
            case TypeKind.TYPE_CSTRING => 22
            case TypeKind.TYPE_INITIAL => 23
            case _ =>
                let primitive = TypeKindIndex(kind)
                if (primitive > TypeKindIndex(TypeKind.TYPE_BOOLEAN)) {
                    throw IllegalArgumentException("type kind has no built-in singleton")
                }
                primitive
        }
        return builtins[index]
    }

    public static func Primitive(index: Int64): Ty {
        return builtins[index + 1]
    }

    public static func BuiltinCount(): Int64 { return builtins.size }

    public func IdOf(ty: Ty): TyId {
        return ty.ArenaId(owner)
    }

    // Cache probes need only the published owner, even while the store replaces its arena.
    public static func OwnsId(owner: Int64, ty: Ty): Bool {
        return ty.ArenaId(owner) != TyId.INVALID
    }

    public func Attach(ty: Ty, id: TyId): Unit {
        ty.AttachArenaId(owner, id)
    }

    public func Append(header: TySlot, argLen!: Int64 = 0, modeLen!: Int64 = 0): TyId {
        let raw = TyArena.BuiltinCount() + slotCount
        let maxCount = Int64(TyId.INVALID.raw)
        if (raw >= maxCount || argLen < 0 || argLen > maxCount - argCount ||
            modeLen < 0 || modeLen > maxCount - modeCount) {
            throw IllegalStateException("type arena capacity exceeded")
        }
        let slot = TySlot(header.kind, flags: header.flags, returnTyId: header.returnTyId,
            argStart: UInt32(argCount), argLen: UInt32(argLen), modeStart: UInt32(modeCount),
            modeLen: UInt32(modeLen), payload: header.payload)
        let argEnd = argCount + argLen
        let modeEnd = modeCount + modeLen
        slots = Grow(slots, slotCount, slotCount + 1, slot)
        argPool = Grow(argPool, argCount, argEnd, 0u32)
        modePool = Grow(modePool, modeCount, modeEnd, 0u8)
        slots[slotCount] = slot
        slotCount++
        argCount = argEnd
        modeCount = modeEnd
        return TyId(UInt32(raw))
    }

    public func Get(id: TyId): TySlot {
        let raw = Int64(id.raw)
        if (raw < TyArena.BuiltinCount()) { return builtinSlots[raw] }
        let index = raw - TyArena.BuiltinCount()
        if (index >= slotCount) { throw IndexOutOfBoundsException("unknown type ID") }
        return slots[index]
    }

    public func Argument(slot: TySlot, index: Int64): TyId {
        return TyId(argPool[PoolIndex(slot.argStart, slot.argLen, index)])
    }

    public func SetArgument(slot: TySlot, index: Int64, id: TyId): Unit {
        argPool[PoolIndex(slot.argStart, slot.argLen, index)] = id.raw
    }

    public func Mode(slot: TySlot, index: Int64): UInt8 {
        return modePool[PoolIndex(slot.modeStart, slot.modeLen, index)]
    }

    public func SetMode(slot: TySlot, index: Int64, mode: UInt8): Unit {
        modePool[PoolIndex(slot.modeStart, slot.modeLen, index)] = mode
    }

    private static func PoolIndex(start: UInt32, count: UInt32, index: Int64): Int64 {
        if (index < 0 || index >= Int64(count)) { throw IndexOutOfBoundsException("type arena slice index") }
        return Int64(start) + index
    }

    private static func Grow<T>(values: Array<T>, used: Int64, required: Int64, fill: T): Array<T> {
        if (required <= values.size) { return values }
        let capacity = min(Int64(TyId.INVALID.raw), max(required, max(16, values.size + values.size / 2)))
        let expanded = Array<T>(capacity, repeat: fill)
        values.copyTo(expanded, 0, 0, used)
        return expanded
    }
}
