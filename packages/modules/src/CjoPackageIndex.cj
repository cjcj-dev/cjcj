package cjcj::modules

import cjcj::ast.AttributeIndex
import cjcj::utils.{TaskQueue, TaskResult}
import std.collection.ArrayList
import std.core.Range as WireRange
import std.env.getVariable

public const ABSENT_CJO_SLOT: UInt32 = 0xFFFF_FFFFu32
const CJO_TOP_LEVEL: UInt16 = 1
const CJO_ELIGIBLE: UInt16 = 2
const CJO_GENERIC: UInt16 = 4
const CJO_EXTEND: UInt16 = 8
const CJO_MACRO: UInt16 = 16
const CJO_COMMON: UInt16 = 32
const CJO_SPECIFIC: UInt16 = 64
const CJO_IMPLICIT: UInt16 = 128
const CJO_PUBLIC: UInt16 = 256
const CJO_PROTECTED: UInt16 = 512
const CJO_INTERNAL: UInt16 = 1024
const CJO_PRIVATE: UInt16 = 2048

public struct CjoDeclIndexSlot {
    public var wireDeclIndex: UInt32 = 0
    public var tableOffset: UInt32 = 0
    public var kind: UInt16 = 0
    public var flags: UInt16 = 0
    public var fileIndex: UInt32 = 0
    public var nameHash: UInt64 = 0
    public var nameOff: UInt32 = 0
    public var nameLen: UInt32 = 0
    public var exportIdOff: UInt32 = 0
    public var exportIdLen: UInt32 = 0
    public var nextNameSlot: UInt32 = ABSENT_CJO_SLOT
    public var nextExportSlot: UInt32 = ABSENT_CJO_SLOT

    init() {}
}

@OverflowWrapping
private func CjoSpanHash(bytes: Array<UInt8>, off: UInt32, len: UInt32): UInt64 {
    var hash = 5381u64
    for (i in Int64(off)..Int64(off) + Int64(len)) {
        hash = hash * 33u64 + UInt64(bytes[i])
    }
    return hash
}

func CheckCjoTypeIndex(typeIndex: UInt32, typeCount: Int64): Unit {
    if (Int64(typeIndex) > typeCount) {
        throw IllegalStateException("FlatBuffer type index ${typeIndex} exceeds the package type count")
    }
}

private func HasWireAttribute(word: UInt64, attr: Attribute): Bool {
    return (word & (1u64 << UInt64(AttributeIndex(attr) % 64))) != 0
}

private func IndexFlags(reader: CjoFlatBuffer, attrs: Int64, topLevel: Bool, kind: UInt16, source: Bool,
    macroPkg: Bool): UInt16 {
    let size = reader.VectorLength(attrs)
    let lo = if (size > 0) { reader.VectorU64(attrs, 0) } else { 0u64 }
    let hi = if (size > 1) { reader.VectorU64(attrs, 1) } else { 0u64 }
    var flags = 0u16
    if (topLevel) { flags |= CJO_TOP_LEVEL }
    if (HasWireAttribute(lo, Attribute.GENERIC)) { flags |= CJO_GENERIC }
    if (kind == MF_DECL_KIND_EXTEND_DECL) { flags |= CJO_EXTEND }
    if (HasWireAttribute(lo, Attribute.MACRO_FUNC)) { flags |= CJO_MACRO }
    if (HasWireAttribute(hi, Attribute.COMMON) || HasWireAttribute(hi, Attribute.FROM_COMMON_PART)) {
        flags |= CJO_COMMON
    }
    if (HasWireAttribute(hi, Attribute.SPECIFIC)) { flags |= CJO_SPECIFIC }
    if (HasWireAttribute(lo, Attribute.IMPLICIT_USED)) { flags |= CJO_IMPLICIT }
    if (HasWireAttribute(lo, Attribute.PUBLIC)) { flags |= CJO_PUBLIC }
    if (HasWireAttribute(lo, Attribute.PRIVATE)) { flags |= CJO_PRIVATE }
    if (HasWireAttribute(lo, Attribute.PROTECTED)) { flags |= CJO_PROTECTED }
    if (HasWireAttribute(lo, Attribute.INTERNAL)) { flags |= CJO_INTERNAL }
    let instance = HasWireAttribute(lo, Attribute.GENERIC_INSTANTIATED)
    if ((flags & CJO_TOP_LEVEL) != 0 && !HasWireAttribute(lo, Attribute.MAIN_ENTRY) &&
        (source || (!instance && ((flags & CJO_PRIVATE) == 0 || (flags & CJO_IMPLICIT) != 0))) &&
        (!macroPkg || (!instance && (flags & CJO_MACRO) != 0))) {
        flags |= CJO_ELIGIBLE
    }
    return flags
}

// The loader transfers a private verified buffer. Only slot/state values escape this owner.
public class CjoPackageIndex {
    private let bytes: Array<UInt8>
    private let rows: Array<CjoDeclIndexSlot>
    private let names: Array<UInt32>
    private let exports: Array<UInt32>
    let implicitAndExtend = ArrayList<UInt32>()
    let state: Array<UInt8>

