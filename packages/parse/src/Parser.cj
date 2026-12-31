package cjcj::parse

import cjcj::ast.DiagnoseRefactor as AstDiagnoseRefactor
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DiagnosticBuilder as BasicDiagnosticBuilder
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.Range as BasicRange
import cjcj::lex.{TokenId, TokenView}
import cjcj::option.EnvironmentType
import std.collection.*

public func IsArkTSOnlyAnnotationKind(kind: AnnotationKind): Bool {
    return match (kind) {
        case AnnotationKind.ARKTS | AnnotationKind.ARKTS_RAW_VALUE | AnnotationKind.ARKTS_REST_PARAM |
            AnnotationKind.ARKTS_WRITE_ONLY | AnnotationKind.ARKTS_HAS_THIS => true
        case _ => false
    }
}

public func IsArkTSInteropAnnotationEnabled(opts: GlobalOptions): Bool {
    return opts.enableArktsInterop && opts.experimentalMode && opts.target.env == EnvironmentType.OHOS
}

public class Parser {
    let diag: BasicDiagnosticEngine
    let sourceManager: SourceManager
    var lexer: Lexer
    // C++ anchor: cangjie_compiler/src/Parse/ParserImpl.h:150
    var inputString: String = ""
    private let tokenLines: HashSet<Int64> = HashSet<Int64>()
    var lookView: TokenView
    mut prop lookahead: Token {
        get() { lookView.materialize() }
        set(value) { lookView = lexer.stream.store(value) }
    }
    var lastView: TokenView
    mut prop lastToken: Token {
        get() { lastView.materialize() }
        set(value) { lastView = lexer.stream.store(value) }
    }
    var lastNonNLView: TokenView
    var newlineSkipped: Bool = true
    var skipNL: Bool = true
    var firstNLPosition: Position = DEFAULT_POSITION
    // C++ anchor: cangjie_compiler/src/Parse/ParserImpl.h:140-144
    var enableThis: Bool = false
    var deadlocked: Bool = false
    var arktsAnnotationNamesEnabled: Bool = false
    var wasmJsInteropEnabled: Bool = false
    var enableCustomAnno: Bool = false
    var forImport: Bool = false
    var foreignBlockModifiers: ArrayList<Modifier> = ArrayList<Modifier>()
    var moduleName: String = ""
    var currentFile: Option<File> = None
    var curMacroCall: Option<Node> = None
    var lastPrimaryDeclIdent: String = ""
    var lastPrimaryDeclIdentIsRaw: Bool = false
    var curPrimaryDeclIdent: String = ""
    var curPrimaryDeclIdentIsRaw: Bool = false
    var enableEH: Bool = false
    var parseDeclFile: Bool = false
    var enableAttachComment: Bool = false
    var compileOptions: GlobalOptions = GlobalOptions()
    var scanDepPkg: Bool = false
    private var calculateLineNum: Bool = false
    let commentsMap: TokenVecMap = TokenVecMap()
    let chainedAST: ArrayList<Node> = ArrayList<Node>()
    let bracketsStack: ArrayList<TokenKind> = ArrayList<TokenKind>()
    // C++: Parse/ParserImpl.h:227 ParserImpl::combinedDoubleArrow.
    let combinedDoubleArrow: Array<TokenKind> = [TokenKind.ASSIGN, TokenKind.GT]

    public init(fileID: UInt64, input: String, diag: BasicDiagnosticEngine, sm: SourceManager,
        attachComment!: Bool = false, parseDeclFile!: Bool = false) {
        this.diag = diag
        this.sourceManager = sm
        this.diag.SetSourceManager(sm)
        this.lexer = Lexer(fileID, input, diag, sm, cts: attachComment)
        this.lookView = lexer.stream.view(TokenId())
        this.lastView = lookView
        this.lastNonNLView = lookView
        this.enableAttachComment = attachComment
        this.parseDeclFile = parseDeclFile
    }

    public init(input: String, diag: BasicDiagnosticEngine, sm: SourceManager,
        pos!: Position = Position(0, 1, 1), attachComment!: Bool = false, parseDeclFile!: Bool = false) {
        this.diag = diag
        this.sourceManager = sm
        this.diag.SetSourceManager(sm)
        this.lexer = Lexer(input, diag, sm, pos, cts: attachComment)
        this.lookView = lexer.stream.view(TokenId())
        this.lastView = lookView
        this.lastNonNLView = lookView
        this.enableAttachComment = attachComment
        this.parseDeclFile = parseDeclFile
    }

