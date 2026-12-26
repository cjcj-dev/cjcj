package cjcj::chir.translate

import cjcj::ast.{Attribute as AstAttr, CallExpr, FuncDecl, MemberAccess, RefExpr}
import cjcj::sema.TypeManager
import std.unittest.*
import std.unittest.testmacro.*

@Test
class TranslatorCallTest {
    @TestCase
    func packageQualifiedDefaultArgCallerKindsIgnoreInvalidPackageReceiver(): Unit {
        let packageRef = RefExpr()
        packageRef.SetTy(TypeManager.GetInvalidTy())
        let packageMember = MemberAccess()
        packageMember.baseExpr = Some(packageRef)

        let ctor = FuncDecl()
        ctor.EnableAttr(AstAttr.CONSTRUCTOR)
        let ctorCall = CallExpr()
        ctorCall.baseFunc = Some(packageMember)
        ctorCall.resolvedFunction = Some(ctor)
        @Expect(Translator.DefaultArgCallerKind(ctorCall), 1)

        let staticMethod = FuncDecl()
        staticMethod.EnableAttr(AstAttr.STATIC)
        let staticCall = CallExpr()
        staticCall.baseFunc = Some(packageMember)
        staticCall.resolvedFunction = Some(staticMethod)
        @Expect(Translator.DefaultArgCallerKind(staticCall), 2)
    }
}
