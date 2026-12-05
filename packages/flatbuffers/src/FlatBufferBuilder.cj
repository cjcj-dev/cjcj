package cjcj::flatbuffers

import std.collection.*
import std.runtime.blackBox

public type FlatBufferOffset = UInt32

// vector_downward.h:35-49,141-156,162-176,193-227,269-284. The serialized
// bytes occupy [cur, reserved); offsets are measured from the fixed high end.
private class VectorDownward {
    private static let INITIAL_SIZE: Int64 = 1024
    private static let MIN_ALIGNMENT: Int64 = 8

    private var storage: CPointer<UInt8> = CPointer<UInt8>()
    public var reserved: Int64 = 0
    public var cur: Int64 = 0
    public var size: Int64 = 0

    public init() {}

    ~init() { unsafe { LibC.free(storage) } }

    public func reset(): Unit {
        let old = storage
        storage = CPointer<UInt8>()
        reserved = 0
        clear()
        unsafe { LibC.free(old) }
    }

    public func data(): CPointer<UInt8> { return unsafe { storage + cur } }

    public func copyToArray(): Array<UInt8> {
        let len = size
        let result = Array<UInt8>(len, repeat: 0u8)
        if (len > 0) {
            let ptr = data()
            let handle = unsafe { acquireArrayRawData(result) }
            try {
                unsafe { memcpy(handle.pointer, ptr, UIntNative(len)) }
            } finally {
                unsafe { releaseArrayRawData(handle) }
                let _ = blackBox(this)
            }
        }
        return result
    }

    public func release(): DetachedBuffer {
        let result = DetachedBuffer(storage, data(), size)
        storage = CPointer<UInt8>()
        reserved = 0
        clear()
        return result
    }

    public func clear(): Unit {
        cur = reserved
        size = 0
    }

    // vector_downward.h:141-156 (ensure_space/make_space).
    public func makeSpace(len: Int64): Int64 {
        if (len < 0) {
            throw IllegalArgumentException("flatbuffer space length must not be negative")
        }
        if (len > cur) {
            reallocate(len)
        }
        cur -= len
        size += len
        return cur
    }

    // vector_downward.h:193-203 (data_at/push/push_small).
    public func dataAt(offset: Int64): Int64 {
        return reserved - offset
    }

    public func push(bytes: Array<UInt8>): Unit {
        if (bytes.isEmpty()) {
            return
        }
        let start = makeSpace(bytes.size)
        let handle = unsafe { acquireArrayRawData(bytes) }
        try {
            unsafe { memcpy(storage + start, handle.pointer, UIntNative(bytes.size)) }
        } finally {
            unsafe { releaseArrayRawData(handle) }
            let _ = blackBox(this)
        }
    }

    // Writes the list directly into native storage: no intermediate Array copy. The
    // pointer is never taken before makeSpace because growth may reallocate storage.
    public func pushList(bytes: ArrayList<UInt8>): Unit {
        let count = bytes.size
        if (count == 0) {
            return
        }
        let start = makeSpace(count)
        var idx: Int64 = 0
        while (idx < count) {
            unsafe { storage.write(start + idx, bytes[idx]) }
            idx++
        }
        let _ = blackBox(this)
    }

    // Copies the UTF-8 bytes of a string through its read-only raw view (no toArray copy).
    public func pushString(value: String): Unit {
        let count = value.size
        if (count == 0) {
            return
        }
        let bytes = unsafe { value.rawData() }
        let start = makeSpace(count)
        var idx: Int64 = 0
        while (idx < count) {
            unsafe { storage.write(start + idx, bytes[idx]) }
            idx++
        }
        let _ = blackBox(this)
    }

    // Fills [start, start + list.size) of already reserved space with the list bytes.
    public func writeListAt(start: Int64, bytes: ArrayList<UInt8>): Unit {
        var idx: Int64 = 0
        while (idx < bytes.size) {
            unsafe { storage.write(start + idx, bytes[idx]) }
            idx++
        }
        let _ = blackBox(this)
    }

    public func pushSmall(value: UInt8): Unit {
        let start = makeSpace(1)
        unsafe { storage.write(start, value) }
    }

    public func pushSmall(value: UInt16): Unit {
        let start = makeSpace(2)
        unsafe { storage.write(start, UInt8(value & 0xffu16)) }
        unsafe { storage.write(start + 1, UInt8((value >> 8) & 0xffu16)) }
    }

