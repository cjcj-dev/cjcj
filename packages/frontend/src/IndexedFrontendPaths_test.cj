package cjcj::frontend

import cjcj::ast.{Attribute, Decl, File, FuncDecl, Package}
import cjcj::basic.CompilerDiagnosticHandler
import cjcj::modules.CjoFlatBuffer
import cjcj::option.{MaybeUInt64, OutputMode}
import cjcj::utils.ConcurrencyBudget
import std.collection.{ArrayList, HashMap}
import std.env.{getCommand, getVariable, getVariables}
import std.fs.{Directory, removeIfExists}
import std.fs.File as SourceFile
import std.process.executeWithOutput
import std.unittest.*
import std.unittest.testmacro.*

private func TestTempDir(): String {
    for (key in ["TMPDIR", "TEMP", "TMP"]) {
        if (let Some(value) <- getVariable(key)) {
            if (!value.isEmpty()) { return value }
        }
    }
    return "/tmp"
}

@Test
class IndexedFrontendPathsTest {
    private func Compiler(root: String, files: Array<String>, jobs: UInt64): CompilerInstance {
        let invocation = CompilerInvocation()
        let opts = invocation.globalOptions
        opts.cangjieHome = getVariable("CANGJIE_HOME").getOrThrow()
        opts.executablePath = opts.cangjieHome + "/bin/cjc"
        opts.output = root + "/result.a"
        opts.outputMode = OutputMode.STATIC_LIB
        opts.disableCodeGen = true
        opts.jobs = MaybeUInt64(jobs)
        opts.importPaths.add(root)
        for (file in files) { opts.srcFiles.add(root + "/" + file) }
        opts.SetCompilationCachedPath()
        opts.UpdateCachedDirName("indexed-frontend")
        let instance = CompilerInstance(invocation, DiagnosticEngine())
        instance.buildTrie = false
        return instance
    }

    @TestCase
    func manglingCollectsFirstOccurrenceByPackageAndReference(): Unit {
        let compiler = CompilerInstance(CompilerInvocation(), DiagnosticEngine())
        let a = Package("a")
        let b = Package("b")
        let fileA = File()
        let laterA = File()
        let fileB = File()
        let first = FuncDecl()
        let second = FuncDecl()
        let third = FuncDecl()
        let unused = FuncDecl()
        unused.EnableAttr(Attribute.IMPORTED)
        let used = FuncDecl()
        used.EnableAttr(Attribute.IMPORTED)
        used.isUsedImports = true
        fileA.decls.add(all: ArrayList<Decl>([first, unused, second, first]))
        laterA.decls.add(all: ArrayList<Decl>([second, third]))
        a.files.add(fileA)
        a.files.add(laterA)
        a.genericInstantiatedDecls.add(all: ArrayList<Decl>([third, used, used]))
        fileB.decls.add(all: ArrayList<Decl>([first, third, unused, first]))
        b.files.add(fileB)
        compiler.GetPackages().add(a)
        compiler.GetPackages().add(b)

        let actual = compiler.CollectManglingDecls()
        let expected: Array<(String, Decl)> =
            [("a", first), ("a", second), ("a", third), ("a", used), ("b", first), ("b", third)]
        @Assert(actual.size, expected.size)
        for (i in 0..actual.size) {
            @Expect(actual[i][0], expected[i][0])
            @Expect(refEq(actual[i][1], expected[i][1]))
        }
    }

    @TestCase
    func cjoDeclarationPackageNamesShareOneWireString(): Unit {
        let root = Directory.createTemp(TestTempDir()).toString()
        try {
            SourceFile.writeTo(root + "/lib.cj", """
                package wirepool
                public func first(): Int64 { 1 }
                public func second(): Int64 { 2 }
                """.toArray())
            let compiler = Compiler(root, ["lib.cj"], 1u64)
            @Assert(compiler.Compile(stage: CompileStage.MANGLING))
            let pkg = compiler.GetSourcePackages()[0]
            let bytes = compiler.ExportAST(false, pkg)
            let reader = CjoFlatBuffer(bytes)
            @Assert(reader.VerifyPackageBuffer())
            let decls = reader.VectorField(reader.RootTable(), 20)
            let offsets = ArrayList<Int64>()
            for (i in 0..reader.VectorLength(decls)) {
                let table = reader.VectorOffsetElement(decls, i)
                let name = reader.StringField(table, 18)
                if (name == "first" || name == "second") {
                    @Expect(reader.StringField(table, 8), "wirepool")
                    offsets.add(reader.OffsetField(table, 8))
                }
            }
            @Assert(offsets.size, 2)
            @Expect(offsets[0], offsets[1])

            SourceFile.writeTo(root + "/wirepool.cjo", bytes)
            SourceFile.writeTo(root + "/client.cj", """
                package wireclient
                import wirepool.first
                import wirepool.second
                public func sum(): Int64 { first() + second() }
                """.toArray())
            let client = Compiler(root, ["client.cj"], 1u64)
            @Assert(client.Compile(stage: CompileStage.MANGLING))
            @Expect(client.diag.GetErrorCount(), 0u64)
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    private func LegalityOutput(root: String, jobs: UInt64): String {
        let compiler = Compiler(root, ["a.cj", "b.cj"], jobs)
        @Assert(compiler.invocation.globalOptions.GetJobs(), jobs)
        let diag = compiler.diag.AsBasicDiagnosticEngine()
        let handler = CompilerDiagnosticHandler(diag, noColor: true)
        handler.SetOutToStringStream()
        diag.RegisterHandler(handler)
        @Expect(!compiler.Compile(stage: CompileStage.SEMA))
        @Expect(diag.GetErrorCount(), 6u64)
        return handler.GetOutString()
    }

    @TestCase
    func postTypeCheckDiagnosticsMatchByteForByteAcrossJobs(): Unit {
        // This comparison needs both requested widths, even under make -j.
        if (ConcurrencyBudget.Get().IsEnabled()) {
            let env = HashMap<String, String>(getVariables())
            env["CJPM_JOBSERVER"] = "0"
            let (rc, out, err) = executeWithOutput(getCommand(),
                ["--filter=IndexedFrontendPathsTest.postTypeCheckDiagnosticsMatchByteForByteAcrossJobs",
                    "--no-color", "--no-progress"], environment: env)
            if (rc != 0) { println(String.fromUtf8(out) + String.fromUtf8(err)) }
            @Assert(rc, 0)
            return
        }
        let root = Directory.createTemp(TestTempDir()).toString()
        try {
            SourceFile.writeTo(root + "/a.cj", """
                package legalityorder
                class HiddenA {}
                public func exposeA1(x: HiddenA): Unit {}
                public func exposeA2(x: HiddenA): Unit {}
                unsafe func dangerA(): Unit {}
                func callA(): Unit { dangerA() }
                """.toArray())
            SourceFile.writeTo(root + "/b.cj", """
                package legalityorder
                class HiddenB {}
                public func exposeB1(x: HiddenB): Unit {}
                public func exposeB2(x: HiddenB): Unit {}
                unsafe func dangerB(): Unit {}
                func callB(): Unit { dangerB() }
                """.toArray())
            let serial = LegalityOutput(root, 1u64)
            @Expect(serial.contains("exposeA1") && serial.contains("exposeA2"))
            @Expect(serial.contains("exposeB1") && serial.contains("exposeB2"))
            @Expect(serial.contains("dangerA") && serial.contains("dangerB"))
            @Expect(LegalityOutput(root, 8u64), serial)
            @Expect(LegalityOutput(root, 16u64), serial)
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }
}
