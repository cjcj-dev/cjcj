package cjcj::frontend

import cjcj::ast.*
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::meta_transformation.PluginContext
import cjcj::option.OSType
import cjcj::parse.Parser
import std.collection.*
import std.convert.*
import std.sort.sort

func JsonArray(values: Array<String>): String { "[" + String.join(values, delimiter: ",") + "]" }

func JsonObject(fields: Array<(String, String)>): String {
    "{" + String.join(fields.map({ pair => PluginQuote(pair[0]) + ":" + pair[1] }), delimiter: ",") + "}"
}

func PluginLocation(sm: SourceManager, node: Node): String {
    let p = node.begin
    let q = node.end
    JsonObject([("file", PluginQuote(sm.GetSource(p.fileID).path)), ("startLine", max(p.line, 0).toString()),
        ("startCol", max(p.column, 0).toString()), ("endLine", max(q.line, 0).toString()),
        ("endCol", max(q.column, 0).toString())])
}

private func SanitizeNumericLiteral(raw: String, isFloat: Bool): String {
    let cleaned = raw.replace("_", "")
    if (isFloat) {
        let isHex = cleaned.startsWith("0x") || cleaned.startsWith("0X")
        for (suffix in ["f16", "f32", "f64"]) {
            if (cleaned.endsWith(suffix)) {
                let stem = cleaned[..cleaned.size - suffix.size]
                if (!isHex || stem.contains("p") || stem.contains("P")) {
                    return stem
                }
            }
        }
        return cleaned
    }
    for (suffix in ["i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64"]) {
        if (cleaned.endsWith(suffix)) {
            return cleaned[..cleaned.size - suffix.size]
        }
    }
    return cleaned
}

private func PluginConstant(name: String, expr: Expr): String {
    var kind = "ident"
    var value = expr.ToString()
    var items = "[]"
    if (let Some(lit) <- (expr as LitConstExpr)) {
        kind = match (lit.kind) {
            case LitConstKind.STRING => "string"
            case LitConstKind.BOOL => "bool"
            case LitConstKind.INTEGER => "int"
            case LitConstKind.FLOAT => "float"
            case _ => "ident"
        }
        value = match (lit.kind) {
            case LitConstKind.INTEGER => SanitizeNumericLiteral(lit.stringValue, false)
            case LitConstKind.FLOAT => SanitizeNumericLiteral(lit.stringValue, true)
            case _ => lit.stringValue
        }
    } else if (let Some(u) <- (expr as UnaryExpr) && u.op == TokenKind.SUB &&
        (let Some(lit) <- u.expr.flatMap({ e => e as LitConstExpr }))) {
        kind = match (lit.kind) {
            case LitConstKind.INTEGER => "int"
            case LitConstKind.FLOAT => "float"
            case _ => "ident"
        }
        value = match (lit.kind) {
            case LitConstKind.INTEGER => "-" + SanitizeNumericLiteral(lit.stringValue, false)
            case LitConstKind.FLOAT => "-" + SanitizeNumericLiteral(lit.stringValue, true)
            case _ => "-" + lit.stringValue
        }
    } else if (let Some(list) <- (expr as ArrayLit)) {
        kind = "list"
        items = JsonArray(list.children.toArray().map({ e => PluginConstant("", e) }))
    }
    JsonObject([("name", PluginQuote(name)), ("kind", PluginQuote(kind)), ("value", PluginQuote(value)), ("items", items)])
}

private func PluginAnnotations(sm: SourceManager, d: Decl): String {
    let annotations = d.GetAnnotationsOrNone() ?? return "[]"
    let items = ArrayList<String>()
    for (anno in annotations) {
        let args = ArrayList<String>()
        for (arg in anno.args) {
            if (let Some(e) <- arg.expr) { args.add(PluginConstant(arg.name.Val(), e)) }
        }
        items.add(JsonObject([("name", PluginQuote(anno.identifier.Val())), ("span", PluginLocation(sm, anno)),
            ("args", JsonArray(args.toArray()))]))
    }
    JsonArray(items.toArray())
}

// Custom annotations can disappear during desugaring. Preserve their original
// arguments even when the producer has no plugin and only the consumer checks it.
func PreservePluginAnnotations(sm: SourceManager, d: Decl): Unit {
    if (let Some(annotations) <- d.GetAnnotationsOrNone()) {
        for (a in annotations where a.kind == AstAnnotationKind.CUSTOM) {
            let meta = PluginMetadata(d)
            meta["cjcj.annotations"] = PluginAnnotations(sm, d)
            meta["cjcj.span"] = PluginLocation(sm, d)
            break
        }
    }
    for (member in d.GetMemberDecls()) { PreservePluginAnnotations(sm, member) }
}

