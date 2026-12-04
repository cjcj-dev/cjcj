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
        let a = pool.InternHashed("cat".toArray(), 0, 3, 17)
        let b = pool.InternHashed("bat".toArray(), 0, 3, 17)
        @Expect(a.raw != b.raw)
        @Expect(pool.Materialize(a), "cat")
        @Expect(pool.Materialize(b), "bat")
        @Expect(pool.HashOf(a), pool.HashOf(b))
        @Expect(pool.InternHashed("cat".toArray(), 0, 3, 17).raw, a.raw)
        @Expect(pool.InternHashed("bat".toArray(), 0, 3, 17).raw, b.raw)
    }

    @TestCase
    func ByteSliceCollision(): Unit {
        let pool = StringInterner()
        let bytes = "cat[bat]cat".toArray()
        let cat = pool.Intern("cat")
        let hash = pool.HashOf(cat)
        let bat = pool.InternHashed(bytes, 4, 3, hash)
        @Expect(bat.raw != cat.raw)
        @Expect(pool.Materialize(bat), "bat")
        @Expect(pool.InternBytes(bytes, 8, 3).raw, cat.raw)
        @Expect(pool.InternHashed(bytes, 4, 3, hash).raw, bat.raw)
        @Expect(pool.InternBytes(bytes, 4, 3).raw, pool.Intern("bat").raw)
    }

    @TestCase
    func DeepScopeAndUnicodeParent(): Unit {
        let name = "a" + String.fromUtf8(Array<UInt8>(65535, repeat: b'0'))
        let parent = GetParentScopeName(name)
        @Expect(parent.size, 65535)
        @Expect(parent, name[0..65535])
        var rejected = false
        try { let _ = GetParentScopeName("界") }
        catch (_: IllegalArgumentException) { rejected = true }
        @Expect(rejected)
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
    func NewlyInternedScopeSurvivesPop(): Unit {
        let arena = ScopeArena()
        let id = arena.LookupOrIntern("a0x")
        var rejected = false
        try { arena.PopChild(id) }
        catch (_: IllegalStateException) { rejected = true }
        let other = arena.AppendChild(ScopeId.TOPLEVEL, "a0y")
        @Expect(rejected)
        @Expect(other.raw != id.raw)
        @Expect(arena.ScopeName(id), "a0x")
        @Expect(arena.ScopeName(other), "a0y")
    }

    @TestCase
    func ScopeNameParityAndPrefixOrder(): Unit {
        let arena = ScopeArena()
        let names = ["A", "a", "a0b", "a_b", "a0b_c", "a0b0c0d", "a0b0c_d_e", "", "0"]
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
        let unicode = arena.LookupOrIntern("界0名_子")
        @Expect(arena.ScopeName(arena.Parent(unicode)), "界")
        @Expect(arena.GateName(unicode), "界_名")
        @Expect(arena.ChildScopeName(unicode), "界0名0子")
        @Expect(arena.LookupOrIntern("A").raw, ScopeId.GLOBAL_A.raw)
        @Expect(arena.LookupOrIntern("a").raw, ScopeId.TOPLEVEL.raw)
        let active = arena.AppendChild(ScopeId.TOPLEVEL, "a0x")
        let inner = arena.AppendChild(active, "a0x0y")
        @Expect(arena.Parent(inner).raw, active.raw)
        @Expect(arena.PopChild(inner), "a0x")
        @Expect(arena.PopChild(active), "a")
        let sibling = arena.AppendChild(ScopeId.TOPLEVEL, "a0z")
        @Expect(arena.ScopeName(sibling), "a0z")
        @Expect(arena.PopChild(sibling), "a")
        let nested = arena.LookupOrIntern("a0b0c0d")
        @Expect(arena.Depth(nested), 4u32)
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

    @TestCase
    func ConcurrentLockFreeScopeReadsAcrossBlockGrowth(): Unit {
        let arena = ScopeArena()
        // Pre-populate across multiple 128-entry blocks (avoid '0' inside segment names, as '0' is SCOPE_NAME_SPLIT).
        let tags = Array<String>(300, { i => "s${i}".replace("0", "z") })
        let seeded = Array<ScopeId>(tags.size, { i =>
            arena.LookupOrIntern("a0${tags[i]}_t${tags[i]}")
        })
        let workers = Array<Future<Bool>>(8, { worker =>
            spawn {
                for (round in 0..4) {
                    if (worker == 0) {
                        let extraName = "a0grow${round + 1}0leaf_w${worker + 1}"
                        let extra = arena.LookupOrIntern(extraName)
                        if (arena.ScopeName(extra) != extraName) { return false }
                    }
                    for (i in 0..seeded.size) {
                        let id = seeded[i]
                        let tag = tags[i]
                        let expected = "a0${tag}_t${tag}"
                        if (arena.ScopeName(id) != expected) { return false }
                        if (arena.Depth(id) != 2u32) { return false }
                        if (arena.Parent(id).raw != ScopeId.TOPLEVEL.raw) { return false }
                        if (!arena.IsAncestor(ScopeId.TOPLEVEL, id)) { return false }
                        if (arena.WithoutTail(id) != "a0${tag}") { return false }
                        if (arena.GateName(id) != "a_${tag}") { return false }
                        if (arena.ChildScopeName(id) != "a0${tag}0t${tag}") { return false }
                    }
                }
                true
            }
        })
        for (w in workers) {
            @Expect(w.get())
        }
    }

    @TestCase
    func PopChildNeverReusesPoppedSlotIndicesUnderConcurrentReaders(): Unit {
        let arena = ScopeArena()
        let first = arena.AppendChild(ScopeId.TOPLEVEL, "a0popA")
        @Expect(arena.PopChild(first), "a")
        let second = arena.AppendChild(ScopeId.TOPLEVEL, "a0popB")
        @Expect(second.raw != first.raw)
        @Expect(arena.ScopeName(first), "a0popA")
        @Expect(arena.ScopeName(second), "a0popB")
        @Expect(arena.PopChild(second), "a")
        let reader = spawn {
            for (_ in 0..200) {
                if (arena.ScopeName(first) != "a0popA" || arena.ScopeName(second) != "a0popB") {
                    return false
                }
            }
            true
        }
        for (i in 0..200) {
            let tmp = arena.AppendChild(ScopeId.TOPLEVEL, "a0tmp${i + 1}".replace("0", "z"))
            let _ = arena.PopChild(tmp)
        }
        @Expect(reader.get())
    }
}
