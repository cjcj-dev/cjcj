package cjcj::chir.tests

import cjcj::chir.translate.{ArenaAST2CHIR, ArenaASTFixture}
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.{Attribute as AstAttr, CallExpr, ClassBody, ClassDecl, ClassTy, CreateRefExpr, CreateRefType,
    Package as AstPackage, ExtendDecl, IntersectionTy, UnionTy, VarDecl}

@Test
class ArenaImportedBodiesTest {
    @TestCase
    func unusedImportedSignaturesDoNotScheduleOptionalBodies(): Unit {
        let f = ArenaASTFixture()
        let lower = ArenaAST2CHIR(f.sources,
            directImportedPkgs: ArrayList<AstPackage>([AstPackage("provider")]), chirOptOverO2: true)
        let getter = f.Add("getter", [f.Integer(1)], f.intTy)
        let frozen = f.Add("frozen", [f.Integer(2)], f.intTy)
        let constant = f.Add("constant", [f.Integer(3)], f.intTy)
        for (fn in [getter, frozen, constant]) {
            fn.EnableAttr(AstAttr.IMPORTED)
            fn.fullPackageName = "provider"
        }
        getter.isInline = true
        frozen.isFrozen = true
        constant.isConst = true
        @Expect(!lower.NeedsImportedFunctionBody(getter))
        @Expect(!lower.NeedsImportedFunctionBody(frozen))
        @Expect(lower.NeedsImportedFunctionBody(constant))
    }

    @TestCase
    func inlineSourceRequiresDirectDependencies(): Unit {
        let f = ArenaASTFixture()
        let leaf = f.Add("leaf", [f.Integer(1)], f.intTy)
        let wrapper = f.Add("wrapper", [f.Call(leaf, f.intTy, [])], f.intTy)
        let simple = f.Add("simple", [f.Integer(2)], f.intTy)
        let builderType = ClassDecl()
        builderType.fullPackageName = "pkgC"
        let field = VarDecl()
        field.fullPackageName = "pkgB"
        field.SetTy(ClassTy("Builder", builderType, []))
        let read = f.Add("read", [CreateRefExpr(field), f.Integer(3)], f.intTy)
        let owner = ClassDecl()
        owner.body = ClassBody()
        let initialized = VarDecl()
        initialized.initializer = f.Call(leaf, f.intTy, [])
        owner.GetMemberDecls().add(initialized)
        let ctor = f.Add("init", [], f.unitTy)
        ctor.EnableAttr(AstAttr.CONSTRUCTOR)
        ctor.outerDecl = owner
        for (fn in [leaf, wrapper, simple, read, ctor]) {
            fn.EnableAttr(AstAttr.IMPORTED)
            fn.isUsedImports = true
            fn.isInline = true
            fn.fullPackageName = "pkgB"
        }
        leaf.fullPackageName = "pkgC"
        let lower = { direct: Array<AstPackage> =>
            ArenaAST2CHIR(f.sources,
                directImportedPkgs: ArrayList<AstPackage>(direct), chirOptOverO2: true)
        }
        let indirect = lower([AstPackage("pkgB")])
        @Expect(indirect.IsSrcCodeImportedGlobalDecl(simple))
        @Expect(!indirect.IsSrcCodeImportedGlobalDecl(wrapper))
        @Expect(!indirect.IsSrcCodeImportedGlobalDecl(read))
        @Expect(!indirect.IsSrcCodeImportedGlobalDecl(ctor))
        @Expect(!indirect.IsSrcCodeImportedGlobalDecl(leaf))
        let direct = lower([AstPackage("pkgB"), AstPackage("pkgC")])
        @Expect(direct.IsSrcCodeImportedGlobalDecl(wrapper))
        @Expect(direct.IsSrcCodeImportedGlobalDecl(read))
        @Expect(direct.IsSrcCodeImportedGlobalDecl(ctor))
    }

    @TestCase
    func inlineSourceChecksResolvedCallsAndCompositeTypes(): Unit {
        let f = ArenaASTFixture()
        let leaf = f.Add("leaf", [f.Integer(1)], f.intTy)
        leaf.fullPackageName = "pkgC"
        let base = f.Add("base", [f.Integer(2)], f.intTy)
        base.fullPackageName = "pkgB"
        let call = (f.Call(base, f.intTy, []) as CallExpr).getOrThrow()
        call.resolvedFunction = leaf
        let wrapper = f.Add("wrapper", [call], f.intTy)
        wrapper.isConst = true

        let hidden = ClassDecl()
        hidden.fullPackageName = "pkgC"
        let hiddenTy = ClassTy("Hidden", hidden, [])
        let ext = ExtendDecl()
        ext.fullPackageName = "pkgB"
        ext.extendedType = CreateRefType(hidden, hiddenTy)
        let method = f.Add("method", [f.Integer(3)], f.intTy)
        method.outerDecl = ext
        let union = f.Add("unionArg", [], f.unitTy, params: [f.Parameter("x", UnionTy([f.intTy, hiddenTy]))])
        let intersection = f.Add("intersectionArg", [], f.unitTy,
            params: [f.Parameter("x", IntersectionTy([f.intTy, hiddenTy]))])

        let owner = ClassDecl()
        owner.fullPackageName = "pkgB"
        owner.body = ClassBody()
        let nodeTy = ClassTy("Node", owner, [f.intTy])
        let next = VarDecl()
        next.SetTy(nodeTy)
        owner.GetMemberDecls().add(next)
        let recursive = f.Add("recursive", [], f.unitTy, params: [f.Parameter("x", nodeTy)])
        let functions = [wrapper, method, union, intersection, recursive]
        for (fn in functions) {
            fn.EnableAttr(AstAttr.IMPORTED)
            fn.isUsedImports = true
            fn.isInline = true
            fn.fullPackageName = "pkgB"
        }
        for (direct in [false, true]) {
            let imports = ArrayList<AstPackage>([AstPackage("pkgB")])
            if (direct) { imports.add(AstPackage("pkgC")) }
            let lower = ArenaAST2CHIR(f.sources,
                directImportedPkgs: imports, chirOptOverO2: true)
            @Expect(lower.NeedsImportedFunctionBody(wrapper))
            for (fn in functions) {
                @Expect(lower.IsSrcCodeImportedGlobalDecl(fn), direct || fn == recursive)
            }
        }
    }
}
