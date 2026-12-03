package cjcj::ast

import cjcj::utils.CJC_ASSERT
import cjcj::utils.CJC_NULLPTR_CHECK
import cjcj::utils.Stoi
import std.collection.*
import std.sync.AtomicInt64

private func exprJoinExprs(values: ArrayList<Expr>, delimiter: String): String {
    let parts = ArrayList<String>(0)
    for (value in values) {
        parts.add(value.ToString())
    }
    return JoinStrings(parts, delimiter)
}

private func exprJoinPatterns(values: ArrayList<Pattern>, delimiter: String): String {
    let parts = ArrayList<String>(0)
    for (value in values) {
        parts.add(value.ToString())
    }
    return JoinStrings(parts, delimiter)
}

private func exprJoinVarDecls(values: ArrayList<VarDecl>, delimiter: String): String {
    let parts = ArrayList<String>(0)
    for (value in values) {
        parts.add(value.ToString())
    }
    return JoinStrings(parts, delimiter)
}

private func exprJoinFuncArgs(values: ArrayList<FuncArg>, delimiter: String): String {
    let parts = ArrayList<String>(0)
    for (value in values) {
        parts.add(value.ToString())
    }
    return JoinStrings(parts, delimiter)
}

public open class Expr <: Node {
    private static let bodyExpectedLocalMode = BodyField<Expr, Option<ASTMode>>(
        { node, value => node.storedExpectedLocalMode = value }, index: 14)
    private var storedExpectedLocalMode: Option<ASTMode> = None
    public mut prop expectedLocalMode: Option<ASTMode> {
        get() { return bodyExpectedLocalMode.Read(this, storedExpectedLocalMode) }
        set(value) { if (!bodyExpectedLocalMode.Write(this, this, value)) { storedExpectedLocalMode = value } }
    }
    private static let bodyDesugarExpr = BodyTypedField<Option<Expr>>(bodyDesugarExprBit,
        { edits => edits.desugarExpr }, same: SameBodyReference<Expr>,
        sema: ({ table, node => table.FindDesugarExpr(node) }, { table, node, value => table.SetDesugarExpr(node, value) }))
    private var storedDesugarExpr: Option<Expr> = None
    public mut prop desugarExpr: Option<Expr> {
        get() { return bodyDesugarExpr.Read(this, storedDesugarExpr) }
        set(value) { if (!bodyDesugarExpr.Write(this, storedDesugarExpr, value)) { storedDesugarExpr = value } }
    }
    private static let bodySourceExpr = BodyField<Expr, Option<Expr>>(
        { node, value => node.storedSourceExpr = value }, index: 15)
    private var storedSourceExpr: Option<Expr> = None
    public mut prop sourceExpr: Option<Expr> {
        get() { return bodySourceExpr.Read(this, storedSourceExpr) }
        set(value) { if (!bodySourceExpr.Write(this, this, value)) { storedSourceExpr = value } }
    }
    private static let bodyMapExpr = BodyTypedField<Option<Expr>>(bodyMapExprBit,
        { edits => edits.mapExpr }, same: SameBodyReference<Expr>,
        sema: ({ table, node => table.FindMapExpr(node) }, { table, node, value => table.SetMapExpr(node, value) }))
    private var storedMapExpr: Option<Expr> = None
    public mut prop mapExpr: Option<Expr> {
        get() { return bodyMapExpr.Read(this, storedMapExpr) }
        set(value) { if (!bodyMapExpr.Write(this, storedMapExpr, value)) { storedMapExpr = value } }
    }
    func ApplyExprBodyFields(row: BodyNodeEdit, edits: BodyTypedEdits): Unit {
        if (row.Has(bodyDesugarExprBit)) { storedDesugarExpr = edits.desugarExpr[row.offset] }
        if (row.Has(bodyMapExprBit)) { storedMapExpr = edits.mapExpr[row.offset] }
    }
    func SetStoredDesugarExpr(value: Option<Expr>): Unit { storedDesugarExpr = value }
    func SetStoredMapExpr(value: Option<Expr>): Unit { storedMapExpr = value }
    func SetStoredConstNumValue(value: Option<ConstNumValue>): Unit { constNumValueOpt = value }
    func SetStoredIsConst(value: Bool): Unit { storedIsConst = value }
    func SetStoredIsBaseFunc(value: Bool): Unit { storedIsBaseFunc = value }
    func SetStoredIsInFlowExpr(value: Bool): Unit { storedIsInFlowExpr = value }

    public var semiPos: Position = INVALID_POSITION
    private static let bodyConstNumValue = BodyField<Expr, Option<ConstNumValue>>(
        { node, value => node.constNumValueOpt = value }, index: 16)
    private var constNumValueOpt: Option<ConstNumValue> = None

    private static func CopyConstNum(stored: Option<ConstNumValue>): Option<ConstNumValue> {
        let copy = ConstNumValue()
        if (let Some(value) <- stored) {
            copy.asInt.CopyBodyStateFrom(value.asInt)
            copy.asFloat.value = value.asFloat.value
            copy.asFloat.flowStatus = value.asFloat.flowStatus
            copy.asBoolean = value.asBoolean
        }
        return Some(copy)
    }

    private static func EnsureConstNum(stored: Option<ConstNumValue>): Option<ConstNumValue> {
        return if (stored.isSome()) { stored } else { Some(ConstNumValue()) }
    }

    public func GetConstNumValue(): Option<ConstNumValue> {
        if (let Some(table) <- semaStorage) {
            if (table.CanRead(this) && (let Some(value) <- table.FindConstNumValue(this))) { return value }
            return constNumValueOpt
        }
        if ((let Some(results) <- CurrentBodyResults()) &&
            (let Some(value) <- bodyConstNumValue.Find(results, this))) { return value }
        return constNumValueOpt
    }

    public mut prop constNumValue: ConstNumValue {
        get() {
            if (let Some(table) <- semaStorage) {
                if (!(table.IsBodyPhaseActive() || IsBodySemaWorker())) {
                    if (let Some(stored) <- table.FindConstNumStorage(this)) {
                        return stored.GetOrCreate({ => ConstNumValue() })
                    }
                } else {
                    table.CheckWrite(this)
                    let edited = table.FindConstNumValue(this)
                    if ((let Some(value) <- edited) && (let Some(number) <- value)) { return number }
                    let value = if (edited.isSome()) { Some(ConstNumValue()) } else { CopyConstNum(constNumValueOpt) }
                    table.SetConstNumValue(this, value)
                    return value.getOrThrow()
                }
            } else if ((let Some(results) <- CurrentBodyResults()) &&
                (let Some(value) <- bodyConstNumValue.Edit(results, this, this,
                    { => synchronized(LazyFieldLock()) { CopyConstNum(constNumValueOpt) } },
                    EnsureConstNum))) { return value.getOrThrow() }
            if (let Some(value) <- constNumValueOpt) {
                return value
            }
            return synchronized(LazyFieldLock()) {
                if (let Some(value) <- constNumValueOpt) {
                    value
                } else {
                    let value = ConstNumValue()
                    constNumValueOpt = Some(value)
                    value
                }
            }
        }
        set(value) {
            if (let Some(table) <- semaStorage) {
                table.SetConstNumValue(this, Some(value))
                return
            }
            if (bodyConstNumValue.Write(this, this, Some(value))) { return }
            if (!IsParallelBodySemaActive()) {
                constNumValueOpt = Some(value)
                return
            }
            synchronized(LazyFieldLock()) { constNumValueOpt = Some(value) }
        }
    }

    public func CopyConstNumValueFrom(source: Expr): Unit {
        if (let Some(value) <- source.GetConstNumValue()) {
            let dest = constNumValue
            dest.asInt.Assign(value.asInt)
            dest.asFloat.value = value.asFloat.value
            dest.asFloat.flowStatus = value.asFloat.flowStatus
            dest.asBoolean = value.asBoolean
        } else if (let Some(table) <- semaStorage) {
            table.SetConstNumValue(this, None)
        } else if (!bodyConstNumValue.Write(this, this, None)) {
            if (!IsParallelBodySemaActive()) {
                constNumValueOpt = None
            } else {
                synchronized(LazyFieldLock()) { constNumValueOpt = None }
            }
        }
    }
    private static let bodyOverflowStrategy = BodyField<Expr, OverflowStrategy>(
        { node, value => node.storedOverflowStrategy = value }, index: 17)
    private var storedOverflowStrategy: OverflowStrategy = OverflowStrategy.NA
    public mut prop overflowStrategy: OverflowStrategy {
        get() { return bodyOverflowStrategy.Read(this, storedOverflowStrategy) }
        set(value) { if (!bodyOverflowStrategy.Write(this, this, value)) { storedOverflowStrategy = value } }
    }
    private static let bodyIsConst = BodyField<Expr, Bool>(
        { node, value => node.storedIsConst = value }, index: 18, sema: SemaFlagAccess(SemaFlag.isConst))
    private var storedIsConst: Bool = false
    public mut prop isConst: Bool {
        get() { return bodyIsConst.Read(this, storedIsConst) }
        set(value) { if (!bodyIsConst.Write(this, this, value)) { storedIsConst = value } }
    }
    private static let bodyIsBaseFunc = BodyField<Expr, Bool>(
        { node, value => node.storedIsBaseFunc = value }, index: 19, sema: SemaFlagAccess(SemaFlag.isBaseFunc))
    private var storedIsBaseFunc: Bool = false
    public mut prop isBaseFunc: Bool {
        get() { return bodyIsBaseFunc.Read(this, storedIsBaseFunc) }
        set(value) { if (!bodyIsBaseFunc.Write(this, this, value)) { storedIsBaseFunc = value } }
    }
    private static let bodyIsInFlowExpr = BodyField<Expr, Bool>(
        { node, value => node.storedIsInFlowExpr = value }, index: 62, sema: SemaFlagAccess(SemaFlag.isInFlowExpr))
    private var storedIsInFlowExpr: Bool = false
    public mut prop isInFlowExpr: Bool {
        get() { return bodyIsInFlowExpr.Read(this, storedIsInFlowExpr) }
        set(value) { if (!bodyIsInFlowExpr.Write(this, this, value)) { storedIsInFlowExpr = value } }
    }
    public var hasSemi: Bool = false
    public var hasQuestSuffix: Bool = false

    public init() {
        super(ASTKind.EXPR)
    }

    public init(kind: ASTKind) {
        super(kind)
    }

    public open func GetTypeArgs(): ArrayList<Type> {
        return ArrayList<Type>(0)
    }

    public func IsReferenceExpr(): Bool {
        return astKind == ASTKind.REF_EXPR || astKind == ASTKind.MEMBER_ACCESS
    }
}

public enum FlowStatus {
    | NORMAL
    | OVER
    | UNDER
}

