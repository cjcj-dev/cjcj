import calign_cjo_def.*

foreign func malloc(size: UIntNative): CPointer<UInt8>
foreign func free(ptr: CPointer<UInt8>): Unit

@C
struct OuterPacked1 {
    var lead: UInt8 = 0x7Fu8
    var inner: PackedEpoll = PackedEpoll(0u32, 0u64)
}

@C
struct OuterPacked2 {
    var lead: UInt8 = 0x7Fu8
    var inner: PackedTwo = PackedTwo(0u8, 0u64)
}

@C
struct OuterAligned64 {
    var lead: UInt8 = 0x7Fu8
    var inner: Aligned64 = Aligned64(0u8, 0u32)
}

func zeroBuf(raw: CPointer<UInt8>, len: Int64): Unit {
    for (i in 0..len) {
        unsafe { (raw + i).write(0u8) }
    }
}

func readU32LE(raw: CPointer<UInt8>, offset: Int64): UInt32 {
    let b0 = UInt32(unsafe { (raw + offset).read() })
    let b1 = UInt32(unsafe { (raw + offset + 1).read() }) << 8
    let b2 = UInt32(unsafe { (raw + offset + 2).read() }) << 16
    let b3 = UInt32(unsafe { (raw + offset + 3).read() }) << 24
    return b0 | b1 | b2 | b3
}

func readU64LE(raw: CPointer<UInt8>, offset: Int64): UInt64 {
    let lo = UInt64(readU32LE(raw, offset))
    let hi = UInt64(readU32LE(raw, offset + 4)) << 32
    return lo | hi
}

