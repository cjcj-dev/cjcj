package cjcj::driver

import std.collection.*
import cjcj::option.EffectiveTargetFeatures

public let OPTIMIZATION_LEVEL_TO_BACKEND_OPTION: Array<String> = ["-O0", "-O1", "-O2", "-O3", "-Os", "-Oz"]
public type SetFuncType = (String) -> Unit
public type ToolOptionType = (SetFuncType, DriverOptions) -> Unit

private func backendOptimizationOption(level: OptimizationLevel): String {
    return OPTIMIZATION_LEVEL_TO_BACKEND_OPTION[OptimizationLevelIndex(level)]
}

func GetEffectiveOptimizationLevel(driverOptions: DriverOptions): OptimizationLevel {
    return if (driverOptions.disableBackendOpt) { OptimizationLevel.O0 } else { driverOptions.optimizationLevel }
}

// The Cangjie pass plugin is loaded into opt or the linker, so its file type follows the host, not the target.
func GetPassPluginFileName(hostOS: OSType): String {
    let extension = if (hostOS == OSType.WINDOWS) {
        ".dll"
    } else if (hostOS == OSType.DARWIN) {
        ".dylib"
    } else {
        ".so"
    }
    return "libcjcj-llvm-passes-plugin" + extension
}

// The plugin pipeline that the linker runs after LTO symbol resolution, with the requested level.
func GetLTOPostlinkPipeline(driverOptions: DriverOptions): String {
    let isThin = driverOptions.IsLTOEnabled() && !driverOptions.IsFullLTOEnabled()
    let level = match (GetEffectiveOptimizationLevel(driverOptions)) {
        case OptimizationLevel.O0 => "O0"
        case OptimizationLevel.O1 => "O1"
        case OptimizationLevel.O2 => "O2"
        case OptimizationLevel.O3 => "O3"
        case OptimizationLevel.Os => "Os"
        case OptimizationLevel.Oz => "Oz"
    }
    return (if (isThin) { "cangjie-thinlto-postlink<" } else { "cangjie-lto-postlink<" }) + level + ">"
}

public func SetOptionStringArgs(setOptionHandler: (String) -> Unit, stringArg: String): Unit {
    for (item in SplitString(stringArg, " ")) {
        if (!item.isEmpty()) {
            setOptionHandler(item)
        }
    }
}

public func SetOptionIf(setOptionHandler: (String) -> Unit, condition: Bool, stringArg: String): Unit {
    if (condition) {
        setOptionHandler(stringArg)
    }
}

public func SetMtripleOption(setOptionHandler: (String) -> Unit, driverOptions: DriverOptions): Unit {
    let canSetMtriple = driverOptions.IsCrossCompiling() || driverOptions.target.IsMinGW()
    SetOptionIf(setOptionHandler, canSetMtriple, "--mtriple=" + driverOptions.target.GetEffectiveTripleString())
}

public func OPTSetOptimizationLevelOptions(setOptionHandler: (String) -> Unit, driverOptions: DriverOptions): Unit {
    let level = GetEffectiveOptimizationLevel(driverOptions)
    let pipeline = if (driverOptions.freestanding) {
        let base = match (level) {
            case OptimizationLevel.O0 => "module(default<O0>)"
            case OptimizationLevel.O1 => "module(default<O1>)"
            case OptimizationLevel.O2 => "module(default<O2>)"
            case OptimizationLevel.O3 => "module(default<O3>)"
            case OptimizationLevel.Os => "module(default<Os>)"
            case OptimizationLevel.Oz => "module(default<Oz>)"
        }
        if (driverOptions.target.IsWasm()) {
            "cj-wasm-lower-addrspace," + base
        } else {
            base
        }
    } else {
        match (level) {
            case OptimizationLevel.O0 | OptimizationLevel.O1 => "cangjie-o0"
            case OptimizationLevel.O2 => "cangjie-o2"
            case OptimizationLevel.O3 => "cangjie-o3"
            case OptimizationLevel.Os => "cangjie-os"
            case OptimizationLevel.Oz => "cangjie-oz"
        }
    }
    setOptionHandler(pipeline)
}

