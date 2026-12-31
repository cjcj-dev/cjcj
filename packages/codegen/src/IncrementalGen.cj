package cjcj::codegen

import std.collection.*
@When[os != "JS"]
import std.fs.{FileInfo, removeIfExists}
@When[os == "JS"]
import cjcj::basic.{VfsFileInfo as FileInfo, VfsRemoveIfExists as removeIfExists}
import std.sync.Mutex
import cjcj::basic.CANGJIE_VERSION
import cjcj::incremental_compilation.{AtomicCopyFileToCache, CGUContentHash, CGUHasher, CGUObjectCachePath,
    CGUObjectManifest, CGUObjectManifestPath, CopyCachedObjectToOutput, RemoveSupersededCachedObject,
    ShouldUseCGUObjectCache as IncrementalShouldUseCGUObjectCache}
import cjcj::option.{GlobalOptions, InProcessBackendConfig}
import cjcj::utils.{FileUtil, IncrementalCompilationLogger}

private let CGU_CACHE_FORMAT_TAG: String = "cjcj-cgu-obj-v2"

public struct CGUObjectCacheStats {
    public let pkgName: String
    public let total: Int64
    public let hits: Int64
    public let misses: Int64
    public let reusedIndices: Array<Int64>
    public let compiledIndices: Array<Int64>

    public init(pkgName: String, total: Int64, hits: Int64, misses: Int64,
        reusedIndices: Array<Int64>, compiledIndices: Array<Int64>) {
        this.pkgName = pkgName
        this.total = total
        this.hits = hits
        this.misses = misses
        this.reusedIndices = reusedIndices
        this.compiledIndices = compiledIndices
    }
}

private let cguStatsLock = Mutex()
private var lastCGUObjectCacheStats: Option<CGUObjectCacheStats> = None

public func ResetLastCGUObjectCacheStats(): Unit {
    synchronized(cguStatsLock) {
        lastCGUObjectCacheStats = None
    }
}

public func GetLastCGUObjectCacheStats(): Option<CGUObjectCacheStats> {
    return synchronized(cguStatsLock) {
        lastCGUObjectCacheStats
    }
}

internal func RecordCGUObjectCacheStats(stats: CGUObjectCacheStats): Unit {
    synchronized(cguStatsLock) {
        lastCGUObjectCacheStats = Some(stats)
    }
}

