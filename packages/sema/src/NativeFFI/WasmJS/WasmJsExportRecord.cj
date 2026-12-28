package cjcj::sema.NativeFFI.WasmJS

import cjcj::utils.{IsCJXIDStart, IsXIDContinue}
import std.collection.*
import std.convert.*
import std.sort.*

public let wasmJsHeader = "# cangjie-wasm-js-exports-v1"

public func jsRequire(ok: Bool, reason: String): Unit {
    if (!ok) { throw IllegalArgumentException("wasm32-js: " + reason) }
}

public func jsIdentifier(s: String): Bool {
    var first = true
    for (r in s.runes()) {
        let c = UInt32(r)
        // ECMAScript uses Unicode ID_Start, including compatibility characters which
        // Cangjie's normalization-closed XID tables omit (UAX #31).
        let extra = c == 0x37a || c == 0xe33 || c == 0xeb3 || (c >= 0x309b && c <= 0x309c) ||
            (c >= 0xfc5e && c <= 0xfc63) || (c >= 0xfdfa && c <= 0xfdfb) ||
            (c >= 0xfe70 && c <= 0xfe7e && c % 2 == 0) || (c >= 0xff9e && c <= 0xff9f)
        if (c != 36 && !extra && !(if (first) { IsCJXIDStart(c) } else { IsXIDContinue(c) || c == 0x200c || c == 0x200d })) {
            return false
        }
        first = false
    }
    return !first
}

public func jsRelative(path: String): String {
    jsRequire(!path.isEmpty() && !path.startsWith("/") && !path.contains("\\") && !path.contains(":") &&
        !path.toArray().any { b => b < 32 || b == 127 }, "unsafe provider path " + path)
    let components = ArrayList<String>()
    for (part in path.split("/")) {
        if (part.isEmpty() || part == ".") { continue }
        if (part == "..") {
            jsRequire(!components.isEmpty(), "provider escapes package root: " + path)
            components.remove(at: components.size - 1)
        } else {
            components.add(part)
        }
    }
    jsRequire(!components.isEmpty(), "expected a provider file: " + path)
    return String.join(components.toArray(), delimiter: "/")
}

public func jsValidateSpecifier(s: String): Unit {
    if (s.startsWith("./") || s.startsWith("../")) { jsRelative(s); return }
    // Host module namespaces (node:fs, bun:sqlite) pass to the host resolver.
    // A drive prefix, file URL or embedded source is not a host module identifier.
    var bare = s
    if (let Some(i) <- s.indexOf(":")) {
        let scheme = s[..i]
        jsRequire(scheme.size > 1 && jsIdentifier(scheme) &&
            !["file","data","javascript"].contains(scheme.toAsciiLower()), "unsafe module specifier " + s)
        bare = s[i+1..]
    }
    jsRequire(!bare.isEmpty() && !bare.startsWith(".") && !bare.startsWith("/") && !bare.contains(":") &&
        !bare.contains("\\") && !bare.contains("%") && !bare.contains("?") && !bare.contains("#"), "unsafe module specifier " + s)
    for (part in bare.split("/", removeEmpty: false)) {
        jsRequire(!part.isEmpty() && part != ".." && part != ".", "invalid module specifier " + s)
    }
}

// A global path names the host object that owns the imported member, e.g. globalThis or Intl.
public func jsValidateGlobalPath(s: String): Unit {
    jsRequire(!s.split(".", removeEmpty: false).any { part =>
        !jsIdentifier(part) || jsReserved(part) || jsPrototypeKey(part)
    }, "invalid global path " + s)
}

// These keys reach the prototype chain of a host object instead of a member it owns.
func jsPrototypeKey(s: String): Bool { return ["__proto__", "constructor", "prototype"].contains(s) }

// Operations that access the named property itself.
let jsPropertyOperations = ["read", "write", "get-property", "set-property"]

// Host globals and property accesses use the name as a key on a live host object.
func jsValidateProperty(name: String, host: Bool): Unit {
    jsRequire(!jsPrototypeKey(name) && !(host && name == "eval"), "unsafe JS property " + name)
}