public enum SugarKind {
    | QUEST
    | IF_LET
    | WHILE_LET
    | FOR_IN_EXPR
    | IS
    | AS
    | TOKEN_CALL
    | NO_SUGAR
}

public class FloatLiteralValue {
    public var value: Float64 = 0.0
    public var flowStatus: FlowStatus = FlowStatus.NORMAL
    public init() {}
}

public class ConstNumValue {
    public var asInt: IntLiteral = IntLiteral()
    public var asFloat: FloatLiteralValue = FloatLiteralValue()
    public var asBoolean: Bool = true
    public init() {}
}

public class WildcardExpr <: Expr {
    public init() {
        super(ASTKind.WILDCARD_EXPR)
    }

    public init(begin: Position) {
        super(ASTKind.WILDCARD_EXPR)
        this.begin = begin
        end = begin + Len(TokenKind.WILDCARD)
    }
}

public class Block <: Expr {
    public var leftCurlPos: Position = INVALID_POSITION
    public let body: ArrayList<Node> = ArrayList<Node>(0)
    public var rightCurlPos: Position = INVALID_POSITION
    public var unsafePos: Position = INVALID_POSITION

    public init() {
        super(ASTKind.BLOCK)
    }

    public override func Children(): ArrayList<Node> {
        return body
    }

    public func GetLastExprOrDecl(): Option<Node> {
        if (body.isEmpty()) {
            return None
        }
        return body[body.size - 1]
    }

    public override func ToString(): String {
        var out = "{"
        for (node in body) {
            out += "\n" + node.ToString()
        }
        if (!body.isEmpty()) {
            out += "\n"
        }
        out += "}"
        return out
    }
}

public class IfExpr <: Expr {
    public var ifPos: Position = INVALID_POSITION
    public var leftParenPos: Position = INVALID_POSITION
    public var condExpr: Option<Expr> = None
    public var rightParenPos: Position = INVALID_POSITION
    public var thenBody: Option<Block> = None
    public var elsePos: Position = INVALID_POSITION
    public var elseBody: Option<Expr> = None
    public var isElseIf: Bool = false
    public var hasElse: Bool = false
    public var sugarKind: SugarKind = SugarKind.NO_SUGAR

    public init() {
        super(ASTKind.IF_EXPR)
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(cond) <- condExpr) { out.add(cond) }
        if (let Some(thenBlock) <- thenBody) { out.add(thenBlock) }
        if (let Some(elseExpr) <- elseBody) { out.add(elseExpr) }
        return out
    }

    public override func ToString(): String {
        CJC_NULLPTR_CHECK(condExpr)
        var out = "if (" + condExpr.getOrThrow().ToString() + ") "
        CJC_NULLPTR_CHECK(thenBody)
        out += thenBody.getOrThrow().ToString()
        if (let Some(value) <- elseBody) {
            out += " else " + value.ToString()
        }
        return out
    }
}

public class LetPatternDestructor <: Expr {
    public let patterns: ArrayList<Pattern> = ArrayList<Pattern>(0)
    public let orPos: ArrayList<Position> = ArrayList<Position>(0)
    public var backarrowPos: Position = INVALID_POSITION
    public var initializer: Option<Expr> = None

    public init() {
        super(ASTKind.LET_PATTERN_DESTRUCTOR)
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        for (pattern in patterns) { out.add(pattern) }
        if (let Some(expr) <- initializer) { out.add(expr) }
        return out
    }

    public override func ToString(): String {
        var out = "let "
        out += exprJoinPatterns(patterns, " | ")
        out += " <- "
        CJC_NULLPTR_CHECK(initializer)
        out += initializer.getOrThrow().ToString()
        return out
    }
}

public class TokenPart <: Expr {
    public let tokens: ArrayList<Token> = ArrayList<Token>(0)

    public init() {
        super(ASTKind.TOKEN_PART)
    }

    public init(tokens: Array<Token>) {
        super(ASTKind.TOKEN_PART)
        for (token in tokens) {
            this.tokens.add(token)
        }
        if (!this.tokens.isEmpty()) {
            begin = this.tokens[0].Begin()
            end = this.tokens[this.tokens.size - 1].End()
        }
    }

    public init(inputTokens: ArrayList<Token>) {
        super(ASTKind.TOKEN_PART)
        for (token in inputTokens) {
            tokens.add(token)
        }
        if (!tokens.isEmpty()) {
            begin = tokens[0].Begin()
            end = tokens[tokens.size - 1].End()
        }
    }

    public override func ToString(): String {
        var out = ""
        for (token in tokens) {
            out += token.Value()
        }
        return out
    }
}

public class QuoteExpr <: Expr {
    public var quotePos: Position = INVALID_POSITION
    public var leftParenPos: Position = INVALID_POSITION
    public var rightParenPos: Position = INVALID_POSITION
    public let exprs: ArrayList<Expr> = ArrayList<Expr>(0)

    public init() {
        super(ASTKind.QUOTE_EXPR)
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        for (expr in exprs) { out.add(expr) }
        return out
    }

    public override func ToString(): String {
        return "quote(" + exprJoinExprs(exprs, ", ") + ")"
    }
}

public class MatchCase <: Node {
    public let patterns: ArrayList<Pattern> = ArrayList<Pattern>(0)
    public let bitOrPosVector: ArrayList<Position> = ArrayList<Position>(0)
    public var patternGuard: Option<Expr> = None
    public var wherePos: Position = INVALID_POSITION
    public var arrowPos: Position = INVALID_POSITION
    public var exprOrDecls: Option<Block> = None

    public init() {
        super(ASTKind.MATCH_CASE)
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        for (pattern in patterns) { out.add(pattern) }
        if (let Some(guard) <- patternGuard) { out.add(guard) }
        if (let Some(block) <- exprOrDecls) { out.add(block) }
        return out
    }

    public func SetCtxExprForPatterns(ctxExpr: Expr): Unit {
        for (pattern in patterns) {
            pattern.ctxExpr = ctxExpr
        }
    }

    public override func ToString(): String {
        var out = "case " + exprJoinPatterns(patterns, " | ")
        if (let Some(guardExpr) <- patternGuard) {
            out += " where " + guardExpr.ToString()
        }
        CJC_NULLPTR_CHECK(exprOrDecls)
        out += " => " + exprOrDecls.getOrThrow().ToString()
        return out
    }
}

public class MatchCaseOther <: Node {
    public var matchExpr: Option<Expr> = None
    public var arrowPos: Position = INVALID_POSITION
    public var exprOrDecls: Option<Block> = None

    public init() {
        super(ASTKind.MATCH_CASE_OTHER)
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(expr) <- matchExpr) { out.add(expr) }
        if (let Some(block) <- exprOrDecls) { out.add(block) }
        return out
    }

    public override func ToString(): String {
        CJC_NULLPTR_CHECK(matchExpr)
        CJC_NULLPTR_CHECK(exprOrDecls)
        return "case " + matchExpr.getOrThrow().ToString() + " => " + exprOrDecls.getOrThrow().ToString()
    }
}

public class MatchExpr <: Expr {
    public var sugarKind: SugarKind = SugarKind.NO_SUGAR
    public var matchMode: Bool = false
    public var leftParenPos: Position = INVALID_POSITION
    public var selector: Option<Expr> = None
    public var rightParenPos: Position = INVALID_POSITION
    public var leftCurlPos: Position = INVALID_POSITION
    public let matchCases: ArrayList<MatchCase> = ArrayList<MatchCase>(0)
    public let matchCaseOthers: ArrayList<MatchCaseOther> = ArrayList<MatchCaseOther>(0)
    public var rightCurlPos: Position = INVALID_POSITION

    public init() {
        super(ASTKind.MATCH_EXPR)
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(sel) <- selector) { out.add(sel) }
        for (matchCase in matchCases) { out.add(matchCase) }
        for (matchCaseOther in matchCaseOthers) { out.add(matchCaseOther) }
        return out
    }

    public override func ToString(): String {
        CJC_NULLPTR_CHECK(selector)
        var out = "match (" + selector.getOrThrow().ToString() + ") {"
        for (matchCase in matchCases) {
            out += "\n" + matchCase.ToString()
        }
        for (matchCaseOther in matchCaseOthers) {
            out += "\n" + matchCaseOther.ToString()
        }
        if (!matchCases.isEmpty() || !matchCaseOthers.isEmpty()) {
            out += "\n"
        }
        out += "}"
        return out
    }
}

public class Handler {
    public var pos: Position = INVALID_POSITION
    public var commandPattern: Option<Pattern> = None
    public var block: Option<Block> = None
    public var desugaredLambda: Option<LambdaExpr> = None
    private static let nextBodyId = AtomicInt64(0)
    private let bodyId = nextBodyId.fetchAdd(1)
    private let bodyAllocation = if (IsParallelBodySemaActive()) { CurrentBodyAllocation() } else { 0 }
    private var storedCommandResultTy: Option<Ty> = None
    public mut prop commandResultTy: Option<Ty> {
        get() {
            if ((let Some(results) <- CurrentBodyResults()) &&
                (let Some(edit) <- results.handlerResults.get(bodyId))) { return edit.value }
            return storedCommandResultTy
        }
        set(value) {
            if ((let Some(results) <- CurrentBodyResults()) && bodyAllocation != results.allocation) {
                let owner = commandPattern ?? throw ForeignBodyWriteException()
                let offset = results.WriteOffset(owner)
                if (offset < 0) { throw ForeignBodyWriteException() }
                results.handlerResults[bodyId] = BodyReceiverEdit(offset, this, value)
                return
            }
            storedCommandResultTy = value
        }
    }
    public init() {}
}

public class TryExpr <: Expr {
    public var tryPos: Position = INVALID_POSITION
    public var lParen: Position = INVALID_POSITION
    public let resourceSpec: ArrayList<VarDecl> = ArrayList<VarDecl>(0)
    public let resourceSpecCommaPos: ArrayList<Position> = ArrayList<Position>(0)
    public var rParen: Position = INVALID_POSITION
    public var tryBlock: Option<Block> = None
    public let catchPosVector: ArrayList<Position> = ArrayList<Position>(0)
    public let catchLParenPosVector: ArrayList<Position> = ArrayList<Position>(0)
    public let catchRParenPosVector: ArrayList<Position> = ArrayList<Position>(0)
    public let catchBlocks: ArrayList<Block> = ArrayList<Block>(0)
    public let catchPatterns: ArrayList<Pattern> = ArrayList<Pattern>(0)
    public var finallyPos: Position = INVALID_POSITION
    public var finallyBlock: Option<Block> = None
    public let handlers: ArrayList<Handler> = ArrayList<Handler>(0)
    public var isIllegalResourceSpec: Bool = false
    public var isDesugaredFromTryWithResources: Bool = false
    public var isDesugaredFromSyncBlock: Bool = false
    public var tryLambda: Option<LambdaExpr> = None
    public var finallyLambda: Option<LambdaExpr> = None

