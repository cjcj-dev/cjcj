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

    // Every candidate of a call reads the same argument-type combinations. Two overloaded function
    // references give four of them; each call must still settle both references on its own
    // signatures, whether the callee is picked by arity or its type argument is inferred from one
    // combination at a time.
    @TestCase
    func sharedCombinationsKeepPerCallChoicesApart(): Unit {
        let result = CompileResolverSource("""
            func pick(x: Bool): Bool { x }
            func pick(x: Int64): Int64 { x }
            func flip(x: Bool): Bool { !x }
            func flip(x: Int64): Int64 { 0 - x }
            func both(f: (Int64) -> Int64, g: (Bool) -> Bool): Int64 { if (g(true)) { f(1) } else { f(2) } }
            func both(f: (Int64) -> Int64, g: (Int64) -> Int64, extra: Int64): Int64 { g(f(extra)) }
            func chain<T>(f: (T) -> T, g: (T) -> T, seed: T): T { g(f(seed)) }
            public func probe(x: Int64): Int64 {
                both(pick, flip) + both(pick, flip, x) + chain(pick, flip, x)
            }
            """, stage: CompileStage.SEMA)
        @Assert(result.ok)
        // pick on Int64, pick on Bool, flip on Int64, flip on Bool.
        let seen = [0, 0, 0, 0]
        Walker(RequireFirstPackage(result), visitPre: { node: Node =>
            if ((let Some(refExpr) <- (node as RefExpr)) && (let Some(target) <- refExpr.GetTarget()) &&
                (target.identifier.Val() == "pick" || target.identifier.Val() == "flip")) {
                let signature = (target.GetTy().getOrThrow() as FuncTy).getOrThrow()
                let first = if (target.identifier.Val() == "pick") { 0 } else { 2 }
                let offset = if (signature.paramTys[0].kind == TypeKind.TYPE_INT64) { 0 } else { 1 }
                seen[first + offset]++
            }
            VisitAction.WALK_CHILDREN
        }).Walk()
        @Expect(seen[0], 3)
        @Expect(seen[1], 0)
        @Expect(seen[2], 2)
        @Expect(seen[3], 1)
    }
}
