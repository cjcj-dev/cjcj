package cjcj::ast

import std.collection.*
import cjcj::utils.{CJC_ABORT, CJC_NULLPTR_CHECK}

private func joinPatternStrings(values: ArrayList<Pattern>, delimiter: String): String {
    let parts = ArrayList<String>()
    for (value in values) {
        parts.add(value.ToString())
    }
    return JoinStrings(parts, delimiter)
}

private func joinPatternTypeStrings(values: ArrayList<Type>, delimiter: String): String {
    let parts = ArrayList<String>()
    for (value in values) {
        parts.add(value.ToString())
    }
    return JoinStrings(parts, delimiter)
}

public open class Pattern <: Node {
    private static let bodyCtxExpr = BodyField<Pattern, Option<Expr>>(
        { node, value => node.storedCtxExpr = value }, index: 55)
    private var storedCtxExpr: Option<Expr> = None
    public mut prop ctxExpr: Option<Expr> {
        get() { return bodyCtxExpr.Read(this, storedCtxExpr) }
        set(value) { if (!bodyCtxExpr.Write(this, this, value)) { storedCtxExpr = value } }
    }

    public init(kind: ASTKind) {
        super(kind)
    }
}

public class InvalidPattern <: Pattern {
    public init() {
        super(ASTKind.INVALID_PATTERN)
        EnableAttr(Attribute.IS_BROKEN)
    }

    public init(pos: Position) {
        super(ASTKind.INVALID_PATTERN)
        EnableAttr(Attribute.IS_BROKEN)
        begin = pos
        end = pos
    }

    public override func ToString(): String {
        return "<invalid>"
    }
}

public class ConstPattern <: Pattern {
    public var literal: Option<Expr> = None
    private static let bodyOperatorCallExpr = BodyField<ConstPattern, Option<CallExpr>>(
        { node, value => node.storedOperatorCallExpr = value }, index: 56)
    private var storedOperatorCallExpr: Option<CallExpr> = None
    public mut prop operatorCallExpr: Option<CallExpr> {
        get() { return bodyOperatorCallExpr.Read(this, storedOperatorCallExpr) }
        set(value) { if (!bodyOperatorCallExpr.Write(this, this, value)) { storedOperatorCallExpr = value } }
    }

    public init() {
        super(ASTKind.CONST_PATTERN)
    }

    public override func ToString(): String {
        CJC_NULLPTR_CHECK(literal)
        return literal.getOrThrow().ToString()
    }
}

public class WildcardPattern <: Pattern {
    public init() {
        super(ASTKind.WILDCARD_PATTERN)
    }

    public init(begin: Position) {
        super(ASTKind.WILDCARD_PATTERN)
        this.begin = begin
        end = begin + Len(TokenKind.WILDCARD)
    }

    public override func ToString(): String {
        return "_"
    }
}

public class VarPattern <: Pattern {
    public var varDecl: Option<VarDecl> = None
    private static let bodyDesugarExpr = BodyField<VarPattern, Option<Expr>>(
        { node, value => node.storedDesugarExpr = value }, index: 57,
        sema: ({ table, node => table.FindDesugarExpr(node) }, { table, node, value => table.SetDesugarExpr(node, value) }))
    private var storedDesugarExpr: Option<Expr> = None
    func SetStoredDesugarExpr(value: Option<Expr>): Unit { storedDesugarExpr = value }
    public mut prop desugarExpr: Option<Expr> {
        get() { return bodyDesugarExpr.Read(this, storedDesugarExpr) }
        set(value) { if (!bodyDesugarExpr.Write(this, this, value)) { storedDesugarExpr = value } }
    }

    public init() {
        super(ASTKind.VAR_PATTERN)
    }

    public init(ident: SrcIdentifier, isVar: Bool) {
        this(ident, nodePos: ident.Begin())
        if (let Some(decl) <- varDecl) {
            decl.isVar = isVar
        }
    }

