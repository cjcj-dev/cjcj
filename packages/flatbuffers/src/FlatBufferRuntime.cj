package cjcj::flatbuffers

import std.core.Box as CoreBox
import cjcj::utils.CJC_ASSERT

// Callers must prove that the entire scalar fits in the array view. Byte
// loads and explicit little-endian assembly work at any alignment.
extend Array<UInt8> {
    @OverflowWrapping
    unsafe func ReadU16Unchecked(pos: Int64): UInt16 {
        return UInt16(this[pos]) | (UInt16(this[pos + 1]) << 8)
    }

    @OverflowWrapping
    unsafe func ReadU32Unchecked(pos: Int64): UInt32 {
        return UInt32(this[pos]) | (UInt32(this[pos + 1]) << 8) |
            (UInt32(this[pos + 2]) << 16) | (UInt32(this[pos + 3]) << 24)
    }

    @OverflowWrapping
    unsafe func ReadU64Unchecked(pos: Int64): UInt64 {
        return UInt64(this.ReadU32Unchecked(pos)) | (UInt64(this.ReadU32Unchecked(pos + 4)) << 32)
    }
}

@OverflowWrapping
private func CheckScalarBounds(data: Array<UInt8>, pos: Int64, width: Int64): Unit {
    if (pos < 0 || pos > data.size - width) {
        // Report the first invalid index, as the bytewise array reads did.
        let index = if (pos < 0 || pos >= data.size) { pos } else { data.size }
        throw IndexOutOfBoundsException("Index out of bounds: index is '${index}', but array size is '${data.size}'.")
    }
}

// flatbuffers/base.h:416-422. FlatBuffers wire data and the supported
// Linux x86_64 target are both little-endian.
public func EndianScalar<T>(t: T): T {
    return t
}

// flatbuffers/base.h:424-429. A C++ byte pointer is represented by the byte
// array plus its element offset.
@OverflowWrapping
public func ReadScalar<T>(data: Array<UInt8>, pos: Int64): T {
    if (UInt8(0) is T) {
        return EndianScalar<T>((data[pos] as T).getOrThrow())
    } else if (Int8(0) is T) {
        return EndianScalar<T>((Int8(data[pos]) as T).getOrThrow())
    } else if (false is T) {
        return EndianScalar<T>(((data[pos] != 0u8) as T).getOrThrow())
    } else if (UInt16(0) is T || Int16(0) is T || Float16(0.0) is T) {
        let value = ReadScalar(data, pos, 0u16)
        if (UInt16(0) is T) {
            return EndianScalar<T>((value as T).getOrThrow())
        } else if (Int16(0) is T) {
            return EndianScalar<T>((Int16(value) as T).getOrThrow())
        }
        return EndianScalar<T>((Float16.fromBits(value) as T).getOrThrow())
    } else if (UInt32(0) is T || Int32(0) is T || Float32(0.0) is T || Rune(0) is T) {
        let value = ReadScalar(data, pos, 0u32)
        if (UInt32(0) is T) {
            return EndianScalar<T>((value as T).getOrThrow())
        } else if (Int32(0) is T) {
            return EndianScalar<T>((Int32(value) as T).getOrThrow())
        } else if (Float32(0.0) is T) {
            return EndianScalar<T>((Float32.fromBits(value) as T).getOrThrow())
        }
        return EndianScalar<T>((Rune(value) as T).getOrThrow())
    } else if (UInt64(0) is T || Int64(0) is T || Float64(0.0) is T) {
        let value = ReadScalar(data, pos, 0u64)
        if (UInt64(0) is T) {
            return EndianScalar<T>((value as T).getOrThrow())
        } else if (Int64(0) is T) {
            return EndianScalar<T>((Int64(value) as T).getOrThrow())
        }
        return EndianScalar<T>((Float64.fromBits(value) as T).getOrThrow())
    }
    CJC_ASSERT(false)
    return (UInt8(0) as T).getOrThrow()
}

// flatbuffers/base.h:416-429. These overloads are the Cangjie spelling of
// ReadScalar<T> template instantiations: the third argument selects T at
// compile time and the generated bindings never enter the generic fallback.
public func ReadScalar(data: Array<UInt8>, pos: Int64, _: UInt8): UInt8 {
    return data[pos]
}

