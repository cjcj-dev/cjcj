package cjcj::frontend

import std.collection.ArrayList
import std.env.getVariable
import std.fs.Directory as FSDirectory
import std.fs.File as FSFile
import std.fs.removeIfExists
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::option.{CandidateEmitCHIRPhase, MaybeUInt64, OptimizationLevel, OutputMode}

@Test
class ParallelCHIRParityTest {
    private func Lower(root: String, jobs: UInt64): Array<String> {
        let invocation = CompilerInvocation()
        let opts = invocation.globalOptions
        opts.cangjieHome = getVariable("CANGJIE_HOME").getOrThrow()
        opts.executablePath = opts.cangjieHome + "/bin/cjc"
        opts.srcFiles.add(root + "/input.cj")
        opts.output = root + "/result.a"
        opts.outputMode = OutputMode.STATIC_LIB
        // OPT emission exercises the legacy bodies and their use lists.
        opts.emitCHIRPhase = CandidateEmitCHIRPhase.OPT
        opts.optimizationLevel = OptimizationLevel.O2
        opts.jobs = MaybeUInt64(jobs)
        opts.SetCompilationCachedPath()
        opts.UpdateCachedDirName("parallel-chir")
        let instance = CompilerInstance(invocation, DiagnosticEngine())
        instance.buildTrie = false
        if (!instance.Compile(stage: CompileStage.CHIR)) { throw IllegalStateException("fixture failed to compile") }
        let pkg = instance.chirData.getOrThrow().GetCurrentRealCHIRPackage().getOrThrow()
        let output = ArrayList<String>()
        for (fn in pkg.GetGlobalFunctionsRef()) {
            output.add(fn.GetIdentifier())
            if (fn.GetBody().isSome()) { output.add(fn.ToString(0)) }
            for (user in fn.GetUsersRef()) {
                output.add(user.GetTopLevelFunc().getOrThrow().GetIdentifier() + " " + user.OperandsToString())
            }
        }
        return output.toArray()
    }

    @TestCase
    func matchesSerialBodiesSymbolsAndUsers(): Unit {
        let root = FSDirectory.createTemp(getVariable("TMPDIR").getOrThrow()).toString()
        try {
            var source = "package parallelchir\npublic func leaf(x: Int64): Int64 { x + 1 }\n"
            for (i in 0..16) {
                source += "public func f${i}(x: Int64): Int64 { if (x > 0) { leaf(x) } else { x } }\n"
            }
            FSFile.writeTo(root + "/input.cj", source.toArray())
            let serial = Lower(root, 1u64)
            @Assert(!serial.isEmpty())
            @Expect(Lower(root, 8u64), serial)
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }
}