public func jsReserved(s: String): Bool {
    let words = " await break case catch class const continue debugger default delete do else enum export extends false finally for function if implements import in instanceof interface let new null package private protected public return static super switch this throw true try typeof var void while with yield eval arguments "
    return words.contains(" " + s + " ")
}

public func jsAccessor(prefix: String, name: String): String {
    let first = name.runes().next().getOrThrow()
    let head = first.toString()
    return prefix + head.toAsciiUpper() + name[head.size..]
}

let jsScalars = ["Bool", "Byte", "Int8", "UInt8", "Int16", "UInt16", "Int32", "UInt32", "Int64",
    "UInt64", "Float32", "Float64", "String", "Unit", "JSValue", "JSObject"]

public func jsOuter(t: String): String {
    if (let Some(i) <- t.indexOf("<")) { return t[..i] }
    return t
}

public func jsInner(t: String): String { return t[jsOuter(t).size + 1..t.size - 1] }

// func / export-func: package, CJ name, JS name, exact symbol, result, count, (name, type)*.
// member: JS owner, ctor|method|get|set|field, JS name, symbol, result, count, (name, type)*.
// import: provider or global ID, member name, core namespace, import symbol, result, count, (name, type)*.
// Imports may append as=construct|read|write|get|set|method|get-property|set-property|static-method:Class.
// read and write access the member itself; get and set call the accessors of a provider binding object.
// An interface receiver is the first argument of a method or property operation.
// callback: type name, guest invoke, guest release, host invoke, result, count, (name, type)*.
// Excluded members are absent from the resolved description supplied by the frontend.
public class JsOperation {
    public let row: Array<String>
    public let op: String
    public let owner: String
    public let name: String
    public let symbol: String
    public let result: String
    public let params: Array<String>
    public let labels: Array<String>

    init(row: Array<String>, op: String, owner: String, name: String, symbol: String,
        result: String, labels: Array<String>, params: Array<String>) {
        this.row = row
        this.op = op
        this.owner = owner
        this.name = name
        this.symbol = symbol
        this.result = result
        this.labels = labels
        this.params = params
    }

    init(row: Array<String>, op: String, owner: String, name: String) {
        jsRequire(row.size >= 7, "incomplete signature for " + name)
        let count = Int64.tryParse(row[6]) ?? -1
        var width = row.size
        if (op == "import" && row[width-1].startsWith("as=")) {
            let binding = row[width-1].removePrefix("as=")
            jsRequire(["construct","read","write","get","set","method","get-property","set-property"].contains(binding) ||
                (binding.startsWith("static-method:") && jsIdentifier(binding.removePrefix("static-method:"))),
                "invalid provider operation " + binding)
            width--
            if (["read","get"].contains(binding)) { jsRequire(count == 0, "getter takes arguments") }
            if (["read","get","get-property"].contains(binding)) {
                jsRequire(row[5] != "Unit" && !row[5].startsWith("Async<"), "getter must return a value: " + name)
            }
            if (binding == "set" || binding == "write") { jsRequire(count == 1 && row[5] == "Unit", "invalid binding setter") }
            if (binding == "method") { jsRequire(count > 0, "missing method receiver") }
            if (binding == "get-property") { jsRequire(count == 1, "missing property receiver") }
            if (binding == "set-property") { jsRequire(count == 2 && row[5] == "Unit", "invalid property setter") }
        }
        jsRequire(count >= 0 && count == (width - 7) / 2 && (width - 7) % 2 == 0 &&
            count.toString() == row[6], "incorrect parameter count for " + name)
        this.row = row
        this.op = op
        this.owner = owner
        this.name = name
        this.symbol = row[4]
        this.result = row[5]
        this.labels = Array<String>(count, { i => row[7 + 2*i] })
        this.params = Array<String>(count, { i => row[8 + 2*i] })
        let names = HashSet<String>()
        for (label in labels) {
            jsRequire(jsIdentifier(label) && names.add(label), "invalid or duplicate parameter " + label)
        }
    }
}