public func OPTSetNewPassManagerOptions(setOptionHandler: (String) -> Unit, driverOptions: DriverOptions): Unit {
    SetOptionIf(setOptionHandler, driverOptions.enableCoverage, "-insert-gcov-profiling")
    SetOptionIf(setOptionHandler, driverOptions.EnableAsan(), "-asan-module")
    SetOptionIf(setOptionHandler, driverOptions.EnableTsan(), "-cj-tsan")
    SetOptionIf(setOptionHandler, driverOptions.EnableHwAsan(), "-hwasan")
    SetOptionIf(setOptionHandler, !driverOptions.optPassOptions.isEmpty(), "-" + driverOptions.optPassOptions)
}

func OPTSetCodeLayoutObfuscationOptions(setOptionHandler: (String) -> Unit, driverOptions: DriverOptions): Unit {
    setOptionHandler("--obf-layout=true")
    if (let Some(value) <- driverOptions.layoutObfInputSymMappingFiles) {
        setOptionHandler("-obf-input-symbol-mapping-files=" + value)
    }
    if (let Some(value) <- driverOptions.layoutObfOutputSymMappingFile) {
        setOptionHandler("-obf-output-symbol-mapping-file=" + value)
    }
    if (let Some(value) <- driverOptions.layoutObfUserMappingFile) {
        setOptionHandler("-obf-apply-symbol-mapping=" + value)
    }
    if (let Some(value) <- driverOptions.layoutObfSymPrefix) {
        setOptionHandler("-obf-sym-prefix=" + value)
    }
    setOptionHandler("-obf-export-symbol=" + if (driverOptions.enableObfExportSyms ?? true) { "true" } else { "false" })
    setOptionHandler("-obf-line-number=" + if (driverOptions.enableObfLineNumber ?? false) { "true" } else { "false" })
    setOptionHandler("-obf-source-path=" + if (driverOptions.enableObfSourcePath ?? true) { "true" } else { "false" })
}

public func OPTSetCodeObfuscationOptions(setOptionHandler: (String) -> Unit, driverOptions: DriverOptions): Unit {
    let obfString = driverOptions.enableStringObfuscation ?? false
    let obfConst = driverOptions.enableConstObfuscation ?? false
    let obfLayout = driverOptions.enableLayoutObfuscation ?? false
    let obfFlatten = driverOptions.enableCFflattenObfuscation ?? false
    let obfBogus = driverOptions.enableCFBogusObfuscation ?? false
    var enabled = false
    if (obfString || obfConst) {
        setOptionHandler("-obf-string=" + if (obfString) { "true" } else { "false" })
        setOptionHandler("-obf-const=" + if (obfConst) { "true" } else { "false" })
        enabled = true
    }
    if (obfLayout) {
        OPTSetCodeLayoutObfuscationOptions(setOptionHandler, driverOptions)
        enabled = true
    }
    if (obfFlatten || obfBogus) {
        setOptionHandler("-control-flow-flatten=" + if (obfFlatten) { "true" } else { "false" })
        setOptionHandler("-control-flow-bogus=" + if (obfBogus) { "true" } else { "false" })
        enabled = true
    }
    if (enabled) {
        setOptionHandler("-obf-level=" + driverOptions.obfuscationLevel.toString())
        if (let Some(seed) <- driverOptions.obfuscationSeed) {
            setOptionHandler("-obf-seed=" + seed.toString())
        }
        if (let Some(config) <- driverOptions.obfuscationConfigFile) {
            setOptionHandler("-obf-config-file=" + config)
        }
    }
}

public func OPTSetLTOOptions(setOptionHandler: (String) -> Unit, driverOptions: DriverOptions): Unit {
    if (driverOptions.IsLTOEnabled()) {
        setOptionHandler("--cangjie-lto")
        setOptionHandler("--module-summary")
        setOptionHandler("--module-hash")
        setOptionHandler("--preserve-bc-uselistorder=false")
    }
    // Tier-3 WPD: CJRuntimeLowering runs in this pre-link opt step, so the type
    // tests must exist before --module-summary builds the ThinLTO summary.
    SetOptionIf(setOptionHandler, driverOptions.ShouldEmitWPDTypeTests(), "-cj-wpd-type-tests")
    SetOptionIf(setOptionHandler, driverOptions.ShouldEmitWPDTypeTests(), "-cj-wpd-interface-type-tests")
    SetOptionIf(setOptionHandler, driverOptions.ShouldEmitWPDVisibilityMetadata(), "-cj-wpd-interface-vcall-visibility")
}

