package cjcj.plugin

import std.collection.*
import std.env.getStdOut

const MAX_JSON_FRAME: Int64 = 16777216
const MAX_BINARY_FRAME: Int64 = 268435456
private const EINTR: Int32 = 4

foreign {
    func read(fd: Int32, data: CPointer<UInt8>, n: UIntNative): IntNative
}

@When[os == "Linux" && env != "android"]
foreign func __errno_location(): CPointer<Int32>

@When[os == "Linux" && env != "android"]
private func isReadInterrupted(): Bool {
    return unsafe { __errno_location().read() } == EINTR
}

@When[os == "Linux" && env == "android"]
foreign func __errno(): CPointer<Int32>

@When[os == "Linux" && env == "android"]
private func isReadInterrupted(): Bool {
    return unsafe { __errno().read() } == EINTR
}

@When[os == "macOS" || os == "iOS"]
foreign func __error(): CPointer<Int32>

@When[os == "macOS" || os == "iOS"]
private func isReadInterrupted(): Bool {
    return unsafe { __error().read() } == EINTR
}

@When[os != "Linux" && os != "macOS" && os != "iOS"]
private func isReadInterrupted(): Bool {
    return false
}

private func readExactly(bytes: Array<UInt8>): Int64 {
    var pos = 0i64
    while (pos < bytes.size) {
        let handle = unsafe { acquireArrayRawData(bytes[pos..]) }
        let n = try { unsafe { read(0, handle.pointer, UIntNative(bytes.size - pos)) } }
            finally { unsafe { releaseArrayRawData(handle) } }
        if (n < 0 && isReadInterrupted()) { continue }
        if (n <= 0) { break }
        pos += Int64(n)
    }
    return pos
}

func decodeFieldLength(header: Array<UInt8>, maxSize: Int64): Int64 {
    if (header.size != 4) { throw IllegalArgumentException("missing length") }
    var n = 0i64
    for (i in 0..4) { n += Int64(header[i]) << (i * 8) }
    if (n < 0 || n > maxSize) { throw IllegalArgumentException("plugin frame too large") }
    return n
}

private func readField(maxSize: Int64): Array<UInt8> {
    let header = Array<UInt8>(4, repeat: 0)
    if (readExactly(header) != 4) { throw IllegalArgumentException("missing length") }
    let n = decodeFieldLength(header, maxSize)
    let field = Array<UInt8>(n, repeat: 0)
    if (n > 0 && readExactly(field) != n) { throw IllegalArgumentException("truncated input") }
    return field
}

private func writeField(bytes: Array<UInt8>): Unit {
    getStdOut().write(Array<UInt8>(4, { i => UInt8((bytes.size >> (i * 8)) & 255) }))
    if (bytes.size > 0) { getStdOut().write(bytes) }
}

// Each dispatch starts from a complete, immutable host snapshot. No hook
// relies on process lifetime, including when running as a WASI command.
public class PluginRuntime {
    public static func run(plugin: CompilerPlugin): Unit {
        let request = readField(MAX_JSON_FRAME)
        let _ = readField(MAX_BINARY_FRAME)
        writeField(dispatch(plugin, request).toArray())
        writeField([])
        getStdOut().flush()
    }

    // The host releases the returned allocation via cjcj_plugin_v2_free (freeNative).
    public static func dispatchNative(plugin: CompilerPlugin, request: CString): CString {
        let reply = try { dispatch(plugin, request.toString().toArray()) } catch (e: Exception) {
            objectJson([("failure", PluginQuote(e.message))])
        }
        unsafe { LibC.mallocCString(reply) }
    }

    public static func freeNative(ptr: CString): Unit {
        if (!ptr.isNull()) {
            unsafe { LibC.free(ptr) }
        }
    }

    static func dispatch(plugin: CompilerPlugin, data: Array<UInt8>): String {
        let req = PluginJsonReader(data).parse()
        let stage = str(req, "stage")
        let gen = DeclarationGeneratorRegistry()
        let checks = SemaCheckerRegistry()
        let ir = IrLoweringRegistry()
        plugin.registerGenerators(gen)
        plugin.registerCheckers(checks)
        plugin.registerLowering(ir)
        if (stage == "describe") {
            var stages = 0i64
            if (!gen.hooks.isEmpty()) { stages += 1 }
            if (!checks.hooks.isEmpty()) { stages += 2 }
            if (!ir.pre.isEmpty()) { stages += 4 }
            if (!ir.post.isEmpty()) { stages += 8 }
            return descriptor(plugin.meta, stages)
        }
        let plan = IrPatchPlan()
        let table = HashMap<String, SymbolRef>()
        let view = IrModuleView()
        let functions = HashMap<String, IrFuncHandle>()
        let decls = ArrayList<SymbolRef>()
        for (record in req.list("declarations")) {
            let d = symbol(record)
            table[d.id] = d
            decls.add(d)
            if (let Some(key) <- record.field("stableKey")) {
                let fn = IrFuncHandle(plan, d, Int32(key.numberValue()))
                for (p in record.list("hidden")) {
                    let name = str(p, "name")
                    let paramTy = if (let Some(tr) <- p.field("typeRef")) { readType(tr) } else { TypeRef(str(p, "type")) }
                    fn.params[name] = IrParamHandle(d.id, name, paramTy)
                }
                view.funcs.add(fn)
                functions[d.id] = fn
            }
        }
        match (stage) {
            case "on-parse" =>
                let ctx = DeclGenContext(req, plan)
                for (hook in gen.hooks) { hook(ctx, decls.toArray()) }
            case "on-sema" =>
                let ctx = SemaCheckContext(req, plan)
                let calls = req.list("calls").toArray().map({ c =>
                    CallSiteInfo(table[str(c, "caller")], table[str(c, "callee")],
                        c.list("argTypes").toArray().map({ t => readType(t) }), readSpan(c.required("span")))
                })
                for (hook in checks.hooks) { hook(ctx, decls.toArray(), calls) }
            case "on-chir-pre-opt" | "on-chir-post-opt" =>
                let ctx = IrContext(req, plan)
                for (c in req.list("calls")) {
                    view.calls.add(IrCallHandle(str(c, "id"), functions[str(c, "caller")], table[str(c, "callee")]))
                }
                let hooks = if (stage == "on-chir-pre-opt") { ir.pre } else { ir.post }
                for (hook in hooks) { hook(ctx, view) }
            case _ => throw IllegalArgumentException("unknown plugin stage")
        }
        plan.serialize()
    }
}
