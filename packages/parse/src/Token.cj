package cjcj::parse

import cjcj::lex.TokenView

public import cjcj::lex.{
    GetContextualKeyword, GetEscapeTokenKinds, INVALID_PRECEDENCE, IsContextualKeyword, IsExperimental, Len,
    Lexer, NUM_TOKENS, StringPart, StringPartKind, StringPartKindIndex, Token, TokenKind, TokenKindIndex,
    TokenKindLiteral, TokenKindValue, TokenPrecedence, TokenVecMap
}

public func ConvertToken(token: Token): String {
    return ConvertToken(token.kind, { => token.Value() })
}

func ConvertToken(token: TokenView): String {
    return ConvertToken(token.kind, { => token.Value() })
}

private func ConvertToken(kind: TokenKind, value: () -> String): String {
    if (kind == TokenKind.END) {
        return "'<EOF>'"
    }
    if (kind == TokenKind.NL) {
        return "'<NL>'"
    }
    if (IsKeyWord(kind)) {
        return "keyword '" + TokenKindLiteral(kind) + "'"
    }
    if (kind == TokenKind.INTEGER_LITERAL || kind == TokenKind.FLOAT_LITERAL) {
        return "literal '" + value() + "'"
    }
    if (kind == TokenKind.BOOL_LITERAL || kind == TokenKind.IDENTIFIER || kind == TokenKind.PACKAGE_IDENTIFIER) {
        return "'" + value() + "'"
    }
    return "'" + TokenKindLiteral(kind) + "'"
}

func IsKeyWord(kind: TokenKind): Bool {
    let kindIndex = TokenKindIndex(kind)
    let int8Index = TokenKindIndex(TokenKind.INT8)
    let identifierIndex = TokenKindIndex(TokenKind.IDENTIFIER)
    return ((kindIndex >= int8Index && kindIndex < identifierIndex) && kind != TokenKind.DOLLAR &&
        kind != TokenKind.UPPERBOUND) || kind == TokenKind.AS || kind == TokenKind.IS
}
