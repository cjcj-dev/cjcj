package cjcj::parse

import std.collection.*
import cjcj::lex.TokenView
import cjcj::ast.INVALID_IDENTIFIER
import cjcj::ast.OverloadableExpr as AstOverloadableExpr
import cjcj::ast.VisitAction
import cjcj::ast.Walker
import cjcj::option.IsUnsafeBackend as OptionIsUnsafeBackend
import cjcj::utils.CJC_ASSERT

public func GetTypeFirst(): Array<TokenKind> {
    return [TokenKind.INT8, TokenKind.INT16, TokenKind.INT32, TokenKind.INT64, TokenKind.INTNATIVE,
        TokenKind.UINT8, TokenKind.UINT16, TokenKind.UINT32, TokenKind.UINT64, TokenKind.UINTNATIVE,
        TokenKind.FLOAT16, TokenKind.FLOAT32, TokenKind.FLOAT64, TokenKind.RUNE, TokenKind.BOOLEAN,
        TokenKind.NOTHING, TokenKind.UNIT, TokenKind.QUEST, TokenKind.LPAREN, TokenKind.IDENTIFIER,
        TokenKind.THISTYPE, TokenKind.VARRAY]
}

func LookupMatchingOpenBracket(kind: TokenKind): TokenKind {
    if (kind == TokenKind.RCURL) {
        return TokenKind.LCURL
    }
    if (kind == TokenKind.RSQUARE) {
        return TokenKind.LSQUARE
    }
    if (kind == TokenKind.RPAREN) {
        return TokenKind.LPAREN
    }
    return TokenKind.ILLEGAL
}

func GetMemberAccessEndPos(memberAccess: MemberAccess): Unit {
    if (!memberAccess.field.Valid()) {
        memberAccess.end = memberAccess.field.Begin() + 2
    } else if (memberAccess.rightAnglePos.IsZero()) {
        memberAccess.end = memberAccess.field.GetRawEndPos()
    } else {
        memberAccess.end = memberAccess.rightAnglePos
    }
}

