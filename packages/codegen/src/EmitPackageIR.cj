package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import std.sort.*
import cjcj::basic.CANGJIE_VERSION
import cjcj::incremental_compilation.CachedMangleMap
import cjcj::option.{ArchType, CGUOptTier, CGUOptTierWeight, EnvironmentType, OptimizationLevel, OSType,
    ResolveTieredBackendConfig, ShouldOptimizeFrontendLoops, SplitString, StableHashString, TripleInfo, WasmJsInterop}
internal import cjcj::option.FinalizedModuleStream
import cjcj::mangle.MANGLE_FUNC_PARAM_TYPE_PREFIX
import cjcj::mangle.MANGLE_VOID_TY_SUFFIX
import cjcj::mangle.SPECIAL_NAME_FOR_INIT_FUNCTION
import cjcj::mangle.SPECIAL_NAME_FOR_INIT_FLAG_RESET_FUNCTION
import cjcj::mangle.SPECIAL_NAME_FOR_INIT_LITERAL_FUNCTION
import cjcj::mangle.SPECIAL_NAME_FOR_INIT_RESET_FUNCTION
import cjcj::option.GlobalOptions
import cjcj::utils.{CJC_ASSERT, CORE_PACKAGE_NAME, ProfileRecorder, StrToLower, TaskQueue, TaskResult}

// Mirror EmitPackageIR.cpp:48-52: the SDK global is sourced from the compiler build-version
// configuration. Version.cj is the selfhost compile-time configuration carrier for the same
// CANGJIE_VERSION value used by all compiler packages.
private let CANGJIE_SDK_VERSION: String = CANGJIE_VERSION
private let PKG_INIT_FUNC_METADATA: String = "pkg_init_func"
private let HAS_INVOKED_PKG_INIT_LITERAL: String = "has_invoked_pkg_init_literal"
private let RUNTIME_CONFIG_GLOBAL_PREFIX: String = ".cjcj.runtime.config."

private let CPU_GATE_SSE3: UInt64 = 1u64 << 0
private let CPU_GATE_SSSE3: UInt64 = 1u64 << 1
private let CPU_GATE_SSE41: UInt64 = 1u64 << 2
private let CPU_GATE_SSE42: UInt64 = 1u64 << 3
private let CPU_GATE_POPCNT: UInt64 = 1u64 << 4
private let CPU_GATE_CX16: UInt64 = 1u64 << 5
private let CPU_GATE_AVX: UInt64 = 1u64 << 6
private let CPU_GATE_F16C: UInt64 = 1u64 << 7
private let CPU_GATE_FMA: UInt64 = 1u64 << 8
private let CPU_GATE_OSXSAVE: UInt64 = 1u64 << 9
private let CPU_GATE_BMI: UInt64 = 1u64 << 10
private let CPU_GATE_AVX2: UInt64 = 1u64 << 11
private let CPU_GATE_BMI2: UInt64 = 1u64 << 12
private let CPU_GATE_AVX512F: UInt64 = 1u64 << 13
private let CPU_GATE_AVX512BW: UInt64 = 1u64 << 14
private let CPU_GATE_AVX512CD: UInt64 = 1u64 << 15
private let CPU_GATE_AVX512DQ: UInt64 = 1u64 << 16
private let CPU_GATE_AVX512VL: UInt64 = 1u64 << 17
private let CPU_GATE_MOVBE: UInt64 = 1u64 << 18
private let CPU_GATE_LSE: UInt64 = 1u64 << 32

private func CpuGateX86V2(): UInt64 {
    return CPU_GATE_SSE3 | CPU_GATE_SSSE3 | CPU_GATE_SSE41 | CPU_GATE_SSE42 |
        CPU_GATE_POPCNT | CPU_GATE_CX16
}

private func CpuGateX86V3(): UInt64 {
    return CpuGateX86V2() | CPU_GATE_AVX | CPU_GATE_F16C | CPU_GATE_FMA |
        CPU_GATE_OSXSAVE | CPU_GATE_BMI | CPU_GATE_AVX2 | CPU_GATE_BMI2 | CPU_GATE_MOVBE
}

private func CpuGateX86V4(): UInt64 {
    return CpuGateX86V3() | CPU_GATE_AVX512F | CPU_GATE_AVX512BW | CPU_GATE_AVX512CD |
        CPU_GATE_AVX512DQ | CPU_GATE_AVX512VL
}

// Feature bits LLVM 23 enables for each x86-64 -mcpu name. Names without gated features need no entry.
private func CpuGateX86Cpu(cpu: String): UInt64 {
    return match (cpu) {
        case "athlon64-sse3" | "k8-sse3" | "opteron-sse3" => CPU_GATE_SSE3
        case "nocona" => CPU_GATE_SSE3 | CPU_GATE_CX16
        case "amdfam10" | "barcelona" => CPU_GATE_SSE3 | CPU_GATE_POPCNT | CPU_GATE_CX16
        case "core2" => CPU_GATE_SSE3 | CPU_GATE_SSSE3 | CPU_GATE_CX16
        case "atom" | "bonnell" => CPU_GATE_SSE3 | CPU_GATE_SSSE3 | CPU_GATE_CX16 | CPU_GATE_MOVBE
        case "btver1" => CPU_GATE_SSE3 | CPU_GATE_SSSE3 | CPU_GATE_POPCNT | CPU_GATE_CX16
        case "penryn" => CPU_GATE_SSE3 | CPU_GATE_SSSE3 | CPU_GATE_SSE41 | CPU_GATE_CX16
        case "corei7" | "nehalem" | "westmere" | "x86-64-v2" => CpuGateX86V2()
        case "silvermont" | "slm" => CpuGateX86V2() | CPU_GATE_MOVBE
        case "goldmont" | "goldmont-plus" | "tremont" => CpuGateX86V2() | CPU_GATE_OSXSAVE | CPU_GATE_MOVBE
        case "bdver1" | "corei7-avx" | "sandybridge" => CpuGateX86V2() | CPU_GATE_AVX | CPU_GATE_OSXSAVE
        case "core-avx-i" | "ivybridge" => CpuGateX86V2() | CPU_GATE_AVX | CPU_GATE_F16C | CPU_GATE_OSXSAVE
        case "bdver2" | "bdver3" => CpuGateX86V2() | CPU_GATE_AVX | CPU_GATE_F16C | CPU_GATE_FMA |
            CPU_GATE_OSXSAVE | CPU_GATE_BMI
        case "btver2" => CpuGateX86V2() | CPU_GATE_AVX | CPU_GATE_F16C | CPU_GATE_OSXSAVE | CPU_GATE_BMI |
            CPU_GATE_MOVBE
        case "alderlake" | "arrowlake" | "arrowlake-s" | "bdver4" | "broadwell" | "c86-4g-m4" | "c86-4g-m6" |
            "clearwaterforest" | "core-avx2" | "gracemont" | "grandridge" | "haswell" | "lunarlake" |
            "meteorlake" | "pantherlake" | "raptorlake" | "sierraforest" | "skylake" | "wildcatlake" |
            "x86-64-v3" | "znver1" | "znver2" | "znver3" => CpuGateX86V3()
        case "knl" | "knm" => CpuGateX86V3() | CPU_GATE_AVX512F | CPU_GATE_AVX512CD
        case "c86-4g-m7" | "c86-4g-m8" | "cannonlake" | "cascadelake" | "cooperlake" | "diamondrapids" |
            "emeraldrapids" | "graniterapids" | "graniterapids-d" | "icelake-client" | "icelake-server" |
            "novalake" | "rocketlake" | "sapphirerapids" | "skx" | "skylake-avx512" | "tigerlake" |
            "x86-64-v4" | "znver4" | "znver5" | "znver6" => CpuGateX86V4()
        case _ => 0u64
    }
}

private func AddCpuGateFeature(required: UInt64, feature: String): UInt64 {
    return match (feature) {
        case "sse3" => required | CPU_GATE_SSE3
        case "ssse3" => required | CPU_GATE_SSSE3
        case "sse4.1" | "sse4_1" => required | CPU_GATE_SSE41
        case "sse4.2" | "sse4_2" => required | CPU_GATE_SSE42
        case "popcnt" => required | CPU_GATE_POPCNT
        case "cx16" | "cmpxchg16b" => required | CPU_GATE_CX16
        case "avx" => required | CPU_GATE_AVX
        case "f16c" => required | CPU_GATE_F16C
        case "fma" => required | CPU_GATE_FMA
        case "xsave" | "osxsave" => required | CPU_GATE_OSXSAVE
        case "bmi" | "bmi1" => required | CPU_GATE_BMI
        case "avx2" => required | CPU_GATE_AVX2
        case "bmi2" => required | CPU_GATE_BMI2
        case "avx512f" => required | CPU_GATE_AVX512F
        case "avx512bw" => required | CPU_GATE_AVX512BW
        case "avx512cd" => required | CPU_GATE_AVX512CD
        case "avx512dq" => required | CPU_GATE_AVX512DQ
        case "avx512vl" => required | CPU_GATE_AVX512VL
        case "movbe" => required | CPU_GATE_MOVBE
        case "lse" | "atomics" => required | CPU_GATE_LSE
        case _ => required
    }
}

// Disabling a feature in LLVM also disables every feature that implies it.
private func RemoveCpuGateFeature(required: UInt64, feature: String): UInt64 {
    let avx512 = CPU_GATE_AVX512F | CPU_GATE_AVX512BW | CPU_GATE_AVX512CD | CPU_GATE_AVX512DQ | CPU_GATE_AVX512VL
    let avx = CPU_GATE_AVX | CPU_GATE_F16C | CPU_GATE_FMA | CPU_GATE_AVX2 | avx512
    let sse42 = CPU_GATE_SSE42 | avx
    let sse41 = CPU_GATE_SSE41 | sse42
    let ssse3 = CPU_GATE_SSSE3 | sse41
    let removed = match (feature) {
        case "sse" | "sse2" | "sse3" => CPU_GATE_SSE3 | ssse3
        case "ssse3" => ssse3
        case "sse4.1" | "sse4_1" => sse41
        case "sse4.2" | "sse4_2" => sse42
        case "avx" => avx
        case "f16c" => CPU_GATE_F16C | avx512
        case "fma" => CPU_GATE_FMA | avx512
        case "avx2" => CPU_GATE_AVX2 | avx512
        case "avx512f" => avx512
        case _ => AddCpuGateFeature(0u64, feature)
    }
    return required & !removed
}

public func GetCpuGateRequirements(options: GlobalOptions): UInt64 {
    if (options.target.os != OSType.LINUX ||
        (options.target.arch != ArchType.X86_64 && options.target.arch != ArchType.AARCH64)) {
        return 0u64
    }
    var required = 0u64
    if (options.target.arch == ArchType.X86_64) {
        if (let Some(cpu) <- options.targetCPU) {
            required = CpuGateX86Cpu(cpu)
        }
    }
    if (let Some(features) <- options.targetFeatures) {
        for (rawFeature in SplitString(features, ",")) {
            let feature = rawFeature.trimAscii()
            if (feature.isEmpty()) { continue }
            let name = StrToLower(feature[1..])
            if (feature[0] == b'+') {
                required = AddCpuGateFeature(required, name)
            } else if (feature[0] == b'-') {
                required = RemoveCpuGateFeature(required, name)
            }
        }
    }
    return required
}

// Mirrors EmitPackageIR.cpp:56-67.
private func DumpIRIfNeeded(cgMod: CGModule, suffix: String, subDirNum: Int64): Int64 {
    let cgPkgContext = cgMod.GetCGContext().GetCGPkgContext()
    let options = cgPkgContext.GetGlobalOptions()
    if (!options.NeedDumpIRToFile()) {
        return subDirNum
    }
    let module = cgMod.GetLLVMModule().getOrThrow()
    let dumpPath = GenDumpPath(options.output, cgPkgContext.GetCurrentPkgName(),
        "${subDirNum}_${suffix}", module.GetSourceFileName(), "ll")
    DumpIR(module, dumpPath)
    return subDirNum + 1
}

// Every CGModule owns its LLVM context, module and builders, so modules generate independently.
// --jobs bounds the queue. --debug-codegen and the explicit disable flag stay on the calling thread.
private func IsModuleGenerationSerial(options: GlobalOptions): Bool {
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
        let raw = EmitFunctionIR(cgMod, chirFunc, arenaOwner: false).getOrThrow().GetRawFunction()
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
            EmitWasmJsInterop(cgMod.GetLLVMModule().getOrThrow(), surface,
                { symbol => cgMod.GetCGContext().AddLLVMUsedVars(symbol) },
                stackSwitching: options.wasmStackSwitching)
        } else if (options.wasmStackSwitching) {
            EmitWasmJsInterop(cgMod.GetLLVMModule().getOrThrow(), WasmJsInterop("", [], []),
                { _ => () }, stackSwitching: true)
        }
    }
}

// Reset generation follows declarations into other split modules. It must finish
// before any module starts finalization: that phase mutates ValueNames and can
// erase the functions/instructions being traversed by CollectDependentPackages.
private func GenPackageEntryIR(cgMod: CGModule): Unit {
    EmitModuleInlineAsms(cgMod)
    if (cgMod.GetCGContext().GetCGPkgContext().GetGlobalOptions().freestanding) {
        EmitFreestandingMain(cgMod)
        return
    }
    // Mirror C++ EmitPackageIR.cpp:359: the main-module block runs for every output type,
    // including libraries. Emitting the SDK version and the package-init-reset function is
    // required for a shared/static library to be loadable by the runtime (the runtime reads
    // the SDK version at dlopen time via CheckPackageCompatibility). Only the executable
    // entry (main/cj_entry$) is output-type-specific, so its guard lives inside
    // EmitMain (mirroring C++ EmitMain's internal CompileExecutable() early-return).
    EmitCJSDKVersion(cgMod)
    EmitMain(cgMod)
    RegisterExceptionRaiser(cgMod)
    CreatePackageInitResetFunction(cgMod)
    SpecifyPackageInitFunc(cgMod)
}

internal func EmitModuleInlineAsms(cgMod: CGModule): Unit {
    let moduleAsms = cgMod.GetCGContext().GetCGPkgContext().arenaDeclarations.pkg.moduleInlineAsms
    if (moduleAsms.isEmpty()) { return }
    let llvmMod = cgMod.GetLLVMModule().getOrThrow().raw
    for (asmText in moduleAsms) {
        try (asmCStr = unsafe { LibC.mallocCString(asmText) }.asResource()) {
            unsafe { LLVMSelfhostAppendModuleInlineAsm(llvmMod, asmCStr.value, UIntNative(asmText.size)) }
        }
    }
}

