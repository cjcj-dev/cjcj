package cjcj::ast

import std.unittest.*
import std.unittest.testmacro.*


@C
private struct SlotTypeInfo {
    var name: CPointer<UInt8> = CPointer<UInt8>()
    var kind: UInt8 = 0
    var flags: UInt8 = 0
    var fieldCount: UInt16 = 0
    var size: UInt32 = 0
    var bitmap: UIntNative = 0
}

public struct SlotReferenceControl {
    let payload: Array<UInt8> = [1]
}

private func SlotMetadata(name: String): SlotTypeInfo {
    var result = SlotTypeInfo()
    try (qualified = unsafe { LibC.mallocCString(name) }.asResource()) {
        let ptr = unsafe { CJ_MCC_getTypeByQualifiedName(qualified.value) }
        if (ptr.isNull()) { throw IllegalStateException("missing TypeInfo for " + name) }
        result = unsafe { CPointer<SlotTypeInfo>(ptr).read() }
    }
    return result
}

@Test
class SymbolArenaTest {
    @TestCase
    func RuntimeLayout(): Unit {
        let empty = UIntNative(1) << (sizeOf<UIntNative>() * 8 - 1)
        for (name in ["SymbolId", "SymbolSlot"]) {
            let ti = SlotMetadata("cjcj/ast:" + name)
            println("${name} size=${ti.size} bitmap=${ti.bitmap}")
            @Expect(ti.bitmap, empty)
            if (name == "SymbolId") { @Expect(ti.size, 4u32) }
        }
        let control = Array<SlotReferenceControl>(1, repeat: SlotReferenceControl())
        @Expect(control[0].payload[0], 1u8)
        let bitmap = SlotMetadata("cjcj/ast$test:SlotReferenceControl").bitmap
        println("SlotReferenceControl bitmap=${bitmap}")
        @Expect(bitmap != empty)
    }

    @TestCase
    func sortKeyPublicationSurvivesWordGrowth(): Unit {
        let published = SymbolSortKeyPublication()
        @Expect(!published.Contains(1))
        published.Publish(1)
        published.Publish(64)
        published.Publish(129)
        @Expect(published.Contains(1))
        @Expect(published.Contains(64))
        @Expect(published.Contains(129))
        @Expect(!published.Contains(65))
    }

    @TestCase
    func EqualFieldIdsKeepDistinctSymbols(): Unit {
        let arena = SymbolArena()
        let a = Symbol("overload")
        let b = Symbol("overload")
        @Assert(a.hashID == b.hashID)
        @Expect(a.symbolId != b.symbolId && a.symbolId != SymbolId.INVALID)
        let first = arena.AddSymbol(a)
        let second = arena.AddSymbol(b)
        arena.AddPosting(first, second)
        arena.AddPosting(first, first)
        @Expect(first != second)
        @Expect(arena.PostingsOf(first)[0].raw, b.symbolId.raw)
        @Expect(arena.PostingsOf(first)[1].raw, a.symbolId.raw)
    }

    @TestCase
    func MutatingMetadataPreservesMembership(): Unit {
        let arena = SymbolArena()
        let sym = Symbol(7, "foo", CreateRefExpr("foo"), 3, "scope")
        let id = sym.symbolId
        @Expect(refEq(sym.id.getOrThrow(), sym))
        arena.AddSymbol(sym)
        arena.AddPosting(id, id)
        sym.hashID = HashID(88, 2)
        sym.hashID.fieldID = 99
        @Expect(arena.PostingsOf(sym.symbolId)[0].raw, id.raw)
        sym.scopeLevel = 9
        sym.astKind = ASTKind.FUNC_DECL
        @Expect(sym.symbolId.raw, id.raw)
        @Expect(arena.Contains(id))
        @Expect(arena.AddSymbol(sym).raw, id.raw)
        let slot = arena.Slot(id)
        @Expect(slot.symbolId, id.raw)
        @Expect(slot.hash64, 88u64)
        @Expect(slot.fieldID, 99u32)
        @Expect(slot.postingCount, 1u32)
        @Expect(slot.scopeLevel, 9u32)
        @Expect(slot.astKindRaw, UInt16(ASTKindIndex(ASTKind.FUNC_DECL)))
        let other = Symbol()
        sym.id = other
        @Expect(refEq(sym.id.getOrThrow(), other))
        sym.id = sym
        @Expect(refEq(sym.id.getOrThrow(), sym))
        sym.id = None
        @Expect(sym.id.isNone())
        let children = sym.children
        children.add(other)
        @Expect(refEq(sym.children, children) && refEq(sym.children[0], other))
    }

    @TestCase
    func OrderedEdgesAndSnapshotDeletion(): Unit {
        let arena = SymbolArena()
        let ids = Array<SymbolId>(5, { i => arena.AddSymbol(Symbol("s${i}", node: CreateRefExpr("s"))) })
        arena.AddChild(ids[0], ids[3])
        arena.AddChild(ids[1], ids[4])
        arena.AddPosting(ids[1], ids[2])
        arena.AddChild(ids[0], ids[2])
        arena.AddPosting(ids[0], ids[2])
        arena.AddPosting(ids[0], ids[3])
        @Expect(arena.Slot(ids[3]).parentSymbolId, ids[0].raw)
        let left = arena.SnapshotView()
        let right = arena.SnapshotView()
        @Expect(left.Delete(ids[2]))
        @Expect(!left.Delete(ids[2]) && !left.Contains(ids[2]))
        @Expect(right.Contains(ids[2]) && arena.Contains(ids[2]))
        @Expect(left.ChildrenOf(ids[0]).size, 1)
        @Expect(left.ChildrenOf(ids[0])[0].raw, ids[3].raw)
        @Expect(left.PostingsOf(ids[0]).size, 1)
        @Expect(left.PostingsOf(ids[0])[0].raw, ids[3].raw)
        @Expect(right.ChildrenOf(ids[0])[0].raw, ids[3].raw)
        @Expect(right.ChildrenOf(ids[0])[1].raw, ids[2].raw)
        @Expect(arena.PostingsOf(ids[0])[0].raw, ids[2].raw)
        @Expect(arena.PostingsOf(ids[0])[1].raw, ids[3].raw)
        @Expect(left.Delete(ids[0]))
        @Expect(left.ChildrenOf(ids[0]).isEmpty() && left.PostingsOf(ids[0]).isEmpty())
    }
}
