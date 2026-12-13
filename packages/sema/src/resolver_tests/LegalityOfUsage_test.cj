package cjcj::sema.resolver_tests

import cjcj::ast.{ASTContext, Attribute, ClassDecl, ClassTy, File, Package, VarDecl}
import cjcj::basic.{DiagCategory, DiagEngineErrorCode, DiagHandlerKind, Diagnostic, DiagnosticEngine, DiagnosticHandler,
    INVALID_POSITION, Position}
import cjcj::option.{GlobalOptions, MaybeUInt64}
import cjcj::sema.{TypeCheckerImpl, TypeManager}
import cjcj::sema.LegalityOfUsage.CheckLegalityOfUsage
import cjcj::utils.ConcurrencyBudget
import std.collection.{ArrayList, HashMap}
import std.env.{getCommand, getVariables}
import std.process.executeWithOutput
import std.unittest.*
import std.unittest.testmacro.*

private class LegalityDiagnosticRecorder <: DiagnosticHandler {
    public let lines = ArrayList<Int64>()

    public init(diag: DiagnosticEngine) { super(diag, DiagHandlerKind.LSP_HANDLER) }

    public override func HandleDiagnose(diagnostic: Diagnostic): Unit {
        lines.add(diagnostic.mainHint.range.begin.line)
    }
}

@Test
class LegalityOfUsageTest {
    // Run the serial and parallel cases with their exact requested widths.
    private func runStandalone(name: String): Bool {
        if (!ConcurrencyBudget.Get().IsEnabled()) { return false }
        let env = HashMap<String, String>(getVariables())
        env["CJPM_JOBSERVER"] = "0"
        let (rc, out, err) = executeWithOutput(getCommand(),
            ["--filter=LegalityOfUsageTest." + name, "--no-color", "--no-progress"], environment: env)
        if (rc != 0) { println(String.fromUtf8(out) + String.fromUtf8(err)) }
        @Assert(rc, 0)
        return true
    }

    private func ExposeHiddenType(line: Int64, invalidEnd!: Bool = false): VarDecl {
        let hidden = ClassDecl()
        hidden.begin = Position(line, 5)
        hidden.end = Position(line, 6)
        let ty = ClassTy("Hidden", hidden, [])
        hidden.SetTy(ty)
        let exposed = VarDecl()
        exposed.begin = Position(line, 1)
        exposed.end = if (invalidEnd) { INVALID_POSITION } else { Position(line, 2) }
        exposed.SetTy(ty)
        exposed.EnableAttr(Attribute.PUBLIC)
        return exposed
    }

    private func Run(pkg: Package, diag: DiagnosticEngine, jobs: UInt64, checkClosures: () -> Unit): Unit {
        let manager = TypeManager()
        let impl = TypeCheckerImpl(typeManager: manager)
        let opts = GlobalOptions()
        opts.jobs = MaybeUInt64(jobs)
        @Assert(opts.GetJobs(), jobs)
        let _ = CheckLegalityOfUsage(ASTContext(pkg), pkg, diag, manager, impl, { _ => () },
            { _, _ => checkClosures() }, opts: opts)
    }

    @TestCase
    func workerFailureReplaysOnlyTheSerialDiagnosticPrefix(): Unit {
        if (runStandalone("workerFailureReplaysOnlyTheSerialDiagnosticPrefix")) { return }
        for (jobs in [1u64, 4u64]) {
            let pkg = Package()
            for (_ in 0..3) { pkg.files.add(File()) }
            let diag = DiagnosticEngine()
            let recorder = LegalityDiagnosticRecorder(diag)
            diag.RegisterHandler(recorder)
            var thrown: Option<String> = None
            try {
                Run(pkg, diag, jobs, { =>
                    pkg.files[0].decls.add(ExposeHiddenType(1))
                    pkg.files[1].decls.add(ExposeHiddenType(2))
                    pkg.files[1].decls.add(ExposeHiddenType(3, invalidEnd: true))
                    pkg.files[2].decls.add(ExposeHiddenType(4))
                })
            } catch (e: IllegalStateException) {
                thrown = Some(e.message)
            }
            @Assert(thrown.getOrThrow(), "end of range is zero")
            @Expect(recorder.lines.toArray() == [1, 2])
        }
    }

    @TestCase
    func callbackDiagnosticModeChangesReachTheNextPass(): Unit {
        if (runStandalone("callbackDiagnosticModeChangesReachTheNextPass")) { return }
        for (jobs in [1u64, 4u64]) {
            let pkg = Package()
            pkg.files.add(File())
            pkg.files.add(File())
            let diag = DiagnosticEngine()
            let recorder = LegalityDiagnosticRecorder(diag)
            diag.RegisterHandler(recorder)
            Run(pkg, diag, jobs, { =>
                let _ = diag.DisableDiagnose()
                diag.EnableCheckRangeErrorCodeRatherICE()
                pkg.files[0].decls.add(ExposeHiddenType(1))
                pkg.files[1].decls.add(ExposeHiddenType(2, invalidEnd: true))
            })
            let (status, _) = diag.GetCategoryDiagnosticsString(DiagCategory.SEMA)
            @Expect(status == DiagEngineErrorCode.DIAG_RANGE_ERROR)
            @Expect(recorder.lines.isEmpty())
            let stored = diag.GetStoredDiags()
            @Assert(stored.size, 2)
            @Expect(stored[0].mainHint.range.begin.line, 1)
            @Expect(stored[1].mainHint.range.begin.line, 2)
        }
    }
}
