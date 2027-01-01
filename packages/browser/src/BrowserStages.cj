package cjcj::browser

import std.collection.ArrayList
import std.time.MonoTime
import cjcj::basic.{DiagHandlerKind, Diagnostic, DiagnosticHandler, DiagSeverity}
import cjcj::frontend.{CompilerInstance, CompilerStages, DiagnosticEngine}
import cjcj::option.OutputMode
import cjcj::sema.HasMainDecl

type BrowserDiagnostic = (String, String, Int64, Int64, String, String)

// Capture positionless diagnostics too: the CLI category store only retains non-default ranges.
class BrowserDiagnostics <: DiagnosticHandler {
    let messages = ArrayList<BrowserDiagnostic>()
    private let pending = ArrayList<Diagnostic>()
    private var failed = false

    init(engine: DiagnosticEngine) {
        super(engine.AsBasicDiagnosticEngine(), DiagHandlerKind.COMPILER_HANDLER)
        diag.SetIsEmitter(false)
        diag.RegisterHandler(this)
    }

    public override func HandleDiagnose(d: Diagnostic): Unit {
        synchronized(mtx) {
            let pos = d.GetBegin()
            if (HasPrevDiag(pos, d.errorMessage, kind: d.GetDiagKind(), severity: d.diagSeverity)) { return }
            SetPrevDiag(pos, d.errorMessage, kind: d.GetDiagKind(), severity: d.diagSeverity)
            pending.add(d)
            if (d.diagSeverity == DiagSeverity.DS_ERROR) { diag.IncreaseErrorCount(d.diagCategory) }
            if (d.diagSeverity == DiagSeverity.DS_WARNING) { diag.IncreaseWarningCount(d.diagCategory) }
        }
    }

    func fail(code: String, message: String): Unit {
        messages.add(("error", "", 0, 0, code, message))
        failed = true
    }

    func check(ok: Bool): Bool {
        for (d in pending) {
            let severity = match (d.diagSeverity) {
                case DiagSeverity.DS_ERROR =>
                    failed = true
                    "error"
                case DiagSeverity.DS_WARNING => "warning"
                case _ => "note"
            }
            let pos = d.GetBegin()
            let path = if (pos.fileID > 0 && diag.HasSourceManager()) { diag.GetSourceManager().GetSource(pos.fileID).path } else { "" }
            messages.add((severity, path, Int64(pos.line), Int64(pos.column), "CJC${d.GetDiagKind()}", d.errorMessage))
        }
        pending.clear()
        if (let Some(error) <- takeFloatLiteralError()) { fail("E_FLOAT_LITERAL", error) }
        if (!failed && (!ok || diag.GetErrorCount() > 0)) { fail("CJC", "Compilation failed") }
        return !failed
    }

    func check(): Bool { check(true) }

    func singleModule(kind: String, count: Int64): Bool {
        if (count == 1) { return true }
        fail("E_MODULE_COUNT", "Expected one ${kind} module, got ${count}")
        return false
    }

    func failure(started: MonoTime): String {
        check(false)
        buildResultJson(false, messages, 0, [], (MonoTime.now() - started).toMilliseconds(), None)
    }
}

// Keep the frontend's pipeline ordering and plugin cleanup. Resolve the mode after
// conditional compilation and macro expansion, before sema builds the JS surface.
class BrowserStages <: CompilerStages {
    BrowserStages(let core: CompilerInstance, let sink: BrowserDiagnostics, let request: CompileRequest) {}

    public func InitCompilerInstance(): Bool { sink.check(core.InitCompilerInstance()) }
    public func PerformPluginLoad(): Bool { sink.check(core.PerformPluginLoad()) }
    public func PerformParse(): Bool { sink.check(core.PerformParse()) }
    public func PerformConditionCompile(): Bool { sink.check(core.PerformConditionCompile()) }
    public func PerformImportPackage(): Bool { sink.check(core.PerformImportPackage()) }
    public func PerformMacroExpand(): Bool {
        if (!sink.check(core.PerformMacroExpand())) { return false }
        if (request.outputType.isEmpty()) {
            let exe = core.GetSourcePackages().any { pkg => HasMainDecl(pkg) }
            request.outputType = if (exe) { "exe" } else { "dylib" }
            core.invocation.globalOptions.outputMode = if (exe) { OutputMode.EXECUTABLE } else { OutputMode.SHARED_LIB }
        }
        return true
    }
    public func PerformIncrementalScopeAnalysis(): Bool { sink.check(core.PerformIncrementalScopeAnalysis()) }
    public func PerformSema(): Bool { sink.check(core.PerformSema()) }
    public func PerformDesugarAfterSema(): Bool { sink.check(core.PerformDesugarAfterSema()) }
    public func PerformGenericInstantiation(): Bool { sink.check(core.PerformGenericInstantiation()) }
    public func PerformOverflowStrategy(): Bool { sink.check(core.PerformOverflowStrategy()) }
    public func PerformMangling(): Bool { sink.check(core.PerformMangling()) }
    public func PerformCjoSaving(): Bool { sink.check(core.PerformCjoSaving()) }
    public func PerformCHIRCompilation(): Bool { sink.check(core.PerformCHIRCompilation()) }
    public func PerformCodeGen(): Bool { sink.check(core.PerformCodeGen()) }
    public func PerformResultsSaving(): Bool { sink.check(core.PerformResultsSaving()) }
}
