package cjcj::basic

import std.collection.*
import std.sort.*
import std.sync.{AtomicInt64, Mutex}

public let MAIN_HINT_COLOR: DiagColor = DiagColor.RED
public let OTHER_HINT_COLOR: DiagColor = DiagColor.CYAN
public let NOTE_COLOR: DiagColor = DiagColor.BLUE
public let HELP_COLOR: DiagColor = DiagColor.GREEN
public let NO_COLOR: DiagColor = DiagColor.NO_COLOR
public let MACROCALL_CODE: String = "the code after the macro is expanded as follows"

private let DIAG_INT64_SIGN_BIT: UInt64 = 0x8000000000000000u64

private func SignedDiagnosticInt64Bits(value: Int64): UInt64 {
    if (value >= 0) {
        return UInt64(value)
    }
    return DIAG_INT64_SIGN_BIT + UInt64(value - Int64.Min)
}

@When[arch == "arm"]
private func HashForPosition(pos: Position): UInt64 {
    return pos.fileID ^ (SignedDiagnosticInt64Bits(pos.line) << 10) ^
        (SignedDiagnosticInt64Bits(pos.column) << 20)
}

enum DiagArgumentValue {
    | Integer(Int32)
    | Text(String)
    | Character(String)
    | Location(Position)
}

// Keep the overloaded DiagArgument(...) constructors used by diagnostic callers.
public struct DiagArgument {
    let payload: DiagArgumentValue

    public init() {
        payload = DiagArgumentValue.Integer(0)
    }

    // The %d formatter uses the low 32 bits as a signed integer.
    @OverflowWrapping
    public init(value: Int64) {
        payload = DiagArgumentValue.Integer(Int32(value))
    }

    @OverflowWrapping
    public init(value: UInt64) {
        payload = DiagArgumentValue.Integer(Int32(value))
    }

    public init(value: UInt8) {
        payload = DiagArgumentValue.Character(String.fromUtf8([value]))
    }

    public init(value: String) {
        payload = DiagArgumentValue.Text(value)
    }

    public init(position: Position) {
        payload = DiagArgumentValue.Location(position)
    }
}

public func DiagCategoryIndex(category: DiagCategory): Int64 {
    return match (category) {
        case DiagCategory.LEX => 0
        case DiagCategory.PARSE => 1
        case DiagCategory.PARSE_QUERY => 2
        case DiagCategory.CONDITIONAL_COMPILATION => 3
        case DiagCategory.IMPORT_PACKAGE => 4
        case DiagCategory.MODULE => 5
        case DiagCategory.MACRO_EXPAND => 6
        case DiagCategory.SEMA => 7
        case DiagCategory.CHIR => 8
        case DiagCategory.OTHER => 9
    }
}

public struct Range <: Hashable & Equatable<Range> {
    public var begin: Position = DEFAULT_POSITION
    public var end: Position = DEFAULT_POSITION

    public init() {}

    public init(begin: Position, end: Position) {
        this.begin = begin
        this.end = end
    }

    public operator func ==(right: Range): Bool {
        return begin == right.begin && end == right.end
    }

    public operator func !=(right: Range): Bool {
        return !(this == right)
    }

    @When[arch == "arm"]
    public func Hash(): UInt64 {
        let beginHash = HashForPosition(begin)
        let endHash = HashForPosition(end)
        let goldenRatioHashConstant: UInt64 = 0x9e3779b9u64
        return beginHash ^ (endHash + goldenRatioHashConstant + (beginHash << 6) + (beginHash >> 2))
    }

    @When[arch != "arm"]
    public func Hash(): UInt64 {
        return begin.fileID ^ (SignedDiagnosticInt64Bits(begin.line) << 8) ^
            (SignedDiagnosticInt64Bits(begin.column) << 16) ^ (begin.fileID << 24) ^
            (SignedDiagnosticInt64Bits(begin.line) << 32) ^ (SignedDiagnosticInt64Bits(begin.column) << 40)
    }

    public func EqualForHash(right: Range): Bool {
        return begin.fileID == right.begin.fileID && begin == right.begin && end == right.end
    }

    public func IsDefault(): Bool {
        return begin == DEFAULT_POSITION && end == DEFAULT_POSITION
    }

    public func HasZero(): Bool {
        return begin.IsZero() || end.IsZero()
    }

    @OverflowWrapping
    public func hashCode(): Int64 {
        return Int64(Hash())
    }
}

public func MakeRange(begin: Position, end: Position): Range {
    var fixedEnd = end
    if (begin.fileID != end.fileID) {
        fixedEnd = begin + 1
    }
    return Range(begin, fixedEnd)
}

public func MakeRange(identifierPos: Position, identifier: String): Range {
    return MakeRange(identifierPos, identifierPos + identifier.size)
}

public struct IntegratedString {
    public var range: Range = MakeRange(DEFAULT_POSITION, DEFAULT_POSITION)
    public var str: String = ""
    public var color: DiagColor = DiagColor.RESET

    public init() {}

    public init(range: Range, str: String, color: DiagColor) {
        this.range = range
        this.str = str
        this.color = color
    }

    public func IsDefault(): Bool {
        return range.begin == DEFAULT_POSITION && range.end == DEFAULT_POSITION
    }
}

public struct Substitution {
    public var range: Range = MakeRange(DEFAULT_POSITION, DEFAULT_POSITION)
    public var str: String = ""

    public init() {}

    public init(range: Range, str: String) {
        this.range = range
        this.str = str
    }
}

public class DiagHelp {
    public let substitutions: ArrayList<Substitution> = ArrayList<Substitution>()
    public var helpMes: String = ""

    public init() {}

    public init(helpMes: String) {
        this.helpMes = helpMes
    }

    public func AddSubstitution(pos: Position, str: String): Unit {
        substitutions.add(Substitution(MakeRange(pos, pos + 1), str))
    }

    public func AddSubstitution(range: Range, str: String): Unit {
        substitutions.add(Substitution(range, str))
    }

    public func AddSubstitution(tok: Token, str: String): Unit {
        substitutions.add(Substitution(MakeRange(tok.Begin(), tok.End()), str))
    }

    public func IsShowSource(): Bool {
        return !substitutions.isEmpty()
    }

    public func IsDefault(): Bool {
        return helpMes.isEmpty() && substitutions.isEmpty()
    }
}

public class SubDiagnostic {
    public var subDiagMessage: String
    public var mainHint: IntegratedString = IntegratedString()
    public let otherHints: ArrayList<IntegratedString> = ArrayList<IntegratedString>()
    public var help: DiagHelp = DiagHelp()

    public init(message: String) {
        subDiagMessage = message
    }

    public init(range: Range, message: String) {
        subDiagMessage = message
        mainHint = IntegratedString(range, "", NOTE_COLOR)
    }

    public func AddMainHint(range: Range, str: String): Unit {
        mainHint = IntegratedString(range, str, NOTE_COLOR)
    }

    public func AddHelp(help: DiagHelp): Unit {
        this.help = help
    }

    public func IsShowSource(): Bool {
        return !(mainHint.IsDefault() && otherHints.isEmpty())
    }
}

public class Diagnostic <: Hashable & Equatable<Diagnostic> {
    public var start: Position = Position()
    public var end: Position = Position()
    public var kind: DiagKind = DEFAULT_KIND
    public var printSourceCode: Bool = true
    public var isRefactor: Bool = false
    public var isConvertedToRefactor: Bool = false
    public var rKind: DiagKindRefactor = DiagKindRefactor.lex_diag_begin
    public var errorMessage: String = ""
    public var mainHint: IntegratedString = IntegratedString()
    public let otherHints: ArrayList<IntegratedString> = ArrayList<IntegratedString>()
    public let subDiags: ArrayList<SubDiagnostic> = ArrayList<SubDiagnostic>()
    public let helps: ArrayList<DiagHelp> = ArrayList<DiagHelp>()
    public let args: ArrayList<DiagArgument> = ArrayList<DiagArgument>()
    public var diagSeverity: DiagSeverity = DiagSeverity.DS_ERROR
    public var diagMessage: String = ""
    public var diagCategory: DiagCategory = DiagCategory.SEMA
    public var warnGroup: WarnGroup = WarnGroup.NONE
    public let notes: ArrayList<Diagnostic> = ArrayList<Diagnostic>()
    public var macroDiagInfo: Option<MacroCallDiagInfo> = None
    public var isInMacroCall: Bool = false

