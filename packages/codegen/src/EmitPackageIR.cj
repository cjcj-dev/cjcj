package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import std.sort.*
import cjcj::incremental_compilation.CachedMangleMap
import cjcj::option.{EnvironmentType, OptimizationLevel, OSType, WasmJsInterop}
import cjcj::option.GlobalOptions
import cjcj::utils.{TaskQueue, TaskResult}

// Package emission requires a live module until ownership passes to the backend.
func RequirePackageModule(cgMod: CGModule): LLVMModuleHandle {
    return cgMod.GetLLVMModule() ?? throw IllegalStateException("Missing LLVM module during package emission")
}

// Mirrors EmitPackageIR.cpp:56-67.
private func DumpIRIfNeeded(cgMod: CGModule, suffix: String, subDirNum: Int64): Int64 {
    let cgPkgContext = cgMod.GetCGContext().GetCGPkgContext()
    let options = cgPkgContext.GetGlobalOptions()
    if (!options.NeedDumpIRToFile()) {
        return subDirNum
    }
    let module = RequirePackageModule(cgMod)
    let dumpPath = GenDumpPath(options.output, cgPkgContext.GetCurrentPkgName(),
        "${subDirNum}_${suffix}", module.GetSourceFileName(), "ll")
    DumpIR(module, dumpPath)
    return subDirNum + 1
}

// Mirrors EmitPackageIR.cpp:351-358. All split modules finish definitions before
// the package entry/reset phase reads their IR.
internal func GenSubCHIRPackage(cgMod: CGModule): Unit {
    let subCHIRPackage = cgMod.GetCGContext().GetSubCHIRPackage()
    let options = cgMod.GetCGContext().GetCGPkgContext().GetGlobalOptions()
    if (!options.freestanding) {
        EmitTIOrTTForCustomDefs(cgMod)
    }
    EmitGlobalVariableIR(cgMod, subCHIRPackage.chirGVs, subCHIRPackage.splitNum)
    let functions = if (options.optimizationLevel == OptimizationLevel.O2 ||
        options.optimizationLevel == OptimizationLevel.O3) {
        CallerLocalityFunctionOrder(subCHIRPackage.chirFuncs, cgMod.GetCGContext().GetCGPkgContext().arenaDeclarations.pkg)
    } else {
        subCHIRPackage.chirFuncs
    }
    for (chirFunc in functions) {
        EmitFunctionIR(cgMod, chirFunc)
    }
    for (chirFunc in subCHIRPackage.chirImportedInlineFuncs) {
        let function = EmitFunctionIR(cgMod, chirFunc, arenaOwner: false) ??
            throw IllegalStateException("Missing IR for imported inline function " + chirFunc.GetIdentifier())
        let raw = function.GetRawFunction()
        AddLinkageTypeMetadata(raw, LLVMLinkage.AvailableExternally, true)
        unsafe { LLVMSetLinkage(raw, LLVMLinkageValue(LLVMLinkage.AvailableExternally)) }
    }
    for (chirFunc in subCHIRPackage.chirImportedCFuncs) {
        EmitImportedCFuncIR(cgMod, chirFunc)
    }
    let asmSymbols = cgMod.GetCGContext().GetCGPkgContext().arenaDeclarations.pkg.moduleInlineAsmSymbols
    if (!asmSymbols.isEmpty()) {
        if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
            for (symName in asmSymbols) {
                var val = LLVMNullValue()
                try (nameCString = unsafe { LibC.mallocCString(symName) }.asResource()) {
                    val = unsafe { LLVMGetNamedGlobal(moduleHandle.raw, nameCString.value) }
                    if (val.isNull()) {
                        val = unsafe { LLVMGetNamedFunction(moduleHandle.raw, nameCString.value) }
                    }
                }
                if (!val.isNull() && unsafe { LLVMIsDeclaration(val) } == 0) {
                    cgMod.GetCGContext().AddLLVMUsedVars(symName)
                }
            }
        }
    }
    if (options.target.os == OSType.JS) {
        if (let Some(surface) <- options.wasmJsInterop) {
            EmitWasmJsInterop(RequirePackageModule(cgMod), surface,
                { symbol => cgMod.GetCGContext().AddLLVMUsedVars(symbol) },
                stackSwitching: options.wasmStackSwitching)
        } else if (options.wasmStackSwitching) {
            EmitWasmJsInterop(RequirePackageModule(cgMod), WasmJsInterop("", [], []),
                { _ => () }, stackSwitching: true)
        }
    }
}