// Additional descriptor records are compiler conventions, beyond the draft's frozen func row.
// module: exe|dylib [, command-entry]; provider: ID, resolved package identity, specifier.
// global: ID, package identity, dotted path from globalThis of the object owning the imported members.
// export-class: package, CJ name, JS name, release thunk [, stable identity thunk]; export-struct: same, construction thunk.
// export-interface: package, CJ name, JS name. export-var: package, CJ name, JS name, type, getter [, setter].
// overload-group: JS name (or Owner.name). promise/future: alias, value type. features: flag*.
// Async<T> denotes a suspending core call. JSPromise<T> and Future<T> use reference tokens.
public class WasmJsExportRecord <: Equatable<WasmJsExportRecord> {
    public let operations = ArrayList<JsOperation>()
    public let types = HashMap<String, Array<String>>()
    public let providers = HashMap<String, Array<String>>()
    public let globals = HashMap<String, Array<String>>()
    public let groups = HashSet<String>()
    public let copiedTransports = HashSet<String>()
    public let futureResults = HashMap<String,Array<String>>()
    public let features = HashSet<String>()
    public let rows: Array<Array<String>>
    public var mode = "dylib"
    public var entry = "_start"
    public var initialPages: Int64 = 32
    public var maximumPages: Int64 = 512

    private init(rows: Array<Array<String>>) {
        this.rows = rows
        var moduleSeen = false
        var featuresSeen = false
        for (r in rows) {
            match (r[0]) {
                case "module" =>
                    jsRequire(!moduleSeen && (r.size == 2 || r.size == 3) && ["exe", "dylib"].contains(r[1]),
                        "invalid module record")
                    mode = r[1]
                    if (r.size == 3) { jsRequire(mode == "exe", "entry on library"); entry = r[2] }
                    moduleSeen = true
                case "features" =>
                    jsRequire(!featuresSeen && r.size > 1, "invalid features record")
                    for (flag in r[1..]) {
                        if (flag.startsWith("memory=")) {
                            jsRequire(!features.any { k => k.startsWith("memory=") }, "duplicate shared-memory limits")
                            let limits = flag.removePrefix("memory=").split(":", removeEmpty: false)
                            jsRequire(limits.size == 2, "expected memory=initial:maximum")
                            initialPages = Int64.tryParse(limits[0]) ?? -1
                            maximumPages = Int64.tryParse(limits[1]) ?? -1
                            jsRequire(initialPages >= 0 && initialPages <= maximumPages && maximumPages <= 65536 &&
                                flag == "memory=${initialPages}:${maximumPages}", "invalid shared-memory limits")
                        } else {
                            jsRequire(["threads", "jspi", "stack-switching", "eh"].contains(flag), "invalid feature " + flag)
                        }
                        jsRequire(features.add(flag), "duplicate feature " + flag)
                    }
                    jsRequire(features.contains("threads") || !features.any { k => k.startsWith("memory=") },
                        "shared-memory limits require threads")
                    featuresSeen = true
                case "future-result" =>
                    jsRequire(r.size == 5 && !futureResults.contains(r[1]), "invalid future observer record")
                    futureResults.add(r[1], r)
                case "copy-transport" =>
                    jsRequire(r.size == 2 && copiedTransports.add(r[1]), "invalid copy transport")
                case "provider" =>
                    jsRequire(r.size == 4 && jsIdentifier(r[1]) && !providers.contains(r[1]), "invalid provider")
                    jsValidateSpecifier(r[3])
                    providers.add(r[1], r)
                case "global" =>
                    jsRequire(r.size == 4 && jsIdentifier(r[1]) && !globals.contains(r[1]), "invalid global")
                    jsValidateGlobalPath(r[3])
                    globals.add(r[1], r)
                case "overload-group" =>
                    jsRequire(r.size == 2 && groups.add(r[1]), "invalid overload group")
                case "func" | "export-func" =>
                    jsRequire(r.size >= 7, "invalid function")
                    operations.add(JsOperation(r, "func", "", r[3]))
                case "member" =>
                    jsRequire(r.size >= 7 && ["ctor","method","static-method","get","set","field"].contains(r[2]), "invalid member")
                    let excluded = r.size % 2 == 0 && r[r.size-1] == "Invisible"
                    let member = JsOperation(if (excluded) { r[..r.size-1] } else { r }, r[2], r[1], r[3])
                    if (!excluded) { operations.add(member) }
                case "import" =>
                    jsRequire(r.size >= 7, "invalid import")
                    operations.add(JsOperation(r, "import", r[1], r[2]))
                case "callback" =>
                    jsRequire(r.size >= 7, "invalid callback")
                    addType(r[1], r)
                    operations.add(JsOperation(r, "callback", r[1], r[1]))
                case "type-ref" =>
                    jsRequire(r.size == 4, "invalid boundary type reference")
                    addType(r[3], r)
                case "export-class" | "export-struct" | "export-interface" =>
                    let size: Int64 = if (r[0] == "export-interface") { 4 } else { 5 }
                    jsRequire(r.size == size || (r[0] != "export-interface" && r.size == 6), "invalid " + r[0])
                    addType(r[3], r)
                case "export-var" =>
                    jsRequire(r.size == 6 || r.size == 7, "invalid global")
                    jsRequire(jsIdentifier(r[3]), "invalid variable name")
                    operations.add(JsOperation(r, "func", "", jsAccessor("get", r[3]), r[5], r[4], [], []))
                    if (r.size == 7) {
                        operations.add(JsOperation(r, "func", "", jsAccessor("set", r[3]), r[6], "Unit", ["value"], [r[4]]))
                    }
                case "promise" | "future" =>
                    jsRequire(r.size == 3, "invalid promise/future alias")
                    addType(r[1], r)
                case _ => throw IllegalArgumentException("wasm32-js: unknown record " + r[0])
            }
        }
        validate()
    }

