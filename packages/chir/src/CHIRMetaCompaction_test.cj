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
}
