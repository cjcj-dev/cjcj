macro package check
import std.ast.*

public macro CheckExpr(tokens: Tokens): Tokens {
    let _ = parseExpr(tokens)
    return tokens
}
