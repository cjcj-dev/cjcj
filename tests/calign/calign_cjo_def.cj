package calign_cjo_def

@C
public struct PlainUnpacked {
    public var events: UInt32 = 0u32
    public var data: UInt64 = 0u64

    public init(events: UInt32, data: UInt64) {
        this.events = events
        this.data = data
    }
}

@C[packed]
public struct PackedEpoll {
    public var events: UInt32 = 0u32
    public var data: UInt64 = 0u64

    public init(events: UInt32, data: UInt64) {
        this.events = events
        this.data = data
    }
}

@C[packed: 2]
public struct PackedTwo {
    public var tag: UInt8 = 0u8
    public var data: UInt64 = 0u64

    public init(tag: UInt8, data: UInt64) {
        this.tag = tag
        this.data = data
    }
}

@C[align: 64]
public struct Aligned64 {
    public var tag: UInt8 = 0u8
    public var val: UInt32 = 0u32

    public init(tag: UInt8, val: UInt32) {
        this.tag = tag
        this.val = val
    }
}

@C[align: 64, packed]
public struct PackedAligned64 {
    public var events: UInt32 = 0u32
    public var data: UInt64 = 0u64

    public init(events: UInt32, data: UInt64) {
        this.events = events
        this.data = data
    }
}

public func makePackedEpollInDef(events: UInt32, data: UInt64): PackedEpoll {
    return PackedEpoll(events, data)
}

public func makePackedTwoInDef(tag: UInt8, data: UInt64): PackedTwo {
    return PackedTwo(tag, data)
}

public func makeAligned64InDef(tag: UInt8, val: UInt32): Aligned64 {
    return Aligned64(tag, val)
}

public func makePackedAligned64InDef(events: UInt32, data: UInt64): PackedAligned64 {
    return PackedAligned64(events, data)
}

public func verifyPackedEpollPairInDef(buf: CPointer<PackedEpoll>): Bool {
    let e0 = unsafe { buf.read(0) }
    let e1 = unsafe { buf.read(1) }
    return e0.events == 0x11223344u32 &&
        e0.data == 0x5566778899AABBCCu64 &&
        e1.events == 0xCAFEBABEu32 &&
        e1.data == 0x0102030405060708u64
}
