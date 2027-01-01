package cjcj::option

import cjcj::utils.ConcurrencyBudget
import std.collection.*

private func containsOptimizationFlag(values: ArrayList<OptimizationFlag>, flag: OptimizationFlag): Bool {
    for (value in values) {
        if (value == flag) { return true }
    }
    return false
}

private func addOptimizationFlag(values: ArrayList<OptimizationFlag>, flag: OptimizationFlag): Unit {
    if (!containsOptimizationFlag(values, flag)) { values.add(flag) }
}

private func removeOptimizationFlag(values: ArrayList<OptimizationFlag>, flag: OptimizationFlag): Unit {
    for (index in 0..values.size where values[index] == flag) {
        values.remove(at: index)
        return
    }
}

extend GlobalOptions {
    public func SetOptimizationLevel(level: OptimizationLevel): Bool {
        optimizationLevel = level
        if (enumIndex(level) >= enumIndex(OptimizationLevel.O2)) {
            for (flag in [
                OptimizationFlag.CONST_PROPAGATION, OptimizationFlag.LETC_FOLDING, OptimizationFlag.REF_FOLDING,
                OptimizationFlag.REF_TO_LETC, OptimizationFlag.REDUNDANT_RETURNS, OptimizationFlag.REDUNDANT_FUTURE,
                OptimizationFlag.FUNC_INLINING, OptimizationFlag.DEVIRTUALIZATION, OptimizationFlag.ARRAY_LAMBDA_OPT,
                OptimizationFlag.SROA_OPT, OptimizationFlag.SWITCH_OPT, OptimizationFlag.VALUE_RANGE_ANALYSIS,
                OptimizationFlag.REDUNDANT_LOAD
            ]) {
                addOptimizationFlag(selectedCHIROpts, flag)
            }
        } else {
            selectedCHIROpts.clear()
        }
        return true
    }

    public func IsCangjieRuntimeABI(): Bool { return (runtimeABI ?? DefaultRuntimeABI()) == RuntimeABI.CANGJIE }

    // Pure-Cangjie runtime calls are the native 64-bit default on every supported
    // platform. --runtime-abi=legacy-c remains the explicit compatibility opt-out.
    public func SupportsNativeRuntimeABI(): Bool {
        let isSupportedArch = target.arch == ArchType.X86_64 || target.arch == ArchType.AARCH64 ||
            target.arch == ArchType.ARM64
        let isNativeOS = target.os == OSType.LINUX || target.os == OSType.DARWIN ||
            target.os == OSType.IOS || target.os == OSType.WINDOWS
        return isSupportedArch && isNativeOS
    }

    private func DefaultRuntimeABI(): RuntimeABI {
        if (SupportsNativeRuntimeABI()) {
            return RuntimeABI.CANGJIE
        }
        return RuntimeABI.LEGACY_C
    }

    public func IsLTOEnabled(): Bool { return ltoMod != LTOMode.NO_LTO }
    public func IsFullLTOEnabled(): Bool { return ltoMod == LTOMode.FULL_LTO }
    // Tier-3 WPD type tests are only emitted for ThinLTO; full-LTO WPD (and
    // virtual constant propagation) is deferred, and without LTO nothing can
    // resolve llvm.public.type.test. Fail closed everywhere else.
    public func ShouldEmitWPDTypeTests(): Bool {
        return (enableExperimentalWpd || enableWpd) && ltoMod == LTOMode.THIN_LTO
    }
    // VCall visibility is stronger than emitting a public type test. Keep it
    // limited to executables and staticlibs that can participate in the driver's
    // final closed-world link proof (VCallVisibilityPublic is fail-closed unless
    // the linker passes --lto-whole-program-visibility). Shared libraries and
    // dynamic-std/reflection builds remain open-world even when WPD is enabled.
    public func ShouldEmitWPDVisibilityMetadata(): Bool {
        return ShouldEmitWPDTypeTests() &&
            (outputMode == OutputMode.EXECUTABLE || outputMode == OutputMode.STATIC_LIB) &&
            (linkStaticStd ?? true) && disableReflection && !EnableSanitizer()
    }
    public func ShouldEmitStaticLibInLTO(): Bool {
        return (emitStaticLibInLTO ?? false) && outputMode == OutputMode.STATIC_LIB && IsLTOEnabled()
    }
    public func IsCompileAsExeEnabled(): Bool { return enableCompileAsExe }
    public func IsLTOPkgVisibilityEnabled(): Bool { return ltoHideAllPkgs || !ltoVisiblePkgs.isEmpty() }
    public func GetLtoVisiblePkgs(): Array<String> { return ltoVisiblePkgs.toArray() }
    public func AddLtoVisiblePkg(pkg: String): Unit { ltoVisiblePkgs.add(pkg) }
    public func SelectCHIROpt(flag: OptimizationFlag): Unit { addOptimizationFlag(selectedCHIROpts, flag) }
    public func DeselectCHIROpt(flag: OptimizationFlag): Unit { removeOptimizationFlag(selectedCHIROpts, flag) }
    public func SetPrintBCHIR(stage: PrintBCHIROption): Unit {
        printBCHIR[PrintBCHIROptionIndex(stage)] = true
    }
    public func GetOptionsBackend(): Backend { return if (backend == BackendType.CJNATIVE) { Backend.CJNATIVE } else { Backend.UNKNOWN } }
    public func EnableSanitizer(): Bool { return sanitizerType != SanitizerType.NONE }
    public func EnableAsan(): Bool { return sanitizerType == SanitizerType.ADDRESS }
    public func EnableTsan(): Bool { return sanitizerType == SanitizerType.THREAD }
    public func EnableHwAsan(): Bool { return sanitizerType == SanitizerType.HWADDRESS }
    public func IsCrossCompiling(): Bool { return !host.Equal(target) }
    public func IsCHIROptimizationLevelOverO2(): Bool {
        return !disableChirOpt && enumIndex(optimizationLevel) >= enumIndex(OptimizationLevel.O2)
    }
    public func IsOptimizationExisted(flag: OptimizationFlag): Bool {
        return !disableChirOpt && containsOptimizationFlag(selectedCHIROpts, flag)
    }
    public func IsConstEvalEnabled(): Bool { return !interpreter && !interpCHIR }
    public func IsSancovOptionEnabled(): Bool { return sancovOption.IsSancovEnabled() }
    public func IsEmitCHIREnable(): Bool { return emitCHIRPhase != CandidateEmitCHIRPhase.NA }
    public func IsCompilingCJMPSpecific(): Bool { return !commonPartChirs.isEmpty() }
    public func IsCompilingCJMP(): Bool { return IsCompilingCJMPSpecific() || outputMode == OutputMode.CHIR }
    public func CompileExecutable(): Bool {
        return outputMode == OutputMode.EXECUTABLE ||
            (outputMode == OutputMode.OBJ && compileTarget == CompileTarget.EXECUTABLE)
    }
    public func PrintBchir(stage: PrintBCHIROption): Bool {
        return printBCHIR[PrintBCHIROptionIndex(PrintBCHIROption.ALL)] ||
            printBCHIR[PrintBCHIROptionIndex(stage)]
    }
    public func NeedDumpAST(): Bool { return dumpAll || dumpAST }
    public func NeedDumpASTToFile(): Bool { return NeedDumpAST() && !dumpToScreen }
    public func NeedDumpASTToScreen(): Bool { return NeedDumpAST() && dumpToScreen }
    public func NeedDumpCHIR(): Bool { return dumpAll || dumpCHIR }
    public func NeedDumpCHIRToFile(): Bool { return NeedDumpCHIR() && !dumpToScreen }
    public func NeedDumpCHIRToScreen(): Bool { return NeedDumpCHIR() && dumpToScreen }
    public func NeedDumpIR(): Bool { return dumpAll || dumpIR }
    public func NeedDumpIRToFile(): Bool { return (NeedDumpIR() && !dumpToScreen) || codegenDebugMode }
    public func NeedDumpIRToScreen(): Bool { return NeedDumpIR() && dumpToScreen }
    public func SetFrontendMode(): Unit { frontendMode = true }
    public func GetStackTraceFormat(): String { return "--" + StackTraceFormatToSerializedString() }
    public func GetJobs(): UInt64 {
        let hardwareParallelism = GetHardwareConcurrency()
        let requestedParallelism = jobs.ToOption() ?? hardwareParallelism
        return UInt64(ConcurrencyBudget.Get().GetParallelism(
            Int64(requestedParallelism), Int64(hardwareParallelism)))
    }
}
