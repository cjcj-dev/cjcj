package cjc

import std.collection.ArrayList
import cjcj::basic.DiagCategory
import cjcj::chir.{ArenaNoHeapAllocChecker, ArenaNoWriteBarrierRecChecker, LocalLoweringTargetChecker}
import cjcj::codegen.{CGUObjectCacheSession, ClearPackageModules, ComputeCGUContentHash,
    GenPackageModules as CodegenGenPackageModules, HasInProcessLLVMTargetForTriple,
    InitInProcessLLVMBackend as InitLLVM, LLVMModuleHandle,
    HasClosedInterfaceTables as CodegenHasClosedInterfaceTables,
    ReadBitcodeExportableSymbols as CodegenReadBitcodeExportableSymbols,
    ReadBitcodeSourceFileName, SavePackageModule, ShouldUseCGUObjectCache}
import cjcj::frontend.{CodeGenBackend, CompilerInstance, GenWithLocalLoweringDiagnostics, GlobalOptions}
import cjcj::incremental_compilation.{CGUPendingEntry, CachedMangleMap}
import cjcj::option.{OutputMode, TempFileKind}
import cjcj::utils.{CJC_ASSERT, ProfileRecorder, ReleasePhaseFreeHeap, TaskQueue, TaskResult}

class LLVMCodeGenBackend <: CodeGenBackend {
    public func EmitPackageBitcode(instance: CompilerInstance, enableIncrement: Bool,
        cachedMangleMap: CachedMangleMap, multiPackage: Bool): Bool {
        return EmitLLVMSimilarBytecode(instance, enableIncrement, cachedMangleMap, multiPackage)
    }

    public func InitInProcessLLVMBackend(argv: Array<String>): (Bool, String) {
        return InitLLVM(argv)
    }

    public func HasTargetForTriple(triple: String): Bool {
        return HasInProcessLLVMTargetForTriple(triple)
    }

    public override func HasClosedInterfaceTables(path: String): Bool {
        return CodegenHasClosedInterfaceTables(path)
    }

    public func ReadBitcodeModuleInfo(bcPath: String): (Bool, String, Option<String>) {
        return ReadBitcodeSourceFileName(bcPath)
    }

    public func ReadBitcodeExportableSymbols(bcPath: String): (Bool, String, Option<String>, Array<String>) {
        return CodegenReadBitcodeExportableSymbols(bcPath)
    }
}

func GenPackageModules(instance: CompilerInstance, enableIncrement: Bool,
    cachedMangleMap: CachedMangleMap): ArrayList<LLVMModuleHandle> {
    let llvmModules = ArrayList<LLVMModuleHandle>()
    if (instance.diag.GetErrorCount() != 0) {
        return llvmModules
    }
    let data = instance.chirData.getOrThrow()
    let arena = data.GetCurrentArenaPackage() ?? return llvmModules
    let codegenOptions = instance.invocation.globalOptions
    codegenOptions.UpdateCachedDirName(arena.name)
    let diag = instance.diag.AsBasicDiagnosticEngine()
    let heap = ArenaNoHeapAllocChecker(diag)
    let barrier = ArenaNoWriteBarrierRecChecker(diag)
    heap.RunOnPackage(arena)
    barrier.RunOnPackage(arena)
    // CodeGen checks the target at the operation that needs local mode support.
    let localLoweringChecker = LocalLoweringTargetChecker(instance.invocation.globalOptions.SupportsLocalModeLowering())
    let generated = GenWithLocalLoweringDiagnostics(instance.diag, localLoweringChecker, { =>
        CodegenGenPackageModules(codegenOptions, enableIncrement, arena, heap, barrier,
            cachedMangleMap: cachedMangleMap, localLoweringChecker: localLoweringChecker)
    })
    let packageModules = match (generated) {
        case Some(modules) => modules
        case None => return llvmModules
    }
    var transferred = false
    var failed = false
    try {
        if (instance.diag.GetErrorCount() != 0) {
            instance.diag.EmitCategoryDiagnostics(DiagCategory.CHIR)
            return llvmModules
        }
        transferred = true
        return packageModules
    } catch (e: Exception) {
        failed = true
        throw e
    } finally {
        // Until return transfers the array to Emit, this scope owns it even
        // when diagnostic emission throws. Never mask that first exception.
        if (!transferred) {
            try {
                ClearPackageModules(packageModules)
            } catch (e: Exception) {
                if (!failed) { throw e }
            }
        }
    }
}