// Module-local finalization remains parallel after the cross-module reader ends.
private func GenSubCHIRPackagePart2(cgMod: CGModule): Unit {
    let subCHIRPackage = cgMod.GetCGContext().GetSubCHIRPackage()
    let options = cgMod.GetCGContext().GetCGPkgContext().GetGlobalOptions()
    var subDirNum: Int64 = 0
    if (!options.freestanding) {
        GenerateInterfaceExtensionDefs(cgMod)
        InitializeCjStringLiteral(cgMod)
        // Callbacks require the extension tables and may request concrete TypeInfos.
        cgMod.GenTypeTemplate()
        cgMod.GenTypeInfo()
        ReplaceFunction(cgMod)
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
        let cguCache: Option<CGUObjectCacheSession> = if (stream.isSome()) {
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
                DumpIR(cgModule.GetLLVMModule().getOrThrow(), "")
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
    if (stream.GetInProcessBackendConfig().isNone()) {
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
    let cfg: Option<InProcessBackendConfig> = if (let Some(sink) <- stream) {
        sink.GetInProcessBackendConfig()
    } else { None }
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
        let rawModule = module.GetLLVMModule().getOrThrow().raw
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
        let roots = GetNamedGlobal(module.GetLLVMModule().getOrThrow(), ".cj.wasm.static_roots")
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
            if (firstFailure.isNone()) { firstFailure = Some(e) }
        }
    }
    if (let Some(e) <- firstFailure) { throw e }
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
                if (failure.isNone()) { failure = Some(e) }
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
                if (firstFailure.isNone()) { firstFailure = Some(e) }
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

// A linkonce_odr owner with no local uses can disappear during per-module optimization.
// Inspect the final LLVM linkage: some definitions (e.g. type info) have no CHIR linkage metadata.
private func RetainCrossModuleODROwner(value: LLVMValueRef, pkgCtx: CGPkgContext,
    moduleHandle: LLVMModuleHandle): Unit {
    if (pkgCtx.IsCGParallelEnabled() &&
        unsafe { LLVMGetLinkage(value) } == LLVMLinkageValue(LLVMLinkage.LinkOnceODR) &&
        unsafe { LLVMIsDeclaration(value) } == 0 &&
        let Some(name) <- LLVMCStringToString(unsafe { LLVMGetValueName(value) }) &&
        pkgCtx.IsCrossModuleReferenced(name)) {
        unsafe { LLVMSetLinkage(value, LLVMLinkageValue(LLVMLinkage.WeakODR)) }
        if (pkgCtx.GetGlobalOptions().target.os == OSType.WINDOWS) {
            AttachComdatIfSupported(value, name, moduleHandle, pkgCtx.GetGlobalOptions().target)
        }
    }
}

private func AttachComdatIfSupported(value: LLVMValueRef, name: String, moduleHandle: LLVMModuleHandle,
    target: TripleInfo): Unit {
    if (target.os != OSType.LINUX && target.os != OSType.WINDOWS) {
        return
    }
    if (name.isEmpty()) { return }
    try (cname = unsafe { LibC.mallocCString(name) }.asResource()) {
        unsafe {
            LLVMSetComdat(value, LLVMGetOrInsertComdat(moduleHandle.raw, cname.value))
        }
    }
}

private func LookupCHIRGlobalForDeduplication(name: String, pkgCtx: CGPkgContext): Option<ArenaSymbol> {
    if (name.isEmpty()) { return None }
    let lookupName = if (name.endsWith(POSTFIX_WITHOUT_TI)) {
        name[0..name.size - POSTFIX_WITHOUT_TI.size]
    } else {
        name
    }
    return pkgCtx.FindCHIRGlobalValue(lookupName)
}

private func IsHiddenInternalODRHelper(name: String, pkgCtx: CGPkgContext): Bool {
    // Cross-package inlining can reference user-defined internal ODR symbols across DSOs.
    if (let Some(chirVal) <- LookupCHIRGlobalForDeduplication(name, pkgCtx)) {
        return chirVal.TestAttr(Attribute.INTERNAL) && chirVal.TestAttr(Attribute.COMPILER_ADD)
    }
    return false
}

private func NeedsCrossPackageDeduplication(name: String, pkgCtx: CGPkgContext): Bool {
    if (name.isEmpty()) { return false }
    // Package-init once flags are unqualified; pinned to mainModule, guarded here as defense-in-depth.
    if (name == GV_PKG_INIT_ONCE_FLAG || name == HAS_INVOKED_PKG_INIT_LITERAL) { return true }
    let currentPkg = pkgCtx.GetCurrentPkgName()
    if (let Some(chirVal) <- LookupCHIRGlobalForDeduplication(name, pkgCtx)) {
        if (chirVal.TestAttr(Attribute.GENERIC_INSTANTIATED) || chirVal.GetPackageName() != currentPkg) {
            return true
        }
        return false
    }
    return false
}

// Keep all partitions of a split package linked as one archive extraction unit so static
// libraries (`libpkg.a`) without `ld -r` pull in every partition's extensions, reflection
// metadata, and static generic TypeInfos whenever any partition is referenced.
private func EmitPartitionArchiveAnchor(cgMod: CGModule): Unit {
    let total = cgMod.GetCGContext().GetCGPkgContext().GetCGModules().size
    if (total <= 1) { return }
    let moduleHandle = cgMod.GetLLVMModule() ?? return
    let sub = cgMod.GetCGContext().GetSubCHIRPackage()
    let idx = sub.subCHIRPackageIdx
    if (idx < 0 || idx >= total) { return }
    let nextIdx = (idx + 1) % total
    let pkgHash = StableHashString(cgMod.GetCGContext().GetCurrentPkgName())
    // Leading '.' keeps the anchor out of MinGW/COFF `--export-all-symbols` tables (lld/COFF/MinGW.cpp:71).
    let myAnchorName = ".cj.part." + pkgHash + "." + idx.toString()
    let nextAnchorName = ".cj.part." + pkgHash + "." + nextIdx.toString()
    let linkGlobalName = ".cj.part.link." + pkgHash + "." + idx.toString()
    let ctx = cgMod.GetLLVMContext().raw
    let i8Ty = unsafe { LLVMInt8TypeInContext(ctx) }
    let i8PtrTy = unsafe { LLVMPointerType(i8Ty, 0u32) }
    let myAnchor = GetOrInsertLLVMGlobal(moduleHandle, myAnchorName, i8Ty)
    unsafe {
        LLVMSetInitializer(myAnchor, LLVMConstInt(i8Ty, 0u64, 0))
        LLVMSetGlobalConstant(myAnchor, 1)
        LLVMSetLinkage(myAnchor, LLVMLinkageValue(LLVMLinkage.External))
        LLVMSetVisibility(myAnchor, 1) // LLVMHiddenVisibility
        LLVMSetDLLStorageClass(myAnchor, 0) // LLVMDefaultStorageClass
    }
    let nextAnchor = GetOrInsertLLVMGlobal(moduleHandle, nextAnchorName, i8Ty)
    unsafe {
        LLVMSetGlobalConstant(nextAnchor, 1)
        LLVMSetVisibility(nextAnchor, 1) // LLVMHiddenVisibility
        LLVMSetDLLStorageClass(nextAnchor, 0) // LLVMDefaultStorageClass
    }
    let linkGlobal = GetOrInsertLLVMGlobal(moduleHandle, linkGlobalName, i8PtrTy)
    unsafe {
        LLVMSetInitializer(linkGlobal, nextAnchor)
        LLVMSetGlobalConstant(linkGlobal, 1)
        LLVMSetLinkage(linkGlobal, LLVMLinkageValue(LLVMLinkage.Private))
    }
    cgMod.GetCGContext().AddLLVMUsedVars(myAnchorName)
    cgMod.GetCGContext().AddLLVMUsedVars(linkGlobalName)
}

private func SetSymbolLinkageType(cgMod: CGModule): ArrayList<String> {
    let names = ArrayList<String>()
    let moduleHandle = cgMod.GetLLVMModule() ?? return names
    let pkgCtx = cgMod.GetCGContext().GetCGPkgContext()
    let context = cgMod.GetLLVMContext()
    let kind = LLVMGetMDKindID(context, "LinkageType")
    // LLVM uniques the LinkageType tuples in this context. Decode each distinct
    // tuple once, including its string operand, while the module is alive.
    let decoded = HashMap<UIntNative, LLVMLinkage>()
    try (count = LibC.malloc<UIntNative>().asResource()) {
        let visit = { value: LLVMValueRef =>
            if (let Some(linkage) <- ReadSymbolLinkage(value, context, kind, count.value, decoded)) {
                unsafe { LLVMGlobalEraseMetadata(value, kind) }
                if (unsafe { LLVMIsDeclaration(value) } == 0) {
                    ApplySymbolLinkage(value, linkage, pkgCtx, moduleHandle, names)
                }
            } else if (unsafe { LLVMIsDeclaration(value) } == 0) {
                // Single-partition (`--apc=1`, `markByMD = false`) definitions carry their
                // LLVM linkage directly without LinkageType metadata; still attach ELF/COFF
                // COMDAT and hide synthesized internal ODR helpers.
                let currentLinkage = unsafe { LLVMGetLinkage(value) }
                let isODR = currentLinkage == LLVMLinkageValue(LLVMLinkage.WeakODR) ||
                    currentLinkage == LLVMLinkageValue(LLVMLinkage.LinkOnceAny) ||
                    currentLinkage == LLVMLinkageValue(LLVMLinkage.LinkOnceODR)
                if (isODR) {
                    let name = LLVMCStringToString(unsafe { LLVMGetValueName(value) }) ?? ""
                    AttachComdatIfSupported(value, name, moduleHandle, pkgCtx.GetGlobalOptions().target)
                    if (IsHiddenInternalODRHelper(name, pkgCtx)) {
                        names.add(name)
                        unsafe {
                            LLVMSetVisibility(value, 1) // LLVMHiddenVisibility
                            LLVMSetDLLStorageClass(value, 0) // LLVMDefaultStorageClass
                        }
                    }
                }
            }
            // Some ODR definitions have no LinkageType annotation.
            RetainCrossModuleODROwner(value, pkgCtx, moduleHandle)
        }
        var global = unsafe { LLVMGetFirstGlobal(moduleHandle.raw) }
        while (!global.isNull()) {
            visit(global)
            global = unsafe { LLVMGetNextGlobal(global) }
        }
        var fn = unsafe { LLVMGetFirstFunction(moduleHandle.raw) }
        while (!fn.isNull()) {
            visit(fn)
            fn = unsafe { LLVMGetNextFunction(fn) }
        }
    }
    return names
}

private func ReadSymbolLinkage(value: LLVMValueRef, context: LLVMContextHandle, kind: UInt32,
    count: CPointer<UIntNative>, decoded: HashMap<UIntNative, LLVMLinkage>): Option<LLVMLinkage> {
    let entries = unsafe { LLVMGlobalCopyAllMetadata(value, count) }
    if (entries.isNull()) { return None }
    try {
        for (i in 0u32..UInt32(unsafe { count.read() })) {
            if (unsafe { LLVMValueMetadataEntriesGetKind(entries, i) } != kind) { continue }
            let md = unsafe { LLVMValueMetadataEntriesGetMetadata(entries, i) }
            let key = md.toUIntNative()
            if (let Some(linkage) <- decoded.get(key)) { return linkage }
            let linkage = DecodeSymbolLinkage(context, md)
            decoded[key] = linkage
            return linkage
        }
        return None
    } finally {
        unsafe { LLVMDisposeValueMetadataEntries(entries) }
    }
}

private func DecodeSymbolLinkage(context: LLVMContextHandle, md: LLVMMetadataRef): LLVMLinkage {
    let operands = LLVMGetMDNodeOperands(LLVMMetadataToValue(context, md))
    if (operands.isEmpty()) { throw IllegalArgumentException("unexpected LinkageType metadata") }
    let name = LLVMGetMDStringValue(operands[0]) ?? throw IllegalArgumentException("unexpected LinkageType metadata")
    return match (name) {
        case "AvailableExternallyLinkage" => LLVMLinkage.AvailableExternally
        case "WeakODRLinkage" => LLVMLinkage.WeakODR
        case "LinkOnceAnyLinkage" => LLVMLinkage.LinkOnceAny
        case "LinkOnceODRLinkage" => LLVMLinkage.LinkOnceODR
        case "InternalLinkage" => LLVMLinkage.Internal
        case "PrivateLinkage" => LLVMLinkage.Private
        case "ExternalLinkage" => LLVMLinkage.External
        case "WeakAnyLinkage" => LLVMLinkage.WeakAny
        case "AppendingLinkage" => LLVMLinkage.Appending
        case "ExternalWeakLinkage" => LLVMLinkage.ExternalWeak
        case "CommonLinkage" => LLVMLinkage.Common
        case _ => throw IllegalArgumentException("unexpected LinkageType metadata: " + name)
    }
}

private func ApplySymbolLinkage(value: LLVMValueRef, linkage: LLVMLinkage, pkgCtx: CGPkgContext,
    moduleHandle: LLVMModuleHandle, names: ArrayList<String>): Unit {
    match (linkage) {
        case AvailableExternally =>
            unsafe { LLVMSetLinkage(value, LLVMLinkageValue(linkage)) }
        case WeakODR | LinkOnceAny | LinkOnceODR =>
            let name = LLVMCStringToString(unsafe { LLVMGetValueName(value) }) ?? ""
            let isLinkOnceODR = match (linkage) {
                case LinkOnceODR => true
                case _ => false
            }
            let effectiveLinkage = if (isLinkOnceODR &&
                pkgCtx.IsCGParallelEnabled() && pkgCtx.IsCrossModuleReferenced(name)) {
                LLVMLinkage.WeakODR
            } else {
                linkage
            }
            unsafe { LLVMSetLinkage(value, LLVMLinkageValue(effectiveLinkage)) }
            AttachComdatIfSupported(value, name, moduleHandle, pkgCtx.GetGlobalOptions().target)
            if (IsHiddenInternalODRHelper(name, pkgCtx)) {
                names.add(name)
                unsafe {
                    LLVMSetVisibility(value, 1) // LLVMHiddenVisibility
                    LLVMSetDLLStorageClass(value, 0) // LLVMDefaultStorageClass
                }
            }
        case Internal | Private =>
            let name = LLVMCStringToString(unsafe { LLVMGetValueName(value) }) ?? ""
            names.add(name)
            var referencedByModuleAsm = false
            if (pkgCtx.IsCGParallelEnabled()) {
                for (symName in pkgCtx.arenaDeclarations.pkg.moduleInlineAsmSymbols) {
                    if (symName == name) {
                        referencedByModuleAsm = true
                        break
                    }
                }
            }
            if (pkgCtx.IsCrossModuleReferenced(name) || referencedByModuleAsm) {
                // Keep promoted cross-partition symbols out of dynamic export tables
                // (STV_HIDDEN on ELF, N_PEXT on Mach-O, hidden on Wasm, non-dllexport on COFF).
                unsafe {
                    LLVMSetVisibility(value, 1) // LLVMHiddenVisibility
                    LLVMSetDLLStorageClass(value, 0) // LLVMDefaultStorageClass
                }
                if (NeedsCrossPackageDeduplication(name, pkgCtx)) {
                    unsafe { LLVMSetLinkage(value, LLVMLinkageValue(LLVMLinkage.WeakODR)) }
                    AttachComdatIfSupported(value, name, moduleHandle, pkgCtx.GetGlobalOptions().target)
                }
                return
            }
            let current = unsafe { LLVMGetLinkage(value) }
            if (current != LLVMLinkageValue(LLVMLinkage.LinkOnceODR) &&
                current != LLVMLinkageValue(LLVMLinkage.WeakODR) &&
                current != LLVMLinkageValue(LLVMLinkage.LinkOnceAny) &&
                current != LLVMLinkageValue(LLVMLinkage.WeakAny)) {
                unsafe { LLVMSetLinkage(value, LLVMLinkageValue(linkage)) }
            }
        case _ => ()
    }
}

// Existing LLVM Core C API, kept local to the debug call rewrite.
@When[os != "JS"]
foreign {
    func LLVMCountIncoming(phi: LLVMValueRef): UInt32
    func LLVMGetIncomingValue(phi: LLVMValueRef, index: UInt32): LLVMValueRef
    func LLVMGetIncomingBlock(phi: LLVMValueRef, index: UInt32): LLVMBasicBlockRef
    func LLVMIsAPHINode(value: LLVMValueRef): LLVMValueRef
}

private func RedirectReceiverWritebackPHIs(builder: IRBuilder2, destination: LLVMBasicBlockRef,
    oldPredecessor: LLVMBasicBlockRef, edge: LLVMBasicBlockRef): Unit {
    var phi = unsafe { LLVMGetFirstInstruction(destination) }
    while (!phi.isNull() && !unsafe { LLVMIsAPHINode(phi) }.isNull()) {
        let next = unsafe { LLVMGetNextInstruction(phi) }
        let values = ArrayList<LLVMValueRef>()
        let blocks = ArrayList<LLVMBasicBlockRef>()
        let count = unsafe { LLVMCountIncoming(phi) }
        var index = 0u32
        while (index < count) {
            values.add(unsafe { LLVMGetIncomingValue(phi, index) })
            let incoming = unsafe { LLVMGetIncomingBlock(phi, index) }
            blocks.add(if (incoming.toUIntNative() == oldPredecessor.toUIntNative()) { edge } else { incoming })
            index++
        }
        builder.SetInsertPointBefore(phi)
        let replacement = builder.CreatePHI(unsafe { LLVMTypeOf(phi) }, name: "receiver.writeback.phi")
        builder.AddIncoming(replacement, values, blocks)
        unsafe {
            LLVMSelfhostInstructionCopyMetadata(replacement, phi)
            LLVMReplaceAllUsesWith(phi, replacement)
            LLVMInstructionEraseFromParent(phi)
        }
        phi = next
    }
}

private func ReplaceFunction(cgMod: CGModule): Unit {
    if (!cgMod.GetCGContext().GetCompileOptions().enableCompileDebug) {
        return
    }

    try (irBuilder = IRBuilder2(cgMod)) {
        let callBasesToReplace = cgMod.GetCGContext().GetCallBasesToReplace()
        for (item in callBasesToReplace) {
            irBuilder.SetInsertCGFunction(item.cgFuncCaller)
            let oldCall = item.callWithoutTI
            irBuilder.SetInsertPointBefore(oldCall)
            let hasSRet = unsafe { LLVMSelfhostCallBaseHasStructRetAttr(oldCall) } != 0
            let receiverType = item.cgFuncCallee.signature
            let thisParamOffset = receiverType.GetReceiverIndex()
            let thisParamWithoutTI = unsafe { LLVMSelfhostCallBaseGetArgOperand(oldCall, UInt32(thisParamOffset)) }
            let argsVal = ArrayList<LLVMValueRef>()
            let argCount = unsafe { LLVMSelfhostCallBaseArgSize(oldCall) }
            var argIdx: UInt32 = 0u32
            while (argIdx < argCount) {
                argsVal.add(unsafe { LLVMSelfhostCallBaseGetArgOperand(oldCall, argIdx) })
                argIdx++
            }
            var basePtr = LLVMNullValue()
            if (receiverType.ReceiverHasBasePtr()) {
                let basePtrIndex = thisParamOffset + 1
                basePtr = argsVal[basePtrIndex]
                argsVal.remove(at: basePtrIndex)
            }

            let thisCHIRType = DeRef(item.thisParamType)
            let writeKind = RegionWriteKind(thisCHIRType)
            let typeInfoCacheMap = cgMod.GetCGContext().genericParamsCacheMap
            let insertFunctionKey = irBuilder.GetInsertFunction().toUIntNative()
            if (!typeInfoCacheMap.contains(insertFunctionKey)) {
                typeInfoCacheMap[insertFunctionKey] = HashMap<ChirTypeId, LLVMValueRef>()
            }
            typeInfoCacheMap[insertFunctionKey].clear()
            let blockKey = irBuilder.GetInsertBlock().toUIntNative()
            let sizeCacheMap = cgMod.GetCGContext().genericParamsSizeBlockLevelCacheMap
            if (!sizeCacheMap.contains(blockKey)) {
                sizeCacheMap[blockKey] = HashMap<UIntNative, LLVMValueRef>()
            }
            sizeCacheMap[blockKey].clear()
            let thisParamTypeInfo = irBuilder.CreateTypeInfo(thisCHIRType)
            let size32 = irBuilder.GetLayoutSize_32(thisCHIRType)
            let nativeSize = irBuilder.CreateZExtOrTrunc(size32, irBuilder.GetSizetLLVMType())
            let thisParamWithTI = if (receiverType.HasHeaderedValueReceiver()) {
                thisParamWithoutTI
            } else {
                irBuilder.CallAllocaGenericWithTypeInfoAndSize(thisCHIRType, thisParamTypeInfo, size32)
            }
            argsVal[thisParamOffset] = thisParamWithTI

            let payloadPtr = irBuilder.GetPayloadFromObject(thisParamWithTI)
            let thisCGType = cgMod.GetArenaCGType(thisCHIRType)
            let thisLLVMType = thisCGType.GetLLVMType()
            if (receiverType.HasHeaderedValueReceiver()) {
                // Already a fresh headered value; the wrapper makes its own
                // shallow copy. Never interpret this header as native payload.
            } else if (irBuilder.IsTypeContainsRef(thisLLVMType)) {
                if (item.isCalleeMutOrCtor) {
                    let load = irBuilder.CreateEntryAlloca(thisLLVMType)
                    let _ = irBuilder.CreateCJMemSetStructWith0(load)
                    irBuilder.CallGCReadAgg(thisLLVMType, ArrayList<LLVMValueRef>(
                        [load, basePtr, thisParamWithoutTI, nativeSize]),
                        untrustedRef: irBuilder.IsUntrustedRefCHIRType(thisCHIRType))
                    irBuilder.CallGCWriteAgg(thisLLVMType, ArrayList<LLVMValueRef>(
                        [thisParamWithTI, payloadPtr, load, nativeSize]), writeKind: writeKind)
                } else {
                    let sourceBase: Option<LLVMValueRef> = if (basePtr.isNull()) { None } else { Some(basePtr) }
                    irBuilder.CallGCWriteAgg(thisLLVMType, ArrayList<LLVMValueRef>(
                        [thisParamWithTI, payloadPtr, thisParamWithoutTI, nativeSize]),
                        sourceBase: sourceBase, writeKind: writeKind)
                }
            } else {
                irBuilder.CallGCWriteGenericPayloadFromSrc(
                    thisParamWithTI, thisParamWithoutTI, size32, thisParamTypeInfo,
                    isLocal: thisCHIRType.IsLocalRegion())
            }

            let callee = item.cgFuncCallee.GetWrapperFunction()
            CJC_ASSERT(!callee.isNull())
            let calleeType = unsafe { LLVMGlobalGetValueType(callee) }
            var newCall = LLVMNullValue()
            var writebackDestination = LLVMNullBasicBlock()
            var writebackEdge = LLVMNullBasicBlock()
            if (unsafe { LLVMSelfhostIsCallInst(oldCall) } != 0) {
                newCall = irBuilder.CreateCall(callee, calleeType, argsVal)
                irBuilder.SetInsertPointBefore(unsafe { LLVMGetNextInstruction(oldCall) })
            } else if (unsafe { LLVMSelfhostIsInvokeInst(oldCall) } != 0) {
                let normalDest = unsafe { LLVMSelfhostInvokeGetNormalDest(oldCall) }
                let unwindDest = unsafe { LLVMSelfhostInvokeGetUnwindDest(oldCall) }
                if (item.isCalleeMutOrCtor) {
                    let parent = unsafe { LLVMGetBasicBlockParent(LLVMGetInstructionParent(oldCall)) }
                    writebackEdge = irBuilder.CreateBasicBlockAtEnd(parent, "receiver.writeback")
                    writebackDestination = normalDest
                    newCall = irBuilder.CreateInvoke(callee, calleeType, writebackEdge, unwindDest, argsVal)
                    RedirectReceiverWritebackPHIs(irBuilder, normalDest,
                        unsafe { LLVMGetInstructionParent(oldCall) }, writebackEdge)
                    irBuilder.SetInsertPoint(writebackEdge)
                } else {
                    newCall = irBuilder.CreateInvoke(callee, calleeType, normalDest, unwindDest, argsVal)
                }
            }
            CJC_ASSERT(!newCall.isNull())
            if (hasSRet) {
                let sretAttr = unsafe { LLVMSelfhostCallBaseGetStructRetAttr(oldCall) }
                unsafe { LLVMSelfhostCallBaseAddAttributeAtIndex(newCall, 1u32, sretAttr) }
                AddAttributeAtIndex(newCall, 1u32, "noalias")
            }
            unsafe {
                LLVMSelfhostInstructionCopyMetadata(newCall, oldCall)
                LLVMReplaceAllUsesWith(oldCall, newCall)
                LLVMInstructionEraseFromParent(oldCall)
            }

            if (!item.isCalleeMutOrCtor) {
                continue
            }
            if (thisCGType.GetSize().isNone()) {
                // The i8 representation of an unsized generic is not a
                // one-byte/no-reference layout. Keep the actual field owner
                // and let the generic barrier copy the boxed payload using
                // its dynamic size and reference layout.
                let owner = irBuilder.GetTrackedManagedBase(thisParamWithoutTI) ?? basePtr
                irBuilder.CallGCWriteGeneric(owner, thisParamWithoutTI, thisParamWithTI, size32, writeKind: writeKind)
            } else if (irBuilder.IsTypeContainsRef(thisLLVMType)) {
                let load = irBuilder.CreateEntryAlloca(thisLLVMType)
                let _ = irBuilder.CreateCJMemSetStructWith0(load)
                irBuilder.CallGCReadAgg(thisLLVMType, ArrayList<LLVMValueRef>(
                    [load, thisParamWithTI, payloadPtr, nativeSize]),
                    untrustedRef: irBuilder.IsUntrustedRefCHIRType(thisCHIRType))
                irBuilder.CallGCWriteAgg(thisLLVMType, ArrayList<LLVMValueRef>(
                    [basePtr, thisParamWithoutTI, load, nativeSize]), writeKind: writeKind)
            } else {
                // The original receiver is a headerless payload, not the boxed
                // destination expected by gcwrite/gcread.generic. For a native
                // AS0->AS1 view use its original storage, without introducing
                // typed-copy uses of the restricted addrspacecast result.
                var nativeReceiver = LLVMNullValue()
                if (unsafe { LLVMGetPointerAddressSpace(LLVMTypeOf(thisParamWithoutTI)) } == 0u32) {
                    nativeReceiver = thisParamWithoutTI
                } else if (unsafe { LLVMSelfhostIsAddrSpaceCastOperator(thisParamWithoutTI) } != 0) {
                    let origin = unsafe { LLVMSelfhostAddrSpaceCastOperatorGetOperand(thisParamWithoutTI) }
                    if (unsafe { LLVMGetPointerAddressSpace(LLVMTypeOf(origin)) } == 0u32) {
                        nativeReceiver = IRBuilder2.GetNativePayloadSource(thisParamWithoutTI)
                    }
                }
                if (!nativeReceiver.isNull()) {
                    irBuilder.CallGCReadGenericPayload(nativeReceiver, thisParamWithTI, size32)
                } else {
                    // A true managed field retains its address space and its
                    // known no-reference layout; never cast that field to AS0.
                    let load = irBuilder.CreateEntryAlloca(thisLLVMType)
                    irBuilder.CallGCReadGenericPayload(load, thisParamWithTI, size32)
                    irBuilder.CopyNoRefOrMemCpy(thisLLVMType, thisParamWithoutTI, load, nativeSize)
                }
            }
            if (!writebackDestination.isNull()) {
                irBuilder.CreateBr(writebackDestination)
            }
        }
    }
}

private func EmitTIOrTTForCustomDefs(cgMod: CGModule): Unit {
    for (def in cgMod.GetCGContext().GetSubCHIRPackage().chirCustomDefs) {
        if (!def.IsExtend()) {
            let cgType = cgMod.GetArenaCGType(def.GetType().getOrThrow())
            if (cgType.IsConcrete()) {
                cgType.GetTypeInfo()
            }
            if (def.IsGenericDef()) {
                cgType.GetTypeTemplate()
            }
        }
        if (def.TestAttr(Attribute.IMPORTED) || def.TestAttr(Attribute.NON_RECOMPILE)) {
            continue
        }
        if (def.GetCustomKind() == CustomDefKind.TYPE_ENUM) {
            let enumTy = def.GetType().getOrThrow()
            let cgEnumType = cgMod.GetArenaCGType(enumTy)
            if ((!cgEnumType.IsTrivial() && !cgEnumType.IsZeroSizeEnum()) ||
                (!cgMod.GetCGContext().GetCompileOptions().disableReflection &&
                    cgMod.GetCGContext().GetCompileOptions().target.env != EnvironmentType.OHOS)) {
                let ctors = enumTy.GetConstructorInfos(cgMod.GetCGContext().declarations)
                var idx: Int64 = 0
                while (idx < ctors.size) {
                    cgMod.GetOrCreateEnumCtorTIOrTT(enumTy, idx)
                    idx++
                }
            }
        }
    }
}

private func EmitCJSDKVersion(cgMod: CGModule): Unit {
    if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
        try (globalName = unsafe { LibC.mallocCString("cj.sdk.version") }.asResource(),
            versionCString = unsafe { LibC.mallocCString(CANGJIE_SDK_VERSION) }.asResource()) {
            let initializer = unsafe {
                LLVMConstStringInContext(cgMod.GetLLVMContext().raw, versionCString.value,
                    UInt32(CANGJIE_SDK_VERSION.size), 0)
            }
            let globalType = unsafe { LLVMTypeOf(initializer) }
            var versionGlobal = unsafe { LLVMGetNamedGlobal(moduleHandle.raw, globalName.value) }
            if (versionGlobal.isNull()) {
                versionGlobal = unsafe { LLVMAddGlobal(moduleHandle.raw, globalType, globalName.value) }
            }
            unsafe {
                LLVMSetInitializer(versionGlobal, initializer)
                LLVMSetAlignment(versionGlobal, 1u32)
                LLVMSetLinkage(versionGlobal, LLVMLinkageValue(LLVMLinkage.Private))
            }
            cgMod.GetCGContext().AddLLVMUsedVars("cj.sdk.version")
        }
    }
}

private func EmitRuntimeConfigString(moduleHandle: LLVMModuleHandle, llvmContext: LLVMContextRef,
    content: String, globalName: String, i8PtrType: LLVMTypeRef): LLVMValueRef {
    var initializer = LLVMNullValue()
    try (contentCString = unsafe { LibC.mallocCString(content) }.asResource()) {
        initializer = unsafe {
            LLVMConstStringInContext(llvmContext, contentCString.value, UInt32(content.size), 0)
        }
    }
    var global = LLVMNullValue()
    try (nameCString = unsafe { LibC.mallocCString(globalName) }.asResource()) {
        global = unsafe { LLVMAddGlobal(moduleHandle.raw, LLVMTypeOf(initializer), nameCString.value) }
    }
    unsafe {
        LLVMSetInitializer(global, initializer)
        LLVMSetGlobalConstant(global, 1)
        LLVMSetLinkage(global, LLVMLinkageValue(LLVMLinkage.Private))
        LLVMSetUnnamedAddress(global, LLVMUnnamedAddrValue(LLVMUnnamedAddr.GlobalUnnamedAddr))
        LLVMSetAlignment(global, 1u32)
    }
    return unsafe { LLVMConstBitCast(global, i8PtrType) }
}

private func RuntimeConfigEntryType(llvmContext: LLVMContextRef, i8PtrType: LLVMTypeRef): LLVMTypeRef {
    var entryType = LLVMNullType()
    try (fieldTypes = LibC.malloc<LLVMTypeRef>(count: 2).asResource()) {
        unsafe {
            (fieldTypes.value + 0).write(i8PtrType)
            (fieldTypes.value + 1).write(i8PtrType)
            entryType = LLVMStructTypeInContext(llvmContext, fieldTypes.value, 2u32, 0)
        }
    }
    return entryType
}

private func RuntimeConfigEntryValue(llvmContext: LLVMContextRef, name: LLVMValueRef,
    value: LLVMValueRef): LLVMValueRef {
    var entry = LLVMNullValue()
    try (fields = LibC.malloc<LLVMValueRef>(count: 2).asResource()) {
        unsafe {
            (fields.value + 0).write(name)
            (fields.value + 1).write(value)
            entry = LLVMConstStructInContext(llvmContext, fields.value, 2u32, 0)
        }
    }
    return entry
}

private func EmitRuntimeConfigInit(cgMod: CGModule, moduleHandle: LLVMModuleHandle, llvmContext: LLVMContextRef,
    builder: LLVMBuilderRef, voidType: LLVMTypeRef, i8PtrType: LLVMTypeRef): Unit {
    let options = cgMod.GetCGContext().GetCompileOptions()
    let orderedNames = ArrayList<String>()
    for ((name, _) in options.runtimeConfigs) { orderedNames.add(name) }
    sort(orderedNames, by: { left: String, right: String => CompareString(left, right) })

    let entryType = RuntimeConfigEntryType(llvmContext, i8PtrType)
    let entries = ArrayList<LLVMValueRef>()
    var index: Int64 = 0
    for (name in orderedNames) {
        let namePtr = EmitRuntimeConfigString(moduleHandle, llvmContext, name,
            RUNTIME_CONFIG_GLOBAL_PREFIX + "name." + index.toString(), i8PtrType)
        let valuePtr = EmitRuntimeConfigString(moduleHandle, llvmContext, options.runtimeConfigs[name],
            RUNTIME_CONFIG_GLOBAL_PREFIX + "value." + index.toString(), i8PtrType)
        entries.add(RuntimeConfigEntryValue(llvmContext, namePtr, valuePtr))
        index++
    }

    let arrayInitializer = ConstLLVMArray(entryType, entries)
    var arrayGlobal = LLVMNullValue()
    try (arrayName = unsafe { LibC.mallocCString(RUNTIME_CONFIG_GLOBAL_PREFIX + "entries") }.asResource()) {
        arrayGlobal = unsafe { LLVMAddGlobal(moduleHandle.raw, LLVMTypeOf(arrayInitializer), arrayName.value) }
    }
    unsafe {
        LLVMSetInitializer(arrayGlobal, arrayInitializer)
        LLVMSetGlobalConstant(arrayGlobal, 1)
        LLVMSetLinkage(arrayGlobal, LLVMLinkageValue(LLVMLinkage.Private))
    }

    let entryPtrType = unsafe { LLVMPointerType(entryType, 0u32) }
    let sizeType = if (options.target.Is32BitPointer()) {
        unsafe { LLVMInt32TypeInContext(llvmContext) }
    } else {
        unsafe { LLVMInt64TypeInContext(llvmContext) }
    }
    let initParamTypes = ArrayList<LLVMTypeRef>()
    initParamTypes.add(entryPtrType)
    initParamTypes.add(sizeType)
    let initType = BuildLLVMFunctionType(voidType, initParamTypes)
    let initFunc = GetOrInsertLLVMFunction(moduleHandle,
        PREFIX_OF_RUNTIME_SYMS + "CjRuntimeInitWithConfigV1", initType)
    let initArgs = ArrayList<LLVMValueRef>()
    initArgs.add(unsafe { LLVMConstBitCast(arrayGlobal, entryPtrType) })
    initArgs.add(unsafe { LLVMConstInt(sizeType, UInt64(entries.size), 0) })
    BuildVoidCall(builder, initType, initFunc, initArgs)
}

private func EmitFreestandingMain(cgMod: CGModule): Unit {
    if (!cgMod.GetCGContext().GetCompileOptions().CompileExecutable()) {
        return
    }
    let chirUserMain = cgMod.GetCGContext().GetCGPkgContext().FindCHIRGlobalValue(USER_MAIN_MANGLED_NAME) ?? return
    let userMainFunc = cgMod.GetOrInsertCGFunction(chirUserMain)
    if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
        try (mainName = unsafe { LibC.mallocCString("main") }.asResource()) {
            let existing = unsafe { LLVMGetNamedFunction(moduleHandle.raw, mainName.value) }
            if (!existing.isNull()) {
                return
            }
            let llvmContext = cgMod.GetLLVMContext().raw
            let i32Type = unsafe { LLVMInt32TypeInContext(llvmContext) }
            let i8Type = unsafe { LLVMInt8TypeInContext(llvmContext) }
            let i8PtrType = unsafe { LLVMPointerType(i8Type, 0u32) }
            let i8PtrPtrType = unsafe { LLVMPointerType(i8PtrType, 0u32) }
            var mainFunc = LLVMNullValue()
            try (paramTypes = LibC.malloc<LLVMTypeRef>(count: 2).asResource()) {
                unsafe {
                    (paramTypes.value + 0).write(i32Type)
                    (paramTypes.value + 1).write(i8PtrPtrType)
                }
                let mainType = unsafe { LLVMFunctionType(i32Type, paramTypes.value, 2u32, 0) }
                mainFunc = unsafe { LLVMAddFunction(moduleHandle.raw, mainName.value, mainType) }
            }
            try (blockName = unsafe { LibC.mallocCString("entry") }.asResource()) {
                let entryBlock = unsafe { LLVMAppendBasicBlockInContext(llvmContext, mainFunc, blockName.value) }
                try (irBuilder = IRBuilder2(cgMod, entryBlock)) {
                    let rawUserMain = userMainFunc.GetRawFunction()
                    if (unsafe { LLVMCountParams(rawUserMain) } == 0u32) {
                        let retVal = irBuilder.CreateCallOrInvoke(rawUserMain, ArrayList<LLVMValueRef>())
                        let _ = irBuilder.CreateRet(GenerateMainRetVal(irBuilder, retVal, i32Type))
                    } else {
                        let _ = irBuilder.CreateIntrinsicCallNoInvoke(
                            "llvm.trap", ArrayList<LLVMTypeRef>(), ArrayList<LLVMValueRef>())
                        let _ = irBuilder.CreateUnreachable()
                    }
                }
            }
        }
    }
}

