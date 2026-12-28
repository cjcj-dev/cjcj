package legacy

@C
public struct Result {
    let data: CPointer<UInt8>
    let size: Int64
    let success: Bool

    init(data: CPointer<UInt8>, size: Int64) {
        this.data = data
        this.size = size
        this.success = true
    }
}

// The result borrows the host's input. This library has no global cache.
@C
public func executeCHIRPlugins(data: CPointer<UInt8>, size: Int64): Result {
    println("legacy pre")
    Result(data, size)
}
