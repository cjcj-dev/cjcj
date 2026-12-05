package cjcj::sema.NativeFFI.WasmJS

import cjcj::ast.*
import cjcj::basic.{DiagnosticEngine, SourceManager}
import cjcj::parse.Parser
import std.collection.*

private let rawPtr = "CPointer<UInt8>"
private let scalarFields = ["Int8","UInt8","Byte","Int16","UInt16","Int32","UInt32","Int64","UInt64","Bool","Float32","Float64"]

func copiedValue(t: String): Bool {
    if (["String","Array<Byte>","Array<UInt8>"].contains(t)) { return true }
    if (!t.startsWith("Option<") || !t.endsWith(">")) { return false }
    let inner = jsInner(t)
    return scalarFields.contains(inner) || copiedValue(inner)
}

private func helperName(prefix: String, t: String): String {
    return "__cj_wasm_" + prefix + "_" + t.replace("<", "_").replace(">", "_")
}

private func rawType(): Type {
    return CreateRefType("CPointer", ArrayList<Type>([PrimitiveType("UInt8")]))
}

private func conversion(name: String, arg: Expr): Expr {
    return CreateCallExpr(CreateRefExpr(name), ArrayList<FuncArg>([CreateFuncArg(arg)]))
}

// Raw descriptors belong to the adapter or to malloc. Always copy their
// contents before returning to managed code or permitting a GC safepoint.
class JsValueBridges {
    let adapters = HashMap<FuncDecl, FuncDecl>()
    let rawImports = HashSet<Decl>()
    let releases = ArrayList<FuncDecl>()

