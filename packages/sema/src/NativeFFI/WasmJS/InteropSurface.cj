package cjcj::sema.NativeFFI.WasmJS

import cjcj::ast.{ASTMode, Attribute, ClassLikeTy, ClassTy, Decl, DiagnoseRefactor, FuncDecl, FuncTy, InterfaceDecl, Package, PropDecl, StructDecl, StructTy, Ty, VarDecl, WasmJsAnnotationInfo, WasmJsGlobal}
import cjcj::basic.{DiagKindRefactor, DiagnosticEngine, SourceManager}
import cjcj::option.{GlobalOptions, OutputMode, WasmJsBinding, WasmJsInterop}
import std.collection.*

func annotation(d: Decl): WasmJsAnnotationInfo {
    for (a in d.annotations) {
        if (let Some(info) <- a.wasmJsInfo) { return info }
    }
    return WasmJsAnnotationInfo()
}

private func symbolPart(s: String): String { return s.size.toString() + "_" + s }

private func coreScalar(t: String): Bool {
    return ["Unit","Bool","Byte","Int8","UInt8","Int16","UInt16","Int32","UInt32","Int64","UInt64",
        "Float32","Float64"].contains(t) || t.startsWith("CPointer<")
}

private let readOnlyModule = "module exports are read-only; use global to write property "

private struct PendingBinding {
    PendingBinding(let kind: String, let decl: Decl, let symbol: String, let result: String,
        let parameters: Array<String>, let suspends!: Bool = false) {}
}

public class WasmJsSurface {
    private let lines = ArrayList<String>([wasmJsHeader])
    private let pending = ArrayList<PendingBinding>()
    private let packages = ArrayList<String>()
    private let providers = HashMap<String,String>()
    private let names = HashSet<String>()
    private let groups = HashSet<String>()
    private var asyncCalls = false
    // Threaded JSPI adapters wrap every exported function and class method (jsCoreSuspends).
    private var allCallsSuspend = false
    private var manifest = ""
    private let foreignClasses = JsForeignBridges()
    private let classes = JsClassBridges()
    private let structs = JsStructBridges()
    private let values = JsValueBridges()
    private let futures = JsFutureResults()
    private let classNames = HashSet<String>()
    private let externalTypes = HashSet<Decl>()

    private func exportedType(d: Decl): String {
        let name = annotation(d).name ?? d.identifier.Val()
        classNames.add(name)
        if (d.TestAttr(Attribute.IMPORTED) && externalTypes.add(d)) {
            row(["type-ref", d.fullPackageName, d.identifier.Val(), name])
        }
        return name
    }

    public func Prepare(pkg: Package, _: DiagnosticEngine, _: SourceManager): Unit {
        let bridges = HashSet<Int64>()
        foreignClasses.prepare(pkg)
        PrepareWasmJsGlobals(pkg)
        classes.prepare(pkg, bridges)
        futures.prepare(pkg, bridges)
        structs.prepare(pkg, bridges)
        values.prepare(pkg, bridges)
    }

    private func boundaryType(t: Ty): String {
        if ((t as ClassLikeTy).flatMap({ j => j.commonDecl }).map({ d => d.TestAttr(Attribute.JS_IMPORT) }) ?? false) {
            return "JSObject"
        }
        if (t.IsString()) { return "String" }
        if (t.TypeArgCount() == 1 && (t.IsStructArray() || t.IsCoreOptionType())) {
            return (if (t.IsCoreOptionType()) { "Option" } else { "Array" }) + "<" + boundaryType(t.TypeArgAt(0)) + ">"
        }
        if (let Some(d) <- (t as ClassTy).flatMap({ cl => cl.declPtr })) {
            if (d.identifier.Val() == "Future" && t.TypeArgCount() == 1 && d.fullPackageName == "std.core") {
                let future = "Future<" + boundaryType(t.TypeArgAt(0)) + ">"
                classNames.add(future)
                return future
            }
            if (d.TestAttr(Attribute.JS_EXPORT)) { return exportedType(d) }
        }
        if (let Some(d) <- (t as StructTy).flatMap({ st => st.declPtr })) {
            if (d.TestAttr(Attribute.JS_EXPORT)) { return exportedType(d) }
        }
        return t.String()
    }

