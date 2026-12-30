package cjcj::frontend

import cjcj::ast.{ASTKind, Attribute as AstAttr, Decl, FuncDecl, MainDecl, Package}
import cjcj::chir.*
import cjcj::meta_transformation.PluginContext
import std.collection.*
import std.convert.*

func RunIrHook(ci: CompilerInstance, arena: ChirArenaPackage, p: ProtocolPlugin, ctx: PluginContext,
    id: String, pre: Bool): Unit {
    for (pkg in ci.GetSourcePackages() where pkg.fullPackageName == arena.name) {
        let view = PluginIr(ci, pkg, arena)
        let reply = p.request(if (pre) { "on-chir-pre-opt" } else { "on-chir-post-opt" }, ctx, view.summary())
        ReportPluginReply(ci.diag, id, reply)
        if (ci.diag.GetErrorCount() == 0) { view.apply(reply) }
    }
}

private func StableKey(name: String): Int32 {
    var key = 0i64
    for (b in name.toArray()) { key = (key * 31 + Int64(b)) & 0x7fffffff }
    Int32(key)
}

// Keep the source interface available for sema. A consumer without the
// lowering plugin must never link a call with the original calling convention.
private func LoweredName(d: Decl, hidden: String): String {
    "@" + d.mangledName + "$plugin$" + StableKey(hidden).toString()
}

private func DirectCall(body: ChirFuncArena, e: ExprId): Option<FuncId> {
    if (body.IsDeleted(e)) { return None }
    let kind = ArenaExprKind(body.ReadExpr(e).kind)
    if (kind != ExprKind.APPLY && kind != ExprKind.TRY_APPLY) { return None }
    let v = body.Operand(e, 0)
    if (ArenaValueTag(v) != ARENA_FUNCTION) { return None }
    Some(body.ReadValue(v).meta)
}

private class PluginIr {
    let arena: ChirArenaPackage
    let types: ChirTypeArena
    let sm: SourceManager
    let decls = HashMap<FuncId, Decl>()
    let calls = HashMap<String, (FuncId, ExprId)>()
    let local = HashSet<FuncId>()
    let changed = HashSet<FuncId>()

    init(ci: CompilerInstance, pkg: Package, arena: ChirArenaPackage) {
        this.arena = arena
        types = arena.typeArena
        sm = ci.GetSourceManager()
        let names = HashMap<String, Decl>()
        func collect(d: Decl): Unit {
            if (d is FuncDecl || d is MainDecl) {
                names["@" + d.mangledName] = d
                if (let Some(hidden) <- d.pluginMeta.flatMap({ m => m.get("cjcj.hidden") })) {
                    names[LoweredName(d, hidden)] = d
                }
            }
            if (let Some(mainDecl) <- (d as MainDecl) && (let Some(fn) <- mainDecl.desugarDecl)) {
                names["@" + fn.mangledName] = fn
            }
            for (member in d.GetMemberDecls()) { collect(member) }
        }
        let pkgs = PluginImports(ci, pkg)
        pkgs.add(pkg)
        for (source in pkgs) {
            for (file in source.files) {
                for (d in file.decls) { collect(d) }
            }
        }
        for (i in 0..arena.FunctionCount()) {
            let row = types.ReadFunction(i)
            let d = names.get(text(row.name)) ?? continue
            decls[i] = d
            if (row.defined && arena.HasBody(i) && d.fullPackageName == pkg.fullPackageName) { local.add(i) }
        }
    }

    func text(id: StrId): String { if (id == ARENA_INVALID_ID) { "" } else { types.ReadString(id) } }

    func summary(): String {
        let symbols = ArrayList<String>()
        let sites = ArrayList<String>()
        for (i in 0..arena.FunctionCount()) {
            let d = decls.get(i) ?? continue
            let extra = if (local.contains(i)) {
                let key = StableKey(d.mangledName)
                let hidden = d.pluginMeta.flatMap({ m => m.get("cjcj.hidden") }) ?? "[]"
                ",\"stableKey\":${key},\"hidden\":" + hidden
            } else { "" }
            symbols.add(PluginSymbol(sm, d, i.toString(), arena.name, extra: extra))
            if (!local.contains(i)) { continue }
            let body = arena.GetBody(i).getOrThrow()
            for (e in 0..body.ExprCount()) {
                let callee = DirectCall(body, e) ?? continue
                if (!decls.contains(callee)) { continue }
                let id = "${i}.${e}"
                calls[id] = (i, e)
                sites.add(JsonObject([("id", PluginQuote(id)), ("caller", PluginQuote(i.toString())),
                    ("callee", PluginQuote(callee.toString()))]))
            }
        }
        ",\"declarations\":" + JsonArray(symbols.toArray()) + ",\"calls\":" + JsonArray(sites.toArray())
    }