    public init() {
        super(ASTKind.TRY_EXPR)
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        for (decl in resourceSpec) { out.add(decl) }
        if (let Some(block) <- tryBlock) { out.add(block) }
        for (pattern in catchPatterns) { out.add(pattern) }
        for (block in catchBlocks) { out.add(block) }
        if (let Some(block) <- finallyBlock) { out.add(block) }
        for (handler in handlers) {
            if (let Some(pattern) <- handler.commandPattern) { out.add(pattern) }
            if (let Some(block) <- handler.block) { out.add(block) }
        }
        return out
    }

    public override func ToString(): String {
        var out = "try "
        if (!resourceSpec.isEmpty()) {
            out += "(" + exprJoinVarDecls(resourceSpec, ", ") + ") "
        }
        CJC_NULLPTR_CHECK(tryBlock)
        out += tryBlock.getOrThrow().ToString()
        var catchIdx: Int64 = 0
        while (catchIdx < catchBlocks.size) {
            out += " catch("
            if (catchIdx < catchPatterns.size) {
                out += catchPatterns[catchIdx].ToString()
            }
            out += ") " + catchBlocks[catchIdx].ToString()
            catchIdx++
        }
        for (handler in handlers) {
            out += " handle("
            if (let Some(commandPattern) <- handler.commandPattern) {
                out += commandPattern.ToString()
            }
            out += ") "
            if (let Some(block) <- handler.block) {
                out += block.ToString()
            }
        }
        if (let Some(block) <- finallyBlock) {
            out += " finally " + block.ToString()
        }
        return out
    }
}

public class ExclaveExpr <: Expr {
    public var body: Option<Block> = None
    public init() { super(ASTKind.EXCLAVE_EXPR) }
    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(block) <- body) { out.add(block) }
        return out
    }
    public override func ToString(): String { return "exclave " + body.getOrThrow().ToString() }
}

public class ThrowExpr <: Expr {
    public var throwPos: Position = INVALID_POSITION
    public var expr: Option<Expr> = None
    public init() { super(ASTKind.THROW_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(child) <- expr) { out.add(child) }
        return out
    }

    public override func ToString(): String {
        CJC_NULLPTR_CHECK(expr)
        return "throw " + expr.getOrThrow().ToString()
    }
}

public class PerformExpr <: Expr {
    public var performPos: Position = INVALID_POSITION
    public var expr: Option<Expr> = None
    public init() { super(ASTKind.PERFORM_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(child) <- expr) { out.add(child) }
        return out
    }

    public override func ToString(): String {
        CJC_NULLPTR_CHECK(expr)
        return "perform " + expr.getOrThrow().ToString()
    }
}

public class ResumeExpr <: Expr {
    public var resumePos: Position = INVALID_POSITION
    public var withPos: Position = INVALID_POSITION
    public var withExpr: Option<Expr> = None
    public var throwingPos: Position = INVALID_POSITION
    public var throwingExpr: Option<Expr> = None
    private static let bodyEnclosing = BodyField<ResumeExpr, Option<Handler>>(
        { node, value => node.storedEnclosing = value }, index: 20)
    private var storedEnclosing: Option<Handler> = None
    public mut prop enclosing: Option<Handler> {
        get() { return bodyEnclosing.Read(this, storedEnclosing) }
        set(value) { if (!bodyEnclosing.Write(this, this, value)) { storedEnclosing = value } }
    }
    public init() { super(ASTKind.RESUME_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(expr) <- withExpr) { out.add(expr) }
        if (let Some(expr) <- throwingExpr) { out.add(expr) }
        return out
    }

    public override func ToString(): String {
        var out = "resume"
        if (let Some(value) <- withExpr) {
            out += " with " + value.ToString()
        }
        if (let Some(value) <- throwingExpr) {
            out += " throwing " + value.ToString()
        }
        return out
    }
}

public class ReturnExpr <: Expr {
    public var returnPos: Position = INVALID_POSITION
    public var expr: Option<Expr> = None
    private static let bodyRefFuncBody = BodyField<ReturnExpr, Option<FuncBody>>(
        { node, value => node.storedRefFuncBody = value }, index: 21)
    private var storedRefFuncBody: Option<FuncBody> = None
    public mut prop refFuncBody: Option<FuncBody> {
        get() { return bodyRefFuncBody.Read(this, storedRefFuncBody) }
        set(value) { if (!bodyRefFuncBody.Write(this, this, value)) { storedRefFuncBody = value } }
    }
    public init() { super(ASTKind.RETURN_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(child) <- expr) { out.add(child) }
        return out
    }

    public override func ToString(): String {
        if (let Some(value) <- expr) {
            return "return " + value.ToString()
        }
        return "return"
    }
}

public class JumpExpr <: Expr {
    private static let bodyRefLoop = BodyField<JumpExpr, Option<Expr>>(
        { node, value => node.storedRefLoop = value }, index: 22)
    private var storedRefLoop: Option<Expr> = None
    public mut prop refLoop: Option<Expr> {
        get() { return bodyRefLoop.Read(this, storedRefLoop) }
        set(value) { if (!bodyRefLoop.Write(this, this, value)) { storedRefLoop = value } }
    }
    public var isBreak: Bool = false
    public init() { super(ASTKind.JUMP_EXPR) }

    public init(token: Token) {
        super(ASTKind.JUMP_EXPR)
        isBreak = token.kind == TokenKind.BREAK
        begin = token.Begin()
        end = token.End()
    }

    public override func ToString(): String {
        return if (isBreak) { "break" } else { "continue" }
    }
}

public class ForInExpr <: Expr {
    public var leftParenPos: Position = INVALID_POSITION
    public var pattern: Option<Pattern> = None
    public var patternInDesugarExpr: Option<Pattern> = None
    public var inPos: Position = INVALID_POSITION
    public var inExpression: Option<Expr> = None
    public var rightParenPos: Position = INVALID_POSITION
    public var wherePos: Position = INVALID_POSITION
    public var patternGuard: Option<Expr> = None
    public var body: Option<Block> = None
    public var forInKind: ForInKind = ForInKind.FORIN_INVALID
    public init() { super(ASTKind.FOR_IN_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(pat) <- pattern) { out.add(pat) }
        if (let Some(expr) <- inExpression) { out.add(expr) }
        if (let Some(guard) <- patternGuard) { out.add(guard) }
        if (let Some(block) <- body) { out.add(block) }
        return out
    }

    public override func ToString(): String {
        CJC_NULLPTR_CHECK(pattern)
        CJC_NULLPTR_CHECK(inExpression)
        var out = "for (" + pattern.getOrThrow().ToString() + " in " + inExpression.getOrThrow().ToString()
        if (let Some(value) <- patternGuard) {
            out += " where " + value.ToString()
        }
        out += ") "
        CJC_NULLPTR_CHECK(body)
        out += body.getOrThrow().ToString()
        return out
    }
}

public class WhileExpr <: Expr {
    public var whilePos: Position = INVALID_POSITION
    public var leftParenPos: Position = INVALID_POSITION
    public var condExpr: Option<Expr> = None
    public var rightParenPos: Position = INVALID_POSITION
    public var body: Option<Block> = None
    public var sugarKind: SugarKind = SugarKind.NO_SUGAR
    public init() { super(ASTKind.WHILE_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(cond) <- condExpr) { out.add(cond) }
        if (let Some(block) <- body) { out.add(block) }
        return out
    }

    public override func ToString(): String {
        CJC_NULLPTR_CHECK(condExpr)
        CJC_NULLPTR_CHECK(body)
        return "while (" + condExpr.getOrThrow().ToString() + ") " + body.getOrThrow().ToString()
    }
}

public class DoWhileExpr <: Expr {
    public var doPos: Position = INVALID_POSITION
    public var body: Option<Block> = None
    public var whilePos: Position = INVALID_POSITION
    public var leftParenPos: Position = INVALID_POSITION
    public var condExpr: Option<Expr> = None
    public var rightParenPos: Position = INVALID_POSITION
    public init() { super(ASTKind.DO_WHILE_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(block) <- body) { out.add(block) }
        if (let Some(cond) <- condExpr) { out.add(cond) }
        return out
    }

    public override func ToString(): String {
        CJC_NULLPTR_CHECK(body)
        CJC_NULLPTR_CHECK(condExpr)
        return "do " + body.getOrThrow().ToString() + " while (" + condExpr.getOrThrow().ToString() + ")"
    }
}

public open class OverloadableExpr <: Expr {
    private static let bodyOp = BodyField<OverloadableExpr, TokenKind>(
        { node, value => node.storedOp = value }, index: 23)
    private var storedOp: TokenKind = TokenKind.ILLEGAL
    public mut prop op: TokenKind {
        get() { return bodyOp.Read(this, storedOp) }
        set(value) { if (!bodyOp.Write(this, this, value)) { storedOp = value } }
    }
    public init(kind: ASTKind) { super(kind) }
}

public class AssignExpr <: OverloadableExpr {
    private static let bodyLeftValue = BodyField<AssignExpr, Option<Expr>>(
        { node, value => node.storedLeftValue = value }, index: 24)
    private var storedLeftValue: Option<Expr> = None
    public mut prop leftValue: Option<Expr> {
        get() { return bodyLeftValue.Read(this, storedLeftValue) }
        set(value) { if (!bodyLeftValue.Write(this, this, value)) { storedLeftValue = value } }
    }
    public var assignPos: Position = INVALID_POSITION
    private static let bodyRightExpr = BodyField<AssignExpr, Option<Expr>>(
        { node, value => node.storedRightExpr = value }, index: 25)
    private var storedRightExpr: Option<Expr> = None
    public mut prop rightExpr: Option<Expr> {
        get() { return bodyRightExpr.Read(this, storedRightExpr) }
        set(value) { if (!bodyRightExpr.Write(this, this, value)) { storedRightExpr = value } }
    }
    public var isCompound: Bool = false
    public init() { super(ASTKind.ASSIGN_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(left) <- leftValue) { out.add(left) }
        if (let Some(right) <- rightExpr) { out.add(right) }
        return out
    }

    public override func Clear(): Unit {
        RecoverToAssignExpr(this)
        super.Clear()
    }
}

public class IncOrDecExpr <: OverloadableExpr {
    public var operatorPos: Position = INVALID_POSITION
    public var expr: Option<Expr> = None
    public init() { super(ASTKind.INC_OR_DEC_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(child) <- expr) { out.add(child) }
        return out
    }
}

public class UnaryExpr <: OverloadableExpr {
    public var expr: Option<Expr> = None
    public var operatorPos: Position = INVALID_POSITION
    public init() { super(ASTKind.UNARY_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(child) <- expr) { out.add(child) }
        return out
    }

