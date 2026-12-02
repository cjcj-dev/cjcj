package cjcj::sema

import cjcj::ast.*
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::basic.DiagnosticEngine
import std.unittest.*
import std.unittest.testmacro.*

@Test
class AstCompactionWiringTest {
    @TestCase
    func referenceTypeAndDeclarationKeepCollectionsUnallocated(): Unit {
        let manager = TypeManager()
        let refType = RefType()
        let decl = VarDecl()
        decl.typeNode = refType
        let _ = TypeCheckTypeCheckReferenceTypeLegality(DiagnosticEngine(), manager, refType)
        @Expect(FindModifier(decl, TokenKind.PUBLIC).isNone())
        @Expect(FindFirstAnnotation(decl, AstAnnotationKind.DEPRECATED).isNone())
        @Expect(!decl.HasModifiers())
        @Expect(!decl.HasAnnotations())
        @Expect(!decl.HasDependencies())
        @Expect(!refType.HasTypeArguments())
        @Expect(!refType.ref.HasTargets())
    }

    @TestCase
    func nonGenericReferenceFixtureCountsUnallocatedLists(): Unit {
        let intTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let references = 2048
        var unallocated = 0
        for (_ in 0..references) {
            let expr = RefExpr()
            expr.SetTy(intTy)
            let _ = UpdateInstTysWithTypeArgs(expr)
            let _ = GetFuncTargets(expr)
            if (!expr.HasTypeArguments()) { unallocated++ }
            if (!expr.HasInstantiationTypes()) { unallocated++ }
            if (!expr.ref.HasTargets()) { unallocated++ }
        }
        println("Sema reference fixture: ${unallocated}/${references * 3} collections unallocated")
        @Expect(unallocated, references * 3)
    }
}