// Reject true cycles (which would infinite-loop), while allowing deep non-cyclic
// types to degrade into opaque truncated references instead of aborting hooks.
private func CheckPluginTypeCycles(t: Ty): Bool {
    if (!t.HasTypeChildren()) { return false }
    let path = HashSet<Int64>()
    var exceedsDepth = false
    func visit(node: Ty, depth: Int64): Unit {
        if (!node.HasTypeChildren()) { return }
        if (!path.add(node.objectId)) { throw IllegalArgumentException("cyclic plugin type: " + node.name) }
        if (depth >= 64) {
            exceedsDepth = true
            path.remove(node.objectId)
            return
        }
        for (i in 0..node.TypeArgCount()) { visit(node.TypeArgAt(i), depth + 1) }
        if (let Some(u) <- (node as UnionTy)) { for (item in u.tys) { visit(item, depth + 1) } }
        if (let Some(s) <- (node as IntersectionTy)) { for (item in s.tys) { visit(item, depth + 1) } }
        path.remove(node.objectId)
    }
    visit(t, 0)
    exceedsDepth
}

private func SafePluginTypeName(t: Ty, depth: Int64, maxDepth: Int64): String {
    if (!t.HasTypeChildren()) { return t.String() }
    if (depth >= maxDepth) { return t.name + "<...>" }
    if (t.TypeArgCount() == 0) { return t.String() }
    let args = Array<String>(t.TypeArgCount(), { i => SafePluginTypeName(t.TypeArgAt(i), depth + 1, maxDepth) })
    return t.name + "<" + String.join(args, delimiter: ", ") + ">"
}

func PluginSignature(t: Ty): String {
    let deep = CheckPluginTypeCycles(t)
    if (deep) { SafePluginTypeName(t, 0, 64) } else { t.String() }
}

private func EncodePluginType(t: Ty, depth: Int64, maxDepth: Int64): String {
    let mangled = Ty.GetDeclPtrOfTy(Some(t)).map({ decl => decl.mangledName }) ?? ""
    if (depth >= maxDepth || !t.HasTypeChildren()) {
        let display = if (depth >= maxDepth && t.HasTypeChildren()) {
            SafePluginTypeName(t, 0, 12)
        } else {
            t.String()
        }
        return JsonObject([("name", PluginQuote(display)), ("typeArgs", "[]"),
            ("isGeneric", t.HasGeneric().toString()), ("mangledName", PluginQuote(mangled))])
    }
    let args = Array<String>(t.TypeArgCount(), { i => EncodePluginType(t.TypeArgAt(i), depth + 1, maxDepth) })
    let display = if (CheckPluginTypeCycles(t)) { SafePluginTypeName(t, 0, 64) } else { t.String() }
    JsonObject([("name", PluginQuote(display)), ("typeArgs", JsonArray(args)), ("isGeneric", t.HasGeneric().toString()),
        ("mangledName", PluginQuote(mangled))])
}

func PluginType(ty: Option<Ty>): String {
    let t = ty ?? return #"{ "name":"" }"#
    // The SDK accepts JSON depth 32. A parameter starts at depth 4, each
    // typeArgs array/object adds two levels, and leaf fields need one more.
    // Reject cyclic types, and emit an opaque truncated ref past depth 13 so
    // unrelated deeply nested types never abort the plugin hook.
    let _ = CheckPluginTypeCycles(t)
    EncodePluginType(t, 0, 13)
}

func PluginMetadata(d: Decl): HashMap<String, String> {
    if (let Some(meta) <- d.pluginMeta) { return meta }
    let meta = HashMap<String, String>()
    d.pluginMeta = Some(meta)
    meta
}

func WritePluginMeta(d: Decl, patch: PluginJson): Unit {
    let name = patch.text("name")
    if (name.startsWith("cjcj.") || d.TestAttr(Attribute.IMPORTED)) {
        throw IllegalArgumentException("cannot write metadata " + name)
    }
    PluginMetadata(d)[name] = patch.text("value")
}

