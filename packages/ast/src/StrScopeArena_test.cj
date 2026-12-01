package cjcj::ast

import std.sync.SyncCounter
import std.unittest.*
import std.unittest.testmacro.*

foreign {
    func CJ_MCC_getTypeByQualifiedName(name: CString): CPointer<UInt8>
}

@C
private struct StrScopeTypeInfo {
    var name: CPointer<UInt8> = CPointer<UInt8>()
    var kind: UInt8 = 0
    var flags: UInt8 = 0
    var fieldCount: UInt16 = 0
    var size: UInt32 = 0
    var bitmap: UIntNative = 0
}

public struct StrScopeReferenceControl {
    let payload: Array<UInt8> = [1]
}

private func StrScopeMetadata(name: String): StrScopeTypeInfo {
    var result = StrScopeTypeInfo()
    try (qualified = unsafe { LibC.mallocCString(name) }.asResource()) {
        let ptr = unsafe { CJ_MCC_getTypeByQualifiedName(qualified.value) }
        if (ptr.isNull()) { throw IllegalStateException("missing TypeInfo for " + name) }
        result = unsafe { CPointer<StrScopeTypeInfo>(ptr).read() }
    }
    return result
}

@Test
class StrScopeArenaTest {
    @TestCase
    func RuntimeLayout(): Unit {
        let empty = UIntNative(1) << (sizeOf<UIntNative>() * 8 - 1)
        for (name in ["StrId", "ScopeId", "StrSpan", "ScopeSlot", "Identifier", "SrcIdentifier"]) {
            let ti = StrScopeMetadata("cjcj/ast:" + name)
            println("${name} size=${ti.size} bitmap=${ti.bitmap}")
            @Expect(ti.bitmap, empty)
            if (name == "StrId" || name == "ScopeId") { @Expect(ti.size, 4u32) }
        }
        let control = Array<StrScopeReferenceControl>(1, repeat: StrScopeReferenceControl())
        @Expect(control[0].payload[0], 1u8)
        @Expect(StrScopeMetadata("cjcj/ast$test:StrScopeReferenceControl").bitmap != empty)
    }

    @TestCase
    func ForcedHashCollision(): Unit {
        let pool = StringInterner()
        let a = pool.InternHashed("cat".toArray(), 17)
        let b = pool.InternHashed("bat".toArray(), 17)
        @Expect(a.raw != b.raw)
        @Expect(pool.Materialize(a), "cat")
        @Expect(pool.Materialize(b), "bat")
        @Expect(pool.HashOf(a), pool.HashOf(b))
        @Expect(pool.InternHashed("cat".toArray(), 17).raw, a.raw)
        @Expect(pool.InternHashed("bat".toArray(), 17).raw, b.raw)
    }

    @TestCase
    func ConcurrentSpellingAndBlockGrowth(): Unit {
        let pool = StringInterner()
        let ready = SyncCounter(16)
        let workers = Array<Future<UInt32>>(16, { worker => spawn {
            let source = "[文é]".toArray()
            ready.dec()
            ready.waitUntilZero()
            let id = if (worker % 2 == 0) { pool.Intern("文é") } else { pool.InternBytes(source, 1, 5) }
            source[1] = 0
            for (i in 0..1100) {
                let value = "${worker}_${i}"
                let unique = pool.Intern(value)
                if (!pool.EqualsString(unique, value) || pool.ByteLen(id) != 5 || pool.Materialize(id) != "文é") {
                    throw IllegalStateException("incorrect concurrent spelling")
                }
            }
            id.raw
        } })
        let shared = workers[0].get()
        for (worker in workers) { @Expect(worker.get(), shared) }
        @Expect(pool.InternBytes([1], 1, 0).raw, StrId.EMPTY.raw)
        @Expect(pool.InternBytes("<invalid>".toArray(), 0, 9).raw, StrId.INVALID_IDENT.raw)
    }