    public override func Clear(): Unit {
        RecoverToUnaryExpr(this)
        super.Clear()
        if (let Some(value) <- expr) {
            value.Clear()
        }
    }
}

public class BinaryExpr <: OverloadableExpr {
    public var leftExpr: Option<Expr> = None
    public var rightExpr: Option<Expr> = None
    public var operatorPos: Position = INVALID_POSITION
    public init() { super(ASTKind.BINARY_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(left) <- leftExpr) { out.add(left) }
        if (let Some(right) <- rightExpr) { out.add(right) }
        return out
    }

    public func ClearForOperandCheck(): Unit {
        RecoverToBinaryExpr(this)
        super.Clear()
    }

    public override func Clear(): Unit {
        ClearForOperandCheck()
        if (let Some(left) <- leftExpr) {
            left.Clear()
        }
        if (let Some(right) <- rightExpr) {
            right.Clear()
        }
    }
}

public class IsExpr <: Expr {
    public var leftExpr: Option<Expr> = None
    public var isType: Option<Type> = None
    public var isPos: Position = INVALID_POSITION
    public init() { super(ASTKind.IS_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(left) <- leftExpr) { out.add(left) }
        if (let Some(ty) <- isType) { out.add(ty) }
        return out
    }

    public override func ToString(): String {
        CJC_ASSERT(leftExpr.isSome())
        CJC_ASSERT(isType.isSome())
        return leftExpr.getOrThrow().ToString() + " is " + isType.getOrThrow().ToString()
    }
}

public class AsExpr <: Expr {
    public var leftExpr: Option<Expr> = None
    public var asType: Option<Type> = None
    public var asPos: Position = INVALID_POSITION
    public init() { super(ASTKind.AS_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(left) <- leftExpr) { out.add(left) }
        if (let Some(ty) <- asType) { out.add(ty) }
        return out
    }

    public override func ToString(): String {
        CJC_ASSERT(leftExpr.isSome())
        CJC_ASSERT(asType.isSome())
        return leftExpr.getOrThrow().ToString() + " as " + asType.getOrThrow().ToString()
    }
}

public class RangeExpr <: Expr {
    public var startExpr: Option<Expr> = None
    public var rangePos: Position = INVALID_POSITION
    public var stopExpr: Option<Expr> = None
    public var colonPos: Position = INVALID_POSITION
    public var stepExpr: Option<Expr> = None
    public var decl: Option<StructDecl> = None
    public var isClosed: Bool = true
    public init() { super(ASTKind.RANGE_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(start) <- startExpr) { out.add(start) }
        if (let Some(stop) <- stopExpr) { out.add(stop) }
        if (let Some(step) <- stepExpr) { out.add(step) }
        return out
    }
}

public class SubscriptExpr <: OverloadableExpr {
    public var baseExpr: Option<Expr> = None
    public var leftParenPos: Position = INVALID_POSITION
    public let indexExprs: ArrayList<Expr> = ArrayList<Expr>(0)
    public let commaPos: ArrayList<Position> = ArrayList<Position>(0)
    public var rightParenPos: Position = INVALID_POSITION
    private static let bodyIsTupleAccess = BodyField<SubscriptExpr, Bool>(
        { node, value => node.storedIsTupleAccess = value }, index: 26, sema: SemaFlagAccess(SemaFlag.isTupleAccess))
    private var storedIsTupleAccess: Bool = false
    func SetStoredIsTupleAccess(value: Bool): Unit { storedIsTupleAccess = value }
    public mut prop isTupleAccess: Bool {
        get() { return bodyIsTupleAccess.Read(this, storedIsTupleAccess) }
        set(value) { if (!bodyIsTupleAccess.Write(this, this, value)) { storedIsTupleAccess = value } }
    }

    public init() {
        super(ASTKind.SUBSCRIPT_EXPR)
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(base) <- baseExpr) { out.add(base) }
        for (expr in indexExprs) { out.add(expr) }
        return out
    }

    public func IsVArrayAccess(): Bool {
        if (let Some(base) <- baseExpr) {
            return base.TyKind() == TypeKind.TYPE_VARRAY
        }
        return false
    }

    public override func Clear(): Unit {
        RecoverToSubscriptExpr(this)
        if (let Some(base) <- baseExpr) {
            base.Clear()
        }
        for (indexExpr in indexExprs) {
            indexExpr.Clear()
        }
        // Comma positions belong to the parsed index list across retries.
        super.Clear()
    }
}

public class InterpolationExpr <: Expr {
    public var rawString: String = ""
    public var dollarPos: Position = INVALID_POSITION
    public var block: Option<Block> = None
    public init() { super(ASTKind.INTERPOLATION_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(value) <- block) { out.add(value) }
        return out
    }

    public override func ToString(): String {
        return rawString
    }
}

public class StrInterpolationExpr <: Expr {
    public var rawString: String = ""
    public let strParts: ArrayList<StringPart> = ArrayList<StringPart>(0)
    public let strPartExprs: ArrayList<Expr> = ArrayList<Expr>(0)
    public init() { super(ASTKind.STR_INTERPOLATION_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        for (expr in strPartExprs) { out.add(expr) }
        return out
    }

    public override func ToString(): String {
        return rawString
    }
}

public enum LitConstKind {
    | INTEGER
    | RUNE_BYTE
    | FLOAT
    | RUNE
    | STRING
    | JSTRING
    | BOOL
    | UNIT
    | NONE
}

public func LitConstKindIndex(kind: LitConstKind): Int64 {
    return match (kind) {
        case LitConstKind.INTEGER => 0
        case LitConstKind.RUNE_BYTE => 1
        case LitConstKind.FLOAT => 2
        case LitConstKind.RUNE => 3
        case LitConstKind.STRING => 4
        case LitConstKind.JSTRING => 5
        case LitConstKind.BOOL => 6
        case LitConstKind.UNIT => 7
        case LitConstKind.NONE => 8
    }
}

extend LitConstKind <: Equatable<LitConstKind> {
    public operator func ==(right: LitConstKind): Bool {
        return LitConstKindIndex(this) == LitConstKindIndex(right)
    }

    public operator func !=(right: LitConstKind): Bool {
        return !(this == right)
    }
}

public class LitConstExpr <: Expr {
    private static let bodyRef = BodyField<LitConstExpr, Option<RefType>>(
        { node, value => node.storedRef = value }, index: 27)
    private var storedRef: Option<RefType> = None
    public mut prop ref: Option<RefType> {
        get() { return bodyRef.Read(this, storedRef) }
        set(value) { if (!bodyRef.Write(this, this, value)) { storedRef = value } }
    }
    public var rawString: String = ""
    public var siExpr: Option<StrInterpolationExpr> = None
    public var stringValue: String = ""
    public let codepoint: ArrayList<UInt32> = ArrayList<UInt32>(0)
    public var kind: LitConstKind = LitConstKind.NONE
    public var stringKind: StringKind = StringKind.NORMAL
    public var isSingleQuote: Bool = false
    public var delimiterNum: UInt64 = 1

    public init() {
        super(ASTKind.LIT_CONST_EXPR)
    }

    public init(kind: LitConstKind, str: String) {
        super(ASTKind.LIT_CONST_EXPR)
        this.kind = kind
        stringValue = str
    }

    public init(kind: LitConstKind, token: Token) {
        super(ASTKind.LIT_CONST_EXPR)
        this.kind = kind
        stringValue = token.Value()
        rawString = token.Value()
        begin = token.Begin()
        end = token.End()
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(expr) <- siExpr) { out.add(expr) }
        return out
    }

    public func LitKindToString(): String {
        return match (kind) {
            case LitConstKind.INTEGER => "Integer"
            case LitConstKind.RUNE_BYTE => "RuneByte"
            case LitConstKind.FLOAT => "Float"
            case LitConstKind.RUNE => "Rune"
            case LitConstKind.STRING => "String"
            case LitConstKind.JSTRING => "JString"
            case LitConstKind.BOOL => "Bool"
            case LitConstKind.UNIT => "Unit"
            case LitConstKind.NONE => "None"
        }
    }

    public override func ToString(): String {
        return if (kind == LitConstKind.STRING) { "\"" + stringValue + "\"" } else { stringValue }
    }

    public func GetNumLitTypeKind(): TypeKind {
        var suffixWidth: Int64 = 0
        if (kind == LitConstKind.RUNE_BYTE) {
            return TypeKind.TYPE_UINT8
        }
        if (kind == LitConstKind.INTEGER) {
            var suffixStart = stringValue.size
            var idx: Int64 = 0
            while (idx < stringValue.size) {
                let c = stringValue[idx]
                if (c == b'i' || c == b'u') {
                    suffixStart = idx
                    break
                }
                idx++
            }
            let suffix = stringValue[suffixStart..]
            if (suffix.isEmpty()) {
                return TypeKind.TYPE_IDEAL_INT
            } else {
                if (let Some(suffixWid) <- Stoi(suffix[1..])) {
                    suffixWidth = suffixWid
                } else {
                    return TypeKind.TYPE_INVALID
                }
                var suffixWidthValue = suffixWidth
                var powerBase2: Int64 = 0
                while (suffixWidthValue != 0 && suffixWidthValue % 2 == 0) {
                    powerBase2++
                    suffixWidthValue /= 2
                }
                let signedness = suffix[0]
                if (signedness == b'i' || signedness == b'u') {
                    let leastPowerBase2: Int64 = 3
                    let tk = if (signedness == b'i') { TypeKind.TYPE_INT8 } else { TypeKind.TYPE_UINT8 }
                    let typeKindIndex = powerBase2 - leastPowerBase2 + TypeKindIndex(tk)
                    return match (typeKindIndex) {
                        case 2 => TypeKind.TYPE_INT8
                        case 3 => TypeKind.TYPE_INT16
                        case 4 => TypeKind.TYPE_INT32
                        case 5 => TypeKind.TYPE_INT64
                        case 6 => TypeKind.TYPE_INT_NATIVE
                        case 8 => TypeKind.TYPE_UINT8
                        case 9 => TypeKind.TYPE_UINT16
                        case 10 => TypeKind.TYPE_UINT32
                        case 11 => TypeKind.TYPE_UINT64
                        case 12 => TypeKind.TYPE_UINT_NATIVE
                        case _ => TypeKind.TYPE_INVALID
                    }
                } else {
                    return TypeKind.TYPE_INVALID
                }
            }
        }
        if (kind == LitConstKind.FLOAT) {
            let isNegative = !stringValue.isEmpty() && stringValue[0] == b'-'
            let prefixStart: Int64 = if (isNegative) { 1 } else { 0 }
            let prefixEnd = if (stringValue.size < prefixStart + 2) { stringValue.size } else { prefixStart + 2 }
            let prefix = stringValue[prefixStart..prefixEnd]
            if (prefix == "0x" || prefix == "0X") {
                return TypeKind.TYPE_IDEAL_FLOAT
            }
            var suffixStart = stringValue.size
            var idx: Int64 = 0
            while (idx < stringValue.size) {
                if (stringValue[idx] == b'f') {
                    suffixStart = idx
                    break
                }
                idx++
            }
            let suffix = stringValue[suffixStart..]
            if (suffix.isEmpty()) {
                return TypeKind.TYPE_IDEAL_FLOAT
            } else {
                if (let Some(suffixWid) <- Stoi(suffix[1..])) {
                    suffixWidth = suffixWid
                } else {
                    return TypeKind.TYPE_INVALID
                }
                var suffixWidthValue = suffixWidth
                var powerBase2: Int64 = 0
                while (suffixWidthValue != 0 && suffixWidthValue % 2 == 0) {
                    powerBase2++
                    suffixWidthValue /= 2
                }
                let leastPowerBase2: Int64 = 4
                let typeKindIndex = powerBase2 - leastPowerBase2 + TypeKindIndex(TypeKind.TYPE_FLOAT16)
                return match (typeKindIndex) {
                    case 13 => TypeKind.TYPE_FLOAT16
                    case 14 => TypeKind.TYPE_FLOAT32
                    case 15 => TypeKind.TYPE_FLOAT64
                    case 16 => TypeKind.TYPE_IDEAL_FLOAT
                    case _ => TypeKind.TYPE_INVALID
                }
            }
        }
        return TypeKind.TYPE_INVALID
    }
}