public func OPTSetVerifyOptions(setOptionHandler: (String) -> Unit, driverOptions: DriverOptions): Unit {
    let _ = driverOptions
    setOptionHandler("--only-verify-out")
}

// Upstream 1d3c3833, src/Driver/ToolOptions.cpp:152-166.
public func LinksStdReflect(driverOptions: DriverOptions): Bool {
    let reflectName = "std.reflect.cjo"
    let matchDeps = { deps: HashSet<String> =>
        for (dep in deps) {
            if (FileUtil.GetFileName(dep) == reflectName) {
                return true
            }
        }
        return false
    }
    return matchDeps(driverOptions.directBuiltinDependencies) || matchDeps(driverOptions.indirectBuiltinDependencies)
}

func DisablesLTOReflection(options: DriverOptions): Bool {
    return options.IsLTOEnabled() && options.disableReflection && !LinksStdReflect(options)
}

public func OPTSetOptions(setOptionHandler: (String) -> Unit, driverOptions: DriverOptions): Unit {
    // Keep reflection metadata when the program links reflection APIs.
    SetOptionIf(setOptionHandler, DisablesLTOReflection(driverOptions), "--cj-disable-lto-reflection")
    SetOptionIf(setOptionHandler, driverOptions.EnableAsan(), "-cj-asan=true")
    SetOptionIf(setOptionHandler, driverOptions.EnableTsan(), "-cj-tsan=true")
    SetOptionIf(setOptionHandler, driverOptions.EnableTsan(), "--cj-tsan-support-for-mutexopt")
    SetOptionIf(setOptionHandler, driverOptions.EnableHwAsan(), "-cj-hwasan=true")
    SetOptionIf(setOptionHandler, driverOptions.enableFuncSections, "-function-sections")
    SetOptionIf(setOptionHandler, driverOptions.enableDataSections, "-data-sections")
    SetOptionIf(setOptionHandler, driverOptions.target.env == EnvironmentType.OHOS &&
        driverOptions.target.arch == ArchType.AARCH64, "--cj-ptrauth-backward-cfi=true")
}

public func OPTSetTripleOptions(setOptionHandler: (String) -> Unit, driverOptions: DriverOptions): Unit {
    SetMtripleOption(setOptionHandler, driverOptions)
}

// The in-process backend gives its optimizer the CPU directly, so this serves the external opt only.
public func OPTSetTargetCPUOptions(setOptionHandler: (String) -> Unit, driverOptions: DriverOptions): Unit {
    if (let Some(cpu) <- driverOptions.targetCPU) {
        // "generic" is the default of opt. Naming it would add a target-cpu attribute to every function.
        if (!cpu.isEmpty() && cpu != "generic") {
            setOptionHandler("-mcpu=" + cpu)
        }
    }
}

public func OPTSetTargetFeaturesOptions(setOptionHandler: (String) -> Unit, driverOptions: DriverOptions): Unit {
    let features = EffectiveTargetFeatures(driverOptions)
    if (!features.isEmpty()) {
        setOptionHandler("-mattr=" + features)
    }
}

public func OPTSetTransparentOptions(setOptionHandler: (String) -> Unit, driverOptions: DriverOptions): Unit {
    SetOptionStringArgs(setOptionHandler, driverOptions.optArg)
}

public func OPTSetPgoOptions(setOptionHandler: (String) -> Unit, driverOptions: DriverOptions): Unit {
    if (!driverOptions.sampleProfileFile.isEmpty()) {
        setOptionHandler("-pgo-kind=pgo-sample-use-pipeline")
        setOptionHandler("-profile-file=" + driverOptions.sampleProfileFile)
    }
    if (driverOptions.enablePgoInstrGen) {
        setOptionHandler("-pgo-kind=pgo-instr-gen-pipeline")
        if (!driverOptions.pgoProfileFile.isEmpty()) {
            setOptionHandler("-profile-file=" + driverOptions.pgoProfileFile)
        }
        setOptionHandler("-runtime-counter-relocation")
    }
    if (driverOptions.enablePgoInstrUse) {
        setOptionHandler("-pgo-kind=pgo-instr-use-pipeline")
        setOptionHandler("-profile-file=" + driverOptions.pgoProfileFile)
    }
}