func PluginSymbol(sm: SourceManager, d: Decl, id: String, fallbackPkg: String, extra!: String = ""): String {
    let meta = d.pluginMeta ?? HashMap<String, String>()
    let keys = ArrayList<String>(meta.keys())
    sort(keys)
    let values = ArrayList<(String, String)>()
    for (key in keys where !key.startsWith("cjcj.")) { values.add((key, PluginQuote(meta[key]))) }
    let name = d.identifier.Val()
    let pkg = if (d.fullPackageName.isEmpty()) { fallbackPkg } else { d.fullPackageName }
    let owner = d.outerDecl.map({ parent => parent.identifier.Val() + "." }) ?? ""
    let params = ArrayList<String>()
    var result = PluginType(None)
    if (let Some(t) <- d.GetTy() && (let Some(ft) <- (t as FuncTy))) {
        for (param in ft.paramTys) { params.add(PluginType(Some(param))) }
        result = PluginType(Some(ft.retTy))
    } else if (let Some(fn) <- (d as FuncDecl) && (let Some(body) <- fn.funcBody)) {
        for (list in body.paramLists) {
            for (param in list.params) {
                params.add(JsonObject([("name", PluginQuote(param.typeNode.map({ n => n.ToString() }) ?? ""))]))
            }
        }
        result = JsonObject([("name", PluginQuote(body.retType.map({ n => n.ToString() }) ?? ""))])
    }
    let json = JsonObject([("id", PluginQuote(id)), ("name", PluginQuote(name)),
        ("qualifiedName", PluginQuote(pkg + "." + owner + name)), ("mangledName", PluginQuote(d.mangledName)),
        ("kind", PluginQuote(ASTKindName(d.astKind))), ("signature", PluginQuote(d.GetTy().map(PluginSignature) ?? "")),
        ("span", meta.get("cjcj.span") ?? PluginLocation(sm, d)),
        ("annotations", meta.get("cjcj.annotations") ?? PluginAnnotations(sm, d)),
        ("paramTypes", JsonArray(params.toArray())), ("returnType", result), ("pluginMeta", JsonObject(values.toArray()))])
    json[..json.size - 1] + extra + "}"
}

func PluginImports(ci: CompilerInstance, pkg: Package): ArrayList<Package> {
    let result = ArrayList<Package>()
    for (dep in ci.importManager.getOrThrow().GetAllImportedPackages() where
        !dep.fullPackageName.startsWith("std.") && dep.fullPackageName != pkg.fullPackageName) {
        result.add(dep)
    }
    result
}

// A plugin may target a declaration with no source-level use. Retain the
// corresponding external rows through the AST-to-CHIR declaration barrier.
func PreparePluginImports(ci: CompilerInstance, pkg: Package): Unit {
    for (dep in PluginImports(ci, pkg)) {
        for (file in dep.files) {
            for (d in file.decls where !d.TestAttr(Attribute.GENERIC)) {
                d.isUsedImports = true
                for (m in d.GetMemberDecls() where !m.TestAttr(Attribute.GENERIC)) { m.isUsedImports = true }
            }
        }
    }
}

class PluginSnapshot {
    let decls = HashMap<String, Decl>()
    private let ids = HashMap<Decl, String>()
    private let records = ArrayList<String>()
    private let calls = ArrayList<String>()
    private var cached: Option<PluginPayload> = None
    private let sm: SourceManager
    private let pkg: Package

    init(ci: CompilerInstance, pkg: Package, parse: Bool) {
        this.pkg = pkg
        sm = ci.GetSourceManager()
        let stack = ArrayList<Decl>()
        let _ = Walker(pkg, visitPre: { node: Node =>
            if (let Some(d) <- (node as Decl)) {
                if (d is FuncDecl || d is MainDecl) { stack.add(d) }
                if (!d.identifier.Val().isEmpty() || d is MainDecl) { add(d) }
            }
            if (!parse && !stack.isEmpty() && (let Some(c) <- (node as CallExpr)) &&
                (let Some(target) <- CallTarget(c))) {
                let caller = add(stack[stack.size - 1])
                let callee = add(target)
                let types = c.args.toArray().map({ arg => PluginType(arg.expr.flatMap({ e => e.GetTy() })) })
                calls.add(JsonObject([("caller", PluginQuote(caller)), ("callee", PluginQuote(callee)),
                    ("span", PluginLocation(sm, c)), ("argTypes", JsonArray(types))]))
            }
            VisitAction.WALK_CHILDREN
        }, visitPost: { node: Node =>
            if (node is FuncDecl || node is MainDecl) { stack.remove(at: stack.size - 1) }
            VisitAction.WALK_CHILDREN
        }).Walk()
        if (!parse) {
            for (dep in PluginImports(ci, pkg)) {
                for (file in dep.files) {
                    for (decl in file.decls) {
                        add(decl)
                        for (m in decl.GetMemberDecls()) { add(m) }
                    }
                }
            }
        }
    }