    public init() {
        setLegacyMetadata(kind)
    }

    public init(start: Position, end: Position, kind: DiagKind, args!: Array<DiagArgument> = Array<DiagArgument>()) {
        this.start = start
        this.end = end
        this.kind = kind
        for (arg in args) {
            this.args.add(arg)
        }
        setLegacyMetadata(kind)
    }

    public init(refactor: Bool, range: Range, kind: DiagKindRefactor, arguments!: Array<String> = Array<String>()) {
        isRefactor = refactor
        rKind = kind
        let index = DiagKindRefactorIndex(kind)
        diagSeverity = rDiagSeveritys[index]
        warnGroup = rWarnGroups[index]
        let errData = errorData[index]
        errorMessage = Diagnostic.InsertArguments(errData.message, arguments)
        mainHint = IntegratedString(range, errData.mainHint, severityColor(diagSeverity))
        diagCategory = GetDiagnoseCategory(kind)
    }

    public operator func ==(right: Diagnostic): Bool {
        return mainHint.range.EqualForHash(right.mainHint.range) && diagSeverity == right.diagSeverity
    }

    public operator func !=(right: Diagnostic): Bool {
        return !(this == right)
    }

    @OverflowWrapping
    public func hashCode(): Int64 {
        return Int64((mainHint.range.Hash() >> 1) ^
            if (diagSeverity == DiagSeverity.DS_ERROR) { 1u64 } else { 0u64 })
    }

    private func setLegacyMetadata(kind: DiagKind): Unit {
        let index = DiagKindIndex(kind)
        diagSeverity = DiagSeveritys[index]
        diagCategory = GetDiagnoseCategory(kind)
        warnGroup = warnGroups[index]
        rKind = DiagKindRefactor.parse_diag_begin
    }

    public func IsValid(): Bool {
        if (mainHint.range.HasZero()) {
            return false
        }
        for (subDiag in subDiags) {
            if (subDiag.mainHint.range.HasZero()) {
                return false
            }
        }
        return true
    }

    public func GetBegin(): Position {
        if (!start.IsZero()) {
            return start
        }
        return mainHint.range.begin
    }

    public func GetEnd(): Position {
        if (!end.IsZero()) {
            return end
        }
        return mainHint.range.end
    }

    public func GetErrorMessage(): String {
        if (!diagMessage.isEmpty()) {
            return diagMessage
        }
        return errorMessage
    }

    public func GetDiagCategory(): DiagCategory {
        return diagCategory
    }

    public func GetDiagKind(): Int64 {
        if (!start.IsZero()) {
            return DiagKindIndex(kind)
        }
        return DiagKindIndex(DiagKind.sema_diag_end) + DiagKindRefactorIndex(rKind)
    }

    public func HandleBadOtherHints(): Unit {
        var idx: Int64 = 0
        while (idx < otherHints.size) {
            if (otherHints[idx].range.begin.fileID == mainHint.range.begin.fileID) {
                idx++
            } else {
                subDiags.add(SubDiagnostic(otherHints[idx].range, otherHints[idx].str))
                otherHints.remove(at: idx)
            }
        }
    }

    public static func InsertArguments(rawString: String, arguments: Array<String>): String {
        if (rawString.isEmpty()) {
            return rawString
        }
        var result = rawString
        var index: Int64 = 0
        var formatPos = result.indexOf("%s")
        while (let Some(pos) <- formatPos) {
            if (index >= arguments.size) {
                throw IllegalStateException("diagnostic argument count does not match format placeholders")
            }
            let argument = arguments[index]
            result = result[0..pos] + argument + result[pos + 2..]
            index++
            formatPos = result.indexOf("%s", pos + argument.size)
        }
        if (index != arguments.size) {
            throw IllegalStateException("diagnostic argument count does not match format placeholders")
        }
        return result
    }
}

public class DiagnosticInfo {
    public var severity: DiagSeverity
    public var range: Range
    public var msg: String
    public var hint: String

    public init(
        severity: DiagSeverity,
        range!: Range = MakeRange(DEFAULT_POSITION, DEFAULT_POSITION),
        msg!: String = "",
        hint!: String = ""
    ) {
        this.severity = severity
        this.range = range
        this.msg = msg
        this.hint = hint
    }
}

public enum DiagHandlerKind {
    | HANDLER
    | COMPILER_HANDLER
    | LSP_HANDLER
}

public func IsCompilerDiagnosticHandlerKind(kind: DiagHandlerKind): Bool {
    return match (kind) {
        case DiagHandlerKind.COMPILER_HANDLER => true
        case _ => false
    }
}

public open class DiagnosticHandler {
    protected let diag: DiagnosticEngine
    private let kind: DiagHandlerKind
    private let prevDiags: ArrayList<(Position, String)> = ArrayList<(Position, String)>()
    protected let mtx: Mutex = Mutex()

    public init(diag: DiagnosticEngine, kind: DiagHandlerKind) {
        this.diag = diag
        this.kind = kind
    }

    public open func HandleDiagnose(myDiag: Diagnostic): Unit {
        if (myDiag.GetDiagKind() < 0) {
            return
        }
    }

    public open func Clear(): Unit {
        prevDiags.clear()
    }

    public open func EmitCategoryDiagnostics(cate: DiagCategory): Unit {
        if (DiagCategoryIndex(cate) < 0) {
            return
        }
    }

    public open func EmitCategoryDiagnosticInfos(cate: DiagCategory): Array<DiagnosticInfo> {
        if (DiagCategoryIndex(cate) < 0) {
            return Array<DiagnosticInfo>()
        }
        return Array<DiagnosticInfo>()
    }

    public open func EmitDiagnoseGroup(): Unit {}

    public open func EmitDiagnosesInJson(): Unit {}

    public open func CacheTheCountInJsonFormat(): Unit {}

    public open func GetCategoryDiagnostic(cate: DiagCategory): Array<Diagnostic> {
        if (DiagCategoryIndex(cate) < 0) {
            return Array<Diagnostic>()
        }
        return Array<Diagnostic>()
    }

    public open func IsJsonFormat(): Bool {
        return false
    }

    public open func SetOutToStringStream(): Unit {}

    public open func SetOutToErrStream(): Unit {}

    public open func GetOutString(): String {
        return ""
    }

    public func SetPrevDiag(pos: Position, str: String): Unit {
        synchronized(mtx) {
            prevDiags.add((pos, str))
        }
    }

    public func HasPrevDiag(pos: Position, str: String): Bool {
        var found = false
        synchronized(mtx) {
            for ((oldPos, oldStr) in prevDiags) {
                if (oldPos.fileID == pos.fileID && oldPos.line == pos.line && oldPos.column == pos.column &&
                    oldStr == str) {
                    found = true
                    break
                }
            }
        }
        return found
    }

    public func GetKind(): DiagHandlerKind {
        return kind
    }
}

public class CompilerDiagnosticHandler <: DiagnosticHandler {
    private var noColor: Bool = false
    private var jsonFormat: Bool = false
    private let diagnostics: HashMap<Int64, HashSet<Diagnostic>> =
        HashMap<Int64, HashSet<Diagnostic>>()
    private let diagnosticOrder: HashMap<Int64, ArrayList<Diagnostic>> =
        HashMap<Int64, ArrayList<Diagnostic>>()
    private let diagsJsonBuff: ArrayList<String> = ArrayList<String>()
    private var diagNumJsonBuff: String = ""
    private var outToStringStream: Bool = false
    private let strStream: StringBuilder = StringBuilder()

    public init(diag: DiagnosticEngine, noColor!: Bool = false, jsonFormat!: Bool = false) {
        super(diag, DiagHandlerKind.COMPILER_HANDLER)
        this.noColor = noColor
        this.jsonFormat = jsonFormat
    }

    public override func IsJsonFormat(): Bool {
        return jsonFormat
    }

    public override func SetOutToStringStream(): Unit {
        outToStringStream = true
    }