private func EmitMain(cgMod: CGModule): Unit {
    if (!cgMod.GetCGContext().GetCompileOptions().CompileExecutable()) {
        return
    }
    let chirUserMain = cgMod.GetCGContext().GetCGPkgContext().FindCHIRGlobalValue(USER_MAIN_MANGLED_NAME).getOrThrow()
    let userMainFunc = cgMod.GetOrInsertCGFunction(chirUserMain)
    if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
        var mainFunc = LLVMNullValue()
        try (mainName = unsafe { LibC.mallocCString("main") }.asResource()) {
            mainFunc = unsafe { LLVMGetNamedFunction(moduleHandle.raw, mainName.value) }
            if (!mainFunc.isNull()) {
                return
            }
            let llvmContext = cgMod.GetLLVMContext().raw
            let voidType = unsafe { LLVMVoidTypeInContext(llvmContext) }
            let i32Type = unsafe { LLVMInt32TypeInContext(llvmContext) }
            let i8Type = unsafe { LLVMInt8TypeInContext(llvmContext) }
            let i8PtrType = unsafe { LLVMPointerType(i8Type, 0u32) }
            let i8PtrPtrType = unsafe { LLVMPointerType(i8PtrType, 0u32) }
            try (paramTypes = LibC.malloc<LLVMTypeRef>(count: 2).asResource()) {
                unsafe {
                    (paramTypes.value + 0).write(i32Type)
                    (paramTypes.value + 1).write(i8PtrPtrType)
                }
                let mainType = unsafe { LLVMFunctionType(voidType, paramTypes.value, 2u32, 0) }
                mainFunc = unsafe { LLVMAddFunction(moduleHandle.raw, mainName.value, mainType) }
            }
            try (blockName = unsafe { LibC.mallocCString("entry") }.asResource()) {
                let builder = unsafe { LLVMCreateBuilderInContext(llvmContext) }
                let entryBlock = unsafe { LLVMAppendBasicBlockInContext(llvmContext, mainFunc, blockName.value) }
                unsafe {
                    LLVMPositionBuilderAtEnd(builder, entryBlock)
                }
                let cpuGateRequirements = GetCpuGateRequirements(cgMod.GetCGContext().GetCompileOptions())
                if (cpuGateRequirements != 0u64) {
                    let i64Type = unsafe { LLVMInt64TypeInContext(llvmContext) }
                    let gateParamTypes = ArrayList<LLVMTypeRef>()
                    gateParamTypes.add(i64Type)
                    let gateType = BuildLLVMFunctionType(voidType, gateParamTypes)
                    let gateFunc = GetOrInsertLLVMFunction(moduleHandle, "_CGP_cjcj_cpu_gate", gateType)
                    let gateArgs = ArrayList<LLVMValueRef>()
                    gateArgs.add(unsafe { LLVMConstInt(i64Type, cpuGateRequirements, 0) })
                    BuildVoidCall(builder, gateType, gateFunc, gateArgs)
                }
                let cjEntryFunc = CreateCJEntryFunction(cgMod, moduleHandle, llvmContext, i32Type,
                    userMainFunc.GetRawFunction())
                let voidFnType = unsafe { LLVMFunctionType(voidType, CPointer<LLVMTypeRef>(), 0u32, 0) }
                let i32FnType = unsafe { LLVMFunctionType(i32Type, CPointer<LLVMTypeRef>(), 0u32, 0) }
                if (cgMod.GetCGContext().GetCompileOptions().target.os == OSType.JS) {
                    // The adapter calls _start() once. libc reads the host arguments and enters
                    // this main through W4's __main_argc_argv, just as it does for a WASI command.
                    let start = GetOrInsertLLVMFunction(moduleHandle, "_start", i32FnType)
                    let startBlock = unsafe { LLVMAppendBasicBlockInContext(llvmContext, start, blockName.value) }
                    unsafe { LLVMPositionBuilderAtEnd(builder, startBlock) }
                    let ctors = GetOrInsertLLVMFunction(moduleHandle, "__wasm_call_ctors", voidFnType)
                    BuildVoidCall(builder, voidFnType, ctors, ArrayList<LLVMValueRef>())
                    let invokeMain = GetOrInsertLLVMFunction(moduleHandle, "__main_void", i32FnType)
                    unsafe {
                        let result = LLVMBuildCall2(builder, i32FnType, invokeMain, CPointer<LLVMValueRef>(),
                            0u32, blockName.value)
                        LLVMBuildRet(builder, result)
                        LLVMPositionBuilderAtEnd(builder, entryBlock)
                    }
                }
                if (cgMod.GetCGContext().GetCompileOptions().runtimeConfigs.isEmpty()) {
                    let runtimeInit = GetOrInsertLLVMFunction(moduleHandle, PREFIX_OF_RUNTIME_SYMS + "CjRuntimeInit",
                        voidFnType)
                    BuildVoidCall(builder, voidFnType, runtimeInit, ArrayList<LLVMValueRef>())
                } else {
                    EmitRuntimeConfigInit(cgMod, moduleHandle, llvmContext, builder, voidType, i8PtrType)
                }

                let setArgsParamTypes = ArrayList<LLVMTypeRef>()
                setArgsParamTypes.add(i32Type)
                setArgsParamTypes.add(i8PtrPtrType)
                let setArgsType = BuildLLVMFunctionType(voidType, setArgsParamTypes)
                let setArgsFunc = GetOrInsertLLVMFunction(moduleHandle, PREFIX_OF_RUNTIME_SYMS + "SetCommandLineArgs",
                    setArgsType)
                let setArgsValues = ArrayList<LLVMValueRef>()
                setArgsValues.add(unsafe { LLVMGetParam(mainFunc, 0u32) })
                setArgsValues.add(unsafe { LLVMGetParam(mainFunc, 1u32) })
                BuildVoidCall(builder, setArgsType, setArgsFunc, setArgsValues)

                let startParamTypes = ArrayList<LLVMTypeRef>()
                startParamTypes.add(unsafe { LLVMPointerType(i32FnType, 0u32) })
                let runtimeStartType = BuildLLVMFunctionType(voidType, startParamTypes)
                let runtimeStart = GetOrInsertLLVMFunction(moduleHandle, PREFIX_OF_RUNTIME_SYMS + "CjRuntimeStart",
                    runtimeStartType)
                let startArgs = ArrayList<LLVMValueRef>()
                startArgs.add(cjEntryFunc)
                BuildVoidCall(builder, runtimeStartType, runtimeStart, startArgs)

                unsafe {
                    LLVMBuildRetVoid(builder)
                    LLVMDisposeBuilder(builder)
                }
            }
        }
    }
}

