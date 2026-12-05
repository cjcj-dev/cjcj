package cjcj::sema

import cjcj::ast.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class BoxUsageIndexTest {
    @TestCase
    func usedExtendsAreListedOnceInFirstUseOrder(): Unit {
        let tm = TypeManager()
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let boolean = TypeManager.GetBoolTy()
        let target = tm.GetGenericsTy(GenericParamDecl())
        let firstExtend = ExtendDecl()
        let sharedExtend = ExtendDecl()
        tm.UpdateBuiltInTyExtendDecl(integer, firstExtend)
        tm.UpdateBuiltInTyExtendDecl(integer, sharedExtend)
        tm.UpdateBuiltInTyExtendDecl(boolean, sharedExtend)
        tm.RecordUsedExtend(integer, target)
        @Expect(tm.GetBoxUsedExtends().size, 2)
        // sharedExtend is already listed; the second child must not list it again.
        tm.RecordUsedExtend(boolean, target)
        @Expect(tm.GetBoxUsedExtends().size, 2)
        @Expect(refEq(tm.GetBoxUsedExtends()[0], firstExtend))
        @Expect(refEq(tm.GetBoxUsedExtends()[1], sharedExtend))
        @Expect(tm.GetAllBoxedTys().size, 2)
        @Expect(refEq(tm.GetAllBoxedTys()[0], integer))
        @Expect(refEq(tm.GetAllBoxedTys()[1], boolean))
    }

    @TestCase
    func clearDropsUsedExtendAndBoxedTyIndexes(): Unit {
        let tm = TypeManager()
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let target = tm.GetGenericsTy(GenericParamDecl())
        let extension = ExtendDecl()
        tm.UpdateBuiltInTyExtendDecl(integer, extension)
        tm.RecordUsedExtend(integer, target)
        @Expect(tm.GetBoxUsedExtends().size, 1)
        tm.ClearRecordUsedExtends()
        @Expect(tm.GetBoxUsedExtends().size, 0)
        @Expect(tm.GetAllBoxedTys().size, 0)
        // Stale index entries would keep both lists empty here.
        tm.RecordUsedExtend(integer, target)
        @Expect(tm.GetBoxUsedExtends().size, 1)
        @Expect(tm.GetAllBoxedTys().size, 1)
    }

    @TestCase
    func takeBodyUsageResetsIndexesAndMergeDeduplicates(): Unit {
        let worker = TypeManager()
        let parent = TypeManager()
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let target = worker.GetGenericsTy(GenericParamDecl())
        let extension = ExtendDecl()
        worker.UpdateBuiltInTyExtendDecl(integer, extension)
        worker.RecordUsedExtend(integer, target)
        let publish = worker.TakeBodyUsage()
        @Expect(worker.GetBoxUsedExtends().size, 0)
        @Expect(worker.GetAllBoxedTys().size, 0)
        worker.RecordUsedExtend(integer, target)
        @Expect(worker.GetBoxUsedExtends().size, 1)
        @Expect(worker.GetAllBoxedTys().size, 1)
        // The same extend and type reach the parent twice: once per published body.
        publish(parent)
        parent.MergeBodyUsage(worker)
        @Expect(parent.GetBoxUsedExtends().size, 1)
        @Expect(refEq(parent.GetBoxUsedExtends()[0], extension))
        @Expect(parent.GetAllBoxedTys().size, 1)
        @Expect(refEq(parent.GetAllBoxedTys()[0], integer))
    }

    @TestCase
    func usageSnapshotsKeepLaterWorkerRecordsOutOfEarlierPublication(): Unit {
        let worker = TypeManager()
        let parent = TypeManager()
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let boolean = TypeManager.GetBoolTy()
        let empty = worker.TakeBodyUsage()
        worker.RecordUsedGenericExtend(integer)
        let first = worker.TakeBodyUsage()
        let extension = ExtendDecl()
        extension.generic = Generic()
        worker.RecordUsedGenericExtend(boolean, extendDecl: extension)
        empty(parent)
        @Expect(parent.GetAllBoxedTys().isEmpty())
        first(parent)
        @Expect(parent.GetAllBoxedTys().size, 1)
        @Expect(refEq(parent.GetAllBoxedTys()[0], integer))
        @Expect(parent.FindTyUsedExtends(boolean).isNone())
        worker.TakeBodyUsage()(parent)
        @Expect(refEq(parent.GetTyUsedExtends(boolean)[0], extension))
    }

    @TestCase
    func boxedNonGenericDeclIsListedOncePerBody(): Unit {
        let tm = TypeManager()
        let parent = TypeManager()
        let cd = ClassDecl()
        let classTy = tm.GetClassTy(cd, [TypeManager.GetBoolTy()])
        let firstTarget = tm.GetGenericsTy(GenericParamDecl())
        let secondTarget = tm.GetGenericsTy(GenericParamDecl())
        tm.RecordUsedExtend(classTy, firstTarget)
        tm.RecordUsedExtend(classTy, secondTarget)
        @Expect(tm.GetBoxedNonGenericDecls().size, 1)
        @Expect(refEq(tm.GetBoxedNonGenericDecls()[0], cd))
        let publish = tm.TakeBodyUsage()
        @Expect(tm.GetBoxedNonGenericDecls().size, 0)
        // A stale decl id would keep the next body's list empty.
        tm.RecordUsedExtend(classTy, firstTarget)
        @Expect(tm.GetBoxedNonGenericDecls().size, 1)
        publish(parent)
        parent.MergeBodyUsage(tm)
        @Expect(parent.GetBoxedNonGenericDecls().size, 1)
        @Expect(refEq(parent.GetBoxedNonGenericDecls()[0], cd))
    }
}
