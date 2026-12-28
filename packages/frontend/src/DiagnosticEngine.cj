package cjcj::frontend

public import cjcj::basic.{
    BEGIN_POSITION, CANGJIE_VERSION, DEFAULT_POSITION, INVALID_POSITION, DiagCategory, DiagColor, DiagKindRefactor,
    DiagHelp, DiagSeverity, DiagnosticBuilder, IntegratedString, MakeRange, Position, PositionStatus, Range, Source,
    SourceManager
}
import cjcj::basic.Diagnostic as BasicDiagnostic
import cjcj::basic.DiagFormat as BasicDiagFormat
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.Range as BasicRange
import cjcj::meta_transformation.{PluginDiagnostic, PluginDiagSeverity}
import std.sync.AtomicInt64
import std.collection.ArrayList
import cjcj::modules.CjoDiagnostics

public class DiagnosticEngine <: Resource & CjoDiagnostics {
    private let impl: BasicDiagnosticEngine = BasicDiagnosticEngine()
    let pluginRecords = ArrayList<PluginDiagnosticRecord>()
    public func getPluginDiagnostics(): Array<PluginDiagnosticRecord> { pluginRecords.toArray() }
    // Ordinal of the next DiagnoseWithoutLocation call; see PositionlessDiagnosticEnd.
    private let positionlessDiagnostics: AtomicInt64 = AtomicInt64(0)

    public init() {}

    // C++: src/Basic/DiagnosticEngine.cpp:715-718, DiagnosticEngine::~DiagnosticEngine.
    public func close(): Unit { impl.close() }

    public func isClosed(): Bool { return impl.isClosed() }

    public func SetSourceManager(sourceManager: SourceManager): Unit {
        impl.SetSourceManager(sourceManager)
    }

    public func GetSourceManager(): SourceManager {
        return impl.GetSourceManager()
    }

    public func RegisterHandler(format: BasicDiagFormat): Unit {
        impl.RegisterHandler(format)
    }

    public func SetErrorCountLimit(errorCountLimit: Option<UInt64>): Unit {
        impl.SetErrorCountLimit(errorCountLimit)
    }

    public func AsBasicDiagnosticEngine(): BasicDiagnosticEngine {
        return impl
    }

    public func Diagnose(category: DiagCategory, position: Position, message: String): Unit {
        emitFrontendDiagnostic(this, category, position, message, DiagSeverity.DS_ERROR)
    }

    // Reports an error that has no source location but belongs to a deferred category (CHIR). The
    // CompilerDiagnosticHandler prints a deferred category only from its per-category store, and that store
    // rejects a default range (DiagnosticEngine.cj HandleDiagnose; C++ DiagnosticEngine.cpp:957-982), so
    // Diagnose(category, DEFAULT_POSITION, ...) would be counted but never printed. The range keeps
    // begin = DEFAULT_POSITION, which DiagnosticEmitter.Render treats as "no location", and only its end
    // differs from the default so the store keeps it for EmitCategoryDiagnostics. The store is a set keyed by
    // the range (Diagnostic.== / Range.EqualForHash compare begin and end, not the message), so every call
    // gets its own end; a repeated identical message is still dropped earlier by HasPrevDiag(begin, message).
    public func DiagnoseWithoutLocation(category: DiagCategory, message: String): Unit {
        let end = PositionlessDiagnosticEnd(positionlessDiagnostics.fetchAdd(1))
        emitFrontendDiagnosticInRange(this, category, MakeRange(DEFAULT_POSITION, end), message, DiagSeverity.DS_ERROR)
    }

    public func DiagnoseRefactor(kind: DiagKindRefactor, position: Position,
        arguments!: Array<String> = Array<String>()): Unit {
        impl.DiagnoseRefactor(kind, position, arguments: arguments).Emit()
    }

    public func Warn(category: DiagCategory, position: Position, message: String): Unit {
        emitFrontendDiagnostic(this, category, position, message, DiagSeverity.DS_WARNING)
    }

    public func Note(category: DiagCategory, position: Position, message: String): Unit {
        emitFrontendDiagnostic(this, category, position, message, DiagSeverity.DS_NOTE)
    }

