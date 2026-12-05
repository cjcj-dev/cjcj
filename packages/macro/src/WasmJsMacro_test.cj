package cjcj::macro_pkg

import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class WasmJsMacroTest {
    @TestCase
    func nestedAndGeneratedTokensUseTargetBuiltins(): Unit {
        for (name in ["JS","JSExport","UserMacro"]) {
            let tokens = ArrayList<Token>([Token(TokenKind.AT,"@"), Token(TokenKind.IDENTIFIER,name)])
            for (js in [true,false]) {
                let macroCall = !js || name == "UserMacro"
                @Expect(hasMacroCallToEval("app", tokens, 0, ArrayList<Position>(), false, false, js), macroCall)
                @Expect(hasMacroCallInTokens(tokens, "app", "outer", false, js), macroCall)
            }
        }
    }
}
