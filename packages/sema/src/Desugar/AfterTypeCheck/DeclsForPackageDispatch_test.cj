package cjcj::sema.Desugar.AfterTypeCheck

import cjcj::ast.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class DeclsForPackageDispatchTest {
    @TestCase
    func propDeclAccessorsStillReachedThroughKindDispatch(): Unit {
        let pkg = Package("declsDispatch")
        let file = File()
        pkg.files.add(file)
        let prop = PropDecl()
        let getter = FuncDecl()
        getter.isFrozen = true
        prop.getters.add(getter)
        let setter = FuncDecl()
        setter.isFrozen = true
        prop.setters.add(setter)
        file.decls.add(VarDecl())
        file.decls.add(prop)

        DesugarDeclsForPackage(pkg, false)

        // A PropDecl without @Frozen must reset both accessors; this only happens if the
        // PROP_DECL arm of the astKind dispatch is taken.
        @Expect(!getter.isFrozen)
        @Expect(!setter.isFrozen)
    }

    @TestCase
    func nonTargetKindsAreLeftUntouched(): Unit {
        let pkg = Package("declsDispatchNoop")
        let file = File()
        pkg.files.add(file)
        let plain = FuncDecl()
        plain.isFrozen = true
        file.decls.add(plain)
        file.decls.add(VarDecl())

        DesugarDeclsForPackage(pkg, false)

        @Expect(plain.isFrozen)
        @Expect(plain.funcBody.isNone())
    }
}
