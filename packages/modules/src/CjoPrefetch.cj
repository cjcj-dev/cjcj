package cjcj::modules

import cjcj::ast.Package
import cjcj::utils.{FileUtil, TaskQueue, TaskResult}
import std.fs.OpenMode
import std.env.getVariable
import std.fs.File as CjoPrefetchFile
import std.collection.*

// Each recursive header walk keeps its own ordered cursor; all windows share the owner's byte budget.
class ImportedCjoPrefetchWindow {
    let paths = ArrayList<String>()
    let consumed = HashSet<String>()
    var next: Int64 = 0
}

private const IMPORTED_CJO_PREFETCH_BYTES: Int64 = 8 * 1024 * 1024

// A stat-sized reservation must also bound the read itself if the file changes afterwards.
// Failed, resized, or incomplete speculation falls back to the original ordered reader/diagnostics.
private func ReadPrefetchedCjoBytes(path: String, expectedSize: Int64): Option<Array<UInt8>> {
    try (file = CjoPrefetchFile(path, OpenMode.Read)) {
        if (file.length != expectedSize) { return None }
        let data = Array<UInt8>(expectedSize, repeat: 0u8)
        var offset: Int64 = 0
        while (offset < data.size) {
            let count = file.read(data[offset..])
            if (count == 0) { return None }
            offset += count
        }
        if (file.length != expectedSize) { return None }
        return data
    } catch (e: Exception) {
        return None
    }
    return None
}

// Pure verify/index result computed on an import prefetch worker for one CJO buffer.
public class PrebuiltCjoArtifacts {
    public let dataSize: Int64
    public let verified: Bool
    public let index: Option<CjoPackageIndex>
    public let vector: Int64
    public let source: Bool
    public let macroPkg: Bool
    public let packageName: String

    init(dataSize: Int64) {
        this.dataSize = dataSize
        this.verified = false
        this.index = None
        this.vector = -1
        this.source = false
        this.macroPkg = false
        this.packageName = ""
    }

    init(dataSize: Int64, index: Option<CjoPackageIndex>, vector: Int64, source: Bool, macroPkg: Bool,
        packageName: String) {
        this.dataSize = dataSize
        this.verified = true
        this.index = index
        this.vector = vector
        this.source = source
        this.macroPkg = macroPkg
        this.packageName = packageName
    }
}

// Bytes in, artifacts out: never touches diagnostics, SourceManager, packages or ImportManager
// maps. Any failure yields an unverified, index-less result and the owner reruns the original
// serial VerifyForData/BuildDeclIndex, which reports exactly the serial diagnostics.
public func PrebuildCjoArtifacts(data: Array<UInt8>, source: Bool, buildIndex: Bool): PrebuiltCjoArtifacts {
    try {
        let reader = CjoFlatBuffer(data)
        if (!reader.VerifyPackageBuffer()) { return PrebuiltCjoArtifacts(data.size) }
        let root = reader.RootTable()
        let vector = reader.VectorField(root, 20)
        let types = reader.VectorField(root, 18)
        let macroPkg = reader.U8Field(root, 26, 0u8) != 0u8
        let name = reader.StringField(root, 8)
        var index: Option<CjoPackageIndex> = None
        if (buildIndex && vector >= 0 && types >= 0) {
            // jobs=1: the row table is identical for every job count and the batch is the parallel unit.
            try {
                index = Some(CjoPackageIndex(reader, vector, source, macroPkg, 1, name))
            } catch (_: Exception) {
                index = None
            }
        }
        return PrebuiltCjoArtifacts(data.size, index, vector, source, macroPkg, name)
    } catch (_: Exception) {
        return PrebuiltCjoArtifacts(data.size)
    }
}

private func ReadAndPrebuildCjo(path: String, expectedSize: Int64, source: Bool,
    buildIndex: Bool): Option<(Array<UInt8>, PrebuiltCjoArtifacts)> {
    let bytes = ReadPrefetchedCjoBytes(path, expectedSize) ?? return None
    return Some((bytes, PrebuildCjoArtifacts(bytes, source, buildIndex)))
}

