package cjcj::lex

import cjcj::basic.{DiagnosticEngine, SourceManager}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class InterpolatedRawStringTest {
    @TestCase
    func tripleQuotedInterpolationRespectsOuterNewlinePolicy(): Unit {
        @Expect(CountLexErrors("\"\${\"\"\"\nok\n\"\"\"}\""), 1u64)
        @Expect(CountLexErrors("\"\${'''\r\nok\r\n'''}\""), 1u64)
        @Expect(CountLexErrors("\"\"\"\n\${\"\"\"\nok\n\"\"\"}\"\"\""), 0u64)
    }

    private func CountLexErrors(source: String): UInt64 {
        let diagnostics = DiagnosticEngine()
        let lexer = Lexer(source, diagnostics, SourceManager())
        while (lexer.Next().kind != TokenKind.END) {}
        return diagnostics.GetErrorCount()
    }

    @TestCase
    func rawNewlineInSingleLineInterpolationIsRejected(): Unit {
        @Expect(CountLexErrors("\"\${#\"a\nb\"#}\""), 1u64)
        @Expect(CountLexErrors("\"\${#\"a\r\nb\"#}\""), 1u64)
        @Expect(CountLexErrors("\"\${{ => ##\"a\nb\"## }()}\""), 1u64)
        @Expect(CountLexErrors("\"\${#'a\nb'#}\"") > 0u64)
    }

    @TestCase
    func rawStringsWithoutForbiddenNewlineAreAccepted(): Unit {
        @Expect(CountLexErrors("\"\${#\"ab\"#}\""), 0u64)
        @Expect(CountLexErrors("\"\${#\"a\\nb\"#}\""), 0u64)
        @Expect(CountLexErrors("#\"a\nb\"#"), 0u64)
        @Expect(CountLexErrors("\"\"\"\n\${#\"a\nb\"#}\"\"\""), 0u64)
    }
}
