package cjcj::sema.TypeCheckExpr

import cjcj::ast.*
import cjcj::sema.{SetIsNotAlone, SetReceiverIsNotAlone, TypeManager}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class TypeCheckerDispatchTest {
    @TestCase
    func bareResumeSuppliesUnit(): Unit {
        let tm = TypeManager()
        let handler = Handler()
        let expr = ResumeExpr()
        expr.enclosing = handler
        handler.commandResultTy = TypeManager.GetNothingTy()
        @Expect(SynResumeExpr(tm, expr).IsInvalid())
        handler.commandResultTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
        @Expect(SynResumeExpr(tm, expr).IsNothing())
        handler.commandResultTy = tm.GetAnyTy()
        @Expect(SynResumeExpr(tm, expr).IsNothing())
    }

    @TestCase
    func standaloneOptionalFailsSynthesisWithoutAborting(): Unit {
        let expr = OptionalExpr()
        @Expect(TypeChecker(None).Synthesize(ASTContext(Package()), expr).IsInvalid())
        @Expect(expr.GetTy().getOrThrow().IsInvalid())
    }

    @TestCase
    func synthesisHandlesNameReferenceWithDifferentKind(): Unit {
        let checker = TypeChecker(None)
        let ctx = ASTContext(Package())
        let intTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let reference = NameReferenceExpr(ASTKind.LIT_CONST_EXPR)
        let typeArgument = PrimitiveType(TypeKind.TYPE_INT64)
        reference.typeArguments.add(typeArgument)

        @Expect(checker.Synthesize(ctx, reference).IsInvalid())
        @Expect(typeArgument.GetTy() == Some(intTy))
    }

    @TestCase
    func checkHandlesNameReferenceWithDifferentKind(): Unit {
        let checker = TypeChecker(None)
        let ctx = ASTContext(Package())
        let reference = NameReferenceExpr(ASTKind.LIT_CONST_EXPR)
        reference.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64))
        let boolTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN)

        @Expect(!checker.Check(ctx, boolTy, reference))
        @Expect(reference.GetTy().getOrThrow().IsInvalid())
    }

    @TestCase
    func setIsNotAloneAndReceiverKeepParenSuperDistinct(): Unit {
        let superRef = RefExpr()
        superRef.isSuper = true
        let parenSuper = ParenExpr()
        parenSuper.expr = Some(superRef)
        SetIsNotAlone(parenSuper)
        @Expect(superRef.isAlone, true)

        SetReceiverIsNotAlone(parenSuper)
        @Expect(superRef.isAlone, false)

        let typeRef = RefExpr()
        let parenType = ParenExpr()
        parenType.expr = Some(typeRef)
        SetIsNotAlone(parenType)
        @Expect(typeRef.isAlone, false)
    }
}