extend ParserImpl {
    public func SeeingNamedFuncArgs(): Bool {
        if (SeeingContextualKeyword() || Seeing(TokenKind.IDENTIFIER)) {
            return lexer.Seeing([TokenKind.COLON], skipNewline: true)
        }
        return false
    }

    public func LookupExprsFollowedCommas(ek: ExprKind): Option<(TokenKind, TokenKind)> {
        if (ExprKindEquals(ek, ExprKind.EXPR_IN_TUPLE)) {
            return Some((TokenKind.LPAREN, TokenKind.RPAREN))
        }
        if (ExprKindEquals(ek, ExprKind.EXPR_IN_ARRAY)) {
            return Some((TokenKind.LSQUARE, TokenKind.RSQUARE))
        }
        if (ExprKindEquals(ek, ExprKind.EXPR_IN_CALLSUFFIX)) {
            return Some((TokenKind.LPAREN, TokenKind.RPAREN))
        }
        if (ExprKindEquals(ek, ExprKind.EXPR_IN_ANNOTATION)) {
            return Some((TokenKind.LSQUARE, TokenKind.RSQUARE))
        }
        return None
    }

    public func IsExprFollowedComma(ek: ExprKind): Bool {
        return LookupExprsFollowedCommas(ek).isSome()
    }

    public func ParseOneOrMoreSepTrailing(
        storeSeparator: (Position) -> Unit,
        parseElement: () -> Unit,
        end: TokenKind,
        separator!: TokenKind = TokenKind.COMMA
    ): Unit {
        do {
            parseElement()
            if (Skip(separator)) {
                storeSeparator(lastView.Begin())
            } else {
                break
            }
        } while (!Seeing(end))
    }

    // C++: Parse/ParserUtils.cpp:303-314 ParserImpl::ParseZeroOrMoreSepTrailing.
    public func ParseZeroOrMoreSepTrailing(
        storeSeparator: (Position) -> Unit,
        parseElement: () -> Unit,
        end: TokenKind,
        separator!: TokenKind = TokenKind.COMMA
    ): Unit {
        while (!Seeing(end)) {
            parseElement()
            if (Skip(separator)) {
                storeSeparator(lastView.Begin())
            } else {
                break
            }
        }
    }

    // C++: Parse/ParserUtils.cpp:279-288 ParserImpl::ParseOneOrMoreWithSeparator.
    public func ParseOneOrMoreWithSeparator(
        separator: TokenKind,
        storeSeparator: (Position) -> Unit,
        parseElement: () -> Unit
    ): Unit {
        parseElement()
        while (Skip(separator)) {
            storeSeparator(lastView.Begin())
            parseElement()
        }
    }

    public func CanMatchBracketInStack(): Bool {
        let matchingBracket = LookupMatchingOpenBracket(lookView.kind)
        if (matchingBracket != TokenKind.ILLEGAL) {
            var bracketIndex: Int64 = 0
            while (bracketIndex < bracketsStack.size && bracketsStack[bracketIndex] != matchingBracket) {
                bracketIndex++
            }
            if (bracketIndex == bracketsStack.size) {
                return false
            } else {
                while (bracketsStack.size > bracketIndex) {
                    bracketsStack.remove(at: bracketIndex)
                }
            }
            return true
        }
        return false
    }

    public func SkipPairedBrackets(): Unit {
        if (Seeing(TokenKind.LPAREN)) {
            Next()
            ConsumeUntil(TokenKind.RPAREN, targetTokenConsumed: false)
        } else if (Seeing(TokenKind.LCURL)) {
            Next()
            ConsumeUntil(TokenKind.RCURL, targetTokenConsumed: false)
        } else if (Seeing(TokenKind.LSQUARE)) {
            Next()
            ConsumeUntil(TokenKind.RSQUARE, targetTokenConsumed: false)
        }
    }

    public func ConsumeUntilDecl(): Unit {
        ConsumeUntilDecl(TokenKind.SENTINEL)
    }

    public func ConsumeUntilDecl(kind: TokenKind): Unit {
        while (!SeeingDecl() && !SeeingMacroCallDecl() && !Seeing(kind)) {
            if (Seeing(TokenKind.END)) {
                break
            }
            SkipPairedBrackets()
            Next()
        }
    }

    public func ConsumeCommon(flag: Bool): (Bool, Bool) {
        var resultFlag = flag
        if (Seeing(TokenKind.NL)) {
            resultFlag = true
        }
        if (Seeing(TokenKind.END)) {
            return (false, resultFlag)
        }
        SkipPairedBrackets()
        skipNL = false
        Next()
        return (true, resultFlag)
    }

    public func TargetTokenConsumedControl(flag: Bool, targetTokenConsumed: Bool): Unit {
        var resultFlag = flag
        let seeingNL = Seeing(TokenKind.NL)
        skipNL = true
        if (seeingNL) {
            resultFlag = true
            Next()
        } else if (targetTokenConsumed) {
            Next()
        }
        if (resultFlag) {
            newlineSkipped = true
        }
    }

    public func ConsumeUntil(kind: TokenKind, targetTokenConsumed!: Bool = true): Unit {
        skipNL = false
        var flag = false
        while (!Seeing(kind)) {
            let consumeResult = ConsumeCommon(flag)
            flag = consumeResult[1]
            if (!consumeResult[0]) {
                break
            }
        }
        if (targetTokenConsumed) {
            if (Seeing(TokenKind.NL)) {
                flag = true
            }
            Next()
        }
        if (flag) {
            newlineSkipped = true
        }
        skipNL = true
    }

    public func ConsumeUntilAny(kinds: Array<TokenKind>, targetTokenConsumed!: Bool = true): Unit {
        skipNL = false
        var flag = false
        while (true) {
            var matched = false
            for (kind in kinds) {
                if (Seeing(kind)) {
                    matched = true
                    break
                }
            }
            if (matched) {
                break
            }
            let consumeResult = ConsumeCommon(flag)
            flag = consumeResult[1]
            if (!consumeResult[0]) {
                break
            }
        }
        TargetTokenConsumedControl(flag, targetTokenConsumed)
    }

    public func TryConsumeUntilAny(kinds: Array<TokenKind>): Bool {
        let current = PeekView()
        let ahead = lexer.LookAheadViewsSkipNL(2)
        var location: Int64 = -1
        for (index in 0..ahead.size + 1) {
            let kind = if (index == 0) { current.kind } else { ahead[index - 1].kind }
            if (kinds.contains(kind)) {
                location = index
                break
            }
        }
        if (location < 0) {
            return false
        }
        while (location > 0) {
            Next()
            PeekView()
            location--
        }
        return true
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParserUtils.cpp:331-337
    public func SpreadAttrAndConsume(source: Node, target: Node, kinds: Array<TokenKind>): Unit {
        if (source.TestAttr(Attribute.IS_BROKEN)) {
            target.EnableAttr(Attribute.IS_BROKEN)
            TryConsumeUntilAny(kinds)
        }
    }

    public func ConsumeUntilAny(functor: () -> Bool, targetTokenConsumed!: Bool = true): Unit {
        skipNL = false
        var flag = false
        while (!functor()) {
            let consumeResult = ConsumeCommon(flag)
            flag = consumeResult[1]
            if (!consumeResult[0]) {
                break
            }
        }
        TargetTokenConsumedControl(flag, targetTokenConsumed)
    }

    public func ImplementConsumeStrategy(sc: ScopeKind): Unit {
        let normalDeclConsume = { => SeeingDecl() || Seeing(TokenKind.RCURL) }
        let normalFuncBodyConsume = { => SeeingDecl() || SeeingExpr() || Seeing(TokenKind.RCURL) }
        let normalEnumBodyConsume = { =>
            SeeingDecl() || Seeing(TokenKind.BITOR) || Seeing(TokenKind.IDENTIFIER) || Seeing(TokenKind.RCURL)
        }
        match (sc) {
            case ScopeKind.TOPLEVEL =>
                ConsumeUntilDecl()
                ConsumeUntilAny(normalFuncBodyConsume, targetTokenConsumed: false)
            case ScopeKind.EXTEND_BODY | ScopeKind.STRUCT_BODY | ScopeKind.INTERFACE_BODY | ScopeKind.CLASS_BODY =>
                ConsumeUntilAny(normalDeclConsume, targetTokenConsumed: false)
            case ScopeKind.FUNC_BODY | ScopeKind.MACRO_BODY | ScopeKind.PRIMARY_CONSTRUCTOR_BODY_FOR_CLASS |
                ScopeKind.PRIMARY_CONSTRUCTOR_BODY_FOR_STRUCT | ScopeKind.PROP_MEMBER_GETTER_BODY |
                ScopeKind.PROP_MEMBER_SETTER_BODY =>
                ConsumeUntilAny(normalFuncBodyConsume, targetTokenConsumed: false)
            case ScopeKind.ENUM_BODY =>
                ConsumeUntilAny(normalEnumBodyConsume, targetTokenConsumed: false)
            case _ => ()
        }
    }

    public func ConsumeUntilDeclOrNL(): Unit {
        ConsumeUntilDeclOrNL(TokenKind.SENTINEL)
    }

    public func ConsumeUntilDeclOrNL(kind: TokenKind): Unit {
        skipNL = false
        var flag = false
        while (!Seeing(TokenKind.NL) && !SeeingDecl() && !SeeingMacroCallDecl() && !Seeing(kind)) {
            let consumeResult = ConsumeCommon(flag)
            flag = consumeResult[1]
            if (!consumeResult[0]) {
                break
            }
        }
        if (flag) {
            newlineSkipped = true
        }
        skipNL = true
    }

    public func DetectPrematureEnd(): Bool {
        if (deadlocked || Seeing(TokenKind.END)) {
            Next()
            return true
        } else {
            deadlocked = true
            return false
        }
    }

    public func SeeingCombinator(kinds: Array<TokenKind>): Bool {
        if (kinds.isEmpty() || !Seeing(kinds, skipNewline: false)) {
            return false
        }
        let ahead = lexer.LookAheadViews(kinds.size - 1)
        if (ahead.size + 1 < kinds.size) {
            return false
        }
        var previous = PeekView()
        var index: Int64 = 1
        while (index < kinds.size) {
            let token = ahead[index - 1]
            if (token.kind != kinds[index]) {
                return false
            }
            if (token.Begin().line != previous.Begin().line || token.Begin().column != previous.Begin().column + 1) {
                return false
            }
            previous = token
            index++
        }
        return true
    }

    public func SeeingTokenAndCombinator(kind: TokenKind, cmb: Array<TokenKind>): Bool {
        if (!Seeing(kind) || cmb.isEmpty()) {
            return false
        }
        let ahead = lexer.LookAheadViews(cmb.size)
        if (ahead.size < cmb.size) {
            return false
        }
        var index: Int64 = 0
        while (index < cmb.size) {
            if (ahead[index].kind != cmb[index]) {
                return false
            }
            index++
        }
        index = 1
        while (index < cmb.size) {
            if (ahead[index].Begin().line != ahead[index - 1].Begin().line ||
                ahead[index].Begin().column != ahead[index - 1].Begin().column + 1) {
                return false
            }
            index++
        }
        return true
    }

    public func SkipCombinator(kinds: Array<TokenKind>): Bool {
        if (!SeeingCombinator(kinds)) {
            return false
        }
        var index: Int64 = 0
        while (index < kinds.size) {
            Next()
            index++
        }
        return true
    }

    public func SkipCombinedDoubleArrow(): Bool {
        if (!SeeingCombinator([TokenKind.ASSIGN, TokenKind.GT])) {
            return false
        }
        let begin = PeekView().Begin()
        SkipCombinator([TokenKind.ASSIGN, TokenKind.GT])
        lastView = lexer.stream.synthetic(TokenKind.DOUBLE_ARROW, "=>", begin, begin + 2)
        return true
    }

    public func SkipCombinedBackarrow(): Bool {
        if (!SeeingCombinator([TokenKind.LT, TokenKind.SUB])) {
            return false
        }
        let begin = PeekView().Begin()
        SkipCombinator([TokenKind.LT, TokenKind.SUB])
        lastView = lexer.stream.synthetic(TokenKind.BACKARROW, "<-", begin, begin + 2)
        return true
    }

    public func SeeingDoubleArrow(): Bool {
        return Seeing(TokenKind.DOUBLE_ARROW) || SeeingCombinator([TokenKind.ASSIGN, TokenKind.GT])
    }

    public func SeeingContextualKeyword(): Bool {
        for (kind in GetContextualKeyword()) {
            if (Seeing(kind)) {
                return true
            }
        }
        return false
    }

    public func SeeingKeywordAndOperater(): Bool {
        if (SeeingContextualKeyword()) {
            let ahead = lexer.LookAheadViewsSkipNL(1)
            if (ahead.isEmpty()) {
                return false
            }
            let kind = ahead[0].kind
            if (kind == TokenKind.BITNOT || kind == TokenKind.AT) {
                return false
            }
            if (TokenKindIndex(kind) < TokenKindIndex(TokenKind.WILDCARD)) {
                return true
            }
        }
        return false
    }

    public func SeeingKeywordWithDecl(): Bool {
        let tokenKinds: Array<TokenKind> = [TokenKind.STRUCT, TokenKind.ENUM, TokenKind.PACKAGE,
            TokenKind.IMPORT, TokenKind.CLASS, TokenKind.INTERFACE, TokenKind.FUNC, TokenKind.MACRO,
            TokenKind.TYPE, TokenKind.LET, TokenKind.VAR, TokenKind.EXTEND, TokenKind.MAIN]
        if (SeeingContextualKeyword()) {
            let ahead = lexer.LookAheadViewsSkipNL(1)
            for (kind in tokenKinds) {
                if (ahead[0].kind == kind) {
                    return true
                }
            }
        }
        return false
    }

    public func SeeingSoftKeyword(): Bool {
        return PeekView().kind == TokenKind.FEATURES
    }

    public func SeeingExpr(): Bool {
        let exprFirstTokens: Array<TokenKind> = [
            TokenKind.SUB,
            TokenKind.NOT,
            TokenKind.IF,
            TokenKind.MATCH,
            TokenKind.QUOTE,
            TokenKind.TRY,
            TokenKind.THROW,
            TokenKind.PERFORM,
            TokenKind.RESUME,
            TokenKind.RETURN,
            TokenKind.CONTINUE,
            TokenKind.BREAK,
            TokenKind.FOR,
            TokenKind.WHILE,
            TokenKind.DO,
            TokenKind.SPAWN,
            TokenKind.SYNCHRONIZED,
            TokenKind.LPAREN,
            TokenKind.LCURL,
            TokenKind.LSQUARE,
            TokenKind.THIS,
            TokenKind.SUPER,
            TokenKind.IDENTIFIER,
            TokenKind.UNSAFE,
            TokenKind.WILDCARD,
            TokenKind.VARRAY,
        ]
        if (SeeingAny(exprFirstTokens)) {
            return true
        }
        return SeeingLiteral() || SeeingPrimitiveTypeAndLParen() || SeeingPrimitiveTypeAndDot() ||
            SeeingMacroCall() || SeeingBuiltinAnnotation() || SeeingSoftKeyword()
    }

    public func SeeingBackarrow(): Bool {
        return Seeing(TokenKind.BACKARROW) || SeeingCombinator([TokenKind.LT, TokenKind.SUB])
    }

    public func SkipDoubleArrow(): Bool {
        return Skip(TokenKind.DOUBLE_ARROW) || SkipCombinedDoubleArrow()
    }

    public func SkipBackarrow(): Bool {
        return Skip(TokenKind.BACKARROW) || SkipCombinedBackarrow()
    }

    func CombinedKind(): Option<TokenKind> {
        // A pending lookahead still belongs to the lexer. Leave its newline and
        // adjacency checks to SeeingCombinator until the parser has peeked.
        match (lookView.kind) {
            case TokenKind.SENTINEL | TokenKind.GT | TokenKind.QUEST => ()
            case _ => return None
        }
        if (SeeingCombinator([TokenKind.GT, TokenKind.GT, TokenKind.ASSIGN])) {
            return TokenKind.RSHIFT_ASSIGN
        }
        if (SeeingCombinator([TokenKind.GT, TokenKind.GT])) {
            return TokenKind.RSHIFT
        }
        if (SeeingCombinator([TokenKind.GT, TokenKind.ASSIGN])) {
            return TokenKind.GE
        }
        if (SeeingCombinator([TokenKind.QUEST, TokenKind.QUEST])) {
            return TokenKind.COALESCING
        }
        return None
    }

    func CombinedView(kind: TokenKind): TokenView {
        let begin = PeekView().Begin()
        let text = TokenKindLiteral(kind)
        return lexer.stream.synthetic(kind, text, begin, begin + text.size)
    }

    public func LookupSeenCombinator(): Option<Token> {
        return CombinedKind().map({ kind => CombinedView(kind).materialize() })
    }

    public func SkipAmbiguousToken(): Bool {
        if (let Some(kind) <- CombinedKind()) {
            let token = CombinedView(kind)
            let consumed = match (token.kind) {
                case TokenKind.RSHIFT_ASSIGN => 3
                case _ => 2
            }
            var index: Int64 = 0
            while (index < consumed) {
                Next()
                index++
            }
            lastView = token
            return true
        }
        return false
    }

    public func IsIdentifierOrContextualKeyword(kind: TokenKind): Bool {
        if (kind == TokenKind.IDENTIFIER) {
            return true
        }
        for (contextual in GetContextualKeyword()) {
            if (kind == contextual) {
                return true
            }
        }
        return false
    }

    public func IsPackageIdentifierOrContextualKeyword(kind: TokenKind): Bool {
        return kind == TokenKind.PACKAGE_IDENTIFIER || IsIdentifierOrContextualKeyword(kind)
    }

    public func SeeingIdentifierLike(): Bool {
        return IsIdentifierOrContextualKeyword(PeekView().kind)
    }

    public func SkipKeyWordIdentifier(): Bool {
        for (kind in GetContextualKeyword()) {
            if (Skip(kind)) {
                return true
            }
        }
        return false
    }

    public func SeeingIdentifierAndTargetOp(tokenKinds: Array<TokenKind>): Bool {
        if (!IsIdentifierOrContextualKeyword(PeekView().kind)) {
            return false
        }
        let ahead = lexer.LookAheadViewsSkipNL(1)
        if (ahead.isEmpty()) {
            return false
        }
        for (kind in tokenKinds) {
            if (ahead[0].kind == kind) {
                return true
            }
        }
        return false
    }

    public func SeeingPrimaryIdentifer(): Bool {
        return SeeingIdentifierAndTargetOp(
            [TokenKind.LT, TokenKind.LPAREN, TokenKind.LSQUARE, TokenKind.LCURL]) &&
            LevenshteinDistance(PeekView().Value(), GetPrimaryDeclIdentRawValue()) <= 1u64
    }

    public func SeeingPrimaryConstructor(scopeKind: ScopeKind): Bool {
        return (ScopeKindEquals(scopeKind, ScopeKind.CLASS_BODY) || ScopeKindEquals(scopeKind, ScopeKind.STRUCT_BODY)) &&
            SeeingPrimaryIdentifer()
    }

    public func SeeingInitializer(): Bool {
        return Seeing(TokenKind.INIT)
    }

    public func SeeingFinalizer(): Bool {
        return Seeing([TokenKind.BITNOT, TokenKind.INIT], skipNewline: false)
    }

    public func SeeingInvaildParamListInLambdaExpr(): Bool {
        let validKinds = [TokenKind.COMMA, TokenKind.COLON, TokenKind.DOUBLE_ARROW]
        if (SeeingIdentifierLike() || Seeing(TokenKind.WILDCARD)) {
            let combinedDoubleArrowSize: Int64 = 2
            let tokens = lexer.LookAheadViewsSkipNL(combinedDoubleArrowSize)
            CJC_ASSERT(!tokens.isEmpty())
            for (kind in validKinds) {
                if (tokens[0].kind == kind) {
                    return false
                }
            }
            CJC_ASSERT(combinedDoubleArrow.size == combinedDoubleArrowSize)
            if (tokens.size == combinedDoubleArrow.size) {
                let first = tokens[0]
                if (first.kind != combinedDoubleArrow[0]) {
                    return true
                }
                let second = tokens[1]
                if (second.kind != combinedDoubleArrow[1]) {
                    return true
                }
                if (second.Begin().line == first.Begin().line &&
                    second.Begin().column == first.Begin().column + 1) {
                    return false
                }
            }
        }
        return true
    }

    // C++: Parse/ParserUtils.cpp:734-765 ParserImpl::SeeingInvaildOperaterInLambdaExpr.
    public func SeeingInvaildOperaterInLambdaExpr(): Bool {
        let tokenKinds = [TokenKind.COMMA, TokenKind.COLON, TokenKind.DOUBLE_ARROW]
        if (SeeingIdentifierLike()) {
            let combinedDoubleArrowSize: Int64 = 2
            let lookNum = combinedDoubleArrowSize + 1
            let tokens = lexer.LookAheadViewsSkipNL(lookNum)
            CJC_ASSERT(!tokens.isEmpty())
            if (tokens[0].kind != TokenKind.NOT) {
                return false
            }
            if (tokens.size < 2) {
                return false
            }
            let secondTk = tokens[1]
            if (tokenKinds.contains(secondTk.kind)) {
                return true
            }
            if (tokens.size < lookNum) {
                return false
            }
            let thirdTk = tokens[tokens.size - 1]
            CJC_ASSERT(combinedDoubleArrow.size == combinedDoubleArrowSize)
            if (secondTk.kind != combinedDoubleArrow[0] || thirdTk.kind != combinedDoubleArrow[1]) {
                return false
            }
            if (thirdTk.Begin().line == secondTk.Begin().line &&
                thirdTk.Begin().column == secondTk.Begin().column + 1) {
                return true
            }
        }
        return false
    }

    // C++: Parse/ParserUtils.cpp:767-779 ParserImpl::SeeingAnnotationTrailingClosure.
    public func SeeingAnnotationTrailingClosure(tokenKinds: Array<TokenKind>): Bool {
        if (!SeeingAny([TokenKind.AT, TokenKind.AT_EXCL])) {
            return false
        }
        let tokens = lexer.LookAheadViewsSkipNL(tokenKinds.size + 1)
        let contextual = GetContextualKeyword()
        if (tokens[0].kind == TokenKind.IDENTIFIER || contextual.contains(tokens[0].kind)) {
            return tokens[tokens.size - 1].kind == TokenKind.LSQUARE
        }
        return false
    }

    public func SeeingPrimitiveTypeToken(kind: TokenKind): Bool {
        let idx = TokenKindIndex(kind)
        return idx >= TokenKindIndex(TokenKind.INT8) && idx <= TokenKindIndex(TokenKind.UNIT)
    }

    public func SeeingOperator(): Bool {
        return Seeing(TokenKind.DOT, TokenKind.WILDCARD)
    }

    public func SeeingTypeConvertiblePrimitiveToken(kind: TokenKind): Bool {
        let idx = TokenKindIndex(kind)
        return idx >= TokenKindIndex(TokenKind.INT8) && idx <= TokenKindIndex(TokenKind.RUNE)
    }

    public func SeeingPrimitiveTypeAndLParen(): Bool {
        return SeeingTypeConvertiblePrimitiveToken(PeekView().kind) &&
            Seeing([PeekView().kind, TokenKind.LPAREN])
    }

    public func SeeingPrimitiveTypeAndDot(): Bool {
        return SeeingPrimitiveTypeToken(PeekView().kind) && Seeing([PeekView().kind, TokenKind.DOT])
    }

    public func IsRawIdentifier(identifier: String): Bool {
        if (identifier.size <= "``".size) {
            return false
        }
        return identifier[0] == b'`'
    }

    public func ParseNameFromRawIdentifier(rawIdentifier: String): String {
        return unsafe { String.fromUtf8Unchecked(rawIdentifier.toArray()[1..(rawIdentifier.size - 1)]) }
    }

    func ParseIdentifierFromToken(token: TokenView): SrcIdentifier {
        let begin = token.Begin()
        let end = token.End()
        return ParseIdentifierFromName(token.Value(), begin, end, end.column - begin.column)
    }

    public func ParseIdentifierFromToken(token: Token): SrcIdentifier {
        let len = token.End().column - token.Begin().column
        return ParseIdentifierFromName(token.Value(), token.Begin(), token.End(), len)
    }

    public func ParseIdentifierFromName(
        identifier: String,
        tkPos: Position,
        end: Position,
        len: Int64
    ): SrcIdentifier {
        let isRaw = IsRawIdentifier(identifier)
        let name = if (isRaw) { ParseNameFromRawIdentifier(identifier) } else { identifier }
        let pos = if (isRaw) { tkPos + 1 } else { tkPos }
        let endPos = if (isRaw) { end - 1 } else { end }
        let _ = len
        return SrcIdentifier(name, pos, endPos, isRaw)
    }

    public func ExpectIdentifierWithPos(node: Node): SrcIdentifier {
        if (node.astKind == ASTKind.FUNC_DECL && Skip(TokenKind.MAIN)) {
            return ParseIdentifierFromToken(lastView)
        }
        if (Skip(TokenKind.IDENTIFIER) || SkipKeyWordIdentifier()) {
            return ParseIdentifierFromToken(lastView)
        }
        var pos = INVALID_POSITION
        if (!node.hasBroken) {
            pos = lastView.Begin()
            DiagExpectedIdentifierWithNode(node)
        }
        return SrcIdentifier(INVALID_IDENTIFIER, INVALID_IDENTIFIER, pos, pos, false)
    }

    public func ParseOptionalGeneric(): Option<Generic> {
        if (!Seeing(TokenKind.LT)) {
            return None
        }
        let generic = Generic()
        generic.leftAnglePos = PeekView().Begin()
        Next()
        try (cs = ChainScope(this, generic)) {
            while (!Seeing(TokenKind.END) && !Seeing(TokenKind.GT)) {
                let param = GenericParamDecl()
                try (paramScope = ChainScope(this, param)) {
                    param.identifier = ExpectIdentifierWithPos(param)
                    param.begin = param.identifier.Begin()
                    param.end = param.identifier.End()
                    generic.typeParameters.add(param)
                }
                if (!Skip(TokenKind.COMMA)) {
                    break
                }
            }
            generic.rightAnglePos = ExpectView(TokenKind.GT, "expected '>' after generic parameters").Begin()
            generic.begin = generic.leftAnglePos
            generic.end = generic.rightAnglePos + 1
        }
        return generic
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:1774-1822
    public func ParseGenericParamDecl(): GenericParamDecl {
        let ret = GenericParamDecl()
        try (cs = ChainScope(this, ret)) {
            ret.identifier = ParseIdentifierFromToken(lookView)
            ret.begin = lookView.Begin()
            ret.end = lookView.End()
            Next()
        }
        return ret
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:1785-1822
    public func ParseGeneric(): Generic {
        CJC_ASSERT(lastView.kind == TokenKind.LT)
        let ret = Generic()
        ret.leftAnglePos = lastView.Begin()
        ret.begin = lastView.Begin()
        try (cs = ChainScope(this, ret)) {
            ParseOneOrMoreSepTrailing(
                { commaPos: Position =>
                    if (!ret.typeParameters.isEmpty()) {
                        ret.typeParameters[ret.typeParameters.size - 1].commaPos = commaPos
                    }
                },
                { =>
                    var genericParamDecl: Option<GenericParamDecl> = None
                    if (Seeing(TokenKind.IDENTIFIER) || SeeingContextualKeyword()) {
                        genericParamDecl = Some(ParseGenericParamDecl())
                    } else {
                        if (!ret.TestAttr(Attribute.IS_BROKEN)) {
                            DiagExpectedIdentifierGeneric(ret)
                        }
                        TryConsumeUntilAny([TokenKind.COMMA, TokenKind.GT])
                        ret.EnableAttr(Attribute.IS_BROKEN)
                    }
                    // C++ Next resets lookahead to SENTINEL (ParserUtils.cpp:126), so the
                    // lookView.kind != GT guard at ParseDecl.cpp:1809 is true after a parsed parameter.
                    if (let Some(genericParam) <- genericParamDecl) {
                        ret.typeParameters.add(genericParam)
                    }
                },
                TokenKind.GT)
            if (!Skip(TokenKind.GT)) {
                if (!ret.TestAttr(Attribute.IS_BROKEN)) {
                    ret.end = lastView.End()
                    DiagExpectedRightDelimiter("<", ret.leftAnglePos)
                }
            } else {
                ret.rightAnglePos = lastView.Begin()
                ret.end = lastView.End()
            }
        }
        return ret
    }

    // Inherited and generic bounds must be data types. Keep consuming the
    // bounds so a bad suffix does not swallow the other bounds or the body.
    internal func ParseNonModalBound(owner: Node): Type {
        let bound = ParseType()
        if (let Some(modal) <- bound.modal) {
            DiagnoseUnexpectedLocalMode(modal)
            owner.EnableAttr(Attribute.HAS_BROKEN)
        }
        return bound
    }

    public func ParseGenericUpperBound(genericConstraint: GenericConstraint): Bool {
        var illegalConstraint = false
        if (!Skip(TokenKind.UPPERBOUND)) {
            if (!genericConstraint.TestAttr(Attribute.HAS_BROKEN)) {
                DiagExpectCharacter("'<:'")
                genericConstraint.EnableAttr(Attribute.HAS_BROKEN)
            }
            TryConsumeUntilAny(GetTypeFirst())
            illegalConstraint = true
        } else {
            genericConstraint.operatorPos = lastView.Begin()
        }
        do {
            if (lastView.kind == TokenKind.BITAND) {
                genericConstraint.bitAndPos.add(lastView.Begin())
            }
            let upperBound = ParseNonModalBound(genericConstraint)
            if (!upperBound.TestAttr(Attribute.IS_BROKEN) && upperBound.astKind != ASTKind.THIS_TYPE) {
                genericConstraint.upperBounds.add(upperBound)
            } else {
                if (!genericConstraint.TestAttr(Attribute.HAS_BROKEN)) {
                    DiagExpectedIdentifierGenericConstraint(genericConstraint)
                    genericConstraint.EnableAttr(Attribute.HAS_BROKEN)
                }
                let matched = TryConsumeUntilAny([TokenKind.BITAND])
                illegalConstraint = true
                if (!matched) {
                    break
                }
            }
        } while (Skip(TokenKind.BITAND))
        return illegalConstraint
    }

    public func ParseGenericConstraints(): ArrayList<GenericConstraint> {
        let out = ArrayList<GenericConstraint>()
        do {
            let constraint = GenericConstraint()
            try (cs = ChainScope(this, constraint)) {
                if (lastView.kind == TokenKind.COMMA && !out.isEmpty()) {
                    out[out.size - 1].commaPos = lastView.Begin()
                } else if (lastView.kind == TokenKind.WHERE) {
                    constraint.wherePos = lastView.Begin()
                }
                let refTy = ParseRefType(true)
                constraint.refType = refTy
                SpreadAttrAndConsume(refTy, constraint, [TokenKind.UPPERBOUND])
                let illegalConstraint = ParseGenericUpperBound(constraint)
                if (!illegalConstraint) {
                    constraint.begin = if (constraint.wherePos.IsZero()) { refTy.begin } else { constraint.wherePos }
                    constraint.end = lastView.End()
                    out.add(constraint)
                }
            }
        } while (Skip(TokenKind.COMMA))
        let posRecord = HashMap<String, Position>()
        for (constraint in out) {
            if (let Some(refTy) <- constraint.refType) {
                if (!refTy.ref.identifier.Valid()) {
                    continue
                }
                let typeName = refTy.ref.identifier.Val()
                if (let Some(prePos) <- posRecord.get(typeName)) {
                    DiagDuplicatedItem("type name", typeName, refTy.begin, prePos, " in generic constrain")
                } else {
                    posRecord.add(typeName, refTy.begin)
                }
            }
        }
        return out
    }

    public func ApplyModifiersAndAnnotations(decl: Decl, modifiers: ArrayList<Modifier>, annos: ArrayList<Annotation>): Unit {
        for (modifier in modifiers) {
            decl.modifiers.add(modifier)
            if (let Some(attr) <- GetAttributeByModifier(modifier.modifier)) {
                decl.EnableAttr(attr)
            }
        }
        for (anno in annos) {
            decl.annotations.add(anno)
            if (let Some(funcDecl) <- (decl as FuncDecl)) {
                if (anno.kind == AnnotationKind.INTRINSIC) {
                    funcDecl.EnableAttr(Attribute.INTRINSIC)
                }
                if (anno.kind == AnnotationKind.FASTNATIVE) {
                    funcDecl.isFastNative = true
                }
                if (anno.kind == AnnotationKind.FROZEN) {
                    funcDecl.isFrozen = true
                }
            } else if (let Some(mainDecl) <- (decl as MainDecl)) {
                if (anno.kind == AnnotationKind.INTRINSIC) {
                    mainDecl.EnableAttr(Attribute.INTRINSIC)
                }
                if (anno.kind == AnnotationKind.FASTNATIVE) {
                    mainDecl.isFastNative = true
                }
            } else if (let Some(primaryCtor) <- (decl as PrimaryCtorDecl)) {
                if (anno.kind == AnnotationKind.INTRINSIC) {
                    primaryCtor.EnableAttr(Attribute.INTRINSIC)
                }
                if (anno.kind == AnnotationKind.FASTNATIVE) {
                    primaryCtor.isFastNative = true
                }
            }
        }
        if (!modifiers.isEmpty()) {
            var index: Int64 = 0
            if (!foreignBlockModifiers.isEmpty()) {
                while (index < modifiers.size && modifiers[index].modifier != TokenKind.FOREIGN) {
                    index++
                }
                if (index < modifiers.size) {
                    index++
                }
            }
            if (index < modifiers.size) {
                decl.begin = modifiers[index].begin
            }
        }
        if (!annos.isEmpty() && (decl.begin.IsZero() || annos[0].begin < decl.begin)) {
            decl.begin = annos[0].begin
        }
    }

    func SetUnsafe(node: Node, modifiers!: ArrayList<Modifier> = ArrayList<Modifier>()): Unit {
        var unsafeModifier: Option<Modifier> = None
        for (modifier in modifiers) {
            if (modifier.modifier == TokenKind.UNSAFE) {
                unsafeModifier = modifier
                break
            }
        }
        if (!OptionIsUnsafeBackend(compileOptions.backend)) {
            if (let Some(modifierValue) <- unsafeModifier) {
                DiagUnsafeWillBeIgnored(modifierValue)
                return
            }
        }
        let walker = Walker(node, visitPre: { current: Node =>
            if (let Some(_) <- (current as CallExpr)) {
                current.EnableAttr(Attribute.UNSAFE)
            }
            if (let Some(expr) <- (current as AstOverloadableExpr)) {
                expr.EnableAttr(Attribute.UNSAFE)
            }
            VisitAction.WALK_CHILDREN
        })
        let _ = walker.Walk()
    }

    public func AtTerminator(): Bool {
        return Seeing(TokenKind.END) || Seeing(TokenKind.RCURL) || Seeing(TokenKind.RPAREN) ||
            Seeing(TokenKind.RSQUARE) || Seeing(TokenKind.COMMA) || Seeing(TokenKind.SEMI) || Seeing(TokenKind.NL)
    }

    public func MarkEndFromLast(node: Node): Unit {
        if (!lastView.End().IsZero()) {
            node.end = lastView.End()
        } else {
            node.end = node.begin
        }
    }

    public func FinalizeDeclTree(decl: Decl): Unit {
        FinalizeWasmJsDecl(decl)
        if (let Some(macroDecl) <- (decl as MacroExpandDecl)) {
            if (let Some(inputDecl) <- macroDecl.invocation.decl) {
                FinalizeDeclTree(inputDecl)
            }
        }
        for (member in decl.GetMemberDecls()) {
            FinalizeDeclTree(member)
        }
        MPParserImpl(this).CheckCJMPDecl(decl)
    }
}

public func LevenshteinDistance(source: String, target: String): UInt64 {
    let s = source.toArray()
    let t = target.toArray()
    if (t.isEmpty()) {
        return UInt64(t.size)
    }
    var prev = ArrayList<UInt64>()
    var cur = ArrayList<UInt64>()
    var j: Int64 = 0
    while (j <= t.size) {
        prev.add(UInt64(j))
        cur.add(0)
        j++
    }
    var i: Int64 = 1
    while (i <= s.size) {
        cur[0] = UInt64(i)
        j = 1
        while (j <= t.size) {
            let cost: UInt64 = if (s[i - 1] == t[j - 1]) { 0 } else { 1 }
            let del = prev[j] + 1
            let ins = cur[j - 1] + 1
            let sub = prev[j - 1] + cost
            var best = if (del < ins) { del } else { ins }
            if (sub < best) { best = sub }
            cur[j] = best
            j++
        }
        j = 0
        while (j <= t.size) {
            prev[j] = cur[j]
            j++
        }
        i++
    }
    return prev[t.size]
}