    public override func SetOutToErrStream(): Unit {
        outToStringStream = false
    }

    public override func GetOutString(): String {
        return strStream.toString()
    }

    public override func Clear(): Unit {
        super.Clear()
        diagnostics.clear()
        diagnosticOrder.clear()
        diagsJsonBuff.clear()
        diagNumJsonBuff = ""
    }

    public override func GetCategoryDiagnostic(cate: DiagCategory): Array<Diagnostic> {
        if (let Some(categoryDiagnostics) <- diagnosticOrder.get(DiagCategoryIndex(cate))) {
            return categoryDiagnostics.toArray()
        }
        return Array<Diagnostic>()
    }

    public func SaveCategoryDiagnostic(diagnostic: Diagnostic): Bool {
        var success = false
        synchronized(mtx) {
            let category = DiagCategoryIndex(diagnostic.diagCategory)
            if (!diagnostics.contains(category)) {
                diagnostics[category] = HashSet<Diagnostic>()
                diagnosticOrder[category] = ArrayList<Diagnostic>()
            }
            success = diagnostics.get(category).getOrThrow().add(diagnostic)
            if (success) {
                diagnosticOrder.get(category).getOrThrow().add(diagnostic, at: 0)
            }
        }
        return success
    }

    private func ShouldSaveDiagnosticCategory(category: DiagCategory): Bool {
        return match (category) {
            case DiagCategory.LEX | DiagCategory.PARSE | DiagCategory.CONDITIONAL_COMPILATION |
                DiagCategory.IMPORT_PACKAGE | DiagCategory.MODULE | DiagCategory.MACRO_EXPAND |
                DiagCategory.SEMA | DiagCategory.CHIR | DiagCategory.OTHER => true
            case _ => false
        }
    }

    public func SaveDiagnostics(diagnostic: Diagnostic): Bool {
        if (!ShouldSaveDiagnosticCategory(diagnostic.diagCategory)) {
            return true
        }
        return SaveCategoryDiagnostic(diagnostic)
    }

    public func CanBeEmitted(category: DiagCategory): Bool {
        return diag.LockFirstErrorCategory({ =>
            if (let Some(first) <- diag.FirstErrorCategory()) {
                DiagCategoryIndex(category) <= DiagCategoryIndex(first)
            } else {
                true
            }
        })
    }

    public override func HandleDiagnose(myDiag: Diagnostic): Unit {
        var diagnostic = myDiag
        if (!diagnostic.isRefactor) {
            convertOldDiagToNew(diagnostic)
        }
        if (HasPrevDiag(diagnostic.mainHint.range.begin, diagnostic.errorMessage)) {
            return
        }
        SetPrevDiag(diagnostic.mainHint.range.begin, diagnostic.errorMessage)
        if (!diagnostic.mainHint.range.IsDefault()) {
            if (!jsonFormat) {
                diagnostic.HandleBadOtherHints()
            }
            if (!SaveDiagnostics(diagnostic)) {
                return
            }
        }
        if (!CanBeEmitted(diagnostic.diagCategory)) {
            return
        }
        if (diagnostic.diagSeverity == DiagSeverity.DS_ERROR) {
            diag.IncreaseErrorCount(diagnostic.diagCategory)
        } else if (diagnostic.diagSeverity == DiagSeverity.DS_WARNING) {
            diag.IncreaseWarningCount(diagnostic.diagCategory)
        }
        if (diagnostic.diagCategory == DiagCategory.LEX || diagnostic.diagCategory == DiagCategory.PARSE ||
            diagnostic.diagCategory == DiagCategory.CHIR) {
            return
        }
        EmitDiagnose(diagnostic)
    }

    public func EmitDiagnose(diagnostic: Diagnostic): Unit {
        if (!diag.GetIsEmitter()) {
            return
        }
        if (let Some(limit) <- diag.GetMaxNumOfDiags()) {
            if (diag.GetErrorPrintCount() >= limit) {
                return
            }
        }
        if (jsonFormat) {
            let formatter = DiagnosticJsonFormatter(diag)
            diagsJsonBuff.add(formatter.FormatDiagnosticToJson(diagnostic))
        } else {
            let sm = if (diag.HasSourceManager()) { diag.GetSourceManager() } else { SourceManager() }
            let emitter = DiagnosticEmitter(diagnostic, noColor, !diag.IsCheckRangeErrorCodeRatherICE(), sm)
            let rendered = emitter.Render()
            if (emitter.HasRangeError()) {
                diag.SetDiagEngineErrorCode(DiagEngineErrorCode.DIAG_RANGE_ERROR)
            }
            if (outToStringStream) {
                strStream.append(rendered)
            } else {
                WriteError(rendered)
            }
        }
        if (diagnostic.diagSeverity == DiagSeverity.DS_ERROR) {
            diag.IncreaseErrorPrintCount()
        } else {
            diag.IncreaseWarningPrintCount()
        }
    }

    public func GetDiagnosticInfo(diagnostic: Diagnostic): DiagnosticInfo {
        let hint = if (diag.HasSourceManager()) {
            let sm = diag.GetSourceManager()
            let emitter = DiagnosticEmitter(diagnostic, true, !diag.IsCheckRangeErrorCodeRatherICE(), sm)
            let rendered = emitter.Render(showSourceOnly: true)
            if (emitter.HasRangeError()) {
                diag.SetDiagEngineErrorCode(DiagEngineErrorCode.DIAG_RANGE_ERROR)
            }
            rendered
        } else {
            let sm = SourceManager()
            let emitter = DiagnosticEmitter(diagnostic, true, !diag.IsCheckRangeErrorCodeRatherICE(), sm)
            let rendered = emitter.Render()
            if (emitter.HasRangeError()) {
                diag.SetDiagEngineErrorCode(DiagEngineErrorCode.DIAG_RANGE_ERROR)
            }
            rendered
        }
        return DiagnosticInfo(diagnostic.diagSeverity, range: diagnostic.mainHint.range,
            msg: diagnostic.errorMessage, hint: hint)
    }

    private func sortedDiagnostics(category: DiagCategory): Array<Diagnostic> {
        let sorted = ArrayList<Diagnostic>()
        for (diagnostic in GetCategoryDiagnostic(category)) {
            sorted.add(diagnostic)
        }
        sort(sorted, by: { left: Diagnostic, right: Diagnostic =>
            let leftRange = left.mainHint.range
            let rightRange = right.mainHint.range
            if (leftRange.begin < rightRange.begin) {
                Ordering.LT
            } else if (rightRange.begin < leftRange.begin) {
                Ordering.GT
            } else if (leftRange.end < rightRange.end) {
                Ordering.LT
            } else if (rightRange.end < leftRange.end) {
                Ordering.GT
            } else {
                Ordering.EQ
            }
        }, stable: true)
        return sorted.toArray()
    }

    public override func EmitCategoryDiagnostics(cate: DiagCategory): Unit {
        if (!CanBeEmitted(cate)) {
            return
        }
        for (diagnostic in sortedDiagnostics(cate)) {
            EmitDiagnose(diagnostic)
        }
        removeCategory(cate)
    }

    public override func EmitCategoryDiagnosticInfos(cate: DiagCategory): Array<DiagnosticInfo> {
        let infos = ArrayList<DiagnosticInfo>()
        if (!CanBeEmitted(cate)) {
            return infos.toArray()
        }
        for (diagnostic in sortedDiagnostics(cate)) {
            infos.add(GetDiagnosticInfo(diagnostic))
        }
        removeCategory(cate)
        return infos.toArray()
    }

    public override func EmitDiagnoseGroup(): Unit {
        EmitCategoryDiagnostics(DiagCategory.LEX)
        if (diag.GetErrorPrintCount() == 0) {
            EmitCategoryDiagnostics(DiagCategory.PARSE)
        }
    }

    public override func CacheTheCountInJsonFormat(): Unit {
        let formatter = DiagnosticJsonFormatter(diag)
        diagNumJsonBuff = formatter.FormatDiagnosticCountToJsonString()
    }

