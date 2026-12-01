package cjcj::ast

public let TOPLEVEL_SCOPE_NAME: String = "a"
public let SCOPE_SEPARATOR: String = "0"
public let SCOPE_NAME_SPLIT: String = "0"
public let CHILD_SCOPE_SEPARATOR: String = "_"

public func GetScopeNameWithoutTail(scopeName: String): String {
    let arena = ScopeArena.Global()
    return arena.WithoutTail(arena.LookupOrIntern(scopeName))
}

public func GetParentScopeName(scopeName: String): String {
    let arena = ScopeArena.Global()
    return arena.ScopeName(arena.Parent(arena.LookupOrIntern(scopeName)))
}

public func GetChildScopeName(scopeName: String): String {
    let arena = ScopeArena.Global()
    return arena.ChildScopeName(arena.LookupOrIntern(scopeName))
}

public func GetScopeGate(ctx: ASTContext, scopeName: String): Option<Symbol> {
    return ctx.invertedIndex.scopeGateMap.get(scopeName)
}

public func GetScopeGateName(scopeNameOrGateName: String): String {
    let arena = ScopeArena.Global()
    return arena.GateName(arena.LookupOrIntern(scopeNameOrGateName))
}

public func CopyNodeScopeInfo(target: Node, source: Node): Unit {
    target.scopeName = source.scopeName
    target.scopeLevel = source.scopeLevel
    target.curFile = source.curFile
}
