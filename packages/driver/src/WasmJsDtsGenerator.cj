package cjcj::driver

import std.collection.*

let jsDtsPreamble = """
/// <reference lib="esnext.disposable" />
export type CangjieWasmInput = WebAssembly.Module | ArrayBuffer | ArrayBufferView | URL | string | Response | Promise<Response>;
export interface LoadOptions {
  module?: CangjieWasmInput;
  imports?: WebAssembly.Imports;
  args?: string[];
  env?: Record<string, string>;
  stdin?: string | ArrayBuffer | ArrayBufferView;
  onStdout?: (text: string) => void;
  onStderr?: (text: string) => void;
  initial?: number;
  maximum?: number;
}
export type CangjieWasmInitOptions = LoadOptions;
declare const pointerBrand: unique symbol;
export interface WasmPointer<T = unknown> { readonly offset: number; readonly [pointerBrand]: T }
export interface ByteView { readonly pointer: WasmPointer<"byte">; bytes(): Uint8Array }
export interface OwnedByteView extends ByteView { release(): void }
export declare function getWasmMemory(): WebAssembly.Memory;
export declare function byteView(pointer: WasmPointer, length: number, writable?: boolean): ByteView;
export declare function allocateByteView(length: number): OwnedByteView;
export declare function dispose(): void;

"""

private class JsDeclarations {
    let api: WasmJsExportRecord
    let locals = HashMap<String, String>()
    let out = StringBuilder()
    let surface = StringBuilder()

    init(api: WasmJsExportRecord) {
        this.api = api
        for (r in api.rows where r[0].startsWith("export-") && ["export-class","export-struct","export-interface"].contains(r[0])) {
            locals.add(r[3], "CjType" + locals.size.toString())
        }
        for (r in api.rows where ["callback","future","promise"].contains(r[0])) {
            locals.add(r[1], "CjType" + locals.size.toString())
        }
    }

    func ts(raw: String, input!: Bool = false): String {
        let t = api.resolveType(raw)
        match (jsOuter(t)) {
            case "Bool" => "boolean"
            case "String" => "string"
            case "Unit" => "void"
            case "Int64" | "UInt64" => "bigint"
            case "JSValue" => "unknown"
            case "JSObject" => "object"
            case "Array" => if (input) { "Uint8Array | ArrayBuffer" } else { "Uint8Array" }
            case "Option" => ts(jsInner(t), input: input) + " | null | undefined"
            case "JSArray" => "Array<" + ts(jsInner(t)) + ">"
            case "JSPromise" | "Future" | "Async" => "Promise<" + ts(jsInner(t)) + ">"
            case "CPointer" => "WasmPointer<" + jsQuote(if (jsInner(t) == "Byte") { "byte" } else { jsInner(t) }) + ">"
            case _ =>
                if (!input && api.types.contains(t) && api.types[t][0] == "callback") {
                    return locals[t] + " & { release(): void }"
                }
                locals.get(t) ?? "number"
        }
    }

    func params(f: JsOperation): String {
        let labels = ArrayList<String>()
        let used = HashSet<String>()
        for (i in 0..f.labels.size) {
            var name = f.labels[i]
            if (jsReserved(name) || name == "this") { name = "_" + name }
            while (!used.add(name)) { name = "_" + name }
            labels.add(name + ": " + ts(f.params[i], input: true))
        }
        return "(" + String.join(labels.toArray(), delimiter: ", ") + ")"
    }

    func typeDecl(name: String): Unit {
        let r = api.types[name]
        let local = locals[name]
        match (r[0]) {
            case "callback" =>
                for (f in api.operations where f.op == "callback" && f.name == name) {
                    out.append("type " + local + " = " + params(f) + " => " + ts(f.result) + ";\n")
                }
            case "future" | "promise" => out.append("type " + local + " = " + ts(name) + ";\n")
            case _ =>
                let concrete = r[0] == "export-class"
                out.append((if (concrete) { "declare class " } else { "interface " }) + local + " {\n")
                var hasCtor = false
                for (f in api.operations where f.owner == name && f.op != "import") {
                    match (f.op) {
                        case "ctor" => hasCtor = true; out.append("  constructor" + params(f) + ";\n")
                        case "method" => out.append("  " + f.name + params(f) + ": " + ts(jsAdapterResult(api, f)) + ";\n")
                        case "static-method" => out.append("  static " + f.name + params(f) + ": " + ts(jsAdapterResult(api, f)) + ";\n")
                        case "field" => out.append("  " + f.name + ": " + ts(f.result) + ";\n")
                        case "get" =>
                            var mutable = false
                            for (other in api.operations where other.owner == name && other.name == f.name && other.op == "set") {
                                mutable = true
                            }
                            out.append((if (mutable) { "  " } else { "  readonly " }) + f.name + ": " + ts(f.result) + ";\n")
                        case _ => ()
                    }
                }
                if (concrete) {
                    if (!hasCtor) { out.append("  private constructor();\n") }
                    out.append("  release(): void;\n  dispose(): void;\n")
                }
                out.append("}\n")
                if (!concrete) {
                    out.append("declare const " + local + ": (value: " + local + ") => " + local + ";\n")
                }
                out.append("export { " + local + " as " + name + " };\n")
                surface.append("  readonly " + name + ": typeof " + local + ";\n")
                return
        }
        out.append("export type { " + local + " as " + name + " };\n")
    }

    func render(): String {
        out.append(jsDtsPreamble)
        let emitted = HashSet<String>()
        for (r in api.rows) {
            if (["export-class","export-struct","export-interface"].contains(r[0])) { typeDecl(r[3]) }
            if (["callback","future","promise"].contains(r[0])) { typeDecl(r[1]) }
        }
        for (f in api.operations where f.op == "func" && emitted.add(f.name)) {
            let local = "cjFn" + emitted.size.toString()
            for (g in api.operations where g.op == "func" && g.name == f.name) {
                let signature = params(g) + ": " + ts(jsAdapterResult(api, g)) + ";\n"
                out.append("declare function " + local + signature)
                surface.append("  " + f.name + signature)
            }
            out.append("export { " + local + " as " + f.name + " };\n")
        }
        out.append("export interface Instance {\n" + surface.toString() +
            "  dispose(): void;\n  [Symbol.dispose]?(): void;\n  readonly byteView: typeof byteView;\n  readonly allocateByteView: typeof allocateByteView;\n  readonly getWasmMemory: typeof getWasmMemory;\n}\n")
        out.append("export declare function load(input?: CangjieWasmInput | LoadOptions): Promise<Instance>;\n")
        if (api.mode == "exe") {
            out.append("export declare function run(options?: string[] | CangjieWasmInput | LoadOptions): Promise<number>;\nexport default run;\n")
        } else {
            out.append("export default function init(input?: CangjieWasmInput | LoadOptions): Promise<void>;\n")
        }
        return out.toString()
    }
}

public class WasmJsDtsGenerator {
    public static func Generate(record: WasmJsExportRecord): String { JsDeclarations(record).render() }
}
