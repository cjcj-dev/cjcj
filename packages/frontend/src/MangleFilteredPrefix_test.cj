package cjcj::frontend

import cjcj::ast.*
import std.unittest.*
import std.unittest.testmacro.*

// Precision-red for the lazy mangle prefix filter in CompilerInstance.DoNewMangling: the O(depth)
// getMangleFilteredPrefix must run only for nodes whose mangling reads it (Decl / LambdaExpr).
// Forcing the old eager behaviour (MangleNeedsFilteredPrefix returning true) turns
// skipsNonConsumingNodes red, while consumingNodesStillFiltered stays green.
@Test
class MangleFilteredPrefixTest {
    @TestCase
    func consumingNodesStillFiltered(): Unit {
        @Expect(MangleNeedsFilteredPrefix(FuncDecl()), true)
        @Expect(MangleNeedsFilteredPrefix(LambdaExpr()), true)
        @Expect(MangleNeedsFilteredPrefix(ClassDecl()), true)
    }

    @TestCase
    func skipsNonConsumingNodes(): Unit {
        @Expect(MangleNeedsFilteredPrefix(Block()), false)
        @Expect(MangleNeedsFilteredPrefix(ReturnExpr()), false)
        @Expect(MangleNeedsFilteredPrefix(RefExpr()), false)
    }
}