    @TestCase
    func IdentifierSpellingAndPosition(): Unit {
        let id = Identifier()
        @Expect(id.Empty() && id.Valid() && id.ZeroPos())
        id.SetValue(INVALID_IDENTIFIER)
        @Expect(!id.Valid() && !id.Empty())
        @Expect(id.StrIdValue().raw, StrId.INVALID_IDENT.raw)
        var begin = Position(UInt64.Max, -17, 5, true)
        begin.Mark(PositionStatus.IGNORE)
        let end = Position(42, -17, 8)
        let raw = SrcIdentifier("abc", "`abc`", begin, end, true)
        @Expect(raw.GetRawText(), "`abc`")
        @Expect(raw.GetRawPos().column, 4)
        @Expect(raw.GetRawEndPos().column, 9)
        @Expect(raw.Begin().fileID, UInt64.Max)
        @Expect(raw.Begin().isCurFile)
        @Expect(match (raw.Begin().GetStatus()) { case PositionStatus.IGNORE => true; case _ => false })
        @Expect(raw.Length(), 3)
        @Expect(raw != id && raw != "ab" && raw == "abc")
        id.SetValue("ab")
        id.Append("c")
        @Expect(raw == id)
        @Expect(id + "d", "abcd")
        id.SetPos(begin, end)
        id.SetFileID(43)
        @Expect(id.End().fileID, 43u64)
        @Expect(id.Begin().fileID, 43u64)
        @Expect(id.ToString(), "abc, begin = (43, -17, 5), end = (43, -17, 8)")
        raw.SetRaw(false)
        @Expect(raw.GetRawText(), "abc")
        @Expect(raw.GetRawPos(), begin)
        @Expect(raw.GetRawEndPos(), end)
        raw.Clear()
        @Expect(raw.Empty() && raw.Valid() && raw.ZeroPos())
        @Expect(raw.End().fileID, 0u64)
        @Expect(raw.toString(), "")
    }

    @TestCase
    func ScopeNameParityAndPrefixOrder(): Unit {
        let arena = ScopeArena()
        let names = ["A", "a", "a0b", "a_b", "a0b_c", "a0b0c0d", "a0b0c_d_e", "", "0", "界0名_子"]
        for (name in names) {
            let id = arena.LookupOrIntern(name)
            let parent = if (name == "A") { "" } else if (name == "a") { "A" }
                else if (let Some(i) <- name.lastIndexOf(b'0')) { name[0..i] } else { "a" }
            let tail = if (let Some(i) <- name.lastIndexOf(b'_')) { name[0..i] } else { name }
            let gate = if (let Some(i) <- tail.lastIndexOf(b'0')) { tail[0..i] + "_" + tail[i + 1..] } else { "" }
            let child = if (let Some(i) <- name.indexOf(b'_')) { name[0..i] + "0" + name[i + 1..] } else { name }
            @Expect(arena.LookupOrIntern(name).raw, id.raw)
            @Expect(arena.ScopeName(id), name)
            @Expect(arena.ScopeName(arena.Parent(id)), parent)
            @Expect(GetParentScopeName(name), parent)
            @Expect(GetScopeNameWithoutTail(name), tail)
            @Expect(GetChildScopeName(name), child)
            @Expect(GetScopeGateName(name), gate)
            @Expect(arena.GateName(id), gate)
            @Expect(StringInterner.Global().Materialize(arena.NameId(id)), name)
            @Expect(StringInterner.Global().Materialize(arena.GateNameId(id)), gate)
        }
        @Expect(arena.LookupOrIntern("A").raw, ScopeId.GLOBAL_A.raw)
        @Expect(arena.LookupOrIntern("a").raw, ScopeId.TOPLEVEL.raw)
        let nested = arena.LookupOrIntern("a0b0c0d")
        @Expect(arena.Depth(nested), 4u16)
        @Expect(arena.IsAncestor(arena.LookupOrIntern("a0b"), nested))
        @Expect(!arena.IsAncestor(arena.LookupOrIntern("a0b_c"), nested))
        let legacy = Trie()
        let interned = Trie()
        for (name in ["a0b0d", "a0b", "a0b_c", "a0b0c0e", "a_b"]) {
            legacy.Insert(name)
            interned.Insert(arena.ScopeName(arena.LookupOrIntern(name)))
        }
        @Expect(interned.PrefixMatch("a0b").toArray(), legacy.PrefixMatch("a0b").toArray())
    }
}