    private func addType(name: String, r: Array<String>): Unit {
        jsRequire(jsIdentifier(name) && !jsReserved(name) && !types.contains(name) && !jsScalars.contains(name) &&
            !["Array","Option","JSArray","JSPromise","Future","Async","CPointer"].contains(name), "invalid or duplicate type " + name)
        types.add(name, r)
    }

    public func resolveType(t: String, depth!: Int64 = 0): String {
        jsRequire(depth < 32, "recursive or excessively nested type " + t)
        if (let Some(r) <- types.get(t)) {
            if (r[0] == "future" || r[0] == "promise") {
                let base = if (r[0] == "future") { "Future" } else { "JSPromise" }
                return base + "<" + resolveType(r[2], depth: depth+1) + ">"
            }
            return t
        }
        if (jsScalars.contains(t)) { return t }
        let base = jsOuter(t)
        jsRequire(t.endsWith(">") && t.size > base.size + 2, "unknown boundary type " + t)
        let arg = jsInner(t)
        if (base == "CPointer") {
            jsRequire(jsIdentifier(arg), "invalid pointee " + arg)
            return t
        }
        if (base == "Array") {
            jsRequire(arg == "Byte" || arg == "UInt8", "unsupported array " + t)
            return t
        }
        jsRequire(["Option","JSArray","Future","JSPromise","Async"].contains(base), "unknown boundary type " + t)
        return base + "<" + resolveType(arg, depth: depth+1) + ">"
    }