    public func pushSmall(value: UInt32): Unit {
        let start = makeSpace(4)
        unsafe { storage.write(start, UInt8(value & 0xffu32)) }
        unsafe { storage.write(start + 1, UInt8((value >> 8) & 0xffu32)) }
        unsafe { storage.write(start + 2, UInt8((value >> 16) & 0xffu32)) }
        unsafe { storage.write(start + 3, UInt8((value >> 24) & 0xffu32)) }
    }

    public func pushSmall(value: UInt64): Unit {
        let start = makeSpace(8)
        unsafe { storage.write(start, UInt8(value & 0xffu64)) }
        unsafe { storage.write(start + 1, UInt8((value >> 8) & 0xffu64)) }
        unsafe { storage.write(start + 2, UInt8((value >> 16) & 0xffu64)) }
        unsafe { storage.write(start + 3, UInt8((value >> 24) & 0xffu64)) }
        unsafe { storage.write(start + 4, UInt8((value >> 32) & 0xffu64)) }
        unsafe { storage.write(start + 5, UInt8((value >> 40) & 0xffu64)) }
        unsafe { storage.write(start + 6, UInt8((value >> 48) & 0xffu64)) }
        unsafe { storage.write(start + 7, UInt8((value >> 56) & 0xffu64)) }
    }

    // vector_downward.h:211-227 (fill/pop).
    public func fill(zeroBytes: Int64): Unit {
        let start = makeSpace(zeroBytes)
        var idx: Int64 = 0
        while (idx < zeroBytes) {
            unsafe { storage.write(start + idx, 0u8) }
            idx++
        }
        let _ = blackBox(this)
    }

    public func pop(bytesToRemove: Int64): Unit {
        if (bytesToRemove < 0 || bytesToRemove > size) {
            throw IllegalArgumentException("flatbuffer pop length out of range")
        }
        cur += bytesToRemove
        size -= bytesToRemove
    }

    public func readAt(offset: Int64, displacement: Int64): UInt8 {
        return unsafe { storage.read(dataAt(offset) + displacement) }
    }

    public func writeAt(offset: Int64, displacement: Int64, value: UInt8): Unit {
        unsafe { storage.write(dataAt(offset) + displacement, value) }
    }

    // vector_downward.h:269-284. Existing serialized bytes stay adjacent to
    // the high end, so every tail-relative offset remains valid after growth.
    private func reallocate(len: Int64): Unit {
        let growth = if (reserved == 0) {
            if (len > INITIAL_SIZE) { len } else { INITIAL_SIZE }
        } else {
            let geometric = reserved / 2
            reserved + if (len > geometric) { len } else { geometric }
        }
        let remainder = growth % MIN_ALIGNMENT
        let newReserved = if (remainder == 0) { growth } else { growth + MIN_ALIGNMENT - remainder }
        let newStorage = if (storage.isNull()) { Allocate(newReserved) }
            else { ReallocateDownward(storage, reserved, newReserved, size) }
        storage = newStorage
        reserved = newReserved
        cur = reserved - size
    }
}

public class FlatBufferBuilder <: Resource {
    private let buffer: VectorDownward = VectorDownward()
    private var stringPool: Option<HashMap<String, FlatBufferOffset>> = None
    private let vtableOffsets = HashMap<UInt64, ArrayList<Int64>>()
    private let vtableHashMask: UInt64
    private var fieldLocations: Array<Int64> = []
    private var fieldCount: Int64 = 0
    private var highestField: Int64 = -1
    private var minAlign: Int64 = 1
    private var objectStart: Option<Int64> = None
    private var finished: Bool = false
    private var closed: Bool = false

    // flatbuffer_builder.h:84-112 (FlatBufferBuilderImpl constructor state).
    public init() { vtableHashMask = UInt64.Max }

    // A reduced hash lets tests exercise distinct layouts in one bucket.
    internal init(vtableHashMask: UInt64) { this.vtableHashMask = vtableHashMask }

    // flatbuffer_builder.h:166-176 (Clear).
    public func Clear(): Unit {
        closed = false
        buffer.clear()
        if (let Some(pool) <- stringPool) {
            pool.clear()
        }
        vtableOffsets.clear()
        minAlign = 1
        objectStart = None
        finished = false

    }

