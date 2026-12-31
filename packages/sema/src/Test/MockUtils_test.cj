package cjcj::sema.Test

import cjcj::ast.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class MockUtilsTest {
    @TestCase
    func onlyGeneratedFunctionsAndPropertiesAreAccessors(): Unit {
        let method = FuncDecl()
        let property = PropDecl()
        @Expect(!MockUtils.IsMockAccessor(method))
        @Expect(!MockUtils.IsMockAccessor(property))
        method.EnableAttr(Attribute.GENERATED_TO_MOCK)
        property.EnableAttr(Attribute.GENERATED_TO_MOCK)
        @Expect(MockUtils.IsMockAccessor(method))
        @Expect(MockUtils.IsMockAccessor(property))

        let field = VarDecl()
        field.EnableAttr(Attribute.GENERATED_TO_MOCK)
        @Expect(!MockUtils.IsMockAccessor(field))
        field.outerDecl = Some(ClassDecl())
        @Expect(MockUtils.IsMockAccessorRequired(field))
        @Expect(!MockUtils.IsMockAccessor(field))
    }
}
