package cjcj::chir

import cjcj::ast.{FuncBody, FuncDecl, StructDecl}
import cjcj::ast.Block as AstBlock
import cjcj::basic.SourceManager
import std.unittest.*
import std.unittest.testmacro.*

@Test
class PrepareBodyHeadersTest {
    @TestCase
    func nestedLocalTypeRequiresSerialPublication(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let lower = FaithfulAST2CHIR(builder, CHIRType(builder, CHIRTypeCache()), SourceManager())
        let outer = FuncDecl()
        let nested = FuncDecl()
        let body = FuncBody()
        let innerBody = FuncBody()
        let block = AstBlock()
        let innerBlock = AstBlock()
        outer.funcBody = body
        body.body = block
        block.body.add(nested)
        nested.isConst = true
        nested.funcBody = innerBody
        innerBody.body = innerBlock
        @Expect(lower.PrepareBodyHeaders(outer))
        innerBlock.body.add(StructDecl())
        @Expect(!lower.PrepareBodyHeaders(outer))
    }
}
