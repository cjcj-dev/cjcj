package cjcj::utils

import std.env.{getVariable, removeVariable, setVariable}
import std.runtime.gc
import std.unittest.*
import std.unittest.testmacro.*

// Keep the entire 64 MiB batch reachable until this function returns.
private func temporaryHeapBatch(): UInt64 {
    let batch = Array<Array<UInt8>>(1024, { i => Array<UInt8>(65536, repeat: UInt8(i % 256)) })
    var sum = 0u64
    for (chunk in batch) { sum += UInt64(chunk[chunk.size - 1]) }
    return sum
}

@Test
class PhaseReleaseHeapTest {
    @TestCase
    func disabledReturnsZero(): Unit {
        let key = "CJCJ_PHASE_RELEASE_HEAP"
        let previous = getVariable(key)
        try {
            setVariable(key, "0")
            @Assert(temporaryHeapBatch(), 130560u64)
            gc(heavy: true)
            @Expect(ReleasePhaseFreeHeap(phase: "test"), 0u64)
        } finally {
            if (let Some(value) <- previous) { setVariable(key, value) } else { removeVariable(key) }
        }
    }

    @TestCase
    func releaseAfterCollection(): Unit {
        @Assert(temporaryHeapBatch(), 130560u64)
        gc(heavy: true)
        let key = "CJCJ_PHASE_RELEASE_HEAP_KEEP_MB"
        let previous = getVariable(key)
        try {
            setVariable(key, (UInt64(UIntNative.Max) / (1024 * 1024)).toString())
            @Assert(ReleasePhaseFreeHeap(phase: "keep"), 0u64)
        } finally {
            if (let Some(value) <- previous) { setVariable(key, value) } else { removeVariable(key) }
        }
        let released = ReleasePhaseFreeHeap(phase: "test")
        // A portable run can legitimately reclaim zero. The two runtime controls
        // select a known symbol table and a heap with reclaimable granules.
        match (getVariable("CJCJ_TEST_PHASE_RELEASE_EXPECT")) {
            case Some("positive") => @Expect(released > 0)
            case Some("zero") => @Expect(released, 0u64)
            case _ => ()
        }
    }
}
