package cjc

import cjcj::basic.CompilerDiagnosticHandler
import cjcj::frontend.{CompileStage, CompilerInstance, CompilerInvocation, DiagnosticEngine}
import cjcj::option.{MaybeUInt64, OutputMode}
import std.collection.HashMap
import std.env.{getCommand, getVariable, getVariables}
import std.fs.{Directory, removeIfExists}
import std.fs.File as FSFile
import std.process.executeWithOutput
import std.unittest.*
import std.unittest.testmacro.*

// Each case is a program from an upstream fix; every test runs in its own process because the frontend keeps global
// state between compilations.
@Test
class UpstreamBackport0101Test {
    private static let CHILD_KEY = "CJCJ_TEST_UPSTREAM_BACKPORT_0101_CHILD"

    private func Isolated(name: String, body: () -> Unit): Unit {
        if (getVariable(CHILD_KEY) == Some(name)) {
            body()
            return
        }
        let env = HashMap<String, String>(getVariables())
        env[CHILD_KEY] = name
        let (rc, out, err) = executeWithOutput(getCommand(),
            ["--filter=UpstreamBackport0101Test." + name, "--no-color", "--no-progress", "--show-all-output"],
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