    public override func EmitDiagnosesInJson(): Unit {
        if (!diag.GetIsEmitter()) {
            return
        }
        WriteError(DiagnosticJsonFormatter.AssembleDiagnosticJsonString(diagsJsonBuff.toArray(), diagNumJsonBuff))
        diagsJsonBuff.clear()
        diagNumJsonBuff = ""
    }

    private func removeCategory(cate: DiagCategory): Unit {
        let category = DiagCategoryIndex(cate)
        diagnostics.remove(category)
        diagnosticOrder.remove(category)
    }
}

public class DiagnosticBuilder <: Resource {
    public var diagnostic: Diagnostic
    public let diag: DiagnosticEngine
    private var emitted: Bool = false

    public init(diag: DiagnosticEngine, diagnostic: Diagnostic) {
        this.diag = diag
        this.diagnostic = diagnostic
    }

    public init(diag: DiagnosticEngine, diagnostic: Diagnostic, info: Option<MacroCallDiagInfo>) {
        this.diag = diag
        this.diagnostic = diagnostic
        if (let Some(diagInfo) <- info) {
            if (!diagInfo.IsCustomAnnotation()) {
                this.diagnostic.macroDiagInfo = diagInfo
            }
        }
    }

    public func AddNote(pos: Position, kind: DiagKind, args!: Array<DiagArgument> = Array<DiagArgument>()): Unit {
        let noteEnd = if (pos == DEFAULT_POSITION) { pos } else { pos + 1 }
        diagnostic.notes.add(Diagnostic(pos, noteEnd, kind, args: args))
    }

    public func AddHint(pos: Position, arguments!: Array<String> = Array<String>()): Unit {
        let argumentList = ArrayList<String>()
        for (argument in arguments) {
            argumentList.add(argument)
        }
        var finalPos = pos
        if (let Some(info) <- diagnostic.macroDiagInfo) {
            finalPos = info.MapPos(pos, isLowerBound: true)
        }
        AddHint(MakeRange(finalPos, finalPos + 1), argumentList)
    }

    public func AddHint(range: Range, arguments!: Array<String> = Array<String>()): Unit {
        let argumentList = ArrayList<String>()
        for (argument in arguments) {
            argumentList.add(argument)
        }
        if (let Some(info) <- diagnostic.macroDiagInfo) {
            let newRange = MakeRange(info.MapPos(range.begin), info.MapPos(range.end, isLowerBound: true))
            AddHint(newRange, argumentList)
            return
        }
        AddHint(range, argumentList)
    }

    public func AddHint(range: Range, arguments: ArrayList<String>): Unit {
        diag.CheckRange(diagnostic.GetDiagCategory(), range)
        let errData = errorData[DiagKindRefactorIndex(diagnostic.rKind)]
        if (diagnostic.otherHints.size >= errData.otherHints.size) {
            if (arguments.size > 1) {
                throw IllegalStateException("diagnostic argument count does not match format placeholders")
            }
            let text = if (arguments.isEmpty()) { "" } else { arguments[0] }
            diagnostic.otherHints.add(IntegratedString(range, text, OTHER_HINT_COLOR))
            return
        }
        let template = errData.otherHints[diagnostic.otherHints.size]
        let inserted = Diagnostic.InsertArguments(template, arguments.toArray())
        diagnostic.otherHints.add(IntegratedString(range, inserted, OTHER_HINT_COLOR))
    }

    public func AddHint(tok: Token, arguments!: Array<String> = Array<String>()): Unit {
        AddHint(MakeRange(tok.Begin(), tok.End()), arguments: arguments)
    }

    public func AddMainHintArguments(arguments: Array<String>): Unit {
        diagnostic.mainHint.str = Diagnostic.InsertArguments(diagnostic.mainHint.str, arguments)
    }

    public func AddMainHintArguments(argument: String): Unit {
        AddMainHintArguments([argument])
    }

    public func AddMainHintArguments(arg0: String, arg1: String): Unit {
        AddMainHintArguments([arg0, arg1])
    }

    public func AddMainHintArguments(arg0: String, arg1: String, arg2: String): Unit {
        AddMainHintArguments([arg0, arg1, arg2])
    }

    public func AddNote(sub: SubDiagnostic): Unit {
        diag.CheckRange(diagnostic.GetDiagCategory(), sub.mainHint.range)
        for (hint in sub.otherHints) {
            diag.CheckRange(diagnostic.GetDiagCategory(), hint.range)
        }
        for (substitution in sub.help.substitutions) {
            diag.CheckRange(diagnostic.GetDiagCategory(), substitution.range)
        }
        diagnostic.subDiags.add(sub)
    }

    public func AddNote(range: Range, note: String): Unit {
        diag.CheckRange(diagnostic.GetDiagCategory(), range)
        AddNote(SubDiagnostic(range, note))
    }

    public func AddNote(note: String): Unit {
        AddNote(SubDiagnostic(note))
    }

    public func AddNote(pos: Position, note: String): Unit {
        let noteEnd = if (pos == DEFAULT_POSITION) { pos } else { pos + 1 }
        AddNote(MakeRange(pos, noteEnd), note)
    }

    public func AddHelp(help: DiagHelp): Unit {
        for (sub in help.substitutions) {
            diag.CheckRange(diagnostic.GetDiagCategory(), sub.range)
        }
        diagnostic.helps.add(help)
    }

    public func Emit(): Unit {
        if (emitted) {
            return
        }
        emitted = true
        if (!diag.GetEnableDiagnose()) {
            let consumed = diag.ConsumeStoredDiags()
            let storedDiags = ArrayList<Diagnostic>()
            for (storedDiag in consumed) {
                storedDiags.add(storedDiag)
            }
            storedDiags.add(diagnostic)
            diag.SetStoredDiags(storedDiags.toArray())
            return
        }
        if (!diagnostic.isRefactor) {
            diag.ConvertArgsToDiagMessage(diagnostic)
            if (diag.DiagFilter(diagnostic)) {
                return
            }
            if (diagnostic.kind == DEFAULT_KIND) {
                return
            }
        }
        if (diagnostic.isInMacroCall) {
            return
        }
        diag.HandleDiagnostic(diagnostic)
    }

    public func close(): Unit {
        Emit()
    }

    public func isClosed(): Bool {
        return emitted
    }
}

public class DiagnosticCache {
    public var cachedDiags: ArrayList<Diagnostic> = ArrayList<Diagnostic>(0)

    public init() {}

    public func ToExclude(diagBefore: DiagnosticEngine): Unit {
        cachedDiags.clear()
        for (diagnostic in diagBefore.GetStoredDiags()) {
            cachedDiags.add(diagnostic)
        }
    }

    public func BackUp(diagAfter: DiagnosticEngine): Unit {
        let storedDiags = diagAfter.GetStoredDiags()
        let oldSize = cachedDiags.size
        if (storedDiags.size > oldSize) {
            cachedDiags = ArrayList<Diagnostic>(storedDiags.size - oldSize,
                { idx => storedDiags[oldSize + idx] })
        } else {
            cachedDiags.clear()
        }
    }

    public func Restore(dst: DiagnosticEngine): Unit {
        let old = ArrayList<Diagnostic>()
        for (diagnostic in dst.ConsumeStoredDiags()) {
            old.add(diagnostic)
        }
        for (diagnostic in cachedDiags) {
            old.add(diagnostic)
        }
        dst.SetStoredDiags(old.toArray())
    }

    public func NoError(): Bool {
        for (diagnostic in cachedDiags) {
            if (diagnostic.diagSeverity == DiagSeverity.DS_ERROR) {
                return false
            }
        }
        return true
    }

    public static func ExtractKey(diag: DiagnosticEngine): Int64 {
        return if (diag.GetDisableDiagDeep() == 0) { 0 } else { 1 }
    }
}

public class StashDisableDiagnoseStatus <: Resource {
    private let engine: DiagnosticEngine
    private let enableDiagnose: Bool
    private let disableDiagDeep: Int64
    private let storedDiags: Array<Diagnostic>
    private let hasTargetType: Bool
    private var closed: Bool = false