private func CreateCJEntryFunction(cgMod: CGModule, moduleHandle: LLVMModuleHandle, llvmContext: LLVMContextRef,
    i32Type: LLVMTypeRef, userMain: LLVMValueRef): LLVMValueRef {
    let entryType = unsafe { LLVMFunctionType(i32Type, CPointer<LLVMTypeRef>(), 0u32, 0) }
    let entryFunc = GetOrInsertLLVMFunction(moduleHandle, CJ_ENTRY_FUNC_NAME, entryType)
    SetCangjieGC(entryFunc)
    cgMod.SetExceptionIntrinsicPersonality(entryFunc)
    try (blockName = unsafe { LibC.mallocCString("entry") }.asResource()) {
        let entryBlock = unsafe { LLVMAppendBasicBlockInContext(llvmContext, entryFunc, blockName.value) }
        try (irBuilder = IRBuilder2(cgMod, entryBlock)) {
            let voidType = unsafe { LLVMVoidTypeInContext(llvmContext) }
            let voidFnType = unsafe { LLVMFunctionType(voidType, CPointer<LLVMTypeRef>(), 0u32, 0) }
            let checkThreadLocal = GetOrInsertLLVMFunction(moduleHandle,
                PREFIX_OF_BACKEND_SYMS + "CheckThreadLocalDataOffset", voidFnType)
            let _ = irBuilder.CreateCallOrInvoke(checkThreadLocal, ArrayList<LLVMValueRef>())

            let unwindBlock = irBuilder.CreateAndInsertBasicBlock("unwindDest")
            try (unwindScope = CodeGenUnwindBlockScope(cgMod, unwindBlock)) {
                CreateCJEntryTryScope(cgMod, irBuilder, userMain, i32Type)
            }
            irBuilder.SetInsertPoint(unwindBlock)
            CreateUnwindBlockForTryCatchWrapper(cgMod, irBuilder, i32Type)
        }
    }
    // The synthetic entry is not a CHIR CGFunction in CGModule.Opt(). Its
    // literal loads now create managed aggregate temporaries too.
    CGFunction.AddZeroInitForStructWithRefField(cgMod, entryFunc)
    return entryFunc
}