    func prepare(pkg: Package, diag: DiagnosticEngine, sources: SourceManager): Unit {
        for (index in 0..pkg.files.size) {
            let file = pkg.files[index]
            let generated = ArrayList<Decl>()
            let helpers = HashSet<String>()
            let suffix = "_" + index.toString()
            func register(t: String, direction: String): Unit {
                let name = helperName(direction,t) + suffix
                if (!helpers.add(name)) { return }
                if (t.startsWith("Option<") && copiedValue(jsInner(t))) { register(jsInner(t), direction) }
                let source = descriptorFunctions(t, suffix)
                let parsed = Parser(source, diag, sources, pos: file.begin).SetCurFile(file).ParseTopLevel()
                for (decl in parsed.decls where decl.identifier.Val() == name) { generated.add(decl) }
            }
            for (d in file.decls where d is FuncDecl && (d.TestAnyAttr(Attribute.JS_EXPORT, Attribute.JS_IMPORT) ||
                d.identifier.Val().startsWith("$wasmjs_") || d.identifier.Val().startsWith("$js_future_") || d.identifier.Val().startsWith("$js_struct_") ||
                d.identifier.Val().startsWith("$js_value_entry_"))) {
                let f = (d as FuncDecl).getOrThrow()
                let body = f.funcBody.getOrThrow()
                let ret = body.retType ?? continue
                let rt = ret.ToString()
                let imported = d.TestAttr(Attribute.JS_IMPORT)
                var needed = copiedValue(rt)
                let params = ArrayList<FuncParam>()
                let args = ArrayList<FuncArg>()
                for (p in body.paramLists[0].params) {
                    let node = p.typeNode.getOrThrow()
                    let t = node.ToString()
                    let copied = copiedValue(t)
                    needed = needed || copied
                    let v = CreateRefExpr(p.identifier.Val())
                    params.add(CreateFuncParam(p.identifier.Val(), if (copied) { rawType() }
                        else { (ASTCloner.Clone(node) as Type).getOrThrow() }, None, None))
                    if (copied) {
                        register(t, if (imported) { "write" } else { "read" })
                        if (imported) { register(t, "free") }
                    }
                    args.add(CreateFuncArg(if (copied) { conversion(helperName("read", t) + suffix, v) } else { v }))
                }
                if (!needed) { continue }
                if (copiedValue(rt)) { register(rt, if (imported) { "read" } else { "write" }) }
                if (d.TestAttr(Attribute.JS_IMPORT)) {
                    if (d.TestAttr(Attribute.FOREIGN)) {
                        importBridge(f, suffix, params, generated, diag, sources, file)
                    }
                    continue
                }
                let call = CreateCallExpr(CreateRefExpr(f.identifier.Val()), args)
                let adapter = bridgeFunction("$js_transport_" + adapters.size.toString(), f, params,
                    if (copiedValue(rt)) { rawType() } else { (ASTCloner.Clone(ret) as Type).getOrThrow() },
                    if (copiedValue(rt)) { conversion(helperName("write", rt) + suffix, call) } else { call })
                adapters.add(f, adapter)
                generated.add(adapter)
            }
            for (d in generated) { attachJsDecl(d, file, pkg.fullPackageName); file.decls.add(d) }
        }
    }
    private func importBridge(f: FuncDecl, suffix: String, params: ArrayList<FuncParam>, generated: ArrayList<Decl>,
        diag: DiagnosticEngine, sources: SourceManager, file: File): Unit {
        let body = f.funcBody.getOrThrow()
        let ret = body.retType.getOrThrow()
        let rt = ret.ToString()
        let name = "__cj_wasm_import_" + adapters.size.toString() + suffix
        let signature = CreateFuncBody(ArrayList<FuncParamList>([CreateFuncParamList(params)]),
            if (copiedValue(rt)) { rawType() } else { (ASTCloner.Clone(ret) as Type).getOrThrow() }, None, None)
        let raw = CreateFuncDecl(name, signature, None)
        CopyBasicInfo(f, raw)
        for (attr in [Attribute.GLOBAL, Attribute.FOREIGN, Attribute.C, Attribute.JS_IMPORT]) { raw.EnableAttr(attr) }
        signature.EnableAttr(Attribute.C)
        adapters.add(f, raw)
        rawImports.add(raw)
        generated.add(raw)
        let args = ArrayList<String>()
        let prefix = StringBuilder()
        let cleanup = ArrayList<String>()
        for (i in 0..body.paramLists[0].params.size) {
            let p = body.paramLists[0].params[i]
            let t = p.typeNode.getOrThrow().ToString()
            let variable = p.identifier.Val()
            if (copiedValue(t)) {
                let tmp = "__cj_arg_" + i.toString()
                prefix.append("let " + tmp + " = " + helperName("write",t) + suffix + "(" + variable + ")\ntry {\n")
                args.add(tmp)
                cleanup.add("} finally { " + helperName("free",t) + suffix + "(" + tmp + ") }\n")
            } else { args.add(variable) }
        }
        let call = name + "(" + String.join(args.toArray(), delimiter: ",") + ")"
        let release = name + "_release"
        let result = if (copiedValue(rt)) {
            "let result = " + call + "\ntry { " + helperName("read",rt) + suffix + "(result) } finally { " +
                release + "(result) }\n"
        } else { call + "\n" }
        var i = cleanup.size
        let source = StringBuilder("private func __cj_wrapper(): " + rt + " { unsafe {\n" + prefix.toString() + result)
        while (i > 0) { i--; source.append(cleanup[i]) }
        source.append("} }")
        if (copiedValue(rt)) { source.append("\nforeign func " + release + "(p: " + rawPtr + "): Unit") }
        let parsed = Parser(source.toString(), diag, sources, pos: f.end).ParseTopLevel()
        body.body = (parsed.decls[0] as FuncDecl).getOrThrow().funcBody.getOrThrow().body
        attachJsDecl(f, file, f.fullPackageName)
        makeManaged(f)
        body.DisableAttr(Attribute.C)
        if (copiedValue(rt)) {
            let free = (parsed.decls[1] as FuncDecl).getOrThrow()
            free.EnableAttr(Attribute.C)
            free.EnableAttr(Attribute.JS_IMPORT)
            free.funcBody.getOrThrow().EnableAttr(Attribute.C)
            rawImports.add(free)
            generated.add(free)
            releases.add(free)
        }
    }
}