    public init(engine: DiagnosticEngine, hasTargetType!: Bool = false) {
        this.engine = engine
        this.enableDiagnose = engine.enableDiagnose
        this.disableDiagDeep = engine.disableDiagDeep
        this.storedDiags = engine.GetStoredDiags()
        this.hasTargetType = hasTargetType
        if (!hasTargetType) {
            engine.enableDiagnose = true
            engine.disableDiagDeep = 0
            engine.storedDiags.clear()
        }
    }

    public func close(): Unit {
        if (closed) {
            return
        }
        closed = true
        if (hasTargetType) {
            engine.enableDiagnose = true
            engine.disableDiagDeep = 0
            var idx: Int64 = 0
            while (idx < engine.storedDiags.size) {
                if (engine.storedDiags[idx].diagSeverity == DiagSeverity.DS_ERROR) {
                    engine.storedDiags.remove(at: idx)
                } else {
                    idx++
                }
            }
            for (diagnostic in engine.storedDiags) {
                let builder = engine.Diagnose(diagnostic)
                builder.Emit()
            }
        }
        engine.enableDiagnose = enableDiagnose
        engine.disableDiagDeep = disableDiagDeep
        engine.SetStoredDiags(storedDiags)
    }

    public func isClosed(): Bool {
        return closed
    }
}

public enum DiagEngineErrorCode {
    | NO_ERRORS
    | DIAG_RANGE_ERROR
    | UNKNOWN
}

private func DiagEngineErrorCodeIndex(code: DiagEngineErrorCode): Int64 {
    return match (code) {
        case DiagEngineErrorCode.NO_ERRORS => 0
        case DiagEngineErrorCode.DIAG_RANGE_ERROR => 1
        case DiagEngineErrorCode.UNKNOWN => 2
    }
}

extend DiagEngineErrorCode <: Equatable<DiagEngineErrorCode> {
    public operator func ==(right: DiagEngineErrorCode): Bool {
        return DiagEngineErrorCodeIndex(this) == DiagEngineErrorCodeIndex(right)
    }

    public operator func !=(right: DiagEngineErrorCode): Bool {
        return !(this == right)
    }
}

private func severityColor(severity: DiagSeverity): DiagColor {
    return match (severity) {
        case DiagSeverity.DS_ERROR => DiagColor.RED
        case DiagSeverity.DS_WARNING => DiagColor.YELLOW
        case DiagSeverity.DS_NOTE => DiagColor.RED
        case DiagSeverity.DS_HINT => DiagColor.RED
    }
}

private func convertOldDiagToNew(diagnostic: Diagnostic): Unit {
    diagnostic.isConvertedToRefactor = true
    diagnostic.isRefactor = true
    diagnostic.errorMessage = diagnostic.diagMessage
    let first = diagnostic.start
    let second = if (diagnostic.end == DEFAULT_POSITION || diagnostic.end > diagnostic.start) {
        diagnostic.end
    } else {
        diagnostic.start + 1
    }
    diagnostic.mainHint = IntegratedString(MakeRange(first, second), "", severityColor(diagnostic.diagSeverity))
    for (note in diagnostic.notes) {
        let noteFirst = note.start
        let noteSecond = if (note.end == DEFAULT_POSITION || note.end > note.start) { note.end } else { note.start + 1 }
        diagnostic.subDiags.add(SubDiagnostic(MakeRange(noteFirst, noteSecond), note.diagMessage))
    }
    diagnostic.start = INVALID_POSITION
    diagnostic.end = INVALID_POSITION
    diagnostic.diagMessage = ""
    diagnostic.notes.clear()
    diagnostic.rKind = DiagKindRefactor.lex_diag_begin
}

private let emptyStoredDiags: Array<Diagnostic> = []

// C++: src/Basic/DiagnosticEngine.cpp:551,561,574, CJC_ASSERT.
// Selfhost source: packages/utils/src/CheckUtils.cj:7-17; abort: WarningOptionMgr.cj:4-7.
@When[debug]
private func CJC_ASSERT(condition: Bool): Unit {
    if (!condition) {
        unsafe { abort() }
    }
}

@When[!debug]
private func CJC_ASSERT(condition: Bool): Unit {
    let _ = condition
}

public class DiagnosticEngine <: Resource {
    private let mux: Mutex = Mutex()
    private let transactionMutex: Mutex = Mutex()
    private var errorCount: UInt64 = 0
    // GetErrorCount reports only the earliest error category. The total above
    // has its own API (including ClearError), so publish the category count separately.
    private let firstCategoryErrorCount = AtomicInt64(0)
    private var warningCount: UInt64 = 0
    private var errorPrintCount: UInt64 = 0
    private var warningPrintCount: UInt64 = 0
    private var errorByCategory: Array<UInt64> = [0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64]
    private var warningByCategory: Array<UInt64> = [0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64]
    private let firstErrorCategoryMtx: Mutex = Mutex()
    var disableDiagDeep: Int64 = 0
    var enableDiagnose: Bool = true
    private var disableWarning: Bool = false
    private var hardDisable: Bool = false
    private var handler: Option<DiagnosticHandler> = None
    private var maxNumOfDiags: Option<UInt64> = UInt64(DEFAULT_DIAG_NUM)
    let storedDiags: ArrayList<Diagnostic> = ArrayList<Diagnostic>()
    private var isEmitter: Bool = true
    private var isDumpErrCnt: Bool = true
    private var sourceManager: Option<SourceManager> = None
    private let transactionMap: HashMap<Int64, ArrayList<Diagnostic>> = HashMap<Int64, ArrayList<Diagnostic>>()
    private let isInTransaction: HashMap<Int64, Bool> = HashMap<Int64, Bool>()
    private var checkRangeErrorCodeRatherICE: Bool = false
    private var diagEngineErrorCode: DiagEngineErrorCode = DiagEngineErrorCode.NO_ERRORS
    private var firstErrorCategory: Option<DiagCategory> = None
    private var closed: Bool = false
    private let pos2MacroCallDiagInfoMap: ArrayList<(UInt64, Option<MacroCallDiagInfo>)> =
        ArrayList<(UInt64, Option<MacroCallDiagInfo>)>()

    // Body workers collect emissions before warning policy, transactions, duplicate
    // suppression and output limits. Those are applied once by the parent on replay.
    private var bodyEmissions: Option<ArrayList<Diagnostic>> = None

    public var ignoreScopeCheck: Bool = false

    public init() {
        RegisterHandler(DiagFormat.DEFAULT)
    }

    public func ForkForBody(): DiagnosticEngine {
        let worker = DiagnosticEngine()
        worker.ignoreScopeCheck = ignoreScopeCheck
        worker.InitBodyBuffer(this)
        return worker
    }

    private func InitBodyBuffer(parent: DiagnosticEngine): Unit {
        closed = true
        bodyEmissions = Some(ArrayList<Diagnostic>())
        sourceManager = parent.sourceManager
        hardDisable = parent.hardDisable
        checkRangeErrorCodeRatherICE = parent.checkRangeErrorCodeRatherICE
        for (entry in parent.pos2MacroCallDiagInfoMap) { pos2MacroCallDiagInfoMap.add(entry) }
        synchronized(parent.firstErrorCategoryMtx) {
            for (idx in 0..errorByCategory.size) { errorByCategory[idx] = parent.errorByCategory[idx] }
        }
    }

    public func TakeBodyEmissions(): Array<Diagnostic> {
        let buffer = bodyEmissions.getOrThrow()
        let batch = buffer.toArray()
        buffer.clear()
        return batch
    }

    ~init() {
        if (!closed) {
            closed = true
            let activeHandler = handler.getOrThrow()
            if (IsCompilerDiagnosticHandlerKind(activeHandler.GetKind()) && activeHandler.IsJsonFormat()) {
                activeHandler.EmitDiagnosesInJson()
            }
        }
    }

    public func close(): Unit {
        if (closed) {
            return
        }
        closed = true
        let activeHandler = handler.getOrThrow()
        if (IsCompilerDiagnosticHandlerKind(activeHandler.GetKind())) {
            if (activeHandler.IsJsonFormat()) {
                activeHandler.EmitDiagnosesInJson()
            }
        }
    }

    public func isClosed(): Bool { return closed }

    public func HasSourceManager(): Bool {
        if (let Some(_) <- sourceManager) {
            return true
        }
        return false
    }

