package cjc

import cjcj::basic.CompilerDiagnosticHandler
import cjcj::frontend.{CompileStage, CompilerInstance, CompilerInvocation, DiagnosticEngine}
import cjcj::option.{MaybeUInt64, OutputMode}
import std.collection.HashMap
import std.env.{getCommand, getVariable, getVariables}
import std.fs.{Directory, removeIfExists}
import std.fs.File as FSFile
import std.process.executeWithOutput
import std.time.MonoTime
import std.unittest.*
import std.unittest.testmacro.*

// Each case is a program from an upstream fix; every test runs in its own process because the frontend keeps global
// state between compilations.
@Test
class ConstructorAndTypeCheckingTest {
    private static let CHILD_KEY = "CJCJ_TEST_CONSTRUCTOR_AND_TYPES_CHILD"

    private func Isolated(name: String, body: () -> Unit): Unit {
        if (getVariable(CHILD_KEY) == Some(name)) {
            body()
            return
        }
        let env = HashMap<String, String>(getVariables())
        env[CHILD_KEY] = name
        let (rc, out, err) = executeWithOutput(getCommand(),
            ["--filter=ConstructorAndTypeCheckingTest." + name, "--no-color", "--no-progress", "--show-all-output"],
            environment: env)
        if (rc != 0) { println(String.fromUtf8(out) + String.fromUtf8(err)) }
        @Assert(rc, 0)
    }

    private func CompileToChir(source: String, jobs: UInt64): (Bool, String) {
        let root = Directory.createTemp(".").toString()
        try {
            let input = root + "/main.cj"
            FSFile.writeTo(input, source.toArray())
            let invocation = CompilerInvocation()
            let options = invocation.globalOptions
            options.cangjieHome = getVariable("CANGJIE_HOME").getOrThrow()
            options.executablePath = options.cangjieHome + "/bin/cjc"
            options.srcFiles.add(input)
            options.output = root + "/main"
            options.outputMode = OutputMode.EXECUTABLE
            options.jobs = MaybeUInt64(jobs)
            options.SetCompilationCachedPath()
            options.UpdateCachedDirName("default")
            let instance = CompilerInstance(invocation, DiagnosticEngine())
            instance.buildTrie = false
            let diag = instance.diag.AsBasicDiagnosticEngine()
            let handler = CompilerDiagnosticHandler(diag, noColor: true)
            handler.SetOutToStringStream()
            diag.RegisterHandler(handler)
            let success = instance.Compile(stage: CompileStage.CHIR)
            return (success && instance.diag.GetErrorCount() == 0, handler.GetOutString())
        } finally {
            removeIfExists(root, recursive: true)
        }
    }

    private func ExpectAccepted(source: String): Unit {
        for (jobs in [1u64, 4u64]) {
            let (success, output) = CompileToChir(source, jobs)
            if (!success) { println(output) }
            @Expect(success)
        }
    }

    private func ExpectRejected(source: String, reason: String): Unit {
        for (jobs in [1u64, 4u64]) {
            let (success, output) = CompileToChir(source, jobs)
            if (success || !output.contains(reason)) { println(output) }
            @Expect(!success)
            @Expect(output.contains(reason))
        }
    }

    @TestCase
    func constructorCallsFollowExecutedBodies(): Unit {
        Isolated("constructorCallsFollowExecutedBodies") { =>
            for (decl in ["class A { init() { let q = A() } }",
                "class A { init() { foo() }\n func foo(): Unit { A() } }",
                "class A { init() { let q = p }\n prop p: Int64 { get() { A(); 1 } } }",
                "class A { init() { p = 1 }\n mut prop p: Int64 { get() { 0 } set(v) { let _ = A() } } }",
                "func mk(): A { A() }\nclass A { let a: A = mk() }",
                "class A { init() { let mk = { => A() }; let alias = mk; let _ = alias() } }"]) {
                ExpectRejected(decl + "\nmain() { let _ = A() }\n", "recursive constructor calling detected")
            }
        }
    }

