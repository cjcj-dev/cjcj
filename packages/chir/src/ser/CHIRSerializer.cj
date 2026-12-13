package cjcj::chir.ser

import cjcj::chir.*
import cjcj::flatbuffers.DetachedBuffer

public class CHIRSerializer {
    public static func Serialize(pkg: ChirArenaWirePackage): DetachedBuffer {
        return ChirArenaSerializer.Serialize(pkg)
    }

    // Compatibility for callers that still construct legacy package fixtures.
    public static func Serialize(pkg: Package): DetachedBuffer {
        return ChirArenaSerializer.SerializeLegacyPackage(pkg)
    }
}
