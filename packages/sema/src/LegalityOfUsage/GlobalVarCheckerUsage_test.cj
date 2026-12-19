package cjcj::sema.LegalityOfUsage

import cjcj::ast.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class GlobalVarCheckerUsageTest {
    @TestCase
    func unsafeFunctionsAreAnalyzed(): Unit {
        let unsafeFunc = FuncDecl()
        unsafeFunc.EnableAttr(Attribute.UNSAFE)
        // An unsafe function implemented in Cangjie may still read uninitialized globals.
        @Expect(CanIgnoreTarget(unsafeFunc), false)
        let importedFunc = FuncDecl()
        importedFunc.EnableAttr(Attribute.IMPORTED)
        @Expect(CanIgnoreTarget(importedFunc), true)
    }

    @TestCase
    func lambdasStoredInLocalVariablesAreFollowed(): Unit {
        let local = VarDecl()
        @Expect(IsLocalVar(local), true)
        let global = VarDecl()
        global.EnableAttr(Attribute.GLOBAL)
        @Expect(IsLocalVar(global), false)

        let lambda = LambdaExpr()
        local.initializer = Some(lambda)
        let ref = RefExpr()
        ref.ref.target = local
        @Expect(LocalVarLambdaInitializer(ref).isSome(), true)

        global.initializer = Some(LambdaExpr())
        let globalRef = RefExpr()
        globalRef.ref.target = global
        @Expect(LocalVarLambdaInitializer(globalRef).isNone(), true)

        let plain = VarDecl()
        plain.initializer = Some(RefExpr())
        let plainRef = RefExpr()
        plainRef.ref.target = plain
        @Expect(LocalVarLambdaInitializer(plainRef).isNone(), true)
    }
}
