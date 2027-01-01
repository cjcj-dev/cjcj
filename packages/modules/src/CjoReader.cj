package cjcj::modules

import cjcj::flatbuffers.{VerifierOptions, VerifierTemplate, VerifyCjoPackage}
import std.math.trailingZeros
import std.sync.AtomicInt64

// Clear the lowest set bit after each visit, preserving wire order.
func ForEachCjoWireAttrBit(word: UInt64, base: Int64, visit: (Int64) -> Unit): Unit {
    var rest = word
    while (rest != 0u64) {
        visit(base + trailingZeros(rest))
        rest &= rest - 1u64
    }
}

// Keep these loads beside the reader so optimized CJO reads can inline them.
// Callers check the full width before reading from the array view.
extend Array<UInt8> {
    @OverflowWrapping
    unsafe func ReadCjoU16Unchecked(pos: Int64): UInt16 {
        return UInt16(this[pos]) | (UInt16(this[pos + 1]) << 8)
    }

    @OverflowWrapping
    unsafe func ReadCjoU32Unchecked(pos: Int64): UInt32 {
        return UInt32(this[pos]) | (UInt32(this[pos + 1]) << 8) |
            (UInt32(this[pos + 2]) << 16) | (UInt32(this[pos + 3]) << 24)
    }

    @OverflowWrapping
    unsafe func ReadCjoU64Unchecked(pos: Int64): UInt64 {
        return UInt64(this.ReadCjoU32Unchecked(pos)) | (UInt64(this.ReadCjoU32Unchecked(pos + 4)) << 32)
    }
}

public class CjoFlatBuffer {
    public let data: Array<UInt8>

    public init(data: Array<UInt8>) {
        this.data = data
    }

    public func RootTable(): Int64 {
        if (data.size < 8 || data[4] != b'C' || data[5] != b'J' || data[6] != b'O' || data[7] != b'F') {
            return -1
        }
        let root = Int64(ReadU32(0))
        return if (IsInBounds(root, 4)) { root } else { -1 }
    }

    public func TableField(table: Int64, slot: Int64): Int64 {
        return TableField(table, TableVTable(table), slot)
    }

    @OverflowWrapping
    func TableVTable(table: Int64): (Int64, Int64) {
        if (!IsInBounds(table, 4)) {
            return (-1, 0)
        }
        let vtable = table - Int64(unsafe { Int32(data.ReadCjoU32Unchecked(table)) })
        if (!IsInBounds(vtable, 4)) {
            return (-1, 0)
        }
        return (vtable, Int64(unsafe { data.ReadCjoU16Unchecked(vtable) }))
    }

    func TableField(table: Int64, vtable: (Int64, Int64), slot: Int64): Int64 {
        let (vtableOffset, vtableSize) = vtable
        if (slot < 0 || slot > vtableSize - 2) {
            return -1
        }
        let fieldOffset = Int64(ReadU16(vtableOffset + slot))
        if (fieldOffset == 0) {
            return -1
        }
        let fieldPos = table + fieldOffset
        return if (IsInBounds(fieldPos, 1)) { fieldPos } else { -1 }
    }

    public func OffsetField(table: Int64, slot: Int64): Int64 {
        return Indirect(TableField(table, slot))
    }

    public func VectorField(table: Int64, slot: Int64): Int64 {
        let target = OffsetField(table, slot)
        return if (IsInBounds(target, 4)) { target } else { -1 }
    }

    public func StringField(table: Int64, slot: Int64): String {
        return StringField(table, TableVTable(table), slot)
    }

    func StringField(table: Int64, vtable: (Int64, Int64), slot: Int64): String {
        return StringAt(Indirect(TableField(table, vtable, slot)))
    }

    public func U8Field(table: Int64, slot: Int64, defaultValue: UInt8): UInt8 {
        let pos = TableField(table, slot)
        return if (pos >= 0) { data[pos] } else { defaultValue }
    }

    public func U16Field(table: Int64, slot: Int64, defaultValue: UInt16): UInt16 {
        let pos = TableField(table, slot)
        return if (pos >= 0) { ReadU16(pos) } else { defaultValue }
    }

    public func U32Field(table: Int64, slot: Int64, defaultValue: UInt32): UInt32 {
        let pos = TableField(table, slot)
        return if (pos >= 0) { ReadU32(pos) } else { defaultValue }
    }

    public func I32Field(table: Int64, slot: Int64, defaultValue: Int64): Int64 {
        let pos = TableField(table, slot)
        return if (pos >= 0) { ReadI32(pos) } else { defaultValue }
    }

    public func I64Field(table: Int64, slot: Int64, defaultValue: Int64): Int64 {
        let pos = TableField(table, slot)
        return if (pos >= 0) { ReadI64(pos) } else { defaultValue }
    }