@OverflowWrapping
public func ReadScalar(data: Array<UInt8>, pos: Int64, _: Int8): Int8 {
    return Int8(data[pos])
}

public func ReadScalar(data: Array<UInt8>, pos: Int64, _: Bool): Bool {
    return data[pos] != 0u8
}

public func ReadScalar(data: Array<UInt8>, pos: Int64, _: UInt16): UInt16 {
    CheckScalarBounds(data, pos, 2)
    return unsafe { data.ReadU16Unchecked(pos) }
}

@OverflowWrapping
public func ReadScalar(data: Array<UInt8>, pos: Int64, _: Int16): Int16 {
    return Int16(ReadScalar(data, pos, 0u16))
}

public func ReadScalar(data: Array<UInt8>, pos: Int64, _: Float16): Float16 {
    return Float16.fromBits(ReadScalar(data, pos, 0u16))
}

public func ReadScalar(data: Array<UInt8>, pos: Int64, _: UInt32): UInt32 {
    CheckScalarBounds(data, pos, 4)
    return unsafe { data.ReadU32Unchecked(pos) }
}

@OverflowWrapping
public func ReadScalar(data: Array<UInt8>, pos: Int64, _: Int32): Int32 {
    return Int32(ReadScalar(data, pos, 0u32))
}

public func ReadScalar(data: Array<UInt8>, pos: Int64, _: Float32): Float32 {
    return Float32.fromBits(ReadScalar(data, pos, 0u32))
}

@OverflowWrapping
public func ReadScalar(data: Array<UInt8>, pos: Int64, _: Rune): Rune {
    return Rune(ReadScalar(data, pos, 0u32))
}

public func ReadScalar(data: Array<UInt8>, pos: Int64, _: UInt64): UInt64 {
    CheckScalarBounds(data, pos, 8)
    return unsafe { data.ReadU64Unchecked(pos) }
}

@OverflowWrapping
public func ReadScalar(data: Array<UInt8>, pos: Int64, _: Int64): Int64 {
    return Int64(ReadScalar(data, pos, 0u64))
}

public func ReadScalar(data: Array<UInt8>, pos: Int64, _: Float64): Float64 {
    return Float64.fromBits(ReadScalar(data, pos, 0u64))
}

// flatbuffers/buffer.h:28-37. Offset<T> is the four-byte uoffset_t wrapper
// used to select IndirectHelper's vector-of-offsets read specialization.
public struct Offset<T> {
    public let o: UInt32

    public init() {
        o = 0u32
    }

    public init(o: UInt32) {
        this.o = o
    }

    public func Union(): Offset<Any> {
        return Offset<Any>(o)
    }

    public func IsNull(): Bool {
        return o == 0u32
    }
}

// flatbuffers/buffer.h:93-135. C++ template return_type is T for scalar
// elements and const T* for Offset<T>; Any carries that type-dependent return
// in Cangjie, with byte-array positions representing C++ byte pointers.
public class IndirectHelper<T> {
    private static func acceptsScalar(sample: Any): Bool {
        return sample is T
    }

    private static func scalarStride(): Option<Int64> {
        if (acceptsScalar(UInt8(0)) || acceptsScalar(Int8(0)) || acceptsScalar(false)) {
            return Some(1)
        }
        if (acceptsScalar(UInt16(0)) || acceptsScalar(Int16(0)) || acceptsScalar(Float16(0.0))) {
            return Some(2)
        }
        if (acceptsScalar(UInt32(0)) || acceptsScalar(Int32(0)) || acceptsScalar(Float32(0.0)) || acceptsScalar(Rune(0))) {
            return Some(4)
        }
        if (acceptsScalar(UInt64(0)) || acceptsScalar(Int64(0)) || acceptsScalar(Float64(0.0))) {
            return Some(8)
        }
        return None
    }

    public static func element_stride(): Int64 {
        return scalarStride() ?? 4
    }

    public static func Read(data: Array<UInt8>, p: Int64, i: UInt32): Any {
        if (let Some(width) <- scalarStride()) {
            return ReadScalar<T>(data, p + Int64(i) * width)
        }
        let elementPos = p + Int64(i) * 4
        return elementPos + Int64(ReadScalar(data, elementPos, 0u32))
    }
}

