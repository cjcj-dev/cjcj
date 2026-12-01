package cjcj::sema.resolver_tests

import cjcj::ast.*
import cjcj::compiler_unittest.RequireFirstPackage
import cjcj::frontend.CompileStage
import std.unittest.*
import std.unittest.testmacro.*

@Test
class CallArgumentChoicesTest {
    @TestCase
    func singletonAndOverloadedArgumentsSelectTheExpectedSignature(): Unit {
        let result = CompileResolverSource("""
            func pick(x: Bool): Bool { x }
            func pick(x: Int64): Int64 { x }
            func identity<T>(x: T): T { x }
            func choose(x: Int64, flag: Bool): Int64 { if (flag) { x } else { 0 } }
            func choose(flag: Bool, x: Int64): Bool { flag }
            func apply(f: (Int64) -> Int64, x: Int64): Int64 { f(x) }
            func noArgs(): Int64 { 3 }
            public func probe(x: Int64): Int64 {
                apply(pick, identity(x)) + choose(x, true) + noArgs()
            }
            """, stage: CompileStage.SEMA)
        @Assert(result.ok)
        let selected = [0, 0]
        Walker(RequireFirstPackage(result), visitPre: { node: Node =>
            if ((let Some(ref) <- (node as RefExpr)) && (let Some(target) <- ref.GetTarget()) &&
                (target.identifier.Val() == "pick" || target.identifier.Val() == "choose")) {
                let signature = (target.GetTy().getOrThrow() as FuncTy).getOrThrow()
                @Expect(signature.paramTys[0].kind, TypeKind.TYPE_INT64)
                let index = if (target.identifier.Val() == "pick") { 0 } else { 1 }
                selected[index]++
            }
            VisitAction.WALK_CHILDREN
        }).Walk()
        @Expect(selected[0], 1)
        @Expect(selected[1], 1)
    }
}