    @TestCase
    func constructorRecursionMayEndInAnException(): Unit {
        Isolated("constructorRecursionMayEndInAnException") { =>
            let tail = "func tail(a: Array<Int64>, i: Int64): ?T { try { T(a, i) } catch (_: Exception) { None } }\n"
            let list = "class T { let v: Int64\n let rest: ?T\n init(a: Array<Int64>, i: Int64) { "
            for (program in [
                // An imported function.
                "import std.collection.*\nclass N { let v: Int64\n let next: ?N\n init(it: Iterator<Int64>) { " +
                    "v = it.next().getOrThrow(); next = parse(it) } }\n" +
                    "func parse(it: Iterator<Int64>): ?N { try { N(it) } catch (_: Exception) { None } }\n",
                // An array bound, also through a helper and inside the arguments of the recursive call.
                list + "v = a[i]; rest = tail(a, i) } }\n" + tail,
                list + "v = at(a, i); rest = tail(a, i) } }\nfunc at(a: Array<Int64>, i: Int64): Int64 { a[i] }\n" + tail,
                list + "v = 0; rest = tail(a, a[i]) } }\n" + tail,
                // A zero divisor, an overflow and a narrowing conversion.
                list + "v = 6 / i; rest = tail(a, i) } }\n" + tail,
                list + "v = 6 % i; rest = tail(a, i) } }\n" + tail,
                list + "v = 0; rest = tail(a, i + 1) } }\n" + tail,
                list + "v = Int64(Int8(i)); rest = tail(a, i) } }\n" + tail,
                // A field initializer, a default argument and an overridable member.
                "let source = [1, 2].iterator()\nclass F { let v: Int64 = source.next().getOrThrow()\n" +
                    " let next: ?F = parse() }\nfunc parse(): ?F { try { F() } catch (_: Exception) { None } }\n",
                "class G { let next: ?G\n init(a: Array<Int64>) { next = parse(a) } }\n" +
                    "func parse(a: Array<Int64>, first!: Int64 = a[0]): ?G { " +
                    "try { G(a[1..]) } catch (_: Exception) { None } }\n",
                "abstract class S { public open func read(): Int64 { 1 } }\nclass H { let v: Int64\n let next: ?H\n" +
                    " init(s: S) { v = s.read(); next = parse(s) } }\n" +
                    "func parse(s: S): ?H { try { H(s) } catch (_: Exception) { None } }\n"]) {
                ExpectAccepted(program + "main() {}\n")
            }
        }
    }

    @TestCase
    func handledExceptionsDoNotEndConstructorRecursion(): Unit {
        Isolated("handledExceptionsDoNotEndConstructorRecursion") { =>
            for (decl in ["class A { init() { try { throw Exception() } catch (_: Exception) {}\n foo() } }\n",
                "class A { init() { quiet(); foo() } }\n" +
                    "func quiet(): Unit { try { println(1 / 0) } catch (_) {} }\n",
                "class A { init() { ping(3); foo() } }\n" +
                    "func ping(n: Int64): Unit { if (n > 0) { pong(n) } }\nfunc pong(n: Int64): Unit { ping(n) }\n",
                "open class B { init() {} }\nclass A <: B { init() { super(); foo() } }\n",
                "enum E { X(Int64) | Y }\nclass A { let e: E = X(1)\n init() { foo() } }\n",
                "class A { init() { run { => A() } } }\nfunc run(f: () -> A): Unit { let _ = f() }\n"]) {
                ExpectRejected(decl + "func foo(): Unit { let _ = A() }\nmain() { let _ = A() }\n",
                    "recursive constructor calling detected")
            }
            // Only an exception of another type escapes the handler.
            ExpectAccepted("class A { init(n: Int64) { check(n); foo(n) } }\nfunc foo(n: Int64): Unit { let _ = A(n) }\n" +
                "func check(n: Int64): Unit { try { println(1 / n) } catch (_: IllegalArgumentException) {} }\nmain() {}\n")
        }
    }

