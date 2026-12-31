package cjcj::codegen

import std.collection.*
import std.sort.*
import cjcj::option.{CGUOptTier, CGUOptTierWeight, ResolveTieredBackendConfig, ShouldOptimizeFrontendLoops}
internal import cjcj::option.FinalizedModuleStream
import cjcj::mangle.SPECIAL_NAME_FOR_INIT_FUNCTION
import cjcj::mangle.SPECIAL_NAME_FOR_INIT_FLAG_RESET_FUNCTION
import cjcj::mangle.SPECIAL_NAME_FOR_INIT_LITERAL_FUNCTION
import cjcj::mangle.SPECIAL_NAME_FOR_INIT_RESET_FUNCTION
import cjcj::option.GlobalOptions
import cjcj::utils.{ProfileRecorder, TaskQueue, TaskResult}

// Every CGModule owns its LLVM context, module and builders, so modules generate independently.
// --jobs bounds the queue. --debug-codegen and the explicit disable flag stay on the calling thread.
func IsModuleGenerationSerial(options: GlobalOptions): Bool {
    return options.disableCodegenConcurrency || options.codegenDebugMode
}

// Longest-processing-time-first start order for split-module tasks. TaskQueue
// sorts ascending and pops from the tail, so a larger priority starts earlier.
// Modules are ranked by load, heaviest first; equal loads keep split order. The
// result is a permutation of 1..n, so the start order never depends on sort
// stability. Only start order changes: results are still consumed by index.
internal func ModuleLPTPriorities(loads: Array<Int64>): Array<UInt64> {
    let n = loads.size
    let order = ArrayList<Int64>(n)
    for (i in 0..n) { order.add(i) }
    sort(order, by: { a: Int64, b: Int64 =>
        if (loads[a] != loads[b]) { loads[b].compare(loads[a]) } else { a.compare(b) }
    })
    let priorities = Array<UInt64>(n, repeat: 0u64)
    for (rank in 0..n) { priorities[order[rank]] = UInt64(n - rank) }
    return priorities
}

// Incremental builds keep cached split indices, so index order is not load order.
// Weight each module's backend cost by its optimization tier so hot O2/O3 modules
// always claim workers first and cold/metadata modules fill the tail.
private func ModuleGenerationPriorities(cgModules: ArrayList<CGModule>): Array<UInt64> {
    return ModuleLPTPriorities(Array<Int64>(cgModules.size, { i =>
        let ctx = cgModules[i].GetCGContext()
        let sub = ctx.GetSubCHIRPackage()
        let level = ctx.GetCompileOptions().optimizationLevel
        sub.backendCost * CGUOptTierWeight(sub.optTier, level)
    }))
}

private func GetModuleGenerationWidth(cgPkgContext: CGPkgContext, modules: Int64): Int64 {
    let jobs = Int64(cgPkgContext.GetGlobalOptions().GetJobs())
    let width = if (modules < jobs) { modules } else { jobs }
    return if (width > 0) { width } else { 1 }
}