    func observable(t: String): Array<String> {
        let base = jsOuter(t)
        match (base) {
            case "Option" => return ["null", "undefined"].concat(observable(jsInner(t)))
            case "JSValue" => return ["*"]
            case "Unit" => return ["undefined"]
            case "Bool" => return ["boolean"]
            case "String" => return ["string"]
            case "Int64" | "UInt64" => return ["bigint"]
            case "Array" => return ["bytes"]
            case "JSArray" => return ["array"]
            case "CPointer" => return ["pointer"]
            case "JSObject" => return ["object","bytes","array","pointer","class","function","promise"]
            case "Future" | "JSPromise" => return ["promise"]
            case _ => ()
        }
        if (let Some(r) <- types.get(t)) {
            if (r[0] == "callback") { return ["function"] }
            // A reference may become a structural value. Recheck overloads with
            // the producer's actual representation when linking the manifests.
            if (r[0] == "export-class" || r[0] == "type-ref") { return ["class:" + t] }
            return ["object","bytes","array","pointer","class","function","promise"]
        }
        return ["number"]
    }

    private func overlaps(left: String, right: String): Bool {
        for (a in observable(resolveType(left))) {
            for (b in observable(resolveType(right))) {
                if (a == b || a == "*" || b == "*" || (a == "class" && b.startsWith("class:")) ||
                    (b == "class" && a.startsWith("class:"))) { return true }
            }
        }
        return false
    }

    private func validate(): Unit {
        let helpers = ["init","load","dispose","byteView","allocateByteView","getWasmMemory","then",
            "Instance","LoadOptions","CangjieWasmInitOptions","CangjieWasmInput","ByteView","OwnedByteView","WasmPointer"]
        let publicNames = HashSet<String>(helpers)
        if (mode == "exe") { publicNames.add("run") }
        let bindings = HashSet<String>()
        let grouped = HashMap<String, ArrayList<JsOperation>>()
        let usedGroups = HashSet<String>()
        for ((name, _) in types) {
            jsRequire(publicNames.add(name), "reserved name " + name)
            resolveType(name)
        }
        for (f in operations) {
            let result = resolveType(f.result)
            jsRequire(!result.contains("<Async<") && !(jsOuter(result) == "Async" &&
                !["func","method","static-method","import"].contains(f.op)), "invalid suspending signature " + f.name)
            jsRequire(!(jsOuter(result) == "Future" && ["import","callback"].contains(f.op)), "Future is a guest result")
            for (t in f.params) {
                let param = resolveType(t)
                jsRequire(!param.contains("Async<") && !param.contains("Future<") && param != "Unit",
                    "unsupported parameter type " + param)
            }
            if (f.op == "import") {
                let host = globals.contains(f.owner)
                let operation = f.row[f.row.size - 1]
                jsRequire(host != providers.contains(f.owner), "unknown or ambiguous import owner " + f.owner)
                jsRequire(if (host) { jsIdentifier(f.name) && operation != "as=get" && operation != "as=set" } else {
                    operation != "as=write" }, "invalid provider operation for " + f.name)
                let binding = if (operation.startsWith("as=")) { operation.removePrefix("as=") } else { "" }
                if (host || jsPropertyOperations.contains(binding)) { jsValidateProperty(f.name, host) }
                if (binding.startsWith("static-method:")) { jsValidateProperty(binding.removePrefix("static-method:"), host) }
                jsRequire(bindings.add(f.row[3] + "\t" + f.symbol), "invalid import " + f.symbol)
                continue
            }
            if (f.op == "callback") {
                jsRequire(bindings.add("env\t" + f.symbol), "duplicate callback import " + f.symbol)
                continue
            }
            jsRequire(jsIdentifier(f.name), "invalid JS name " + f.name)
            let key = if (f.owner.isEmpty()) { f.name } else { f.owner + "." + f.name }
            if (f.owner.isEmpty()) {
                jsRequire(!jsReserved(f.name) && !publicNames.contains(f.name), "reserved or colliding export " + f.name)
            } else {
                let owner = types.get(f.owner) ?? throw IllegalArgumentException("unknown member owner " + f.owner)
                jsRequire(owner[0].startsWith("export-"), "invalid member owner")
                if (owner[0] == "export-class") {
                    jsRequire(f.name != "release" && f.name != "dispose" && f.op != "field" &&
                        !(f.op == "static-method" && ["name","length","prototype","caller","arguments"].contains(f.name)) && (f.name == "constructor") == (f.op == "ctor"),
                        "invalid class member " + key)
                } else if (owner[0] == "export-struct") {
                    jsRequire(f.op == "field", "invalid struct field " + key)
                } else {
                    jsRequire(["get","set","method"].contains(f.op) && bindings.add("env\t" + f.symbol), "invalid interface member " + key)
                }
                if (f.op == "ctor") { jsRequire(f.result == f.owner, "incorrect constructor result") }
                if (f.op == "get" || f.op == "field") { jsRequire(f.params.isEmpty(), "getter or field takes arguments") }
                if (f.op == "set") { jsRequire(f.params.size == 1 && f.result == "Unit", "invalid setter") }
            }
            let previous = grouped.get(key) ?? ArrayList<JsOperation>()
            for (p in previous) {
                if ((p.op == "get" && f.op == "set") || (p.op == "set" && f.op == "get")) { continue }
                jsRequire(groups.contains(key) && p.op == f.op && ["func","method","static-method","ctor"].contains(f.op) &&
                    f.row[0] != "export-var" && p.row[0] != "export-var" && f.symbol != p.symbol, "duplicate export " + key)
                var disjoint = p.params.size != f.params.size
                if (!disjoint) {
                    for (i in 0..p.params.size) {
                        if (!overlaps(p.params[i], f.params[i])) { disjoint = true; break }
                    }
                }
                jsRequire(disjoint, "ambiguous overload " + key)
                usedGroups.add(key)
            }
            previous.add(f)
            grouped.add(key, previous)
        }
        for ((key, entries) in grouped) {
            for (f in entries where f.op == "set") {
                jsRequire(entries.size == 2 && entries.any { g =>
                    g.op == "get" && resolveType(g.result) == resolveType(f.params[0])
                }, "setter without matching getter " + key)
            }
        }
        for ((symbol, _) in futureResults) {
            jsRequire(operations.any { f => f.symbol == symbol && resolveType(f.result).contains("Future<") },
                "unknown future producer " + symbol)
        }
        for (key in groups) { jsRequire(usedGroups.contains(key), "unused overload group " + key) }
    }