// flatbuffers/table.h:27-74. The C++ data_ pointer is represented by data and
// pos; nullable result pointers are represented by Option<Int64> offsets into
// the same byte array.
public struct TableView {
    public TableView(public let data: Array<UInt8>, public let pos: Int64) {}

    public func GetVTable(): Int64 {
        return pos - Int64(ReadScalar(data, pos, 0i32))
    }

    public func GetOptionalFieldOffset(field: UInt16): UInt16 {
        let vtable = GetVTable()
        let vtsize = ReadScalar(data, vtable, 0u16)
        return if (field < vtsize) { ReadScalar(data, vtable + Int64(field), 0u16) } else { 0u16 }
    }

    public func GetField<T>(field: UInt16, defaultval: T): T {
        let fieldOffset = GetOptionalFieldOffset(field)
        return if (fieldOffset != 0u16) {
            ReadScalar<T>(data, pos + Int64(fieldOffset))
        } else {
            defaultval
        }
    }

    public func GetField(field: UInt16, defaultval: UInt8): UInt8 {
        let fieldOffset = GetOptionalFieldOffset(field)
        return if (fieldOffset != 0u16) { ReadScalar(data, pos + Int64(fieldOffset), defaultval) } else { defaultval }
    }

    public func GetField(field: UInt16, defaultval: Int8): Int8 {
        let fieldOffset = GetOptionalFieldOffset(field)
        return if (fieldOffset != 0u16) { ReadScalar(data, pos + Int64(fieldOffset), defaultval) } else { defaultval }
    }

    public func GetField(field: UInt16, defaultval: Bool): Bool {
        let fieldOffset = GetOptionalFieldOffset(field)
        return if (fieldOffset != 0u16) { ReadScalar(data, pos + Int64(fieldOffset), defaultval) } else { defaultval }
    }

    public func GetField(field: UInt16, defaultval: UInt16): UInt16 {
        let fieldOffset = GetOptionalFieldOffset(field)
        return if (fieldOffset != 0u16) { ReadScalar(data, pos + Int64(fieldOffset), defaultval) } else { defaultval }
    }

    public func GetField(field: UInt16, defaultval: Int16): Int16 {
        let fieldOffset = GetOptionalFieldOffset(field)
        return if (fieldOffset != 0u16) { ReadScalar(data, pos + Int64(fieldOffset), defaultval) } else { defaultval }
    }

    public func GetField(field: UInt16, defaultval: Float16): Float16 {
        let fieldOffset = GetOptionalFieldOffset(field)
        return if (fieldOffset != 0u16) { ReadScalar(data, pos + Int64(fieldOffset), defaultval) } else { defaultval }
    }

    public func GetField(field: UInt16, defaultval: UInt32): UInt32 {
        let fieldOffset = GetOptionalFieldOffset(field)
        return if (fieldOffset != 0u16) { ReadScalar(data, pos + Int64(fieldOffset), defaultval) } else { defaultval }
    }

    public func GetField(field: UInt16, defaultval: Int32): Int32 {
        let fieldOffset = GetOptionalFieldOffset(field)
        return if (fieldOffset != 0u16) { ReadScalar(data, pos + Int64(fieldOffset), defaultval) } else { defaultval }
    }

    public func GetField(field: UInt16, defaultval: Float32): Float32 {
        let fieldOffset = GetOptionalFieldOffset(field)
        return if (fieldOffset != 0u16) { ReadScalar(data, pos + Int64(fieldOffset), defaultval) } else { defaultval }
    }

    public func GetField(field: UInt16, defaultval: Rune): Rune {
        let fieldOffset = GetOptionalFieldOffset(field)
        return if (fieldOffset != 0u16) { ReadScalar(data, pos + Int64(fieldOffset), defaultval) } else { defaultval }
    }

    public func GetField(field: UInt16, defaultval: UInt64): UInt64 {
        let fieldOffset = GetOptionalFieldOffset(field)
        return if (fieldOffset != 0u16) { ReadScalar(data, pos + Int64(fieldOffset), defaultval) } else { defaultval }
    }

