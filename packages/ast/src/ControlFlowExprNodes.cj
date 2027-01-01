package cjcj::ast

import std.collection.*
import std.sync.AtomicInt64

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
        var out = "if (" + requireSyntax(condExpr).ToString() + ") "
        out += requireSyntax(thenBody).ToString()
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
        out += joinSyntax(patterns, " | ")
        out += " <- "
        out += requireSyntax(initializer).ToString()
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
        return "quote(" + joinSyntax(exprs, ", ") + ")"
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
        var out = "case " + joinSyntax(patterns, " | ")
        if (let Some(guardExpr) <- patternGuard) {
            out += " where " + guardExpr.ToString()
        }
        out += " => " + requireSyntax(exprOrDecls).ToString()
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
        return "case " + requireSyntax(matchExpr).ToString() + " => " + requireSyntax(exprOrDecls).ToString()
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
        var out = "match (" + requireSyntax(selector).ToString() + ") {"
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
                (let Some(edits) <- results.handlerResults) &&
                (let Some((_, value)) <- edits.get(bodyId))) { return value }
            return storedCommandResultTy
        }
        set(value) {
            if ((let Some(results) <- CurrentBodyResults()) && bodyAllocation != results.allocation) {
                let owner = commandPattern ?? throw ForeignBodyWriteException()
                if (results.WriteOffset(owner) < 0) { throw ForeignBodyWriteException() }
                let edits = results.handlerResults ?? HandlerEdits(0)
                edits[bodyId] = (this, value)
                results.handlerResults = edits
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
            out += "(" + joinSyntax(resourceSpec, ", ") + ") "
        }
        out += requireSyntax(tryBlock).ToString()
        for ((catchIdx, block) in catchBlocks.iterator().enumerate()) {
            out += " catch("
            if (catchIdx < catchPatterns.size) {
                out += catchPatterns[catchIdx].ToString()
            }
            out += ") " + block.ToString()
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
        return "throw " + requireSyntax(expr).ToString()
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
        return "perform " + requireSyntax(expr).ToString()
    }
}

public class ResumeExpr <: Expr {
    public var resumePos: Position = INVALID_POSITION
    public var withPos: Position = INVALID_POSITION
    public var withExpr: Option<Expr> = None
    public var throwingPos: Position = INVALID_POSITION
    public var throwingExpr: Option<Expr> = None
    private static let bodyEnclosing = BodyField<ResumeExpr, Option<Handler>>(
        { node, value => node.storedEnclosing = value })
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
    private var storedRefFuncBody: Option<FuncBody> = None
    public mut prop refFuncBody: Option<FuncBody> {
        get() { return storedRefFuncBody }
        set(value) { RequirePrivateBodySyntax(this); storedRefFuncBody = value }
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
        { node, value => node.storedRefLoop = value })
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
        var out = "for (" + requireSyntax(pattern).ToString() + " in " + requireSyntax(inExpression).ToString()
        if (let Some(value) <- patternGuard) {
            out += " where " + value.ToString()
        }
        out += ") "
        out += requireSyntax(body).ToString()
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
        return "while (" + requireSyntax(condExpr).ToString() + ") " + requireSyntax(body).ToString()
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
        return "do " + requireSyntax(body).ToString() + " while (" + requireSyntax(condExpr).ToString() + ")"
    }
}
