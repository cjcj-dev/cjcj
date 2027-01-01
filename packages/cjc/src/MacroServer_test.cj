package cjc

import cjcj::basic.CompilerDiagnosticHandler
import cjcj::frontend.{CompileStage, CompilerInstance, CompilerInvocation, DiagnosticEngine}
import cjcj::macro_pkg.{MacroProcMsger, RuntimeInit}
import cjcj::option.{MaybeUInt64, TempFileManager}
import std.collection.HashMap
import std.env.{getCommand, getVariable, getVariables}
import std.fs.{Directory, File, SymbolicLink, removeIfExists}
import std.process.executeWithOutput
import std.unittest.*
import std.unittest.testmacro.*

@When[os == "Linux" || os == "macOS"]
foreign {
    func chmod(path: CString, mode: UInt32): Int32
    func open(path: CString, flags: Int32): Int32
}

@When[os == "Windows"]
private func validMacroServerFixtures(): Array<Array<String>> {
    return [
        ["LSPMacroServer", "3", "4", "0", "C:\\sdk\\bin\\cjc.exe"],
        ["LSPMacroServer", "3", "4", "1", "C:\\sdk\\bin\\cjc.exe"],
    ]
}

@When[os != "Windows"]
private func validMacroServerFixtures(): Array<Array<String>> {
    return [
        ["LSPMacroServer", "3", "4", "0", "/sdk/bin/cjc", "100"],
        ["LSPMacroServer", "3", "4", "1", "/sdk/bin/cjc", "100"],
    ]
}

@When[os == "Windows"]
private func invalidMacroServerFixtures(): Array<Array<String>> {
    return [
        ["LSPMacroServer"],
        ["LSPMacroServer", "3", "4", "0"],
        ["LSPMacroServer", "3", "4", "0", "C:\\sdk\\bin\\cjc.exe", "extra"],
        ["LSPMacroServer", "", "4", "0", "C:\\sdk\\bin\\cjc.exe"],
        ["LSPMacroServer", "abc", "4", "0", "C:\\sdk\\bin\\cjc.exe"],
        ["LSPMacroServer", "3", "xyz", "0", "C:\\sdk\\bin\\cjc.exe"],
        ["LSPMacroServer", "3", "4", "0", ""],
    ]
}

@When[os != "Windows"]
private func invalidMacroServerFixtures(): Array<Array<String>> {
    return [
        ["LSPMacroServer"],
        ["LSPMacroServer", "3", "4", "0"],
        ["LSPMacroServer", "3", "4", "0", "/sdk/bin/cjc", "100", "extra"],
        ["LSPMacroServer", "", "4", "0", "/sdk/bin/cjc", "100"],
        ["LSPMacroServer", "abc", "4", "0", "/sdk/bin/cjc", "100"],
        ["LSPMacroServer", "3", "xyz", "0", "/sdk/bin/cjc", "100"],
        ["LSPMacroServer", "3", "4", "0", "", "100"],
        ["LSPMacroServer", "3", "4", "0", "/sdk/bin/cjc", "0"],
        ["LSPMacroServer", "3", "4", "0", "/sdk/bin/cjc", "pid"],
    ]
}

@Test
class MacroServerTest {
    @TestCase
    func validatesArgumentsAndRejectsInvalidDescriptors(): Unit {
        for (valid in validMacroServerFixtures()) {
            @Expect(IsMacroServerArgsValid(valid), true)
        }
        for (invalid in invalidMacroServerFixtures()) {
            @Expect(IsMacroServerArgsValid(invalid), false)
        }
        @Expect(RunMacroServer(["LSPMacroServer"], monitorParent: false), 1)
    }

