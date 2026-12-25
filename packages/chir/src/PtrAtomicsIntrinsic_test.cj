package cjcj::chir

import std.unittest.*
import std.unittest.testmacro.*

@Test
public class PtrAtomicsIntrinsicTest {
    @TestCase
    public func RecognizesAllRawPointerAtomicsAndFencesAsHeadlessIntrinsics(): Unit {
        let cases: Array<(String, IntrinsicKind, String)> = [
            ("ptrAtomicLoad", IntrinsicKind.PTR_ATOMIC_LOAD, "PTR_ATOMIC_LOAD"),
            ("ptrAtomicStore", IntrinsicKind.PTR_ATOMIC_STORE, "PTR_ATOMIC_STORE"),
            ("ptrAtomicSwap", IntrinsicKind.PTR_ATOMIC_SWAP, "PTR_ATOMIC_SWAP"),
            ("ptrAtomicCas", IntrinsicKind.PTR_ATOMIC_CAS, "PTR_ATOMIC_CAS"),
            ("ptrAtomicCasVal", IntrinsicKind.PTR_ATOMIC_CAS_VAL, "PTR_ATOMIC_CAS_VAL"),
            ("ptrAtomicCasWeak", IntrinsicKind.PTR_ATOMIC_CAS_WEAK, "PTR_ATOMIC_CAS_WEAK"),
            ("ptrAtomicCasWeakVal", IntrinsicKind.PTR_ATOMIC_CAS_WEAK_VAL, "PTR_ATOMIC_CAS_WEAK_VAL"),
            ("ptrAtomicFetchAdd", IntrinsicKind.PTR_ATOMIC_FETCH_ADD, "PTR_ATOMIC_FETCH_ADD"),
            ("ptrAtomicFetchSub", IntrinsicKind.PTR_ATOMIC_FETCH_SUB, "PTR_ATOMIC_FETCH_SUB"),
            ("ptrAtomicFetchAnd", IntrinsicKind.PTR_ATOMIC_FETCH_AND, "PTR_ATOMIC_FETCH_AND"),
            ("ptrAtomicFetchOr", IntrinsicKind.PTR_ATOMIC_FETCH_OR, "PTR_ATOMIC_FETCH_OR"),
            ("ptrAtomicFetchXor", IntrinsicKind.PTR_ATOMIC_FETCH_XOR, "PTR_ATOMIC_FETCH_XOR"),
            ("atomicFence", IntrinsicKind.ATOMIC_FENCE, "ATOMIC_FENCE"),
            ("compilerFence", IntrinsicKind.COMPILER_FENCE, "COMPILER_FENCE"),
            ("ptrVolatileRead", IntrinsicKind.PTR_VOLATILE_READ, "PTR_VOLATILE_READ"),
            ("ptrVolatileWrite", IntrinsicKind.PTR_VOLATILE_WRITE, "PTR_VOLATILE_WRITE"),
            ("ptrReadAligned", IntrinsicKind.PTR_READ_ALIGNED, "PTR_READ_ALIGNED"),
            ("ptrWriteAligned", IntrinsicKind.PTR_WRITE_ALIGNED, "PTR_WRITE_ALIGNED"),
            ("ptrFromAddr", IntrinsicKind.PTR_FROM_ADDR, "PTR_FROM_ADDR")
        ]

        // Existing CR01 ordinals must remain unchanged.
        @Expect(ArenaIntrinsicOrdinal(IntrinsicKind.REGISTER_FINALIZER), 367u16)

        var expectedOrdinal: UInt16 = 368u16
        for ((sourceName, kind, enumName) in cases) {
            let headless = LookupHeadlessIntrinsicKind(sourceName)
            @Expect(headless.isSome(), true)
            @Expect(headless.getOrThrow() == kind, true)

            let fromRtMem = LookupPackageIntrinsicKind("rt_mem", sourceName)
            @Expect(fromRtMem.isSome(), true)
            @Expect(fromRtMem.getOrThrow() == kind, true)

            let fromRtZgc = LookupPackageIntrinsicKind("rt.zgc", sourceName)
            @Expect(fromRtZgc.isSome(), true)
            @Expect(fromRtZgc.getOrThrow() == kind, true)

            @Expect(IntrinsicKindName(kind), enumName)
            @Expect(IntrinsicKindToString(kind), sourceName)
            @Expect(CHIRIntrinsicKindFromName(enumName) == kind, true)

            let ord = ArenaIntrinsicOrdinal(kind)
            @Expect(ord, expectedOrdinal)
            @Expect(ArenaIntrinsicKind(ord) == kind, true)
            expectedOrdinal += 1u16
        }
        @Expect(CHIRFB_INTRINSIC_KIND_MAX, expectedOrdinal - 1u16)
    }
}