private func CreateCJEntryTryScope(cgMod: CGModule, irBuilder: IRBuilder2, userMain: LLVMValueRef,
    i32Type: LLVMTypeRef): Unit {
    let initFn = cgMod.GetCGContext().GetDeclarations().GetPackageInitFunc().getOrThrow()
    let cgInit = cgMod.GetOrInsertCGFunction(initFn)
    let _ = irBuilder.CreateCallOrInvoke(cgInit.GetRawFunction(), ArrayList<LLVMValueRef>())

    let userMainArgs = ArrayList<LLVMValueRef>()
    if (unsafe { LLVMCountParams(userMain) } > 0u32) {
        let getCommandLineArgsFuncCHIRNode = (cgMod.GetCGContext().GetCGPkgContext().FindCHIRGlobalValue(
            "_CNat18getCommandLineArgsHv").getOrThrow() as ArenaFunction).getOrThrow()
        let getCommandLineArgsFuncReturnType = getCommandLineArgsFuncCHIRNode.GetFuncType().getOrThrow().GetReturnType()
        let retCGType = cgMod.GetArenaCGType(getCommandLineArgsFuncReturnType)
        let commandLineArgs = irBuilder.CreateEntryAlloca(retCGType.GetLLVMType())
        let _ = irBuilder.CreateCJMemSetStructWith0(commandLineArgs)
        let commandLineArgsCallArgs = ArrayList<LLVMValueRef>()
        commandLineArgsCallArgs.add(commandLineArgs)
        let _ = irBuilder.CreateGetCommandLineArgsCall(commandLineArgsCallArgs)
        userMainArgs.add(irBuilder.CreatePointerCast(commandLineArgs,
            unsafe { LLVMTypeOf(LLVMGetParam(userMain, 0u32)) }))
    }
    let userMainRetVal = irBuilder.CreateCallOrInvoke(userMain, userMainArgs)
    irBuilder.CreateExecAtExitCallbacksCall()
    let _ = irBuilder.CreateRet(GenerateMainRetVal(irBuilder, userMainRetVal, i32Type))
}

private func CreateUnwindBlockForTryCatchWrapper(cgMod: CGModule, irBuilder: IRBuilder2, i32Type: LLVMTypeRef): Unit {
    let landingPad = irBuilder.CreateLandingPad(ArenaCGType.GetLandingPadType(cgMod.GetLLVMContext()), 0u32)
    irBuilder.AddLandingPadCatchAllClause(landingPad)
    let exceptionWrapper = irBuilder.CallExceptionIntrinsicGetExceptionValue()
    let exceptionValue = irBuilder.CallPostThrowExceptionIntrinsic(exceptionWrapper)
    let blocks = irBuilder.CreateAndInsertBasicBlocks(ArrayList<String>([
        "is.OOM", "judge.Error", "is.Error", "judge.Exception", "is.Exception", "judge.end", "rethrow"
    ]))
    if (blocks.size < 7) {
        let _ = irBuilder.CreateRet(unsafe { LLVMConstInt(i32Type, 1u64, 0) })
        return
    }
    let isOOMBb = blocks[0]
    let judgeErrorBb = blocks[1]
    let isErrorBb = blocks[2]
    let judgeExceptionBb = blocks[3]
    let isExceptionBb = blocks[4]
    let judgeEndBb = blocks[5]
    let rethrowBb = blocks[6]

    try (unwindScope = CodeGenUnwindBlockScope(cgMod, rethrowBb)) {
        let isOOM = irBuilder.CallClassIntrinsicInstanceOf(exceptionValue,
            GetTypeFromImplicitUsedFuncParam(cgMod, "_CNat16OutOfMemoryError6<init>Hv", 0))
        irBuilder.CreateCondBr(isOOM, isOOMBb, judgeErrorBb)

        irBuilder.SetInsertPoint(isOOMBb)
        irBuilder.CreateEPrintlnCall("An exception has occurred:")
        irBuilder.CreateEPrintlnCall("    Out of memory")
        irBuilder.CreateBr(judgeEndBb)

        irBuilder.SetInsertPoint(judgeErrorBb)
        let isError = irBuilder.CallClassIntrinsicInstanceOf(exceptionValue,
            GetTypeFromImplicitUsedFuncParam(cgMod, "_CNat5Error15printStackTraceHv", 0))
        irBuilder.CreateCondBr(isError, isErrorBb, judgeExceptionBb)

        irBuilder.SetInsertPoint(isErrorBb)
        CreatePrintStackTraceCall(cgMod, irBuilder, exceptionValue)
        irBuilder.CreateBr(judgeEndBb)

        irBuilder.SetInsertPoint(judgeExceptionBb)
        let isException = irBuilder.CallClassIntrinsicInstanceOf(exceptionValue,
            GetTypeFromImplicitUsedFuncParam(cgMod, "_CNat9Exception15printStackTraceHv", 0))
        irBuilder.CreateCondBr(isException, isExceptionBb, judgeEndBb)

        irBuilder.SetInsertPoint(isExceptionBb)
        irBuilder.CreateHandleExceptionCall(exceptionValue)
        irBuilder.CreateBr(judgeEndBb)
    }

    irBuilder.SetInsertPoint(judgeEndBb)
    irBuilder.CreateExecAtExitCallbacksCall()
    let _ = irBuilder.CreateRet(unsafe { LLVMConstInt(i32Type, 1u64, 0) })

    irBuilder.SetInsertPoint(rethrowBb)
    let landingPad1 = irBuilder.CreateLandingPad(ArenaCGType.GetLandingPadType(cgMod.GetLLVMContext()), 0u32)
    irBuilder.AddLandingPadCatchAllClause(landingPad1)
    let rethrowWrapper = irBuilder.CallExceptionIntrinsicGetExceptionValue()
    let _ = irBuilder.CallPostThrowExceptionIntrinsic(rethrowWrapper)
    irBuilder.CreateExecAtExitCallbacksCall()
    let _ = irBuilder.CreateRet(unsafe { LLVMConstInt(i32Type, 1u64, 0) })
}

private func CreatePrintStackTraceCall(cgMod: CGModule, irBuilder: IRBuilder2, exceptionValue: LLVMValueRef): Unit {
    let printStackTraceName = "_CNat5Error15printStackTraceHv"
    if (let Some(printStackTraceValue) <-
        cgMod.GetCGContext().GetCGPkgContext().FindCHIRGlobalValue(printStackTraceName)) {
        if (let Some(printStackTraceFunc) <- (printStackTraceValue as ArenaFunction)) {
            if (let Some(printStackTraceType) <- printStackTraceFunc.GetFuncType()) {
                let exceptionTypeInfo = irBuilder.GetTypeInfoFromObject(exceptionValue)
                let parentDef = printStackTraceFunc.GetParentCustomTypeDef() ?? return
                let ownerTy = parentDef.GetType() ?? return
                let funcPtrRaw = irBuilder.CallIntrinsicGetVTableFunc(exceptionTypeInfo, irBuilder.GetInt64(1),
                    irBuilder.GetInt64(2), irBuilder.CreateTypeInfo(ownerTy))
                let cgFuncType = cgMod.BuildCallSignature(printStackTraceType)
                let callee = irBuilder.CreateBitCast(funcPtrRaw,
                    unsafe { LLVMPointerType(cgFuncType.LLVMType(), 0u32) })
                let paramRefTy =
                    cgMod.GetCGContext().declarations.GetRefTy(printStackTraceType.GetParamType(0))
                let args = ArrayList<CGValue>()
                args.add(CGValue(exceptionValue, cgMod.GetArenaCGType(paramRefTy)))
                let _ = irBuilder.CreateCallOrInvoke(cgFuncType, callee, args)
            }
        }
    }
}

private func RegisterExceptionRaiser(cgMod: CGModule): Unit {
    if (cgMod.GetCGContext().GetCurrentPkgName() == CORE_PACKAGE_NAME) {
        let moduleHandle = cgMod.GetLLVMModule().getOrThrow()
        let chirPkgInitFunc = cgMod.GetCGContext().GetDeclarations().GetPackageInitFunc().getOrThrow()
        let pkgInitFuncName = chirPkgInitFunc.GetIdentifierWithoutPrefix()
        let llvmPkgInitFunc = GetNamedFunction(moduleHandle, pkgInitFuncName)
        let entryBlock = unsafe { LLVMGetEntryBasicBlock(llvmPkgInitFunc) }
        let terminator = unsafe { LLVMGetBasicBlockTerminator(entryBlock) }
        CJC_ASSERT(!terminator.isNull())
        let registerBlock = unsafe { LLVMGetSuccessor(terminator, 1u32) }
        CJC_ASSERT(!registerBlock.isNull())
        let registerTerminator = unsafe { LLVMGetBasicBlockTerminator(registerBlock) }
        try (irBuilder = IRBuilder2(cgMod)) {
            irBuilder.SetInsertPointBefore(registerTerminator)
            let int8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(cgMod.GetLLVMContext().raw), 0u32) }
            let chirFunc = cgMod.GetCGContext().GetCGPkgContext().FindCHIRGlobalValue(
                "rt$ThrowImplicitException").getOrThrow()
            let rawFunc = cgMod.GetOrInsertCGFunction(chirFunc).GetRawFunction()
            let param = irBuilder.CreateBitCast(rawFunc, int8PtrType)
            let args = ArrayList<LLVMValueRef>()
            args.add(param)
            let _ = irBuilder.CreateIntrinsicCallNoInvoke("llvm.cj.register.implicit.exception.raisers",
                ArrayList<LLVMTypeRef>(), args)
            let referenceMethods = ArrayList<LLVMValueRef>()
            for (name in ["rt$RegisterReferenceFinalizer", "rt$RunReferenceHandler", "rt$RunReferenceFinalizers"]) {
                let method = cgMod.GetCGContext().GetCGPkgContext().FindCHIRGlobalValue(name).getOrThrow()
                let entry = cgMod.GetOrInsertCGFunction(method).GetRawFunction()
                referenceMethods.add(irBuilder.CreateBitCast(entry, int8PtrType))
            }
            irBuilder.PublishReferenceMethods(referenceMethods)
        }
    }
}