public func LLCSetOptimizationLevelOptions(setOptionHandler: (String) -> Unit, driverOptions: DriverOptions): Unit {
    var level = GetEffectiveOptimizationLevel(driverOptions)
    if (level == OptimizationLevel.Os || level == OptimizationLevel.Oz) {
        level = OptimizationLevel.O2
    }
    setOptionHandler(backendOptimizationOption(level))
}

public func LLCSetOptions(setOptionHandler: (String) -> Unit, driverOptions: DriverOptions): Unit {
    // Component encoders reject legacy try/catch. Keep core-module targets unchanged.
    SetOptionIf(setOptionHandler, driverOptions.target.IsWasiComponent(), "--wasm-use-legacy-eh=false")
    // wasm32-wasi links one static module; PIC would require the dynamic-linking ABI.
    setOptionHandler(if (driverOptions.target.IsWasm()) { "--relocation-model=static" } else { "--relocation-model=pic" })
    SetOptionIf(setOptionHandler,
        driverOptions.target.os == OSType.IOS && driverOptions.target.arch == ArchType.AARCH64,
        "--code-model=large")
    if (driverOptions.target.arch == ArchType.ARM32 && driverOptions.optimizationLevel == OptimizationLevel.O2) {
        setOptionHandler("--frame-pointer=all")
    } else {
        setOptionHandler("--frame-pointer=non-leaf")
    }
    setOptionHandler(driverOptions.GetStackTraceFormat())
    SetOptionIf(setOptionHandler, driverOptions.fastMathMode, "-fp-contract=fast")
    SetOptionIf(setOptionHandler, driverOptions.enableFuncSections, "-function-sections")
    SetOptionIf(setOptionHandler, driverOptions.enableDataSections, "-data-sections")
    // Non-LTO emits .llvm_bb_addr_map via llc; LTO uses ld.lld --lto-basic-block-address-map.
    SetOptionIf(setOptionHandler, driverOptions.enableBasicBlockAddressMap && !driverOptions.IsLTOEnabled(),
        "-basic-block-address-map")
    let effectiveOpt = GetEffectiveOptimizationLevel(driverOptions)
    // Match the in-process backend (cjc_llvm_backend.cpp): emit .llvm_addrsig
    // on optimized hosted ELF objects so ld.lld --icf=safe can fold identical
    // functions while preserving function-pointer identity semantics.
    let optimizedCodeGen = effectiveOpt == OptimizationLevel.O2 || effectiveOpt == OptimizationLevel.O3 ||
        effectiveOpt == OptimizationLevel.Os || effectiveOpt == OptimizationLevel.Oz
    SetOptionIf(setOptionHandler,
        optimizedCodeGen && !driverOptions.freestanding && driverOptions.target.os == OSType.LINUX,
        "--addrsig")
    // Match the in-process backend (cjc_llvm_backend.cpp): enable EXT-TSP
    // intra-function block placement at -O2/-O3 for external llc and LTO.
    SetOptionIf(setOptionHandler, effectiveOpt == OptimizationLevel.O2 || effectiveOpt == OptimizationLevel.O3,
        "-enable-ext-tsp-block-placement=true")
    let features = EffectiveTargetFeatures(driverOptions)
    if (!features.isEmpty()) {
        setOptionHandler("-mattr=" + features)
    }
    SetOptionIf(setOptionHandler,
        driverOptions.target.os == OSType.DARWIN || driverOptions.target.os == OSType.IOS ||
        driverOptions.target.env == EnvironmentType.OHOS || driverOptions.target.env == EnvironmentType.ANDROID,
        "--cj-stack-grow=false")
    if (let Some(cpu) <- driverOptions.targetCPU) {
        if (!cpu.isEmpty()) {
            setOptionHandler("-mcpu=" + cpu)
        }
    }
    SetOptionIf(setOptionHandler, GetEffectiveOptimizationLevel(driverOptions) == OptimizationLevel.O2,
        "--cj-safepoint-outline=false")
    // The coloured-reference ABI is unconditional in the pinned cjcj LLVM: the read barrier always
    // tests g_cjLoadBadMask and scalar heap ref writes always colour-test and paint. There is no
    // flag to pass here -- a switch that could turn either off would let this driver emit code for
    // a runtime we do not target, and the failure would be silent.
}