// Module-local finalization remains parallel after the cross-module reader ends.
func GenSubCHIRPackagePart2(cgMod: CGModule): Unit {
    let subCHIRPackage = cgMod.GetCGContext().GetSubCHIRPackage()
    let options = cgMod.GetCGContext().GetCGPkgContext().GetGlobalOptions()
    var subDirNum: Int64 = 0
    if (!options.freestanding) {
        GenerateInterfaceExtensionDefs(cgMod)
        InitializeCjStringLiteral(cgMod)
        // Callbacks require the extension tables and may request concrete TypeInfos.
        cgMod.GenTypeTemplate()
        cgMod.GenTypeInfo()
        RewriteDebugReceiverCalls(cgMod)
    }
    cgMod.Opt()
    if (!options.freestanding) {
        GenerateReflectionMetadata(cgMod, subCHIRPackage)
        // Reflection can request concrete types or templates after the first drain.
        if (cgMod.HasPendingTypeInfos()) { cgMod.GenTypeInfo() }
    }
    cgMod.EraseUselessInstsAndDeclarations()
    subDirNum = DumpIRIfNeeded(cgMod, "FinalizedIR", subDirNum)
    EmitPartitionArchiveAnchor(cgMod)
    EmitStaticGenericTIsAndLLVMUsed(cgMod)
    if (!options.freestanding &&
        (options.optimizationLevel == OptimizationLevel.O2 || options.optimizationLevel == OptimizationLevel.O3)) {
        EmitPrespecializedTypeInfos(cgMod)
    }
}

internal func WithDeferredConstraintReports(checkers: ArrayList<(() -> Unit, () -> Unit)>, emit: () -> Unit): Unit {
    var started = 0
    var failure: Option<Exception> = None
    try {
        for ((begin, _) in checkers) {
            begin()
            started++
        }
        emit()
    } catch (e: Exception) {
        failure = Some(e)
    } finally {
        for (i in 0..started) {
            let (_, flush) = checkers[i]
            try { flush() } catch (e: Exception) {
                if (let None <- failure) { failure = Some(e) }
            }
        }
    }
    if (let Some(e) <- failure) { throw e }
}

public func GenPackageModules(options: GlobalOptions, enableIncrement: Bool,
    arenaPackage: ChirArenaPackage, arenaNoHeapAllocChecker: ArenaNoHeapAllocChecker,
    arenaNoWriteBarrierRecChecker: ArenaNoWriteBarrierRecChecker,
    cachedMangleMap!: CachedMangleMap = CachedMangleMap(),
    localLoweringChecker!: Option<LocalLoweringTargetChecker> = None): ArrayList<LLVMModuleHandle> {
    let cgPkgContext = CGPkgContext(options, enableIncrement, arenaPackage,
        arenaNoHeapAllocChecker, arenaNoWriteBarrierRecChecker, cachedMangleMap,
        localLoweringChecker: localLoweringChecker)
    var failed = false
    try {
        let splitter = CHIRSplitter(cgPkgContext)
        let owners = ArenaOwnerIndex()
        let subPackages = splitter.SplitCHIRPackage(owners)
        let initWidth = if (subPackages.size < Int64(options.GetJobs())) { subPackages.size } else { Int64(options.GetJobs()) }
        if (subPackages.size <= 1 || initWidth <= 1 || IsModuleGenerationSerial(options)) {
            for (subPackage in subPackages) {
                cgPkgContext.AddCGModule(CGModule(subPackage, cgPkgContext))
            }
        } else {
            let queue = TaskQueue(initWidth)
            let results = ArrayList<TaskResult<CGModule>>()
            for (subPackage in subPackages) {
                let sub = subPackage
                results.add(queue.AddTask<CGModule>({ => CGModule(sub, cgPkgContext) }))
            }
            queue.RunAndWaitForAllTasksCompleted()
            var firstFailure: Option<Exception> = None
            for (result in results) {
                try {
                    cgPkgContext.AddCGModule(result.get())
                } catch (e: Exception) {
                    if (let None <- firstFailure) { firstFailure = Some(e) }
                }
            }
            if (let Some(e) <- firstFailure) { throw e }
        }
        let checkers = ArrayList<(() -> Unit, () -> Unit)>([
            (arenaNoHeapAllocChecker.BeginDeferredReports, arenaNoHeapAllocChecker.FlushDeferredReports),
            (arenaNoWriteBarrierRecChecker.BeginDeferredReports, arenaNoWriteBarrierRecChecker.FlushDeferredReports)
        ])
        // GenSubCHIRPackages drains each phase before returning or throwing.
        let localizedSymbols = HashSet<String>()
        let generate = { => GenSubCHIRPackages(cgPkgContext, localizedSymbols: localizedSymbols, owners: Some(owners)) }
        WithDeferredConstraintReports(checkers, { =>
            arenaPackage.typeArena.WithReadOnlyTypes(generate)
        })
        let localizedSymbolsVec = ArrayList<String>()
        for (symbol in localizedSymbols) {
            localizedSymbolsVec.add(symbol)
        }
        sort(localizedSymbolsVec, by: { left: String, right: String => CompareString(left, right) })
        options.symbolsNeedLocalized.clear()
        for (symbol in localizedSymbolsVec) {
            options.symbolsNeedLocalized.add(symbol)
        }
        let localizedSymbolsForPkg = ArrayList<String>()
        for (symbol in localizedSymbolsVec) {
            localizedSymbolsForPkg.add(symbol)
        }
        options.symbolsNeedLocalizedPerPkg[cgPkgContext.GetDeclarations().GetName()] = localizedSymbolsForPkg
        return cgPkgContext.ReleaseLLVMModules()
    } catch (e: Exception) {
        failed = true
        throw e
    } finally {
        try {
            cgPkgContext.Clear()
        } catch (e: Exception) {
            if (!failed) { throw e }
        }
    }
}