// GenPackageModules collects names directly. Other callers retain them in cgPkgContext.
internal func GenSubCHIRPackages(cgPkgContext: CGPkgContext, localizedSymbols!: Option<HashSet<String>> = None,
    owners!: Option<ArenaOwnerIndex> = None): Unit {
    try (recorder = ProfileRecorder("EmitIR", "GenSubCHIRPackages")) {
        let cgModules = cgPkgContext.GetCGModules()
        cgPkgContext.SetArenaOwners(cgModules.map({ mod => mod.GetCGContext().GetSubCHIRPackage() }), index: owners)
        let options = cgPkgContext.GetGlobalOptions()
        if (options.NeedDumpIRToFile()) {
            ClearOldIRDumpFiles(options.output, cgPkgContext.GetCurrentPkgName())
        }
        // Choose the barrier representation before building any bodies. Both
        // batch output and the object caches serialize the module.
        let streamPaths = ArrayList<String>()
        let stream = PlanFinalizedModuleStream(cgPkgContext, streamPaths)
        let cguCache: Option<CGUObjectCacheSession> = if (let Some(_) <- stream) {
            StreamObjectCache(options, cgPkgContext.GetCurrentPkgName(), cgModules.size)
        } else { None }
        let serialize = stream.isNone() || cguCache.isSome()
        for (cgModule in cgModules) { cgModule.needsSerializableBarriers = serialize }
        let threadNum = GetModuleGenerationWidth(cgPkgContext, cgModules.size)
        let priorities = if (IsModuleGenerationSerial(options)) {
            Array<UInt64>()
        } else {
            ModuleGenerationPriorities(cgModules)
        }
        if (IsModuleGenerationSerial(options)) {
            for (cgModule in cgModules) {
                GenSubCHIRPackage(cgModule)
            }
        } else {
            let taskQueueDefinitions = TaskQueue(threadNum)
            let results = ArrayList<TaskResult<Unit>>()
            for (i in 0..cgModules.size) {
                let cgModule = cgModules[i]
                results.add(taskQueueDefinitions.AddTask<Unit>({ => GenSubCHIRPackage(cgModule) },
                    priority: priorities[i]))
            }
            taskQueueDefinitions.RunAndWaitForAllTasksCompleted()
            ConsumeModuleGenerationResults(results)
        }
        cgPkgContext.CheckArenaEmissions()
        // This is the sole cross-module IR-reading phase. Do not enqueue any
        // finalizer until it returns; per-module contexts alone do not protect
        // foreign-module Value pointers obtained while building the reset graph.
        for (cgModule in cgModules where cgModule.GetCGContext().GetSubCHIRPackage().mainModule) {
            GenPackageEntryIR(cgModule)
        }
        if (IsModuleGenerationSerial(options)) {
            for (cgModule in cgModules) {
                GenSubCHIRPackagePart2(cgModule)
            }
        } else {
            let taskQueueFinalize = TaskQueue(threadNum)
            let results = ArrayList<TaskResult<Unit>>()
            for (i in 0..cgModules.size) {
                let cgModule = cgModules[i]
                results.add(taskQueueFinalize.AddTask<Unit>({ => GenSubCHIRPackagePart2(cgModule) },
                    priority: priorities[i]))
            }
            taskQueueFinalize.RunAndWaitForAllTasksCompleted()
            ConsumeModuleGenerationResults(results)
        }
        // Pure std.* unused init pruning now runs semantically at CHIR level before splitting.
        cgPkgContext.CollectCrossModuleReferences()
        if (let Some(names) <- localizedSymbols) { names.add(all: cgPkgContext.GetLocalizedSymbols()) }
        FinalizeSplitModules(cgPkgContext, localizedSymbols, stream, streamPaths, priorities, cguCache)
        if (options.NeedDumpIRToScreen()) {
            for (cgModule in cgModules) {
                DumpIR(RequirePackageModule(cgModule), "")
            }
        }
    }
}

// Streaming is active only for in-process object emission; non-in-process paths
// (--save-temps, LTO, custom opt/llc flags, screen IR dumps) emit batch bitcode.
private func PlanFinalizedModuleStream(cgPkgContext: CGPkgContext,
    paths: ArrayList<String>): Option<FinalizedModuleStream> {
    let options = cgPkgContext.GetGlobalOptions()
    let total = cgPkgContext.GetCGModules().size
    if (total == 0 || options.NeedDumpIRToScreen()) {
        return None
    }
    let stream = (options as FinalizedModuleStream) ?? return None
    stream.PrepareFinalizedBitcode(total)
    if (let None <- stream.GetInProcessBackendConfig()) {
        return None
    }
    let planned = stream.PlanFinalizedBitcode(cgPkgContext.GetCurrentPkgName(), total) ?? return None
    if (planned.size != total) {
        throw IllegalStateException("finalized module stream planned ${planned.size} paths for ${total} modules")
    }
    paths.add(all: planned)
    return Some(stream)
}