    public init(inputTokens: Array<Token>, diag: BasicDiagnosticEngine, sm: SourceManager,
        attachComment!: Bool = false, parseDeclFile!: Bool = false) {
        this.diag = diag
        this.sourceManager = sm
        this.diag.SetSourceManager(sm)
        this.lexer = Lexer(inputTokens, diag, sm, cts: attachComment)
        this.lookView = lexer.stream.view(TokenId())
        this.lastView = lookView
        this.lastNonNLView = lookView
        this.enableAttachComment = attachComment
        this.parseDeclFile = parseDeclFile
    }

    public func GetLineNum(): Int64 {
        return if (tokenLines.isEmpty()) { 1 } else { tokenLines.size }
    }

    public func GetProcessedTokens(): Int64 {
        let lookAheadKind = lookView.kind
        if (lookAheadKind != TokenKind.SENTINEL && lookAheadKind != TokenKind.END) {
            return lexer.GetLastTokenStart()
        }
        return lexer.GetCurrentToken()
    }

    public func GetPrimaryDeclIdentRawValue(): String {
        return if (curPrimaryDeclIdentIsRaw) { "`" + curPrimaryDeclIdent + "`" } else { curPrimaryDeclIdent }
    }

    public func EnableCustomAnno(): Parser {
        enableCustomAnno = true
        return this
    }

    public func SetModuleName(name: String): Parser {
        moduleName = name
        return this
    }

    public func SetPrimaryDecl(decl: String): Parser {
        SetPrimaryDecl(decl, isRawId: false)
        return this
    }

    func SetPrimaryDecl(decl: String, isRawId!: Bool): Unit {
        lastPrimaryDeclIdent = curPrimaryDeclIdent
        lastPrimaryDeclIdentIsRaw = curPrimaryDeclIdentIsRaw
        curPrimaryDeclIdent = decl
        curPrimaryDeclIdentIsRaw = isRawId
    }

    func RevertPrimaryDecl(): Unit {
        curPrimaryDeclIdent = lastPrimaryDeclIdent
        curPrimaryDeclIdentIsRaw = lastPrimaryDeclIdentIsRaw
    }

    public func SetForImport(isForImport: Bool): Parser {
        forImport = isForImport
        return this
    }

    public func SetCurFile(file: File): Parser {
        currentFile = file
        return this
    }

    public func SetForeignBlockModifiers(modifiers: ArrayList<Modifier>): Parser {
        foreignBlockModifiers = CopyModifierList(modifiers)
        return this
    }

    func CopiedForeignBlockModifiers(): ArrayList<Modifier> {
        return CopyModifierList(foreignBlockModifiers)
    }

    private func CopyModifierList(modifiers: ArrayList<Modifier>): ArrayList<Modifier> {
        let copied = ArrayList<Modifier>()
        for (modifier in modifiers) {
            copied.add(modifier)
        }
        return copied
    }

    public func SetCompileOptions(opts: GlobalOptions): Unit {
        compileOptions = opts
        arktsAnnotationNamesEnabled = IsArkTSInteropAnnotationEnabled(opts)
        scanDepPkg = opts.scanDepPkg
        calculateLineNum = opts.enableTimer || opts.enableMemoryCollect
        SetEHEnabled(opts.enableEH)
    }

    public func SetEHEnabled(enabled: Bool): Parser {
        enableEH = enabled
        lexer.SetEHEnabled(enabled)
        return this
    }

    public func IsEHEnabled(): Bool { return enableEH }

    public func GetCommentsMap(): TokenVecMap { return commentsMap }

    public func SetWasmJsInteropEnabled(enabled: Bool): Parser {
        wasmJsInteropEnabled = enabled
        return this
    }

    func IsBuiltinAnnotationName(name: String): Bool {
        return IsBuiltinAnnotation(moduleName, name, arktsAnnotationNamesEnabled, wasmJsEnabled: wasmJsInteropEnabled)
    }

    public func GetDiagnosticEngine(): BasicDiagnosticEngine {
        return diag
    }

