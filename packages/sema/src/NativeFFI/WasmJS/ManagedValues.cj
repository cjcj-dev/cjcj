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
    func prepare(pkg: Package, diag: DiagnosticEngine, sources: SourceManager): Unit {
        for (index in 0..pkg.files.size) {
            let file = pkg.files[index]
            let generated = ArrayList<Decl>()
            let helpers = HashSet<String>()
            let suffix = "_" + index.toString()
            func register(t: String): Unit {
                if (!helpers.add(t)) { return }
                if (t.startsWith("Option<") && copiedValue(jsInner(t))) { register(jsInner(t)) }
                let source = descriptorFunctions(t, suffix)
                let parsed = Parser(source, diag, sources, pos: file.begin).SetCurFile(file).ParseTopLevel()
                generated.add(all: parsed.decls)
            }
            for (d in file.decls where d is FuncDecl && (d.TestAttr(Attribute.JS_EXPORT) ||
                d.identifier.Val().startsWith("$wasmjs_") || d.identifier.Val().startsWith("$js_struct_") ||
                d.identifier.Val().startsWith("$js_value_entry_"))) {
                let f = (d as FuncDecl).getOrThrow()
                let body = f.funcBody.getOrThrow()
                let ret = body.retType ?? continue
                let rt = ret.ToString()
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
                    if (copied) { register(t) }
                    args.add(CreateFuncArg(if (copied) { conversion(helperName("read", t) + suffix, v) } else { v }))
                }
                if (!needed) { continue }
                let call = CreateCallExpr(CreateRefExpr(f.identifier.Val()), args)
                if (copiedValue(rt)) { register(rt) }
                let adapter = bridgeFunction("$js_transport_" + adapters.size.toString(), f, params,
                    if (copiedValue(rt)) { rawType() } else { (ASTCloner.Clone(ret) as Type).getOrThrow() },
                    if (copiedValue(rt)) { conversion(helperName("write", rt) + suffix, call) } else { call })
                adapters.add(f, adapter)
                generated.add(adapter)
            }
            for (d in generated) { attachJsDecl(d, file, pkg.fullPackageName); file.decls.add(d) }
        }
    }
}

private func descriptorFunctions(t: String, suffix: String): String {
    let read = "private func " + helperName("read", t) + suffix + "(p: " + rawPtr + "): " + t + " { unsafe {\n"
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
        "let bytes = Array<UInt8>(" + len + ", { i => data.read(i) })\n" +
        (if (str) { "String.fromUtf8(bytes)" } else { "bytes" }) + "\n} }\n" + write +
        "let data = " + (if (str) { "v.toArray()" } else { "v" }) + "\n" +
        "let p = LibC.malloc<UInt8>(count: 40 + data.size)\nif (p.isNull()) { return p }\nlet raw = p + 24\n" +
        "CPointer<" + rawPtr + ">(p).write(raw)\nCPointer<UInt64>(raw).write(0u64)\n" +
        "CPointer<Int64>(raw + 8).write(data.size)\n" +
        (if (str) { "CPointer<UInt32>(p + 4).write(0u32)\nCPointer<UInt32>(p + 8).write(UInt32(data.size))\n" }
         else { "CPointer<Int64>(p + 8).write(0i64)\nCPointer<Int64>(p + 16).write(data.size)\n" }) +
        "for (i in 0..data.size) { (raw + 16).write(i, data[i]) }\np\n} }"
}