public func LLCSetTripleOptions(setOptionHandler: (String) -> Unit, driverOptions: DriverOptions): Unit {
    SetMtripleOption(setOptionHandler, driverOptions)
}

public func LLCSetTransparentOptions(setOptionHandler: (String) -> Unit, driverOptions: DriverOptions): Unit {
    SetOptionStringArgs(setOptionHandler, driverOptions.llcArg)
}

public func LLDSetLTOOptimizationLevelOptions(setOptionHandler: (String) -> Unit, driverOptions: DriverOptions): Unit {
    let level = GetEffectiveOptimizationLevel(driverOptions)
    if (level == OptimizationLevel.O3) { setOptionHandler("--lto-O3") }
    else if (level == OptimizationLevel.Os || level == OptimizationLevel.Oz || level == OptimizationLevel.O2) { setOptionHandler("--lto-O2") }
    else if (level == OptimizationLevel.O1) { setOptionHandler("--lto-O1") }
    else { setOptionHandler("--lto-O0") }
}

public func LLDSetLTOOptions(setOptionHandler: (String) -> Unit, driverOptions: DriverOptions): Unit {
    if (driverOptions.IsFullLTOEnabled()) {
        setOptionHandler("--mllvm")
        setOptionHandler("--cangjie-full-lto")
    } else if (!driverOptions.enableBasicBlockAddressMap) {
        // LLD's ThinLTO cache key omits BBAddrMap, so sharing the default cache
        // directory across builds with/without --lto-basic-block-address-map
        // would silently reuse objects missing .llvm_bb_addr_map.
        let normalizedPath = FileUtil.NormalizePath(driverOptions.compilationCachedPath)
        if (let Some(absolutePath) <- FileUtil.GetAbsPath(normalizedPath)) {
            setOptionHandler("--thinlto-cache-dir=" + FileUtil.TransferEscapeBacktick(absolutePath))
        }
    }
    setOptionHandler("--mllvm")
    setOptionHandler("--cj-lto-opt")
    if (!driverOptions.sampleProfileFile.isEmpty()) {
        setOptionHandler("--lto-sample-profile=" + driverOptions.sampleProfileFile)
    }
    setOptionHandler("--allow-multiple-definition")
    // C++: src/Driver/ToolOptions.cpp:309-320
    // Linux dylib LTO and iOS native LTO staticlib both need --visible-pkgs.
    let shouldSetVisiblePkgs = (driverOptions.outputMode == OutputMode.SHARED_LIB &&
            driverOptions.target.os == OSType.LINUX) ||
        (driverOptions.outputMode == OutputMode.STATIC_LIB &&
            driverOptions.target.os == OSType.IOS &&
            driverOptions.ShouldEmitStaticLibInLTO())
    if (shouldSetVisiblePkgs) {
        let visible = driverOptions.GetLtoVisiblePkgs()
        if (visible.size > 0) {
            let list = ArrayList<String>()
            for (item in visible) { list.add(item) }
            setOptionHandler("--visible-pkgs=" + JoinStrings(list, ","))
        } else if (driverOptions.ltoHideAllPkgs || driverOptions.IsCompileAsExeEnabled()) {
            setOptionHandler("--visible-pkgs=")
        }
    }
}

public func LLDSetPgoOptions(setOptionHandler: (String) -> Unit, driverOptions: DriverOptions): Unit {
    if (driverOptions.enablePgoInstrGen) {
        setOptionHandler("-cj-pgo-kind=pgo-instr-gen-pipeline")
        if (!driverOptions.pgoProfileFile.isEmpty()) {
            setOptionHandler("-cj-profile-file=" + driverOptions.pgoProfileFile)
        }
    }
    if (driverOptions.enablePgoInstrUse) {
        setOptionHandler("-cj-pgo-kind=pgo-instr-use-pipeline")
        setOptionHandler("-cj-profile-file=" + driverOptions.pgoProfileFile)
    }
}

public func SetOptions(setOptionHandler: SetFuncType, driverOptions: DriverOptions, typeFunc: ToolOptionType): Unit {
    typeFunc(setOptionHandler, driverOptions)
}

public func SetOptions(setOptionHandler: SetFuncType, driverOptions: DriverOptions,
    typeFuncs: ArrayList<ToolOptionType>): Unit {
    for (typefunc in typeFuncs) {
        typefunc(setOptionHandler, driverOptions)
    }
}