    public init(ident: SrcIdentifier, nodePos!: Position = INVALID_POSITION) {
        super(ASTKind.VAR_PATTERN)
        let decl = VarDecl()
        decl.begin = nodePos
        decl.identifier = ident
        decl.end = ident.End()
        decl.isVar = false
        decl.parentPattern = this
        varDecl = decl
        begin = nodePos
        end = decl.end
    }

    public func Identifier(): SrcIdentifier {
        if (let Some(decl) <- varDecl) {
            return decl.identifier
        }
        return SrcIdentifier()
    }

    public func IsVar(): Bool {
        if (let Some(decl) <- varDecl) {
            return decl.isVar
        }
        return false
    }

    public override func ToString(): String {
        if (let Some(decl) <- varDecl) {
            return decl.identifier.Val()
        }
        return ""
    }
}

public class TuplePattern <: Pattern {
    public var leftBracePos: Position = INVALID_POSITION
    public var leftParenPos: Position = INVALID_POSITION
    public let patterns: ArrayList<Pattern> = ArrayList<Pattern>()
    public let commaPosVector: ArrayList<Position> = ArrayList<Position>()
    public var rightParenPos: Position = INVALID_POSITION
    public var rightBracePos: Position = INVALID_POSITION

    public init() {
        super(ASTKind.TUPLE_PATTERN)
    }

    public override func ToString(): String {
        return "(" + joinPatternStrings(patterns, ", ") + ")"
    }
}

public class TypePattern <: Pattern {
    public var pattern: Option<Pattern> = None
    public var colonPos: Position = INVALID_POSITION
    public var typeNode: Option<Type> = None
    private static let bodyDesugarExpr = BodyField<TypePattern, Option<Expr>>(
        { node, value => node.storedDesugarExpr = value }, index: 58,
        sema: ({ table, node => table.FindDesugarExpr(node) }, { table, node, value => table.SetDesugarExpr(node, value) }))
    private var storedDesugarExpr: Option<Expr> = None
    func SetStoredDesugarExpr(value: Option<Expr>): Unit { storedDesugarExpr = value }
    public mut prop desugarExpr: Option<Expr> {
        get() { return bodyDesugarExpr.Read(this, storedDesugarExpr) }
        set(value) { if (!bodyDesugarExpr.Write(this, this, value)) { storedDesugarExpr = value } }
    }
    public var desugarVarPattern: Option<VarPattern> = None
    private static let bodyNeedRuntimeTypeCheck = BodyField<TypePattern, Bool>(
        { node, value => node.storedNeedRuntimeTypeCheck = value }, index: 59, sema: SemaFlagAccess(SemaFlag.needRuntimeTypeCheck))
    private var storedNeedRuntimeTypeCheck: Bool = true
    func SetStoredNeedRuntimeTypeCheck(value: Bool): Unit { storedNeedRuntimeTypeCheck = value }
    public mut prop needRuntimeTypeCheck: Bool {
        get() { return bodyNeedRuntimeTypeCheck.Read(this, storedNeedRuntimeTypeCheck) }
        set(value) { if (!bodyNeedRuntimeTypeCheck.Write(this, this, value)) { storedNeedRuntimeTypeCheck = value } }
    }
    private static let bodyMatchBeforeRuntime = BodyField<TypePattern, Bool>(
        { node, value => node.storedMatchBeforeRuntime = value }, sema: SemaFlagAccess(SemaFlag.matchBeforeRuntime))
    private var storedMatchBeforeRuntime: Bool = true
    func SetStoredMatchBeforeRuntime(value: Bool): Unit { storedMatchBeforeRuntime = value }
    public mut prop matchBeforeRuntime: Bool {
        get() { return bodyMatchBeforeRuntime.Read(this, storedMatchBeforeRuntime) }
        set(value) { if (!bodyMatchBeforeRuntime.Write(this, this, value)) { storedMatchBeforeRuntime = value } }
    }

    public init() {
        super(ASTKind.TYPE_PATTERN)
    }