    public func GetField(field: UInt16, defaultval: Int64): Int64 {
        let fieldOffset = GetOptionalFieldOffset(field)
        return if (fieldOffset != 0u16) { ReadScalar(data, pos + Int64(fieldOffset), defaultval) } else { defaultval }
    }

    public func GetField(field: UInt16, defaultval: Float64): Float64 {
        let fieldOffset = GetOptionalFieldOffset(field)
        return if (fieldOffset != 0u16) { ReadScalar(data, pos + Int64(fieldOffset), defaultval) } else { defaultval }
    }

    public func GetPointer(field: UInt16): Option<Int64> {
        let fieldOffset = GetOptionalFieldOffset(field)
        let pointerPos = pos + Int64(fieldOffset)
        return if (fieldOffset != 0u16) {
            Some(pointerPos + Int64(ReadScalar(data, pointerPos, 0u32)))
        } else {
            None
        }
    }

    public func GetStruct(field: UInt16): Option<Int64> {
        let fieldOffset = GetOptionalFieldOffset(field)
        let pointerPos = pos + Int64(fieldOffset)
        return if (fieldOffset != 0u16) { Some(pointerPos) } else { None }
    }
}

// Generated bindings inherit Table and initialize it with super(data, pos).
// Keep their view inline and forward the typed reads without boxing scalars.
public open class Table {
    private let view: TableView

    protected init(data: Array<UInt8>, pos: Int64) {
        view = TableView(data, pos)
    }

    protected prop data: Array<UInt8> { get() { view.data } }
    protected prop pos: Int64 { get() { view.pos } }

    public func GetVTable(): Int64 { return view.GetVTable() }
    public func GetOptionalFieldOffset(field: UInt16): UInt16 { return view.GetOptionalFieldOffset(field) }
    public func GetPointer(field: UInt16): Option<Int64> { return view.GetPointer(field) }
    public func GetStruct(field: UInt16): Option<Int64> { return view.GetStruct(field) }

    public func GetField<T>(field: UInt16, defaultval: T): T { return view.GetField<T>(field, defaultval) }
    public func GetField(field: UInt16, value: UInt8): UInt8 { return view.GetField(field, value) }
    public func GetField(field: UInt16, value: Int8): Int8 { return view.GetField(field, value) }
    public func GetField(field: UInt16, value: Bool): Bool { return view.GetField(field, value) }
    public func GetField(field: UInt16, value: UInt16): UInt16 { return view.GetField(field, value) }
    public func GetField(field: UInt16, value: Int16): Int16 { return view.GetField(field, value) }
    public func GetField(field: UInt16, value: Float16): Float16 { return view.GetField(field, value) }
    public func GetField(field: UInt16, value: UInt32): UInt32 { return view.GetField(field, value) }
    public func GetField(field: UInt16, value: Int32): Int32 { return view.GetField(field, value) }
    public func GetField(field: UInt16, value: Float32): Float32 { return view.GetField(field, value) }
    public func GetField(field: UInt16, value: Rune): Rune { return view.GetField(field, value) }
    public func GetField(field: UInt16, value: UInt64): UInt64 { return view.GetField(field, value) }
    public func GetField(field: UInt16, value: Int64): Int64 { return view.GetField(field, value) }
    public func GetField(field: UInt16, value: Float64): Float64 { return view.GetField(field, value) }

    public func VerifyTableStart(verifier: VerifierTemplate): Bool {
        return view.VerifyTableStart(verifier)
    }

    public func VerifyField<T>(verifier: VerifierTemplate, field: UInt16, align: Int64): Bool {
        return view.VerifyField<T>(verifier, field, align)
    }

    public func VerifyFieldRequired<T>(verifier: VerifierTemplate, field: UInt16, align: Int64): Bool {
        return view.VerifyFieldRequired<T>(verifier, field, align)
    }

    public func VerifyOffset(verifier: VerifierTemplate, field: UInt16): Bool {
        return view.VerifyOffset(verifier, field)
    }

    public func VerifyOffsetRequired(verifier: VerifierTemplate, field: UInt16): Bool {
        return view.VerifyOffsetRequired(verifier, field)
    }

    public func VerifyStructField(verifier: VerifierTemplate, field: UInt16, structSize: Int64, align: Int64): Bool {
        return view.VerifyStructField(verifier, field, structSize, align)
    }
}

