package cjcj::driver

import std.collection.*
import std.fs.*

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

private func readWasmUleb128(bytes: Array<UInt8>, start: Int64, limit: Int64): ?(Int64, Int64) {
    var result: Int64 = 0
    var shift: Int64 = 0
    var pos = start
    while (pos < limit && shift < 35) {
        let b = Int64(bytes[pos])
        pos += 1
        if (shift == 28 && (b & 0xF0) != 0) {
            return None
        }
        result |= (b & 0x7F) << shift
        if ((b & 0x80) == 0) {
            return Some((result, pos))
        }
        shift += 7
    }
    return None
}

private func readWasmImportedMemoryLimits(path: String): ?(Int64, Int64) {
    if (path.isEmpty() || !exists(path)) { return None }
    let info = FileInfo(path)
    if (info.isSymbolicLink() || !info.isRegular()) { return None }
    let bytes = File.readFrom(path)
    if (bytes.size < 8 ||
        bytes[0] != 0x00u8 || bytes[1] != 0x61u8 || bytes[2] != 0x73u8 || bytes[3] != 0x6Du8 ||
        bytes[4] != 0x01u8 || bytes[5] != 0x00u8 || bytes[6] != 0x00u8 || bytes[7] != 0x00u8) {
        return None
    }
    var pos: Int64 = 8
    while (pos < bytes.size) {
        let secId = bytes[pos]
        pos += 1
        let (secSize, bodyStart) = readWasmUleb128(bytes, pos, bytes.size) ?? return None
        let secEnd = bodyStart + secSize
        if (secSize < 0 || secEnd > bytes.size) { return None }
        if (secId != 2u8) {
            pos = secEnd
            continue
        }
        var p = bodyStart
        let (count, nextP) = readWasmUleb128(bytes, p, secEnd) ?? return None
        p = nextP
        for (_ in 0..count) {
            let (modLen, p1) = readWasmUleb128(bytes, p, secEnd) ?? return None
            if (modLen < 0 || p1 + modLen > secEnd) { return None }
            let (nameLen, p2) = readWasmUleb128(bytes, p1 + modLen, secEnd) ?? return None
            if (nameLen < 0 || p2 + nameLen + 1 > secEnd) { return None }
            let kind = bytes[p2 + nameLen]
            p = p2 + nameLen + 1
            match (kind) {
                case 0x00u8 => // func: typeidx
                    let (_, np) = readWasmUleb128(bytes, p, secEnd) ?? return None
                    p = np
                case 0x01u8 => // table: reftype + limits
                    if (p + 2 > secEnd) { return None }
                    let tFlags = bytes[p + 1]
                    let (_, pMin) = readWasmUleb128(bytes, p + 2, secEnd) ?? return None
                    p = if ((tFlags & 0x01u8) != 0u8) {
                        let (_, pMax) = readWasmUleb128(bytes, pMin, secEnd) ?? return None
                        pMax
                    } else {
                        pMin
                    }
                case 0x02u8 => // memory: limits (bit 0 = hasMax, bit 1 = shared)
                    if (p >= secEnd) { return None }
                    let mFlags = bytes[p]
                    if ((mFlags & 0xFCu8) != 0u8) { return None }
                    let (minPages, pMin) = readWasmUleb128(bytes, p + 1, secEnd) ?? return None
                    let maxPages = if ((mFlags & 0x01u8) != 0u8) {
                        let (m, _) = readWasmUleb128(bytes, pMin, secEnd) ?? return None
                        m
                    } else if (minPages > 512) {
                        minPages
                    } else {
                        512
                    }
                    if (minPages >= 0 && minPages <= maxPages && maxPages <= 65536) {
                        return Some((minPages, maxPages))
                    }
                    return None
                case 0x03u8 => // global: valtype + mut
                    if (p + 2 > secEnd) { return None }
                    p += 2
                case 0x04u8 => // tag: attribute + typeidx
                    if (p + 1 > secEnd) { return None }
                    let (_, np) = readWasmUleb128(bytes, p + 1, secEnd) ?? return None
                    p = np
                case _ => return None
            }
        }
        return None
    }
    return None
}

