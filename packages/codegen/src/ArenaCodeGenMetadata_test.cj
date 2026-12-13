package cjcj::codegen

import cjcj::chir.{ChirArenaPackage, Linkage, LinkageToInt}
import cjcj::chir.ser.{ChirArenaDeserializer, ChirArenaSerializer}
import std.collection.ArrayList

// Declaration annotations are read-only from outside chir. Serialize the real
// declarations, populate the empty Base.annos vectors and let the CR01 reader
// validate and load the sidecar. All offsets below are relative to the field.
private class AnnotatedWire {
    let bytes: ArrayList<UInt8>

    init(data: Array<UInt8>) { bytes = ArrayList<UInt8>(data) }

    private func Word(at: Int64): Int64 {
        var bits = 0u32
        for (i in 0..4) { bits |= UInt32(bytes[at + i]) << UInt32(8 * i) }
        // Shared vtables can follow their table, giving a negative signed offset.
        return if (bits > 0x7fffffffu32) { Int64(bits) - 0x100000000i64 } else { Int64(bits) }
    }

    private func PointTo(at: Int64, dest: Int64): Unit {
        let offset = dest - at
        for (i in 0..4) { bytes[at + i] = UInt8((offset >> (8 * i)) & 255) }
    }

    private func Field(table: Int64, index: Int64): Int64 {
        let slot = table - Word(table) + 4 + 2 * index
        let offset = Int64(bytes[slot]) + 256 * Int64(bytes[slot + 1])
        if (offset == 0) { throw IllegalStateException("absent CR01 fixture field") }
        return table + offset
    }

    private func Follow(at: Int64): Int64 { at + Word(at) }

    func Annotate(env: Bool, linkage: Linkage): Unit {
        // In CR01, class definitions reach the annotation table through the nominal
        // record. Symbols reach it through the global value and value records.
        let directory = Follow(Field(Word(0), if (env) { 10 } else { 6 }))
        for (i in 0..Word(directory)) {
            var table = Follow(directory + 4 + 4 * i)
            for (_ in 0..(if (env) { 2 } else { 3 })) { table = Follow(Field(table, 0)) }
            let tags = Field(table, 0)
            let offsets = Field(table, 1)
            let count = if (env) { 2u8 } else { 1u8 }
            PointTo(tags, bytes.size)
            // The union tags for LINK_TYPE_INFO and IS_AUTO_ENV_CLASS.
            bytes.add(all: [count, 0, 0, 0, 7, 5, 0, 0])
            PointTo(offsets, bytes.size)
            bytes.add(all: [count, 0, 0, 0])
            let entries = bytes.size
            bytes.add(all: Array<UInt8>(4 * Int64(count), repeat: 0))
            for (j in 0..Int64(count)) {
                // Both scalar annotations have one field at offset 4.
                bytes.add(all: [6u8, 0, 8, 0, 4, 0, 0, 0])
                PointTo(entries + 4 * j, bytes.size)
                let value = if (j == 0) { UInt8(LinkageToInt(linkage)) } else { 1u8 }
                bytes.add(all: [8u8, 0, 0, 0, value, 0, 0, 0])
            }
        }
    }
}

func WithAnnotations(pkg: ChirArenaPackage, env!: Bool, linkage!: Linkage): ChirArenaPackage {
    let buffer = ChirArenaSerializer.Serialize(pkg.ToWirePackage())
    try {
        let data = buffer.GetBufferPointer()
        let wire = AnnotatedWire(Array<UInt8>(buffer.size, { i => unsafe { data.read(i) } }))
        wire.Annotate(env, linkage)
        return ChirArenaPackage.BuildFromWirePackage(ChirArenaDeserializer.Deserialize(wire.bytes.toArray()))
    } finally { buffer.close() }
}
