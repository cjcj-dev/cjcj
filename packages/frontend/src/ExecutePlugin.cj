package cjcj::frontend

import cjcj::chir.{ChirArenaPackage, ChirArenaWirePackage}
import cjcj::chir.ser.{ChirArenaDeserializer, ChirArenaSerializer}
import cjcj::macro_pkg.{CloseSymbolTable, GetMethodPointer, OpenSymbolTable, RuntimeHandle}
import cjcj::flatbuffers.DetachedBuffer

@C
struct PluginResult {
    let data: CPointer<UInt8>
    let size: Int64
    let success: Bool

    init(data!: CPointer<UInt8> = CPointer<UInt8>(), size!: Int64 = 0, success!: Bool = false) {
        this.data = data
        this.size = size
        this.success = success
    }
}

class ExecutePlugin <: Resource {
    private var handle: RuntimeHandle = RuntimeHandle()
    private var serializedData: DetachedBuffer = DetachedBuffer()
    private var pluginResult: PluginResult = PluginResult()

    ~init() {
        if (handle.opened) {
            let _ = CloseSymbolTable(handle)
        }
    }

    public func isClosed(): Bool { return !handle.opened && serializedData.isClosed() }

    public func close(): Unit {
        // ExecutePlugin.cpp:18-23: close the library before destroying its input owner.
        try {
            if (handle.opened) {
                let _ = CloseSymbolTable(handle)
                handle = RuntimeHandle()
            }
        } finally {
            pluginResult = PluginResult()
            serializedData.close()
        }
    }

    func SerializePackage(pkg: ChirArenaWirePackage): Bool {
        return SetSerializedData(ChirArenaSerializer.Serialize(pkg))
    }

    private func SetSerializedData(data: DetachedBuffer): Bool {
        serializedData.close()
        pluginResult = PluginResult()
        serializedData = data
        return !serializedData.isEmpty()
    }

    func Execute(pluginPath: String): Bool {
        handle = OpenSymbolTable(pluginPath)
        if (!handle.opened) {
            return false
        }
        let functionPointer = GetMethodPointer(handle, "executeCHIRPlugins")
        if (functionPointer.isNull()) {
            return false
        }
        let execute = CFunc<(CPointer<UInt8>, Int64) -> PluginResult>(functionPointer)
        return Execute({ data, size => unsafe { execute(data, size) } })
    }

    func Execute(execute: (CPointer<UInt8>, Int64) -> PluginResult): Bool {
        if (serializedData.isEmpty()) { return false }
        pluginResult = execute(serializedData.GetBufferPointer(), serializedData.size)
        return pluginResult.success
    }

    func DeserializePluginResult(): Option<ChirArenaPackage> {
        if (!pluginResult.success) { return None }
        try {
            return Some(ChirArenaDeserializer.DeserializePackage(pluginResult.data, pluginResult.size))
        } catch (_: Exception) {
            return None
        }
    }

    func FreeCachedData(): Bool {
        let functionPointer = GetMethodPointer(handle, "freeSerializedMemory")
        if (functionPointer.isNull()) {
            // A pass-through legacy plugin may return the borrowed input
            // directly. Only the host owns this allocation.
            return pluginResult.data.toUIntNative() == serializedData.GetBufferPointer().toUIntNative()
        }
        let freeSerializedMemory = CFunc<() -> Unit>(functionPointer)
        unsafe { freeSerializedMemory() }
        pluginResult = PluginResult()
        return true
    }
}
