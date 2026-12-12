public func rawProbe(input: Array<UInt8>): UInt8 {
    unsafe {
        let handle = acquireArrayRawData(input)
        try {
            handle.pointer.read(0)
        } finally {
            releaseArrayRawData(handle)
        }
    }
}

private var readBack: (Array<UInt8>) -> UInt8 = rawProbe

main(): Int64 {
    if (readBack([37u8]) == 37u8) { return 0 }
    return 1
}
