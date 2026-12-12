package cjcj::chir

import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
public class CHIRMetaCompactionTest {
    @TestCase
    public func transferBothAttributeWords(): Unit {
        for (sharedSource in [false, true]) {
            for (sharedDest in [false, true]) {
                let src = Base(sharedAttributes: sharedSource)
                let dst = Base(sharedAttributes: sharedDest)
                src.EnableAttr(Attribute.PRIVATE)
                src.EnableAttr(Attribute.FAST_NATIVE)
                src.EnableAttr(Attribute.SYSTEM_STACK)
                dst.EnableAttr(Attribute.PUBLIC)
                dst.EnableAttr(Attribute.NO_HEAP_ALLOC)
                dst.AppendAttrsFrom(src)
                @Expect(dst.TestAttr(Attribute.PUBLIC) && dst.TestAttr(Attribute.NO_HEAP_ALLOC), true)
                @Expect(dst.TestAttr(Attribute.PRIVATE) && dst.TestAttr(Attribute.SYSTEM_STACK), true)
                @Expect(dst.TestAttr(Attribute.FAST_NATIVE), true)
                dst.CopyAttrsFrom(src)
                @Expect(dst.TestAttr(Attribute.PUBLIC) || dst.TestAttr(Attribute.NO_HEAP_ALLOC), false)
                @Expect(dst.SnapshotAttrs().GetRawAttrs(), src.SnapshotAttrs().GetRawAttrs())
                @Expect(dst.SnapshotAttrs().GetHiAttrs(), src.SnapshotAttrs().GetHiAttrs())
                src.DisableAttr(Attribute.SYSTEM_STACK)
                dst.CopyAttrsFrom(dst)
                dst.AppendAttrsFrom(dst)
                @Expect(dst.TestAttr(Attribute.SYSTEM_STACK), true)
                @Expect(src.TestAttr(Attribute.SYSTEM_STACK), false)
            }
        }
    }

    @TestCase
    public func absentAnnotationsAndMutableAccess(): Unit {
        let def = CustomTypeDef("test", "Record")
        let member = MemberVarInfo("n", CHIRContext().GetInt64Ty())
        @Expect(def.GetAnnoInfoIfPresent().isNone(), true)
        @Expect(member.GetAnnoInfoIfPresent().isNone(), true)
        let _ = def.ToString()
        @Expect(def.GetAnnoInfoIfPresent().isNone(), true)
        let saved = def.GetAnnoInfo()
        saved.Add("Marker")
        @Expect(refEq(saved, def.GetAnnoInfo()), true)
        @Expect(def.GetAnnoInfo().GetAnnotations()[0], "Marker")
        @Expect(member.GetAnnoInfoIfPresent().isNone(), true)
        let named = AnnoInfo("factory", ArrayList<CustomAnnoInstance>(0))
        member.annoInfo = named
        @Expect(member.annoInfo.GetAnnoFactoryFuncMangledName(), "factory")
        def.SetAnnoInfo(named)
        @Expect(refEq(def.GetAnnoInfo(), named), true)
    }

    @TestCase
    public func concurrentMetadataAddsKeepBothWriters(): Unit {
        let info = AnnoInfo()
        let ctx = CHIRContext()
        let builder = CHIRBuilder(ctx)
        let first = ctx.GetClassTy(builder.CreateClassDef("test", "First"), ArrayList<Type>(0))
        let second = ctx.GetClassTy(builder.CreateClassDef("test", "Second"), ArrayList<Type>(0))
        let table = VTableInDef()
        let write = { ty: ClassType =>
            table.AddNewItemToTypeVTable(ty, ArrayList<VirtualMethodInfo>(0))
            for (_ in 0..64) { info.Add("Marker") }
        }
        let worker = spawn { write(first) }
        write(second)
        worker.get()
        @Expect(info.GetAnnotations().size, 128)
        @Expect(refEq(table.GetExpectedTypeVTable(first).GetSrcParentType().getOrThrow(), first), true)
        @Expect(refEq(table.GetExpectedTypeVTable(second).GetSrcParentType().getOrThrow(), second), true)
    }

    @TestCase
    public func missingVTableIsSharedWithoutAnIndex(): Unit {
        let ctx = CHIRContext()
        let def = CHIRBuilder(ctx).CreateClassDef("test", "Owner")
        let ty = ctx.GetClassTy(def, ArrayList<Type>(0))
        @Expect(def.GetVTableIfPresent().isNone(), true)
        let a = def.GetModifiableDefVTable()
        let b = VTableInDef()
        let missing = a.GetExpectedTypeVTable(ty)
        @Expect(refEq(missing, b.GetExpectedTypeVTable(ty)), true)
        @Expect(a.HasParentIndex(), false)
        var rejected = false
        try { let _ = missing.GetModifiableVirtualMethods() } catch (_: IllegalStateException) { rejected = true }
        @Expect(rejected, true)
        a.AddNewItemToTypeVTable(ty, ArrayList<VirtualMethodInfo>(0))
        @Expect(a.HasParentIndex(), true)
        @Expect(refEq(a.GetExpectedTypeVTable(ty).GetSrcParentType().getOrThrow(), ty), true)
        @Expect(b.GetExpectedTypeVTable(ty).IsEmpty(), true)
        @Expect(b.HasParentIndex(), false)
    }