    public func SetIsEmitter(emitter: Bool): Unit { isEmitter = emitter }
    public func SetDisableWarning(dis: Bool): Unit { disableWarning = dis }
    public func GetIsEmitter(): Bool { return isEmitter }
    public func SetIsDumpErrCnt(dump: Bool): Unit { isDumpErrCnt = dump }
    public func GetIsDumpErrCnt(): Bool { return isDumpErrCnt }
    public func SetSourceManager(sm: SourceManager): Unit {
        synchronized(mux) {
            sourceManager = sm
        }
    }

    public func GetSourceManager(): SourceManager {
        return synchronized(mux) {
            sourceManager ?? throw IllegalStateException("sourceManager is null")
        }
    }

    public func LockFirstErrorCategory<T>(action: () -> T): T {
        return synchronized(firstErrorCategoryMtx) {
            action()
        }
    }

    public func FirstErrorCategory(): Option<DiagCategory> {
        return synchronized(firstErrorCategoryMtx) {
            firstErrorCategory
        }
    }

    public func GetDisableDiagDeep(): Int64 {
        return disableDiagDeep
    }

    public func GetStoredDiags(): Array<Diagnostic> {
        return storedDiags.toArray()
    }

    public func SetStoredDiags(value: Array<Diagnostic>): Unit {
        storedDiags.clear()
        for (diagnostic in value) {
            storedDiags.add(diagnostic)
        }
    }

    public func GetEnableDiagnose(): Bool {
        return enableDiagnose
    }

    public func RegisterHandler(format: DiagFormat): Unit {
        match (format) {
            case DiagFormat.JSON => RegisterHandler(CompilerDiagnosticHandler(this, noColor: true, jsonFormat: true))
            case DiagFormat.NO_COLOR => RegisterHandler(CompilerDiagnosticHandler(this, noColor: true))
            case DiagFormat.DEFAULT => RegisterHandler(CompilerDiagnosticHandler(this))
        }
    }

    public func RegisterHandler(handler: DiagnosticHandler): Unit {
        this.handler = handler
    }

    public func IncreaseErrorCount(category: DiagCategory): Unit {
        let index = DiagCategoryIndex(category)
        synchronized(firstErrorCategoryMtx) {
            errorCount++
            errorByCategory[index] = errorByCategory[index] + 1
            if (firstErrorCategory == None || DiagCategoryIndex(firstErrorCategory ?? category) > index) {
                firstErrorCategory = category
            }
            if (DiagCategoryIndex(firstErrorCategory ?? category) == index) {
                firstCategoryErrorCount.store(Int64(errorByCategory[index]))
            }
        }
    }

    public func IncreaseWarningCount(category: DiagCategory): Unit {
        synchronized(mux) {
            let index = DiagCategoryIndex(category)
            warningByCategory[index] = warningByCategory[index] + 1
            warningCount++
        }
    }

    public func IncreaseErrorCount(): Unit {
        synchronized(firstErrorCategoryMtx) {
            errorCount++
        }
    }

    public func GetWarningCount(): UInt64 {
        return synchronized(firstErrorCategoryMtx) {
            if (let Some(first) <- firstErrorCategory) {
                let last = DiagCategoryIndex(first)
                var idx: Int64 = 0
                var count: UInt64 = 0
                while (idx <= last) {
                    count += warningByCategory[idx]
                    idx++
                }
                count
            } else {
                warningCount
            }
        }
    }

    public func GetErrorCount(): UInt64 {
        return UInt64(firstCategoryErrorCount.load())
    }

    public func IncreaseWarningPrintCount(): Unit { warningPrintCount++ }
    public func GetWarningPrintCount(): UInt64 { return warningPrintCount }
    public func IncreaseErrorPrintCount(): Unit { errorPrintCount++ }
    public func GetErrorPrintCount(): UInt64 { return errorPrintCount }
    public func GetMaxNumOfDiags(): Option<UInt64> { return maxNumOfDiags }
    public func SetErrorCountLimit(errorCountLimit: Option<UInt64>): Unit { maxNumOfDiags = errorCountLimit }
    public func EnableCheckRangeErrorCodeRatherICE(): Unit { checkRangeErrorCodeRatherICE = true }
    public func DisableCheckRangeErrorCodeRatherICE(): Unit { checkRangeErrorCodeRatherICE = false }
    public func IsCheckRangeErrorCodeRatherICE(): Bool { return checkRangeErrorCodeRatherICE }
    public func SetDiagEngineErrorCode(errorCode: DiagEngineErrorCode): Unit { diagEngineErrorCode = errorCode }
    public func HardDisable(): Bool { return hardDisable }

    public func ConvertArgsToDiagMessage(diagnostic: Diagnostic): Unit {
        var formatStr = DiagMessages[DiagKindIndex(diagnostic.kind)]
        var index: Int64 = 0
        var formatPos = formatStr.indexOf("%")
        while (let Some(pos) <- formatPos) {
            if (index >= diagnostic.args.size) {
                break
            }
            if (pos + 1 >= formatStr.size) {
                return
            }
            let argStr = getArgStr(formatStr[pos + 1], index, diagnostic)
            if (!argStr.isEmpty()) {
                formatStr = formatStr[0..pos] + argStr + formatStr[pos + 2..]
                formatPos = formatStr.indexOf("%", pos + argStr.size)
            } else {
                formatPos = formatStr.indexOf("%", pos)
            }
            index++
        }
        diagnostic.diagMessage = formatStr
        for (note in diagnostic.notes) {
            ConvertArgsToDiagMessage(note)
        }
    }

    private func getArgStr(formatChar: UInt8, index: Int64, diagnostic: Diagnostic): String {
        match ((formatChar, diagnostic.args[index].payload)) {
            case (b'd', DiagArgumentValue.Integer(value)) => return "${value}"
            case (b's', DiagArgumentValue.Text(value)) =>
                if (value.isEmpty()) {
                    diagnostic.kind = DEFAULT_KIND
                }
                return value
            case (b'c', DiagArgumentValue.Character(value)) => return value
            case (b'p', DiagArgumentValue.Location(pos)) =>
                let path = GetSourceManager().GetSource(pos.fileID).path
                return "${path}:${pos.line}:${pos.column}"
            case (b'd', _) | (b's', _) | (b'c', _) | (b'p', _) =>
                Errorln("The num ${index}format parameter does not match")
            case _ => Errorln("%" + String.fromUtf8([formatChar]) + " is illegal format")
        }
        return ""
    }

    public func HandleDiagnostic(diagnostic: Diagnostic): Unit {
        if (!enableDiagnose) {
            return
        }
        if (let Some(buffer) <- bodyEmissions) {
            buffer.add(diagnostic)
            return
        }
        if (diagnostic.diagSeverity == DiagSeverity.DS_WARNING) {
            // A manually constructed warning has no table entry to supply its group.
            if (diagnostic.warnGroup == WarnGroup.NONE) {
                diagnostic.warnGroup = WarnGroup.UNGROUPED
            }
            if (disableWarning || isWarningSuppressed(diagnostic.warnGroup) || IsSupressedUnusedMain(diagnostic)) {
                return
            }
            if (diagnostic.warnGroup != WarnGroup.UNGROUPED) {
                let warnGroupName = warnGroupDescrs[WarnGroupIndex(diagnostic.warnGroup)]
                let msg = "this warning can be suppressed by setting the compiler option `-Woff " + warnGroupName + "`"
                diagnostic.subDiags.add(SubDiagnostic(msg))
            }
        }
        let threadId = Thread.currentThread.id
        let isDeferred = synchronized(transactionMutex) {
            let active = isInTransaction.get(threadId) ?? false
            if (active) {
                transactionMap.get(threadId).getOrThrow().add(diagnostic)
            }
            active
        }
        if (isDeferred) {
            return
        }
        if (let Some(activeHandler) <- handler) {
            activeHandler.HandleDiagnose(diagnostic)
        }
    }

    private func IsSupressedUnusedMain(diagnostic: Diagnostic): Bool {
        return isWarningSuppressed(WarnGroup.UNUSED_MAIN) &&
            diagnostic.rKind == DiagKindRefactor.chir_dce_unused_function_main
    }