private func descriptorFunctions(t: String, suffix: String): String {
    let release = "private func " + helperName("free", t) + suffix + "(p: " + rawPtr + "): Unit { unsafe {\n" +
        (if (t.startsWith("Option<") && copiedValue(jsInner(t))) {
            "if (!p.isNull() && p.read() != 0u8) { " + helperName("free", jsInner(t)) + suffix +
                "(CPointer<" + rawPtr + ">(p + 8).read()) }\n"
        } else { "" }) + "LibC.free(p)\n} }\n"
    let read = release + "private func " + helperName("read", t) + suffix + "(p: " + rawPtr + "): " + t + " { unsafe {\n"
    let write = "private func " + helperName("write", t) + suffix + "(v: " + t + "): " + rawPtr + " { unsafe {\n"
    if (t.startsWith("Option<")) {
        let item = jsInner(t)
        let repr = if (copiedValue(item)) { rawPtr } else if (item == "Bool") { "UInt8" } else { item }
        let slot = "CPointer<" + repr + ">(p + 8)"
        let load = slot + ".read()"
        let lift = if (copiedValue(item)) { helperName("read", item) + suffix + "(" + load + ")" }
            else if (item == "Bool") { load + " != 0" } else { load }
        let lower = if (copiedValue(item)) { helperName("write", item) + suffix + "(x)" }
            else if (item == "Bool") { "if (x) { 1u8 } else { 0u8 }" } else { "x" }
        return read + "if (p.read() == 0) { None } else { Some(" + lift + ") }\n} }\n" +
            write + "let p = LibC.malloc<UInt8>(count: 16)\nif (p.isNull()) { return p }\nCPointer<UInt64>(p + 8).write(0u64)\nif (let Some(x) <- v) { " +
            "p.write(1u8)\n" + slot + ".write(" + lower + ")\n} else { p.write(0u8) }\np\n} }"
    }
    let str = t == "String"
    let len = if (str) { "Int64(CPointer<UInt32>(p + 8).read())" } else { "CPointer<Int64>(p + 16).read()" }
    let start = if (str) { "Int64(CPointer<UInt32>(p + 4).read())" } else { "CPointer<Int64>(p + 8).read()" }
    return read + "let data = CPointer<" + rawPtr + ">(p).read() + 16 + " + start + "\n" +
        "let count = " + len + "\nlet bytes = Array<UInt8>(count, repeat: 0u8)\n" +
        "let h = acquireArrayRawData(bytes)\nvar i = 0i64\nwhile (i < count) { (h.pointer + i).write((data + i).read()); i++ }\nreleaseArrayRawData(h)\n" +
        (if (str) { "String.withRawData(bytes)" } else { "bytes" }) + "\n} }\n" + write +
        "let data = " + (if (str) { "v.rawData()" } else { "v" }) + "\n" +
        "let p = LibC.malloc<UInt8>(count: 40 + data.size)\nif (p.isNull()) { return p }\nlet raw = p + 24\n" +
        "CPointer<" + rawPtr + ">(p).write(raw)\nCPointer<UInt64>(raw).write(0u64)\n" +
        "CPointer<Int64>(raw + 8).write(data.size)\n" +
        (if (str) { "CPointer<UInt32>(p + 4).write(0u32)\nCPointer<UInt32>(p + 8).write(UInt32(data.size))\n" }
         else { "CPointer<Int64>(p + 8).write(0i64)\nCPointer<Int64>(p + 16).write(data.size)\n" }) +
        "let h = acquireArrayRawData(data)\nvar i = 0i64\nwhile (i < data.size) { (raw + 16 + i).write((h.pointer + i).read()); i++ }\nreleaseArrayRawData(h)\np\n} }"
}