    public init(reader: CjoFlatBuffer, vector: Int64, source: Bool, macroPkg: Bool, jobs: Int64, pkg: String) {
        bytes = reader.data
        let count = reader.VectorLength(vector)
        rows = Array<CjoDeclIndexSlot>(count, repeat: CjoDeclIndexSlot())
        state = Array<UInt8>(count, repeat: 0)
        names = Array<UInt32>(count + 1, repeat: ABSENT_CJO_SLOT)
        exports = Array<UInt32>(count + 1, repeat: ABSENT_CJO_SLOT)
        if (jobs <= 1 || count <= 1) {
            ReadRows(reader, vector, source, macroPkg, 0, count)
        } else {
            let queue = TaskQueue(jobs)
            let results = ArrayList<TaskResult<Unit>>()
            let chunk = (count + jobs - 1) / jobs
            let trace = (getVariable("CJCJ_BACKEND_CONCURRENCY_TRACE") ?? "") == "1"
            for (start in 0..count : chunk) {
                let end = if (start + chunk < count) { start + chunk } else { count }
                results.add(queue.AddTask<Unit>({ =>
                    if (trace) { eprintln("import-record-worker begin ${pkg} start=${start} thread=${Thread.currentThread.id}") }
                    ReadRows(reader, vector, source, macroPkg, start, end)
                    if (trace) { eprintln("import-record-worker end ${pkg} start=${start} thread=${Thread.currentThread.id}") }
                }))
            }
            queue.RunAndWaitForAllTasksCompleted()
            for (result in results) { result.get() }
        }
        // Prepending in reverse leaves overloads and duplicate export IDs in wire order.
        var i = count
        while (i > 0) {
            i--
            var row = rows[i]
            if ((row.flags & CJO_ELIGIBLE) != 0) {
                let bucket = Bucket(row.nameHash)
                row.nextNameSlot = names[bucket]
                names[bucket] = UInt32(i)
            }
            if (row.exportIdLen > 0) {
                let bucket = Bucket(CjoSpanHash(bytes, row.exportIdOff, row.exportIdLen))
                row.nextExportSlot = exports[bucket]
                exports[bucket] = UInt32(i)
            }
            rows[i] = row
            if ((row.flags & CJO_ELIGIBLE) != 0 && (row.flags & (CJO_EXTEND | CJO_IMPLICIT)) != 0) {
                implicitAndExtend.add(row.wireDeclIndex)
            }
        }
    }

    private func ReadRows(reader: CjoFlatBuffer, vector: Int64, source: Bool, macroPkg: Bool,
        start: Int64, end: Int64): Unit {
        let typeCount = reader.VectorLength(reader.VectorField(reader.RootTable(), 18))
        for (i in start..end) {
            let table = reader.VectorOffsetElement(vector, i)
            let vtable = reader.TableVTable(table)
            CheckCjoTypeIndex(reader.U32At(reader.TableField(table, vtable, 26)), typeCount)
            let name = reader.Indirect(reader.TableField(table, vtable, 18))
            let exportId = reader.Indirect(reader.TableField(table, vtable, 30))
            let top = reader.TableField(table, vtable, 6)
            let attrs = reader.Indirect(reader.TableField(table, vtable, 22))
            var row = CjoDeclIndexSlot()
            row.wireDeclIndex = UInt32(i + 1)
            row.tableOffset = UInt32(table)
            row.kind = reader.U16At(reader.TableField(table, vtable, 4))
            row.flags = IndexFlags(reader, attrs, top >= 0 && bytes[top] != 0u8, row.kind, source, macroPkg)
            row.fileIndex = reader.U32At(reader.TableField(table, vtable, 14))
            if (name >= 0) {
                row.nameOff = UInt32(name + 4)
                row.nameLen = reader.U32At(name)
            }
            row.nameHash = CjoSpanHash(bytes, row.nameOff, row.nameLen)
            if (exportId >= 0) {
                row.exportIdOff = UInt32(exportId + 4)
                row.exportIdLen = reader.U32At(exportId)
            }
            rows[i] = row
        }
    }

    private func Bucket(hash: UInt64): Int64 { return Int64(hash % UInt64(names.size)) }

    public func SlotStates(): Array<UInt8> { return state.clone() }

    public func ImplicitAndExtendSlots(): ArrayList<UInt32> { return implicitAndExtend.clone() }

    public func SlotForWire(wire: UInt32): UInt32 {
        if (wire == 0 || Int64(wire) > rows.size) { return ABSENT_CJO_SLOT }
        return wire - 1
    }

    public func Row(slot: UInt32): CjoDeclIndexSlot { return rows[Int64(slot)] }

    private func Matches(key: Array<UInt8>, off: UInt32, len: UInt32): Bool {
        if (key.size != Int64(len)) { return false }
        for (i in 0..key.size) {
            if (key[i] != bytes[Int64(off) + i]) { return false }
        }
        return true
    }

    public func LookupByName(name: String): ArrayList<UInt32> {
        let result = ArrayList<UInt32>()
        // Read-only view of the UTF-8 bytes; the key is never mutated, so no copy is needed.
        let key = unsafe { name.rawData() }
        let hash = CjoSpanHash(key, 0, UInt32(key.size))
        var slot = names[Bucket(hash)]
        while (slot != ABSENT_CJO_SLOT) {
            let row = Row(slot)
            if (row.nameHash == hash && Matches(key, row.nameOff, row.nameLen)) { result.add(row.wireDeclIndex) }
            slot = row.nextNameSlot
        }
        return result
    }

    public func LookupByExportId(exportId: String): UInt32 {
        let key = unsafe { exportId.rawData() }
        var slot = exports[Bucket(CjoSpanHash(key, 0, UInt32(key.size)))]
        while (slot != ABSENT_CJO_SLOT) {
            let row = Row(slot)
            if (Matches(key, row.exportIdOff, row.exportIdLen)) { return row.wireDeclIndex }
            slot = row.nextExportSlot
        }
        return 0
    }

    public func EnumerateTopLevel(): ArrayList<UInt32> {
        let result = ArrayList<UInt32>()
        for (row in rows) {
            if ((row.flags & CJO_ELIGIBLE) != 0) { result.add(row.wireDeclIndex) }
        }
        return result
    }

    public func EnumerateAll(): WireRange<Int64> { return 1..rows.size + 1 }
}