private func EmitTIOrTTForCustomDefs(cgMod: CGModule): Unit {
    let context = cgMod.GetCGContext()
    let options = context.GetCompileOptions()
    for (def in context.GetSubCHIRPackage().chirCustomDefs) {
        if (def.IsExtend()) { continue }
        let ty = def.GetType() ?? throw IllegalStateException("Missing type for " + def.GetIdentifier())
        let cgType = cgMod.GetArenaCGType(ty)
        if (cgType.IsConcrete()) { cgType.GetTypeInfo() }
        if (def.IsGenericDef()) { cgType.GetTypeTemplate() }
        if (def.GetCustomKind() != CustomDefKind.TYPE_ENUM ||
            def.TestAttr(Attribute.IMPORTED) || def.TestAttr(Attribute.NON_RECOMPILE)) {
            continue
        }
        if ((!cgType.IsTrivial() && !cgType.IsZeroSizeEnum()) ||
            (!options.disableReflection && options.target.env != EnvironmentType.OHOS)) {
            let ctors = ty.GetConstructorInfos(context.declarations)
            for (idx in 0..ctors.size) {
                cgMod.GetOrCreateEnumCtorTIOrTT(ty, idx)
            }
        }
    }
}

private func EmitImportedCFuncIR(cgMod: CGModule, chirFunc: ArenaFunction): Unit {
    let chirFuncTy = chirFunc.GetFuncType() ?? return ()
    if (!chirFuncTy.IsCFunc() || (!chirFunc.TestAttr(Attribute.PRIVATE) && !chirFunc.TestAttr(Attribute.FOREIGN))) {
        return
    }
    let srcPkgName = chirFunc.GetPackageName()
    let funcPkgName = if (srcPkgName.isEmpty()) { cgMod.GetCGContext().GetCurrentPkgName() } else { srcPkgName }
    if (funcPkgName != cgMod.GetCGContext().GetCurrentPkgName()) {
        return
    }
    let cgFunc = EmitFunctionIR(cgMod, chirFunc) ??
        throw IllegalStateException("Missing IR for imported C function " + chirFunc.GetIdentifier())
    if (cgMod.GetCGContext().GetCGPkgContext().IsIncrementEnabled() &&
        IsNonPublicCFunc(chirFuncTy, chirFunc) && chirFunc.TestAttr(Attribute.NON_RECOMPILE)) {
        AddFnAttr(cgFunc.GetRawFunction(), INCREMENTAL_CFUNC_ATTR)
        AddFnAttr(cgFunc.GetRawFunction(), INTERNAL_CFUNC_ATTR)
    }
    SetSRetNoAlias(cgFunc.GetRawFunction())
}

func CompareString(left: String, right: String): Ordering {
    if (left < right) {
        return Ordering.LT
    }
    if (left > right) {
        return Ordering.GT
    }
    return Ordering.EQ
}

public func SavePackageModule(module: LLVMModuleHandle, bcFilePath: String): Bool {
    var result: Int32 = 1
    try (pathCString = unsafe { LibC.mallocCString(bcFilePath) }.asResource()) {
        result = unsafe { LLVMWriteBitcodeToFile(module.raw, pathCString.value) }
    }
    return result == 0
}

private func HaveDistinctLLVMContexts(modules: ArrayList<LLVMModuleHandle>): Bool {
    let seen = HashSet<UIntNative>(modules.size)
    for (moduleHandle in modules) {
        let ctx = moduleHandle.context ?? return false
        if (ctx.raw.isNull() || !seen.add(ctx.raw.toUIntNative())) {
            return false
        }
    }
    return true
}

public func ClearPackageModules(packageModules: ArrayList<LLVMModuleHandle>, maxWorkers!: Int64 = 16): Unit {
    let pending = ArrayList<LLVMModuleHandle>()
    for (moduleHandle in packageModules) {
        if (!moduleHandle.isClosed()) {
            pending.add(moduleHandle)
        }
    }
    packageModules.clear()
    if (pending.isEmpty()) {
        return
    }
    var failure: Option<Exception> = None
    if (pending.size == 1 || !HaveDistinctLLVMContexts(pending)) {
        for (moduleHandle in pending) {
            try {
                // ReleaseLLVMModule transfers its context with the module. Calling
                // the owning handle closes both and records disposal exactly once.
                moduleHandle.close()
            } catch (e: Exception) {
                if (let None <- failure) { failure = Some(e) }
            }
        }
    } else {
        let width = if (maxWorkers > 0 && maxWorkers < pending.size) { maxWorkers } else { pending.size }
        let queue = TaskQueue(width)
        let results = ArrayList<TaskResult<Unit>>()
        for (moduleHandle in pending) {
            let handle = moduleHandle
            results.add(queue.AddTask<Unit>({ => handle.close() }))
        }
        queue.RunAndWaitForAllTasksCompleted()
        for (result in results) {
            try {
                result.get()
            } catch (e: Exception) {
                if (let None <- failure) { failure = Some(e) }
            }
        }
    }
    if (let Some(e) <- failure) { throw e }
}