    // flatbuffer_builder.h:178-180 (GetSize).
    public func GetSize(): Int64 {
        return buffer.size
    }

    // flatbuffer_builder.h:205-211,218-224. Pointer is borrowed until mutation/Release;
    // callers must keep this builder reachable for the duration of pointer use.
    public func GetBufferPointer(): CPointer<UInt8> {
        if (!finished || closed) {
            throw IllegalStateException("flatbuffer is not finished")
        }
        return buffer.data()
    }

    // flatbuffer_builder.h:225-231: Finished() -> buf_.release() -> Clear() -> return.
    // Clear() must run after ownership transfer so the builder is reusable; a
    // stale string pool/offset list would make the next Finish() overflow.
    public func Release(): DetachedBuffer {
        let _ = GetBufferPointer()
        let result = buffer.release()
        Clear()
        return result
    }

    public func isClosed(): Bool { return closed }
    public func close(): Unit {
        buffer.reset()
        Clear()
        closed = true
    }

    // Explicit adapter for consumers whose public wire reader still requires Array.
    public func GetBufferArray(): Array<UInt8> {
        if (!finished || closed) {
            throw IllegalStateException("flatbuffer is not finished")
        }
        let result = buffer.copyToArray()
        let _ = blackBox(this)
        return result
    }

    // flatbuffer_builder.h:530-563,1375-1385 (CreateString/CreateStringImpl).
    public func CreateString(value: String): FlatBufferOffset {
        let byteCount = value.size
        StartVector(1, byteCount + 1, 1)
        buffer.fill(1)
        buffer.pushString(value)
        PrependU32(UInt32(byteCount))
        return UInt32(buffer.size)
    }

    // flatbuffer_builder.h:597-624,626-656 (CreateSharedString overloads).
    public func CreateSharedString(value: String): FlatBufferOffset {
        if (let None <- stringPool) {
            stringPool = Some(HashMap<String, FlatBufferOffset>())
        }
        let pool = stringPool.getOrThrow()
        if (let Some(offset) <- pool.get(value)) {
            if (objectStart.isSome()) {
                throw IllegalStateException("flatbuffer object is nested")
            }
            return offset
        }
        let offset = CreateString(value)
        pool[value] = offset
        return offset
    }

    // flatbuffer_builder.h:785-800 (CreateVector for Offset<T> and std::vector).
    public func CreateVectorOffsets(values: ArrayList<FlatBufferOffset>): FlatBufferOffset {
        StartVector(4, values.size, 4)
        var idx = values.size - 1
        while (idx >= 0) {
            PrependUOffset(values[idx])
            idx--
        }
        PrependU32(UInt32(values.size))
        return UInt32(buffer.size)
    }

    // flatbuffer_builder.h:855-897 (CreateVectorOfStrings).
    public func CreateVectorOfStrings(values: ArrayList<String>): FlatBufferOffset {
        let offsets = ArrayList<FlatBufferOffset>()
        for (value in values) {
            offsets.add(CreateString(value))
        }
        return CreateVectorOffsets(offsets)
    }

    // flatbuffer_builder.h:900-918 (CreateVectorOfStructs).
    public func CreateVectorOfStructs(values: ArrayList<ArrayList<UInt8>>, elementSize!: Int64, alignment!: Int64):
        FlatBufferOffset {
        StartVector(elementSize, values.size, alignment)
        var byteCount: Int64 = 0
        for (value in values) {
            byteCount += value.size
        }
        // Reserve the whole element run once, then lay the structs out in ascending order.
        var target = buffer.makeSpace(byteCount)
        for (value in values) {
            buffer.writeListAt(target, value)
            target += value.size
        }
        PrependU32(UInt32(values.size))
        return UInt32(buffer.size)
    }

    // flatbuffer_builder.h:727-761,798-800 (CreateVector scalar overload).
    public func CreateVectorU32(values: ArrayList<UInt32>): FlatBufferOffset {
        StartVector(4, values.size, 4)
        var idx = values.size - 1
        while (idx >= 0) {
            PrependU32Raw(values[idx])
            idx--
        }
        PrependU32(UInt32(values.size))
        return UInt32(buffer.size)
    }

    // flatbuffer_builder.h:727-761,798-800 (CreateVector scalar overload).
    public func CreateVectorU8(values: ArrayList<UInt8>): FlatBufferOffset {
        StartVector(1, values.size, 1)
        buffer.pushList(values)
        PrependU32(UInt32(values.size))
        return UInt32(buffer.size)
    }