// CollectCrossModuleReferences has published the complete owner-reference set. Both
// linkage and DCE now touch only the worker's module and read that immutable set.
private func FinalizeSplitModules(pkgCtx: CGPkgContext, localizedSymbols: Option<HashSet<String>>,
    stream: Option<FinalizedModuleStream>,
    streamPaths: ArrayList<String>, priorities: Array<UInt64>, cguCache: Option<CGUObjectCacheSession>): Unit {
    let modules = pkgCtx.GetCGModules()
    let options = pkgCtx.GetGlobalOptions()
    let pkgName = pkgCtx.GetCurrentPkgName()
    let cfg = stream.flatMap({ sink => sink.GetInProcessBackendConfig() })
    let streamed = stream.isSome()
    let allSucceeded = Box<Bool>(true)
    let finish = { index: Int64, names: ArrayList<String>, saved: Bool =>
        if (!saved) { allSucceeded.value = false }
        if (let Some(output) <- localizedSymbols) {
            output.add(all: names)
        } else {
            for (name in names) { pkgCtx.AddLocalizedSymbol(name) }
        }
        if (let Some(sink) <- stream) {
            sink.PublishFinalizedBitcode(index, saved)
        }
    }
    let width = GetModuleGenerationWidth(pkgCtx, modules.size)
    if (width <= 1 || IsModuleGenerationSerial(options)) {
        try {
            for (i in 0..modules.size) {
                let path = if (streamed) { streamPaths[i] } else { "" }
                let (names, saved) = FinalizeSplitModule(modules[i], streamed, path, cfg, cguCache, pkgName, i, modules.size)
                finish(i, names, saved)
            }
        } catch (e: Exception) {
            allSucceeded.value = false
            throw e
        } finally {
            if (let Some(cache) <- cguCache) { let _ = cache.Commit(allSucceeded.value) }
        }
        return
    }
    let queue = TaskQueue(width)
    let results = ArrayList<TaskResult<(ArrayList<String>, Bool)>>()
    for (i in 0..modules.size) {
        let module = modules[i]
        let path = if (streamed) { streamPaths[i] } else { "" }
        let idx = i
        let total = modules.size
        let prio = if (i < priorities.size) { priorities[i] } else { UInt64(modules.size - i) }
        results.add(queue.AddTask<(ArrayList<String>, Bool)>(
            { => FinalizeSplitModule(module, streamed, path, cfg, cguCache, pkgName, idx, total) },
            priority: prio))
    }
    queue.RunInBackground()
    try {
        // Consume in split order as soon as each module is ready.
        for (i in 0..modules.size) {
            let (names, saved) = results[i].get()
            finish(i, names, saved)
        }
    } catch (e: Exception) {
        allSucceeded.value = false
        throw e
    } finally {
        // Also join on a stream or worker failure before the caller frees modules.
        queue.WaitForAllTasksCompleted()
        if (let Some(cache) <- cguCache) { let _ = cache.Commit(allSucceeded.value) }
    }
}

private func FinalizeModuleLinkage(module: CGModule): ArrayList<String> {
    let names = SetSymbolLinkageType(module)
    GenerateBinarySectionInfo(module)
    module.EraseUselessGVAndFunctions()
    module.FinalizeDebugInfo()
    let options = module.GetCGContext().GetCompileOptions()
    if (ShouldOptimizeFrontendLoops(options) && !options.enableCompileDebug && !options.enableCoverage) {
        let rawModule = RequirePackageModule(module).raw
        HintSingleUseStructReturns(rawModule)
        HintColdExitDispatchers(rawModule)
    }
    return names
}

private func FinalizeSplitModule(module: CGModule, streamed: Bool, path: String,
    cfg: Option<InProcessBackendConfig>, cguCache: Option<CGUObjectCacheSession>,
    pkgName: String, cguIdx: Int64, splitNum: Int64): (ArrayList<String>, Bool) {
    // Cross-module reads are complete. Each finalizer now owns its arena caches.
    module.ReleaseArenaCaches()
    let names = FinalizeModuleLinkage(module)
    let compileOpts = module.GetCGContext().GetCompileOptions()
    if (!compileOpts.freestanding && compileOpts.target.IsWasm()) {
        // Root slots depend on final linkage. Finish them before the backend consumes the module.
        EmitWasmRoots(ArrayList<CGModule>([module]), module.GetCGContext().GetCGPkgContext().GetLocalizedSymbols())
        let roots = GetPackageGlobal(RequirePackageModule(module), ".cj.wasm.static_roots")
        if (!roots.isNull()) { SetWasmMetadataSection(roots, "gcroots") }
    }
    let saved = if (streamed) {
        StreamFinalizedModule(module, path, cfg, cguCache, pkgName, cguIdx, splitNum)
    } else {
        true
    }
    return (names, saved)
}