public class FuncArg <: Node {
    private static let bodyCheckedMode = BodyField<FuncArg, Option<ASTMode>>(
        { node, value => node.storedCheckedMode = value }, index: 28)
    private var storedCheckedMode: Option<ASTMode> = None
    public mut prop checkedMode: Option<ASTMode> {
        get() { return bodyCheckedMode.Read(this, storedCheckedMode) }
        set(value) { if (!bodyCheckedMode.Write(this, this, value)) { storedCheckedMode = value } }
    }
    public var name: SrcIdentifier = SrcIdentifier()
    public var colonPos: Position = INVALID_POSITION
    private static let bodyExpr = BodyField<FuncArg, Option<Expr>>(
        { node, value => node.storedExpr = value }, index: 29)
    private var storedExpr: Option<Expr> = None
    public mut prop expr: Option<Expr> {
        get() { return bodyExpr.Read(this, storedExpr) }
        set(value) { if (!bodyExpr.Write(this, this, value)) { storedExpr = value } }
    }
    public var commaPos: Position = INVALID_POSITION
    public var withInout: Bool = false
    public var inoutPos: Position = INVALID_POSITION

    public init() {
        super(ASTKind.FUNC_ARG)
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(child) <- expr) { out.add(child) }
        return out
    }

    public override func Clear(): Unit {
        super.Clear()
        if (let Some(value) <- expr) {
            value.Clear()
        }
        checkedMode = None
        DisableAttr(Attribute.HAS_INITIAL)
    }

    public override func ToString(): String {
        if (!name.Empty()) {
            if (let Some(value) <- expr) {
                let inoutText = if (withInout) { "inout " } else { "" }
                return name.Val() + ": " + inoutText + value.ToString()
            }
            return name.Val() + ":"
        }
        if (let Some(value) <- expr) {
            let inoutText = if (withInout) { "inout " } else { "" }
            return inoutText + value.ToString()
        }
        return ""
    }
}

public enum CallKind {
    | CALL_INVALID
    | CALL_DECLARED_FUNCTION
    | CALL_OBJECT_CREATION
    | CALL_FUNCTION_PTR
    | CALL_STRUCT_CREATION
    | CALL_SUPER_FUNCTION
    | CALL_VARIADIC_FUNCTION
    | CALL_ANNOTATION
    | CALL_BUILTIN_FUNCTION
    | CALL_INTRINSIC_FUNCTION
}

private func CallKindIndex(kind: CallKind): Int64 {
    return match (kind) {
        case CallKind.CALL_INVALID => 0
        case CallKind.CALL_DECLARED_FUNCTION => 1
        case CallKind.CALL_OBJECT_CREATION => 2
        case CallKind.CALL_FUNCTION_PTR => 3
        case CallKind.CALL_STRUCT_CREATION => 4
        case CallKind.CALL_SUPER_FUNCTION => 5
        case CallKind.CALL_VARIADIC_FUNCTION => 6
        case CallKind.CALL_ANNOTATION => 7
        case CallKind.CALL_BUILTIN_FUNCTION => 8
        case CallKind.CALL_INTRINSIC_FUNCTION => 9
    }
}

extend CallKind <: Equatable<CallKind> {
    public operator func ==(right: CallKind): Bool {
        return CallKindIndex(this) == CallKindIndex(right)
    }

    public operator func !=(right: CallKind): Bool {
        return !(this == right)
    }
}

public class CallExpr <: Expr {
    private static let bodyBaseFunc = BodyField<CallExpr, Option<Expr>>(
        { node, value => node.storedBaseFunc = value }, index: 30)
    private var storedBaseFunc: Option<Expr> = None
    public mut prop baseFunc: Option<Expr> {
        get() { return bodyBaseFunc.Read(this, storedBaseFunc) }
        set(value) { if (!bodyBaseFunc.Write(this, this, value)) { storedBaseFunc = value } }
    }
    public var leftParenPos: Position = INVALID_POSITION
    public let args: ArrayList<FuncArg> = ArrayList<FuncArg>(0)
    public var rightParenPos: Position = INVALID_POSITION
    public var modal: Option<ASTModalInfo> = None
    private static let bodyResolvedFunction = BodyTypedField<Option<FuncDecl>>(bodyResolvedFunctionBit,
        { edits => edits.resolvedFunction }, same: SameBodyReference<FuncDecl>)
    private var storedResolvedFunction: Option<FuncDecl> = None
    public mut prop resolvedFunction: Option<FuncDecl> {
        get() {
            if (let Some(table) <- semaStorage) {
                if (table.CanRead(this) && (let Some(info) <- table.GetCallInfo(this))) { return info.resolvedFunction }
                return storedResolvedFunction
            }
            return bodyResolvedFunction.Read(this, storedResolvedFunction)
        }
        set(value) {
            if (let Some(table) <- semaStorage) {
                table.CheckWrite(this)
                table.SetCallInfo(this, CallResolution(value, callKind))
            } else if (!bodyResolvedFunction.Write(this, storedResolvedFunction, value)) { storedResolvedFunction = value }
        }
    }
    private static let bodyCallKind = BodyTypedField<CallKind>(bodyCallKindBit,
        { edits => edits.callKind }, same: { left, right => left == right })
    private var storedCallKind: CallKind = CallKind.CALL_INVALID
    public mut prop callKind: CallKind {
        get() {
            if (let Some(table) <- semaStorage) {
                if (table.CanRead(this) && (let Some(info) <- table.GetCallInfo(this))) { return info.callKind }
                return storedCallKind
            }
            return bodyCallKind.Read(this, storedCallKind)
        }
        set(value) {
            if (let Some(table) <- semaStorage) {
                table.CheckWrite(this)
                table.SetCallInfo(this, CallResolution(resolvedFunction, value))
            } else if (!bodyCallKind.Write(this, storedCallKind, value)) { storedCallKind = value }
        }
    }
    func ApplyCallBodyFields(row: BodyNodeEdit, edits: BodyTypedEdits): Unit {
        if (row.Has(bodyResolvedFunctionBit)) { storedResolvedFunction = edits.resolvedFunction[row.offset] }
        if (row.Has(bodyCallKindBit)) { storedCallKind = edits.callKind[row.offset] }
    }
    func SetStoredCallInfo(info: CallResolution): Unit {
        storedResolvedFunction = info.resolvedFunction
        storedCallKind = info.callKind
    }

    private static let bodyDesugarArgs = BodyField<CallExpr, Option<ArrayList<Option<FuncArg>>>>(
        { node, value => node.storedDesugarArgs = value }, index: 31)
    private var storedDesugarArgs: Option<ArrayList<Option<FuncArg>>> = None
    public mut prop desugarArgs: Option<ArrayList<Option<FuncArg>>> {
        get() { return bodyDesugarArgs.Read(this, storedDesugarArgs) }
        set(value) { if (!bodyDesugarArgs.Write(this, this, value)) { storedDesugarArgs = value } }
    }
    private static let bodyDefaultArgs = BodyField<CallExpr, Option<ArrayList<FuncArg>>>(
        { node, value, cleared =>
            synchronized(node.LazyFieldLock()) {
                node.storedDefaultArgs = ApplyBodyList(node.storedDefaultArgs, value, cleared)
            }
        }, index: 32)
    private var storedDefaultArgs: Option<ArrayList<FuncArg>> = None
    public prop defaultArgs: ArrayList<FuncArg> {
        get() {
            if ((let Some(results) <- CurrentBodyResults()) &&
                (let Some(value) <- bodyDefaultArgs.Edit(results, this, this,
                    { => synchronized(LazyFieldLock()) { CopyBodyList(storedDefaultArgs) } },
                    EnsureBodyList<FuncArg>))) { return value.getOrThrow() }
            if (let Some(value) <- storedDefaultArgs) {
                return value
            }
            return synchronized(LazyFieldLock()) {
                if (let Some(value) <- storedDefaultArgs) {
                    value
                } else {
                    let value = ArrayList<FuncArg>(0)
                    storedDefaultArgs = Some(value)
                    value
                }
            }
        }
    }

    public func HasDefaultArgs(): Bool { GetDefaultArgsOrNone().isSome() }

    public func HasNonEmptyDefaultArgs(): Bool {
        if (let Some(value) <- GetDefaultArgsOrNone()) {
            return !value.isEmpty()
        }
        return false
    }

    public func GetDefaultArgsOrNone(): Option<ArrayList<FuncArg>> {
        if ((let Some(results) <- CurrentBodyResults()) &&
            (let Some(value) <- bodyDefaultArgs.Find(results, this))) { return value }
        return storedDefaultArgs
    }

    public func ClearDefaultArgs(): Unit {
        if ((let Some(results) <- CurrentBodyResults()) &&
            bodyDefaultArgs.Clear(results, this, this, None, ClearBodyList<FuncArg>)) { return }
        if (!IsParallelBodySemaActive()) {
            ClearBodyList(storedDefaultArgs)
            storedDefaultArgs = None
            return
        }
        synchronized(LazyFieldLock()) {
            ClearBodyList(storedDefaultArgs)
            storedDefaultArgs = None
        }
    }