    public static func Parse(source: String): WasmJsExportRecord {
        let lines = source.replace("\r\n", "\n").split("\n", removeEmpty: false)
        jsRequire(!lines.isEmpty() && lines[0] == wasmJsHeader, "invalid export header or unsupported version")
        let rows = ArrayList<Array<String>>()
        for (i in 1..lines.size) {
            if (i == lines.size - 1 && lines[i].isEmpty()) { continue }
            jsRequire(!lines[i].isEmpty(), "empty record on line ${i+1}")
            let fields = lines[i].split("\t", removeEmpty: false)
            for (s in fields) {
                jsRequire(!s.isEmpty() && !s.toArray().any { b => b < 32 || b == 127 }, "invalid field on line ${i+1}")
            }
            if (fields.size > 1 && fields[0] == "features") { sort(fields[1..]) }
            rows.add(fields)
        }
        // Keep field order within each struct: the construction thunk consumes it positionally.
        // All other descriptor ordering is independent of frontend traversal order.
        func orderKey(r: Array<String>): String {
            if (r.size >= 3 && r[0] == "member" && r[2] == "field") { return String.join(r[..3], delimiter: "\t") }
            return String.join(r, delimiter: "\t")
        }
        sort(rows, stable: true, by: { a: Array<String>, b: Array<String> => orderKey(a).compare(orderKey(b)) })
        return WasmJsExportRecord(rows.toArray())
    }

    public operator func ==(other: WasmJsExportRecord): Bool { Serialize() == other.Serialize() }
    public operator func !=(other: WasmJsExportRecord): Bool { !(this == other) }

    public func Serialize(): String {
        let lines = ArrayList<String>([wasmJsHeader])
        for (r in rows) { lines.add(String.join(r, delimiter: "\t")) }
        return String.join(lines.toArray(), delimiter: "\n") + "\n"
    }
}
