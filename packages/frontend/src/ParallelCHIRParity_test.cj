package cjcj::frontend

import std.collection.ArrayList
import std.env.getVariable
import std.fs.Directory as FSDirectory
import std.fs.File as FSFile
import std.fs.removeIfExists
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::chir.ARENA_INVALID_ID
import cjcj::option.{CandidateEmitCHIRPhase, MaybeUInt64, OptimizationLevel, OutputMode}

private func TestTempDir(): String {
    for (key in ["TMPDIR", "TEMP", "TMP"]) {
        if (let Some(value) <- getVariable(key)) {
            if (!value.isEmpty()) { return value }
        }
    }
    return "/tmp"
}

@Test
class ParallelCHIRParityTest {
    private func Lower(root: String, jobs: UInt64): (Array<UInt8>, Array<String>) {
        let invocation = CompilerInvocation()
        let opts = invocation.globalOptions
        opts.cangjieHome = getVariable("CANGJIE_HOME").getOrThrow()
        opts.executablePath = opts.cangjieHome + "/bin/cjc"
        opts.srcFiles.add(root + "/input.cj")
        opts.output = root + "/result.a"
        opts.outputMode = OutputMode.STATIC_LIB
        opts.emitCHIRPhase = CandidateEmitCHIRPhase.OPT
        opts.optimizationLevel = OptimizationLevel.O2
        opts.jobs = MaybeUInt64(jobs)
        opts.SetCompilationCachedPath()
        opts.UpdateCachedDirName("parallel-chir")
        let instance = CompilerInstance(invocation, DiagnosticEngine())
        instance.buildTrie = false
        if (!instance.Compile(stage: CompileStage.CHIR)) { throw IllegalStateException("fixture failed to compile") }
        try {
            let data = instance.chirData.getOrThrow()
            @Assert(data.GetCurrentRealCHIRPackage().getOrThrow().GetGlobalFuncsWithBody().isEmpty())
            let arena = data.GetArenaPackage().getOrThrow()
            let wire = arena.ToWirePackage()
            let output = ArrayList<String>()
            let calls = arena.funcUses
            let globals = arena.globalUses
            var bodies = 0i64
            for (body in wire.functions) {
                let id = body.FunctionId()
                if (body.RootGroup() != ARENA_INVALID_ID) { bodies++ }
                if (let Some(users) <- calls.get(id)) {
                    for ((owner, expr) in users) { output.add("function ${id}: ${owner}/${expr}") }
                }
            }
            for (id in wire.globals) {
                if (let Some(users) <- globals.get(id)) {
                    for ((owner, expr) in users) { output.add("global ${id}: ${owner}/${expr}") }
                }
            }
            @Assert(bodies >= 17)
            @Assert(!output.isEmpty())
            return (FSFile.readFrom(opts.output), output.toArray())
        } finally {
            instance.FreeCHIRData()
        }
    }

    @TestCase
    func matchesSerialBodiesSymbolsAndUsers(): Unit {
        let root = FSDirectory.createTemp(TestTempDir()).toString()
        try {
            var source = "package parallelchir\npublic func leaf(x: Int64): Int64 { x + 1 }\n"
            for (i in 0..16) {
                source += "public func f${i}(x: Int64): Int64 { if (x > 0) { leaf(x) } else { x } }\n"
            }
            FSFile.writeTo(root + "/input.cj", source.toArray())
            let (serial, serialUsers) = Lower(root, 1u64)
            let (parallel, parallelUsers) = Lower(root, 8u64)
            @Assert(!serial.isEmpty())
            @Expect(parallel == serial)
            @Expect(parallelUsers, serialUsers)
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }
}
