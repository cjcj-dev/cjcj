package cjcj::sema.Desugar.AfterTypeCheck

import cjcj::ast.*
import cjcj::sema.{SynPos, TypeManager}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class RewriteRecoveryTest {
    private let tm = TypeManager()
    private let intTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
    private let unitTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
    private let boolTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN)

    private func method(name: String, params: Array<Ty>, result: Ty): FuncDecl {
        let fn = FuncDecl()
        fn.identifier = SrcIdentifier(name)
        fn.EnableAttr(Attribute.IMPORTED)
        fn.SetTy(tm.GetFunctionTy(params, result))
        return fn
    }

    private func makeLoop(inputTy: Ty, pattern: Pattern): ForInExpr {
        let loop = ForInExpr()
        let body = Block()
        body.SetTy(unitTy)
        loop.body = body
        loop.pattern = pattern
        let input = RefExpr()
        input.SetTy(inputTy)
        loop.inExpression = input
        loop.SetTy(unitTy)
        return loop
    }

    @TestCase
    func iteratorSomeCaseCanCompleteNormally(): Unit {
        let option = EnumDecl()
        option.identifier = SrcIdentifier("Option")
        option.fullPackageName = "std.core"
        let nextTy = tm.GetEnumTy(option, typeArgs: [intTy])
        option.constructors.add(method("Some", [intTy], nextTy))
        option.constructors.add(method("None", [], nextTy))
        let pattern = WildcardPattern()
        pattern.SetTy(intTy)
        let loop = makeLoop(intTy, pattern)
        DesugarForInExpr(tm, loop, context: ASTContext(Package()),
            synthesizer: Some({ _: ASTContext, _: SynPos, _: Node => nextTy }))
        let block = (loop.desugarExpr.getOrThrow() as Block).getOrThrow()
        let lowered = (block.body[1] as WhileExpr).getOrThrow()
        let outer = (lowered.body.getOrThrow().body[0] as MatchExpr).getOrThrow()
        @Expect(outer.matchCases[0].GetTy().getOrThrow().IsNothing())
        let some = outer.matchCases[1]
        @Expect(some.exprOrDecls.getOrThrow().GetTy() == Some(unitTy))
        @Expect(some.GetTy() == Some(unitTy))
    }

    private func stringType(indexTy: Option<Ty>): Ty {
        let decl = StructDecl()
        decl.fullPackageName = "std.core"
        decl.identifier = SrcIdentifier("String")
        let body = StructBody()
        decl.body = body
        body.decls.add(method("size", [], intTy))
        if (let Some(index) <- indexTy) { body.decls.add(method("[]", [index], intTy)) }
        let ty = tm.GetStructTy(decl, [])
        decl.SetTy(ty)
        return ty
    }

    @TestCase
    func incompatibleStringIndexCannotSupplyBinding(): Unit {
        let binding = CreateVarPattern("item", intTy)
        let loop = makeLoop(stringType(boolTy), binding)
        DesugarForInExpr(tm, loop)
        @Expect(binding.varDecl.getOrThrow().initializer.isNone())
        @Expect(loop.desugarExpr.isNone())
    }

    @TestCase
    func stringSubscriptIsRequiredOnlyForBinding(): Unit {
        let ty = stringType(None)
        let loop = makeLoop(ty, CreateVarPattern("item", intTy))
        DesugarForInExpr(tm, loop)
        @Expect(loop.desugarExpr.isNone() && loop.body.isSome())
        let wildcard = makeLoop(ty, WildcardPattern())
        DesugarForInExpr(tm, wildcard)
        @Expect(wildcard.desugarExpr.isSome())
        let valid = makeLoop(stringType(intTy), CreateVarPattern("item", intTy))
        DesugarForInExpr(tm, valid)
        @Expect(valid.desugarExpr.isSome())
    }

    @TestCase
    func failedSubscriptSynthesisPreservesStringOperand(): Unit {
        let loop = makeLoop(stringType(None), CreateVarPattern("item", intTy))
        let original = loop.inExpression
        let calls = [0]
        ReArrangeForInExpr(tm, loop, context: ASTContext(Package()),
            synthesizer: Some({ _: ASTContext, _: SynPos, _: Node =>
                calls[0]++
                if (calls[0] == 1) { intTy } else { TypeManager.GetInvalidTy() }
            }))
        @Expect(calls[0], 2)
        @Expect(refEq(loop.inExpression.getOrThrow(), original.getOrThrow()))
    }

    @TestCase
    func missingBuilderConversionPreservesInterpolationForRetry(): Unit {
        let pkg = Package()
        let file = File()
        pkg.files.add(file)
        let builder = ClassDecl()
        builder.identifier = SrcIdentifier("StringBuilder")
        builder.fullPackageName = "std.core"
        file.decls.add(builder)
        let ty = tm.GetClassTy(builder, [])
        builder.SetTy(ty)
        let body = ClassBody()
        builder.body = body
        let ctor = method("init", [intTy], ty)
        ctor.EnableAttr(Attribute.CONSTRUCTOR)
        body.decls.add(ctor)
        body.decls.add(method("append", [intTy], unitTy))
        let literal = LitConstExpr()
        literal.curFile = file
        let parts = StrInterpolationExpr()
        literal.siExpr = parts
        let part = InterpolationExpr()
        let original = Block()
        original.SetTy(intTy)
        part.block = original
        parts.strPartExprs.add(part)
        DesugarStrInterpolationExpr(tm, pkg, literal)
        @Expect(literal.desugarExpr.isNone())
        @Expect(part.block.map({ b => refEq(b, original) }) ?? false)
    }

    @TestCase
    func setterOnlyMovesFlagsWhenReplacementExists(): Unit {
        let property = PropDecl()
        property.isVar = true
        property.SetTy(intTy)
        property.getters.add(method("get", [], intTy))
        property.setters.add(method("set", [intTy], unitTy))
        let left = CreateRefExpr(property)
        left.EnableAttr(Attribute.LEFT_VALUE)
        let assign = AssignExpr()
        assign.SetTy(unitTy)
        assign.leftValue = left
        assign.EnableAttr(Attribute.SIDE_EFFECT)
        DesugarForPropDecl(tm, assign)
        @Expect(assign.desugarExpr.isNone())
        @Expect(!left.TestAttr(Attribute.UNREACHABLE))
        @Expect(assign.TestAttr(Attribute.SIDE_EFFECT))
        assign.rightExpr = CreateLitConstExpr(LitConstKind.INTEGER, "1", intTy)
        DesugarForPropDecl(tm, assign)
        @Expect(left.TestAttr(Attribute.UNREACHABLE))
        @Expect(!assign.TestAttr(Attribute.SIDE_EFFECT))
        @Expect(assign.desugarExpr.getOrThrow().TestAttr(Attribute.SIDE_EFFECT))
    }
}
