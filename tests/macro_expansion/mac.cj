macro package acme::m.macros
import std.ast.*
public macro Identity(tokens: Tokens): Tokens { tokens }
