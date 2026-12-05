package cjcj::driver

import std.collection.*
import std.fs.*

func jsRelative(path: String): String {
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

func jsValidateSpecifier(s: String): Unit {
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

private func jsHex(b: UInt8): String {
    let digits = "0123456789ABCDEF"
    let hi = Int64(b / 16)
    let lo = Int64(b % 16)
    return digits[hi..hi+1] + digits[lo..lo+1]
}

func jsUrlPart(s: String): String {
    let result = StringBuilder()
    for (b in s.toArray()) {
        if ((b >= b'a' && b <= b'z') || (b >= b'A' && b <= b'Z') || (b >= b'0' && b <= b'9') ||
            b == b'-' || b == b'_' || b == b'.') { result.append(String.fromUtf8([b])) }
        else { result.append("%" + jsHex(b)) }
    }
    return result.toString()
}

func jsPackageKey(id: String): String {
    jsRequire(!id.isEmpty(), "missing provider package identity")
    if (id == "." || id == "..") { return "~" + id }
    return jsUrlPart(id)
}

func jsProviderSpecifier(stem: String, r: Array<String>): String {
    if (!r[3].startsWith(".")) { return r[3] }
    let parts = jsRelative(r[3]).split("/")
    let path = String.join(Array<String>(parts.size, { i => jsUrlPart(parts[i]) }), delimiter: "/")
    return "./" + jsUrlPart(stem) + ".providers/" + jsUrlPart(jsPackageKey(r[2])) + "/" + path
}

public struct WasmJsAssetPackage {
    public WasmJsAssetPackage(public let identity: String, public let root: String,
        public let assets!: Array<String> = []) {}
}

public class WasmJsProviderPackager {
    // Populate a private, fresh staging directory. Compare canonical sources before accepting
    // a second mapping (automatic provider and explicit --wasm-js-asset commonly coincide).
    static func stage(api: WasmJsExportRecord, packages: Array<WasmJsAssetPackage>, dest: Path): Unit {
        let roots = HashMap<String, Path>()
        let copies = HashMap<String, Path>()
        func collect(id: String, raw: String) {
            let relative = jsRelative(raw)
            let root = roots.get(id) ?? throw IllegalArgumentException("missing source root for package " + id)
            let source = canonicalize(root.join(raw))
            let prefix = root.toString().removeSuffix(Path.Separator) + Path.Separator
            jsRequire(source.toString().startsWith(prefix) && FileInfo(source).isRegular(),
                "provider outside package root or not a regular file: " + raw)
            let key = jsPackageKey(id) + "/" + relative
            if (let Some(old) <- copies.get(key)) {
                jsRequire(old == source, "conflicting provider destination " + key)
            } else { let _ = copies.add(key, source) }
        }
        for (pkg in packages) {
            let root = canonicalize(pkg.root)
            if (let Some(old) <- roots.get(pkg.identity)) {
                jsRequire(old == root, "conflicting roots for provider destination " + pkg.identity)
            }
            roots.add(pkg.identity, root)
            for (asset in pkg.assets) { collect(pkg.identity, asset) }
        }
        for ((_, r) in api.providers where r[3].startsWith(".")) { collect(r[2], r[3]) }
        for ((key, source) in copies) {
            let file = dest.join(key)
            if (!exists(file.parent)) { Directory.create(file.parent, recursive: true) }
            jsRequire(!exists(file), "conflicting provider destination " + key)
            File.writeTo(file, File.readFrom(source))
        }
    }
}

public class WasmJsBundleEmitter {
    public static func EmitBundle(output: String, record: WasmJsExportRecord, packages: Array<WasmJsAssetPackage>): Unit {
        let path = Path(output)
        let stem = path.fileName.removeSuffix(".wasm")
        jsRequire(!stem.isEmpty() && stem != "." && stem != ".." &&
            !stem.toArray().any { b => b < 32 }, "invalid Wasm product basename")
        let parent = path.parent.toString()
        let dir = canonicalize(if (parent.isEmpty()) { "." } else { parent })
        let stage = Directory.createTemp(dir)
        let lock = dir.join("." + stem + ".wasm-js.lock")
        try {
            WasmJsProviderPackager.stage(record, packages, stage.join("providers"))
            File.writeTo(stage.join("mjs"), WasmJsAdapterGenerator.Generate(record, stem).toArray())
            File.writeTo(stage.join("d.mts"), WasmJsDtsGenerator.Generate(record).toArray())
            Directory.create(lock)
            try { publish(dir, stage, stem) } finally { remove(lock) }
        } finally { remove(stage, recursive: true) }
    }

    // W2 can pass the frontend's unmodified Level 1 sidecar together with the final link
    // mode, --wasm-threads and JSPI selection. W5 can pass a fully resolved record instead.
    public static func EmitBundle(output: String, source: String, packages: Array<WasmJsAssetPackage>,
        mode!: ?String = None, threads!: Bool = false, jspi!: Bool = false): Unit {
        let api = WasmJsExportRecord.Parse(source)
        if (mode.isNone() && !threads && !jspi) { EmitBundle(output, api, packages); return }
        let lines = ArrayList<String>([wasmJsHeader])
        var hasMode = false
        for (r in api.rows where r[0] != "features") {
            if (r[0] == "module") {
                hasMode = true
                jsRequire((mode ?? api.mode) == api.mode, "link mode conflicts with module descriptor")
            }
            lines.add(String.join(r, delimiter: "\t"))
        }
        if (!hasMode) {
            let selected = mode ?? api.mode
            jsRequire(["exe","dylib"].contains(selected), "invalid JS bundle mode")
            lines.add("module\t" + selected)
        }
        let flags = ArrayList<String>(["features"])
        for (flag in api.features where flag != "jspi" && flag != "threads") { flags.add(flag) }
        if (threads || api.features.contains("threads")) { flags.add("threads") }
        if (jspi || api.features.contains("jspi")) { flags.add("jspi") }
        if (flags.size > 1) { lines.add(String.join(flags.toArray(), delimiter: "\t")) }
        EmitBundle(output, WasmJsExportRecord.Parse(String.join(lines.toArray(), delimiter: "\n")), packages)
    }

    private static func publish(dir: Path, stage: Path, stem: String): Unit {
        let old = ArrayList<String>()
        let installed = ArrayList<String>()
        try {
            for (ext in ["providers","d.mts","mjs"]) {
                let dest = dir.join(stem + "." + ext)
                if (exists(dest)) {
                    let info = FileInfo(dest)
                    jsRequire(!info.isSymbolicLink(), "symlink at bundle destination " + dest.toString())
                    jsRequire(if (ext == "providers") { info.isDirectory() } else { info.isRegular() },
                        "incompatible bundle destination " + dest.toString())
                    rename(dest, to: stage.join("old." + ext))
                    old.add(ext)
                }
                if (exists(stage.join(ext))) {
                    rename(stage.join(ext), to: dest)
                    installed.add(ext)
                }
            }
        } catch (e: Exception) {
            for (ext in installed) { remove(dir.join(stem + "." + ext), recursive: true) }
            for (ext in old) { rename(stage.join("old." + ext), to: dir.join(stem + "." + ext)) }
            throw e
        }
    }
}