private func GetTypeFromImplicitUsedFuncParam(cgMod: CGModule, funcName: String, paramIndex: Int64): ArenaTypeRef {
    let helperValue = cgMod.GetCGContext().GetCGPkgContext().FindCHIRGlobalValue(funcName) ??
        throw IllegalStateException("missing implicit used function: " + funcName)
    let helperFunc = (helperValue as ArenaFunction) ??
        throw IllegalStateException("implicit used global is not a function: " + funcName)
    let funcType = helperFunc.GetFuncType() ?? throw IllegalStateException("missing function type: " + funcName)
    return funcType.GetParamType(paramIndex).StripAllRefs()
}

private func GenerateMainRetVal(irBuilder: IRBuilder2, userMainRetVal: LLVMValueRef, i32Type: LLVMTypeRef): LLVMValueRef {
    if (userMainRetVal.isNull()) {
        return unsafe { LLVMConstInt(i32Type, 0u64, 0) }
    }
    let retType = unsafe { LLVMTypeOf(userMainRetVal) }
    if (retType.isNull() || unsafe { LLVMGetTypeKind(retType) } == 0) {
        return unsafe { LLVMConstInt(i32Type, 0u64, 0) }
    }
    let i64Type = unsafe { LLVMInt64TypeInContext(irBuilder.GetLLVMContext().raw) }
    let minValue = irBuilder.GetInt64(-2147483648)
    let maxValue = irBuilder.GetInt64(2147483647)
    let saturated = SaturatingIntegerValue(irBuilder, userMainRetVal, minValue, maxValue, i64Type)
    return irBuilder.CreateTrunc(saturated, i32Type)
}

private func SaturatingIntegerValue(irBuilder: IRBuilder2, sourceValue: LLVMValueRef, minValue: LLVMValueRef,
    maxValue: LLVMValueRef, valueType: LLVMTypeRef): LLVMValueRef {
    let blocks = irBuilder.CreateAndInsertBasicBlocks(ArrayList<String>(["min.bb", "max.bb", "check.over"]))
    if (blocks.size < 3) {
        return sourceValue
    }
    let previousBB = irBuilder.GetInsertBlock()
    let downOverflow = irBuilder.CreateICmp(LLVMIntPredicate.SLT, sourceValue, minValue)
    let upOverflow = irBuilder.CreateICmp(LLVMIntPredicate.SGT, sourceValue, maxValue)
    let overflow = irBuilder.CreateBinary(ExprKind.OR, downOverflow, upOverflow)
    irBuilder.CreateCondBr(overflow, blocks[0], blocks[2])
    irBuilder.SetInsertPoint(blocks[0])
    irBuilder.CreateCondBr(downOverflow, blocks[2], blocks[1])
    irBuilder.SetInsertPoint(blocks[1])
    irBuilder.CreateBr(blocks[2])
    irBuilder.SetInsertPoint(blocks[2])
    let result = irBuilder.CreatePHI(valueType, name: "result")
    let values = ArrayList<LLVMValueRef>()
    values.add(sourceValue)
    values.add(minValue)
    values.add(maxValue)
    let incomingBlocks = ArrayList<LLVMBasicBlockRef>()
    incomingBlocks.add(previousBB)
    incomingBlocks.add(blocks[0])
    incomingBlocks.add(blocks[1])
    irBuilder.AddIncoming(result, values, incomingBlocks)
    return result
}

private func EmitImportedCFuncIR(cgMod: CGModule, chirFunc: ArenaFunction): Unit {
    let chirFuncTy = if (let Some(funcTy) <- chirFunc.GetFuncType()) { funcTy } else { return }
    if (!chirFuncTy.IsCFunc() || (!chirFunc.TestAttr(Attribute.PRIVATE) && !chirFunc.TestAttr(Attribute.FOREIGN))) {
        return
    }
    let srcPkgName = chirFunc.GetPackageName()
    let funcPkgName = if (srcPkgName.isEmpty()) { cgMod.GetCGContext().GetCurrentPkgName() } else { srcPkgName }
    if (funcPkgName != cgMod.GetCGContext().GetCurrentPkgName()) {
        return
    }
    let cgFunc = EmitFunctionIR(cgMod, chirFunc).getOrThrow()
    if (cgMod.GetCGContext().GetCGPkgContext().IsIncrementEnabled() &&
        IsNonPublicCFunc(chirFuncTy, chirFunc) && chirFunc.TestAttr(Attribute.NON_RECOMPILE)) {
        AddFnAttr(cgFunc.GetRawFunction(), INCREMENTAL_CFUNC_ATTR)
        AddFnAttr(cgFunc.GetRawFunction(), INTERNAL_CFUNC_ATTR)
    }
    SetSRetNoAlias(cgFunc.GetRawFunction())
}

private func SpecifyPackageInitFunc(cgMod: CGModule): Unit {
    if (let Some(initFn) <- cgMod.GetCGContext().GetDeclarations().GetPackageInitFunc()) {
        let initFuncName = GetCodeGenGlobalName(initFn)
        if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
            LLVMAddNamedMetadataStringOperand(moduleHandle, PKG_INIT_FUNC_METADATA, initFuncName)
            if (cgMod.GetCGContext().GetCompileOptions().target.IsWasm()) {
                EmitWasmPackageInitSlot(cgMod, cgMod.GetOrInsertCGFunction(initFn).GetRawFunction())
            }
        }
        cgMod.GetCGContext().AddLLVMUsedVars(initFuncName)
    }
}

// CjWasmReactor calls each table entry through a C void(void) function pointer.
private func EmitWasmPackageInitSlot(cgMod: CGModule, initializer: LLVMValueRef): Unit {
    let context = cgMod.GetLLVMContext()
    let abi = ArenaCGType.GetCodeGenFunctionType(context, unsafe { LLVMVoidTypeInContext(context.raw) })
    let callback = cgMod.GetOrInsertFunction(".cj.wasm.package_init", abi)
    unsafe { LLVMSetLinkage(callback, LLVMLinkageValue(LLVMLinkage.Private)) }
    try (ir = IRBuilder2(cgMod)) {
        ir.SetInsertPoint(ir.CreateBasicBlockAtEnd(callback, "entry"))
        let args = ArrayList<LLVMValueRef>()
        if (unsafe { LLVMCountParams(initializer) } != 0u32) {
            args.add(ir.CreateEntryAlloca(ArenaCGType.GetUnitType(context)))
        }
        let _ = ir.CreateCallOrInvoke(initializer, args)
        ir.CreateRetVoid()
    }
    let name = ".cj.wasm.package_init_slot"
    let slot = GetOrInsertCodeGenGlobal(cgMod, name, unsafe { LLVMTypeOf(callback) })
    unsafe {
        LLVMSetInitializer(slot, callback)
        LLVMSetLinkage(slot, LLVMLinkageValue(LLVMLinkage.Private))
        LLVMSetGlobalConstant(slot, 1)
        LLVMSetAlignment(slot, 4u32)
    }
    SetWasmMetadataSection(slot, "globalinitfunc")
    cgMod.GetCGContext().AddLLVMUsedVars(name)
}

private func GetResetNotifyType(cgMod: CGModule): LLVMTypeRef {
    let ctx = cgMod.GetLLVMContext().raw
    let pointer = unsafe { LLVMPointerType(LLVMInt8TypeInContext(ctx), 0u32) }
    let i32 = unsafe { LLVMInt32TypeInContext(ctx) }
    let sizeTy = unsafe { LLVMIntTypeInContext(ctx, cgMod.GetPointerSize() * 8u32) }
    return BuildLLVMFunctionType(i32, ArrayList<LLVMTypeRef>([pointer, i32, pointer, sizeTy, pointer, sizeTy]))
}

private func GetResetNotifyArguments(cgMod: CGModule, irBuilder: IRBuilder2,
    resetFunc: LLVMValueRef): (LLVMValueRef, LLVMValueRef) {
    let ctx = cgMod.GetLLVMContext().raw
    let pointer = unsafe { LLVMPointerType(LLVMInt8TypeInContext(ctx), 0u32) }
    let paramType = GetOrCreateNamedStructType(cgMod.GetLLVMContext(), "struct.macro.reset.v2")
    let fields = ArrayList<LLVMTypeRef>([pointer, pointer])
    SetStructTypeBody(paramType, fields)
    let param = irBuilder.CreateBitCast(unsafe { LLVMGetParam(resetFunc, 0u32) },
        unsafe { LLVMPointerType(paramType, 0u32) })
    return (irBuilder.CreateLoad(pointer, irBuilder.CreateStructGEP(paramType, param, 0u32)),
        irBuilder.CreateLoad(pointer, irBuilder.CreateStructGEP(paramType, param, 1u32)))
}

// The wrapper is the existing CJ-to-C transition mechanism. Its parameters and
// result are native values; no managed exception crosses into the host runtime.
private func EmitResetNotification(cgMod: CGModule, irBuilder: IRBuilder2, resetFunc: LLVMValueRef,
    kind: Int64, detail!: String = ""): LLVMValueRef {
    let (notify, context) = GetResetNotifyArguments(cgMod, irBuilder, resetFunc)
    let ctx = cgMod.GetLLVMContext().raw
    let pointer = unsafe { LLVMPointerType(LLVMInt8TypeInContext(ctx), 0u32) }
    let sizeTy = unsafe { LLVMIntTypeInContext(ctx, cgMod.GetPointerSize() * 8u32) }
    let nullPointer = unsafe { LLVMConstNull(pointer) }
    var detailPointer = nullPointer
    if (!detail.isEmpty()) {
        detailPointer = EmitRuntimeConfigString(cgMod.GetLLVMModule().getOrThrow(), ctx, detail,
            ".macro.reset.v2.failure", pointer)
    }
    let args = ArrayList<LLVMValueRef>([notify, context, irBuilder.GetInt32(kind), nullPointer,
        unsafe { LLVMConstInt(sizeTy, 0u64, 0) }, detailPointer,
        unsafe { LLVMConstInt(sizeTy, UInt64(detail.size), 0) }])
    return irBuilder.CreateCallOrInvoke(GetGVResetCallBack(cgMod, GetResetNotifyType(cgMod)), args)
}

private func EmitResetExportFailure(cgMod: CGModule, irBuilder: IRBuilder2, resetFunc: LLVMValueRef,
    originalRoot: LLVMValueRef, kind: Int64, detail: String): Unit {
    // A notification failure is not an acknowledgement of the original error.
    // Even when H cannot record it, rethrow the original in R for its executor's
    // existing diagnostic path. H also rejects a missing completion notification.
    let _ = EmitResetNotification(cgMod, irBuilder, resetFunc, kind, detail: detail)
    irBuilder.CallExceptionIntrinsicThrow(irBuilder.CreateLoad(ArenaCGType.GetRefType(cgMod.GetLLVMContext()), originalRoot))
}

private func CreatePackageInitResetFunction(cgMod: CGModule): Unit {
    let pkgInitFuncName = GetPackageInitFuncName(cgMod) ?? return
    let funcName = ReplaceLastMangleSpecialName(pkgInitFuncName, SPECIAL_NAME_FOR_INIT_RESET_FUNCTION)
    if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
        if (!GetNamedFunction(moduleHandle, funcName).isNull()) { return }
    }
    let ctx = cgMod.GetLLVMContext().raw
    let pointer = unsafe { LLVMPointerType(LLVMInt8TypeInContext(ctx), 0u32) }
    // RunCJTask's result is native void*. null means notification acknowledged;
    // the still-owned context pointer reports a failed normal notification.
    let resetFunc = cgMod.GetOrInsertFunction(funcName, BuildLLVMFunctionType(pointer, SingleTypeList(pointer)))
    SetLLVMValueName(resetFunc, 0u32, "param")
    AddFnAttr(resetFunc, "noinline")
    cgMod.SetExceptionIntrinsicPersonality(resetFunc)
    AddLinkageTypeMetadata(resetFunc, LLVMLinkage.External, cgMod.GetCGContext().IsCGParallelEnabled())
    SetCangjieGC(resetFunc)

    try (irBuilder = IRBuilder2(cgMod)) {
        let entry = irBuilder.CreateEntryBasicBlock(resetFunc, "entry")
        irBuilder.SetInsertPoint(entry)
        let originalRoot = irBuilder.CreateEntryAlloca(ArenaCGType.GetRefType(cgMod.GetLLVMContext()),
            name: "macro.reset.original.exception")
        let unwind = irBuilder.CreateAndInsertBasicBlock("reset.catch")
        try (scope = CodeGenUnwindBlockScope(cgMod, unwind)) {
            EmitCjStringCacheCalls(cgMod, irBuilder)
            let _ = irBuilder.CreateCallOrInvoke(CreatePackageInitFlagResetFunction(cgMod), ArrayList<LLVMValueRef>())
            if (let Some(literalInit) <- GetPackageInitSiblingFunction(cgMod, pkgInitFuncName,
                SPECIAL_NAME_FOR_INIT_LITERAL_FUNCTION)) {
                let _ = irBuilder.CreateCallOrInvoke(literalInit, ArrayList<LLVMValueRef>())
            }
            if (let Some(globalInit) <- GetNamedFunctionOpt(cgMod, pkgInitFuncName)) {
                let _ = irBuilder.CreateCallOrInvoke(globalInit, ArrayList<LLVMValueRef>())
            }
        }
        let notified = EmitResetNotification(cgMod, irBuilder, resetFunc, 0)
        let (_, context) = GetResetNotifyArguments(cgMod, irBuilder, resetFunc)
        let acknowledged = irBuilder.CreateICmp(LLVMIntPredicate.EQ, notified, irBuilder.GetInt32(0))
        let _ = irBuilder.CreateRet(irBuilder.CreateSelect(acknowledged,
            unsafe { LLVMConstNull(pointer) }, context))

        irBuilder.SetInsertPoint(unwind)
        let landingPad = irBuilder.CreateLandingPad(ArenaCGType.GetLandingPadType(cgMod.GetLLVMContext()), 0u32)
        irBuilder.AddLandingPadCatchAllClause(landingPad)
        let original = irBuilder.CallPostThrowExceptionIntrinsic(irBuilder.CallExceptionIntrinsicGetExceptionValue())
        let _ = irBuilder.CreateStore(original, originalRoot)
        let exportUnwind = irBuilder.CreateAndInsertBasicBlock("reset.export.catch")
        var report = LLVMNullValue()
        try (scope = CodeGenUnwindBlockScope(cgMod, exportUnwind)) {
            let (callback, callbackContext) = GetResetNotifyArguments(cgMod, irBuilder, resetFunc)
            report = irBuilder.CreateResetFailureReportCall(originalRoot, callbackContext, callback)
        }
        let reported = irBuilder.CreateAndInsertBasicBlock("reset.error.reported")
        let failed = irBuilder.CreateAndInsertBasicBlock("reset.error.not.reported")
        irBuilder.CreateCondBr(irBuilder.CreateICmp(LLVMIntPredicate.EQ, report, irBuilder.GetInt32(0)), reported, failed)
        irBuilder.SetInsertPoint(reported)
        let _ = irBuilder.CreateRet(unsafe { LLVMConstNull(pointer) })
        irBuilder.SetInsertPoint(failed)
        let unknownStatus = irBuilder.CreateAndInsertBasicBlock("reset.export.unknown.status")
        let statusSwitch = irBuilder.CreateSwitch(report, unknownStatus, 5u32)
        for (code in 1..6) {
            let block = irBuilder.CreateAndInsertBasicBlock("reset.export.status." + code.toString())
            irBuilder.AddSwitchCase(statusSwitch, irBuilder.GetInt32(-code), block)
            irBuilder.SetInsertPoint(block)
            EmitResetExportFailure(cgMod, irBuilder, resetFunc, originalRoot, if (code == 4) { 3 } else { 4 },
                "reportResetFailureV1 status=" + (-code).toString() + "; original details unavailable")
        }
        irBuilder.SetInsertPoint(unknownStatus)
        EmitResetExportFailure(cgMod, irBuilder, resetFunc, originalRoot, 4,
            "reportResetFailureV1 returned a status outside its declared contract; original details unavailable")
        irBuilder.SetInsertPoint(exportUnwind)
        let secondaryPad = irBuilder.CreateLandingPad(ArenaCGType.GetLandingPadType(cgMod.GetLLVMContext()), 0u32)
        irBuilder.AddLandingPadCatchAllClause(secondaryPad)
        let _ = irBuilder.CallPostThrowExceptionIntrinsic(irBuilder.CallExceptionIntrinsicGetExceptionValue())
        EmitResetExportFailure(cgMod, irBuilder, resetFunc, originalRoot, 4,
            "reportResetFailureV1 threw before returning; original details unavailable")
    }
    CGFunction.AddZeroInitForStructWithRefField(cgMod, resetFunc)
}

