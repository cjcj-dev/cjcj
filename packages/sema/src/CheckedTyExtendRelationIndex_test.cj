package cjcj::sema

import cjcj::ast.*
import std.unittest.*
import std.unittest.testmacro.*

// Each call yields a type variable owned by its own GenericParamDecl, so no two results
// are SameTy and every recorded child shows up as a separate boxed type.
private func freshRelationTy(tm: TypeManager): Ty {
    return tm.GetGenericsTy(GenericParamDecl())
}

@Test
class CheckedTyExtendRelationIndexTest {
    @TestCase
    func repeatedRecordKeepsOneBoxedTy(): Unit {
        let tm = TypeManager()
        let child = freshRelationTy(tm)
        let target = freshRelationTy(tm)
        tm.RecordUsedExtend(child, target)
        tm.RecordUsedExtend(child, target)
        tm.RecordUsedExtend(child, target)
        @Expect(tm.GetAllBoxedTys().size, 1)
        @Expect(refEq(tm.GetAllBoxedTys()[0], child))
    }

    @TestCase
    func distinctAndSwappedPairsAreAllRecorded(): Unit {
        let tm = TypeManager()
        let first = freshRelationTy(tm)
        let second = freshRelationTy(tm)
        let third = freshRelationTy(tm)
        tm.RecordUsedExtend(first, second)
        tm.RecordUsedExtend(third, second)
        // (second, first) shares both objects with (first, second) but is a different relation.
        tm.RecordUsedExtend(second, first)
        @Expect(tm.GetAllBoxedTys().size, 3)
        @Expect(refEq(tm.GetAllBoxedTys()[0], first))
        @Expect(refEq(tm.GetAllBoxedTys()[1], third))
        @Expect(refEq(tm.GetAllBoxedTys()[2], second))
    }

    @TestCase
    func clearDropsIdentityIndex(): Unit {
        let tm = TypeManager()
        let child = freshRelationTy(tm)
        let target = freshRelationTy(tm)
        tm.RecordUsedExtend(child, target)
        tm.ClearRecordUsedExtends()
        @Expect(tm.GetAllBoxedTys().size, 0)
        // A stale index entry would make this record return early and box nothing.
        tm.RecordUsedExtend(child, target)
        @Expect(tm.GetAllBoxedTys().size, 1)
    }

    @TestCase
    func takeBodyUsageDropsIdentityIndexAndPublishes(): Unit {
        let worker = TypeManager()
        let parent = TypeManager()
        let child = freshRelationTy(worker)
        let target = freshRelationTy(worker)
        worker.RecordUsedExtend(child, target)
        let publish = worker.TakeBodyUsage()
        @Expect(worker.GetAllBoxedTys().size, 0)
        // The worker starts its next body with an empty relation list and an empty index.
        worker.RecordUsedExtend(child, target)
        @Expect(worker.GetAllBoxedTys().size, 1)
        publish(parent)
        @Expect(parent.GetAllBoxedTys().size, 1)
        @Expect(refEq(parent.GetAllBoxedTys()[0], child))
    }

    @TestCase
    func mergeIsIdempotentAndIndexesMergedRelations(): Unit {
        let worker = TypeManager()
        let parent = TypeManager()
        let first = freshRelationTy(worker)
        let second = freshRelationTy(worker)
        let target = freshRelationTy(worker)
        worker.RecordUsedExtend(first, target)
        worker.RecordUsedExtend(second, target)
        parent.MergeBodyUsage(worker)
        parent.MergeBodyUsage(worker)
        @Expect(parent.GetAllBoxedTys().size, 2)
        parent.RecordUsedExtend(first, target)
        parent.RecordUsedExtend(second, target)
        @Expect(parent.GetAllBoxedTys().size, 2)
        parent.ClearRecordUsedExtends()
        parent.RecordUsedExtend(first, target)
        @Expect(parent.GetAllBoxedTys().size, 1)
    }
}