// flatbuffers/vector.h:158-195,269-278. The C++ length_ address is represented
// by pos; Data() is the first byte after its four-byte uoffset_t length.
public struct Vector<T> {
    public Vector(public let data: Array<UInt8>, public let pos: Int64) {}

    public func size(): UInt32 {
        return EndianScalar(ReadScalar(data, pos, 0u32))
    }

    public func Get(i: UInt32): Any {
        CJC_ASSERT(i < size())
        return IndirectHelper<T>.Read(data, Data(), i)
    }

    // Offsets are relative to their own slot, not the vector header.
    public func GetOffset(i: UInt32): Int64 {
        CJC_ASSERT(i < size())
        let elementPos = Data() + Int64(i) * 4
        return elementPos + Int64(ReadScalar(data, elementPos, 0u32))
    }

    public func GetUInt8(i: UInt32): UInt8 { return Get(i, 0u8) }
    public func GetInt32(i: UInt32): Int32 { return Get(i, 0i32) }
    public func GetUInt32(i: UInt32): UInt32 { return Get(i, 0u32) }
    public func GetUInt64(i: UInt32): UInt64 { return Get(i, 0u64) }

    public func Get(i: UInt32, defaultval: UInt8): UInt8 {
        CJC_ASSERT(i < size())
        return ReadScalar(data, Data() + Int64(i), defaultval)
    }

    public func Get(i: UInt32, defaultval: Int8): Int8 {
        CJC_ASSERT(i < size())
        return ReadScalar(data, Data() + Int64(i), defaultval)
    }

    public func Get(i: UInt32, defaultval: Bool): Bool {
        CJC_ASSERT(i < size())
        return ReadScalar(data, Data() + Int64(i), defaultval)
    }

    public func Get(i: UInt32, defaultval: UInt16): UInt16 {
        CJC_ASSERT(i < size())
        return ReadScalar(data, Data() + Int64(i) * 2, defaultval)
    }

    public func Get(i: UInt32, defaultval: Int16): Int16 {
        CJC_ASSERT(i < size())
        return ReadScalar(data, Data() + Int64(i) * 2, defaultval)
    }

    public func Get(i: UInt32, defaultval: Float16): Float16 {
        CJC_ASSERT(i < size())
        return ReadScalar(data, Data() + Int64(i) * 2, defaultval)
    }

    public func Get(i: UInt32, defaultval: UInt32): UInt32 {
        CJC_ASSERT(i < size())
        return ReadScalar(data, Data() + Int64(i) * 4, defaultval)
    }

    public func Get(i: UInt32, defaultval: Int32): Int32 {
        CJC_ASSERT(i < size())
        return ReadScalar(data, Data() + Int64(i) * 4, defaultval)
    }

    public func Get(i: UInt32, defaultval: Float32): Float32 {
        CJC_ASSERT(i < size())
        return ReadScalar(data, Data() + Int64(i) * 4, defaultval)
    }

    public func Get(i: UInt32, defaultval: Rune): Rune {
        CJC_ASSERT(i < size())
        return ReadScalar(data, Data() + Int64(i) * 4, defaultval)
    }

    public func Get(i: UInt32, defaultval: UInt64): UInt64 {
        CJC_ASSERT(i < size())
        return ReadScalar(data, Data() + Int64(i) * 8, defaultval)
    }

    public func Get(i: UInt32, defaultval: Int64): Int64 {
        CJC_ASSERT(i < size())
        return ReadScalar(data, Data() + Int64(i) * 8, defaultval)
    }

    public func Get(i: UInt32, defaultval: Float64): Float64 {
        CJC_ASSERT(i < size())
        return ReadScalar(data, Data() + Int64(i) * 8, defaultval)
    }

    public func Data(): Int64 {
        return pos + 4
    }
}

// A FlatBuffers string is a byte vector whose length excludes the terminator.
public type FlatBufferString = Vector<UInt8>

extend Vector<UInt8> {
    public func str(): String {
        return String.fromUtf8(data[Data()..Data() + Int64(size())])
    }
}

