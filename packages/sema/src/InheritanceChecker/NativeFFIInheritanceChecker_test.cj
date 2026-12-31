package cjcj::sema.InheritanceChecker

import cjcj::ast.*
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::basic.DiagnosticEngine
import cjcj::sema.{MemberSignature, TypeManager}
import cjcj::sema.NativeFFI.GetAnnotation
import std.unittest.*
import std.unittest.testmacro.*

@Test
class NativeFFIInheritanceCheckerTest {
    private let tm = TypeManager()

    private func member(attr: Attribute): FuncDecl {
        let owner = ClassDecl()
        owner.EnableAttr(attr)
        let method = FuncDecl()
        method.outerDecl = owner
        return method
    }

    @TestCase
    func javaOverridesInheritAnIndependentForeignName(): Unit {
        let parent = member(Attribute.JAVA_FOREIGN)
        let child = member(Attribute.JAVA_EXPORT)
        let anno = Annotation()
        anno.kind = AstAnnotationKind.FOREIGN_NAME
        parent.annotations.add(anno)
        let ty = tm.GetClassTy(ClassDecl(), [])
        CheckForeignName(DiagnosticEngine(), tm, MemberSignature(decl: parent, structTy: ty),
            MemberSignature(decl: child, structTy: ty), child)

        let copy = GetAnnotation(child, anno.kind).getOrThrow()
        @Expect(!refEq(anno, copy))
        @Expect(copy.TestAttr(Attribute.COMPILER_ADD))
        @Expect(!anno.TestAttr(Attribute.COMPILER_ADD))
    }

    @TestCase
    func objcOptionalHasNoNameArgumentAndSkipsImportedChildren(): Unit {
        let parent = member(Attribute.OBJ_C_FOREIGN)
        let child = member(Attribute.OBJ_C_EXPORT)
        let anno = Annotation()
        anno.kind = AstAnnotationKind.OBJ_C_OPTIONAL
        parent.annotations.add(anno)
        let ty = tm.GetClassTy(ClassDecl(), [])
        let inherited = MemberSignature(decl: parent, structTy: ty)
        let declared = MemberSignature(decl: child, structTy: ty)
        let diag = DiagnosticEngine()
        let owner = child.outerDecl.getOrThrow()
        owner.EnableAttr(Attribute.IMPORTED)
        CheckForeignAnnotations(diag, tm, inherited, declared, child)
        @Expect(GetAnnotation(child, anno.kind).isNone())

        owner.DisableAttr(Attribute.IMPORTED)
        CheckForeignAnnotations(diag, tm, inherited, declared, child)
        CheckForeignAnnotations(diag, tm, inherited, declared, child)
        @Expect(GetAnnotation(child, anno.kind).getOrThrow().TestAttr(Attribute.COMPILER_ADD))
        @Expect(child.annotations.size, 1)
        @Expect(diag.GetErrorCount(), 0u64)
    }
}