public class WasmJsBundleEmitter {
    public static func EmitBundle(output: String, record: WasmJsExportRecord, packages: Array<WasmJsAssetPackage>,
        manifest!: Bool = false): Unit {
        emit(output, record, packages, manifest, false)
    }

    static func EmitArchive(output: String, record: WasmJsExportRecord, packages: Array<WasmJsAssetPackage>): Unit {
        emit(output, record, packages, true, true)
    }

    private static func emit(output: String, record: WasmJsExportRecord, packages: Array<WasmJsAssetPackage>,
        manifest: Bool, archive: Bool): Unit {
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
            if (!archive) {
                File.writeTo(stage.join("mjs"), WasmJsAdapterGenerator.Generate(record, stem).toArray())
                File.writeTo(stage.join("d.mts"), WasmJsDtsGenerator.Generate(record).toArray())
            }
            if (manifest) { File.writeTo(stage.join("wasm-js-exports"), record.Serialize().toArray()) }
            Directory.create(lock)
            try { publish(dir, stage, stem, path.fileName, manifest, archive) } finally { remove(lock) }
        } finally { remove(stage, recursive: true) }
    }

    // Apply explicit runtime requirements even to object-only links and archives
    // without an interop surface. Archive consumers inherit these through the sidecar.
    static func RuntimeFeatures(api: WasmJsExportRecord, jspi: Bool, stackSwitching: Bool): WasmJsExportRecord {
        if (!jspi && !stackSwitching) { return api }
        let flags = if (stackSwitching) { "jspi\tstack-switching" } else { "jspi" }
        return MergeWasmJsRecords(api, [WasmJsExportRecord.Parse(wasmJsHeader + "\nfeatures\t" + flags)])
    }

    public static func EmitBundle(output: String, source: String, packages: Array<WasmJsAssetPackage>,
        mode!: ?String = None, threads!: Bool = false, jspi!: Bool = false, stackSwitching!: Bool = false,
        manifest!: Bool = false): Unit {
        let api = RuntimeFeatures(WasmJsExportRecord.Parse(source), jspi, stackSwitching)
        let useThreads = threads || api.features.contains("threads")
        let hasMemoryLimit = api.features.any { f => f.startsWith("memory=") }
        if (mode.isNone() && !threads && !(useThreads && !hasMemoryLimit)) {
            EmitBundle(output, api, packages, manifest: manifest)
            return
        }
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
        for (flag in api.features where flag != "threads") { flags.add(flag) }
        if (useThreads) { flags.add("threads") }
        if (useThreads && !hasMemoryLimit) {
            if (let Some((minPages, maxPages)) <- readWasmImportedMemoryLimits(output)) {
                flags.add("memory=${minPages}:${maxPages}")
            }
        }
        if (flags.size > 1) { lines.add(String.join(flags.toArray(), delimiter: "\t")) }
        EmitBundle(output, WasmJsExportRecord.Parse(String.join(lines.toArray(), delimiter: "\n")), packages, manifest: manifest)
    }

    private static func publish(dir: Path, stage: Path, stem: String, binary: String, manifest: Bool, archive: Bool): Unit {
        let old = ArrayList<String>()
        let installed = ArrayList<String>()
        func destination(ext: String): Path {
            return dir.join((if (ext == "wasm-js-exports") { binary } else { stem }) + "." + ext)
        }
        try {
            let outputs = ArrayList<String>(["providers"])
            if (!archive) { outputs.add(all: ["d.mts","mjs"]) }
            if (manifest) { outputs.add("wasm-js-exports") }
            for (ext in outputs) {
                let dest = destination(ext)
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
            for (ext in installed) { remove(destination(ext), recursive: true) }
            for (ext in old) { rename(stage.join("old." + ext), to: destination(ext)) }
            throw e
        }
    }
}
