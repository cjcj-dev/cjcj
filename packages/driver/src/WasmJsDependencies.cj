package cjcj::driver

import std.collection.*
import std.fs.*

// Preserve each struct's field order. The archive's module mode belongs to its
// build, while JSPI and the other ABI requirements follow its exported API.
func MergeWasmJsRecords(primary: WasmJsExportRecord, dependencies: Array<WasmJsExportRecord>,
    resolveTypes!: Bool = true): WasmJsExportRecord {
    let references = ArrayList<Array<String>>()
    let lines = ArrayList<String>([wasmJsHeader])
    let flags = HashSet<String>()
    let declarations = HashMap<String, String>()
    let seen = HashSet<String>()
    for (record in [primary].concat(dependencies)) {
        // Compare the complete declaration, including overloads and ordered
        // fields. Deduplicating individual rows can silently combine two APIs.
        let locals = HashMap<String, ArrayList<String>>()
        for (row in record.rows) {
            let name = match (row[0]) {
                case "func" | "export-func" | "export-class" | "export-struct" | "export-interface" => row[3]
                case "member" | "callback" | "promise" | "future" => row[1]
                case "export-var" => jsAccessor("get", row[3])
                case _ => ""
            }
            if (name.isEmpty()) { continue }
            let values = locals.get(name) ?? ArrayList<String>()
            values.add(String.join(row, delimiter: "\t"))
            locals.add(name, values)
        }
        for ((name, values) in locals) {
            let declaration = String.join(values.toArray(), delimiter: "\n")
            if (let Some(old) <- declarations.get(name)) {
                jsRequire(old == declaration, "conflicting JavaScript export " + name)
            } else { declarations.add(name, declaration) }
        }
        flags.add(all: record.features)
        for (row in record.rows) {
            if (row[0] == "features" || row[0] == "module") { continue }
            if (resolveTypes && row[0] == "type-ref") { references.add(row); continue }
            let line = String.join(row, delimiter: "\t")
            if (seen.add(line)) { lines.add(line) }
        }
    }
    for (row in primary.rows where row[0] == "module") { lines.add(String.join(row, delimiter: "\t")) }
    if (!flags.isEmpty()) { lines.add("features\t" + String.join(flags.toArray(), delimiter: "\t")) }
    let merged = WasmJsExportRecord.Parse(String.join(lines.toArray(), delimiter: "\n"))
    for (ref in references) {
        let name = ref[3]
        jsRequire(merged.types.get(name).map({ r =>
            ["export-class", "export-struct"].contains(r[0]) && r[1] == ref[1] && r[2] == ref[2]
        }) ?? false, "unresolved boundary type " + ref[1] + "." + ref[2] + " as " + name)
    }
    return merged
}

class WasmJsDependencies {
    let records = ArrayList<WasmJsExportRecord>()
    let packages = ArrayList<WasmJsAssetPackage>()
    let exports = HashSet<String>()

    func Collect(args: Array<String>): Unit {
        let dirs = ArrayList<String>()
        let libs = ArrayList<String>()
        var i = 0
        while (i < args.size) {
            let arg = args[i]
            if ((arg == "-L" || arg == "-l") && i + 1 < args.size) {
                i++
                if (arg == "-L") { dirs.add(args[i]) } else { libs.add("-l" + args[i]) }
            } else if (arg.startsWith("-L")) { dirs.add(arg[2..]) }
            else if (arg.startsWith("-l") || arg.endsWith(".a")) { libs.add(arg) }
            i++
        }
        let seen = HashSet<String>()
        for (lib in libs) {
            var path = lib
            if (lib.startsWith("-l")) {
                let name = "lib" + lib[2..] + ".a"
                path = ""
                for (dir in dirs) {
                    let candidate = FileUtil.JoinPath(dir, name)
                    if (FileUtil.FileExist(candidate)) { path = candidate; break }
                }
            }
            if (path.isEmpty() || !FileUtil.FileExist(path + ".wasm-js-exports")) { continue }
            let sidecar = canonicalize(path + ".wasm-js-exports").toString()
            if (seen.add(sidecar)) { readArchive(path, sidecar) }
        }
    }

    private func readArchive(path: String, sidecar: String): Unit {
        let api = WasmJsExportRecord.Parse(String.fromUtf8(File.readFrom(sidecar)))
        records.add(api)
        for (op in api.operations) {
            if (op.op == "import") { continue }
            if (op.op == "callback") {
                exports.add(op.row[2])
                exports.add(op.row[3])
            } else if (api.types.get(op.owner).map({ t => t[0] }) != Some("export-interface")) {
                exports.add(op.symbol)
            }
        }
        for ((_, row) in api.types where ["export-class","export-struct"].contains(row[0])) {
            for (symbol in row[4..]) { exports.add(symbol) }
        }
        for ((_, row) in api.futureResults) { exports.add(all: row[2..]) }
        let owners = HashSet<String>()
        for ((_, row) in api.providers where owners.add(row[2])) {
            let root = Path(path + ".providers").join(jsPackageKey(row[2]))
            if (!exists(root)) { continue }
            let assets = ArrayList<String>()
            archiveAssets(root, "", assets)
            packages.add(WasmJsAssetPackage(row[2], root.toString(), assets: assets.toArray()))
        }
    }

    private func archiveAssets(root: Path, prefix: String, assets: ArrayList<String>): Unit {
        for (entry in Directory.readFrom(root)) {
            let name = prefix + entry.name
            jsRequire(!entry.isSymbolicLink(), "symlink in archived provider " + name)
            if (entry.isDirectory()) { archiveAssets(root.join(entry.name), name + "/", assets) }
            else { assets.add(name) }
        }
    }
}
