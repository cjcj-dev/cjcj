package cjcj::chir.ser

import cjcj::chir.*

public class CHIRDeserializer {
    private init() {}

    public static func DeserializeArena(data: Array<UInt8>): ChirArenaWirePackage {
        return ChirArenaDeserializer.Deserialize(data)
    }

    public static func DeserializeArena(fileName: String): ChirArenaWirePackage {
        return ChirArenaDeserializer.Deserialize(fileName)
    }

}