    // Every function calls the next eight, so one walk of the call graph per call site is quadratic.
    private func ConstructorCallingChain(length: Int64, call: String): String {
        let source = StringBuilder()
        for (i in 0..length) {
            source.append("func f${i}(x: Int64): Int64 {\n")
            for (j in 1..9 where i + j < length) { source.append("    let v${j} = f${i + j}(x)\n") }
            source.append("    x\n}\n")
        }
        source.append("class A {\n    init(x: Int64, c: Bool) { " + call + " }\n}\nmain() {}\n")
        return source.toString()
    }

    private func CompileTime(source: String): Int64 {
        let start = MonoTime.now()
        let (success, output) = CompileToChir(source, 1)
        if (!success) { println(output) }
        @Assert(success)
        return (MonoTime.now() - start).toMilliseconds()
    }

    @TestCase
    func constructorCheckReadsEachHelperOnce(): Unit {
        Isolated("constructorCheckReadsEachHelperOnce") { =>
            // The first constructor calls nothing, so it measures everything except the check.
            let skipped = ConstructorCallingChain(300, "if (c) { let _ = 0 }")
            let checked = ConstructorCallingChain(300, "let v = f0(x); let w = f1(x)")
            var linear = false
            // Retry, because other processes can slow down either compilation.
            for (_ in 0..3 where !linear) {
                let base = CompileTime(skipped)
                let time = CompileTime(checked)
                println("300 functions: ${time} ms, without the check ${base} ms")
                linear = time <= base * 3 / 2 + 500
            }
            @Expect(linear)
        }
    }

    @TestCase
    func storedClosuresDoNotRunDuringConstruction(): Unit {
        Isolated("storedClosuresDoNotRunDuringConstruction") { =>
            ExpectAccepted("class A { let f: () -> A = { => A() } }\n" +
                "struct S { let g: () -> Int64 = { => S().n }\n let n = 2 }\n" +
                "main() { let _ = A().f(); println(S().g()) }\n")
        }
    }

    @TestCase
    func numericAliasConversions(): Unit {
        Isolated("numericAliasConversions") { =>
            ExpectAccepted("type Id<T> = T\ntype N<T> = Int64\nmain() { println(Id<Int64>(2.5)); " +
                "println(N<String>(3.7)); println(Id<Rune>(UInt32(66))) }\n")
            ExpectRejected("type N = Int64\nmain() { var x: Int32 = 3; println(N(inout x)) }\n",
                "'inout' can only be used")
        }
    }

    @TestCase
    func nestedGenericFunctionInConcreteCFunc(): Unit {
        Isolated("nestedGenericFunctionInConcreteCFunc") { =>
            ExpectAccepted("func g<T>(x: T): Int32 { let f: CFunc<(Int32) -> Int32> = { a: Int32 => " +
                "let h = { b: Int32 => b + a }\n func id<U>(u: U): U { u }\n id<Int32>(h(1)) }\n" +
                " unsafe { f(2) } }\nmain() { println(g<String>(\"a\")) }\n")
            ExpectRejected("func g<T>(): Unit where T <: CType { let f: CFunc<(CPointer<T>) -> Unit> = " +
                "{ p: CPointer<T> => () } }\nmain() { g<Int32>() }\n", "concrete CType without generic parameters")
        }
    }

    @TestCase
    func nestedExtensionSignatureUsesActualTypeArguments(): Unit {
        Isolated("nestedExtensionSignatureUsesActualTypeArguments") { =>
            ExpectRejected("class Inner<T> { func value(t: T): Unit {}\n func value(t: String): Unit {} }\n" +
                "class Outer<T> {}\nextend<T> Outer<T> { func use(t: Inner<T>): Unit {} }\n" +
                "main() { let _ = Outer<String>() }\n", "ambiguous function 'value'")
        }
    }