// Classify a finalized LLVM module into its tiered LLVM optimization level:
//  - MetadataOnly: no defined functions, or only package/global/static init & metadata anchors (-O0)
//  - ColdGlue:     every defined function is cold, init, CFFI glue, or ODR/available_externally helper
//  - Hot:          contains at least one regular user function (full requested -O2/-O3)
internal func ClassifyLLVMModuleOptTier(handle: LLVMModuleHandle, subPkg: SubCHIRPackage,
    decls: ArenaCGDeclarations): CGUOptTier {
    let initNames = HashSet<String>()
    let coldNames = HashSet<String>()
    for (chirFn in subPkg.chirFuncs) {
        let name = chirFn.GetIdentifierWithoutPrefix()
        if (IsInitOnlyCHIRFunc(decls, chirFn)) {
            initNames.add(name)
            coldNames.add(name)
        } else if (IsColdOrGlueCHIRFunc(decls, chirFn)) {
            coldNames.add(name)
        }
    }
    var definedCount: Int64 = 0
    var allInitOnly = true
    var allColdOrGlue = true
    let fnAttrIdx = 0xFFFF_FFFFu32
    var fn = unsafe { LLVMGetFirstFunction(handle.raw) }
    while (!fn.isNull()) {
        if (unsafe { LLVMIsDeclaration(fn) } == 0) {
            definedCount++
            let linkage = unsafe { LLVMGetLinkage(fn) }
            let isOdrOrAvailExt = linkage == LLVMLinkageValue(LLVMLinkage.AvailableExternally) ||
                linkage == LLVMLinkageValue(LLVMLinkage.LinkOnceODR) ||
                linkage == LLVMLinkageValue(LLVMLinkage.WeakODR)
            let name = LLVMCStringToString(unsafe { LLVMGetValueName(fn) }) ?? ""
            let isCjInit = HasStringAttributeAtIndex(fn, fnAttrIdx, "cjinit") ||
                initNames.contains(name) ||
                name.endsWith(SPECIAL_NAME_FOR_INIT_FUNCTION) ||
                name.endsWith(SPECIAL_NAME_FOR_INIT_LITERAL_FUNCTION) ||
                name.endsWith(SPECIAL_NAME_FOR_INIT_RESET_FUNCTION) ||
                name.endsWith(SPECIAL_NAME_FOR_INIT_FLAG_RESET_FUNCTION) ||
                name.startsWith("__cj_archive_anchor")
            let isColdAttr = HasAttributeAtIndex(fn, fnAttrIdx, "cold") ||
                name.contains(".cold.") ||
                coldNames.contains(name) ||
                HasStringAttributeAtIndex(fn, fnAttrIdx, CJSTUB_ATTR) ||
                HasStringAttributeAtIndex(fn, fnAttrIdx, C2CJ_ATTR) ||
                HasStringAttributeAtIndex(fn, fnAttrIdx, "pkg_c_wrapper")
            if (!isCjInit) {
                allInitOnly = false
            }
            if (!isCjInit && !isColdAttr && !isOdrOrAvailExt) {
                allColdOrGlue = false
                break
            }
        }
        fn = unsafe { LLVMGetNextFunction(fn) }
    }
    if (definedCount == 0 || allInitOnly) { return CGUOptTier.MetadataOnly }
    if (allColdOrGlue) { return CGUOptTier.ColdGlue }
    return CGUOptTier.Hot
}

private func StreamFinalizedModule(module: CGModule, path: String, cfg: Option<InProcessBackendConfig>,
    cguCache: Option<CGUObjectCacheSession>, pkgName: String, cguIdx: Int64, splitNum: Int64): Bool {
    let handle = module.ReleaseLLVMModule() ?? return false
    try {
        let cgCtx = module.GetCGContext()
        let options = cgCtx.GetCompileOptions()
        let tier = ClassifyLLVMModuleOptTier(handle, cgCtx.GetSubCHIRPackage(),
            cgCtx.GetCGPkgContext().arenaDeclarations)
        cgCtx.Clear()
        if (let Some(baseConfig) <- cfg) {
            let config = ResolveTieredBackendConfig(baseConfig, tier, options)
            if (let Some(cache) <- cguCache) {
                let hash = ComputeCGUContentHash(handle, options, Some(config), pkgName, cguIdx, splitNum,
                    compilerIdentity: cache.compilerIdentity)
                if (let Some(h) <- hash && cache.TryReuseCachedObject(cguIdx, h, path)) {
                    return true
                }
                let (ok, message) = CompileModuleToObjectInProcess(handle, config, path)
                if (!ok) {
                    eprintln("error: LLVM object emission failed for " + path + ": " + message)
                } else if (let Some(h) <- hash) {
                    cache.StoreCompiledObject(cguIdx, h, path)
                } else {
                    cache.RecordCompiledUncached(cguIdx)
                }
                return ok
            }
            let (ok, message) = CompileModuleToObjectInProcess(handle, config, path)
            if (!ok) { eprintln("error: LLVM object emission failed for " + path + ": " + message) }
            return ok
        }
        return false
    } finally {
        try {
            handle.close()
        } finally {
            module.Clear()
        }
    }
}

// Definitions must finish successfully before finalization; both phases must
// consume every completed result before throwing the first stored exception.
private func ConsumeModuleGenerationResults(results: ArrayList<TaskResult<Unit>>): Unit {
    var firstFailure: Option<Exception> = None
    for (result in results) {
        try {
            result.get()
        } catch (e: Exception) {
            if (let None <- firstFailure) { firstFailure = Some(e) }
        }
    }
    if (let Some(e) <- firstFailure) { throw e }
}