    // Lexer and parser share one basic DiagnosticEngine, matching C++ ParserImpl.
    public func GetLexerDiagnosticEngine(): BasicDiagnosticEngine {
        return diag
    }

    public func Peek(): Token { PeekView().materialize() }

    func PeekView(): TokenView {
        match (lookView.kind) {
            case TokenKind.SENTINEL => ()
            case _ => return lookView
        }
        deadlocked = false
        var firstNLFlag = true
        do {
            lookView = lexer.NextView()
            if (calculateLineNum) {
                RecordTokenLines(lookView)
            }
            if (lookView.kind == TokenKind.LCURL || lookView.kind == TokenKind.LPAREN ||
                lookView.kind == TokenKind.LSQUARE) {
                bracketsStack.add(lookView.kind)
            }
            let matchingBracket = LookupMatchingOpenBracket(lookView.kind)
            if (matchingBracket != TokenKind.ILLEGAL && !bracketsStack.isEmpty() &&
                matchingBracket == bracketsStack[bracketsStack.size - 1]) {
                bracketsStack.remove(at: bracketsStack.size - 1)
            }
            if (lookView.kind == TokenKind.NL) {
                newlineSkipped = true
                if (firstNLFlag) {
                    firstNLPosition = lookView.Begin()
                    firstNLFlag = false
                }
            }
        } while (lookView.kind == TokenKind.COMMENT || (lookView.kind == TokenKind.NL && skipNL))
        if (lookView.kind == TokenKind.END && !lastView.Begin().IsZero()) {
            var end = lookView.materialize()
            end.SetValuePos(end.Value(), lastView.End(), lastView.End())
            lookView = lexer.stream.store(end)
        }
        return lookView
    }

    public func LookAhead(): Token {
        return lookahead
    }

    public func LastToken(): Token {
        return lastToken
    }

    public func CurMacroCall(): Option<Node> {
        return curMacroCall
    }

    public func Next(): Unit {
        if (lookView.kind != TokenKind.COMMENT && lookView.kind != TokenKind.END) {
            lastView = lookView
            if (lookView.kind != TokenKind.NL) {
                lastNonNLView = lookView
            }
        }
        newlineSkipped = false
        PeekView()
        var firstNLFlag = true
        if (lookView.kind == TokenKind.NL) {
            newlineSkipped = true
            firstNLPosition = lookView.Begin()
            firstNLFlag = false
        }
        while ((skipNL && lexer.Seeing([TokenKind.NL])) || lexer.Seeing([TokenKind.COMMENT])) {
            if (lexer.Seeing([TokenKind.NL])) {
                newlineSkipped = true
                if (firstNLFlag) {
                    firstNLPosition = lexer.LookAheadViews(1)[0].Begin()
                    firstNLFlag = false
                }
            }
            lexer.NextView()
        }
        lookView.kind = TokenKind.SENTINEL
    }

    private func RecordTokenLines(token: TokenView): Unit {
        if (token.Begin().line <= 0 || token.End().line <= 0) {
            return
        }
        var line = token.Begin().line
        while (line <= token.End().line) {
            tokenLines.add(line)
            line++
        }
    }

    public func Skip(kind: TokenKind): Bool {
        if (Seeing(kind)) {
            Next()
            return true
        }
        return false
    }

    public func Seeing(kind: TokenKind): Bool {
        return PeekView().kind == kind
    }

    public func Seeing(left: TokenKind, right: TokenKind): Bool {
        let index = TokenKindIndex(PeekView().kind)
        return index >= TokenKindIndex(left) && index <= TokenKindIndex(right)
    }

    public func SeeingAny(kinds: Array<TokenKind>): Bool {
        if (kinds.isEmpty()) { return false }
        let current = PeekView().kind
        for (kind in kinds) {
            if (current == kind) {
                return true
            }
        }
        return false
    }

    public func Seeing(kinds: Array<TokenKind>, skipNewline!: Bool = true): Bool {
        if (kinds.isEmpty()) {
            return false
        }
        // C++: Parse/ParserUtils.cpp:129-139 ParserImpl::Seeing(vector, bool).
        if (lookView.kind != TokenKind.SENTINEL) {
            if (lookView.kind != kinds[0]) {
                return false
            }
            return lexer.Seeing(kinds[1..], skipNewline: skipNewline)
        }
        return lexer.Seeing(kinds, skipNewline: skipNewline)
    }

