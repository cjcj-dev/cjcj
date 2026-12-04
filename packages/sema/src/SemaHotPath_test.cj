package cjcj::sema

import cjcj::ast.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class SemaHotPathTest {
    @TestCase
    func singleHopGenericRenameReturnsTarget(): Unit {
        let tm = TypeManager()
        let source = tm.GetGenericsTy(GenericParamDecl())
        let target = tm.GetGenericsTy(GenericParamDecl())
        let mapping = TypeSubst([(source, target)])
        @Expect(refEq(tm.GetInstantiatedTy(source, mapping), target))
        let cd = ClassDecl()
        @Expect(refEq(tm.GetInstantiatedTy(tm.GetClassTy(cd, [source]), mapping), tm.GetClassTy(cd, [target])))
    }

    @TestCase
    func genericChainsAndCyclesStillResolveThroughWalk(): Unit {
        let tm = TypeManager()
        let source = tm.GetGenericsTy(GenericParamDecl())
        let middle = tm.GetGenericsTy(GenericParamDecl())
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let chain = TypeSubst([(source, middle), (middle, integer)])
        @Expect(refEq(tm.GetInstantiatedTy(source, chain), integer))
        let cycle = TypeSubst([(source, middle), (middle, source)])
        @Expect(refEq(tm.GetInstantiatedTy(source, cycle), source))
        let selfLoop = TypeSubst([(source, source)])
        @Expect(refEq(tm.GetInstantiatedTy(source, selfLoop), source))
    }

    @TestCase
    func placeholderSubtypeQueriesAreNotMemoized(): Unit {
        let tm = TypeManager()
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let scope = TyVarScope(tm)
        let placeholderTy = tm.AllocTyVar()
        let withPlaceholder = tm.GetTupleTy([placeholderTy])
        // Arity mismatch: IsTupleSubtype rejects on size before any element is unified.
        let concrete = tm.GetTupleTy([integer, integer])
        @Assert(withPlaceholder.HasPlaceholder())
        let base = tm.SemaQueryCacheSize()
        @Expect(!tm.IsSubtype(concrete, withPlaceholder))
        @Expect(tm.SemaQueryCacheSize(), base)
        @Expect(!tm.IsSubtype(concrete, withPlaceholder))
        @Expect(tm.SemaQueryCacheSize(), base)
        scope.Close()
    }

    @TestCase
    func concreteSubtypeMissesAreStillMemoized(): Unit {
        let tm = TypeManager()
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let boolean = TypeManager.GetBoolTy()
        let leftTuple = tm.GetTupleTy([integer])
        let rightTuple = tm.GetTupleTy([boolean])
        let base = tm.SemaQueryCacheSize()
        @Expect(!tm.IsSubtype(leftTuple, rightTuple))
        let grown = tm.SemaQueryCacheSize()
        @Expect(grown > base)
        @Expect(!tm.IsSubtype(leftTuple, rightTuple))
        @Expect(tm.SemaQueryCacheSize(), grown)
    }
}