// flatbuffers/verifier.h:29-42. The namespace-qualified nested type
// VerifierTemplate::Options is flattened for Cangjie.
public struct VerifierOptions {
    public var maxDepth: UInt32 = 64u32
    public var maxTables: UInt32 = 1000000u32
    public var checkAlignment: Bool = true
    public var checkNestedFlatbuffers: Bool = true
    public var maxSize: Int64 = Int64(Int32.Max)

    public init() {}
}

// flatbuffers/verifier.h:26-360. C++ byte pointers are byte-array positions;
// the verifyRoot/verifyTable closures are the Cangjie form of T::Verify static
// template dispatch and will be supplied by generated table bindings.
public class VerifierTemplate {
    private let data: Array<UInt8>
    private let size_: Int64
    private let opts: VerifierOptions
    private let trackVerifierBufferSize: Bool
    private var upperBound: Int64 = 0
    private var depth: UInt32 = 0u32
    private var numTables: UInt32 = 0u32

    public init(data: Array<UInt8>, opts!: VerifierOptions = VerifierOptions(),
        trackVerifierBufferSize!: Bool = false) {
        this.data = data
        this.size_ = data.size
        this.opts = opts
        this.trackVerifierBufferSize = trackVerifierBufferSize
        CJC_ASSERT(size_ < opts.maxSize)
    }

    public func Check(ok: Bool): Bool {
        // FLATBUFFERS_DEBUG_VERIFICATION_FAILURE is not enabled for the
        // self-host target, matching verifier.h:65-69's compiled-out branch.
        if (trackVerifierBufferSize && !ok) {
            upperBound = 0
        }
        return ok
    }

    public func Verify(elem: Int64, elemLen: Int64): Bool {
        if (trackVerifierBufferSize) {
            let bound = elem + elemLen
            if (upperBound < bound) {
                upperBound = bound
            }
        }
        // Match flatbuffers/verifier.h:86. A field must be shorter than the
        // buffer, though a field starting after byte zero may end at size_.
        // The nonnegative checks preserve the C++ size_t domain in Int64.
        return Check(elem >= 0 && elemLen >= 0 && elemLen < size_ && elem <= size_ - elemLen)
    }

    public func VerifyAlignment(elem: Int64, align: Int64): Bool {
        return Check((elem & (align - 1)) == 0 || !opts.checkAlignment)
    }

    public func Verify<T>(elem: Int64): Bool {
        var scalarSize: Int64 = 0
        if (UInt8(0) is T || Int8(0) is T || false is T) {
            scalarSize = 1
        } else if (UInt16(0) is T || Int16(0) is T || Float16(0.0) is T) {
            scalarSize = 2
        } else if (UInt32(0) is T || Int32(0) is T || Float32(0.0) is T || Rune(0) is T) {
            scalarSize = 4
        } else if (UInt64(0) is T || Int64(0) is T || Float64(0.0) is T) {
            scalarSize = 8
        } else {
            CJC_ASSERT(false)
        }
        return VerifyAlignment(elem, scalarSize) && Verify(elem, scalarSize)
    }

    public func VerifyFromPointer(pos: Int64, len: Int64): Bool {
        return Verify(pos, len)
    }

    public func VerifyFieldStruct(base: Int64, elemOff: UInt16, elemLen: Int64, align: Int64): Bool {
        let field = base + Int64(elemOff)
        return VerifyAlignment(field, align) && Verify(field, elemLen)
    }

    public func VerifyField<T>(base: Int64, elemOff: UInt16, align: Int64): Bool {
        let field = base + Int64(elemOff)
        var scalarSize: Int64 = 0
        if (UInt8(0) is T || Int8(0) is T || false is T) {
            scalarSize = 1
        } else if (UInt16(0) is T || Int16(0) is T || Float16(0.0) is T) {
            scalarSize = 2
        } else if (UInt32(0) is T || Int32(0) is T || Float32(0.0) is T || Rune(0) is T) {
            scalarSize = 4
        } else if (UInt64(0) is T || Int64(0) is T || Float64(0.0) is T) {
            scalarSize = 8
        } else {
            CJC_ASSERT(false)
        }
        return VerifyAlignment(field, align) && Verify(field, scalarSize)
    }

    public func VerifyTable(table: Option<Int64>, verifyTable: (Int64, VerifierTemplate) -> Bool): Bool {
        return if (let Some(tablePos) <- table) { verifyTable(tablePos, this) } else { true }
    }

