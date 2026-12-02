package cjcj::ast

public let TOPLEVEL_SCOPE_NAME: String = "a"
public let SCOPE_SEPARATOR: String = "0"
public let SCOPE_NAME_SPLIT: String = "0"
public let CHILD_SCOPE_SEPARATOR: String = "_"

// The historical search sliced one byte at a time. Preserve its boundary
// exception on a non-ASCII byte while scanning ASCII without making slices.
private func ScopeSeparatorIndex(name: String, separator: UInt8, reverse: Bool): Int64 {
    var i = if (reverse) { name.size - 1 } else { 0 }
    while (i >= 0 && i < name.size) {
        let byte = name[i]
        if (byte == separator) { return i }
        if (byte >= 128) { let _ = name[i..i + 1] }
        if (reverse) { i-- } else { i++ }
    }
    return -1
}

public func GetScopeNameWithoutTail(scopeName: String): String {
    let i = ScopeSeparatorIndex(scopeName, b'_', true)
    return if (i < 0) { scopeName } else { scopeName[0..i] }
}

public func GetParentScopeName(scopeName: String): String {
    if (scopeName == "A") { return "" }
    if (scopeName == TOPLEVEL_SCOPE_NAME) { return "A" }
    let i = ScopeSeparatorIndex(scopeName, b'0', true)
    return if (i < 0) { TOPLEVEL_SCOPE_NAME } else { scopeName[0..i] }
}

private func ReplaceScopeSeparator(name: String, i: Int64, separator: UInt8): String {
    let bytes = name.toArray()
    bytes[i] = separator
    return unsafe { String.withRawData(bytes) }
}

public func GetChildScopeName(scopeName: String): String {
    if (ScopeSeparatorIndex(scopeName, b'_', true) < 0) { return scopeName }
    let i = ScopeSeparatorIndex(scopeName, b'_', false)
    return ReplaceScopeSeparator(scopeName, i, b'0')
}

public func GetScopeGate(ctx: ASTContext, scopeName: String): Option<Symbol> {
    return ctx.invertedIndex.GetScopeGate(scopeName).filter { gate => !ctx.IsSymbolDeleted(gate) }
}

public func GetScopeGateName(scopeNameOrGateName: String): String {
    let tail = GetScopeNameWithoutTail(scopeNameOrGateName)
    let i = ScopeSeparatorIndex(tail, b'0', true)
    return if (i < 0) { "" } else { ReplaceScopeSeparator(tail, i, b'_') }
}

public func CopyNodeScopeInfo(target: Node, source: Node): Unit {
    target.scopeName = source.scopeName
    target.scopeLevel = source.scopeLevel
    target.curFile = source.curFile
}