    private func isWarningSuppressed(group: WarnGroup): Bool {
        let index = WarnGroupIndex(group)
        if (index < 0) {
            return false
        }
        return WarningOptionMgr.GetInstance().IsSuppressed(UInt64(index))
    }

    public func Prepare(): Unit {
        let threadId = Thread.currentThread.id
        synchronized(transactionMutex) {
            CJC_ASSERT(!(isInTransaction.get(threadId) ?? false))
            isInTransaction[threadId] = true
            if (let Some(cachedDiagnostic) <- transactionMap.get(threadId)) {
                cachedDiagnostic.clear()
            } else {
                transactionMap[threadId] = ArrayList<Diagnostic>()
            }
        }
    }

    public func Commit(): Unit {
        let threadId = Thread.currentThread.id
        synchronized(transactionMutex) {
            CJC_ASSERT(isInTransaction.get(threadId) ?? false)
            if (let Some(activeHandler) <- handler) {
                for (diagnostic in transactionMap.get(threadId).getOrThrow()) {
                    activeHandler.HandleDiagnose(diagnostic)
                }
            }
            transactionMap.remove(threadId)
            isInTransaction.remove(threadId)
        }
    }

    public func ClearTransaction(): Unit {
        let threadId = Thread.currentThread.id
        synchronized(transactionMutex) {
            CJC_ASSERT(isInTransaction.get(threadId) ?? false)
            transactionMap.remove(threadId)
            isInTransaction.remove(threadId)
        }
    }

    public func EmitCategoryDiagnostics(cate: DiagCategory): Unit {
        if (let Some(activeHandler) <- handler) {
            activeHandler.EmitCategoryDiagnostics(cate)
        }
    }

    public func GetCategoryDiagnosticsString(cate: DiagCategory): (DiagEngineErrorCode, String) {
        if (let Some(activeHandler) <- handler) {
            if (diagEngineErrorCode != DiagEngineErrorCode.NO_ERRORS && checkRangeErrorCodeRatherICE) {
                return (diagEngineErrorCode, "")
            }
            activeHandler.SetOutToStringStream()
            activeHandler.EmitCategoryDiagnostics(cate)
            activeHandler.SetOutToErrStream()
            return (diagEngineErrorCode, activeHandler.GetOutString())
        }
        return (diagEngineErrorCode, "")
    }

    public func GetCategoryDiagnosticInfos(cate: DiagCategory): (DiagEngineErrorCode, Array<DiagnosticInfo>) {
        if (let Some(activeHandler) <- handler) {
            if (diagEngineErrorCode != DiagEngineErrorCode.NO_ERRORS && checkRangeErrorCodeRatherICE) {
                return (diagEngineErrorCode, Array<DiagnosticInfo>())
            }
            return (diagEngineErrorCode, activeHandler.EmitCategoryDiagnosticInfos(cate))
        }
        return (diagEngineErrorCode, Array<DiagnosticInfo>())
    }

    public func EmitCategoryGroup(): Unit {
        if (let Some(activeHandler) <- handler) {
            activeHandler.EmitDiagnoseGroup()
        }
    }

    public func GetCategoryDiagnostic(cate: DiagCategory): Array<Diagnostic> {
        if (let Some(activeHandler) <- handler) {
            return activeHandler.GetCategoryDiagnostic(cate)
        }
        return Array<Diagnostic>()
    }

    public func ClearError(): Unit {
        synchronized(firstErrorCategoryMtx) {
            errorCount = 0
        }
    }

    public func Reset(): Unit {
        synchronized(firstErrorCategoryMtx) {
            synchronized(mux) {
                warningCount = 0
                warningByCategory = [0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64]
            }
            errorCount = 0
            errorByCategory = [0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64]
            firstErrorCategory = None
            firstCategoryErrorCount.store(0)
        }
        if (let Some(activeHandler) <- handler) {
            activeHandler.Clear()
        }
    }

    public func SetDiagnoseStatus(enable: Bool): Unit {
        enableDiagnose = enable
        hardDisable = !enable
    }

    public func GetDiagnoseStatus(): Bool {
        return enableDiagnose
    }

    public func ReportErrorAndWarningCount(): Unit {
        if (!GetIsDumpErrCnt()) {
            return
        }
        if (let Some(activeHandler) <- handler) {
            if (IsCompilerDiagnosticHandlerKind(activeHandler.GetKind()) && activeHandler.IsJsonFormat()) {
                activeHandler.CacheTheCountInJsonFormat()
                activeHandler.EmitDiagnosesInJson()
                return
            }
        }
        if (GetErrorCount() > 0) {
            let count = GetErrorCount()
            WriteError("${count} error" + if (count > 1) { "s" } else { "" } +
                " generated, ${GetErrorPrintCount()} error" + if (GetErrorPrintCount() > 1) { "s" } else { "" } +
                " printed.\n")
        }
        if (GetWarningCount() > 0) {
            let count = GetWarningCount()
            WriteError("${count} warning" + if (count > 1) { "s" } else { "" } +
                " generated, ${GetWarningPrintCount()} warning" + if (GetWarningPrintCount() > 1) { "s" } else { "" } +
                " printed.\n")
        }
    }

    public func DiagFilter(diagnostic: Diagnostic): Bool {
        return diagnostic.GetDiagKind() < 0
    }

    public func DisableDiagnose(): Array<Diagnostic> {
        disableDiagDeep++
        if (disableDiagDeep > 0 && enableDiagnose) {
            enableDiagnose = false
        }
        return ConsumeStoredDiags()
    }

    public func EnableDiagnose(): Unit {
        if (disableDiagDeep > 0) {
            disableDiagDeep--
        }
        if (disableDiagDeep == 0 && !enableDiagnose) {
            enableDiagnose = true
            storedDiags.clear()
        }
    }

    public func EnableDiagnose(diags: Array<Diagnostic>): Unit {
        EnableDiagnose()
        SetStoredDiags(diags)
    }

    public func ConsumeStoredDiags(): Array<Diagnostic> {
        if (storedDiags.isEmpty()) {
            return emptyStoredDiags
        }
        let ret = storedDiags.toArray()
        storedDiags.clear()
        return ret
    }

    private func CheckZeroRange(range: Range): Unit {
        if (checkRangeErrorCodeRatherICE) {
            if (range.begin.IsZero() || range.end.IsZero()) {
                diagEngineErrorCode = DiagEngineErrorCode.DIAG_RANGE_ERROR
                return
            }
        }
        if (range.begin.IsZero()) {
            throw IllegalStateException("begin of range is zero")
        }
        if (range.end.IsZero()) {
            throw IllegalStateException("end of range is zero")
        }
    }

    public func CheckRange(cate: DiagCategory, range: Range): Unit {
        if (!range.begin.IsZero() && !range.end.IsZero()) {
            return
        }
        if (cate == DiagCategory.LEX || cate == DiagCategory.PARSE) {
            CheckZeroRange(range)
            return
        }
        synchronized(mux) {
            if (errorByCategory[DiagCategoryIndex(DiagCategory.LEX)] == 0 &&
                errorByCategory[DiagCategoryIndex(DiagCategory.PARSE)] == 0) {
                CheckZeroRange(range)
            }
        }
    }

    public func AddMacroCallNote(diagnostic: Diagnostic, info: MacroCallDiagInfo, pos: Position): Unit {
        if (info.IsCustomAnnotation()) {
            return
        }
        diagnostic.macroDiagInfo = info
        let mcBegin = info.macroCallBegin
        let sevInfo = if (diagnostic.diagSeverity == DiagSeverity.DS_ERROR) { "the error" } else { "the warning" }
        if (info.isForLSP) {
            let idPosEnd = info.identifierPos + info.identifier.size
            diagnostic.subDiags.add(SubDiagnostic(MakeRange(mcBegin, idPosEnd),
                sevInfo + " occurs after the macro is expanded"))
            return
        }
        var originPos = INVALID_POSITION
        let key = if (info.isCurFile) { pos.Hash32() } else { UInt32(pos.column) }
        if (info.isCurFile && info.originPosMap.contains(key)) {
            originPos = info.originPosMap.get(key).getOrThrow()
        } else if (let Some(mapped) <- info.new2originPosMap.get(pos.Hash32())) {
            if (mapped.isCurFile) {
                originPos = mapped
            }
        }
        if (originPos != INVALID_POSITION && originPos != diagnostic.start && originPos != diagnostic.mainHint.range.begin) {
            if (diagnostic.errorMessage.isEmpty()) {
                diagnostic.start = originPos
                diagnostic.end = originPos + 1
            }
            diagnostic.mainHint = IntegratedString(MakeRange(originPos, originPos + 1),
                diagnostic.mainHint.str, diagnostic.mainHint.color)
        }
        let message = sevInfo + " originates in the macro `" + info.fullName +
            "` (consider using `--debug-macro` for more info)"
        diagnostic.subDiags.add(SubDiagnostic(MakeRange(mcBegin, info.macroCallEnd), message), at: 0)
    }