    private static let bodyNeedCheckToTokens = BodyField<CallExpr, Bool>(
        { node, value => node.storedNeedCheckToTokens = value })
    private var storedNeedCheckToTokens: Bool = false
    public mut prop needCheckToTokens: Bool {
        get() { return bodyNeedCheckToTokens.Read(this, storedNeedCheckToTokens) }
        set(value) { if (!bodyNeedCheckToTokens.Write(this, this, value)) { storedNeedCheckToTokens = value } }
    }
    private static let bodySugarKind = BodyField<CallExpr, SugarKind>(
        { node, value => node.storedSugarKind = value })
    private var storedSugarKind: SugarKind = SugarKind.NO_SUGAR
    public mut prop sugarKind: SugarKind {
        get() { return bodySugarKind.Read(this, storedSugarKind) }
        set(value) { if (!bodySugarKind.Write(this, this, value)) { storedSugarKind = value } }
    }

    public init() {
        super(ASTKind.CALL_EXPR)
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(base) <- baseFunc) { out.add(base) }
        for (arg in args) { out.add(arg) }
        return out
    }

    public override func Clear(): Unit {
        RecoverToCallExpr(this)
        super.Clear()
        if (let Some(base) <- baseFunc) {
            base.Clear()
        }
        callKind = CallKind.CALL_INVALID
        resolvedFunction = None
    }

    public override func ToString(): String {
        let parts = ArrayList<String>(0)
        for (arg in args) {
            parts.add(arg.ToString())
        }
        let base = if (let Some(value) <- baseFunc) { value.ToString() } else { "" }
        return base + "(" + JoinStrings(parts, ", ") + ")"
    }
}

public open class NameReferenceExpr <: Expr {
    public var leftAnglePos: Position = INVALID_POSITION
    private static let bodyTypeArguments = BodyField<NameReferenceExpr, Option<ArrayList<Type>>>(
        { node, value, cleared =>
            synchronized(node.LazyFieldLock()) {
                node.storedTypeArguments = ApplyBodyList(node.storedTypeArguments, value, cleared)
            }
        }, index: 33)
    private var storedTypeArguments: Option<ArrayList<Type>> = None
    public prop typeArguments: ArrayList<Type> {
        get() {
            if ((let Some(results) <- CurrentBodyResults()) &&
                (let Some(value) <- bodyTypeArguments.Edit(results, this, this,
                    { => synchronized(LazyFieldLock()) { CopyBodyList(storedTypeArguments) } },
                    EnsureBodyList<Type>))) { return value.getOrThrow() }
            if (let Some(value) <- storedTypeArguments) {
                return value
            }
            return synchronized(LazyFieldLock()) {
                if (let Some(value) <- storedTypeArguments) {
                    value
                } else {
                    let value = ArrayList<Type>(0)
                    storedTypeArguments = Some(value)
                    value
                }
            }
        }
    }

    public func HasTypeArguments(): Bool { GetTypeArgumentsOrNone().isSome() }

    public func HasNonEmptyTypeArguments(): Bool {
        if (let Some(value) <- GetTypeArgumentsOrNone()) {
            return !value.isEmpty()
        }
        return false
    }

    public func GetTypeArgumentsOrNone(): Option<ArrayList<Type>> {
        if ((let Some(results) <- CurrentBodyResults()) &&
            (let Some(value) <- bodyTypeArguments.Find(results, this))) { return value }
        return storedTypeArguments
    }

    public func ClearTypeArguments(): Unit {
        if ((let Some(results) <- CurrentBodyResults()) &&
            bodyTypeArguments.Clear(results, this, this, None, ClearBodyList<Type>)) { return }
        if (!IsParallelBodySemaActive()) {
            ClearBodyList(storedTypeArguments)
            storedTypeArguments = None
            return
        }
        synchronized(LazyFieldLock()) {
            ClearBodyList(storedTypeArguments)
            storedTypeArguments = None
        }
    }

    public var rightAnglePos: Position = INVALID_POSITION
    private static let bodyInstantiationTypes = BodyTypedField<Option<ArrayList<Ty>>>(bodyInstantiationTypesBit, { edits => edits.instantiationTypes })
    private var storedInstantiationTypes: Option<ArrayList<Ty>> = None
    private func EditNameRef(table: PackageSemaTable): NameRefResolution {
        table.CheckWrite(this)
        if (let Some(info) <- table.GetNameRefInfo(this)) { return info }
        let types = SemaLazyValue(storedInstantiationTypes, LazyFieldLock())
        return NameRefResolution(types, (storedCallOrPattern, storedMatchedParentTy, storedAliasTarget))
    }

    public prop instantiationTypes: ArrayList<Ty> {
        get() {
            if (let Some(table) <- semaStorage) {
                if (!(table.IsBodyPhaseActive() || IsBodySemaWorker())) {
                    if (let Some(info) <- table.GetNameRefInfo(this)) { return info.EnsureInstantiationTypes() }
                } else {
                    let info = EditNameRef(table)
                    let types = if (let Some(existing) <- info.GetStoredInstantiationTypes(table)) {
                        if (info.typesEdited) { return existing }
                        table.RememberTypeList(this, existing)
                        ArrayList<Ty>(existing.toArray())
                    } else {
                        ArrayList<Ty>(0)
                    }
                    table.SetNameRefInfo(this, info.WithTypes(Some(types)))
                    return types
                }
            } else if (let Some(results) <- CurrentBodyResults()) {
                let offset = results.WriteOffset(this)
                if (offset >= 0) {
                    let edited = results.typed.instantiationTypes.get(Int32(offset))
                    if ((let Some(value) <- edited) && (let Some(list) <- value)) { return list }
                    let list = if (edited.isSome()) {
                        ArrayList<Ty>(0)
                    } else {
                        synchronized(LazyFieldLock()) { CopyBodyList(storedInstantiationTypes).getOrThrow() }
                    }
                    bodyInstantiationTypes.SetAt(results, this, offset, Some(list))
                    return list
                }
            }
            if (let Some(value) <- storedInstantiationTypes) {
                return value
            }
            return synchronized(LazyFieldLock()) {
                if (let Some(value) <- storedInstantiationTypes) {
                    value
                } else {
                    let value = ArrayList<Ty>(0)
                    storedInstantiationTypes = Some(value)
                    value
                }
            }
        }
    }

    public func HasInstantiationTypes(): Bool { GetInstantiationTypesOrNone().isSome() }

    public func HasNonEmptyInstantiationTypes(): Bool {
        if (let Some(value) <- GetInstantiationTypesOrNone()) {
            return !value.isEmpty()
        }
        return false
    }

    public func GetInstantiationTypesOrNone(): Option<ArrayList<Ty>> {
        if (let Some(table) <- semaStorage) {
            if (table.CanRead(this) && (let Some(info) <- table.GetNameRefInfo(this))) {
                return info.GetStoredInstantiationTypes(table)
            }
            return storedInstantiationTypes
        }
        if ((let Some(results) <- CurrentBodyResults()) &&
            (let Some(value) <- bodyInstantiationTypes.Find(results, this))) { return value }
        return storedInstantiationTypes
    }

    public func ClearInstantiationTypes(): Unit {
        if (let Some(table) <- semaStorage) {
            let info = EditNameRef(table)
            if (info.typesEdited || !table.IsBodyPhaseActive()) {
                ClearBodyList(info.GetStoredInstantiationTypes(table))
            } else if (let Some(original) <- info.GetStoredInstantiationTypes(table)) {
                table.RememberTypeList(this, original)
            }
            table.SetNameRefInfo(this, info.WithTypes(None, cleared: true))
            return
        }
        if (let Some(results) <- CurrentBodyResults()) {
            let offset = results.WriteOffset(this)
            if (offset >= 0) {
                if (let Some(value) <- results.typed.instantiationTypes.get(Int32(offset))) {
                    ClearBodyList(value)
                }
                bodyInstantiationTypes.SetAt(results, this, offset, None)
                results.editedMask[offset] |= bodyClearInstantiationTypesBit
                return
            }
        }
        if (!IsParallelBodySemaActive()) {
            ClearBodyList(storedInstantiationTypes)
            storedInstantiationTypes = None
            return
        }
        synchronized(LazyFieldLock()) {
            ClearBodyList(storedInstantiationTypes)
            storedInstantiationTypes = None
        }
    }

    func ApplyInstantiationTypes(row: BodyNodeEdit, edits: BodyTypedEdits): Unit {
        synchronized(LazyFieldLock()) {
            storedInstantiationTypes = ApplyBodyList(storedInstantiationTypes, edits.instantiationTypes[row.offset],
                row.Has(bodyClearInstantiationTypesBit))
        }
    }

    func SetStoredNameRefInfo(types: Option<ArrayList<Ty>>, callOrPattern: Option<Node>,
        matchedParentTy: Option<Ty>, aliasTarget: Option<TypeAliasDecl>): Unit {
        storedInstantiationTypes = types
        storedCallOrPattern = callOrPattern
        storedMatchedParentTy = matchedParentTy
        storedAliasTarget = aliasTarget
    }

    func SetStoredIsAlone(value: Bool): Unit { storedIsAlone = value }
    func SetStoredCompilerAddedTyArgs(value: Bool): Unit { storedCompilerAddedTyArgs = value }