    // flatbuffer_builder.h:727-761,798-800 (CreateVector<int32_t> scalar overload).
    public func CreateVectorI32(values: ArrayList<Int64>): FlatBufferOffset {
        StartVector(4, values.size, 4)
        var idx = values.size - 1
        while (idx >= 0) {
            PrependI32Raw(values[idx])
            idx--
        }
        PrependU32(UInt32(values.size))
        return UInt32(buffer.size)
    }

    // flatbuffer_builder.h:809-817 (CreateVector(std::vector<bool>)).
    public func CreateVectorBool(values: ArrayList<Bool>): FlatBufferOffset {
        StartVector(1, values.size, 1)
        var idx = values.size - 1
        while (idx >= 0) {
            PrependRawByte(if (values[idx]) { 1u8 } else { 0u8 })
            idx--
        }
        PrependU32(UInt32(values.size))
        return UInt32(buffer.size)
    }

    // flatbuffer_builder.h:727-761,798-800 (CreateVector scalar overload).
    public func CreateVectorU64(values: ArrayList<UInt64>): FlatBufferOffset {
        StartVector(8, values.size, 8)
        var idx = values.size - 1
        while (idx >= 0) {
            PrependU64Raw(values[idx])
            idx--
        }
        PrependU32(UInt32(values.size))
        return UInt32(buffer.size)
    }

    // flatbuffer_builder.h:407-413 (StartTable); fieldCount sizes the generated binding's slots.
    public func StartTable(fieldCount: Int64): Unit {
        if (objectStart.isSome()) {
            throw IllegalArgumentException("flatbuffer table already started")
        }
        closed = false
        if (fieldCount > fieldLocations.size) {
            fieldLocations = Array<Int64>(max(fieldCount, fieldLocations.size * 2), repeat: 0)
        } else {
            for (idx in 0..(highestField + 1)) { fieldLocations[idx] = 0 }
        }
        this.fieldCount = fieldCount
        highestField = -1
        objectStart = Some(buffer.size)
    }

    // flatbuffer_builder.h:343-346 (AddOffset).
    public func AddOffset(field: Int64, value: FlatBufferOffset): Unit {
        if (value == 0u32) {
            return
        }
        PrependUOffset(value)
        Slot(field)
    }

    // flatbuffer_builder.h:332-337 (AddElement<uint8_t>).
    public func AddU8(field: Int64, value: UInt8, defaultValue!: UInt8 = 0u8): Unit {
        if (value == defaultValue) {
            return
        }
        PrependU8(value)
        Slot(field)
    }

    // flatbuffer_builder.h:332-337 (AddElement<bool>).
    public func AddU8(field: Int64, value: Bool, defaultValue!: Bool = false): Unit {
        AddBool(field, value, defaultValue: defaultValue)
    }

    // flatbuffer_builder.h:332-337 (AddElement<bool>).
    public func AddBool(field: Int64, value: Bool, defaultValue!: Bool = false): Unit {
        if (value == defaultValue) {
            return
        }
        PrependU8(if (value) { 1u8 } else { 0u8 })
        Slot(field)
    }

    // flatbuffer_builder.h:332-337 (AddElement<uint16_t>).
    public func AddU16(field: Int64, value: UInt16, defaultValue!: UInt16 = 0u16): Unit {
        if (value == defaultValue) {
            return
        }
        PrependU16(value)
        Slot(field)
    }

    // flatbuffer_builder.h:332-337 (AddElement<uint32_t>).
    public func AddU32(field: Int64, value: UInt32, defaultValue!: UInt32 = 0u32): Unit {
        if (value == defaultValue) {
            return
        }
        PrependU32(value)
        Slot(field)
    }

    // flatbuffer_builder.h:332-337 (AddElement<uint64_t>).
    public func AddU64(field: Int64, value: UInt64, defaultValue!: UInt64 = 0u64): Unit {
        if (value == defaultValue) {
            return
        }
        PrependU64(value)
        Slot(field)
    }

    // flatbuffer_builder.h:332-337 (AddElement<int16_t>).
    public func AddI16(field: Int64, value: Int16, defaultValue!: Int16 = 0i16): Unit {
        if (value == defaultValue) {
            return
        }
        PrependI16(value)
        Slot(field)
    }

