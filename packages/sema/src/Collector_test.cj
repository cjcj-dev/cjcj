package cjcj::sema

import cjcj::ast.*
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class CollectorAnnotationTest {
    @TestCase
    func memberVariableAnnotationArgumentsHaveDeclarationScope(): Unit {
        let ctx = ASTContext(Package("test"))
        ctx.currentScopeName = "test.Request"
        let field = VarDecl()
        let annotation = Annotation()
        let rule = CreateRefExpr("Rule")
        let arg = FuncArg()
        arg.expr = CreateCallExpr(rule, ArrayList<FuncArg>())
        annotation.args.add(arg)
        field.annotations.add(annotation)
        Collector().BuildSymbolTable(ctx, field, None, buildTrie: false)
        @Expect(rule.scopeName, "test.Request")
    }
}
