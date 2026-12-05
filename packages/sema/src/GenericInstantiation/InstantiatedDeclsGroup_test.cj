package cjcj::sema.GenericInstantiation

import cjcj::ast.*
import cjcj::sema.TypeManager
import std.unittest.*
import std.unittest.testmacro.*

@Test
class InstantiatedDeclsGroupTest {
    private func checkGroup(size: Int64): Unit {
        let catalog = MonoCatalog()
        let decl = FuncDecl()
        let t = TypeManager().GetGenericsTy(GenericParamDecl())
        let items = Array<MonoItem>(size, { i =>
            let ty = Ty(TypeKind.TYPE_UNIT)
            MonoItem(decl, TypeSubst([(t, ty)]), "f${i}", ty, None)
        })
        for (item in items) { catalog.Add(item) }
        for (i in 0..size) { catalog.Add(items[size - i - 1]) }
        let group = catalog.FindByGenericDecl(decl)
        @Assert(group.size, size)
        for (i in 0..size) { @Expect(refEq(group[i], items[i])) }
    }

    @TestCase
    func smallGroupDeduplicatesSpecializations(): Unit { checkGroup(2) }

    @TestCase
    func groupSpanningEightEntriesDeduplicatesSpecializations(): Unit { checkGroup(9) }

    @TestCase
    func largeGroupKeepsFirstInsertionOrder(): Unit { checkGroup(24) }
}
