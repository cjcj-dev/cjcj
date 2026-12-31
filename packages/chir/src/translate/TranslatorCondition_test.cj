package cjcj::chir.translate

import cjcj::chir.*
import cjcj::ast.{IfExpr, LetPatternDestructor, PrimitiveTy, RefExpr, TypeKind as AstTypeKind, WildcardPattern}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class TranslatorConditionTest {
    @TestCase
    func wildcardTableDefaultsDirectlyToSuccess(): Unit {
        let f = TranslationFixture("condition")
        let host = f.Declare("host", f.types.GetFuncTy([], f.types.GetUnitTy()), source: "host")
        let (translator, emit, entry) = TestInitializerTranslator(f.pkg, ArenaCHIRType(f.types),
            FaithfulAST2CHIRNodeMap(), host)
        let pattern = LetPatternDestructor()
        pattern.patterns.add(WildcardPattern())
        let initializer = RefExpr()
        initializer.SetTy(PrimitiveTy(AstTypeKind.TYPE_UINT64))
        pattern.initializer = Some(initializer)
        let selector = emit.CreateUIntConstant(f.types.GetUInt64Ty(), 1, entry)
        // Exercise the table builder directly, even though the optimizer normally skips wildcards.
        let result = translator.TranslateTrivialPatternAsTable(pattern, selector, 0, ArenaTranslateIfExpr(IfExpr()))
        let term = emit.body.ReadBlock(entry).lastExpr
        @Expect(ArenaKind(emit.body, term), ExprKind.MULTIBRANCH)
        @Expect(emit.body.Operand(term, 1), emit.body.ReadBlock(result.tb.getOrThrow()).value)
        @Expect(result.fb.isNone())
    }
}
