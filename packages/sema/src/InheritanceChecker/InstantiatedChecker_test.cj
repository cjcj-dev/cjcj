package cjcj::sema.InheritanceChecker

import cjcj::ast.{ClassDecl, TypeKind}
import cjcj::sema.TypeManager
import std.unittest.*
import std.unittest.testmacro.*

@Test
func instantiatedMemberKeyPreservesDeclarationAndArgumentOrder(): Unit {
    let decl = ClassDecl()
    let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
    let boolean = TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN)
    let key = DeclTySeqKey(decl, [integer, boolean])
    let same = DeclTySeqKey(decl, [integer, boolean])
    @Expect(key == same)
    @Expect(key.hashCode(), same.hashCode())
    @Expect(key != DeclTySeqKey(ClassDecl(), [integer, boolean]))
    @Expect(key != DeclTySeqKey(decl, [boolean, integer]))
}