    private func copiedBoundary(t: String): Bool {
        if (!t.startsWith("Option<")) { return copiedValue(t) }
        let inner = jsInner(t)
        return inner == "JSObject" || (!inner.startsWith("Future<") && classNames.contains(inner)) ||
            copiedValue(t) || copiedBoundary(inner)
    }

    private func boundaryValue(t: String): Bool { return t == "JSObject" || coreScalar(t) || classNames.contains(t) || copiedBoundary(t) }

    private func classMembers(pkg: String, d: Decl, owner: String, stem: String): Unit {
        let release = stem + "_release"
        let identity = stem + "_identity"
        classNames.add(owner)
        row(["export-class",pkg,d.identifier.Val(),owner,release,identity])
        for (entry in classes.entries[d]) {
            let f = entry.function
            if (entry.kind == "identity") {
                pending.add(PendingBinding("identity", f, identity, "UInt32", [owner]))
                pending.add(PendingBinding("release", f, release, "Unit", [owner]))
                continue
            }
            let info = annotation(entry.member)
            let ctor = entry.kind == "ctor"
            let name = if (ctor) { "constructor" } else { info.name ?? entry.member.identifier.Val() }
            let ty = (f.GetTy().getOrThrow() as FuncTy).getOrThrow()
            let params = Array<String>(ty.paramTys.size, { i => boundaryType(ty.paramTys[i]) })
            let offset = if (ctor || entry.kind == "static-method") { 0 } else { 1 }
            if (offset == 1) { params[0] = owner }
            let result = boundaryType(ty.retTy)
            let symbol = stem + "_" + entry.kind + symbolPart(name) + String.join(params.map(symbolPart), delimiter: "")
            let fields = ArrayList<String>(["member",owner,entry.kind,name,symbol,
                if (info.isAsync) { "Async<" + result + ">" } else { result },(params.size-offset).toString()])
            jsRequire(boundaryValue(result), "unsupported boundary type " + result + " in " + name)
            let list = f.funcBody.getOrThrow().paramLists[0].params
            for (i in offset..params.size) {
                jsRequire(boundaryValue(params[i]), "unsupported boundary type " + params[i] + " in " + name)
                fields.add(list[i].identifier.Val())
                fields.add(params[i])
            }
            if (ctor || entry.kind == "method" || entry.kind == "static-method") { addCallable(owner + "." + name) }
            row(fields.toArray())
            asyncCalls = asyncCalls || info.isAsync
            pending.add(PendingBinding("func", f, symbol, result, params,
                suspends: info.isAsync || (allCallsSuspend && ["method", "static-method"].contains(entry.kind))))
        }
    }