    private func add(d: Decl): String {
        if (let Some(id) <- ids.get(d)) { return id }
        let id = records.size.toString()
        ids[d] = id
        decls[id] = d
        if (!d.TestAttr(Attribute.IMPORTED) && let Some(_) <- d.GetAnnotationsOrNone()) {
            let meta = PluginMetadata(d)
            if (!meta.contains("cjcj.annotations")) {
                meta["cjcj.annotations"] = PluginAnnotations(sm, d)
                meta["cjcj.span"] = PluginLocation(sm, d)
            }
        }
        records.add(PluginSymbol(sm, d, id, pkg.fullPackageName))
        id
    }

    func payload(): PluginPayload {
        if (let Some(result) <- cached) { return result }
        let result = PluginPayload(",\"declarations\":" + JsonArray(records.toArray()) +
            ",\"calls\":" + JsonArray(calls.toArray()))
        cached = Some(result)
        result
    }

    func writeMeta(key: String, patch: PluginJson): Unit {
        let d = decls[key]
        WritePluginMeta(d, patch)
        // Keep IDs, imported declarations and call sites intact for the next hook.
        records[Int64.parse(key)] = PluginSymbol(sm, d, key, pkg.fullPackageName)
        cached = None
    }
}

// Return whether a structural edit invalidated the stage's declaration handles.
func RunAstHook(ci: CompilerInstance, pkg: Package, p: ProtocolPlugin, ctx: PluginContext, id: String, parse: Bool,
    snapshot: PluginSnapshot): Bool {
    let reply = p.request(if (parse) { "on-parse" } else { "on-sema" }, ctx, snapshot.payload())
    ReportPluginReply(ci.diag, id, reply)
    var index = 0i64
    for (patch in reply.list("patches")) {
        let op = patch.text("op")
        let key = patch.text("id")
        let source = patch.text("value")
        if (op == "meta") { snapshot.writeMeta(key, patch); continue }
        if (!parse) { throw IllegalArgumentException("source edit outside generator") }
        let file = "generated${index}.cj"
        index++
        match (op) {
            case "file" => AddPluginSource(ci, pkg, id, patch.text("name"), source)
            case "decl" => AddPluginSource(ci, pkg, id, file, source)
            case "member" =>
                let target = snapshot.decls[key]
                let header = if (let Some(gen) <- target.GetGeneric() && !gen.typeParameters.isEmpty()) {
                    let params = gen.ToString()
                    let whereClause = if (gen.genericConstraints.isEmpty()) {
                        ""
                    } else {
                        " where " + String.join(gen.genericConstraints.toArray().map({ c => c.ToString() }), delimiter: ", ")
                    }
                    "extend" + params + " " + target.identifier.Val() + params + whereClause
                } else {
                    "extend " + target.identifier.Val()
                }
                AddPluginSource(ci, pkg, id, file, header + " {\n" + source + "\n}")
            case "body" =>
                let fn = (snapshot.decls[key] as FuncDecl) ?? throw IllegalArgumentException("expected function")
                let targetBody = fn.funcBody ??
                    throw IllegalArgumentException("cannot replace body of function without body")
                if (let None <- targetBody.body) {
                    throw IllegalArgumentException("cannot replace body of bodyless declaration")
                }
                let body = if (source.trimAscii().startsWith("{")) { source } else { "{\n" + source + "\n}" }
                let text = "func placeholder() " + body
                let sm = ci.GetSourceManager()
                let fid = sm.AddSource("__plugins__/${pkg.fullPackageName}/${id}/${file}", text)
                let beforeErrors = ci.diag.GetErrorCount()
                let parser = Parser(fid, text, ci.diag.AsBasicDiagnosticEngine(), sm)
                    .EnableCustomAnno()
                    .SetWasmJsInteropEnabled(ci.invocation.globalOptions.target.os == OSType.JS)
                parser.SetCompileOptions(ci.invocation.globalOptions)
                let ast = parser.ParseTopLevel()
                if (ci.diag.GetErrorCount() != beforeErrors || ast.decls.isEmpty()) {
                    throw IllegalArgumentException("failed to parse replacement body")
                }
                let dummy = (ast.decls[0] as FuncDecl) ??
                    throw IllegalArgumentException("failed to parse replacement body")
                let newBody = dummy.funcBody.flatMap({ b => b.body }) ??
                    throw IllegalArgumentException("failed to parse replacement body")
                targetBody.body = Some(newBody)
            case _ => throw IllegalArgumentException("invalid declaration edit")
        }
    }
    return index != 0
}
