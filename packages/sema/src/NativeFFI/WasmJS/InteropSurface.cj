package cjcj::sema.NativeFFI.WasmJS

import cjcj::ast.{Attribute, Decl, Diagnose, FuncDecl, FuncTy, Package, VarDecl, WasmJsAnnotationInfo}
import cjcj::basic.{DiagArgument, DiagKind, DiagnosticEngine}
import cjcj::option.{GlobalOptions, OutputMode, WasmJsBinding, WasmJsInterop}
import std.collection.*

private func annotation(d: Decl): WasmJsAnnotationInfo {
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

private struct PendingBinding {
    PendingBinding(let kind: String, let decl: Decl, let symbol: String, let result: String,
        let parameters: Array<String>) {}
}

public class WasmJsSurface {
    private let lines = ArrayList<String>([wasmJsHeader])
    private let pending = ArrayList<PendingBinding>()
    private let packages = ArrayList<String>()
    private let providers = HashMap<String,String>()
    private let names = HashSet<String>()
    private let groups = HashSet<String>()
    private var asyncCalls = false
    private var manifest = ""

    public func Resolve(pkgs: ArrayList<Package>, opts: GlobalOptions, diag: DiagnosticEngine): Unit {
        var current: ?Decl = None
        try {
            for (pkg in pkgs) {
                packages.add(pkg.fullPackageName)
                for (file in pkg.files) {
                    for (d in file.decls where d.TestAnyAttr(Attribute.JS_IMPORT, Attribute.JS_EXPORT)) {
                        current = d
                        project(pkg.fullPackageName, d)
                    }
                }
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
                Diagnose(diag, d, DiagKind.sema_diag_report_error_message, args: [DiagArgument(e.message)]).Emit()
            } else { throw e }
        }
    }

    public func BindMangledNames(): WasmJsInterop {
        let bindings = Array<WasmJsBinding>(pending.size, { i =>
            let b = pending[i]
            WasmJsBinding(b.kind, b.decl.mangledName, b.symbol, b.result, b.parameters)
        })
        return WasmJsInterop(manifest, packages.toArray(), bindings)
    }

    private func row(fields: Array<String>): Unit {
        for (field in fields) {
            jsRequire(!field.isEmpty() && !field.toArray().any { b => b < 32 || b == 127 }, "invalid descriptor field")
        }
        lines.add(String.join(fields, delimiter: "\t"))
    }

    private func provider(pkg: String, info: WasmJsAnnotationInfo): String {
        let spec = info.moduleName ?? throw IllegalArgumentException("wasm32-js: @JS requires module")
        let key = symbolPart(pkg) + spec
        if (let Some(id) <- providers.get(key)) { return id }
        // Encode bytes so arbitrary module specifiers produce stable, identifier-safe provider IDs.
        let id = StringBuilder()
        id.append("provider")
        for (b in key.toArray()) { id.append("_" + b.toString()) }
        let name = id.toString()
        row(["provider", name, pkg, spec])
        providers.add(key, name)
        return name
    }

    private func project(pkg: String, d: Decl): Unit {
        let info = annotation(d)
        let cj = d.identifier.Val()
        let name = info.name ?? cj
        let imported = d.TestAttr(Attribute.JS_IMPORT)
        jsRequire(d.GetGeneric().isNone(), "generic boundary declaration " + cj)
        let prefix = "cjw_" + symbolPart(pkg) + symbolPart(cj)
        if (let Some(f) <- (d as FuncDecl)) {
            let ty = (d.GetTy().getOrThrow() as FuncTy).getOrThrow()
            let result = ty.retTy.String()
            let params = Array<String>(ty.paramTys.size, { i => ty.paramTys[i].String() })
            let signature = StringBuilder()
            for (t in params) { signature.append(symbolPart(t)) }
            let symbol = prefix + signature.toString()
            let projected = if (info.isAsync) { "Async<" + result + ">" } else { result }
            let fields = ArrayList<String>()
            if (imported) {
                fields.add(all: ["import",provider(pkg, info),name,"cangjie_js",symbol])
            } else {
                if (!names.add(name)) { groups.add(name) }
                fields.add(all: ["func",pkg,cj,name,symbol])
            }
            fields.add(projected)
            fields.add(params.size.toString())
            let list = f.funcBody.getOrThrow().paramLists[0].params
            for (i in 0..params.size) {
                let param = list[i]
                jsRequire(!param.isNamedParam && param.assignment.isNone(), "expected positional parameter in " + cj)
                fields.add(param.identifier.Val())
                fields.add(params[i])
                jsRequire(coreScalar(params[i]), "unsupported boundary type " + params[i] + " in " + cj)
            }
            jsRequire(coreScalar(result), "unsupported boundary type " + result + " in " + cj)
            row(fields.toArray())
            asyncCalls = asyncCalls || info.isAsync
            pending.add(PendingBinding(if (imported) { "import" } else { "func" }, d, symbol, result, params))
        } else if (let Some(v) <- (d as VarDecl)) {
            jsRequire(!imported && !info.isAsync, "unsupported import or async global " + cj)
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
