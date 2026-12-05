package cjcj::ast

public enum WasmJsGlobal {
    | ROOT
    | OBJECT(String)
}

// The source arguments remain on Annotation for source locations, traversal and hashing.
public struct WasmJsAnnotationInfo {
    public var name: Option<String> = None
    public var moduleName: Option<String> = None
    public var globalObject: Option<WasmJsGlobal> = None
    public var property: Bool = false
    public var getter: Bool = false
    public var setter: Bool = false
    public var ignore: Bool = false
    public var isAsync: Bool = false

    public init() {}
}