    public prop instTys: ArrayList<Ty> {
        get() { return instantiationTypes }
    }
    private static let bodyCallOrPattern = BodyField<NameReferenceExpr, Option<Node>>(
        { node, value => node.storedCallOrPattern = value }, index: 34)
    private var storedCallOrPattern: Option<Node> = None
    public mut prop callOrPattern: Option<Node> {
        get() {
            if (let Some(table) <- semaStorage) {
                if (table.CanRead(this) && (let Some(info) <- table.GetNameRefInfo(this))) { return info.callOrPattern }
                return storedCallOrPattern
            }
            return bodyCallOrPattern.Read(this, storedCallOrPattern)
        }
        set(value) {
            if (let Some(table) <- semaStorage) {
                let info = EditNameRef(table)
                table.SetNameRefInfo(this, info.WithFacts((value, info.matchedParentTy, info.aliasTarget)))
            } else if (!bodyCallOrPattern.Write(this, this, value)) { storedCallOrPattern = value }
        }
    }
    private static let bodyMatchedParentTy = BodyField<NameReferenceExpr, Option<Ty>>(
        { node, value => node.storedMatchedParentTy = value }, index: 35)
    private var storedMatchedParentTy: Option<Ty> = None
    public mut prop matchedParentTy: Option<Ty> {
        get() {
            if (let Some(table) <- semaStorage) {
                if (table.CanRead(this) && (let Some(info) <- table.GetNameRefInfo(this))) { return info.matchedParentTy }
                return storedMatchedParentTy
            }
            return bodyMatchedParentTy.Read(this, storedMatchedParentTy)
        }
        set(value) {
            if (let Some(table) <- semaStorage) {
                let info = EditNameRef(table)
                table.SetNameRefInfo(this, info.WithFacts((info.callOrPattern, value, info.aliasTarget)))
            } else if (!bodyMatchedParentTy.Write(this, this, value)) { storedMatchedParentTy = value }
        }
    }
    private static let bodyAliasTarget = BodyField<NameReferenceExpr, Option<TypeAliasDecl>>(
        { node, value => node.storedAliasTarget = value }, index: 36)
    private var storedAliasTarget: Option<TypeAliasDecl> = None
    public mut prop aliasTarget: Option<TypeAliasDecl> {
        get() {
            if (let Some(table) <- semaStorage) {
                if (table.CanRead(this) && (let Some(info) <- table.GetNameRefInfo(this))) { return info.aliasTarget }
                return storedAliasTarget
            }
            return bodyAliasTarget.Read(this, storedAliasTarget)
        }
        set(value) {
            if (let Some(table) <- semaStorage) {
                let info = EditNameRef(table)
                table.SetNameRefInfo(this, info.WithFacts((info.callOrPattern, info.matchedParentTy, value)))
            } else if (!bodyAliasTarget.Write(this, this, value)) { storedAliasTarget = value }
        }
    }
    private static let bodyIsAlone = BodyField<NameReferenceExpr, Bool>(
        { node, value => node.storedIsAlone = value }, index: 37, sema: SemaFlagAccess(SemaFlag.isAlone))
    private var storedIsAlone: Bool = true
    public mut prop isAlone: Bool {
        get() { return bodyIsAlone.Read(this, storedIsAlone) }
        set(value) { if (!bodyIsAlone.Write(this, this, value)) { storedIsAlone = value } }
    }
    private static let bodyCompilerAddedTyArgs = BodyField<NameReferenceExpr, Bool>(
        { node, value => node.storedCompilerAddedTyArgs = value }, sema: SemaFlagAccess(SemaFlag.compilerAddedTyArgs))
    private var storedCompilerAddedTyArgs: Bool = false
    public mut prop compilerAddedTyArgs: Bool {
        get() { return bodyCompilerAddedTyArgs.Read(this, storedCompilerAddedTyArgs) }
        set(value) { if (!bodyCompilerAddedTyArgs.Write(this, this, value)) { storedCompilerAddedTyArgs = value } }
    }

    public init(kind: ASTKind) {
        super(kind)
    }

    public open override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(args) <- GetTypeArgumentsOrNone()) {
            for (ty in args) { out.add(ty) }
        }
        return out
    }

    public override func GetTypeArgs(): ArrayList<Type> {
        return typeArguments
    }

    public func OuterArgSize(): Int64 {
        if (let Some(node) <- callOrPattern) {
            if (let Some(call) <- (node as CallExpr)) {
                return call.args.size
            }
            if (let Some(pattern) <- (node as EnumPattern)) {
                return pattern.patterns.size
            }
        }
        return 0
    }
}

public class MemberAccess <: NameReferenceExpr {
    private static let bodyBaseExpr = BodyField<MemberAccess, Option<Expr>>(
        { node, value => node.storedBaseExpr = value }, index: 38)
    private var storedBaseExpr: Option<Expr> = None
    public mut prop baseExpr: Option<Expr> {
        get() { return bodyBaseExpr.Read(this, storedBaseExpr) }
        set(value) { if (!bodyBaseExpr.Write(this, this, value)) { storedBaseExpr = value } }
    }
    public var dotPos: Position = INVALID_POSITION
    private static let bodyField = BodyField<MemberAccess, SrcIdentifier>(
        { node, value => node.storedField = value }, index: 39)
    private var storedField: SrcIdentifier = SrcIdentifier()
    public mut prop field: SrcIdentifier {
        get() { return bodyField.Read(this, storedField) }
        set(value) { if (!bodyField.Write(this, this, value)) { storedField = value } }
    }
    private static let bodyTargets = BodyField<MemberAccess, Option<ArrayList<Option<FuncDecl>>>>(
        { node, value, cleared =>
            synchronized(node.LazyFieldLock()) {
                node.storedTargets = ApplyBodyList(node.storedTargets, value, cleared)
            }
        }, index: 40)
    private var storedTargets: Option<ArrayList<Option<FuncDecl>>> = None
    public prop targets: ArrayList<Option<FuncDecl>> {
        get() {
            if ((let Some(results) <- CurrentBodyResults()) &&
                (let Some(value) <- bodyTargets.Edit(results, this, this,
                    { => synchronized(LazyFieldLock()) { CopyBodyList(storedTargets) } },
                    EnsureBodyList<Option<FuncDecl>>))) { return value.getOrThrow() }
            if (let Some(value) <- storedTargets) {
                return value
            }
            return synchronized(LazyFieldLock()) {
                if (let Some(value) <- storedTargets) {
                    value
                } else {
                    let value = ArrayList<Option<FuncDecl>>(0)
                    storedTargets = Some(value)
                    value
                }
            }
        }
    }

    public func HasTargets(): Bool { GetTargetsOrNone().isSome() }

    public func HasNonEmptyTargets(): Bool {
        if (let Some(value) <- GetTargetsOrNone()) {
            return !value.isEmpty()
        }
        return false
    }

    public func GetTargetsOrNone(): Option<ArrayList<Option<FuncDecl>>> {
        if ((let Some(results) <- CurrentBodyResults()) &&
            (let Some(value) <- bodyTargets.Find(results, this))) { return value }
        return storedTargets
    }

    public func ClearTargets(): Unit {
        if ((let Some(results) <- CurrentBodyResults()) &&
            bodyTargets.Clear(results, this, this, None, ClearBodyList<Option<FuncDecl>>)) { return }
        if (!IsParallelBodySemaActive()) {
            ClearBodyList(storedTargets)
            storedTargets = None
            return
        }
        synchronized(LazyFieldLock()) {
            ClearBodyList(storedTargets)
            storedTargets = None
        }
    }

    private var storedTarget: Option<Decl> = None
    func SetStoredTarget(value: Option<Decl>): Unit { storedTarget = value }
    public mut prop target: Option<Decl> {
        get() { return bodyTargetField.Read(this, storedTarget) }
        set(value) { if (!bodyTargetField.Write(this, storedTarget, value)) { storedTarget = value } }
    }
    private static let bodyFoundUpperBoundMap = BodyField<MemberAccess, Option<ArrayList<(Decl, ArrayList<Ty>)>>>(
        { node, value, cleared =>
            synchronized(node.LazyFieldLock()) {
                node.storedFoundUpperBoundMap = ApplyBodyList(node.storedFoundUpperBoundMap, value, cleared)
            }
        }, index: 41)
    private var storedFoundUpperBoundMap: Option<ArrayList<(Decl, ArrayList<Ty>)>> = None
    public prop foundUpperBoundMap: ArrayList<(Decl, ArrayList<Ty>)> {
        get() {
            if ((let Some(results) <- CurrentBodyResults()) &&
                (let Some(value) <- bodyFoundUpperBoundMap.Edit(results, this, this,
                    { => synchronized(LazyFieldLock()) { CopyBodyList(storedFoundUpperBoundMap) } },
                    EnsureBodyList<(Decl, ArrayList<Ty>)>))) { return value.getOrThrow() }
            if (let Some(value) <- storedFoundUpperBoundMap) {
                return value
            }
            return synchronized(LazyFieldLock()) {
                if (let Some(value) <- storedFoundUpperBoundMap) {
                    value
                } else {
                    let value = ArrayList<(Decl, ArrayList<Ty>)>(0)
                    storedFoundUpperBoundMap = Some(value)
                    value
                }
            }
        }
    }

    public func HasFoundUpperBoundMap(): Bool { GetFoundUpperBoundMapOrNone().isSome() }

    public func HasNonEmptyFoundUpperBoundMap(): Bool {
        if (let Some(value) <- GetFoundUpperBoundMapOrNone()) {
            return !value.isEmpty()
        }
        return false
    }

    public func GetFoundUpperBoundMapOrNone(): Option<ArrayList<(Decl, ArrayList<Ty>)>> {
        if ((let Some(results) <- CurrentBodyResults()) &&
            (let Some(value) <- bodyFoundUpperBoundMap.Find(results, this))) { return value }
        return storedFoundUpperBoundMap
    }

    public func ClearFoundUpperBoundMap(): Unit {
        if ((let Some(results) <- CurrentBodyResults()) &&
            bodyFoundUpperBoundMap.Clear(results, this, this, None, ClearBodyList<(Decl, ArrayList<Ty>)>)) { return }
        if (!IsParallelBodySemaActive()) {
            ClearBodyList(storedFoundUpperBoundMap)
            storedFoundUpperBoundMap = None
            return
        }
        synchronized(LazyFieldLock()) {
            ClearBodyList(storedFoundUpperBoundMap)
            storedFoundUpperBoundMap = None
        }
    }

    private static let bodyIsExposedAccess = BodyField<MemberAccess, Bool>(
        { node, value => node.storedIsExposedAccess = value }, index: 61, sema: SemaFlagAccess(SemaFlag.isExposedAccess))
    private var storedIsExposedAccess: Bool = false
    func SetStoredIsExposedAccess(value: Bool): Unit { storedIsExposedAccess = value }
    public mut prop isExposedAccess: Bool {
        get() { return bodyIsExposedAccess.Read(this, storedIsExposedAccess) }
        set(value) { if (!bodyIsExposedAccess.Write(this, this, value)) { storedIsExposedAccess = value } }
    }
    private static let bodyIsPattern = BodyField<MemberAccess, Bool>(
        { node, value => node.storedIsPattern = value }, sema: SemaFlagAccess(SemaFlag.isPattern))
    private var storedIsPattern: Bool = false
    func SetStoredIsPattern(value: Bool): Unit { storedIsPattern = value }
    public mut prop isPattern: Bool {
        get() { return bodyIsPattern.Read(this, storedIsPattern) }
        set(value) { if (!bodyIsPattern.Write(this, this, value)) { storedIsPattern = value } }
    }

    public init() {
        super(ASTKind.MEMBER_ACCESS)
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(base) <- baseExpr) { out.add(base) }
        if (let Some(args) <- GetTypeArgumentsOrNone()) {
            for (ty in args) { out.add(ty) }
        }
        return out
    }

    public override func Clear(): Unit {
        super.Clear()
        if (let Some(base) <- baseExpr) {
            base.Clear()
        }
        ClearFoundUpperBoundMap()
        target = None
        ClearTargets()
        ClearInstantiationTypes()
        isExposedAccess = false
        matchedParentTy = None
        desugarExpr = None
    }

    public func GetFieldPos(): Position {
        return GetMacroCallPos(field.Begin())
    }

    public override func ToString(): String {
        let base = if (let Some(value) <- baseExpr) { value.ToString() + "." } else { "" }
        return base + field.GetRawText()
    }
}

