package cjcj::chir

import std.collection.*
import std.sync.SyncCounter
import std.unittest.*
import std.unittest.testmacro.*

foreign {
    func CJ_MCC_getTypeByQualifiedName(name: CString): CPointer<UInt8>
}

// Prefix of the native runtime's TypeInfo. The top bit marks an immediate
// bitmap; the remaining bits identify reference slots within the value.
@C
private struct DebugTypeInfoPrefix {
    var name: CPointer<UInt8> = CPointer<UInt8>()
    var kind: UInt8 = 0
    var flags: UInt8 = 0
    var fieldCount: UInt16 = 0
    var instanceSize: UInt32 = 0
    var bitmap: UIntNative = 0
}

@Test
class DebugLocationCompactionTest {
    @TestCase
    func nativeLayout(): Unit {
        try (name = unsafe { LibC.mallocCString("cjcj/chir:DebugLocation") }.asResource()) {
            let ptr = unsafe { CJ_MCC_getTypeByQualifiedName(name.value) }
            @Assert(!ptr.isNull())
            let ti = unsafe { CPointer<DebugTypeInfoPrefix>(ptr).read() }
            @Expect(ti.instanceSize, 24u32)
            @Expect(ti.bitmap, UIntNative(1) << (sizeOf<UIntNative>() * 8 - 1))
        }
    }

    @TestCase
    func canonicalIdsAndEquality(): Unit {
        let b = Position(UInt32.Max, 1)
        let e = Position(2, UInt32.Max)
        let root = DebugLocation("", UInt32.Max, b, e)
        let none = INVALID_LOCATION.InternedIds()
        @Expect(none[0], 0u32)
        @Expect(none[1], 0u32)
        @Expect(root.InternedIds()[0], 0u32)
        @Expect(root.InternedIds()[1], 1u32)
        let nested = ArrayList<Int64>([Int64.Min, Int64.Max])
        var left = DebugLocation("dir/a.cj", UInt32.Max, b, e, scopeInfo: nested)
        var other = DebugLocation("dir/a.cj", 0u32, b, e, scopeInfo: nested)
        @Expect(left.InternedIds()[0] != 0u32)
        @Expect(left.InternedIds()[1] >= 2u32)
        @Expect(left.InternedIds()[0], other.InternedIds()[0])
        @Expect(left.InternedIds()[1], other.InternedIds()[1])
        @Expect(left != other)
        other = left
        other.SetAbsPath("dir/b.cj")
        @Expect(left != other)
        other.SetAbsPath("dir/a.cj")
        @Expect(left == other)
        other.SetScopeInfo(ArrayList<Int64>([Int64.Max, Int64.Min]))
        @Expect(left != other)
        other.SetScopeInfo(nested)
        @Expect(left == other)
        other.SetBeginPos(Position(0, 1))
        @Expect(left != other)
        other.SetBeginPos(b)
        other.SetEndPos(Position(2, 0))
        @Expect(left != other)
        @Expect(left.GetFileName(), "a.cj")
        left.SetScopeInfo(ArrayList<Int64>([0]))
        left.SetAbsPath("")
        @Expect(left == root)
    }

    @TestCase
    func concurrentRoundTrips(): Unit {
        let ready = SyncCounter(16)
        let workers = Array<Future<DebugLocation>>(16, { worker =>
            spawn {
                ready.dec()
                ready.waitUntilZero()
                stressWorker(worker)
            }
        })
        let first = workers[0].get()
        for (worker in workers) { @Expect(worker.get() == first) }
    }

    private func stressWorker(worker: Int64): DebugLocation {
        let a = Position(1, 2)
        let b = Position(3, 4)
        let shared = DebugLocation("shared.cj", 0, a, b, scopeInfo: ArrayList<Int64>([0, -1]))
        for (i in 0..3125) {
            let n = if (i % 8 == 0) { 0 } else { 1 + worker * 3125 + i }
            let path = if (n == 0) { "shared.cj" } else { "stress/${n}.cj" }
            // Force collisions in the file-number cache while assigning >32K paths.
            let file = UInt32(worker * 1024)
            let scope = ArrayList<Int64>([n, -1])
            let loc = DebugLocation(path, file, a, b, scopeInfo: scope)
            if (loc.GetAbsPath() != path || loc.GetFileID() != file ||
                loc.GetBeginPos() != a || loc.GetEndPos() != b ||
                loc != DebugLocation(path, file, a, b, scopeInfo: scope)) {
                throw IllegalStateException("location mismatch at worker ${worker}, row ${i}")
            }
            let copy = loc.GetScopeInfo()
            if (copy.size != 2 || copy[0] != n || copy[1] != -1) {
                throw IllegalStateException("scope mismatch at worker ${worker}, row ${i}")
            }
        }
        return shared
    }
}