    @TestCase
    func conditionalExtensionKeepsUnconditionalInterface(): Unit {
        Isolated("conditionalExtensionKeepsUnconditionalInterface") { =>
            ExpectAccepted("interface Base { func f(): Int64 }\ninterface Derived <: Base {}\n" +
                "class Box<T> {}\nclass K {}\nextend<T> Box<T> <: Base { public func f(): Int64 { 42 } }\n" +
                "extend<T> Box<T> <: Derived where T <: ToString {}\nfunc call(b: Base): Int64 { b.f() }\n" +
                "main() { println(call(Box<K>())); println(call(Box<String>())) }\n")
        }
    }

    @TestCase
    func setterInoutCannotAddressHeapField(): Unit {
        Isolated("setterInoutCannotAddressHeapField") { =>
            ExpectRejected("struct S { var n: Int32 = 0\n mut prop p: Int32 { get() { n }\n" +
                "set(v) { let f: CFunc<(CPointer<Int32>) -> Unit> = { x: CPointer<Int32> => () }; " +
                "unsafe { f(inout n) } } } }\nclass H { var s = S() }\nmain() { let h = H(); h.s.p = 1 }\n",
                "cannot be directly or indirectly derived")
        }
    }

    @TestCase
    func unrelatedExtensionDefaultsConflict(): Unit {
        Isolated("unrelatedExtensionDefaultsConflict") { =>
            ExpectRejected("interface A {}\ninterface B {}\ninterface I1 { func m(): Int64 { 1 } }\n" +
                "interface I2 { func m(): Int64 { 2 } }\nclass C<T> {}\n" +
                "extend<T> C<T> <: I1 where T <: A {}\nextend<T> C<T> <: I2 where T <: B {}\n" +
                "class K <: A & B {}\nfunc g(c: C<K>): Unit {}\nmain() {}\n", "ambiguous function 'm'")
        }
    }

    @TestCase
    func parenthesizedTypeAndFinalizerOverflow(): Unit {
        Isolated("parenthesizedTypeAndFinalizerOverflow") { =>
            ExpectAccepted("class A { public static func f(): Int64 { 7 }\n var n: Int8 = 127\n" +
                " @OverflowWrapping\n ~init() { n += 1 } }\nmain() { let _ = A(); println((A).f()) }\n")
        }
    }

    @TestCase
    func aliasParametersSurviveCalls(): Unit {
        Isolated("aliasParametersSurviveCalls") { =>
            ExpectAccepted("class P<A, B> { P(let a: A, let b: B) {}\n" +
                " static func mk(a: A, b: B): P<A, B> { P<A, B>(a, b) } }\n" +
                "type X<A, B> = P<A, B>\ntype Y<B> = X<Int64, B>\n" +
                "main() { let y: Y<String> = Y(1, \"s\")\n let z: Y<String> = Y.mk(2, \"t\")\n println(y.b + z.b) }\n")
        }
    }

    @TestCase
    func inapplicableExtensionMembersAreNotInherited(): Unit {
        Isolated("inapplicableExtensionMembersAreNotInherited") { =>
            let prefix = "interface I { func m(): Int64 }\nopen class B<T> {}\n" +
                "extend<T> B<T> where T <: ToString { public func m(): String { \"b\" } }\nclass NT {}\n"
            ExpectAccepted(prefix +
                "class D <: B<NT> & I { public func m(): Int64 { 3 } }\nmain() { println(D().m()) }\n")
        }
    }

    @TestCase
    func foreignFunctionAnnotationTargetIsChecked(): Unit {
        Isolated("foreignFunctionAnnotationTargetIsChecked") { =>
            let declare = { target: String => "@Annotation[target: [" + target + "]]\n" +
                "public class An { public const init() {} }\n@An\nforeign func foo(): Unit\nmain() {}\n" }
            ExpectAccepted(declare("GlobalFunction"))
            let (success, output) = CompileToChir(declare("Type"), 1)
            println(output)
            @Expect(!success)
        }
    }
}