    // flatbuffer_builder.h:332-337 (AddElement<int32_t>).
    public func AddI32(field: Int64, value: Int64, defaultValue!: Int64 = 0): Unit {
        if (value == defaultValue) {
            return
        }
        PrependI32(value)
        Slot(field)
    }

    // flatbuffer_builder.h:332-337 (AddElement<int64_t>).
    public func AddI64(field: Int64, value: Int64, defaultValue!: Int64 = 0): Unit {
        if (value == defaultValue) {
            return
        }
        PrependI64(value)
        Slot(field)
    }

    // flatbuffer_builder.h:332-337 (AddElement<int8_t>).
    public func AddI8(field: Int64, value: Int64, defaultValue!: Int64 = 0): Unit {
        if (value == defaultValue) {
            return
        }
        PrependU8(UInt8(value))
        Slot(field)
    }

    // flatbuffer_builder.h:332-337 (AddElement<double>).
    public func AddFloat64(field: Int64, value: Float64, defaultValue!: Float64 = 0.0): Unit {
        if (value == defaultValue) {
            return
        }
        PrependFloat64(value)
        Slot(field)
    }

    // flatbuffer_builder.h:648-655 (CreateStruct): write a standalone struct into
    // the buffer and return its offset. Used for struct members of a union, whose
    // value field is a uoffset to the struct rather than an inline table field.
    public func CreateStructBytes(bytes: ArrayList<UInt8>, alignment: Int64): FlatBufferOffset {
        if (objectStart.isSome()) {
            throw IllegalStateException("flatbuffer object is nested")
        }
        Prep(alignment, bytes.size)
        buffer.pushList(bytes)
        return UInt32(buffer.size)
    }

    // flatbuffer_builder.h:353-358 (AddStruct).
    public func AddStruct(field: Int64, bytes: ArrayList<UInt8>, alignment: Int64): Unit {
        if (bytes.isEmpty()) {
            return
        }
        Prep(alignment, bytes.size)
        buffer.pushList(bytes)
        Slot(field)
    }

    // flatbuffer_builder.h:415-483 (EndTable, including vtable construction/dedup/backpatch).
    public func EndTable(): FlatBufferOffset {
        if (let None <- objectStart) {
            throw IllegalArgumentException("flatbuffer table not started")
        }
        PrependI32(0)
        let tableOffset = buffer.size
        let objectSize = UInt16(tableOffset - objectStart.getOrThrow())
        let vtableSize = 4 + (highestField + 1) * 2
        let encodedVTableSize = UInt16(vtableSize)

        // Stage the candidate in the downward buffer. Tail-relative offsets survive growth.
        // Pop only the candidate bytes when an earlier vtable matches.
        let _ = buffer.makeSpace(vtableSize)
        let candidate = buffer.size
        WriteVTableWord(candidate, 0, encodedVTableSize)
        WriteVTableWord(candidate, 2, objectSize)
        for (idx in 0..(highestField + 1)) {
            let loc = fieldLocations[idx]
            WriteVTableWord(candidate, 4 + idx * 2, UInt16(if (loc == 0) { 0 } else { tableOffset - loc }))
        }
        let hash = HashVTable(candidate, vtableSize) & vtableHashMask
        var vtableUse = candidate
        if (let Some(bucket) <- vtableOffsets.get(hash)) {
            for (previous in bucket) {
                if (VTableEquals(candidate, previous, vtableSize)) {
                    buffer.pop(vtableSize)
                    vtableUse = previous
                    break
                }
            }
            if (vtableUse == candidate) { bucket.add(candidate) }
        } else {
            vtableOffsets[hash] = ArrayList<Int64>([candidate])
        }
        PatchI32(tableOffset, Int32(UInt32(vtableUse)) - Int32(tableOffset))
        objectStart = None
        return UInt32(tableOffset)
    }

    // flatbuffer_builder.h:493-499 (Required): assert a required field was set on
    // the just-finished table. `field` is the field's vtable offset (voffset_t).
    // The table lives at buffer position size-table (data_at(o) in the downward
    // buffer); its soffset points back to the vtable, matching GetOptionalFieldOffset.
    @OverflowWrapping
    public func Required(table: FlatBufferOffset, field: UInt16): Unit {
        let soffset = Int32(BufferReadU32AtOffset(Int64(table), 0))
        let vtable = Int64(table) + Int64(soffset)
        let vtsize = BufferReadU16AtOffset(vtable, 0)
        let fieldOffset = if (field < vtsize) {
            BufferReadU16AtOffset(vtable, Int64(field))
        } else {
            0u16
        }
        if (fieldOffset == 0u16) {
            throw IllegalStateException("flatbuffer required field missing")
        }
    }

