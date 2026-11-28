package cjcj::parse

import cjcj::ast.ASTMode
import std.unittest.*
import std.unittest.testmacro.*

@When[env != "ohos"]
@Test
class BackportLocalParse1129Test {
    @TestCase
    func acceptsCommentAndLineBreakBeforeAnAdjacentModePair(): Unit {
        let options = GlobalOptions()
        options.enableLocalMode = true
        let parser = Parser("Int64 @/* trivia */\nlocal!=", DiagnosticEngine(), SourceManager())
        parser.SetCompileOptions(options)
        @Expect(parser.ParseType().modal.getOrThrow().local, ASTMode.FULL)
    }
}