    public override func ToString(): String {
        CJC_NULLPTR_CHECK(pattern)
        CJC_NULLPTR_CHECK(typeNode)
        var out = pattern.getOrThrow().ToString()
        if (!out.isEmpty()) {
            out += ": "
        }
        out += typeNode.getOrThrow().ToString()
        return out
    }
}

public class EnumPattern <: Pattern {
    public var constructor: Option<Expr> = None
    public var leftAnglePos: Position = INVALID_POSITION
    public let typeArguments: ArrayList<Type> = ArrayList<Type>()
    public var rightAnglePos: Position = INVALID_POSITION
    public let patterns: ArrayList<Pattern> = ArrayList<Pattern>()
    public var leftParenPos: Position = INVALID_POSITION
    public let commaPosVector: ArrayList<Position> = ArrayList<Position>()
    public var rightParenPos: Position = INVALID_POSITION

    public init() {
        super(ASTKind.ENUM_PATTERN)
    }

    public func GetIdentifier(): String {
        if (let None <- constructor) {
            return ""
        }
        let expr = constructor.getOrThrow()
        match (expr.astKind) {
            case ASTKind.REF_EXPR =>
                let refExpr = (expr as RefExpr).getOrThrow()
                return refExpr.ref.identifier.Val()
            case ASTKind.MEMBER_ACCESS =>
                let member = (expr as MemberAccess).getOrThrow()
                return member.field.Val()
            case _ =>
                CJC_ABORT()
                return ""
        }
    }

    public override func ToString(): String {
        CJC_NULLPTR_CHECK(constructor)
        var out = constructor.getOrThrow().ToString()
        if (!patterns.isEmpty()) {
            out += "(" + joinPatternStrings(patterns, ", ") + ")"
        }
        return out
    }
}

public class VarOrEnumPattern <: Pattern {
    public var identifier: SrcIdentifier = SrcIdentifier()
    private static let bodyPattern = BodyField<VarOrEnumPattern, Option<Pattern>>(
        { node, value => node.storedPattern = value }, index: 60)
    private var storedPattern: Option<Pattern> = None
    public mut prop pattern: Option<Pattern> {
        get() { return bodyPattern.Read(this, storedPattern) }
        set(value) { if (!bodyPattern.Write(this, this, value)) { storedPattern = value } }
    }

    public init(id: SrcIdentifier) {
        super(ASTKind.VAR_OR_ENUM_PATTERN)
        identifier = id
    }

    public override func ToString(): String {
        if (let Some(value) <- pattern) {
            return value.ToString()
        }
        return identifier.Val()
    }
}

public class ExceptTypePattern <: Pattern {
    public var pattern: Option<Pattern> = None
    public var patternPos: Position = INVALID_POSITION
    public var colonPos: Position = INVALID_POSITION
    public let types: ArrayList<Type> = ArrayList<Type>()
    public let bitOrPosVector: ArrayList<Position> = ArrayList<Position>()

    public init() {
        super(ASTKind.EXCEPT_TYPE_PATTERN)
    }

    public override func ToString(): String {
        CJC_NULLPTR_CHECK(pattern)
        var out = pattern.getOrThrow().ToString()
        if (!types.isEmpty()) {
            if (!out.isEmpty()) {
                out += ": "
            }
            out += joinPatternTypeStrings(types, " | ")
        }
        return out
    }
}

public class CommandTypePattern <: Pattern {
    public var pattern: Option<Pattern> = None
    public var patternPos: Position = INVALID_POSITION
    public var colonPos: Position = INVALID_POSITION
    public let types: ArrayList<Type> = ArrayList<Type>()
    public let bitOrPosVector: ArrayList<Position> = ArrayList<Position>()

    public init() {
        super(ASTKind.COMMAND_TYPE_PATTERN)
    }

    public override func ToString(): String {
        CJC_NULLPTR_CHECK(pattern)
        var out = pattern.getOrThrow().ToString()
        if (!types.isEmpty()) {
            if (!out.isEmpty()) {
                out += ": "
            }
            out += joinPatternTypeStrings(types, " | ")
        }
        return out
    }
}