    // base.h:416-422 little-endian scalar reads over vector_downward::data_at.
    private func BufferReadU16AtOffset(offset: Int64, displacement: Int64): UInt16 {
        return UInt16(buffer.readAt(offset, displacement)) |
            (UInt16(buffer.readAt(offset, displacement + 1)) << 8)
    }

    @OverflowWrapping
    private func BufferReadU32AtOffset(offset: Int64, displacement: Int64): UInt32 {
        return UInt32(buffer.readAt(offset, displacement)) |
            (UInt32(buffer.readAt(offset, displacement + 1)) << 8) |
            (UInt32(buffer.readAt(offset, displacement + 2)) << 16) |
            (UInt32(buffer.readAt(offset, displacement + 3)) << 24)
    }

    // flatbuffer_builder.h:1224-1229,1258-1282 (Finish with four-byte identifier).
    public func Finish(root: FlatBufferOffset, fileIdentifier: String): Unit {
        CheckFinishState()
        if (fileIdentifier.size != 4) {
            throw IllegalArgumentException("flatbuffer file identifier must be 4 bytes")
        }
        Prep(minAlign, 8)
        let ident = fileIdentifier.toArray()
        buffer.push(ident)
        PrependUOffset(root)
        finished = true

    }

    // flatbuffer_builder.h:1224-1229,1258-1282 (Finish without identifier).
    public func Finish(root: FlatBufferOffset): Unit {
        CheckFinishState()
        Prep(minAlign, 4)
        PrependUOffset(root)
        finished = true

    }

    // flatbuffer_builder.h:676-684 (StartVector).
    private func StartVector(elementSize: Int64, elementCount: Int64, alignment: Int64): Unit {
        if (objectStart.isSome()) {
            throw IllegalStateException("flatbuffer object is nested")
        }
        Prep(4, elementSize * elementCount)
        Prep(alignment, elementSize * elementCount)
    }

    // flatbuffer_builder.h:393-405,1258-1263 (NotNested and one-shot Finish checks).
    private func CheckFinishState(): Unit {
        if (finished) {
            throw IllegalStateException("flatbuffer is already finished")
        }
        if (objectStart.isSome()) {
            throw IllegalStateException("flatbuffer object is nested")
        }
    }

    private func WriteVTableWord(offset: Int64, displacement: Int64, word: UInt16): Unit {
        buffer.writeAt(offset, displacement, UInt8(word & 0xffu16))
        buffer.writeAt(offset, displacement + 1, UInt8(word >> 8))
    }

    @OverflowWrapping
    private func HashVTable(offset: Int64, size: Int64): UInt64 {
        let bytes = unsafe { buffer.data() + (buffer.size - offset) }
        var hash = 14695981039346656037u64
        for (idx in 0..size) {
            hash = (hash ^ UInt64(unsafe { bytes.read(idx) })) * 1099511628211u64
        }
        let _ = blackBox(buffer)
        return hash
    }

    // flatbuffer_builder.h:453-468 (vt size check and memcmp during vtable dedup).
    private func VTableEquals(candidate: Int64, previous: Int64, size: Int64): Bool {
        // The previous vtable must fit entirely in the live bytes behind the staged candidate.
        if (previous < size || previous > candidate - size || Int64(BufferReadU16AtOffset(previous, 0)) != size) {
            return false
        }
        let live = buffer.data()
        let staged = unsafe { live + (buffer.size - candidate) }
        let existing = unsafe { live + (buffer.size - previous) }
        var equal = true
        for (idx in 2..size) {
            if (unsafe { staged.read(idx) != existing.read(idx) }) {
                equal = false
                break
            }
        }
        let _ = blackBox(buffer)
        return equal
    }

    // flatbuffer_builder.h:325-341 (TrackField/AddElement field-location recording).
    private func Slot(field: Int64): Unit {
        if (objectStart.isNone()) { throw IllegalStateException("flatbuffer table not started") }
        if (field < 0 || field >= fieldCount) {
            throw IllegalArgumentException("flatbuffer field index out of range")
        }
        fieldLocations[field] = buffer.size
        if (field > highestField) { highestField = field }
    }