// C++: FrontendTool/DefaultCompilerInstance.cpp:252-299.
private func EmitLLVMSimilarBytecode(instance: CompilerInstance, enableIncrement: Bool,
    cachedMangleMap: CachedMangleMap, multiPackage: Bool): Bool {
    let fullPackageName = instance.chirData.getOrThrow().GetCurrentArenaPackage()
        .map({ pkg => pkg.name }) ?? return true
    let options = instance.invocation.globalOptions
    let compilingMultiplePackages = multiPackage || instance.GetAllArenaPackages().size > 1
    let preFrontendOutputCount = options.frontendOutputFiles.size
    let llvmModules = GenPackageModules(instance, enableIncrement, cachedMangleMap)
    var failed = false
    // This scope owns every generated module, including diagnostic, path and
    // native-writer exception exits. The recorder is closed during unwinding
    // before module disposal, so either cleanup is independent of the other.
    try {
        instance.ReleaseGeneratedCHIR(fullPackageName)
        if (instance.diag.GetErrorCount() != 0 || options.FinalizedStreamFailed()) {
            return false
        }
        let recorder = ProfileRecorder("CodeGen", "Save bc file")
        try {
            options.UpdateCachedDirName(fullPackageName)
            if (ShouldUseCGUObjectCache(options) && !llvmModules.isEmpty()) {
                let session = CGUObjectCacheSession(options, fullPackageName, llvmModules.size)
                let dirtyModules = ArrayList<LLVMModuleHandle>()
                let dirtyPaths = ArrayList<String>()
                var reusedCount: Int64 = 0
                for (index in 0..llvmModules.size) {
                    let suffix = if (llvmModules.size == 1) { "" } else { index.toString() }
                    let hash = ComputeCGUContentHash(llvmModules[index], options, None,
                        fullPackageName, index, llvmModules.size)
                    if (let Some(h) <- hash && let Some(ready) <- options.objectReady &&
                        session.LookupCachedObject(index, h).isSome()) {
                        let objPath = options.CreateFrontendOutput(fullPackageName, suffix, TempFileKind.T_OBJ)
                        if (objPath.isEmpty()) { return false }
                        let objInfo = options.frontendOutputFiles[options.frontendOutputFiles.size - 1]
                        if (session.TryReuseCachedObject(index, h, objPath)) {
                            if (!ready(objInfo)) { return false }
                            llvmModules[index].close()
                            reusedCount++
                            continue
                        }
                        // Reuse copy failed: remove the T_OBJ entry and fall back to normal bitcode emit.
                        let _ = options.frontendOutputFiles.remove(at: options.frontendOutputFiles.size - 1)
                    }
                    let filePath = options.CreateFrontendOutput(fullPackageName, suffix, TempFileKind.T_BC)
                    if (filePath.isEmpty()) { return false }
                    dirtyModules.add(llvmModules[index])
                    dirtyPaths.add(filePath)
                    if (let Some(recordPending) <- options.pendingCGUReady) {
                        recordPending(CGUPendingEntry(filePath, fullPackageName, index, llvmModules.size, hash,
                            oldHash: session.PreviousHash(index)))
                    }
                }
                let saved = SaveGeneratedBitcode(dirtyModules, dirtyPaths,
                    maxWorkers: Int64(options.GetJobs()), disposeAfterWrite: true)
                if (!saved) { return false }
                if (reusedCount == llvmModules.size) {
                    let _ = session.Commit(true)
                }
            } else {
                let allBCFilePath = ArrayList<String>()
                for (index in 0..llvmModules.size) {
                    let suffix = if (llvmModules.size == 1) { "" } else { index.toString() }
                    let filePath = options.CreateFrontendOutput(fullPackageName, suffix, TempFileKind.T_BC)
                    if (filePath.isEmpty()) {
                        return false
                    }
                    allBCFilePath.add(filePath)
                }
                let saved = SaveGeneratedBitcode(llvmModules, allBCFilePath,
                    maxWorkers: Int64(options.GetJobs()), disposeAfterWrite: true)
                if (!saved) {
                    return false
                }
            }

            if (options.enIncrementalCompilation) {
                let emittedModuleCount = ResolveEmittedModuleCount(llvmModules.size, preFrontendOutputCount,
                    options.frontendOutputFiles.size)
                RecordIncrementalBitcodeFiles(instance, options, fullPackageName,
                    compilingMultiplePackages, emittedModuleCount)
            }
            return true
        } finally {
            recorder.close()
        }
    } catch (e: Exception) {
        failed = true
        throw e
    } finally {
        try {
            ClearPackageModules(llvmModules)
            ReleasePhaseFreeHeap(phase: "post-emit-bc")
        } catch (e: Exception) {
            if (!failed) { throw e }
        }
    }
}