    func SkipBlank(blank0: TokenKind, blank1!: TokenKind = TokenKind.SENTINEL): Unit {
        while (Seeing(blank0) || (blank1 != TokenKind.SENTINEL && Seeing(blank1))) {
            Next()
        }
    }

    // C++: src/Parse/ParserImpl.h:484-491 ParserImpl::MakeInvalid.
    static func MakeInvalid<T>(node: T, pos: Position): T where T <: Node {
        node.EnableAttr(Attribute.IS_BROKEN)
        node.begin = pos
        node.end = pos
        return node
    }

    func SkipNLOrSemi(): Bool {
        var found = newlineSkipped
        let oldSkip = skipNL
        skipNL = false
        while (Seeing(TokenKind.NL) || Seeing(TokenKind.SEMI)) {
            found = true
            Next()
        }
        skipNL = oldSkip
        return found
    }

    func SkipSemi(): Unit {
        SkipBlank(TokenKind.SEMI)
    }

    func ExpectView(kind: TokenKind, _: String): TokenView {
        let token = PeekView()
        if (!Skip(kind)) {
            let expectStr = "'" + TokenKindLiteral(kind) + "'"
            let builder = ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_character, lookView, expectStr,
                ConvertToken(lookView))
            builder.AddMainHintArguments(expectStr)
            builder.Emit()
        }
        return token
    }

    func ParseDiagnoseRefactor(
        kind: BasicDiagKindRefactor,
        node: Node,
        pos: Position,
        arguments!: Array<String> = Array<String>()
    ): BasicDiagnosticBuilder {
        if (let Some(macroCall) <- node.curMacroCall) {
            if (let Some(invocation) <- macroCall.GetConstInvocation()) {
                return diag.DiagnoseRefactor(kind, invocation.macroCallDiagInfo, pos, formatArgs: arguments)
            }
        }
        return diag.DiagnoseRefactor(kind, pos, arguments: arguments)
    }

    func ParseDiagnoseRefactor(
        kind: BasicDiagKindRefactor,
        node: Node,
        range: BasicRange,
        arguments!: Array<String> = Array<String>()
    ): BasicDiagnosticBuilder {
        if (let Some(macroCall) <- node.curMacroCall) {
            if (let Some(invocation) <- macroCall.GetConstInvocation()) {
                return diag.DiagnoseRefactor(kind, invocation.macroCallDiagInfo, range, formatArgs: arguments)
            }
        }
        return diag.DiagnoseRefactor(kind, range, arguments: arguments)
    }

    public func ParseDiagnoseRefactor(
        kind: BasicDiagKindRefactor,
        pos: Position,
        arguments!: Array<String> = Array<String>()
    ): BasicDiagnosticBuilder {
        let node = Node()
        node.begin = pos
        node.end = pos + 1
        if (let Some(macroCall) <- curMacroCall) {
            node.curMacroCall = macroCall
        }
        return ParseDiagnoseRefactor(kind, node, pos, arguments: arguments)
    }

    func ParseDiagnoseRefactor(kind: BasicDiagKindRefactor, pos: Position, argument: String): BasicDiagnosticBuilder {
        return ParseDiagnoseRefactor(kind, pos, arguments: [argument])
    }

    func ParseDiagnoseRefactor(
        kind: BasicDiagKindRefactor,
        pos: Position,
        arg0: String,
        arg1: String
    ): BasicDiagnosticBuilder {
        return ParseDiagnoseRefactor(kind, pos, arguments: [arg0, arg1])
    }

    public func ParseDiagnoseRefactor(
        kind: BasicDiagKindRefactor,
        range: BasicRange,
        arguments!: Array<String> = Array<String>()
    ): BasicDiagnosticBuilder {
        let node = Node()
        node.begin = range.begin
        node.end = range.end
        if (let Some(macroCall) <- curMacroCall) {
            node.curMacroCall = macroCall
        }
        return ParseDiagnoseRefactor(kind, node, range, arguments: arguments)
    }

    func ParseDiagnoseRefactor(kind: BasicDiagKindRefactor, range: BasicRange, argument: String): BasicDiagnosticBuilder {
        return ParseDiagnoseRefactor(kind, range, arguments: [argument])
    }

    func ParseDiagnoseRefactor(
        kind: BasicDiagKindRefactor,
        range: BasicRange,
        arg0: String,
        arg1: String
    ): BasicDiagnosticBuilder {
        return ParseDiagnoseRefactor(kind, range, arguments: [arg0, arg1])
    }

    func ParseDiagnoseRefactor(
        kind: BasicDiagKindRefactor,
        range: BasicRange,
        arg0: String,
        arg1: String,
        arg2: String
    ): BasicDiagnosticBuilder {
        return ParseDiagnoseRefactor(kind, range, arguments: [arg0, arg1, arg2])
    }

    func ParseDiagnoseRefactor(
        kind: BasicDiagKindRefactor,
        token: Token,
        arguments!: Array<String> = Array<String>()
    ): BasicDiagnosticBuilder {
        return ParseDiagnoseRefactor(kind, MakeRange(token.Begin(), token.End()), arguments: arguments)
    }

    func ParseDiagnoseRefactor(kind: BasicDiagKindRefactor, token: TokenView,
        arguments: Array<String>): BasicDiagnosticBuilder {
        return ParseDiagnoseRefactor(kind, MakeRange(token.Begin(), token.End()), arguments: arguments)
    }

    func ParseDiagnoseRefactor(kind: BasicDiagKindRefactor, token: TokenView): BasicDiagnosticBuilder {
        return ParseDiagnoseRefactor(kind, token, Array<String>())
    }

    func ParseDiagnoseRefactor(kind: BasicDiagKindRefactor, token: TokenView, argument: String): BasicDiagnosticBuilder {
        return ParseDiagnoseRefactor(kind, token, [argument])
    }

    func ParseDiagnoseRefactor(kind: BasicDiagKindRefactor, token: TokenView,
        arg0: String, arg1: String): BasicDiagnosticBuilder {
        return ParseDiagnoseRefactor(kind, token, [arg0, arg1])
    }

    func ParseDiagnoseRefactor(kind: BasicDiagKindRefactor, token: TokenView,
        arg0: String, arg1: String, arg2: String): BasicDiagnosticBuilder {
        return ParseDiagnoseRefactor(kind, token, [arg0, arg1, arg2])
    }

    func ParseDiagnoseRefactor(kind: BasicDiagKindRefactor, token: Token, argument: String): BasicDiagnosticBuilder {
        return ParseDiagnoseRefactor(kind, token, arguments: [argument])
    }

    func ParseDiagnoseRefactor(
        kind: BasicDiagKindRefactor,
        token: Token,
        arg0: String,
        arg1: String
    ): BasicDiagnosticBuilder {
        return ParseDiagnoseRefactor(kind, token, arguments: [arg0, arg1])
    }

    func ParseDiagnoseRefactor(
        kind: BasicDiagKindRefactor,
        node: Node,
        arguments!: Array<String> = Array<String>()
    ): BasicDiagnosticBuilder {
        let diagnosticNode = Node()
        diagnosticNode.begin = node.begin
        diagnosticNode.end = node.end
        if (let Some(macroCall) <- curMacroCall) {
            diagnosticNode.curMacroCall = macroCall
        }
        return AstDiagnoseRefactor(diag, kind, diagnosticNode, arguments: arguments)
    }

    func ParseDiagnoseRefactor(kind: BasicDiagKindRefactor, node: Node, argument: String): BasicDiagnosticBuilder {
        return ParseDiagnoseRefactor(kind, node, arguments: [argument])
    }

    func ParseDiagnoseRefactor(
        kind: BasicDiagKindRefactor,
        node: Node,
        arg0: String,
        arg1: String
    ): BasicDiagnosticBuilder {
        return ParseDiagnoseRefactor(kind, node, arguments: [arg0, arg1])
    }

    func ParseDiagnoseRefactor(
        kind: BasicDiagKindRefactor,
        node: Node,
        arg0: String,
        arg1: String,
        arg2: String
    ): BasicDiagnosticBuilder {
        return ParseDiagnoseRefactor(kind, node, arguments: [arg0, arg1, arg2])
    }
}