    @TestCase
    func resolvesExecutableAndHomePathsFromFileOrDirectory(): Unit {
        let root = Directory.createTemp(".").toString()
        try {
            let binDir = root + "/bin"
            Directory.create(binDir)
            let exePath = binDir + "/cjc"
            File.writeTo(exePath, "".toArray())

            let (fromFile, homeFromFile) = ResolveMacroServerPaths(exePath, None, isWindows: false)
            @Expect(fromFile, exePath)
            @Expect(homeFromFile.endsWith(root[2..]) || homeFromFile == root, true)

            let (fromDir, homeFromDir) = ResolveMacroServerPaths(binDir, None, isWindows: false)
            @Expect(fromDir, binDir + "/cjc")
            @Expect(homeFromDir, homeFromFile)

            let (_, overrideHome) = ResolveMacroServerPaths(exePath, Some("/custom/sdk"), isWindows: false)
            @Expect(overrideHome, "/custom/sdk")

            let (winQuoted, _) = ResolveMacroServerPaths("C:\\sdk\\bin\"", Some("C:\\sdk"), isWindows: true)
            @Expect(winQuoted, "C:\\sdk\\bin\\")
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }
}

@When[os == "Linux" || os == "macOS"]
@Test
class MacroServerPosixTest {
    @TestCase
    func rejectsNonPipeFileDescriptors(): Unit {
        let key = "CJCJ_TEST_MACRO_SERVER_NONPIPE"
        if (getVariable(key) != Some("1")) {
            let env = HashMap<String, String>(getVariables())
            env[key] = "1"
            let (rc, out, err) = executeWithOutput(getCommand(),
                ["--filter=MacroServerPosixTest.rejectsNonPipeFileDescriptors", "--no-color", "--no-progress", "--show-all-output"],
                environment: env)
            if (rc != 0) { println(String.fromUtf8(out) + String.fromUtf8(err)) }
            @Assert(rc, 0)
            @Assert(String.fromUtf8(out).contains("rejectsNonPipeFileDescriptors"))
            return
        }
        let sdk = getVariable("CANGJIE_HOME").getOrThrow()
        let root = Directory.createTemp(".").toString()
        try {
            // An empty regular file yields immediate EOF on read; only checkServerPipes rejects it with rc=1.
            let filePath = root + "/empty_regular.txt"
            File.writeTo(filePath, "".toArray())
            var fd: Int32 = -1
            try (cPath = unsafe { LibC.mallocCString(filePath) }.asResource()) {
                fd = unsafe { open(cPath.value, 0i32) }
            }
            @Assert(fd >= 0)
            try {
                let rc = RunMacroServer(["LSPMacroServer", fd.toString(), fd.toString(), "0", sdk + "/bin/cjc", "1"],
                    monitorParent: false)
                @Expect(rc, 1)
            } finally {
                unsafe { let _ = close(fd) }
            }
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }
}

@When[os == "Linux"]
@Test
class MacroServerEndToEndTest {
    @TestCase
    func serverChildTrampoline(): Unit {
        if (getVariable("CJCJ_TEST_MACRO_SERVER_RUN") != Some("1")) {
            return
        }
        let args = [
            "LSPMacroServer",
            getVariable("CJCJ_MSRV_A1").getOrThrow(),
            getVariable("CJCJ_MSRV_A2").getOrThrow(),
            getVariable("CJCJ_MSRV_A3").getOrThrow(),
            getVariable("CJCJ_MSRV_A4").getOrThrow(),
            getVariable("CJCJ_MSRV_A5").getOrThrow(),
        ]
        let rc = RunMacroServer(args, monitorParent: true)
        if (let Some(marker) <- getVariable("CJCJ_MSRV_MARKER")) {
            File.writeTo(marker, rc.toString().toArray())
        }
        @Assert(rc, 0)
    }

    private func runInChild(name: String, body: (String, String) -> Unit): Unit {
        let key = "CJCJ_TEST_MACRO_SERVER_CHILD"
        if (getVariable(key) == Some(name)) {
            let sdk = getVariable("CANGJIE_HOME").getOrThrow()
            let root = Directory.createTemp(".").toString()
            try {
                body(root, sdk)
            } finally {
                MacroProcMsger.GetInstance().CloseMacroSrv()
                TempFileManager.Instance().DeleteTempFiles()
                RuntimeInit.GetInstance().CloseRuntime()
                let _ = removeIfExists(root, recursive: true)
            }
            return
        }
        let env = HashMap<String, String>(getVariables())
        env[key] = name
        let (rc, out, err) = executeWithOutput(getCommand(),
            ["--filter=MacroServerEndToEndTest." + name, "--no-color", "--no-progress", "--show-all-output"],
            environment: env)
        if (rc != 0) { println(String.fromUtf8(out) + String.fromUtf8(err)) }
        @Assert(rc, 0)
        @Assert(String.fromUtf8(out).contains(name))
    }

    private func compileMacroFixture(root: String, sdk: String): Unit {
        let defs = root + "/srvtest.cj"
        File.writeTo(defs, """
            macro package srvtest
            import std.ast.*

            public macro AddTen(input: Tokens): Tokens {
                return quote((\$(input) + 10))
            }

            public macro TagAttr(attr: Tokens, input: Tokens): Tokens {
                return quote((\$(attr) + \$(input)))
            }

            public macro EmitWarn(input: Tokens): Tokens {
                diagReport(DiagReportLevel.WARNING, input, "macro server warning", "from pure cangjie server")
                return input
            }
            """.toArray())
        let (rc, out, err) = executeWithOutput(sdk + "/bin/cjc", ["--compile-macro", defs, "-o", root])
        if (rc != 0) { println(String.fromUtf8(out) + String.fromUtf8(err)) }
        @Assert(rc, 0)
    }

