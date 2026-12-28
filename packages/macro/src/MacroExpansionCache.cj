package cjcj::macro_pkg

import std.collection.*
import std.env.getVariable
import std.sync.Mutex

// FileInfo.lastModificationTime has second precision on Linux. Read the
// nanosecond fields from stat, including ctime and inode for atomic replaces.
// The supported 64-bit layouts match Stat in utils/FileUtil.cj.
@When[(os == "Linux" && (arch == "x86_64" || arch == "aarch64")) || (os == "macOS" && arch == "aarch64")]
foreign func stat(path: CString, buf: CPointer<UInt64>): Int32
@When[os == "macOS" && arch == "x86_64"]
foreign func stat64(path: CString, buf: CPointer<UInt64>): Int32

@When[(os == "Linux" || os == "macOS") && (arch == "x86_64" || arch == "aarch64")]
func macroLibraryVersion(path: String): String {
    if (path.isEmpty()) { return "" }
    var result = ""
    try (name = unsafe { LibC.mallocCString(path) }.asResource(),
        buf = LibC.malloc<UInt64>(count: 32).asResource()) {
        unsafe {
            if (name.value.isNull() || buf.value.isNull()) { return "" }
            @When[os == "macOS" && arch == "x86_64"]
            let rc = stat64(name.value, buf.value)
            @When[os != "macOS" || arch != "x86_64"]
            let rc = stat(name.value, buf.value)
            if (rc != 0) { return "" }
            // device, inode, size, mtime (seconds, ns), ctime (seconds, ns)
            @When[os == "Linux"]
            let fields = [0, 1, 6, 11, 12, 13, 14]
            @When[os == "macOS"]
            let fields = [0, 1, 12, 6, 7, 8, 9]
            for (index in fields) { result += buf.value.read(index).toString() + "/" }
        }
    }
    return result
}

@When[(os != "Linux" && os != "macOS") || (arch != "x86_64" && arch != "aarch64")]
func macroLibraryVersion(_: String): String { "" }

private func keyField(key: StringBuilder, value: String): Unit {
    key.append(value.size.toString() + ":")
    key.append(value)
}

private func keyPosition(key: StringBuilder, pos: Position): Unit {
    key.append(pos.fileID.toString() + "," + pos.line.toString() + "," + pos.column.toString())
    key.append(if (pos.isCurFile) { "+" } else { "-" })
}

private func keyTokens(key: StringBuilder, tokens: ArrayList<Token>): Unit {
    key.append(tokens.size.toString() + "/")
    for (token in tokens) {
        key.append(TokenKindIndex(token.kind).toString() + "," + token.delimiterNum.toString())
        key.append(if (token.isSingleQuote) { "s" } else { "d" })
        key.append(if (token.commentForMacroDebug) { "c" } else { "t" })
        keyField(key, token.Value())
        keyPosition(key, token.Begin())
        keyPosition(key, token.End())
    }
}

// Use the full, length-delimited input for equality. Token.== compares only
// positions, and the wire representation loses end positions and escape info.
private func expansionKey(call: MacroCall, remote: Bool): String {
    let key = StringBuilder()
    let inv = call.RequireInvocation()
    for (value in [call.libPath, call.libraryVersion, call.packageName, call.methodName,
        call.GetFullName(), call.GetIdentifier()]) { keyField(key, value) }
    key.append(if (remote) { "worker" } else { "native" })
    key.append(if (inv.hasAttr) { "attr" } else { "plain" })
    keyPosition(key, call.GetBeginPos())
    keyPosition(key, call.GetEndPos())
    keyPosition(key, inv.macroCallDiagInfo.identifierPos)
    keyTokens(key, inv.args)
    keyTokens(key, inv.attrs)
    return key.toString()
}

func independentExpansion(call: MacroCall): Bool {
    return !call.usedContext && call.parentMacroCall.isNone() && call.children.isEmpty() &&
        call.parentNames.isEmpty() && call.childMessages.isEmpty() && call.items.isEmpty() &&
        call.assertParents.isEmpty() && call.pendingReports.isEmpty() && !call.isForInterpolation
}

// Native macros can also read clocks, files or globals without calling any
// host API. Only callers who know the macro is deterministic can opt it in.
// CJCJ_MACRO_PURE is a comma-separated list of package.identifier names.
class MacroExpansionCache {
    private let lock = Mutex()
    private let entries = HashMap<String, Array<Token>>()
    private let slots: Array<String>
    private var next: Int64 = 0
    private var hits: Int64 = 0
    private var misses: Int64 = 0
    private var generation: Int64 = 0

    init(capacity: Int64) { slots = Array<String>(capacity, repeat: "") }

    func Lookup(call: MacroCall, remote: Bool, pure: Array<String>): Bool {
        call.cacheKey = ""
        if (pure.isEmpty() || call.libPath.isEmpty() || call.methodName.isEmpty() ||
            call.packageName.isEmpty() || !independentExpansion(call) || call.status == MacroEvalStatus.FAIL ||
            !pure.contains(call.packageName + "." + call.GetIdentifier())) { return false }
        let version = macroLibraryVersion(call.libPath)
        if (version.isEmpty() || version != call.libraryVersion) { return false }
        let key = expansionKey(call, remote)
        let found = synchronized(lock) {
            call.cacheGeneration = generation
            let value = entries.get(key)
            if (value.isSome()) { hits++ } else { misses++ }
            value
        }
        if (let Some(tokens) <- found) {
            let output = call.RequireInvocation().newTokens
            output.clear()
            for (token in tokens) { output.add(token) }
            call.status = MacroEvalStatus.SUCCESS
            call.isDataReady = true
            return true
        }
        call.cacheKey = key
        return false
    }

    func Store(call: MacroCall): Unit {
        let key = call.cacheKey
        call.cacheKey = ""
        if (key.isEmpty() || !call.isDataReady || call.status == MacroEvalStatus.FAIL ||
            !independentExpansion(call) || call.libraryVersion != macroLibraryVersion(call.libPath)) { return }
        let tokens = call.RequireInvocation().newTokens
        if (MacroExpandFailed(tokens)) { return }
        let snapshot = tokens.toArray()
        synchronized(lock) {
            if (generation != call.cacheGeneration || entries.contains(key)) { return }
            // FIFO replacement keeps the hit path read-only apart from counters.
            if (!slots[next].isEmpty()) { entries.remove(slots[next]) }
            slots[next] = key
            next = (next + 1) % slots.size
            entries[key] = snapshot
        }
    }

    func Clear(): Unit {
        synchronized(lock) {
            generation++
            entries.clear()
            for (i in 0..slots.size) { slots[i] = "" }
            next = 0
            hits = 0
            misses = 0
        }
    }

    func Stats(): (Int64, Int64, Int64) {
        synchronized(lock) { return (hits, misses, entries.size) }
    }
}

let expansionCache = MacroExpansionCache(2048)

func pureMacroNames(): Array<String> {
    let names = getVariable("CJCJ_MACRO_PURE") ?? ""
    return if (names.isEmpty()) { Array<String>() } else { names.split(",") }
}

// Hits, eligible misses and resident entries. Clear also invalidates in-flight inserts.
public func MacroExpansionCacheStats(): (Int64, Int64, Int64) { expansionCache.Stats() }
public func ClearMacroExpansionCache(): Unit { expansionCache.Clear() }