    public func Resolve(pkgs: ArrayList<Package>, opts: GlobalOptions, diag: DiagnosticEngine): Unit {
        var current: ?Decl = None
        allCallsSuspend = opts.wasmThreads && opts.wasmStackSwitching
        try {
            for (pkg in pkgs) {
                packages.add(pkg.fullPackageName)
                for (file in pkg.files) {
                    for (d in file.decls where d.TestAnyAttr(Attribute.JS_IMPORT, Attribute.JS_EXPORT)) {
                        if (foreignClasses.isGenerated(d) || values.rawImports.contains(d)) { continue }
                        current = d
                        project(pkg.fullPackageName, d)
                    }
                }
            }
            for (b in pending.toArray() where b.kind == "func" && b.result.startsWith("Future<")) {
                let (ready, get) = futures.observers.get(b.decl) ??
                    throw IllegalArgumentException("wasm32-js: expected explicit Future result for " + b.symbol)
                let result = jsInner(b.result)
                jsRequire(boundaryValue(result), "unsupported Future result " + result)
                row(["future-result", b.symbol, b.symbol + "_ready", b.symbol + "_get", b.symbol + "_release"])
                pending.add(PendingBinding("func", ready, b.symbol + "_ready", "Bool", [b.result]))
                pending.add(PendingBinding("func", get, b.symbol + "_get", result, [b.result]))
                pending.add(PendingBinding("release", ready, b.symbol + "_release", "Unit", [b.result]))
            }
            for (i in 0..pending.size where pending[i].kind == "func") {
                let f = (pending[i].decl as FuncDecl).getOrThrow()
                current = f
                let target = structs.adapters.get(f) ?? f
                if (let Some(adapter) <- importedValueAdapter(values.adapters.get(target) ?? target, i)) {
                    values.adapters[target] = adapter
                }
            }
            for ((f, symbol) in foreignClasses.handleImports) {
                pending.add(PendingBinding("env-import", f, symbol,
                    if (symbol == "cjw_host_retain") { "UInt32" } else { "Unit" }, ["UInt32"]))
            }
            for ((decl, codec) in values.handleHooks) {
                pending.add(PendingBinding("handle-" + codec[0], decl, "", codec[1], []))
            }
            for (release in values.releases) {
                pending.add(PendingBinding("env-import", release, "cjw_import_release", "Unit", ["CPointer<UInt8>"]))
            }
            for (b in pending where (b.kind == "func" || b.kind == "import") && (copiedBoundary(b.result) || b.parameters.any({ t => copiedBoundary(t) }) || (b.kind == "func" && b.result == "JSObject"))) {
                row(["copy-transport", b.symbol])
            }
            for (group in groups) { row(["overload-group", group]) }
            let flags = ArrayList<String>(["features"])
            if (asyncCalls) { flags.add("jspi") }
            if (opts.wasmThreads) { flags.add("threads") }
            if (flags.size > 1) { row(flags.toArray()) }
            if (opts.outputMode == OutputMode.EXECUTABLE) { row(["module","exe"]) }
            manifest = WasmJsExportRecord.Parse(String.join(lines.toArray(), delimiter: "\n")).Serialize()
        } catch (e: IllegalArgumentException) {
            if (let Some(d) <- current) {
                DiagnoseRefactor(diag, DiagKindRefactor.sema_diag_report_error_message, d, arguments: [e.message]).Emit()
            } else { throw e }
        }
    }

    public func BindMangledNames(): WasmJsInterop {
        let bindings = Array<WasmJsBinding>(pending.size, { i =>
            let b = pending[i]
            let target = (b.decl as FuncDecl).map { original =>
                let f = structs.adapters.get(b.decl) ?? original
                values.adapters.get(f) ?? f
            }
            WasmJsBinding(b.kind, target.map({ fd => fd.mangledName }) ?? b.decl.mangledName, b.symbol, b.result, b.parameters,
                suspends: b.suspends)
        })
        return WasmJsInterop(manifest, packages.toArray(), bindings, classTypes: classNames.toArray())
    }

    private func row(fields: Array<String>): Unit {
        for (field in fields) {
            jsRequire(!field.isEmpty() && !field.toArray().any { b => b < 32 || b == 127 }, "invalid descriptor field")
        }
        lines.add(String.join(fields, delimiter: "\t"))
    }