public class ChainScope <: Resource {
    private let parser: Parser
    private var closed: Bool = false

    public init(parser: Parser, node: Node) {
        this.parser = parser
        parser.chainedAST.add(node)
    }

    public func close(): Unit {
        if (closed) {
            return
        }
        parser.chainedAST.remove(at: parser.chainedAST.size - 1)
        closed = true
    }

    public func isClosed(): Bool {
        return closed
    }
}

public class ParserScope {
    private let ref: Parser
    private let oldLookAhead: TokenView
    private let oldLastToken: TokenView
    private let oldLastNoneNLToken: TokenView
    private let oldNewlineSkipped: Bool
    private let oldFirstNLPosition: Position
    private let oldBracketsStack: ArrayList<TokenKind>

    public init(parser: Parser) {
        ref = parser
        oldLookAhead = parser.lookView
        oldLastToken = parser.lastView
        oldLastNoneNLToken = parser.lastNonNLView
        oldNewlineSkipped = parser.newlineSkipped
        oldFirstNLPosition = parser.firstNLPosition
        oldBracketsStack = ArrayList<TokenKind>(parser.bracketsStack)
        parser.lexer.SetResetPoint()
    }

    public func ResetParserScope(): Unit {
        ref.lookView = oldLookAhead
        ref.lexer.Reset()
        ref.lastView = oldLastToken
        ref.lastNonNLView = oldLastNoneNLToken
        ref.newlineSkipped = oldNewlineSkipped
        ref.firstNLPosition = oldFirstNLPosition
        ref.bracketsStack.clear()
        for (bracket in oldBracketsStack) {
            ref.bracketsStack.add(bracket)
        }
    }
}

