package cjcj.plugin

import std.collection.*
import std.convert.*

func arrayJson(values: Array<String>): String { "[" + String.join(values, delimiter: ",") + "]" }

func objectJson(fields: Array<(String, String)>): String {
    "{" + String.join(fields.map({ pair => PluginQuote(pair[0]) + ":" + pair[1] }), delimiter: ",") + "}"
}

func expressions(args: Array<IrExpr>): String {
    arrayJson(args.map({ e => objectJson([("op", PluginQuote(e.op)), ("value", PluginQuote(e.value)),
        ("owner", PluginQuote(e.owner)), ("args", expressions(e.args))]) }))
}

private func encodeSpan(s: Span): String {
    objectJson([("file", PluginQuote(s.file)), ("startLine", s.startLine.toString()), ("startCol", s.startCol.toString()),
        ("endLine", s.endLine.toString()), ("endCol", s.endCol.toString())])
}

func encodeDiagnostic(d: Diagnostic): String {
    let severity = match (d.severity) {
        case Severity.ERROR => "error"
        case Severity.WARNING => "warning"
        case Severity.NOTE => "note"
    }
    let related = d.related.map({ r => objectJson([("span", encodeSpan(r.span)), ("message", PluginQuote(r.message))]) })
    let fixes = d.fixes.map({ f =>
        let edits = f.edits.map({ e => objectJson([("span", encodeSpan(e.span)), ("replacement", PluginQuote(e.replacement))]) })
        objectJson([("title", PluginQuote(f.title)), ("edits", arrayJson(edits))])
    })
    objectJson([("severity", PluginQuote(severity)), ("code", PluginQuote(d.code)), ("message", PluginQuote(d.message)),
        ("span", encodeSpan(d.span)), ("related", arrayJson(related)), ("fixes", arrayJson(fixes)),
        ("hint", d.hint.map({ s => PluginQuote(s) }) ?? "null")])
}

func descriptor(meta: PluginMeta, stages: Int64): String {
    let specs = meta.options.map({ spec =>
        let kind = match (spec.kind) {
            case OptionType.BOOL => "BOOL"
            case OptionType.INT => "INT"
            case OptionType.STRING => "STRING"
        }
        objectJson([("name", PluginQuote(spec.name)), ("kind", PluginQuote(kind)),
            ("defaultVal", PluginQuote(spec.defaultVal)), ("required", spec.required.toString()),
            ("doc", PluginQuote(spec.doc))])
    })
    let incremental = match (meta.incremental) {
        case IncrementalMode.INPUT_HASHED => true
        case IncrementalMode.FULL_REBUILD => false
    }
    objectJson([("protocol", "2"), ("abiVersion", meta.abiVersion.toString()), ("id", PluginQuote(meta.id)),
        ("version", PluginQuote(meta.version)), ("priority", meta.priority.toString()), ("stages", stages.toString()),
        ("incremental", incremental.toString()), ("options", arrayJson(specs))])
}

func readMap(json: PluginJson): HashMap<String, String> {
    match (json) {
        case PluginJson.Obj(obj) =>
            let result = HashMap<String, String>()
            for ((k, v) in obj) { result[k] = v.stringValue() }
            result
        case _ => throw IllegalArgumentException("expected JSON object")
    }
}

func str(j: PluginJson, key: String): String { j.required(key).stringValue() }

func readSpan(j: PluginJson): Span {
    Span(str(j, "file"), Int32(j.required("startLine").numberValue()), Int32(j.required("startCol").numberValue()),
        Int32(j.required("endLine").numberValue()), Int32(j.required("endCol").numberValue()))
}

private func constant(j: PluginJson): ConstValue {
    match (str(j, "kind")) {
        case "bool" => ConstValue.BOOL(str(j, "value") == "true")
        case "int" =>
            let raw = str(j, "value")
            try { ConstValue.INT(Int64.parse(raw)) } catch (_: Exception) { ConstValue.IDENT(raw) }
        case "float" =>
            let raw = str(j, "value")
            try { ConstValue.FLOAT(Float64.parse(raw)) } catch (_: Exception) { ConstValue.IDENT(raw) }
        case "string" => ConstValue.STRING(str(j, "value"))
        case "list" => ConstValue.LIST(j.list("items").toArray().map({ item => constant(item) }))
        case _ => ConstValue.IDENT(str(j, "value"))
    }
}

private func annotation(j: PluginJson): AnnotationInfo {
    let args = HashMap<String, ConstValue>()
    let positional = ArrayList<ConstValue>()
    for (arg in j.list("args")) {
        let name = str(arg, "name")
        if (name.isEmpty()) { positional.add(constant(arg)) } else { args[name] = constant(arg) }
    }
    AnnotationInfo(str(j, "name"), args, positional.toArray(), readSpan(j.required("span")))
}

func encodeType(t: TypeRef): String {
    objectJson([("name", PluginQuote(t.name)), ("mangledName", PluginQuote(t.mangledName)),
        ("typeArgs", arrayJson(t.typeArgs.map({ item => encodeType(item) }))),
        ("isGeneric", t.isGeneric.toString())])
}

func readType(j: PluginJson): TypeRef {
    TypeRef(str(j, "name"), mangledName: j.field("mangledName")?.stringValue() ?? "",
        typeArgs: j.list("typeArgs").toArray().map({ item => readType(item) }),
        isGeneric: j.field("isGeneric")?.boolValue() ?? false)
}

func symbol(j: PluginJson): SymbolRef {
    SymbolRef(str(j, "id"), str(j, "name"), str(j, "qualifiedName"), str(j, "mangledName"), str(j, "kind"),
        str(j, "signature"), readSpan(j.required("span")), j.list("annotations").toArray().map({ a => annotation(a) }),
        j.list("paramTypes").toArray().map({ t => readType(t) }), readType(j.required("returnType")),
        readMap(j.required("pluginMeta")))
}
