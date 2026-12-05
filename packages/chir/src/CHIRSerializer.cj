package cjcj::chir

import cjcj::flatbuffers.DetachedBuffer

public class CHIRSerializer {
    public static func Serialize(pkg: ChirArenaWirePackage): DetachedBuffer {
        return ChirArenaSerializer.Serialize(pkg)
    }

    public static func Serialize(pkg: ChirArenaWirePackage, filename: String): Unit {
        ChirArenaSerializer.Serialize(pkg, filename)
    }

    // Compatibility for callers that still construct legacy package fixtures.
    public static func Serialize(pkg: Package): DetachedBuffer {
        return ChirArenaSerializer.SerializeLegacyPackage(pkg)
    }
}
