package cjcj::sema.GenericInstantiation

import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::mangle.BaseMangler
import cjcj::option.{GlobalOptions, OptimizationLevel}
import cjcj::sema.TypeManager

@Test
class MonoCatalogTest {
    @TestCase
    func substitutedRawArrayDimensions(): Unit {
        let tm = TypeManager()
        let t = tm.GetGenericsTy(GenericParamDecl())
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let array = tm.GetArrayTy(t, 2u64)
        let subst = TypeSubst([(t, tm.GetArrayTy(integer, 3u64))])
        let concrete = tm.GetInstantiatedTy(array, subst)
        @Assert(refEq(concrete, tm.GetArrayTy(integer, 5u64)))

        let (fn, param) = arrayFunction(array)
        let mangler = BaseMangler()
        let actual = mangler.MangleDeclWithSubst(fn, subst)
        param.SetTy(concrete)
        @Expect(actual, mangler.Mangle(fn))
    }

    @TestCase
    func cyclicRawArrayElementSubstitutions(): Unit {
        let tm = TypeManager()
        let t = tm.GetGenericsTy(GenericParamDecl())
        let u = tm.GetGenericsTy(GenericParamDecl())
        let (fn, _) = arrayFunction(tm.GetArrayTy(t, 1u64))
        let mangler = BaseMangler()
        @ExpectThrows[IllegalArgumentException](mangler.MangleDeclWithSubst(fn, TypeSubst([(t, t)])))
        @ExpectThrows[IllegalArgumentException](mangler.MangleDeclWithSubst(fn, TypeSubst([(t, u), (u, t)])))
    }

    private func arrayFunction(array: Ty): (FuncDecl, FuncParam) {
        let param = FuncParam()
        let params = FuncParamList()
        params.params.add(param)
        let body = FuncBody()
        body.paramLists.add(params)
        let fn = FuncDecl()
        fn.identifier = SrcIdentifier("accept")
        fn.fullPackageName = "arrays"
        fn.funcBody = body
        param.SetTy(array)
        return (fn, param)
    }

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

    // Generic types keep one layout and one dispatch table, so their members stay uniform as well.
    @TestCase
    func sourceFunctionsInstantiationPolicy(): Unit {
        let generic = { outer: ?Decl, imported: Bool =>
            let fn = FuncDecl()
            fn.EnableAttr(Attribute.GENERIC)
            fn.outerDecl = outer
            if (imported) {
                fn.EnableAttr(Attribute.IMPORTED)
                fn.annotations.add(Annotation("Frozen", AstAnnotationKind.FROZEN, Position()))
            }
            fn
        }
        let plainClass = ClassDecl()
        let genericClass = ClassDecl()
        genericClass.EnableAttr(Attribute.GENERIC)
        let function = generic(None, false)
        let imported = generic(None, true)

        let opts = GlobalOptions()
        @Expect(InstantiationPolicy(opts).RequireInstantiation(function), false)
        opts.instantiateSourceFunctions = true
        let policy = InstantiationPolicy(opts)
        @Expect(policy.RequireInstantiation(function), true)
        @Expect(policy.RequireInstantiation(generic(plainClass, false)), true)
        @Expect(policy.RequireInstantiation(generic(genericClass, false)), false)
        @Expect(policy.RequireInstantiation(genericClass), false)
        @Expect(policy.RequireInstantiation(imported), false)
        opts.optimizationLevel = OptimizationLevel.O2
        @Expect(InstantiationPolicy(opts).RequireInstantiation(imported), true)
    }

    @TestCase
    func interfaceDefaultMethodInstantiationPolicy(): Unit {
        let iface = InterfaceDecl()
        iface.EnableAttr(Attribute.GENERIC)
        iface.EnableAttr(Attribute.IMPORTED)

        let defaultFn = FuncDecl()
        defaultFn.outerDecl = iface
        defaultFn.EnableAttr(Attribute.DEFAULT)
        defaultFn.EnableAttr(Attribute.IMPORTED)
        let defaultBody = FuncBody()
        defaultBody.body = Block()
        defaultFn.funcBody = defaultBody

        let abstractFn = FuncDecl()
        abstractFn.outerDecl = iface
        abstractFn.EnableAttr(Attribute.ABSTRACT)
        abstractFn.EnableAttr(Attribute.IMPORTED)
        abstractFn.funcBody = FuncBody()

        let mutDefaultFn = FuncDecl()
        mutDefaultFn.outerDecl = iface
        mutDefaultFn.EnableAttr(Attribute.DEFAULT)
        mutDefaultFn.EnableAttr(Attribute.MUT)
        mutDefaultFn.EnableAttr(Attribute.IMPORTED)
        let mutBody = FuncBody()
        mutBody.body = Block()
        mutDefaultFn.funcBody = mutBody

        let o2Opts = GlobalOptions()
        o2Opts.optimizationLevel = OptimizationLevel.O2
        let o2Policy = InstantiationPolicy(o2Opts)
        let o0Policy = InstantiationPolicy()

        @Expect(o2Policy.RequireInstantiation(iface), false)
        @Expect(o2Policy.RequireInstantiation(abstractFn), false)
        @Expect(o2Policy.RequireInstantiation(defaultFn), true)
        @Expect(o2Policy.RequireInstantiation(mutDefaultFn), false)
        @Expect(o0Policy.RequireInstantiation(defaultFn), false)
        @Expect(o0Policy.RequireInstantiation(mutDefaultFn), false)
    }
}