    public func VectorLength(vector: Int64): Int64 {
        return Int64(ReadU32(vector))
    }

    public func VectorU32(vector: Int64, index: Int64): UInt32 {
        let pos = vector + 4 + index * 4
        return ReadU32(pos)
    }

    public func VectorU64(vector: Int64, index: Int64): UInt64 {
        let pos = vector + 4 + index * 8
        return ReadU64(pos)
    }

    public func VectorBool(vector: Int64, index: Int64): Bool {
        let pos = vector + 4 + index
        return pos >= 0 && pos < data.size && data[pos] != 0u8
    }

    public func VectorOffsetElement(vector: Int64, index: Int64): Int64 {
        let pos = vector + 4 + index * 4
        return Indirect(pos)
    }

    public func U64At(pos: Int64): UInt64 {
        return ReadU64(pos)
    }

    public func U32At(pos: Int64): UInt32 {
        return ReadU32(pos)
    }

    func U16At(pos: Int64): UInt16 {
        return ReadU16(pos)
    }

    public func I32At(pos: Int64): Int64 {
        return ReadI32(pos)
    }

    @OverflowWrapping
    public func StringAt(pos: Int64): String {
        if (!IsInBounds(pos, 4)) {
            return ""
        }
        let len = Int64(unsafe { data.ReadCjoU32Unchecked(pos) })
        let start = pos + 4
        if (len == 0 || !IsInBounds(start, len)) {
            return ""
        }
        // The verifier checks the wire layout, and callers can retain mutable aliases of data.
        return String.fromUtf8(data.slice(start, len))
    }

    public func VerifyPackageBuffer(): Bool {
        if (!VerifyCjoPackage(data) || !VerifyImportExtensions()) { return false }
        // Enforce the mode values and parameter arity after wire verification.
        let types = VectorField(RootTable(), 18)
        var options = VerifierOptions()
        options.maxDepth = UInt32(FB_MAX_DEPTH)
        options.maxTables = UInt32(FB_MAX_TABLES)
        let verifier = VerifierTemplate(data, opts: options)
        for (index in 0..VectorLength(types)) {
            if (!PackageFormat_SemaTy(data, VectorOffsetElement(types, index)).VerifyFunctionModes(verifier)) {
                return false
            }
        }
        return true
    }

    private func VerifyImportExtensions(): Bool {
        let allFileImports = VectorField(RootTable(), 16)
        for (fileIndex in 0..VectorLength(allFileImports)) {
            let imports = VectorOffsetElement(allFileImports, fileIndex)
            let specs = VectorField(imports, 4)
            for (index in 0..VectorLength(specs)) {
                if (!VerifyImportSpecImplicitAdd(data, VectorOffsetElement(specs, index))) {
                    return false
                }
            }
        }
        return true
    }

    public func Indirect(pos: Int64): Int64 {
        if (!IsInBounds(pos, 4)) {
            return -1
        }
        let target = pos + Int64(unsafe { data.ReadCjoU32Unchecked(pos) })
        return if (IsInBounds(target, 1)) { target } else { -1 }
    }

    @OverflowWrapping
    private func IsInBounds(pos: Int64, width: Int64): Bool {
        return pos >= 0 && width >= 0 && pos <= data.size - width
    }

    private func ReadU16(pos: Int64): UInt16 {
        if (!IsInBounds(pos, 2)) {
            return 0u16
        }
        return unsafe { data.ReadCjoU16Unchecked(pos) }
    }

    private func ReadU32(pos: Int64): UInt32 {
        if (!IsInBounds(pos, 4)) {
            return 0u32
        }
        return unsafe { data.ReadCjoU32Unchecked(pos) }
    }

    private func ReadU64(pos: Int64): UInt64 {
        if (!IsInBounds(pos, 8)) {
            return 0u64
        }
        return unsafe { data.ReadCjoU64Unchecked(pos) }
    }

    @OverflowWrapping
    private func ReadI32(pos: Int64): Int64 {
        return Int64(Int32(ReadU32(pos)))
    }

    @OverflowWrapping
    private func ReadI64(pos: Int64): Int64 {
        return Int64(ReadU64(pos))
    }
}

struct CjoFlatDecl {
    let index: UInt32
    let table: Int64
    let kind: UInt16

    init(row: CjoDeclIndexSlot) {
        index = row.wireDeclIndex
        table = Int64(row.tableOffset)
        kind = row.kind
    }
}

// Bumped whenever an export map loses entries or the maps are cleared; export maps otherwise only
// gain entries, so an imported reference resolved under the current value still resolves the same.
let CJO_EXPORT_EPOCH: AtomicInt64 = AtomicInt64(0)
