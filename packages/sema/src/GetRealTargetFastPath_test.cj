package cjcj::sema

import cjcj::ast.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class GetRealTargetFastPathTest {
    @TestCase
    func aliasMappingWaitsForResolvedArguments(): Unit {
        let manager = TypeManager()
        let param = GenericParamDecl()
        let ty = manager.GetGenericsTy(param)
        param.SetTy(ty)
        let generic = Generic()
        generic.typeParameters.add(param)
        let alias = TypeAliasDecl()
        alias.generic = generic
        alias.typeNode = RefType()
        let argument = RefType()
        let syntax = RefType()
        syntax.typeArguments.add(argument)
        let reference = RefExpr()
        reference.typeArguments.add(argument)
        @Expect(GenerateTypeMappingForTypeAliasUse(manager, alias, syntax).entries.size, 0)
        @Expect(GenerateTypeMappingForTypeAliasUse(manager, alias, reference).entries.size, 0)
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        argument.SetTy(integer)
        @Expect(GenerateTypeMappingForTypeAliasUse(manager, alias, syntax).Get(ty) == Some<Ty>(integer))
        @Expect(GenerateTypeMappingForTypeAliasUse(manager, alias, reference).Get(ty) == Some<Ty>(integer))
    }

    @TestCase
    func nonAliasDeclResolvesToItself(): Unit {
        let cls = ClassDecl()
        cls.identifier = SrcIdentifier("C")
        let decls: Array<Decl> = [cls, StructDecl(), InterfaceDecl(), EnumDecl(), GenericParamDecl()]
        for (d in decls) {
            @Expect(!IsTypeAliasDeclForRealTarget(d))
            @Expect(refEq(GetRealTarget(d), d))
            let viaOption = GetRealTarget(Some<Decl>(d))
            @Expect(viaOption.isSome())
            if (let Some(resolved) <- viaOption) {
                @Expect(refEq(resolved, d))
            }
        }
        @Expect(GetRealTarget(Option<Decl>.None).isNone())
    }

    @TestCase
    func aliasChainStillResolvesToFinalTarget(): Unit {
        let cls = ClassDecl()
        cls.identifier = SrcIdentifier("Target")
        let innerRef = RefType()
        innerRef.ref.target = cls
        let inner = TypeAliasDecl()
        inner.identifier = SrcIdentifier("Inner")
        inner.typeNode = Some<Type>(innerRef)
        let outerRef = RefType()
        outerRef.ref.target = inner
        let outer = TypeAliasDecl()
        outer.identifier = SrcIdentifier("Outer")
        outer.typeNode = Some<Type>(outerRef)
        let outerDecl: Decl = outer
        let innerDecl: Decl = inner
        @Expect(IsTypeAliasDeclForRealTarget(outerDecl))
        @Expect(IsTypeAliasDeclForRealTarget(innerDecl))
        @Expect(refEq(GetRealTarget(outerDecl), cls))
        @Expect(refEq(GetRealTarget(innerDecl), cls))
        @Expect(refEq(GetLastTypeAliasTarget(outer), inner))
        if (let Some(resolved) <- GetRealTarget(Some<Decl>(outerDecl))) {
            @Expect(refEq(resolved, cls))
        } else {
            @Expect(false)
        }
        innerRef.ref.target = outer
        @Expect(refEq(GetLastTypeAliasTarget(outer), outer))
    }

    @TestCase
    func aliasWithoutTypeNodeOrInCycleResolvesToItself(): Unit {
        let bare = TypeAliasDecl()
        bare.identifier = SrcIdentifier("Bare")
        let bareDecl: Decl = bare
        @Expect(refEq(GetRealTarget(bareDecl), bareDecl))
        let cls = ClassDecl()
        let aliasRef = RefType()
        aliasRef.ref.target = cls
        let cyclic = TypeAliasDecl()
        cyclic.identifier = SrcIdentifier("Cyclic")
        cyclic.typeNode = Some<Type>(aliasRef)
        cyclic.EnableAttr(Attribute.IN_REFERENCE_CYCLE)
        let cyclicDecl: Decl = cyclic
        @Expect(refEq(GetRealTarget(cyclicDecl), cyclicDecl))
    }

    @TestCase
    func repeatedResolutionIsDeterministic(): Unit {
        let cls = ClassDecl()
        let aliasRef = RefType()
        aliasRef.ref.target = cls
        let alias = TypeAliasDecl()
        alias.typeNode = Some<Type>(aliasRef)
        let decls: Array<Decl> = [cls, alias, StructDecl()]
        let first = Array<Decl>(decls.size, { i => GetRealTarget(decls[i]) })
        for (_ in 0..8) {
            for (i in 0..decls.size) {
                @Expect(refEq(GetRealTarget(decls[i]), first[i]))
            }
        }
        @Expect(refEq(first[1], cls))
    }
}