public func IsBuiltinAnnotation(moduleName: String, identifier: String): Bool {
    return IsBuiltinAnnotation(moduleName, identifier, false)
}

public func IsBuiltinAnnotation(moduleName: String, identifier: String, arktsEnabled: Bool,
    wasmJsEnabled!: Bool = false): Bool {
    if (identifier == "CompilerPlugin") { return true }
    if (identifier == "ConstSafe") {
        return moduleName == "std"
    }
    let kind = NameToAnnotationKind(identifier)
    return kind != AnnotationKind.CUSTOM && (arktsEnabled || !IsArkTSOnlyAnnotationKind(kind)) &&
        (wasmJsEnabled || !IsWasmJsAnnotationKind(kind))
}

public func AnnotationKindToString(kind: AnnotationKind): String {
    return match (kind) {
        case AnnotationKind.ARKTS => "ArkTS"
        case AnnotationKind.ARKTS_REST_PARAM => "RestParam"
        case AnnotationKind.ARKTS_WRITE_ONLY => "WriteOnly"
        case AnnotationKind.ARKTS_RAW_VALUE => "RawValue"
        case AnnotationKind.ARKTS_HAS_THIS => "HasThis"
        case AnnotationKind.JS => "JS"
        case AnnotationKind.JS_EXPORT => "JSExport"
        case AnnotationKind.JAVA_MIRROR => "JavaMirror"
        case AnnotationKind.JAVA_IMPL => "JavaImpl"
        case AnnotationKind.JAVA_HAS_DEFAULT => "JavaHasDefault"
        case AnnotationKind.OBJ_C_MIRROR => "ObjCMirror"
        case AnnotationKind.OBJ_C_IMPL => "ObjCImpl"
        case AnnotationKind.FOREIGN_GETTER_NAME => "ForeignGetterName"
        case AnnotationKind.FOREIGN_SETTER_NAME => "ForeignSetterName"
        case AnnotationKind.OBJ_C_INIT => "ObjCInit"
        case AnnotationKind.OBJ_C_OPTIONAL => "ObjCOptional"
        case AnnotationKind.FOREIGN_NAME => "ForeignName"
        case AnnotationKind.CALLING_CONV => "CallingConv"
        case AnnotationKind.C => "C"
        case AnnotationKind.ATTRIBUTE => "Attribute"
        case AnnotationKind.INTRINSIC => "Intrinsic"
        case AnnotationKind.NUMERIC_OVERFLOW => "Overflow"
        case AnnotationKind.WHEN => "When"
        case AnnotationKind.FASTNATIVE => "FastNative"
        case AnnotationKind.ANNOTATION => "Annotation"
        case AnnotationKind.CONSTSAFE => "ConstSafe"
        case AnnotationKind.DEPRECATED => "Deprecated"
        case AnnotationKind.FROZEN => "Frozen"
        case AnnotationKind.ENSURE_PREPARED_TO_MOCK => "EnsurePreparedToMock"
        case AnnotationKind.NON_PRODUCT => "NonProduct"
        case AnnotationKind.CUSTOM => "Custom"
        case AnnotationKind.JAVA => "Java"
        case AnnotationKind.OBJ_C => "ObjC"
        case AnnotationKind.UNKNOWN => "Unknown"
        case AnnotationKind.NO_HEAP_ALLOC => "NoHeapAlloc"
        case AnnotationKind.NO_WRITE_BARRIER => "NoWriteBarrier"
        case AnnotationKind.NO_WRITE_BARRIER_REC => "NoWriteBarrierRec"
        case AnnotationKind.NO_STACK_GROW => "NoStackGrow"
        case AnnotationKind.SYSTEM_STACK => "SystemStack"
        case AnnotationKind.RUNTIME_FN => "RuntimeFn"
    }
}