    public func VerifyVector(vec: Option<Int64>, elemSize: Int64): Bool {
        return if (let Some(vecPos) <- vec) { VerifyVectorOrString(vecPos, elemSize) } else { true }
    }

    public func VerifyString(str: Option<Int64>): Bool {
        let pos = str ?? return true
        let byteSize = VectorByteSize(pos, 1)
        if (byteSize < 0 || !Verify(pos, byteSize)) { return false }
        let end = pos + byteSize
        return Verify(end, 1) && Check(data[end] == 0u8)
    }

    // Validate the length prefix before reading it. The caller checks the whole span.
    private func VectorByteSize(vec: Int64, elemSize: Int64): Int64 {
        if (!VerifyAlignment(vec, 4) || !Verify(vec, 4)) { return -1 }
        let vectorSize = Int64(unsafe { data.ReadU32Unchecked(vec) })
        if (!Check(vectorSize < opts.maxSize / elemSize)) { return -1 }
        return 4 + elemSize * vectorSize
    }

    public func VerifyVectorOrString(vec: Int64, elemSize: Int64, end!: Option<CoreBox<Int64>> = None): Bool {
        let byteSize = VectorByteSize(vec, elemSize)
        if (byteSize < 0) { return false }
        if (let Some(endPos) <- end) {
            endPos.value = vec + byteSize
        }
        return Verify(vec, byteSize)
    }

    public func VerifyVectorOfStrings(vec: Option<Int64>): Bool {
        if (let Some(vecPos) <- vec) {
            let values = Vector<UInt32>(data, vecPos)
            var idx = 0u32
            while (idx < values.size()) {
                let offsetPos = values.Data() + Int64(idx) * 4
                let target = offsetPos + Int64(ReadScalar(data, offsetPos, 0u32))
                if (!VerifyString(Some(target))) {
                    return false
                }
                idx++
            }
        }
        return true
    }

    public func VerifyVectorOfTables(vec: Option<Int64>, verifyTable: (Int64, VerifierTemplate) -> Bool): Bool {
        if (let Some(vecPos) <- vec) {
            let values = Vector<UInt32>(data, vecPos)
            var idx = 0u32
            while (idx < values.size()) {
                let offsetPos = values.Data() + Int64(idx) * 4
                let target = offsetPos + Int64(ReadScalar(data, offsetPos, 0u32))
                if (!verifyTable(target, this)) {
                    return false
                }
                idx++
            }
        }
        return true
    }

    @OverflowWrapping
    public func VerifyTableStart(table: Int64): Bool {
        return VerifyTableHeader(table)[0] >= 0
    }

    // Return the checked vtable span so the schema walk need not reload either header.
    func VerifyTableHeader(table: Int64): (Int64, Int64) {
        if (!VerifyAlignment(table, 4) || !Verify(table, 4)) { return (-1, 0) }
        let vtable = table - Int64(ReadScalar(data, table, 0i32))
        if (!VerifyComplexity() || !VerifyAlignment(vtable, 2) || !Verify(vtable, 2)) { return (-1, 0) }
        let size = Int64(unsafe { data.ReadU16Unchecked(vtable) })
        if (!Check((size & 1) == 0) || !Verify(vtable, size)) { return (-1, 0) }
        return (vtable, size)
    }

    public func VerifyBufferFromStart(start: Int64, verifyRoot: (Int64, VerifierTemplate) -> Bool): Bool {
        if (!Check(size_ >= 12)) {
            return false
        }
        // CHIRSerializer.cpp:1523 uses builder.Finish(serializedPackage), and
        // CHIRDeserializer.cpp:65 calls VerifyBuffer<T>() with no identifier.
        let rootOffset = VerifyOffset(start)
        if (!Check(rootOffset != 0)) {
            return false
        }
        if (!verifyRoot(start + rootOffset, this)) {
            return false
        }
        if (trackVerifierBufferSize && GetComputedSize() == 0) {
            return false
        }
        return true
    }