// Computes a deterministic 128-bit content hash over a finalized CGU LLVM module
// plus all target/backend/optimization options that influence opt + llc output.
// Because the finalized LLVM bitcode already encodes every function body, global,
// TypeInfo/TypeTemplate, reflection metadata, cross-CGU linkage decision, external
// callee declaration signature, and imported available_externally inline body,
// any semantic or ABI change affecting this CGU invalidates its digest fail-closed.
public func ComputeCGUContentHash(module: LLVMModuleHandle, options: GlobalOptions,
    cfg: Option<InProcessBackendConfig>, pkgName: String, cguIdx: Int64,
    splitNum: Int64, compilerIdentity!: String = ""): Option<CGUContentHash> {
    if (module.isClosed() || module.raw.isNull()) {
        return None
    }
    let bitcode = LLVMWriteBitcodeToMemoryBufferChecked(module)
    if (!bitcode.ok) {
        return None
    }
    let buffer = bitcode.buffer ?? return None
    var digest: Option<CGUContentHash> = None
    try (buf = buffer) {
        let hasher = CGUHasher()
        hasher.UpdateString(CGU_CACHE_FORMAT_TAG)
        hasher.UpdateString(CANGJIE_VERSION)
        if (compilerIdentity.isEmpty()) {
            // Preserve the existing incremental manifest format.
            hasher.UpdateString(pkgName)
            hasher.UpdateInt64(cguIdx)
            hasher.UpdateInt64(splitNum)
        } else {
            // A shared entry follows the finalized IR, independent of split order.
            hasher.UpdateString("shared-object-v1")
            hasher.UpdateString(compilerIdentity)
        }

        let serialized = options.ToSerialized()
        hasher.UpdateInt64(serialized.size)
        for (arg in serialized) {
            hasher.UpdateString(arg)
        }
        hasher.UpdateBool(options.disableBackendOpt)
        hasher.UpdateBool(options.enableFuncSections)
        hasher.UpdateBool(options.enableDataSections)
        hasher.UpdateBool(options.disableReflection)
        hasher.UpdateBool(options.freestanding)
        hasher.UpdateString(options.target.GetEffectiveTripleString())
        hasher.UpdateBool(options.IsCrossCompiling())
        if (let Some(cpu) <- options.targetCPU) {
            hasher.UpdateBool(true)
            hasher.UpdateString(cpu)
        } else {
            hasher.UpdateBool(false)
        }
        if (let Some(features) <- options.targetFeatures) {
            hasher.UpdateBool(true)
            hasher.UpdateString(features)
        } else {
            hasher.UpdateBool(false)
        }
        hasher.UpdateString(options.optPassOptions)
        hasher.UpdateString(options.optArg)
        hasher.UpdateString(options.llcArg)
        hasher.UpdateBool(options.enablePgoInstrGen)
        hasher.UpdateBool(options.enablePgoInstrUse)
        hasher.UpdateString(options.pgoProfileFile)
        if (options.enablePgoInstrUse && !options.pgoProfileFile.isEmpty()) {
            let (ok, pgoBytes, _) = FileUtil.ReadBinaryFileToBuffer(options.pgoProfileFile)
            if (!ok) {
                return None
            }
            hasher.UpdateBool(true)
            hasher.UpdateLengthPrefixedBytes(pgoBytes)
        } else {
            hasher.UpdateBool(false)
        }
        hasher.UpdateBool(options.IsObfuscationEnabled())
        hasher.UpdateInt64(options.backendCacheExtraArgs.size)
        for (extra in options.backendCacheExtraArgs) {
            hasher.UpdateString(extra)
        }
        hasher.UpdateInt64(options.backendCacheInputFiles.size)
        for (inputFile in options.backendCacheInputFiles) {
            hasher.UpdateString(inputFile)
            let (ok, fileBytes, _) = FileUtil.ReadBinaryFileToBuffer(inputFile)
            if (!ok) {
                return None
            }
            hasher.UpdateLengthPrefixedBytes(fileBytes)
        }
        hasher.UpdateBool(options.compileMacroPackage)
        hasher.UpdateString(options.GetStackTraceFormat())

        if (let Some(config) <- cfg) {
            hasher.UpdateString("inproc")
            hasher.UpdateString(config.passes)
            hasher.UpdateString(config.triple)
            hasher.UpdateString(config.cpu)
            hasher.UpdateString(config.features)
            hasher.UpdateString(config.framePointer)
            hasher.UpdateInt32(config.cgOptLevel)
            hasher.UpdateInt32(config.relocMode)
            hasher.UpdateInt32(config.codeModel)
            hasher.UpdateBool(config.functionSections)
            hasher.UpdateBool(config.dataSections)
            hasher.UpdateBool(config.useDefaultDataSections)
            hasher.UpdateBool(config.fastMathContract)
            hasher.UpdateBool(config.verifyOut)
            hasher.UpdateInt32(Int32(config.pgoAction))
            hasher.UpdateString(config.pgoProfileFile)
            hasher.UpdateInt64(config.clArgs.size)
            for (arg in config.clArgs) {
                hasher.UpdateString(arg)
            }
        } else {
            hasher.UpdateString("external-opt-llc")
        }

        let start = unsafe { LLVMGetBufferStart(buf.raw) }
        let size = Int64(unsafe { LLVMGetBufferSize(buf.raw) })
        if (!start.isNull() && size > 0) {
            unsafe { hasher.UpdateLengthPrefixedPointer(start.getChars(), size) }
            digest = Some(hasher.Finish())
        }
    }
    return digest
}

public func ShouldUseCGUObjectCache(options: GlobalOptions): Bool {
    return IncrementalShouldUseCGUObjectCache(options)
}

@When[os != "JS"]
foreign func LLVMSelfhostCompilerIdentity(): CString

// Only the in-process backend has a complete, resolved backend configuration.
// Incremental builds retain their own manifest, eviction policy and split indices.
func StreamObjectCache(options: GlobalOptions, pkgName: String, total: Int64): Option<CGUObjectCacheSession> {
    if (ShouldUseCGUObjectCache(options)) { return Some(CGUObjectCacheSession(options, pkgName, total)) }
    if (!options.enIncrementalCompilation && !options.target.IsWasm() && !options.IsLTOEnabled() &&
        !options.saveTemps && !options.NeedDumpIRToScreen()) {
        let dir = options.objCacheDir
        if (dir.trimAscii().isEmpty()) { return None }
        @When[os == "JS"]
        let identity = ""
        @When[os != "JS"]
        let identity = LLVMCStringToString(unsafe { LLVMSelfhostCompilerIdentity() }) ?? return None
        if (identity.isEmpty()) { return None }
        return Some(CGUObjectCacheSession(options, pkgName, total, sharedDir: dir, compilerIdentity: identity))
    }
    return None
}

// Per-package session coordinating content-hashed CGU .o lookup and storage across
// parallel finalizer workers. Each worker exclusively accesses its own cguIdx slot.
public class CGUObjectCacheSession {
    public let options: GlobalOptions
    public let pkgName: String
    public let splitNum: Int64
    private let sharedDir: String
    let compilerIdentity: String
    private let previousManifest: Option<CGUObjectManifest>
    private let newHashes: Array<Option<CGUContentHash>>
    private let reusedFlags: Array<Bool>
    private let compiledFlags: Array<Bool>
    private let supersededOldHashes: Array<Option<CGUContentHash>>