    func resolve(name: String): ChirTypeId {
        match (name) {
            case "Int32" => return types.GetInt32Ty()
            case "Int64" => return types.GetInt64Ty()
            case "Bool" => return types.GetBoolTy()
            case "Unit" => return types.GetUnitTy()
            case _ => ()
        }
        for (i in 0..types.DefinitionCount()) {
            let d = types.ReadDefinition(i)
            let shortName = text(d.sourceName)
            if (name != shortName && name != text(d.packageName) + "." + shortName) { continue }
            if (d.typeId == ARENA_INVALID_ID) { continue }
            return if (IsClass(types, d.typeId)) { types.GetRefTy(d.typeId) } else { d.typeId }
        }
        throw IllegalArgumentException("unresolved plugin type " + name)
    }

    func params(id: FuncId): ArrayList<PluginJson> {
        let json = decls[id].pluginMeta.flatMap({ m => m.get("cjcj.hidden") }) ?? "[]"
        PluginJsonReader(("{\"params\":" + json + "}").toArray()).parse().list("params")
    }

    private func vtableImplReferences(implId: FuncId, targetId: FuncId): Bool {
        if (implId == targetId) { return true }
        let body = arena.GetBody(implId) ?? return false
        for (e in 0..body.ExprCount()) {
            if (DirectCall(body, e) == Some(targetId)) { return true }
        }
        false
    }

    private func isVirtualOrOverride(id: FuncId): Bool {
        if (let Some(d) <- decls.get(id)) {
            if (d.TestAnyAttr(AstAttr.OPEN, AstAttr.ABSTRACT, AstAttr.OVERRIDE) ||
                d.TestAnyAttr(AstAttr.REDEF, AstAttr.DEFAULT, AstAttr.INTERFACE_IMPL)) {
                return true
            }
            if (let Some(outer) <- d.outerDecl && outer.astKind == ASTKind.INTERFACE_DECL) {
                return true
            }
        }
        let row = types.ReadFunction(id)
        let checkChirAttr = { attr: Attribute =>
            let idx = AttributeIndex(attr)
            if (idx < 64) { (row.attrBits & (1u64 << UInt64(idx))) != 0u64 }
            else { (row.attrHigh & (1u64 << UInt64(idx - 64))) != 0u64 }
        }
        if (checkChirAttr(Attribute.VIRTUAL) || checkChirAttr(Attribute.ABSTRACT) ||
            checkChirAttr(Attribute.OVERRIDE)) {
            return true
        }
        for (defId in 0..types.DefinitionCount()) {
            let def = types.ReadDefinition(defId)
            for (vi in 0..def.vtables.len) {
                let vt = types.ReadVTable(types.DeclarationIdAt(def.vtables, vi))
                for (mi in 0..vt.methods.len) {
                    let vm = types.ReadVirtualMethod(types.DeclarationIdAt(vt.methods, mi))
                    if (vm.implementation == ARENA_INVALID_ID) { continue }
                    if (vtableImplReferences(vm.implementation, id)) {
                        return true
                    }
                }
            }
        }
        false
    }

    func appendParam(id: FuncId, name: String, ty: String): Unit {
        if (isVirtualOrOverride(id)) {
            throw IllegalArgumentException("cannot append hidden parameter to virtual/override/interface method " +
                decls[id].identifier.Val())
        }
        let list = params(id)
        let items = ArrayList<String>()
        for (p in list) {
            if (p.text("name") == name) { throw IllegalArgumentException("duplicate parameter " + name) }
            items.add(JsonObject([("name", PluginQuote(p.text("name"))), ("type", PluginQuote(p.text("type")))]))
        }
        items.add(JsonObject([("name", PluginQuote(name)), ("type", PluginQuote(ty))]))
        arena.AppendHiddenParameter(id, name, resolve(ty))
        PluginMetadata(decls[id])["cjcj.hidden"] = JsonArray(items.toArray())
        changed.add(id)
    }