    private func provider(pkg: String, info: WasmJsAnnotationInfo): String {
        let (kind, spec) = match (info.globalObject) {
            case Some(target) =>
                jsRequire(info.moduleName.isNone(), "module conflicts with global")
                let path = match (target) {
                    case WasmJsGlobal.OBJECT(value) => value
                    case WasmJsGlobal.ROOT => "globalThis"
                }
                jsValidateGlobalPath(path)
                ("global", path)
            case None => ("provider", info.moduleName ?? throw IllegalArgumentException("wasm32-js: @JS requires module or global"))
        }
        let key = kind + symbolPart(pkg) + spec
        if (let Some(id) <- providers.get(key)) { return id }
        // Encode bytes so arbitrary module specifiers produce stable, identifier-safe provider IDs.
        let id = StringBuilder()
        id.append(kind)
        for (b in key[kind.size..].toArray()) { id.append("_" + b.toString()) }
        let name = id.toString()
        row([kind, name, pkg, spec])
        providers.add(key, name)
        return name
    }

    private func addCallable(key: String): Unit {
        if (!names.add(key)) { groups.add(key) }
    }

    private func interfaceMembers(pkg: String, decl: InterfaceDecl, owner: String): Unit {
        row(["export-interface",pkg,decl.identifier.Val(),owner])
        for (member in decl.GetMemberDecls() where !member.TestAttr(Attribute.JS_EXPORT_IGNORE) &&
            !member.TestAnyAttr(Attribute.COMPILER_ADD, Attribute.PRIVATE, Attribute.PROTECTED)) {
            let info = annotation(member)
            let name = info.name ?? member.identifier.Val()
            let stem = "cjw_interface_" + symbolPart(pkg) + symbolPart(owner) + symbolPart(name)
            jsRequire(!member.TestAttr(Attribute.STATIC), "unsupported static interface member " + name)
            if (let Some(f) <- (member as FuncDecl)) {
                let ty = (f.GetTy().getOrThrow() as FuncTy).getOrThrow()
                let params = Array<String>(ty.paramTys.size, { i => boundaryType(ty.paramTys[i]) })
                let symbol = stem + "_method" + String.join(params.map(symbolPart), delimiter: "")
                let result = boundaryType(ty.retTy)
                let fields = ArrayList<String>(["member",owner,"method",name,symbol,
                    if (info.isAsync) { "Async<" + result + ">" } else { result },params.size.toString()])
                appendParameters(f, ty, params, fields)
                jsRequire(boundaryValue(result), "unsupported boundary type " + result + " in " + name)
                row(fields.toArray())
                addCallable(owner + "." + name)
                asyncCalls = asyncCalls || info.isAsync
            } else if (let Some(propertyDecl) <- (member as PropDecl)) {
                let t = propertyDecl.GetTy().getOrThrow().String()
                jsRequire(!info.isAsync && coreScalar(t) && t != "Unit", "invalid interface property " + name)
                row(["member",owner,"get",name,stem + "_get",t,"0"])
                if (propertyDecl.isVar) { row(["member",owner,"set",name,stem + "_set","Unit","1","value",t]) }
            }
        }
    }

    private func appendParameters(f: FuncDecl, ty: FuncTy, params: Array<String>, fields: ArrayList<String>): Unit {
        let cj = f.identifier.Val()
        jsRequire(f.GetGeneric().isNone() && !f.hasVariableLenArg && ty.retMode == ASTMode.NOT,
            "unsupported generic, variadic or local signature in " + cj)
        let list = f.funcBody.getOrThrow().paramLists[0].params
        for (i in 0..params.size) {
            let param = list[i]
            jsRequire(!param.isNamedParam && param.assignment.isNone() && ty.ParamMode(i) == ASTMode.NOT, "expected positional value parameter in " + cj)
            fields.add(param.identifier.Val())
            fields.add(params[i])
            jsRequire(boundaryValue(params[i]), "unsupported boundary type " + params[i] + " in " + cj)
        }
    }