extend ImportManager {
    func DiscoverImportedCjoPaths(pkg: Package): ImportedCjoPrefetchWindow {
        let window = ImportedCjoPrefetchWindow()
        if (globalOptions.GetJobs() <= 1u64) { return window }
        let paths = window.paths
        let seen = HashSet<String>()
        let searchPaths = searchPath.toArray()
        let candidatePaths = HashMap<String, String>()
        // Name binding and dependency discovery remain ordered: speculation only reads bytes,
        // never registers a package, updates an alias, or reports an error.
        for (file in pkg.files) {
            for (spec in file.imports) {
                if (spec.IsImportMulti() || !spec.withImplicitExport) { continue }
                for (name in spec.content.GetPossiblePackageNames()) {
                    if (GetPackage(name).isSome()) { break }
                    let path = if (let Some(cached) <- candidatePaths.get(name)) {
                        cached
                    } else {
                        let found = FileUtil.FindSerializationFile(name, ".cjo", searchPaths)
                        candidatePaths[name] = found
                        found
                    }
                    if (path.isEmpty()) { continue }
                    if (!prefetchedCjoData.contains(path) && seen.add(path)) {
                        paths.add(path)
                    }
                    break
                }
            }
        }
        return window
    }

    private func TracePrefetchedCjoBytes(event: String): Unit {
        if ((getVariable("CJCJ_BACKEND_CONCURRENCY_TRACE") ?? "") == "1") {
            eprintln("CJCJ_CJO_PREFETCH ${event} pending=${prefetchedCjoBytes} peak=${peakPrefetchedCjoBytes} limit=${IMPORTED_CJO_PREFETCH_BYTES}")
        }
    }

    func RemovePrefetchedCjoBytes(path: String): Unit {
        prebuiltCjoArtifacts.remove(path)
        if (let Some(data) <- prefetchedCjoData.get(path)) {
            prefetchedCjoData.remove(path)
            prefetchedCjoBytes -= data.size
            TracePrefetchedCjoBytes("release")
        }
    }

    func ClearPrefetchedCjoBytes(): Unit {
        prefetchedCjoData.clear()
        prebuiltCjoArtifacts.clear()
        prefetchedCjoBytes = 0
        TracePrefetchedCjoBytes("clear")
        peakPrefetchedCjoBytes = 0
    }

    private func PrefetchImportedCjoBytes(window: ImportedCjoPrefetchWindow): Unit {
        let width = Int64(globalOptions.GetJobs())
        if (width <= 1) { return }
        let paths = ArrayList<String>()
        let sizes = ArrayList<Int64>()
        // Retained parent-window buffers and this batch's in-flight allocations share one limit.
        while (window.next < window.paths.size && paths.size < width) {
            let path = window.paths[window.next]
            if (window.consumed.contains(path) || prefetchedCjoData.contains(path)) { window.next++; continue }
            let size = FileUtil.GetFileSize(path)
            if (size <= 0 || size > IMPORTED_CJO_PREFETCH_BYTES) {
                window.next++
                TracePrefetchedCjoBytes("ordered-read")
                continue
            }
            if (size > IMPORTED_CJO_PREFETCH_BYTES - prefetchedCjoBytes) { break }
            window.next++
            paths.add(path)
            sizes.add(size)
            prefetchedCjoBytes += size
        }
        if (paths.isEmpty()) { return }
        if (prefetchedCjoBytes > peakPrefetchedCjoBytes) { peakPrefetchedCjoBytes = prefetchedCjoBytes }
        TracePrefetchedCjoBytes("reserve")
        let queue = TaskQueue(width)
        let results = ArrayList<TaskResult<Option<(Array<UInt8>, PrebuiltCjoArtifacts)>>>()
        let source = importSrcCode
        // A lone buffer keeps the serial index build, which fans rows out over all jobs.
        let buildIndex = paths.size >= 2
        for (idx in 0..paths.size) {
            let path = paths[idx]
            let size = sizes[idx]
            results.add(queue.AddTask<Option<(Array<UInt8>, PrebuiltCjoArtifacts)>>({ =>
                ReadAndPrebuildCjo(path, size, source, buildIndex)
            }))
        }
        try {
            queue.RunAndWaitForAllTasksCompleted()
        } catch (e: Exception) {
            for (size in sizes) { prefetchedCjoBytes -= size }
            throw e
        }
        var firstFailure: Option<Exception> = None
        for (idx in 0..results.size) {
            try {
                let data = results[idx].get()
                if (let Some(entry) <- data) {
                    prefetchedCjoData[paths[idx]] = entry[0]
                    prebuiltCjoArtifacts[paths[idx]] = entry[1]
                } else {
                    prefetchedCjoBytes -= sizes[idx]
                }
            } catch (e: Exception) {
                prefetchedCjoBytes -= sizes[idx]
                if (firstFailure.isNone()) { firstFailure = Some(e) }
            }
        }
        TracePrefetchedCjoBytes("ready")
        if (let Some(e) <- firstFailure) { throw e }
    }

    func ConsumeImportedCjoBytes(path: String,
        window: ImportedCjoPrefetchWindow): (Bool, Array<UInt8>, String, Option<PrebuiltCjoArtifacts>) {
        PrefetchImportedCjoBytes(window)
        window.consumed.add(path)
        if (let Some(data) <- prefetchedCjoData.get(path)) {
            let prebuilt = prebuiltCjoArtifacts.get(path)
            RemovePrefetchedCjoBytes(path)
            return (true, data, "", prebuilt)
        }
        let (ok, data, reason) = FileUtil.ReadBinaryFileToBuffer(path)
        return (ok, data, reason, None)
    }
}