public func NameToAnnotationKind(name: String): AnnotationKind {
    if (name == "ArkTS") { return AnnotationKind.ARKTS }
    if (name == "RestParam") { return AnnotationKind.ARKTS_REST_PARAM }
    if (name == "WriteOnly") { return AnnotationKind.ARKTS_WRITE_ONLY }
    if (name == "RawValue") { return AnnotationKind.ARKTS_RAW_VALUE }
    if (name == "HasThis") { return AnnotationKind.ARKTS_HAS_THIS }
    if (name == "JS") { return AnnotationKind.JS }
    if (name == "JSExport") { return AnnotationKind.JS_EXPORT }
    if (name == "Java") { return AnnotationKind.JAVA }
    if (name == "ObjC") { return AnnotationKind.OBJ_C }
    if (name == "JavaMirror") { return AnnotationKind.JAVA_MIRROR }
    if (name == "JavaImpl") { return AnnotationKind.JAVA_IMPL }
    if (name == "JavaHasDefault") { return AnnotationKind.JAVA_HAS_DEFAULT }
    if (name == "ObjCMirror") { return AnnotationKind.OBJ_C_MIRROR }
    if (name == "ObjCImpl") { return AnnotationKind.OBJ_C_IMPL }
    if (name == "ForeignGetterName") { return AnnotationKind.FOREIGN_GETTER_NAME }
    if (name == "ForeignSetterName") { return AnnotationKind.FOREIGN_SETTER_NAME }
    if (name == "ObjCInit") { return AnnotationKind.OBJ_C_INIT }
    if (name == "ObjCOptional") { return AnnotationKind.OBJ_C_OPTIONAL }
    if (name == "ForeignName") { return AnnotationKind.FOREIGN_NAME }
    if (name == "CallingConv") { return AnnotationKind.CALLING_CONV }
    if (name == "C") { return AnnotationKind.C }
    if (name == "Attribute") { return AnnotationKind.ATTRIBUTE }
    if (name == "Intrinsic") { return AnnotationKind.INTRINSIC }
    if (name == "OverflowThrowing" || name == "OverflowWrapping" || name == "OverflowSaturating") {
        return AnnotationKind.NUMERIC_OVERFLOW
    }
    if (name == "When") { return AnnotationKind.WHEN }
    if (name == "FastNative") { return AnnotationKind.FASTNATIVE }
    if (name == "Annotation") { return AnnotationKind.ANNOTATION }
    if (name == "ConstSafe") { return AnnotationKind.CONSTSAFE }
    if (name == "Deprecated") { return AnnotationKind.DEPRECATED }
    if (name == "Frozen") { return AnnotationKind.FROZEN }
    if (name == "EnsurePreparedToMock") { return AnnotationKind.ENSURE_PREPARED_TO_MOCK }
    if (name == "NonProduct") { return AnnotationKind.NON_PRODUCT }
    if (name == "NoHeapAlloc") { return AnnotationKind.NO_HEAP_ALLOC }
    if (name == "NoWriteBarrier") { return AnnotationKind.NO_WRITE_BARRIER }
    if (name == "NoWriteBarrierRec") { return AnnotationKind.NO_WRITE_BARRIER_REC }
    if (name == "NoStackGrow") { return AnnotationKind.NO_STACK_GROW }
    if (name == "SystemStack") { return AnnotationKind.SYSTEM_STACK }
    if (name == "RuntimeFn") { return AnnotationKind.RUNTIME_FN }
    return AnnotationKind.CUSTOM
}