internal func ResolveEmittedModuleCount(llvmModuleCount: Int64, preFrontendOutputCount: Int64,
    postFrontendOutputCount: Int64): Int64 {
    if (llvmModuleCount > 0) {
        return llvmModuleCount
    }
    let streamedCount = postFrontendOutputCount - preFrontendOutputCount
    return if (streamedCount > 0) { streamedCount } else { 0 }
}

internal func RecordIncrementalBitcodeFiles(instance: CompilerInstance, options: GlobalOptions,
    fullPackageName: String, compilingMultiplePackages: Bool, moduleCount: Int64): Unit {
    let fileName = options.FrontendOutputStem(fullPackageName)
    if (!compilingMultiplePackages) {
        instance.cachedInfo.bitcodeFilesName.clear()
    }
    if (options.outputMode == OutputMode.OBJ || moduleCount <= 1) {
        instance.cachedInfo.bitcodeFilesName.add(fileName)
    } else {
        for (index in 0..moduleCount) {
            instance.cachedInfo.bitcodeFilesName.add("${index}-${fileName}")
        }
    }
}

// Consume every native writer result before publishing successful codegen/cache state.
// The worker queue joins execution; its join alone does not consume TaskResult failures.
func SaveGeneratedBitcode(modules: ArrayList<LLVMModuleHandle>, paths: ArrayList<String>,
    maxWorkers!: Int64 = 0, disposeAfterWrite!: Bool = false): Bool {
    CJC_ASSERT(modules.size == paths.size)
    if (modules.isEmpty()) {
        return true
    }
    let writeModule = { module: LLVMModuleHandle, path: String =>
        var writeFailed = false
        try {
            let saved = SavePackageModule(module, path)
            if (!saved) {
                eprintln("error: failed to write LLVM bitcode file: " + path)
            }
            saved
        } catch (e: Exception) {
            writeFailed = true
            throw e
        } finally {
            if (disposeAfterWrite) {
                try { module.close() } catch (e: Exception) {
                    if (!writeFailed) { throw e }
                }
            }
        }
    }
    if (modules.size == 1) {
        return writeModule(modules[0], paths[0])
    }
    let width = if (maxWorkers > 0 && maxWorkers < modules.size) { maxWorkers } else { modules.size }
    let queue = TaskQueue(width)
    let results = ArrayList<TaskResult<Bool>>()
    for (index in 0..modules.size) {
        let module = modules[index]
        let path = paths[index]
        results.add(queue.AddTask<Bool>({ => writeModule(module, path) }, priority: UInt64(modules.size - index)))
    }
    queue.RunAndWaitForAllTasksCompleted()
    return CollectBitcodeWriteResults(results)
}

// All workers have joined before result consumption. Retain the first exception
// while draining every result, then propagate it with its original type/message.
func CollectBitcodeWriteResults(results: ArrayList<TaskResult<Bool>>): Bool {
    var saved = true
    var firstFailure: Option<Exception> = None
    for (result in results) {
        try {
            let moduleSaved = result.get()
            saved = moduleSaved && saved
        } catch (e: Exception) {
            if (let None <- firstFailure) {
                firstFailure = Some(e)
            }
        }
    }
    if (let Some(failure) <- firstFailure) {
        throw failure
    }
    return saved
}
