package cjcj::sema.Test

import cjcj::ast.*
import cjcj::sema.TypeManager
import cjcj::utils.UNITTEST_MOCK_INTERNAL_PACKAGE_NAME
import std.unittest.*
import std.unittest.testmacro.*

@Test
class MockManagerTest {
    @TestCase
    func onlyMockLibraryIntrinsicsCreateMocks(): Unit {
        let call = CallExpr()
        call.callKind = CallKind.CALL_INTRINSIC_FUNCTION
        @Expect(MockManager.GetMockKind(call) == MockKind.NOT_MOCK)
        let fn = FuncDecl()
        fn.identifier = SrcIdentifier("createMock")
        call.resolvedFunction = fn
        @Expect(MockManager.GetMockKind(call) == MockKind.NOT_MOCK)
        fn.fullPackageName = UNITTEST_MOCK_INTERNAL_PACKAGE_NAME
        @Expect(MockManager.GetMockKind(call) == MockKind.PLAIN_MOCK)
        fn.identifier = SrcIdentifier("createSpy")
        @Expect(MockManager.GetMockKind(call) == MockKind.SPY)
        call.callKind = CallKind.CALL_DECLARED_FUNCTION
        @Expect(MockManager.GetMockKind(call) == MockKind.NOT_MOCK)
    }

    private func genericCaller(target: FuncDecl, intrinsic: Bool): FuncDecl {
        let param = GenericParamDecl()
        let ty = GenericsTy("T", param)
        param.SetTy(ty)
        let generic = Generic()
        generic.typeParameters.add(param)
        let base = RefExpr()
        base.typeArguments.add(MockUtils.CreateType(ty))
        let call = CallExpr()
        call.callKind = if (intrinsic) { CallKind.CALL_INTRINSIC_FUNCTION } else { CallKind.CALL_DECLARED_FUNCTION }
        call.baseFunc = base
        call.resolvedFunction = target
        let block = Block()
        block.body.add(call)
        let body = FuncBody()
        body.generic = generic
        body.body = block
        let fn = FuncDecl()
        fn.funcBody = body
        return fn
    }

    @TestCase
    func mockUsagePropagatesToEarlierGenericCallers(): Unit {
        let factory = FuncDecl()
        factory.fullPackageName = UNITTEST_MOCK_INTERNAL_PACKAGE_NAME
        factory.identifier = SrcIdentifier("createMock")
        let factoryBody = FuncBody()
        factoryBody.generic = Generic()
        factory.funcBody = factoryBody
        let direct = genericCaller(factory, true)
        let indirect = genericCaller(direct, false)
        let unrelated = genericCaller(FuncDecl(), false)
        let pkg = Package()
        let file = File()
        file.curPackage = pkg
        pkg.files.add(file)
        file.decls.add(unrelated)
        @Expect(!IsThereMockUsageInPackage(pkg))
        file.decls.add(indirect)
        file.decls.add(direct)
        @Expect(IsThereMockUsageInPackage(pkg))
        MarkMockCreationContainingGenericFuncsInPackage(pkg)
        @Expect(direct.TestAttr(Attribute.CONTAINS_MOCK_CREATION_CALL))
        @Expect(indirect.TestAttr(Attribute.CONTAINS_MOCK_CREATION_CALL))
        @Expect(!unrelated.TestAttr(Attribute.CONTAINS_MOCK_CREATION_CALL))
    }

    @TestCase
    func defaultMethodsAndExtensionsRequireLambdaHandling(): Unit {
        let fn = FuncDecl()
        fn.outerDecl = InterfaceDecl()
        @Expect(!ShouldHandleMockAnnotatedLambdaValue(fn))
        fn.EnableAttr(Attribute.DEFAULT)
        @Expect(ShouldHandleMockAnnotatedLambdaValue(fn))
        fn.outerDecl = ClassDecl()
        @Expect(!ShouldHandleMockAnnotatedLambdaValue(fn))
        fn.EnableAttr(Attribute.IN_EXTEND)
        @Expect(ShouldHandleMockAnnotatedLambdaValue(fn))
    }

    @TestCase
    func staticFieldAccessUsesTheOwningClass(): Unit {
        let owner = ClassDecl()
        let field = VarDecl()
        field.EnableAttr(Attribute.STATIC)
        @Expect(!IsStaticClassMember(field))
        field.outerDecl = owner
        @Expect(IsStaticClassMember(field))
        let ref = CreateRefForFieldAccess(owner, AccessorKind.STATIC_FIELD_GETTER)
        @Expect(ref.ref.target == Some<Decl>(owner))
        @Expect(!ref.isThis)
        let receiver = CreateRefForFieldAccess(owner, AccessorKind.FIELD_SETTER)
        @Expect(receiver.ref.target == Some<Decl>(owner))
        @Expect(receiver.isThis)
    }

    @TestCase
    func optionExpressionsRetainTheirInstantiatedTypeAndConstructor(): Unit {
        let types = TypeManager()
        let optionDecl = EnumDecl()
        let someCtor = FuncDecl()
        someCtor.identifier = SrcIdentifier("Some")
        let noneCtor = VarDecl()
        noneCtor.identifier = SrcIdentifier("None")
        optionDecl.constructors.add(someCtor)
        optionDecl.constructors.add(noneCtor)
        let boolTy = TypeManager.GetBoolTy()
        let optionTy = types.GetEnumTy(optionDecl, typeArgs: [boolTy])
        let value = CreateLitConstExpr(LitConstKind.BOOL, "true", boolTy)
        let call = CreateMockSome(optionTy, value, types)
        @Expect(call.resolvedFunction == Some(someCtor))
        @Expect(call.callKind == CallKind.CALL_DECLARED_FUNCTION)
        @Expect(call.args.size == 1)
        @Expect(call.args[0].expr.map({ arg => refEq(arg, value) }) ?? false)
        @Expect(call.GetTy() == Some<Ty>(optionTy))
        let none = CreateMockNone(optionTy)
        @Expect(none.ref.target == Some<Decl>(noneCtor))
        @Expect(none.GetTy() == Some<Ty>(optionTy))
    }
}