private func CreatePackageInitFlagResetFunction(cgMod: CGModule): LLVMValueRef {
    let pkgInitFuncName = GetPackageInitFuncName(cgMod) ?? return LLVMNullValue()
    let funcName = ReplaceLastMangleSpecialName(pkgInitFuncName, SPECIAL_NAME_FOR_INIT_FLAG_RESET_FUNCTION)
    if (let Some(existing) <- GetNamedFunctionOpt(cgMod, funcName)) {
        return existing
    }

    let llvmContext = cgMod.GetLLVMContext().raw
    let voidType = unsafe { LLVMVoidTypeInContext(llvmContext) }
    let functionType = unsafe { LLVMFunctionType(voidType, CPointer<LLVMTypeRef>(), 0u32, 0) }
    let flagResetFunc = cgMod.GetOrInsertFunction(funcName, functionType)
    AddFnAttr(flagResetFunc, "noinline")
    cgMod.SetExceptionIntrinsicPersonality(flagResetFunc)
    AddLinkageTypeMetadata(flagResetFunc, LLVMLinkage.External, cgMod.GetCGContext().IsCGParallelEnabled())
    SetCangjieGC(flagResetFunc)

    try (irBuilder = IRBuilder2(cgMod)) {
        let entry = irBuilder.CreateEntryBasicBlock(flagResetFunc, "entry")
        unsafe { LLVMPositionBuilderAtEnd(irBuilder.GetBuilder().raw, entry) }
        CallDependentPackageGlobalResetCall(irBuilder)
        StoreFalseIfGlobalExists(cgMod, irBuilder, HAS_INVOKED_PKG_INIT_LITERAL)
        StoreFalseIfGlobalExists(cgMod, irBuilder, GV_PKG_INIT_ONCE_FLAG)
        let _ = unsafe { LLVMBuildRetVoid(irBuilder.GetBuilder().raw) }
    }
    return flagResetFunc
}

private func GetGVResetCallBack(cgMod: CGModule, callBackFuncType: LLVMTypeRef): LLVMValueRef {
    let ctx = cgMod.GetLLVMContext().raw
    let pointer = unsafe { LLVMPointerType(LLVMInt8TypeInContext(ctx), 0u32) }
    let i32 = unsafe { LLVMInt32TypeInContext(ctx) }
    let sizeTy = unsafe { LLVMIntTypeInContext(ctx, cgMod.GetPointerSize() * 8u32) }
    let params = ArrayList<LLVMTypeRef>([pointer, pointer, i32, pointer, sizeTy, pointer, sizeTy])
    let wrapper = cgMod.GetOrInsertFunction("wrapper.reset.notify.v2", BuildLLVMFunctionType(i32, params))
    if (unsafe { LLVMGetFirstBasicBlock(wrapper) }.isNull()) {
        try (irBuilder = IRBuilder2(cgMod)) {
            irBuilder.SetInsertPoint(irBuilder.CreateEntryBasicBlock(wrapper, "entry"))
            let args = ArrayList<LLVMValueRef>()
            for (i in 1u32..7u32) { args.add(unsafe { LLVMGetParam(wrapper, i) }) }
            let callback = irBuilder.CreateBitCast(unsafe { LLVMGetParam(wrapper, 0u32) },
                unsafe { LLVMPointerType(callBackFuncType, 0u32) })
            let _ = irBuilder.CreateRet(irBuilder.CreateCall(callback, callBackFuncType, args))
        }
    }
    unsafe { LLVMSetLinkage(wrapper, LLVMLinkageValue(LLVMLinkage.Private)) }
    AddFnAttr(wrapper, "noinline")
    AddFnAttr(wrapper, CJ2C_ATTR)
    return wrapper
}

private func CallDependentPackageGlobalResetCall(irBuilder: IRBuilder2): Unit {
    let decls = irBuilder.GetCGModule().GetCGContext().GetDeclarations()
    let pkg = decls.pkg
    let giFuncType = unsafe {
        LLVMFunctionType(LLVMVoidTypeInContext(irBuilder.GetLLVMContext().raw), CPointer<LLVMTypeRef>(), 0u32, 0)
    }
    let emitted = HashSet<String>()
    for ((_, depInitId) in pkg.dependentInitPackages) {
        let depInitName = decls.FunctionReference(depInitId).GetIdentifierWithoutPrefix()
        let resetName = ReplaceLastMangleSpecialName(depInitName, SPECIAL_NAME_FOR_INIT_FLAG_RESET_FUNCTION)
        if (!emitted.add(resetName)) { continue }
        let flagResetFunc = irBuilder.GetCGModule().GetOrInsertFunction(resetName, giFuncType)
        AddFnAttr(flagResetFunc, "noinline")
        let _ = irBuilder.CreateCall(flagResetFunc, giFuncType, ArrayList<LLVMValueRef>())
    }
}

private func GenerateBinarySectionInfo(cgMod: CGModule): Unit {
    if (cgMod.GetCGContext().GetCompileOptions().freestanding) { return }
    if (cgMod.GetCGContext().GetCGPkgContext().IsCGParallelEnabled()) { return }
    if (let Some(pkgInitDecl) <- cgMod.GetCGContext().GetDeclarations().GetPackageInitFunc()) {
        let moduleHandle = cgMod.GetLLVMModule().getOrThrow()
        let globalInitFuncName = pkgInitDecl.GetIdentifierWithoutPrefix()
        let pkgInit = GetNamedFunction(moduleHandle, globalInitFuncName)
        CJC_ASSERT(!pkgInit.isNull())
        unsafe { LLVMSelfhostMarkPackageInitFunctions(pkgInit) }
        for (name in [CJ_ENTRY_FUNC_NAME, "main", USER_MAIN_MANGLED_NAME]) {
            let fn = GetNamedFunction(moduleHandle, name)
            if (!fn.isNull() && unsafe { LLVMIsDeclaration(fn) } == 0 &&
                unsafe { LLVMSelfhostGlobalObjectHasEmptySection(fn) } != 0) {
                AddFnAttr(fn, "cjinit")
            }
        }
    }
}

private func StoreFalseIfGlobalExists(cgMod: CGModule, irBuilder: IRBuilder2, globalName: String): Unit {
    if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
        let global = GetNamedGlobal(moduleHandle, globalName)
        if (!global.isNull()) {
            let _ = irBuilder.CreateStore(irBuilder.GetFalse(), global)
        }
    }
}

private func GetPackageInitSiblingFunction(cgMod: CGModule, pkgInitFuncName: String,
    specialName: String): Option<LLVMValueRef> {
    return GetNamedFunctionOpt(cgMod, ReplaceLastMangleSpecialName(pkgInitFuncName, specialName))
}

private func ReplaceLastMangleSpecialName(pkgInitFuncName: String, specialName: String): String {
    let sourceSuffix = SPECIAL_NAME_FOR_INIT_FUNCTION + MANGLE_FUNC_PARAM_TYPE_PREFIX + MANGLE_VOID_TY_SUFFIX
    let targetSuffix = specialName + MANGLE_FUNC_PARAM_TYPE_PREFIX + MANGLE_VOID_TY_SUFFIX
    CJC_ASSERT(pkgInitFuncName.endsWith(sourceSuffix))
    return pkgInitFuncName[0..(pkgInitFuncName.size - sourceSuffix.size)] + targetSuffix
}

private func GetPackageInitFuncName(cgMod: CGModule): Option<String> {
    if (let Some(initFn) <- cgMod.GetCGContext().GetDeclarations().GetPackageInitFunc()) {
        return Some(GetCodeGenGlobalName(initFn))
    }
    return None
}

private func GetNamedFunctionOpt(cgMod: CGModule, name: String): Option<LLVMValueRef> {
    if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
        let function = GetNamedFunction(moduleHandle, name)
        if (!function.isNull()) {
            return Some(function)
        }
    }
    return None
}

private func GetNamedFunction(moduleHandle: LLVMModuleHandle, name: String): LLVMValueRef {
    var result = LLVMNullValue()
    try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
        result = unsafe { LLVMGetNamedFunction(moduleHandle.raw, nameCString.value) }
    }
    return result
}

private func GetNamedGlobal(moduleHandle: LLVMModuleHandle, name: String): LLVMValueRef {
    var result = LLVMNullValue()
    try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
        result = unsafe { LLVMGetNamedGlobal(moduleHandle.raw, nameCString.value) }
    }
    return result
}

private func SingleTypeList(ty: LLVMTypeRef): ArrayList<LLVMTypeRef> {
    let out = ArrayList<LLVMTypeRef>()
    out.add(ty)
    return out
}

internal func SetLLVMValueName(parent: LLVMValueRef, paramIndex: UInt32, name: String): Unit {
    let value = unsafe { LLVMGetParam(parent, paramIndex) }
    if (value.isNull()) {
        return
    }
    try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
        unsafe { LLVMSetValueName2(value, nameCString.value, UIntNative(name.size)) }
    }
}

private func BuildLLVMFunctionType(returnType: LLVMTypeRef, paramTypes: ArrayList<LLVMTypeRef>): LLVMTypeRef {
    if (paramTypes.isEmpty()) {
        return unsafe { LLVMFunctionType(returnType, CPointer<LLVMTypeRef>(), 0u32, 0) }
    }
    var result = LLVMNullType()
    try (paramPtr = LibC.malloc<LLVMTypeRef>(count: paramTypes.size).asResource()) {
        var idx: Int64 = 0
        while (idx < paramTypes.size) {
            unsafe { (paramPtr.value + idx).write(paramTypes[idx]) }
            idx++
        }
        result = unsafe { LLVMFunctionType(returnType, paramPtr.value, UInt32(paramTypes.size), 0) }
    }
    return result
}

private func GetOrInsertLLVMFunction(moduleHandle: LLVMModuleHandle, name: String, functionType: LLVMTypeRef): LLVMValueRef {
    var functionValue = LLVMNullValue()
    try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
        functionValue = unsafe { LLVMGetNamedFunction(moduleHandle.raw, nameCString.value) }
        if (functionValue.isNull()) {
            functionValue = unsafe { LLVMAddFunction(moduleHandle.raw, nameCString.value, functionType) }
        }
    }
    return functionValue
}

private func BuildVoidCall(builder: LLVMBuilderRef, functionType: LLVMTypeRef, callee: LLVMValueRef,
    args: ArrayList<LLVMValueRef>): Unit {
    try (callName = unsafe { LibC.mallocCString("") }.asResource()) {
        if (args.isEmpty()) {
            let _ = unsafe { LLVMBuildCall2(builder, functionType, callee, CPointer<LLVMValueRef>(), 0u32,
                callName.value) }
            return
        }
        try (argPtr = LibC.malloc<LLVMValueRef>(count: args.size).asResource()) {
            var idx: Int64 = 0
            while (idx < args.size) {
                unsafe { (argPtr.value + idx).write(args[idx]) }
                idx++
            }
            let _ = unsafe { LLVMBuildCall2(builder, functionType, callee, argPtr.value, UInt32(args.size),
                callName.value) }
        }
    }
}

// LLVM's native metadata printer is disabled on Wasm. Its global attributes still
// identify the data records; W4's CFileTable and wasm-ld use these segment names.
private let WASM_METADATA_ATTRIBUTES: Array<(String, String)> = [
    (GC_KLASS_ATTR, "typeinfo"), (TYPE_TEMPLATE_ATTR, "typetemplate"),
    (GC_MTABLE_ATTR, "mtable"), (GC_TI_EXT_ATTR, "type_ext"), ("CFileGCTib", "gctib"),
    (GENERIC_TYPEINFO_ATTR, "reflect_generic_ti"), ("CFileStaticGenericTI", "static_generic_ti"),
    ("InnerTypeExtensions", "innerty_eds"), ("OuterTypeExtensions", "outerty_eds"),
    (CJTYPE_NAME_ATTR, "type_fields"), (CJTI_OFFSETS_ATTR, "type_fields"),
    (CJTI_TYPE_ARGS_ATTR, "type_fields"), (CJTI_FIELDS_ATTR, "type_fields"),
    (CJTT_FIELDS_FNS_ATTR, "type_fields"), (CJTI_UPPER_BOUNDS_ATTR, "type_fields"),
    (CJED_FUNC_TABLE_ATTR, "type_fields"),
    ("CFileReflectPkgInfo", "reflect_pkginfo"),
    ("CFileReflectStr", "reflect_gv"),
    ("CFileReflect", "reflect_gv")
]