    private func project(pkg: String, d: Decl): Unit {
        let info = annotation(d)
        let cj = d.identifier.Val()
        let name = info.name ?? cj
        let imported = d.TestAttr(Attribute.JS_IMPORT)
        jsRequire(d.GetGeneric().isNone(), "generic boundary declaration " + cj)
        let prefix = "cjw_" + symbolPart(pkg) + symbolPart(cj)
        let host = info.globalObject.isSome()
        jsRequire(d is FuncDecl || !info.isAsync, "async requires a function or method")
        if (host || accessesProperty(info)) {
            jsRequire(jsIdentifier(name), "invalid JS property identifier " + name)
            jsValidateProperty(name, host)
        }
        if (let Some(problem) <- foreignClasses.problems.get(d)) { throw IllegalArgumentException(problem) }
        if (let Some(imports) <- foreignClasses.entries.get(d)) {
            jsRequire(d is FuncDecl || !accessesProperty(info),
                "property, getter and setter apply to members, functions and variables, not to type " + cj)
            let id = provider(pkg, info)
            let symbols = HashSet<String>()
            for (entry in imports) {
                let ty = (entry.function.GetTy().getOrThrow() as FuncTy).getOrThrow()
                let params = Array<String>(ty.paramTys.size, { i =>
                    if (entry.objectParams[i]) { "JSObject" } else { boundaryType(ty.paramTys[i]) }
                })
                let result = if (entry.objectResult) { "JSObject" } else { boundaryType(ty.retTy) }
                jsRequire(boundaryValue(result), "unsupported provider result " + result)
                if (entry.mapped) {
                    checkAccessResult(["read","get-property"].contains(entry.operation), result, entry.name)
                    jsRequire(jsIdentifier(entry.name), "invalid JS property identifier " + entry.name)
                    jsRequire(entry.operation != "write" || host, readOnlyModule + cj)
                }
                if (host || jsPropertyOperations.contains(entry.operation)) { jsValidateProperty(entry.name, host) }
                var symbol = prefix + "_" + symbolPart(entry.operation) + symbolPart(entry.name) +
                    String.join(params.map(symbolPart), delimiter: "")
                // A property and an accessor function can map the same JS property.
                if (!symbols.add(symbol)) { symbol += "_${symbols.size}"; symbols.add(symbol) }
                let fields = ArrayList<String>(["import",id,entry.name,"cangjie_js",symbol,
                    if (info.isAsync) { "Async<" + result + ">" } else { result },params.size.toString()])
                let list = entry.function.funcBody.getOrThrow().paramLists[0].params
                for (i in 0..params.size) {
                    jsRequire(boundaryValue(params[i]), "unsupported provider parameter " + params[i])
                    fields.add(list[i].identifier.Val())
                    fields.add(params[i])
                }
                if (entry.operation != "call") { fields.add("as=" + entry.operation) }
                row(fields.toArray())
                pending.add(PendingBinding("import", entry.function, symbol, result, params, suspends: info.isAsync))
            }
            asyncCalls = asyncCalls || info.isAsync
            return
        }
        if (!imported && classes.entries.contains(d)) {
            classMembers(pkg, d, name, prefix)
        } else if (!imported && (let Some(st) <- (d as StructDecl))) {
            classNames.add(name)
            row(["export-struct",pkg,cj,name,prefix + "_construct",prefix + "_release"])
            for (entry in structs.entries[st]) {
                let f = entry.function
                let ty = (f.GetTy().getOrThrow() as FuncTy).getOrThrow()
                if (entry.kind == "construct") {
                    let params = Array<String>(ty.paramTys.size, { i => boundaryType(ty.paramTys[i]) })
                    for (t in params) { jsRequire(boundaryValue(t), "unsupported struct field type " + t) }
                    pending.add(PendingBinding("func", f, prefix + "_construct", name, params))
                    pending.add(PendingBinding("release", f, prefix + "_release", "Unit", [name]))
                } else {
                    let field = annotation(entry.member).name ?? entry.member.identifier.Val()
                    let t = boundaryType(ty.retTy)
                    jsRequire(boundaryValue(t), "unsupported struct field type " + t)
                    let symbol = prefix + "_field" + symbolPart(field)
                    row(["member",name,"field",field,symbol,t,"0"])
                    pending.add(PendingBinding("func", f, symbol, t, [name]))
                }
            }
        } else if (!imported && (let Some(intf) <- (d as InterfaceDecl))) {
            interfaceMembers(pkg, intf, name)
        } else if (let Some(f) <- (d as FuncDecl)) {
            let ty = (d.GetTy().getOrThrow() as FuncTy).getOrThrow()
            let result = boundaryType(ty.retTy)
            let params = Array<String>(ty.paramTys.size, { i => boundaryType(ty.paramTys[i]) })
            if (imported) {
                jsRequire(boundaryValue(result) && !params.any { t => !boundaryValue(t) }, "unsupported managed provider signature in " + cj)
            }
            let access = functionAccess(info, f)
            if (let Some(read) <- access) {
                checkAccessResult(read, result, cj)
                jsRequire(read || host, readOnlyModule + cj)
            }
            let signature = StringBuilder()
            for (t in params) { signature.append(symbolPart(t)) }
            let symbol = prefix + signature.toString()
            let projected = if (info.isAsync) { "Async<" + result + ">" } else { result }
            let fields = ArrayList<String>()
            if (imported) {
                fields.add(all: ["import",provider(pkg, info),name,"cangjie_js",symbol])
            } else {
                addCallable(name)
                fields.add(all: ["func",pkg,cj,name,symbol])
            }
            fields.add(projected)
            fields.add(params.size.toString())
            appendParameters(f, ty, params, fields)
            jsRequire(boundaryValue(result), "unsupported boundary type " + result + " in " + cj)
            if (let Some(read) <- access) { fields.add(if (read) { "as=read" } else { "as=write" }) }
            row(fields.toArray())
            asyncCalls = asyncCalls || info.isAsync
            pending.add(PendingBinding(if (imported) { "import" } else { "func" }, d, symbol, result, params,
                suspends: info.isAsync || (allCallsSuspend && !imported)))
        } else if (imported && (let Some(property) <- (d as PropDecl))) {
            jsRequire(!isLocalType(property.typeNode), "unsupported local boundary type in " + cj)
            let t = property.GetTy().getOrThrow().String()
            jsRequire(coreScalar(t) && t != "Unit", "unsupported boundary type " + t + " in " + cj)
            checkVariableAccess(info, property.isVar, cj)
            jsRequire(host || !property.isVar || !accessesProperty(info), readOnlyModule + cj)
            if (!property.isVar) { jsValidateProperty(name, host) }
            let id = provider(pkg, info)
            let get = prefix + "_get"
            row(["import",id,name,"cangjie_js",get,t,"0",if (property.isVar && !host) { "as=get" } else { "as=read" }])
            pending.add(PendingBinding("import", property.getters[0], get, t, []))
            if (property.isVar) {
                let set = prefix + "_set"
                row(["import",id,name,"cangjie_js",set,"Unit","1","value",t,if (host) { "as=write" } else { "as=set" }])
                pending.add(PendingBinding("import", property.setters[0], set, "Unit", [t]))
            }
        } else if (let Some(v) <- (d as VarDecl)) {
            jsRequire(!imported, "unsupported import global " + cj)
            let t = d.GetTy().getOrThrow().String()
            jsRequire(coreScalar(t) && t != "Unit", "unsupported boundary type " + t + " in " + cj)
            let get = prefix + "_get"
            let fields = ArrayList<String>(["export-var",pkg,cj,name,t,get])
            pending.add(PendingBinding("get", d, get, t, []))
            if (v.isVar) {
                let set = prefix + "_set"
                fields.add(set)
                pending.add(PendingBinding("set", d, set, "Unit", [t]))
            }
            row(fields.toArray())
        } else {
            throw IllegalArgumentException("wasm32-js: unsupported boundary declaration " + cj)
        }
    }
}