public class ParenExpr <: Expr {
    public var leftParenPos: Position = INVALID_POSITION
    public var expr: Option<Expr> = None
    public var rightParenPos: Position = INVALID_POSITION
    public init() { super(ASTKind.PAREN_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(child) <- expr) { out.add(child) }
        return out
    }

    public override func ToString(): String {
        CJC_ASSERT(expr.isSome())
        return "(" + expr.getOrThrow().ToString() + ")"
    }
}

public class LambdaExpr <: Expr {
    public var funcBody: Option<FuncBody> = None
    public var mangledName: String = ""

    public init() {
        super(ASTKind.LAMBDA_EXPR)
    }

    public init(body: FuncBody) {
        super(ASTKind.LAMBDA_EXPR)
        funcBody = body
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(body) <- funcBody) { out.add(body) }
        return out
    }

    public override func ToString(): String {
        CJC_NULLPTR_CHECK(funcBody)
        return "{ " + funcBody.getOrThrow().ToString() + " }"
    }
}

public class TrailingClosureExpr <: Expr {
    public var leftLambda: Position = INVALID_POSITION
    public var expr: Option<Expr> = None
    public var lambda: Option<LambdaExpr> = None
    public var rightLambda: Position = INVALID_POSITION
    public init() { super(ASTKind.TRAIL_CLOSURE_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(base) <- expr) { out.add(base) }
        if (let Some(value) <- lambda) { out.add(value) }
        return out
    }

    public override func ToString(): String {
        CJC_NULLPTR_CHECK(expr)
        var out = expr.getOrThrow().ToString()
        if (let Some(value) <- lambda) {
            out += " " + value.ToString()
        }
        return out
    }
}

public class OptionalExpr <: Expr {
    public var baseExpr: Option<Expr> = None
    public var questPos: Position = INVALID_POSITION
    public init() { super(ASTKind.OPTIONAL_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(base) <- baseExpr) { out.add(base) }
        return out
    }

    public override func ToString(): String {
        CJC_ASSERT(baseExpr.isSome())
        return baseExpr.getOrThrow().ToString() + "?"
    }
}

public class OptionalChainExpr <: Expr {
    public var expr: Option<Expr> = None
    public init() { super(ASTKind.OPTIONAL_CHAIN_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(child) <- expr) { out.add(child) }
        return out
    }

    public override func ToString(): String {
        CJC_ASSERT(expr.isSome())
        return expr.getOrThrow().ToString()
    }
}

public class ArrayLit <: Expr {
    public var leftSquarePos: Position = INVALID_POSITION
    public let children: ArrayList<Expr> = ArrayList<Expr>(0)
    public let commaPosVector: ArrayList<Position> = ArrayList<Position>(0)
    public var rightSquarePos: Position = INVALID_POSITION
    private static let bodyInitFunc = BodyField<ArrayLit, Option<FuncDecl>>(
        { node, value => node.storedInitFunc = value }, index: 42)
    private var storedInitFunc: Option<FuncDecl> = None
    public mut prop initFunc: Option<FuncDecl> {
        get() { return bodyInitFunc.Read(this, storedInitFunc) }
        set(value) { if (!bodyInitFunc.Write(this, this, value)) { storedInitFunc = value } }
    }
    public init() { super(ASTKind.ARRAY_LIT) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        for (child in children) { out.add(child) }
        return out
    }

    public override func ToString(): String {
        return "[" + exprJoinExprs(children, ", ") + "]"
    }
}

public class ArrayExpr <: Expr {
    public var typeNode: Option<Type> = None
    public var leftParenPos: Position = INVALID_POSITION
    public let args: ArrayList<FuncArg> = ArrayList<FuncArg>(0)
    public let commaPosVector: ArrayList<Position> = ArrayList<Position>(0)
    public var rightParenPos: Position = INVALID_POSITION
    private static let bodyInitFunc = BodyField<ArrayExpr, Option<FuncDecl>>(
        { node, value => node.storedInitFunc = value }, index: 43)
    private var storedInitFunc: Option<FuncDecl> = None
    public mut prop initFunc: Option<FuncDecl> {
        get() { return bodyInitFunc.Read(this, storedInitFunc) }
        set(value) { if (!bodyInitFunc.Write(this, this, value)) { storedInitFunc = value } }
    }
    public var isValueArray: Bool = false
    public init() { super(ASTKind.ARRAY_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(ty) <- typeNode) { out.add(ty) }
        for (arg in args) { out.add(arg) }
        return out
    }

    public override func ToString(): String {
        let typeText = if (let Some(value) <- typeNode) { value.ToString() } else { "" }
        return typeText + "(" + exprJoinFuncArgs(args, ", ") + ")"
    }
}

public class PointerExpr <: Expr {
    public var typeNode: Option<Type> = None
    public var arg: Option<FuncArg> = None
    public init() { super(ASTKind.POINTER_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(ty) <- typeNode) { out.add(ty) }
        if (let Some(value) <- arg) { out.add(value) }
        return out
    }

    public override func ToString(): String {
        var pointee = ""
        if (let Some(semTy) <- GetTy()) {
            if (!semTy.typeArgs.isEmpty()) {
                pointee = Ty.ToString(semTy.typeArgs[0])
            }
        }
        let argText = if (let Some(value) <- arg) { value.ToString() } else { "" }
        return "CPointer<" + pointee + ">(" + argText + ")"
    }
}

public class TupleLit <: Expr {
    public var leftParenPos: Position = INVALID_POSITION
    public let children: ArrayList<Expr> = ArrayList<Expr>(0)
    public let commaPosVector: ArrayList<Position> = ArrayList<Position>(0)
    public var rightParenPos: Position = INVALID_POSITION
    public init() { super(ASTKind.TUPLE_LIT) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        for (child in children) { out.add(child) }
        return out
    }
}

public class TypeConvExpr <: Expr {
    public var typeNode: Option<Type> = None
    public var leftParenPos: Position = INVALID_POSITION
    public var expr: Option<Expr> = None
    public var rightParenPos: Position = INVALID_POSITION
    public init() { super(ASTKind.TYPE_CONV_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(ty) <- typeNode) { out.add(ty) }
        if (let Some(child) <- expr) { out.add(child) }
        return out
    }

    public override func ToString(): String {
        CJC_ASSERT(typeNode.isSome())
        CJC_ASSERT(expr.isSome())
        return typeNode.getOrThrow().ToString() + "(" + expr.getOrThrow().ToString() + ")"
    }
}

public class RefExpr <: NameReferenceExpr {
    private var storedRef: Reference = Reference()
    public mut prop ref: Reference {
        get() { return storedRef }
        set(value) {
            RequirePrivateBodySyntax(this)
            value.SetOwner(this, replacing: storedRef)
            storedRef = value
        }
    }
    private static let bodyIsThis = BodyField<RefExpr, Bool>(
        { node, value => node.storedIsThis = value }, sema: SemaFlagAccess(SemaFlag.isThis))
    private var storedIsThis: Bool = false
    func SetStoredIsThis(value: Bool): Unit { storedIsThis = value }
    public mut prop isThis: Bool {
        get() { return bodyIsThis.Read(this, storedIsThis) }
        set(value) { if (!bodyIsThis.Write(this, this, value)) { storedIsThis = value } }
    }
    private static let bodyIsSuper = BodyField<RefExpr, Bool>(
        { node, value => node.storedIsSuper = value }, sema: SemaFlagAccess(SemaFlag.isSuper))
    private var storedIsSuper: Bool = false
    func SetStoredIsSuper(value: Bool): Unit { storedIsSuper = value }
    public mut prop isSuper: Bool {
        get() { return bodyIsSuper.Read(this, storedIsSuper) }
        set(value) { if (!bodyIsSuper.Write(this, this, value)) { storedIsSuper = value } }
    }
    public var isQuoteDollar: Bool = false

    public init() {
        super(ASTKind.REF_EXPR)
        storedRef.SetOwner(this)
    }

    public init(identifier: SrcIdentifier) {
        super(ASTKind.REF_EXPR)
        storedRef.SetOwner(this)
        ref.identifier = identifier
        if (!identifier.IsRaw()) {
            isThis = identifier == "this"
            isSuper = identifier == "super"
        }
        begin = identifier.Begin()
        end = identifier.End()
    }

    public override func Clear(): Unit {
        super.Clear()
        ref.target = None
        ref.ClearTargets()
        ClearInstantiationTypes()
        matchedParentTy = None
    }

    public func GetIdentifierPos(): Position {
        return GetMacroCallPos(ref.identifier.Begin())
    }

    public override func ToString(): String {
        return ref.identifier.Val()
    }
}

public class PrimitiveTypeExpr <: Expr {
    public var typeKind: TypeKind = TypeKind.TYPE_INVALID

    public init(typeKind: TypeKind) {
        super(ASTKind.PRIMITIVE_TYPE_EXPR)
        this.typeKind = typeKind
    }

    public override func ToString(): String {
        return TypeKindName(typeKind)
    }
}

public class InvalidExpr <: Expr {
    public var value: String = ""

    public init() {
        super(ASTKind.INVALID_EXPR)
        EnableAttr(Attribute.IS_BROKEN)
    }

    public init(pos: Position) {
        super(ASTKind.INVALID_EXPR)
        EnableAttr(Attribute.IS_BROKEN)
        begin = pos
        end = pos
    }

    public override func ToString(): String {
        return if (value.isEmpty()) { "<invalid>" } else { value }
    }
}

public class SpawnExpr <: Expr {
    public var spawnPos: Position = INVALID_POSITION
    public var futureObj: Option<VarDecl> = None
    public var task: Option<Expr> = None
    public var arg: Option<Expr> = None
    public var leftParenPos: Position = INVALID_POSITION
    public var rightParenPos: Position = INVALID_POSITION
    public init() { super(ASTKind.SPAWN_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(expr) <- arg) { out.add(expr) }
        if (let Some(expr) <- task) { out.add(expr) }
        return out
    }

    public override func ToString(): String {
        var out = "spawn"
        if (let Some(value) <- arg) {
            out += "(" + value.ToString() + ")"
        }
        CJC_NULLPTR_CHECK(task)
        out += " " + task.getOrThrow().ToString()
        return out
    }
}

public class SynchronizedExpr <: Expr {
    public var syncPos: Position = INVALID_POSITION
    public var leftParenPos: Position = INVALID_POSITION
    public var mutex: Option<Expr> = None
    public var rightParenPos: Position = INVALID_POSITION
    public var body: Option<Block> = None
    public init() { super(ASTKind.SYNCHRONIZED_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(expr) <- mutex) { out.add(expr) }
        if (let Some(block) <- body) { out.add(block) }
        return out
    }

    public override func ToString(): String {
        CJC_NULLPTR_CHECK(mutex)
        CJC_NULLPTR_CHECK(body)
        return "synchronized (" + mutex.getOrThrow().ToString() + ") " + body.getOrThrow().ToString()
    }
}
