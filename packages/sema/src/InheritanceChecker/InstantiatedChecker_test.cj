package cjcj::sema.InheritanceChecker

import cjcj::ast.{Attribute, ClassDecl, FuncDecl, GenericParamDecl, TypeKind}
import cjcj::sema.{MemberSignature, TypeManager}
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

@Test
func overloadFilterKeepsPotentialConflictsInOrder(): Unit {
    let tm = TypeManager()
    let t = tm.GetGenericsTy(GenericParamDecl())
    let boolean = TypeManager.GetBoolTy()
    let group = InstantiatedOverloadGroup()
    let closed = FuncDecl()
    closed.SetTy(tm.GetFunctionTy([boolean], boolean))
    group.closed.add(MemberSignature(decl: closed, ty: closed.GetTy()))
    let one = FuncDecl()
    let two = FuncDecl()
    let other = FuncDecl()
    let isolated = FuncDecl()
    let staticMember = FuncDecl()
    one.SetTy(tm.GetFunctionTy([t], boolean))
    two.SetTy(tm.GetFunctionTy([t, boolean], boolean))
    other.SetTy(tm.GetFunctionTy([boolean, t], boolean))
    isolated.SetTy(tm.GetFunctionTy([], t))
    staticMember.SetTy(one.GetTy().getOrThrow())
    staticMember.EnableAttr(Attribute.STATIC)
    for (fn in [two, isolated, one, staticMember, other]) {
        group.genericMembers.add(MemberSignature(decl: fn, ty: fn.GetTy()))
    }
    group.RemoveUnpairedMembers()
    @Assert(group.genericMembers.size, 3)
    @Expect(refEq(group.genericMembers[0].decl.getOrThrow(), two))
    @Expect(refEq(group.genericMembers[1].decl.getOrThrow(), one))
    @Expect(refEq(group.genericMembers[2].decl.getOrThrow(), other))
}