    public func VerifyNestedFlatBuffer(buf: Option<Int64>, verifyRoot: (Int64, VerifierTemplate) -> Bool): Bool {
        if (!opts.checkNestedFlatbuffers) {
            return true
        }
        if (let None <- buf) {
            return true
        }
        let vectorPos = buf.getOrThrow()
        let vectorSize = Int64(ReadScalar(data, vectorPos, 0u32))
        if (!Check(vectorSize >= 12)) {
            return false
        }
        let vectorData = vectorPos + 4
        let nested = VerifierTemplate(data[vectorData..vectorData + vectorSize], opts: opts,
            trackVerifierBufferSize: trackVerifierBufferSize)
        return nested.VerifyBuffer(verifyRoot)
    }

    public func VerifyBuffer(verifyRoot: (Int64, VerifierTemplate) -> Bool): Bool {
        return VerifyBufferFromStart(0, verifyRoot)
    }

    public func VerifySizePrefixedBuffer(verifyRoot: (Int64, VerifierTemplate) -> Bool): Bool {
        return Verify<UInt32>(0) && Check(Int64(ReadScalar(data, 0, 0u32)) + 4 <= size_) &&
            VerifyBufferFromStart(4, verifyRoot)
    }

    @OverflowWrapping
    public func VerifyOffset(start: Int64): Int64 {
        if (!VerifyAlignment(start, 4) || !Verify(start, 4)) {
            return 0
        }
        let offset = unsafe { data.ReadU32Unchecked(start) }
        if (!Check(offset != 0u32)) {
            return 0
        }
        if (!Check(Int32(offset) >= 0)) {
            return 0
        }
        if (!Verify(start + Int64(offset), 1)) {
            return 0
        }
        return Int64(offset)
    }

    public func VerifyOffset(base: Int64, start: UInt16): Int64 {
        return VerifyOffset(base + Int64(start))
    }

    public func VerifyComplexity(): Bool {
        if (!Check(depth < opts.maxDepth && numTables < opts.maxTables)) {
            return false
        }
        depth++
        numTables++
        return true
    }

    public func EndTable(): Bool {
        if (depth > 0u32) {
            depth--
        }
        return true
    }

    public func GetComputedSize(): Int64 {
        if (trackVerifierBufferSize) {
            let computedSize = (upperBound - 1 + 4) & -4
            return if (computedSize > size_) { 0 } else { computedSize }
        }
        CJC_ASSERT(false)
        return 0
    }
}

// flatbuffers/table.h:117-162 verifier-facing Table methods.
extend TableView {
    public func VerifyTableStart(verifier: VerifierTemplate): Bool {
        return verifier.VerifyTableStart(pos)
    }

    public func VerifyField<T>(verifier: VerifierTemplate, field: UInt16, align: Int64): Bool {
        let fieldOffset = GetOptionalFieldOffset(field)
        return fieldOffset == 0u16 || verifier.VerifyField<T>(pos, fieldOffset, align)
    }

    public func VerifyFieldRequired<T>(verifier: VerifierTemplate, field: UInt16, align: Int64): Bool {
        let fieldOffset = GetOptionalFieldOffset(field)
        return verifier.Check(fieldOffset != 0u16) && verifier.VerifyField<T>(pos, fieldOffset, align)
    }

    public func VerifyOffset(verifier: VerifierTemplate, field: UInt16): Bool {
        let fieldOffset = GetOptionalFieldOffset(field)
        return fieldOffset == 0u16 || verifier.VerifyOffset(pos, fieldOffset) != 0
    }

    public func VerifyOffsetRequired(verifier: VerifierTemplate, field: UInt16): Bool {
        let fieldOffset = GetOptionalFieldOffset(field)
        return verifier.Check(fieldOffset != 0u16) && verifier.VerifyOffset(pos, fieldOffset) != 0
    }

    // table.h:117-162 VerifyField<StructT> resolves the inline struct size via
    // sizeof(T) in C++; Cangjie passes structSize/align explicitly because the
    // struct layout is described by the generated bindings, not the type system.
    public func VerifyStructField(verifier: VerifierTemplate, field: UInt16, structSize: Int64, align: Int64): Bool {
        let fieldOffset = GetOptionalFieldOffset(field)
        return fieldOffset == 0u16 || verifier.VerifyFieldStruct(pos, fieldOffset, structSize, align)
    }
}
