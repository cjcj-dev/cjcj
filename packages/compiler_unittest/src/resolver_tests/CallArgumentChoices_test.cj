package cjcj::compiler_unittest.resolver_tests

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
        let source = """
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
            public func probeBool(x: Bool): Bool { chain(pick, flip, x) }
            """
        for (jobs in [1u64, 48u64]) {
            let result = CompileResolverSource(source, jobs: jobs, stage: CompileStage.SEMA)
            @Assert(result.ok)
            expectCombinationTargets(RequireFirstPackage(result))
        }
    }

    private func expectCombinationTargets(pkg: Package): Unit {
        // pick on Int64, pick on Bool, flip on Int64, flip on Bool.
        let seen = [0, 0, 0, 0]
        Walker(pkg, visitPre: { node: Node =>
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
        @Expect(seen[1], 1)
        @Expect(seen[2], 2)
        @Expect(seen[3], 2)
    }

    // A non-generic candidate is matched against the parameter types laid out in argument order.
    // Named arguments out of declaration order, defaulted parameters and a rejected sibling
    // overload must keep resolving to the same declarations.
    @TestCase
    func namedAndDefaultedArgumentsKeepTheirParameterOrder(): Unit {
        let result = CompileResolverSource("""
            func area(width!: Int64, height!: Int64 = 2): Int64 { width * height }
            func area(width!: Bool, height!: Bool = true): Bool { width && height }
            func mix(a: Int64, scale!: Int64 = 1, bias!: Int64 = 0): Int64 { a * scale + bias }
            func mix(a: Bool, scale!: Int64 = 1, bias!: Int64 = 0): Int64 { if (a) { scale } else { bias } }
            public func probe(x: Int64): Int64 {
                area(height: x, width: 3) + area(width: x) + mix(x, bias: 4, scale: 5) + mix(x)
            }
            """, stage: CompileStage.SEMA)
        @Assert(result.ok)
        // area on Int64, area on Bool, mix on Int64, mix on Bool.
        let seen = [0, 0, 0, 0]
        Walker(RequireFirstPackage(result), visitPre: { node: Node =>
            if ((let Some(refExpr) <- (node as RefExpr)) && (let Some(target) <- refExpr.GetTarget()) &&
                (target.identifier.Val() == "area" || target.identifier.Val() == "mix")) {
                let signature = (target.GetTy().getOrThrow() as FuncTy).getOrThrow()
                let first = if (target.identifier.Val() == "area") { 0 } else { 2 }
                let offset = if (signature.paramTys[0].kind == TypeKind.TYPE_INT64) { 0 } else { 1 }
                seen[first + offset]++
            }
            VisitAction.WALK_CHILDREN
        }).Walk()
        @Expect(seen[0], 2)
        @Expect(seen[1], 0)
        @Expect(seen[2], 2)
        @Expect(seen[3], 0)
    }

    // A call no candidate accepts must still be rejected once the argument-order list is shared
    // between the candidate check and the per-argument compatibility check.
    @TestCase
    func mismatchedNamedArgumentIsStillRejected(): Unit {
        let result = CompileResolverSource("""
            func area(width!: Int64, height!: Int64 = 2): Int64 { width * height }
            func area(width!: Bool, height!: Bool = true): Bool { width && height }
            public func probe(x: Int64): Int64 {
                area(height: true, width: x)
            }
            """, stage: CompileStage.SEMA)
        @Expect(!result.ok)
    }
}
