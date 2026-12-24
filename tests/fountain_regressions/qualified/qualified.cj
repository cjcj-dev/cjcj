macro package demo::example.macros
import std.ast.*
public macro Identity(attr: Tokens, input: Tokens): Tokens { input }
