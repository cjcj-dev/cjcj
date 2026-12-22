package cjcj::sema

import std.collection.ArrayList
import cjcj::ast.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class MemberSignatureTest {
    @TestCase
    func cloneCopiesModalConflicts(): Unit {
        let first = FuncDecl()
        let second = FuncDecl()
        let original = MemberSignature(decl: first)
        original.shouldBeImplemented = true
        original.modalConflicts.add(first)
        original.modalConflicts.add(second)
        let copy = original.Clone()

        @Expect(copy.shouldBeImplemented)
        @Assert(copy.modalConflicts.size, 2)
        @Expect(refEq(copy.modalConflicts[0], first))
        @Expect(refEq(copy.modalConflicts[1], second))
        copy.modalConflicts.clear()
        @Expect(original.modalConflicts.size, 2)
    }

    @TestCase
    func cloneKeepsIndependentEntriesAndSignatureState(): Unit {
        let intTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let boolTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN)
        let original = MemberMap()
        let first = MemberSignature(ty: intTy)
        let second = MemberSignature(ty: boolTy)
        first.upperBounds.add(TySet([intTy]))
        first.inconsistentTypes.Add(boolTy)
        first.replaceOther = true
        original.Add("beta", first)
        original.Add("alpha", MemberSignature(ty: None))
        original.Add("beta", second)
        let copy = original.Clone()

        @Assert(copy.Size(), 3)
        @Expect(copy.Names().toArray(), ["alpha", "beta"])
        let overloads = copy.Get("beta")
        @Assert(overloads.size, 2)
        @Expect(refEq(overloads[0].ty.getOrThrow(), intTy))
        @Expect(refEq(overloads[1].ty.getOrThrow(), boolTy))
        @Expect(overloads[0].replaceOther)
        @Expect(overloads[0].upperBounds[0].Contains(intTy))
        @Expect(overloads[0].inconsistentTypes.Contains(boolTy))
        @Expect(!refEq(copy.entries[1], original.entries[1]))
        overloads[0].replaceOther = false
        overloads[0].upperBounds[0].Add(boolTy)
        overloads[0].inconsistentTypes.Clear()
        copy.Remove(0)
        @Expect(first.replaceOther)
        @Expect(!first.upperBounds[0].Contains(boolTy))
        @Expect(first.inconsistentTypes.Contains(boolTy))
        @Expect(original.Names().toArray(), ["alpha", "beta"])
    }

    @TestCase
    func queryPreservesOverloadOrderAcrossInsertRemoveAndClear(): Unit {
        let members = MemberMap()
        let first = MemberSignature(ty: None)
        let second = MemberSignature(ty: None)
        let third = MemberSignature(ty: None)
        members.Add("z", MemberSignature(ty: None))
        members.Add("mid", first)
        members.Add("a", MemberSignature(ty: None))
        members.Add("mid", second)
        members.Add("middle", MemberSignature(ty: None))
        members.Add("mid", third)
        members.Add("", MemberSignature(ty: None))
        @Expect(members.Names().toArray(), ["", "a", "mid", "middle", "z"])
        let overloads = members.Get("mid")
        @Assert(overloads.size, 3)
        @Expect(refEq(overloads[0], first))
        @Expect(refEq(overloads[1], second))
        @Expect(refEq(overloads[2], third))
        members.Remove(3)
        @Assert(members.Get("mid").size, 2)
        @Expect(refEq(members.Get("mid")[1], third))
        @Expect(members.Get("mi").isEmpty())
        @Expect(members.Get("zz").isEmpty())
        members.Clear()
        members.Add("mid", second)
        @Expect(members.Names().toArray(), ["mid"])
        @Assert(members.Get("mid").size, 1)
        @Expect(refEq(members.Get("mid")[0], second))
    }

    @TestCase
    func orderedFilterVisitsEachEntryOnceAndKeepsOverloadOrder(): Unit {
        let members = MemberMap()
        let signatures = Array<MemberSignature>(6, { _ => MemberSignature(ty: None) })
        for (i in [5, 1, 0, 2, 3, 4]) {
            members.Add(if (i == 0) { "a" } else if (i == 5) { "z" } else { "overload" }, signatures[i])
        }
        let borrowed = ArrayList<MemberMapEntry>()
        for (entry in members.OrderedEntries()) { borrowed.add(entry) }
        let visited = [0i64]
        members.RemoveEntriesIf({ entry =>
            @Expect(refEq(entry, borrowed[visited[0]]))
            @Expect(refEq(entry.signature, signatures[visited[0]]))
            visited[0]++
            false
        })
        @Expect(visited[0], 6)
        @Expect(members.Size(), 6)
        visited[0] = 0
        members.RemoveEntriesIf({ entry =>
            @Expect(refEq(entry, borrowed[visited[0]]))
            visited[0]++
            visited[0] == 3 || visited[0] == 4 || entry.name == "z"
        })
        @Expect(visited[0], 6)
        @Expect(members.Size(), 3)
        @Expect(members.Names().toArray(), ["a", "overload"])
        let left = ArrayList<MemberMapEntry>()
        for (entry in members.OrderedEntries()) { left.add(entry) }
        @Assert(left.size, 3)
        for (i in 0..3) {
            @Expect(refEq(left[i], borrowed[[0, 1, 4][i]]))
        }
    }

    @TestCase
    func publicEntriesSnapshotCannotChangeMapStructure(): Unit {
        let members = MemberMap()
        let signature = MemberSignature(ty: None)
        members.Add("original", signature)
        let snapshot = members.entries
        snapshot[0].name = "renamed"
        snapshot[0].signature = MemberSignature(ty: None)
        snapshot.clear()
        @Expect(members.Size(), 1)
        @Expect(members.Names().toArray(), ["original"])
        @Expect(members.entries[0].name, "original")
        @Expect(refEq(members.Get("original")[0], signature))
        @Expect(members.Get("renamed").isEmpty())
    }
}