    // flatbuffer_builder.h:285-291,514-520 and base.h:458-461 (alignment/padding).
    private func Prep(alignment: Int64, additionalBytes: Int64): Unit {
        if (alignment > minAlign) {
            minAlign = alignment
        }
        let remainder = (buffer.size + additionalBytes) % alignment
        if (remainder != 0) {
            buffer.fill(alignment - remainder)
        }
    }

    // flatbuffer_builder.h:317-321,364-390 (PushElement(Offset)/ReferTo).
    private func PrependUOffset(target: FlatBufferOffset): Unit {
        Prep(4, 0)
        let value = UInt32(buffer.size - Int64(target) + 4)
        PrependU32Raw(value)
    }

    // flatbuffer_builder.h:308-315 (PushElement<uint8_t>).
    private func PrependU8(value: UInt8): Unit {
        Prep(1, 0)
        PrependRawByte(value)
    }

    // flatbuffer_builder.h:308-315 (PushElement<uint16_t>).
    private func PrependU16(value: UInt16): Unit {
        Prep(2, 0)
        PrependU16Raw(value)
    }

    @OverflowWrapping
    // flatbuffer_builder.h:308-315 (PushElement<int16_t>).
    private func PrependI16(value: Int16): Unit {
        Prep(2, 0)
        PrependU16Raw(UInt16(value))
    }

    // flatbuffer_builder.h:308-315 (PushElement<uint32_t>).
    private func PrependU32(value: UInt32): Unit {
        Prep(4, 0)
        PrependU32Raw(value)
    }

    // flatbuffer_builder.h:308-315 (PushElement<int32_t>).
    private func PrependI32(value: Int64): Unit {
        Prep(4, 0)
        PrependI32Raw(value)
    }

    // flatbuffer_builder.h:308-315 (PushElement<int64_t>).
    private func PrependI64(value: Int64): Unit {
        Prep(8, 0)
        PrependI64Raw(value)
    }

    // flatbuffer_builder.h:308-315 (PushElement<uint64_t>).
    private func PrependU64(value: UInt64): Unit {
        Prep(8, 0)
        PrependU64Raw(value)
    }

    // flatbuffer_builder.h:308-315 plus base.h:416-422 (PushElement<double>/EndianScalar).
    private func PrependFloat64(value: Float64): Unit {
        Prep(8, 0)
        PrependU64Raw(value.toBits())
    }

    // base.h:416-422,441-444 (EndianScalar/WriteScalar<uint16_t>).
    private func PrependU16Raw(value: UInt16): Unit {
        buffer.pushSmall(value)
    }

    // base.h:416-422,441-444 (EndianScalar/WriteScalar<uint32_t>).
    private func PrependU32Raw(value: UInt32): Unit {
        buffer.pushSmall(value)
    }

    // base.h:416-422,441-444 (EndianScalar/WriteScalar<uint64_t>).
    private func PrependU64Raw(value: UInt64): Unit {
        buffer.pushSmall(value)
    }

    @OverflowWrapping
    // base.h:416-422,441-444 (EndianScalar/WriteScalar<int32_t>).
    private func PrependI32Raw(value: Int64): Unit {
        PrependU32Raw(UInt32(Int32(value)))
    }

    @OverflowWrapping
    // base.h:416-422,441-444 (EndianScalar/WriteScalar<int64_t>).
    private func PrependI64Raw(value: Int64): Unit {
        PrependU64Raw(UInt64(value))
    }

    // vector_downward.h:185-189 (push_small into downward-growing buffer).
    private func PrependRawByte(value: UInt8): Unit {
        buffer.pushSmall(value)
    }

    @OverflowWrapping
    // flatbuffer_builder.h:474-481 and base.h:441-444 (vtable soffset backpatch).
    private func PatchI32(offset: Int64, value: Int32): Unit {
        let bits = UInt32(value)
        buffer.writeAt(offset, 0, UInt8(bits & 0xffu32))
        buffer.writeAt(offset, 1, UInt8((bits >> 8) & 0xffu32))
        buffer.writeAt(offset, 2, UInt8((bits >> 16) & 0xffu32))
        buffer.writeAt(offset, 3, UInt8((bits >> 24) & 0xffu32))
    }
}
