package cjcj::sema.GenericInstantiation

import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::sema.TypeManager

@Test
class MonoCatalogTest {
    @TestCase
    func parameterIdentityAndInsertionOrder(): Unit {
        let tm = TypeManager()
        let t = tm.GetGenericsTy(GenericParamDecl())
        let u = tm.GetGenericsTy(GenericParamDecl())
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let boolean = TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN)
        let decl = FuncDecl()
        let a = TypeSubst([(t, integer), (u, boolean)])
        let b = TypeSubst([(u, boolean), (t, integer)])
        let item = MonoItem(decl, a, "f", tm.GetFunctionTy([integer], boolean), None)
        let catalog = MonoCatalog()
        catalog.Add(item)
        catalog.Add(MonoItem(decl, b, "f", item.instTy, None))
        @Expect(catalog.items.size, 1)
        @Expect(refEq(catalog.FindFunc(decl, b).getOrThrow(), item))
        @Expect(catalog.FindNominal(decl, b).isNone())
        @Expect(catalog.Find(FuncDecl(), b).isNone())
        @Expect(catalog.Find(decl, TypeSubst([(u, integer), (t, boolean)])).isNone())
    }
}
