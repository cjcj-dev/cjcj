package cjcj::parse

import cjcj::ast.AnnotationKind as AstAnnotationKind
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ASTHasherRecoveryTest {
    @TestCase
    func lastOverflowAnnotationWinsAfterFiltering(): Unit {
        let decl = FuncDecl()
        let first = Annotation("Overflow", AstAnnotationKind.NUMERIC_OVERFLOW, INVALID_POSITION)
        first.overflowStrategy = OverflowStrategy.WRAPPING
        let last = Annotation("Overflow", AstAnnotationKind.NUMERIC_OVERFLOW, INVALID_POSITION)
        last.overflowStrategy = OverflowStrategy.THROWING
        decl.annotations.add(Annotation("Attribute", AstAnnotationKind.ATTRIBUTE, INVALID_POSITION))
        decl.annotations.add(first)
        let wrapping = ASTHasher.HashDeclBody(decl)
        decl.annotations.add(last)
        let combined = ASTHasher.HashDeclBody(decl)
        decl.annotations.clear()
        decl.annotations.add(last)
        @Expect(combined, ASTHasher.HashDeclBody(decl))
        @Expect(combined != wrapping)
    }

    @TestCase
    func incompleteConstraintStillHashesUpperBounds(): Unit {
        let decl = StructDecl()
        let generic = Generic()
        decl.generic = generic
        let constraint = GenericConstraint()
        generic.genericConstraints.add(constraint)
        constraint.upperBounds.add(RefType("Readable"))
        let before = ASTHasher.SigHash(decl)
        constraint.upperBounds[0] = RefType("Writable")
        @Expect(before != ASTHasher.SigHash(decl))
    }

    @TestCase
    func absentParameterListStillHashesBlock(): Unit {
        let decl = FuncDecl()
        let body = FuncBody()
        decl.funcBody = body
        let block = Block()
        body.body = block
        let before = ASTHasher.BodyHash(decl)
        block.body.add(WildcardExpr())
        let changed = ASTHasher.BodyHash(decl)
        @Expect(before != changed)
        body.paramLists.add(FuncParamList())
        @Expect(changed, ASTHasher.BodyHash(decl))
    }

    @TestCase
    func missingMemberBodyStillHashesName(): Unit {
        let fn = FuncDecl()
        let members = ArrayList<Decl>([fn])
        fn.identifier = SrcIdentifier("read")
        let before = ASTHasher.HashMemberAPIs(members)
        fn.identifier = SrcIdentifier("write")
        @Expect(before != ASTHasher.HashMemberAPIs(members))
    }

    @TestCase
    func absentMemberParameterListStillHashesReturnType(): Unit {
        let fn = FuncDecl()
        let members = ArrayList<Decl>([fn])
        let body = FuncBody()
        fn.funcBody = body
        body.retType = RefType("A")
        let before = ASTHasher.HashMemberAPIs(members)
        body.retType = RefType("B")
        @Expect(before != ASTHasher.HashMemberAPIs(members))
    }
}