main(): Int64 {
    // 1. Direct sizeOf<T>() and alignOf<T>() across .cjo package import
    if (sizeOf<PlainUnpacked>() != 16 || alignOf<PlainUnpacked>() != 8) { return 10 }
    if (sizeOf<PackedEpoll>() != 12 || alignOf<PackedEpoll>() != 1) { return 11 }
    if (sizeOf<PackedTwo>() != 10 || alignOf<PackedTwo>() != 2) { return 12 }
    if (sizeOf<Aligned64>() != 64 || alignOf<Aligned64>() != 64) { return 13 }
    if (sizeOf<PackedAligned64>() != 64 || alignOf<PackedAligned64>() != 64) { return 14 }

    // 2. Outer @C struct layouts in importing package (verifies imported field alignment & padding)
    if (alignOf<OuterPacked1>() != 1 || sizeOf<OuterPacked1>() != 13) { return 21 }
    if (alignOf<OuterPacked2>() != 2 || sizeOf<OuterPacked2>() != 12) { return 22 }
    if (alignOf<OuterAligned64>() != 64 || sizeOf<OuterAligned64>() != 128) { return 23 }

    let raw = unsafe { malloc(256) }
    if (raw.isNull()) { return 99 }

    // 3. PlainUnpacked positive control: events @ +0, data @ +8, stride = 16
    zeroBuf(raw, 64)
    let plain = PlainUnpacked(0x11223344u32, 0x5566778899AABBCCu64)
    unsafe { CPointer<PlainUnpacked>(raw).write(plain) }
    if (readU32LE(raw, 0) != 0x11223344u32 || readU64LE(raw, 8) != 0x5566778899AABBCCu64) {
        unsafe { free(raw) }
        return 30
    }

    // 4. @C[packed] PackedEpoll: events @ +0, data @ +4, stride = 12 (including index 1!)
    zeroBuf(raw, 64)
    let ep0 = makePackedEpollInDef(0x11223344u32, 0x5566778899AABBCCu64)
    let ep1 = PackedEpoll(0xCAFEBABEu32, 0x0102030405060708u64)
    if (ep0.events != 0x11223344u32 || ep0.data != 0x5566778899AABBCCu64) {
        unsafe { free(raw) }
        return 31
    }
    let epPtr = CPointer<PackedEpoll>(raw)
    if (unsafe { (epPtr + 1).toUIntNative() - raw.toUIntNative() } != 12) {
        unsafe { free(raw) }
        return 32
    }
    unsafe {
        epPtr.write(0, ep0)
        epPtr.write(1, ep1)
    }
    if (readU32LE(raw, 0) != 0x11223344u32 ||
        readU64LE(raw, 4) != 0x5566778899AABBCCu64 ||
        readU32LE(raw, 12) != 0xCAFEBABEu32 ||
        readU64LE(raw, 16) != 0x0102030405060708u64 ||
        !verifyPackedEpollPairInDef(epPtr)) {
        unsafe { free(raw) }
        return 33
    }

    // 5. @C[packed: 2] PackedTwo: tag @ +0, data @ +1, stride = 10, OuterPacked2.inner @ +2
    zeroBuf(raw, 64)
    let p2 = makePackedTwoInDef(0xA5u8, 0x1122334455667788u64)
    if (p2.tag != 0xA5u8 || p2.data != 0x1122334455667788u64) {
        unsafe { free(raw) }
        return 41
    }
    let p2Ptr = CPointer<PackedTwo>(raw)
    if (unsafe { (p2Ptr + 1).toUIntNative() - raw.toUIntNative() } != 10) {
        unsafe { free(raw) }
        return 42
    }
    unsafe { p2Ptr.write(p2) }
    if (unsafe { raw.read() } != 0xA5u8 || readU64LE(raw, 1) != 0x1122334455667788u64) {
        unsafe { free(raw) }
        return 43
    }
    zeroBuf(raw, 64)
    var outer2 = OuterPacked2()
    outer2.inner = p2
    unsafe { CPointer<OuterPacked2>(raw).write(outer2) }
    if (unsafe { raw.read() } != 0x7Fu8 ||
        unsafe { (raw + 2).read() } != 0xA5u8 ||
        readU64LE(raw, 3) != 0x1122334455667788u64) {
        unsafe { free(raw) }
        return 44
    }

    // 6. @C[align: 64] Aligned64: tag @ +0, val @ +4, stride = 64, OuterAligned64.inner @ +64
    let mask64: UIntNative = 63
    let alignedAddr = (raw.toUIntNative() + mask64) & (!mask64)
    let alignedRaw = unsafe { raw + Int64(alignedAddr - raw.toUIntNative()) }
    zeroBuf(alignedRaw, 128)
    let a64 = makeAligned64InDef(0x5Au8, 0xDEADBEEFu32)
    if (a64.tag != 0x5Au8 || a64.val != 0xDEADBEEFu32) {
        unsafe { free(raw) }
        return 51
    }
    let a64Ptr = CPointer<Aligned64>(alignedRaw)
    if (unsafe { (a64Ptr + 1).toUIntNative() - alignedRaw.toUIntNative() } != 64) {
        unsafe { free(raw) }
        return 52
    }
    unsafe { a64Ptr.write(a64) }
    if (unsafe { alignedRaw.read() } != 0x5Au8 || readU32LE(alignedRaw, 4) != 0xDEADBEEFu32) {
        unsafe { free(raw) }
        return 53
    }
    zeroBuf(alignedRaw, 128)
    var outer64 = OuterAligned64()
    outer64.inner = a64
    unsafe { CPointer<OuterAligned64>(alignedRaw).write(outer64) }
    if (unsafe { alignedRaw.read() } != 0x7Fu8 ||
        unsafe { (alignedRaw + 64).read() } != 0x5Au8 ||
        readU32LE(alignedRaw, 68) != 0xDEADBEEFu32) {
        unsafe { free(raw) }
        return 54
    }

    // 7. @C[align: 64, packed] PackedAligned64: events @ +0, data @ +4, stride = 64
    zeroBuf(alignedRaw, 128)
    let pa64 = makePackedAligned64InDef(0x89ABCDEFu32, 0x0F1E2D3C4B5A6978u64)
    if (pa64.events != 0x89ABCDEFu32 || pa64.data != 0x0F1E2D3C4B5A6978u64) {
        unsafe { free(raw) }
        return 61
    }
    let pa64Ptr = CPointer<PackedAligned64>(alignedRaw)
    if (unsafe { (pa64Ptr + 1).toUIntNative() - alignedRaw.toUIntNative() } != 64) {
        unsafe { free(raw) }
        return 62
    }
    unsafe { pa64Ptr.write(pa64) }
    if (readU32LE(alignedRaw, 0) != 0x89ABCDEFu32 || readU64LE(alignedRaw, 4) != 0x0F1E2D3C4B5A6978u64) {
        unsafe { free(raw) }
        return 63
    }

    unsafe { free(raw) }
    println("calign cjo layout ok")
    return 0
}