    func EmitPluginDiagnostic(id: String, item: PluginDiagnostic): Unit {
        let severity = match (item.severity) {
            case PluginDiagSeverity.ERROR => DiagSeverity.DS_ERROR
            case PluginDiagSeverity.WARNING => DiagSeverity.DS_WARNING
            case PluginDiagSeverity.NOTE => DiagSeverity.DS_NOTE
        }
        let sm = GetSourceManager()
        var pos = DEFAULT_POSITION
        if (let Some(file) <- sm.TryGetFileID(item.filePath) && item.line > 0 && item.column > 0) {
            let candidate = Position(file, Int64(item.line), Int64(item.column))
            if (candidate.line <= sm.GetSource(file).lineOffsets.size &&
                candidate.column <= sm.GetLineEnd(candidate) + 1) { pos = candidate }
        }
        let unlocated = if (pos == DEFAULT_POSITION && !item.filePath.isEmpty()) {
            "${item.filePath}:${item.line}:${item.column}: "
        } else { "" }
        emitFrontendDiagnosticInRange(this, DiagCategory.OTHER, frontendDiagnosticRange(pos),
            "[${id}] " + unlocated + item.message, severity, hint: item.hint)
    }

    public func GetErrorCount(): UInt64 {
        return impl.GetErrorCount()
    }

    public func GetWarningCount(): UInt64 {
        return impl.GetWarningCount()
    }

    public func EmitCategoryDiagnostics(category: DiagCategory): Unit {
        impl.EmitCategoryDiagnostics(category)
    }

    public func EmitCategoryGroup(): Unit {
        impl.EmitCategoryGroup()
    }

    public func ReportErrorAndWarningCount(): Unit {
        impl.ReportErrorAndWarningCount()
    }

    public func HandleDiagnostic(diagnostic: BasicDiagnostic): Unit {
        impl.HandleDiagnostic(diagnostic)
    }
}

// Line -1 keeps it neither DEFAULT_POSITION nor IsZero(), so the range is neither Range.IsDefault() nor
// HasZero(); the per-engine ordinal in the column keeps distinct positionless diagnostics distinct in the
// category store and sorts them in reporting order.
private func PositionlessDiagnosticEnd(ordinal: Int64): Position {
    return Position(0, -1, ordinal)
}

private func emitFrontendDiagnostic(
    diag: DiagnosticEngine,
    category: DiagCategory,
    position: Position,
    message: String,
    severity: DiagSeverity
): Unit {
    emitFrontendDiagnosticInRange(diag, category, frontendDiagnosticRange(position), message, severity)
}

private func emitFrontendDiagnosticInRange(
    diag: DiagnosticEngine,
    category: DiagCategory,
    range: BasicRange,
    message: String,
    severity: DiagSeverity,
    hint!: Option<String> = None
): Unit {
    let diagnostic = BasicDiagnostic()
    diagnostic.isRefactor = true
    diagnostic.diagCategory = category
    diagnostic.diagSeverity = severity
    diagnostic.errorMessage = message
    diagnostic.start = INVALID_POSITION
    diagnostic.end = INVALID_POSITION
    diagnostic.mainHint = IntegratedString(range, "", frontendDiagnosticColor(severity))
    if (let Some(text) <- hint) { diagnostic.helps.add(DiagHelp(text)) }
    diag.HandleDiagnostic(diagnostic)
}

private func frontendDiagnosticRange(position: Position): BasicRange {
    if (position == DEFAULT_POSITION || position.IsZero()) {
        return MakeRange(DEFAULT_POSITION, DEFAULT_POSITION)
    }
    return MakeRange(position, position + 1)
}

private func frontendDiagnosticColor(severity: DiagSeverity): DiagColor {
    return match (severity) {
        case DiagSeverity.DS_ERROR => DiagColor.RED
        case DiagSeverity.DS_WARNING => DiagColor.YELLOW
        case DiagSeverity.DS_NOTE => DiagColor.BLUE
        case DiagSeverity.DS_HINT => DiagColor.GREEN
    }
}