    @TestCase
    public func emptyIteratorResultsAreIndependent(): Unit {
        let ctx = CHIRContext()
        let builder = CHIRBuilder(ctx)
        let _ = builder.CreatePackage("test")
        let fn = builder.CreateFunction(ctx.GetFuncTy(ArrayList<Type>(0), ctx.GetUnitTy()), "f", packageName: "test")
        let group = builder.CreateBlockGroup(fn)
        fn.InitBody(group)
        let block = builder.CreateBlock(group)
        let leaf = builder.CreateExit(None, block)
        let empty = ReadOnlyIterator.Iterate(leaf)
        empty.add(group)
        let nextSize = ReadOnlyIterator.Iterate(leaf).size
        let snapshotSize = SimpleIterator.Iterate(leaf).size
        empty.clear()
        @Expect(nextSize, 0)
        @Expect(snapshotSize, 0)

        let emptyGroup = builder.CreateBlockGroup(fn)
        ReadOnlyIterator.Iterate(emptyGroup).add(block)
        ReadOnlyIterator.Iterate(block).add(leaf)
        @Expect(ReadOnlyIterator.Iterate(emptyGroup).size, 0)
        @Expect(ReadOnlyIterator.Iterate(block).size, 0)
    }

    @TestCase
    public func readOnlyOrderMatchesSnapshots(): Unit {
        let ctx = CHIRContext()
        let builder = CHIRBuilder(ctx)
        let _ = builder.CreatePackage("test")
        let ft = ctx.GetFuncTy(ArrayList<Type>(0), ctx.GetUnitTy())
        let fn = builder.CreateFunction(ft, "f", packageName: "test")
        let group = builder.CreateBlockGroup(fn)
        fn.InitBody(group)
        let first = builder.CreateBlock(group)
        group.SetEntryBlock(first)
        let last = builder.CreateBlock(group)
        let lambda = builder.CreateLambda(ft, ft, first, identifier: "inner")
        first.AppendExpression(lambda)
        let body = builder.CreateBlockGroup(fn)
        lambda.InitBody(body)
        let inner = builder.CreateBlock(body)
        body.SetEntryBlock(inner)
        let a = builder.CreateExit(None, inner)
        inner.AppendExpression(a)
        let b = builder.CreateExit(None, last)
        last.AppendExpression(b)
        @Expect(refEq(ReadOnlyIterator.Iterate(group), group.GetBlocksRef()), true)
        @Expect(refEq(ReadOnlyIterator.Iterate(first), first.GetExpressionsRef()), true)
        @Expect(refEq(ReadOnlyIterator.Iterate(lambda), lambda.GetBlockGroupsRef().getOrThrow()), true)
        let snapshot = ArrayList<Int64>()
        let borrowed = ArrayList<Int64>()
        let pre = { e: Expression => snapshot.add(e.nodeId); VisitResult.CONTINUE }
        let post = { e: Expression => snapshot.add(-e.nodeId); VisitResult.CONTINUE }
        Visitor.Visit(fn, pre, post)
        let borrowedPre = { e: Expression => borrowed.add(e.nodeId); VisitResult.CONTINUE }
        let borrowedPost = { e: Expression => borrowed.add(-e.nodeId); VisitResult.CONTINUE }
        Visitor.Visit(ReadOnlyIterator(), fn, borrowedPre, borrowedPost)
        let expected: Array<Int64> = [lambda.nodeId, a.nodeId, -a.nodeId, -lambda.nodeId, b.nodeId, -b.nodeId]
        @Expect(borrowed.size, expected.size)
        @Expect(snapshot.size, expected.size)
        for (i in 0..expected.size) {
            @Expect(borrowed[i], expected[i])
            @Expect(borrowed[i], snapshot[i])
        }

        var rejected = false
        try {
            Visitor.ReadOnlyVisit(fn, { e =>
                if (refEq(e, a)) { inner.AppendExpression(builder.CreateExit(None, inner)) }
                VisitResult.CONTINUE
            })
        } catch (_: IllegalStateException) { rejected = true }
        @Expect(rejected, true)
        inner.GetExpressionsRef()[1].RemoveSelfFromBlock()

        // A rewrite callback on the default policy can append to the current
        // block. The appended sibling is not part of the active snapshot.
        let visited = ArrayList<Int64>()
        let rewrite: VisitExprActionFunc = { e =>
            visited.add(e.nodeId)
            if (refEq(e, lambda)) { first.AppendExpression(builder.CreateExit(None, first)) }
            VisitResult.CONTINUE
        }
        Visitor.Visit(fn, rewrite)
        @Expect(visited.size, 3)
        @Expect(visited[0], lambda.nodeId)
        @Expect(visited[1], a.nodeId)
        @Expect(visited[2], b.nodeId)
    }
}