    public init(options: GlobalOptions, pkgName: String, splitNum: Int64,
        sharedDir!: String = "", compilerIdentity!: String = "") {
        this.sharedDir = sharedDir
        this.compilerIdentity = compilerIdentity
        this.options = options
        this.pkgName = pkgName
        this.splitNum = splitNum
        previousManifest = if (sharedDir.isEmpty()) {
            let path = CGUObjectManifestPath(options, pkgName)
            if (FileUtil.FileExist(path) && let Some(m) <- CGUObjectManifest.Read(path) && m.splitNum == splitNum) {
                Some(m)
            } else { None }
        } else { None }
        newHashes = Array<Option<CGUContentHash>>(splitNum, repeat: None)
        reusedFlags = Array<Bool>(splitNum, repeat: false)
        compiledFlags = Array<Bool>(splitNum, repeat: false)
        supersededOldHashes = Array<Option<CGUContentHash>>(splitNum, repeat: None)
    }

    public func PreviousHash(cguIdx: Int64): Option<CGUContentHash> {
        if (let Some(prev) <- previousManifest) {
            return prev.Get(cguIdx)
        }
        return None
    }

    private func ObjectPath(cguIdx: Int64, hash: CGUContentHash): String {
        if (!sharedDir.isEmpty()) { return FileUtil.JoinPath(sharedDir, hash.ToHex() + ".o") }
        return CGUObjectCachePath(options, pkgName, cguIdx, hash)
    }

    public func LookupCachedObject(cguIdx: Int64, hash: CGUContentHash): Option<String> {
        if (sharedDir.isEmpty() && PreviousHash(cguIdx) != Some(hash)) { return None }
        let cachedPath = ObjectPath(cguIdx, hash)
        if (!FileUtil.FileExist(cachedPath)) { return None }
        try {
            if (FileInfo(cachedPath).size <= 0) { return None }
        } catch (_: Exception) {
            return None
        }
        return Some(cachedPath)
    }

    public func TryReuseCachedObject(cguIdx: Int64, hash: CGUContentHash, destObjPath: String): Bool {
        let cachedPath = LookupCachedObject(cguIdx, hash) ?? return false
        if (!CopyCachedObjectToOutput(cachedPath, destObjPath)) {
            return false
        }
        newHashes[cguIdx] = Some(hash)
        reusedFlags[cguIdx] = true
        return true
    }

    public func StoreCompiledObject(cguIdx: Int64, hash: CGUContentHash, compiledObjPath: String): Unit {
        compiledFlags[cguIdx] = true
        let cachePath = ObjectPath(cguIdx, hash)
        if (AtomicCopyFileToCache(compiledObjPath, cachePath)) {
            newHashes[cguIdx] = Some(hash)
            if (let Some(oldHash) <- PreviousHash(cguIdx) && oldHash != hash) {
                supersededOldHashes[cguIdx] = Some(oldHash)
            }
        }
    }

    public func RecordCompiledUncached(cguIdx: Int64): Unit {
        compiledFlags[cguIdx] = true
    }

    public func Commit(allSucceeded: Bool): CGUObjectCacheStats {
        let reused = ArrayList<Int64>()
        let compiled = ArrayList<Int64>()
        for (i in 0..splitNum) {
            if (reusedFlags[i]) {
                reused.add(i)
            } else if (compiledFlags[i]) {
                compiled.add(i)
            }
        }
        let stats = CGUObjectCacheStats(pkgName, splitNum, reused.size, compiled.size,
            reused.toArray(), compiled.toArray())
        RecordCGUObjectCacheStats(stats)

        let logger = IncrementalCompilationLogger.GetInstance()
        if (logger.IsEnable()) {
            logger.LogLn("CGU object cache (${pkgName}): ${stats.hits}/${stats.total} reused, ${stats.misses} compiled")
        }

        // Shared entries are independently published. Never prune earlier versions:
        // another process may still be compiling or reading them.
        if (!sharedDir.isEmpty()) {
            if (options.enableVerbose) {
                eprintln("Object cache (${pkgName}): ${stats.hits}/${stats.total} reused, ${stats.misses} compiled")
            }
            return stats
        }
        if (allSucceeded && splitNum > 0) {
            let entries = HashMap<Int64, CGUContentHash>(splitNum)
            for (i in 0..splitNum) {
                if (let Some(hash) <- newHashes[i]) {
                    entries[i] = hash
                }
            }
            let manifestPath = CGUObjectManifestPath(options, pkgName)
            if (entries.isEmpty()) {
                try { let _ = removeIfExists(manifestPath) } catch (_: Exception) {}
                for (i in 0..splitNum) {
                    if (let Some(oldHash) <- PreviousHash(i)) {
                        try { let _ = removeIfExists(CGUObjectCachePath(options, pkgName, i, oldHash)) } catch (_: Exception) {}
                    }
                }
            } else if (CGUObjectManifest(splitNum, entries: entries).WriteAtomic(manifestPath)) {
                for (i in 0..splitNum) {
                    if (let Some(oldHash) <- supersededOldHashes[i] && let Some(newHash) <- newHashes[i]) {
                        RemoveSupersededCachedObject(options, pkgName, i, oldHash, newHash)
                    } else if (newHashes[i].isNone() && let Some(oldHash) <- PreviousHash(i)) {
                        try { let _ = removeIfExists(CGUObjectCachePath(options, pkgName, i, oldHash)) } catch (_: Exception) {}
                    }
                }
            }
        }
        return stats
    }
}
