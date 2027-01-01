package cjcj::option

import cjcj::utils.CJC_ABORT
import cjcj::utils.Out64
import cjcj::utils.OverflowStrategy
import std.collection.*
import std.sort.*

private func vectorStrToSerializedString(values: ArrayList<String>, delimiter: String): String {
    var result = ""
    for (value in values) {
        result += value + delimiter
    }
    return result
}

extend GlobalOptions {
    public func PassedWhenKeyValueToSerializedString(): String {
        let keys = ArrayList<String>()
        for ((key, _) in passedWhenKeyValue) { keys.add(key) }
        sort(keys)
        var result = ""
        for (key in keys) { result += key + passedWhenKeyValue[key] }
        result
    }

    public func BackendTypeToSerializedString(): String {
        return match (backend) {
            case BackendType.CJNATIVE => "LL"
            case BackendType.UNKNOWN => "K"
        }
    }

    public func OptimizationLevelToSerializedString(): String {
        return match (optimizationLevel) {
            case OptimizationLevel.O0 => "O0"
            case OptimizationLevel.O1 => "O1"
            case OptimizationLevel.O2 => "O2"
            case OptimizationLevel.O3 => "O3"
            case OptimizationLevel.Os => "Os"
            case OptimizationLevel.Oz => "Oz"
        }
    }

    public func OutputModeToSerializedString(): String {
        return match (outputMode) {
            case OutputMode.EXECUTABLE => "E"
            case OutputMode.STATIC_LIB => "C"
            case OutputMode.SHARED_LIB => "S"
            case OutputMode.CHIR => "CH"
            case OutputMode.CJO => "CJO"
            case OutputMode.OBJ => CompileTargetToSerializedString()
        }
    }

    public func CompileTargetToSerializedString(): String {
        match (compileTarget) {
            case CompileTarget.EXECUTABLE => "E"
            case CompileTarget.STATIC_LIB => "C"
            case CompileTarget.SHARED_LIB => "S"
            case _ =>
                CJC_ABORT()
                ""
        }
    }

    public func StackTraceFormatToSerializedString(): String {
        let mode = match (stackTraceFmt) {
            case StackTraceFormat.ALL => "all"
            case StackTraceFormat.SIMPLE => "simple"
            case StackTraceFormat.DEFAULT => "default"
        }
        return "stack-trace-format=" + mode
    }

    public func SelectedCHIROptsToSerializedString(): String {
        let printer = Out64(v: 0u64, start: false, finish: false)
        for (flag in selectedCHIROpts) {
            let bit = 1u64 << OptimizationFlagIndex(flag)
            let _ = printer.append(bit)
        }
        return printer.toString()
    }

    public func OverflowStrategyToSerializedString(): String {
        match (overflowStrategy) {
            case OverflowStrategy.NA => "N"
            case OverflowStrategy.CHECKED => "C"
            case OverflowStrategy.WRAPPING => "W"
            case OverflowStrategy.THROWING => "T"
            case OverflowStrategy.SATURATING => "S"
            case _ =>
                CJC_ABORT()
                ""
        }
    }

    public func SanitizerTypeToSerializedString(): String {
        return match (sanitizerType) {
            case SanitizerType.NONE => "none"
            case SanitizerType.ADDRESS => "address"
            case SanitizerType.THREAD => "thread"
            case SanitizerType.HWADDRESS => "hardware address"
        }
    }

    public func SanitizerTypeToShortString(): String {
        return match (sanitizerType) {
            case SanitizerType.NONE => ""
            case SanitizerType.ADDRESS => "asan"
            case SanitizerType.THREAD => "tsan"
            case SanitizerType.HWADDRESS => "hwasan"
        }
    }

    public func LTOModeToSerializedString(): String {
        return match (ltoMod) {
            case LTOMode.FULL_LTO => "0"
            case LTOMode.THIN_LTO => "1"
            case LTOMode.NO_LTO => "2"
        }
    }

    public func ToSerialized(): Array<String> {
        let compileArgs = [
            BoolToSerializedString(enableCompileDebug),
            target.ToFullTripleString(),
            PassedWhenKeyValueToSerializedString(),
            SelectedCHIROptsToSerializedString(),
            BoolToSerializedString(compilePackage),
            BoolToSerializedString(noSubPkg),
            BoolToSerializedString(displayLineInfo),
            moduleName,
            LTOModeToSerializedString(),
            vectorStrToSerializedString(removedPathPrefix, ":"),
            BackendTypeToSerializedString(),
            BoolToSerializedString(enableMacroInLSP),
            BoolToSerializedString(enableCompileTest),
            BoolToSerializedString(implicitPrelude),
            BoolToSerializedString(chirCC),
            OptimizationLevelToSerializedString(),
            StackTraceFormatToSerializedString(),
            OutputModeToSerializedString(),
            BoolToSerializedString(enableHotReload),
            BoolToSerializedString(disableChirOpt),
            sancovOption.ToSerializedString(),
            BoolToSerializedString(chirLLVM),
            BoolToSerializedString(strictNumberMode),
            BoolToSerializedString(fastMathMode),
            BoolToSerializedString(enableCoverage),
            SanitizerTypeToSerializedString(),
            BoolToSerializedString(experimentalMode),
            OverflowStrategyToSerializedString(),
            BoolToSerializedString(interpreter),
            vectorStrToSerializedString(interpreterSearchPaths, ":"),
            vectorStrToSerializedString(interpLoadLib, ":"),
            vectorStrToSerializedString(interpreterArgs, "\\"),
            BoolToSerializedString(interpreterPrintResult),
            BoolToSerializedString(interpMainNoLinkage),
            BoolToSerializedString(disableCodeGen),
            BoolToSerializedString(enableLocalMode),
            BoolToSerializedString(enableArktsInterop),
            AggressiveParallelCompileToSerializedString(),
        ]
        let cpu = targetCPU ?? "generic"
        let features = targetFeatures ?? ""
        if (!target.IsWasm() && !adaptiveUnoptimizedAPC && !adaptiveIncrementalAPC && !disableChirMergeBlocks &&
            !enableExperimentalWpd && !enableWpd && !enableBasicBlockAddressMap &&
            pluginFingerprint.isEmpty() && cpu == "generic" && sampleProfileFile.isEmpty() &&
            features.isEmpty() && !freestanding && !IsCangjieRuntimeABI()) {
            return compileArgs
        }
        let args = ArrayList<String>(compileArgs)
        // The same APC count can be a fixed partition count or an adaptive default.
        if (adaptiveUnoptimizedAPC) { args.add("adaptive-unoptimized-apc", at: args.size - 1) }
        if (adaptiveIncrementalAPC) { args.add("adaptive-incremental-apc", at: args.size - 1) }
        if (IsCangjieRuntimeABI()) { args.add("runtime-abi=cangjie", at: args.size - 1) }
        if (!pluginFingerprint.isEmpty()) { args.add("plugins-sha256=" + pluginFingerprint) }
        if (disableChirMergeBlocks) { args.add("no-chir-merge-blocks") }
        if (enableExperimentalWpd) { args.add("experimental-wpd") }
        if (enableWpd) { args.add("fwhole-program-devirt") }
        if (enableBasicBlockAddressMap) { args.add("basic-block-address-map") }
        if (cpu != "generic") { args.add("target-cpu=" + cpu) }
        if (!sampleProfileFile.isEmpty()) { args.add("sample-profile=" + sampleProfileFile) }
        if (!features.isEmpty()) { args.add("target-features=" + features) }
        if (freestanding) { args.add("freestanding") }
        if (!target.IsWasm()) { return args.toArray() }
        for ((flag, enabled) in WasmFeatureFlags()) { args.add(flag + "=" + BoolToSerializedString(enabled)) }
        if (wasmAsync) { args.add("wasm-async=" + BoolToSerializedString(wasmAsync)) }
        if (!wasmWit.isEmpty()) { args.add("wasm-wit=" + wasmWit) }
        if (!wasmWorld.isEmpty()) { args.add("wasm-world=" + wasmWorld) }
        if (!wasmAdapter.isEmpty()) { args.add("wasm-adapter=" + wasmAdapter) }
        for (asset in wasmJsAssets) { args.add("wasm-js-asset=" + asset) }
        return args.toArray()
    }

    // The partition count decides how many modules codegen caches and which cached objects the driver refreshes.
    // A cache built with another count must not be reused: codegen would restore the cached count while the driver
    // follows the current one, and a later unchanged build links an object that was not refreshed.
    private func AggressiveParallelCompileToSerializedString(): String {
        if (let Some(count) <- aggressiveParallelCompile.ToOption()) {
            return "apc:${count}"
        }
        return "apc:unset"
    }
}