    func localId(p: PluginJson): FuncId {
        let id = UInt32.parse(p.text("id"))
        if (!local.contains(id)) { throw IllegalArgumentException("invalid function handle") }
        id
    }

    func apply(reply: PluginJson): Unit {
        let edits = reply.list("patches")
        for ((id, d) in decls where !local.contains(id) && d.pluginMeta.isSome()) {
            let row = types.ReadFunction(id)
            let hidden = params(id)
            if (hidden.isEmpty()) { continue }
            // Only the first lowering pass needs to materialize external parameters.
            if (text(row.name) == "@" + d.mangledName) {
                for (p in hidden) { arena.AppendHiddenParameter(id, p.text("name"), resolve(p.text("type"))) }
                changed.add(id)
            }
        }
        for (p in edits) {
            // Never export an unlowered AST as the inlinable body of edited CHIR.
            let op = p.text("op")
            if (op != "meta") {
                let owner = match (op) {
                    case "append" | "rewrite" | "replace" => calls[p.text("id")][0]
                    case _ => localId(p)
                }
                if (let Some(fn) <- (decls[owner] as FuncDecl)) { fn.isInline = false }
            }
            match (op) {
                case "param" => appendParam(localId(p), p.text("name"), p.text("value"))
                case "meta" => WritePluginMeta(decls[localId(p)], p)
                case _ => ()
            }
        }
        for (p in edits) {
            match (p.text("op")) {
                case "param" | "meta" => ()
                case "before" | "after" => PluginBody(this, localId(p)).wrap(p)
                case "append" | "rewrite" | "replace" =>
                    let (id, e) = calls[p.text("id")]
                    PluginBody(this, id).rewrite(e, p)
                case _ => throw IllegalArgumentException("invalid IR edit")
            }
        }
        if (!changed.isEmpty()) { syncSignatures() }
    }

    func syncSignatures(): Unit {
        for (id in changed) {
            let d = decls[id]
            var row = types.ReadFunction(id)
            let lowered = LoweredName(d, d.pluginMeta.getOrThrow()["cjcj.hidden"])
            row.name = types.InternString(lowered)
            row.linkageName = types.InternString(lowered[1..])
            types.SetFunction(id, row)
        }
        for (i in 0..arena.FunctionCount()) {
            let body = arena.GetBody(i) ?? continue
            for (j in 0..body.ValueCount()) {
                let v = body.ValueIdAt(j)
                if (ArenaValueTag(v) != ARENA_FUNCTION) { continue }
                let id = body.ReadValue(v).meta
                if (!changed.contains(id)) { continue }
                body.UpdateValueType(v, types.ReadFunction(id).signature)
                for (k in 0..body.ReadValue(v).userLen) {
                    let e = body.User(v, k)
                    if (DirectCall(body, e) != Some(id) ||
                        body.FirstSuccessor(e) != types.ReadType(types.ReadFunction(id).signature).argLen) {
                        throw IllegalArgumentException("unpatched use of " + decls[id].identifier.Val())
                    }
                }
            }
        }
    }
}

private class PluginBody {
    let view: PluginIr
    let id: FuncId
    let body: ChirFuncArena
    let types: ChirTypeArena

    init(view: PluginIr, id: FuncId) {
        this.view = view
        this.id = id
        body = view.arena.GetBody(id).getOrThrow()
        types = view.types
    }

    func wrap(p: PluginJson): Unit {
        let root = body.ReadGroup(body.RootGroup())
        let expr = p.list("args")[0]
        if (p.text("op") == "before") {
            emit(body.ReadBlock(root.entry).firstExpr, expr)
        } else {
            // Only instrument normal exits of this function, never returns
            // from a nested lambda or an exceptional edge.
            for (e in 0..body.ExprCount() where !body.IsDeleted(e) &&
                ArenaExprKind(body.ReadExpr(e).kind) == ExprKind.EXIT &&
                body.ReadBlock(body.ReadLink(e).parent).group == body.RootGroup()) {
                emit(e, expr)
            }
        }
    }

    func functionValue(target: FuncId): ValId {
        body.CreateValue(ARENA_FUNCTION, types.ReadFunction(target).signature, meta: target)
    }