    public func FindMacroCallInfo(pos: Position): Option<MacroCallDiagInfo> {
        let key = pos.Hash64()
        var lower: Option<MacroCallDiagInfo> = None
        var found = false
        var lowerKey: UInt64 = 0u64
        for ((entryKey, entryValue) in pos2MacroCallDiagInfoMap) {
            if (entryKey <= key && (!found || entryKey > lowerKey)) {
                found = true
                lowerKey = entryKey
                lower = entryValue
            }
        }
        return lower
    }

    public func RegisterMacroCallDiagInfo(info: MacroCallDiagInfo): Unit {
        let beginKey = info.macroCallBegin.Hash64()
        let endKey = info.macroCallEnd.Hash64()
        insertMacroInfo(beginKey, Some(info))
        if (endKey != beginKey) {
            insertMacroInfo(endKey, None)
        }
    }

    private func insertMacroInfo(key: UInt64, info: Option<MacroCallDiagInfo>): Unit {
        var idx: Int64 = 0
        while (idx < pos2MacroCallDiagInfoMap.size) {
            let current = pos2MacroCallDiagInfoMap[idx]
            if (current[0] == key) {
                pos2MacroCallDiagInfoMap.remove(at: idx)
                break
            }
            idx++
        }
        pos2MacroCallDiagInfoMap.add((key, info))
    }

    public func DisableScopeCheck(): Unit { ignoreScopeCheck = true }

    public func AutoStashDisableDiagnoseStatus(hasTargetType!: Bool = false): StashDisableDiagnoseStatus {
        return StashDisableDiagnoseStatus(this, hasTargetType: hasTargetType)
    }

    public func Diagnose(
        start: Position,
        end: Position,
        kind: DiagKind,
        args!: Array<DiagArgument> = Array<DiagArgument>()
    ): DiagnosticBuilder {
        if (HardDisable()) {
            return DiagnosticBuilder(this, Diagnostic())
        }
        return DiagnosticBuilder(this, Diagnostic(start, end, kind, args: args))
    }

    public func Diagnose(pos: Position, kind: DiagKind, args!: Array<DiagArgument> = Array<DiagArgument>()): DiagnosticBuilder {
        return Diagnose(pos, pos + 1, kind, args: args)
    }

    public func Diagnose(kind: DiagKind, args!: Array<DiagArgument> = Array<DiagArgument>()): DiagnosticBuilder {
        if (HardDisable()) {
            return DiagnosticBuilder(this, Diagnostic())
        }
        return DiagnosticBuilder(this, Diagnostic(DEFAULT_POSITION, DEFAULT_POSITION, kind, args: args))
    }

    public func Diagnose(diagnostic: Diagnostic): DiagnosticBuilder {
        return DiagnosticBuilder(this, diagnostic)
    }

    public func DiagnoseRefactor(
        kind: DiagKindRefactor,
        pos: Position,
        arguments!: Array<String> = Array<String>()
    ): DiagnosticBuilder {
        if (let Some(info) <- FindMacroCallInfo(pos)) {
            return DiagnoseRefactor(kind, info, pos, formatArgs: arguments)
        }
        let range = MakeRange(pos, pos + 1)
        return DiagnosticBuilder(this, Diagnostic(true, range, kind, arguments: arguments))
    }

    public func DiagnoseRefactor(kind: DiagKindRefactor, pos: Position, argument: String): DiagnosticBuilder {
        return DiagnoseRefactor(kind, pos, arguments: [argument])
    }

    public func DiagnoseRefactor(kind: DiagKindRefactor, pos: Position, arg0: String, arg1: String): DiagnosticBuilder {
        return DiagnoseRefactor(kind, pos, arguments: [arg0, arg1])
    }

    public func DiagnoseRefactor(
        kind: DiagKindRefactor,
        pos: Position,
        arg0: String,
        arg1: String,
        arg2: String
    ): DiagnosticBuilder {
        return DiagnoseRefactor(kind, pos, arguments: [arg0, arg1, arg2])
    }

    public func DiagnoseRefactor(
        kind: DiagKindRefactor,
        range: Range,
        arguments!: Array<String> = Array<String>()
    ): DiagnosticBuilder {
        if (let Some(info) <- FindMacroCallInfo(range.begin)) {
            return DiagnoseRefactor(kind, info, range, formatArgs: arguments)
        }
        CheckRange(GetDiagnoseCategory(kind), range)
        return DiagnosticBuilder(this, Diagnostic(true, range, kind, arguments: arguments))
    }

    public func DiagnoseRefactor(kind: DiagKindRefactor, range: Range, argument: String): DiagnosticBuilder {
        return DiagnoseRefactor(kind, range, arguments: [argument])
    }

    public func DiagnoseRefactor(kind: DiagKindRefactor, range: Range, arg0: String, arg1: String): DiagnosticBuilder {
        return DiagnoseRefactor(kind, range, arguments: [arg0, arg1])
    }

    public func DiagnoseRefactor(
        kind: DiagKindRefactor,
        range: Range,
        arg0: String,
        arg1: String,
        arg2: String
    ): DiagnosticBuilder {
        return DiagnoseRefactor(kind, range, arguments: [arg0, arg1, arg2])
    }

    public func DiagnoseRefactor(
        kind: DiagKindRefactor,
        token: Token,
        arguments!: Array<String> = Array<String>()
    ): DiagnosticBuilder {
        return DiagnosticBuilder(this, Diagnostic(true, MakeRange(token.Begin(), token.End()), kind, arguments: arguments))
    }

    public func DiagnoseRefactor(kind: DiagKindRefactor, token: Token, argument: String): DiagnosticBuilder {
        return DiagnoseRefactor(kind, token, arguments: [argument])
    }

    public func DiagnoseRefactor(kind: DiagKindRefactor, token: Token, arg0: String, arg1: String): DiagnosticBuilder {
        return DiagnoseRefactor(kind, token, arguments: [arg0, arg1])
    }

    public func DiagnoseRefactor(
        kind: DiagKindRefactor,
        token: Token,
        arg0: String,
        arg1: String,
        arg2: String
    ): DiagnosticBuilder {
        return DiagnoseRefactor(kind, token, arguments: [arg0, arg1, arg2])
    }

    public func DiagnoseRefactor(
        kind: DiagKindRefactor,
        info: MacroCallDiagInfo,
        range: Range,
        formatArgs!: Array<String> = Array<String>()
    ): DiagnosticBuilder {
        let newRange = MakeRange(info.MapPos(range.begin), info.MapPos(range.end, isLowerBound: true))
        let diagnostic = Diagnostic(true, newRange, kind, arguments: formatArgs)
        AddMacroCallNote(diagnostic, info, range.begin)
        return DiagnosticBuilder(this, diagnostic, Some(info))
    }

    public func DiagnoseRefactor(
        kind: DiagKindRefactor,
        info: MacroCallDiagInfo,
        pos: Position,
        formatArgs!: Array<String> = Array<String>()
    ): DiagnosticBuilder {
        let mapped = info.MapPos(pos)
        let diagnostic = Diagnostic(true, MakeRange(mapped, mapped + 1), kind, arguments: formatArgs)
        AddMacroCallNote(diagnostic, info, pos)
        return DiagnosticBuilder(this, diagnostic, Some(info))
    }
}