private func SetWasmMetadataSection(global: LLVMValueRef, suffix: String): Unit {
    try (section = unsafe { LibC.mallocCString("cjmetadata_" + suffix) }.asResource()) {
        unsafe { LLVMSetSection(global, section.value) }
    }
}

private func PlaceWasmMetadata(module: LLVMModuleHandle, used: ArrayList<LLVMValueRef>): Unit {
    for ((attribute, suffix) in WASM_METADATA_ATTRIBUTES) {
        try (key = unsafe { LibC.mallocCString(attribute) }.asResource()) {
            var global = unsafe { LLVMGetFirstGlobal(module.raw) }
            while (!global.isNull()) {
                if (unsafe { LLVMIsDeclaration(global) == 0 &&
                    LLVMSelfhostGlobalObjectHasEmptySection(global) != 0 &&
                    LLVMSelfhostGlobalVariableHasAttribute(global, key.value, UInt32(attribute.size)) != 0 }) {
                    SetWasmMetadataSection(global, suffix)
                    used.add(global)
                }
                global = unsafe { LLVMGetNextGlobal(global) }
            }
        }
    }
}

private func EmitStaticGenericTIsAndLLVMUsed(cgMod: CGModule): Unit {
    if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
        let usedValues = ArrayList<LLVMValueRef>()
        let options = cgMod.GetCGContext().GetCompileOptions()
        if (!options.freestanding) {
            let staticGITable = EmitStaticGenericTITable(cgMod)
            if (options.target.IsWasm()) {
                PlaceWasmMetadata(moduleHandle, usedValues)
            } else if (!staticGITable.isNull()) {
                usedValues.add(staticGITable)
            }
        }
        let llvmContext = cgMod.GetLLVMContext().raw
        let llvmUsedNames = ArrayList<String>()
        for (usedName in cgMod.GetCGContext().GetLLVMUsedVars()) {
            llvmUsedNames.add(usedName)
        }
        sort(llvmUsedNames, by: { left: String, right: String => CompareString(left, right) })
        for (usedName in llvmUsedNames) {
            var usedValue = LLVMNullValue()
            try (nameCString = unsafe { LibC.mallocCString(usedName) }.asResource()) {
                usedValue = unsafe { LLVMGetNamedGlobal(moduleHandle.raw, nameCString.value) }
                if (usedValue.isNull()) {
                    usedValue = unsafe { LLVMGetNamedFunction(moduleHandle.raw, nameCString.value) }
                }
            }
            if (!usedValue.isNull()) {
                usedValues.add(usedValue)
            }
        }
        if (usedValues.isEmpty()) {
            return
        }
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(llvmContext), 0u32) }
        let usedArrayType = unsafe { LLVMArrayType(i8PtrType, UInt32(usedValues.size)) }
        var llvmUsed = LLVMNullValue()
        try (nameCString = unsafe { LibC.mallocCString("llvm.used") }.asResource()) {
            llvmUsed = unsafe { LLVMGetNamedGlobal(moduleHandle.raw, nameCString.value) }
            if (llvmUsed.isNull()) {
                llvmUsed = unsafe { LLVMAddGlobal(moduleHandle.raw, usedArrayType, nameCString.value) }
            }
        }
        let initializerValues = ArrayList<LLVMValueRef>()
        for (value in usedValues) {
            initializerValues.add(unsafe { LLVMConstBitCast(value, i8PtrType) })
        }
        unsafe {
            LLVMSetInitializer(llvmUsed, ConstLLVMArray(i8PtrType, initializerValues))
            LLVMSetLinkage(llvmUsed, LLVMLinkageValue(LLVMLinkage.Appending))
        }
        try (sectionName = unsafe { LibC.mallocCString("llvm.metadata") }.asResource()) {
            unsafe { LLVMSetSection(llvmUsed, sectionName.value) }
        }
    }
}

internal func EmitStaticGenericTITable(cgMod: CGModule): LLVMValueRef {
    let staticGINames = cgMod.GetCGContext().GetStaticGINames()
    let typeInfoType = ArenaCGType.GetOrCreateTypeInfoType(cgMod.GetLLVMContext())
    let typeInfoPtrType = ArenaCGType.GetOrCreateTypeInfoPtrType(cgMod.GetLLVMContext())
    let values = ArrayList<LLVMValueRef>()
    let emittedNames = HashSet<String>()
    let orderedStaticGINames = ArrayList<String>()
    for (typeInfoName in staticGINames) {
        orderedStaticGINames.add(typeInfoName)
    }
    sort(orderedStaticGINames, by: { left: String, right: String => CompareString(left, right) })
    for (typeInfoName in orderedStaticGINames) {
        let staticGI = GetOrInsertCodeGenGlobal(cgMod, typeInfoName, typeInfoType)
        if (ShouldEmitStaticGI(staticGI)) {
            CJC_ASSERT(unsafe { LLVMIsDeclaration(staticGI) } == 0)
            values.add(staticGI)
            emittedNames.add(typeInfoName)
        }
    }
    for (reflectStaticGIName in cgMod.GetCGContext().GetReflectGeneratedStaticGINames()) {
        if (emittedNames.contains(reflectStaticGIName)) {
            continue
        }
        if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
            var staticGI = LLVMNullValue()
            try (nameCString = unsafe { LibC.mallocCString(reflectStaticGIName) }.asResource()) {
                staticGI = unsafe { LLVMGetNamedGlobal(moduleHandle.raw, nameCString.value) }
            }
            if (!staticGI.isNull()) {
                CJC_ASSERT(unsafe { LLVMIsDeclaration(staticGI) } == 0)
                values.add(staticGI)
                emittedNames.add(reflectStaticGIName)
            }
        }
    }
    if (values.isEmpty()) {
        return LLVMNullValue()
    }
    let sortedValues = TopologicalSortStaticGIs(cgMod, values)
    let arrayType = unsafe { LLVMArrayType(typeInfoPtrType, UInt32(values.size)) }
    let table = GetOrInsertCodeGenGlobal(cgMod, "StaticGenericTIs", arrayType)
    unsafe {
        LLVMSetInitializer(table, TypeInfoConstArray(typeInfoPtrType, sortedValues))
        LLVMSetLinkage(table, LLVMLinkageValue(LLVMLinkage.Private))
        LLVMSetGlobalConstant(table, 0)
    }
    addAttribute(table, "CFileStaticGenericTI")
    return table
}

// Reuse the static-GI instantiations for FE TypeInfo registration.
private func EmitPrespecializedTypeInfos(cgMod: CGModule): Unit {
    let options = cgMod.GetCGContext().GetCompileOptions()
    if (options.target.IsWasm()) {
        return
    }
    let typeInfoType = ArenaCGType.GetOrCreateTypeInfoType(cgMod.GetLLVMContext())
    let emittedNames = HashSet<String>()
    let orderedStaticGINames = ArrayList<String>()
    for (typeInfoName in cgMod.GetCGContext().GetStaticGINames()) {
        orderedStaticGINames.add(typeInfoName)
    }
    sort(orderedStaticGINames, by: { left: String, right: String => CompareString(left, right) })
    for (typeInfoName in orderedStaticGINames) {
        let staticGI = GetOrInsertCodeGenGlobal(cgMod, typeInfoName, typeInfoType)
        if (ShouldEmitStaticGI(staticGI)) {
            CJC_ASSERT(unsafe { LLVMIsDeclaration(staticGI) } == 0)
            EmitPrespecializedTypeInfoRecord(cgMod, typeInfoName, staticGI)
            emittedNames.add(typeInfoName)
        }
    }
    for (reflectStaticGIName in cgMod.GetCGContext().GetReflectGeneratedStaticGINames()) {
        if (emittedNames.contains(reflectStaticGIName)) {
            continue
        }
        if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
            var staticGI = LLVMNullValue()
            try (nameCString = unsafe { LibC.mallocCString(reflectStaticGIName) }.asResource()) {
                staticGI = unsafe { LLVMGetNamedGlobal(moduleHandle.raw, nameCString.value) }
            }
            if (!staticGI.isNull()) {
                CJC_ASSERT(unsafe { LLVMIsDeclaration(staticGI) } == 0)
                EmitPrespecializedTypeInfoRecord(cgMod, reflectStaticGIName, staticGI)
                emittedNames.add(reflectStaticGIName)
            }
        }
    }
}

// TYPEINFO_METADATA_V2.md C1 authorizes this cjcj-only optimization: the existing STATIC_GI
// TypeInfo initializer is already the DYN_TypeInfo binary mirror. Clone it as a separately keyed
// COMDAT so the existing static-GI table keeps its local-relative target while CFileKlass places the
// clone in the ordinary FE TypeInfo registration section.
private func EmitPrespecializedTypeInfoRecord(cgMod: CGModule, typeInfoName: String,
    typeInfo: LLVMValueRef): Unit {
    let moduleHandle = if (let Some(handle) <- cgMod.GetLLVMModule()) { handle } else { return }
    let prespecializedName = typeInfoName + ".cjcj.prespec"
    var record = LLVMNullValue()
    try (recordName = unsafe { LibC.mallocCString(prespecializedName) }.asResource()) {
        unsafe {
            record = LLVMGetNamedGlobal(moduleHandle.raw, recordName.value)
            if (record.isNull()) {
                record = LLVMAddGlobal(moduleHandle.raw, LLVMGlobalGetValueType(typeInfo), recordName.value)
            }
            LLVMSetInitializer(record, LLVMGetInitializer(typeInfo))
            LLVMSetLinkage(record, LLVMLinkageValue(LLVMLinkage.LinkOnceODR))
            LLVMSetGlobalConstant(record, 0)
            LLVMSelfhostGlobalVariableCopyAttributes(record, typeInfo)
            addAttribute(record, GC_KLASS_ATTR)
        }
        CJC_ASSERT(unsafe { LLVMGetInitializer(record) }.toUIntNative() ==
            unsafe { LLVMGetInitializer(typeInfo) }.toUIntNative())
        try (metadataCount = LibC.malloc<UIntNative>().asResource()) {
            unsafe { metadataCount.value.write(UIntNative(0)) }
            let entries = unsafe { LLVMGlobalCopyAllMetadata(typeInfo, metadataCount.value) }
            let count = unsafe { metadataCount.value.read() }
            var metadataIdx: UInt32 = 0u32
            while (metadataIdx < UInt32(count)) {
                unsafe {
                    LLVMGlobalSetMetadata(record, LLVMValueMetadataEntriesGetKind(entries, metadataIdx),
                        LLVMValueMetadataEntriesGetMetadata(entries, metadataIdx))
                }
                metadataIdx++
            }
            if (!entries.isNull()) {
                unsafe { LLVMDisposeValueMetadataEntries(entries) }
            }
        }
        AttachComdatIfSupported(record, prespecializedName, moduleHandle,
            cgMod.GetCGContext().GetCompileOptions().target)
    }
}

internal func ShouldEmitStaticGI(staticGI: LLVMValueRef): Bool {
    if (!CGFunction.HasNoUse(staticGI)) {
        return true
    }
    let linkage = unsafe { LLVMGetLinkage(staticGI) }
    return !IsLocalLinkageValue(linkage) && linkage != LLVMLinkageValue(LLVMLinkage.LinkOnceODR)
}

private func IsLocalLinkageValue(linkage: Int32): Bool {
    return linkage == LLVMLinkageValue(LLVMLinkage.Internal) || linkage == LLVMLinkageValue(LLVMLinkage.Private)
}

internal func TopologicalSortStaticGIs(cgMod: CGModule, content: ArrayList<LLVMValueRef>): ArrayList<LLVMValueRef> {
    let indices = HashMap<UIntNative, Int64>()
    for (i in 0..content.size) { indices[content[i].toUIntNative()] = i }
    let incoming = Array<ArrayList<Int64>>(content.size, { _ => ArrayList<Int64>() })
    let outgoing = Array<ArrayList<Int64>>(content.size, { _ => ArrayList<Int64>() })
    let indegrees = Array<Int64>(content.size, repeat: 0)
    for (pair in cgMod.GetCGContext().GetDependentPartialOrderOfTypes()) {
        let target = indices.get(pair.bigger.toUIntNative()) ?? continue
        if (let Some(source) <- indices.get(pair.smaller.toUIntNative())) {
            incoming[target].add(source)
        }
    }
    let queue = ArrayList<Int64>(content.size)
    let lastTarget = Array<Int64>(content.size, repeat: -1)
    for (target in 0..content.size) {
        // Visit successors in content order, the same order as initial roots.
        for (source in incoming[target]) {
            if (lastTarget[source] != target) {
                outgoing[source].add(target)
                indegrees[target]++
                lastTarget[source] = target
            }
        }
        if (indegrees[target] == 0) { queue.add(target) }
    }
    let result = ArrayList<LLVMValueRef>(content.size)
    var next = 0i64
    while (next < queue.size) {
        let current = queue[next]
        next++
        result.add(content[current])
        for (target in outgoing[current]) {
            indegrees[target]--
            if (indegrees[target] == 0) { queue.add(target) }
        }
    }
    CJC_ASSERT(result.size == content.size)
    return result
}

internal func ConstLLVMArray(elementType: LLVMTypeRef, values: ArrayList<LLVMValueRef>): LLVMValueRef {
    if (values.isEmpty()) {
        return unsafe { LLVMConstArray(elementType, CPointer<LLVMValueRef>(), 0u32) }
    }
    var result = LLVMNullValue()
    try (valuePtr = LibC.malloc<LLVMValueRef>(count: values.size).asResource()) {
        var idx: Int64 = 0
        while (idx < values.size) {
            unsafe { (valuePtr.value + idx).write(values[idx]) }
            idx++
        }
        result = unsafe { LLVMConstArray(elementType, valuePtr.value, UInt32(values.size)) }
    }
    return result
}

private func CompareString(left: String, right: String): Ordering {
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
                if (failure.isNone()) { failure = Some(e) }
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
                if (failure.isNone()) { failure = Some(e) }
            }
        }
    }
    if (let Some(e) <- failure) { throw e }
}