    func accepts(target: FuncId, args: Array<ValId>): Bool {
        let sig = types.ReadFunction(target).signature
        if (Int64(types.ReadType(sig).argLen) != args.size + 1) { return false }
        for (i in 0..args.size) {
            if (types.TypeArgument(sig, UInt32(i)) != body.ReadValue(args[i]).typeId) { return false }
        }
        true
    }

    func resolve(name: String, args: Array<ValId>, method: Bool): FuncId {
        var found = ARENA_INVALID_ID
        for (i in 0..view.arena.FunctionCount()) {
            let row = types.ReadFunction(i)
            let shortName = view.text(row.sourceName)
            let owner = if (row.owner == ARENA_INVALID_ID) { "" } else {
                view.text(types.ReadDefinition(row.owner).sourceName) + "."
            }
            if (method && owner.isEmpty()) { continue }
            if (name != shortName && name != view.text(row.packageName) + "." + owner + shortName) { continue }
            if (!accepts(i, args)) { continue }
            if (found != ARENA_INVALID_ID) { throw IllegalArgumentException("ambiguous IR call " + name) }
            found = i
        }
        if (found == ARENA_INVALID_ID) { throw IllegalArgumentException("unresolved IR call " + name) }
        found
    }

    func returnType(fn: FuncId): ChirTypeId {
        let sig = types.ReadFunction(fn).signature
        types.TypeArgument(sig, types.ReadType(sig).argLen - 1)
    }

    func rewrite(e: ExprId, p: PluginJson): Unit {
        let args = ArrayList<ValId>()
        if (p.text("op") == "append") {
            for (i in 1u32..body.FirstSuccessor(e)) { args.add(body.Operand(e, i)) }
        }
        for (arg in p.list("args")) { args.add(emit(e, arg)) }
        let values = args.toArray()
        let target = if (p.text("op") == "replace") {
            resolve(p.text("name"), values, false)
        } else { DirectCall(body, e).getOrThrow() }
        let result = body.ReadExpr(e).result
        if (!accepts(target, values) || (result != ARENA_INVALID_ID && returnType(target) != body.ReadValue(result).typeId)) {
            throw IllegalArgumentException("call signature mismatch for " + view.text(types.ReadFunction(target).name))
        }
        body.RewriteApply(e, functionValue(target), values)
    }

    func emit(at: ExprId, expr: PluginJson): ValId {
        let value = expr.text("value")
        let op = expr.text("op")
        if (op == "param") {
            if (expr.text("owner") != id.toString()) { throw IllegalArgumentException("foreign parameter") }
            let root = body.ReadGroup(body.RootGroup())
            let span = ArenaSpan(start: root.paramStart, len: root.paramLen)
            let params = view.params(id)
            for (i in 0..params.size where params[i].text("name") == value) {
                return body.IdAt(span, root.paramLen - UInt32(params.size - i))
            }
            throw IllegalArgumentException("unknown hidden parameter " + value)
        }
        let location = body.ReadExpr(at).packedLoc
        if (op == "method" || op == "static") {
            let args = expr.list("args").toArray().map({ arg => emit(at, arg) })
            let fn = resolve(value, args, op == "method")
            let result = body.CreateValue(ARENA_LOCAL, returnType(fn))
            body.InsertBefore(at, ExprKind.APPLY, [functionValue(fn)].concat(args), result: result,
                payload: [0u64, UInt64(ARENA_INVALID_ID), 0u64], loc: location)
            return result
        }
        let ty = match (op) {
            case "i32" => types.GetInt32Ty()
            case "i64" => types.GetInt64Ty()
            case "bool" => types.GetBoolTy()
            case "string" => view.resolve("String")
            case _ => throw IllegalArgumentException("invalid IR expression")
        }
        let constant = match (op) {
            case "string" => types.InternStringConstant(ty, value)
            case "bool" => types.InternBoolConstant(ty, value == "true")
            case "i32" => types.InternIntConstant(ty, Int64(Int32.parse(value)))
            case _ => types.InternIntConstant(ty, Int64.parse(value))
        }
        let result = body.CreateValue(ARENA_LOCAL, ty)
        let literal = body.CreateValue(ARENA_LITERAL, ty, meta: constant)
        body.InsertBefore(at, ExprKind.CONSTANT, [literal], result: result, loc: location)
        result
    }
}
