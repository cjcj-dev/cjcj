package cjcj::sema

import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*

@Test
class TypeCheckUtilTest {
    @TestCase
    func mainInLaterFileStopsPackageWalk(): Unit {
        let pkg = Package("app")
        let first = File()
        first.decls.add(FuncDecl())
        pkg.files.add(first)
        let second = File()
        pkg.files.add(second)
        @Expect(!HasMainDecl(pkg))
        second.decls.add(MainDecl())
        @Expect(HasMainDecl(pkg))
    }

    @TestCase
    func namedParameterPrefersSyntaxTypeThenFallsBackToParameter(): Unit {
        let fd = FuncDecl()
        let body = FuncBody()
        fd.funcBody = body
        let list = FuncParamList()
        body.paramLists.add(list)
        list.params.add(FuncParam())
        let param = FuncParam()
        param.identifier = SrcIdentifier("flag")
        param.isNamedParam = true
        list.params.add(param)
        let intTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        param.SetTy(intTy)
        @Expect(GetParamTyAccordingToArgName(fd, "missing").isNone())
        @Expect(GetParamTyAccordingToArgName(fd, "flag").getOrThrow().ty == intTy)
        let syntax = RefType()
        let boolTy = TypeManager.GetBoolTy()
        syntax.SetTy(boolTy)
        param.typeNode = syntax
        let info = GetParamTyAccordingToArgName(fd, "flag").getOrThrow()
        @Expect(info.index, 1)
        @Expect(info.ty == boolTy)
    }
}
