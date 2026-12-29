macro package modaldef

import std.ast.*

public macro RoundTrip(input: Tokens): Tokens {
    FuncDecl(input).toTokens()
}