    private func stageTestSdk(root: String, sdk: String, marker: String): String {
        let fakeSdk = root + "/sdk"
        Directory.create(fakeSdk + "/bin", recursive: true)
        Directory.create(fakeSdk + "/tools/bin", recursive: true)
        SymbolicLink.create(fakeSdk + "/bin/cjc", to: sdk + "/bin/cjc")
        for (dir in ["runtime", "modules", "lib", "third_party"]) {
            SymbolicLink.create(fakeSdk + "/" + dir, to: sdk + "/" + dir)
        }
        let srv = fakeSdk + "/tools/bin/LSPMacroServer"
        let exe = getCommand()
        let script = "#!/bin/sh\n" +
            "export CJCJ_TEST_MACRO_SERVER_RUN=1\n" +
            "export CJCJ_MSRV_A1=\"$1\"\n" +
            "export CJCJ_MSRV_A2=\"$2\"\n" +
            "export CJCJ_MSRV_A3=\"$3\"\n" +
            "export CJCJ_MSRV_A4=\"$4\"\n" +
            "export CJCJ_MSRV_A5=\"$5\"\n" +
            "export CJCJ_MSRV_MARKER=\"" + marker + "\"\n" +
            "exec \"" + exe + "\" --filter=MacroServerEndToEndTest.serverChildTrampoline --no-color --no-progress\n"
        File.writeTo(srv, script.toArray())
        try (cPath = unsafe { LibC.mallocCString(srv) }.asResource()) {
            @Assert(unsafe { chmod(cPath.value, 493u32) }, 0i32)
        }
        return fakeSdk
    }

    private func expandViaPureServer(root: String, sdk: String, parallel: Bool): Unit {
        compileMacroFixture(root, sdk)
        let marker = root + "/server_rc.txt"
        let fakeSdk = stageTestSdk(root, sdk, marker)
        let consumer = root + "/consumer.cj"
        File.writeTo(consumer, """
            import srvtest.*

            public func compute(): Int64 {
                let a = @AddTen(32)
                let b = @TagAttr[100](23)
                let c = @EmitWarn(7)
                return a + b + c
            }

            main(): Int64 {
                return compute()
            }
            """.toArray())
        for (round in 0..2) {
            let invocation = CompilerInvocation()
            let opts = invocation.globalOptions
            opts.cangjieHome = fakeSdk
            opts.executablePath = fakeSdk + "/bin/cjc"
            opts.enableMacroInLSP = true
            opts.enableParallelMacro = parallel
            opts.jobs = MaybeUInt64(2u64)
            opts.importPaths.add(root)
            opts.srcFiles.add(consumer)
            opts.output = root + "/out_" + round.toString()
            opts.SetCompilationCachedPath()
            let diag = DiagnosticEngine()
            let basicDiag = diag.AsBasicDiagnosticEngine()
            let handler = CompilerDiagnosticHandler(basicDiag, noColor: true)
            handler.SetOutToStringStream()
            basicDiag.RegisterHandler(handler)
            try {
                let ci = CompilerInstance(invocation, diag)
                ci.buildTrie = false
                let ok = ci.Compile(stage: CompileStage.SEMA)
                if (!ok || diag.GetErrorCount() != 0) {
                    println(handler.GetOutString())
                }
                @Assert(ok)
                @Expect(diag.GetErrorCount(), 0u64)
                let expanded = String.fromUtf8(File.readFrom(consumer + ".macrocall"))
                @Expect(expanded.contains("(32 + 10)"), true)
                @Expect(expanded.contains("(100 + 23)"), true)
                let diagOutput = handler.GetOutString()
                @Expect(diagOutput.contains("macro server warning"), true)
                @Expect(diagOutput.contains("from pure cangjie server"), true)
                @Expect(MacroProcMsger.GetInstance().macroSrvRun.load(), true)
            } finally {
                diag.close()
            }
        }
        MacroProcMsger.GetInstance().CloseMacroSrv()
        @Expect(MacroProcMsger.GetInstance().macroSrvRun.load(), false)
        @Expect(String.fromUtf8(File.readFrom(marker)), "0")
    }

    @TestCase
    func expandsRealMacrosOverPipesInSerialMode(): Unit {
        runInChild("expandsRealMacrosOverPipesInSerialMode", { root, sdk =>
            expandViaPureServer(root, sdk, false)
        })
    }

    @TestCase
    func expandsRealMacrosOverPipesInParallelMode(): Unit {
        runInChild("expandsRealMacrosOverPipesInParallelMode", { root, sdk =>
            expandViaPureServer(root, sdk, true)
        })
    }
}
