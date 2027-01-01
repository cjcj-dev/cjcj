package cjcj::option

import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::utils.Semaphore as UtilsSemaphore
import std.collection.*

private let CHIR_EXTENSION: String = "chir"

private func ltoUnsupportedOSName(target: TripleInfo): String {
    match (target.GetOSFamily()) {
        case OSType.IOS => "iOS"
        case OSType.DARWIN => "Darwin"
        case OSType.WINDOWS => "Windows"
        case _ => target.OSToString()
    }
}

extend GlobalOptions {
    func WasmFeatureFlags(): Array<(String, Bool)> {
        return [("wasm-threads", wasmThreads), ("wasm-tail-call", wasmTailCall),
            ("wasm-relaxed-simd", wasmRelaxedSimd), ("wasm-jspi", wasmJspi),
            ("wasm-stack-switching", wasmStackSwitching), ("wasm-wide-arithmetic", wasmWideArithmetic),
            ("wasm-fp16", wasmFp16)]
    }

    func ApplyPostActions(): Bool {
        CheckWasmOptions() && ConfigureCompilation() && CheckSanitizerOptions() &&
            ReprocessObfuseOption() && CheckLTOOptions() && FinalizeOptions()
    }

    private func CheckWasmOptions(): Bool {
        if (target.os == OSType.WASIP3) {
            wasmAsync = true
            if (wasmThreads) {
                Errorln("wasm32-wasip3 does not support --wasm-threads.")
                return false
            }
        } else if (wasmAsync) {
            Errorln("--wasm-async is only supported for wasm32-wasip3.")
            return false
        }
        if (!target.IsWasm()) {
            for ((flag, enabled) in WasmFeatureFlags() where enabled) {
                Errorln("Option '--" + flag + "' requires a Wasm target.")
                return false
            }
        }
        if (target.os == OSType.WASIP2 && wasmThreads) {
            Errorln("WASI 0.2 components do not support --wasm-threads.")
            return false
        }
        if (!wasmWit.isEmpty() || !wasmWorld.isEmpty() || !wasmAdapter.isEmpty()) {
            if (!target.IsWasiComponent() ||
                (outputMode != OutputMode.EXECUTABLE && outputMode != OutputMode.SHARED_LIB)) {
                Errorln("--wasm-wit, --wasm-world and --wasm-adapter require a wasm32-wasip2 or wasm32-wasip3 executable or dylib.")
                return false
            }
            if (!wasmWorld.isEmpty() && wasmWit.isEmpty()) {
                Errorln("--wasm-world requires --wasm-wit.")
                return false
            }
        }
        if (!wasmJsAssets.isEmpty() && target.os != OSType.JS) {
            Errorln("Option '--wasm-js-asset' requires the wasm32-js target.")
            return false
        }
        true
    }

    private func ConfigureCompilation(): Bool {
        if (enableLocalMode && (backend != BackendType.CJNATIVE || interpreter ||
            enIncrementalCompilation || compileCjd || !commonPartChirs.isEmpty() ||
            IsEmitCHIREnable())) {
            Errorln("local mode requires CJNATIVE source compilation without interpreter, incremental compilation, declaration files, common-part CHIR, or CHIR emission")
            return false
        }
        if (enableLocalMode && !SupportsLocalModeLowering() && (passedWhenKeyValue.get("local_mode_api") ?? "off") == "on") {
            Errorln("local mode lowering is not supported on WebAssembly targets")
            return false
        }
        if (outputMode == OutputMode.CJO && (backend != BackendType.CJNATIVE || enIncrementalCompilation ||
            !inputObjs.isEmpty() || compileMacroPackage || compileCjd || IsEmitCHIREnable() ||
            !commonPartCjos.isEmpty() || !commonPartChirs.isEmpty() || (!output.isEmpty() && !IsDir(output)))) {
            Errorln("CJO interface output requires a CJNATIVE source package and a directory output")
            return false
        }
        chirLLVM = backend == BackendType.CJNATIVE
        chirCC = chirCC || chirLLVM || interpreter
        if (!runtimeConfigs.isEmpty() && outputMode != OutputMode.EXECUTABLE) {
            Errorln("Option '--runtime-config' is only supported for executable output.")
            return false
        }
        if (outputMode == OutputMode.OBJ && compileTarget == CompileTarget.DEFAULT) {
            compileTarget = CompileTarget.EXECUTABLE
        }
        // Default to per-function sections and link-time section GC on Linux ELF and Windows COFF
        // (preserving explicit user overrides, and skipping coverage/hot-reload/PGO-gen/sanitizers/sancov;
        // -g builds retain unreferenced functions unless --gc-sections is requested).
        // Per-data sections default on Linux ELF only: Windows COFF has no KEEP(*(.cjmetadata.*)) linker
        // script and -data-sections turns CJMetadata globals into discardable COMDATs under --gc-sections.
        // Mach-O defaults remain off until Cjstart.S marks __CJMETAHEADER,__cjmetaheader with no_dead_strip.
        if (backend == BackendType.CJNATIVE &&
            (target.os == OSType.LINUX || target.os == OSType.WINDOWS) &&
            !enableCoverage && !enableHotReload && !enablePgoInstrGen &&
            !EnableSanitizer() && !IsSancovOptionEnabled()) {
            if (!argList.IsSpecified(ID.FUNC_SECTIONS) && !argList.IsSpecified(ID.NO_FUNC_SECTIONS)) {
                enableFuncSections = true
            }
            if (target.os == OSType.LINUX &&
                !argList.IsSpecified(ID.DATA_SECTIONS) && !argList.IsSpecified(ID.NO_DATA_SECTIONS)) {
                enableDataSections = true
            }
            if (!argList.IsSpecified(ID.GC_SECTIONS) && !argList.IsSpecified(ID.NO_GC_SECTIONS) &&
                !enableCompileDebug) {
                enableGcSections = true
            }
        }
        if (!SetupConditionalCompilationCfg(this)) { return false }
        if (!ReprocessOutputs()) { return false }
        if (!ReprocessInputs()) { return false }
        if (target.IsMacOS() || target.IsArm32() || target.IsWasm()) { disableReflection = true }
        if (freestanding) {
            implicitPrelude = false
            disableReflection = true
        }
        if (compileMacroPackage && enableOutputType) {
            Errorln("using both '--compile-macro' and '--output-type' is not allowed.")
            return false
        }
        if (compileMacroPackage && !output.isEmpty() && !IsDir(output)) {
            Errorln("Cannot support specify output file name with '--compile-macro' option.")
            return false
        }
        if (enableCoverage) {
            if (optimizationLevel != OptimizationLevel.O0) {
                Warningln("'--coverage' should be used without optimizations.")
                let _ = SetOptimizationLevel(OptimizationLevel.O0)
            }
            if (!removedPathPrefix.isEmpty()) {
                Warningln("'--coverage' should be used without option '--trimpath'.")
                removedPathPrefix.clear()
            }
        }
        if (scanDepPkg) {
            if (compilePackage) {
                if (!inputCjoFile.isEmpty()) {
                    emitOptionDiag(
                        BasicDiagKindRefactor.driver_not_accept_cjo_inputs_when,
                        "'-p' or '--package'"
                    )
                    return false
                }
                if (packagePaths.isEmpty()) {
                    emitOptionDiag(BasicDiagKindRefactor.driver_require_package_directory_scan_dependency)
                    return false
                }
            } else if (inputCjoFile.isEmpty()) {
                emitOptionDiag(BasicDiagKindRefactor.driver_source_cjo_empty)
                return false
            }
        }
        true
    }

    private func CheckSanitizerOptions(): Bool {
        if (!EnableSanitizer()) { return true }
        let runtimeDirPath = JoinPath(cangjieHome, "runtime")
        let libraryDirPath = JoinPath(JoinPath(runtimeDirPath, "lib"), GetCangjieLibTargetPathName())
        let sanitizerPath = JoinPath(libraryDirPath, SanitizerTypeToShortString())
        let runtimePath = JoinPath(sanitizerPath, "libcangjie-runtime" + GetSharedLibraryExtension(target.os))
        if (!FileExist(runtimePath)) {
            Errorln(SanitizerTypeToSerializedString() + " sanitizer feature is not supported.")
            return false
        }
        if (IsLTOEnabled()) {
            Errorln("Option '--sanitize' and '--lto' cannot be enabled together.")
            return false
        }
        if (discardEhFrame) {
            Errorln("Option '--sanitize' and '--discard-eh-frame' cannot be enabled together.")
            return false
        }
        if (compileMacroPackage) {
            Errorln("Option '--sanitize' and '--compile-macro' cannot be enabled together.")
            return false
        }
        if (EnableAsan() && target.GetOSFamily() != OSType.LINUX) {
            Errorln("Address Sanitizer is only supported on Linux")
            return false
        }
        if (EnableHwAsan() && target.GetOSFamily() != OSType.LINUX) {
            Errorln("Hardware-Assisted Address Sanitizer is only supported on Linux")
            return false
        }
        if (EnableHwAsan() && target.arch != ArchType.AARCH64) {
            Errorln("Cangjie Hardware-Assisted Address Sanitizer is only supported on Linux AArch64; x86_64 page-alias runtime support is not available")
            return false
        }
        if (EnableTsan() && target.GetOSFamily() != OSType.LINUX) {
            Errorln("Thread Sanitizer is only supported on Linux")
            return false
        }
        true
    }

    private func CheckLTOOptions(): Bool {
        if (IsLTOEnabled()) {
            if (target.GetOSFamily() == OSType.DARWIN || target.GetOSFamily() == OSType.WINDOWS) {
                emitOptionDiag(BasicDiagKindRefactor.driver_target_lto_unsupported, ltoUnsupportedOSName(target))
                return false
            }
            if (!experimentalMode && target.os == OSType.IOS) {
                Errorln("LTO on iOS is an experimental feature, use '--experimental' to enable it.")
                return false
            }
            if (target.os == OSType.IOS && IsObfuscationEnabled()) {
                Errorln("Obfuscation is not supported when LTO is enabled on iOS.")
                return false
            }
            if (outputMode == OutputMode.OBJ) {
                Errorln("--output-type=obj is not allowed in LTO mode")
                return false
            }
            if (outputMode == OutputMode.STATIC_LIB && !bcInputFiles.isEmpty() && !ShouldEmitStaticLibInLTO()) {
                Errorln("The input file cannot be bc files When generating a static library in LTO mode.")
                return false
            }
            if (optimizationLevel == OptimizationLevel.Os || optimizationLevel == OptimizationLevel.Oz) {
                Errorln("-Os and -Oz optimize options are not supported in LTO mode.")
                return false
            }
        }
        if (enableExperimentalWpd && ltoMod != LTOMode.THIN_LTO) {
            Errorln("Option '--experimental-wpd' requires '--lto=thin'.")
            return false
        }
        if (enableWpd && ltoMod != LTOMode.THIN_LTO) {
            Errorln("Option '--fwhole-program-devirt' requires '--lto=thin'.")
            return false
        }
        if (IsCompileAsExeEnabled()) {
            if (!IsLTOEnabled()) {
                emitOptionDiag(BasicDiagKindRefactor.driver_invalid_compile_as_exe)
                return false
            }
            if (target.GetOSFamily() == OSType.WINDOWS || target.GetOSFamily() == OSType.DARWIN ||
                target.GetOSFamily() == OSType.IOS) {
                emitOptionDiag(BasicDiagKindRefactor.driver_invalid_compile_as_exe_platform)
                return false
            }
        }
        if (IsLTOPkgVisibilityEnabled()) {
            if (!IsLTOEnabled()) {
                emitOptionDiag(BasicDiagKindRefactor.driver_invalid_visible_pkgs)
                return false
            }
            if (!ltoVisiblePkgs.isEmpty() && IsCompileAsExeEnabled()) {
                emitOptionDiag(BasicDiagKindRefactor.driver_invalid_visible_pkgs_conflict)
                return false
            }
            // Option.cpp:644-649. Any iOS output mode, or Linux dylib. Other configs warn only.
            let isValid = target.os == OSType.IOS ||
                (target.os == OSType.LINUX && outputMode == OutputMode.SHARED_LIB)
            if (!isValid) {
                emitOptionDiag(BasicDiagKindRefactor.driver_ineffective_option, "--lto-keep-pkg-visibility")
            }
        }
        CheckLTOStaticLibFormatOptions()
    }

    private func FinalizeOptions(): Bool {
        if (!sampleProfileFile.isEmpty()) {
            if (enablePgoInstrGen || enablePgoInstrUse) {
                Errorln("--fprofile-sample-use conflicts with instrumentation PGO.")
                return false
            }
            if (target.IsWasm() || (!displayLineInfo && !enableCompileDebug)) {
                Errorln("--fprofile-sample-use requires a native target with source line information.")
                return false
            }
            if (!FileExist(sampleProfileFile)) {
                emitOptionDiag(BasicDiagKindRefactor.no_such_file_or_directory, sampleProfileFile)
                return false
            }
        }
        if (enablePgoInstrGen && enablePgoInstrUse) {
            emitOptionDiag(BasicDiagKindRefactor.driver_pgo_both_gen_and_use)
            return false
        }
        if (enablePgoInstrGen && target.IsWasm()) {
            Errorln("PGO instrumentation generation is not supported for wasm32 targets because the Wasm profile runtime is unavailable.")
            return false
        }
        if (enablePgoInstrGen && target.env == EnvironmentType.OHOS && pgoProfileFile.isEmpty()) {
            emitOptionDiag(BasicDiagKindRefactor.driver_ohos_pgo_gen_without_file)
            return false
        }
        if (enablePgoInstrUse) {
            if (!FileExist(pgoProfileFile)) {
                emitOptionDiag(BasicDiagKindRefactor.no_such_file_or_directory, pgoProfileFile)
                return false
            }
            if (GetFileExtension(pgoProfileFile) != "profdata") {
                emitOptionDiag(BasicDiagKindRefactor.driver_pgo_invalid_profile_extension, pgoProfileFile)
                return false
            }
        }
        if (outputMode != OutputMode.OBJ && compileTarget != CompileTarget.DEFAULT) {
            compileTarget = CompileTarget.DEFAULT
            emitOptionDiag(BasicDiagKindRefactor.driver_invalid_compile_target)
        }
        if (srcFiles.isEmpty() && (outputMode == OutputMode.OBJ || outputMode == OutputMode.CHIR) && !compilePackage) {
            emitOptionDiag(BasicDiagKindRefactor.driver_source_file_empty)
            return false
        }
        var cjmpOk = true
        for (commonCjo in commonPartCjos) {
            if (GetFileExtension(commonCjo) != CJO_EXTENSION) {
                emitOptionDiag(
                    BasicDiagKindRefactor.driver_warning_unexpected_file_extension,
                    CJO_EXTENSION,
                    commonCjo,
                    commonCjo,
                    ARGUMENT_IGNORED_SUFFIX
                )
                cjmpOk = false
            }
        }
        for (commonChir in commonPartChirs) {
            if (GetFileExtension(commonChir) != CHIR_EXTENSION) {
                emitOptionDiag(
                    BasicDiagKindRefactor.driver_warning_unexpected_file_extension,
                    CHIR_EXTENSION,
                    commonChir,
                    commonChir,
                    ARGUMENT_IGNORED_SUFFIX
                )
                cjmpOk = false
            }
        }
        if (commonPartCjos.size != commonPartChirs.size) {
            emitOptionDiag(BasicDiagKindRefactor.driver_require_common_chir_for_each_common_cjo)
            cjmpOk = false
        }
        if (!cjmpOk) { return false }
        if (aggressiveParallelCompileSplitNum.hasValue &&
            (aggressiveParallelCompile.hasValue || aggressiveParallelCompileWithoutArg)) {
            Errorln("'--apc-split-num' cannot be used together with '--apc'.")
            return false
        }
        if (!jobs.hasValue) { jobs = MaybeUInt64(GetHardwareConcurrency()) }
        RefactAggressiveParallelCompileOption(jobs.value)
        if (target.env == EnvironmentType.OHOS) {
            if (linkStaticStd ?? false) {
                emitOptionDiag(BasicDiagKindRefactor.driver_static_std_for_ohos)
            }
            linkStaticStd = Some(false)
        }
        return true
    }

    private func RefactAggressiveParallelCompileOption(jobCount: UInt64): Unit {
        adaptiveOptimizedAPC = false
        adaptiveUnoptimizedAPC = false
        adaptiveIncrementalAPC = false
        limitDefaultAPCForSmallPackages = false
        let isAppleTarget = target.os == OSType.DARWIN || target.os == OSType.IOS
        let needsUnsupportedObjPartialLink = outputMode == OutputMode.OBJ &&
            (target.os == OSType.WINDOWS || target.IsWasm() || (isAppleTarget && host.os != OSType.DARWIN))
        if (needsUnsupportedObjPartialLink) {
            if ((aggressiveParallelCompile.ToOption() ?? 0u64) > 1u64 || aggressiveParallelCompileWithoutArg) {
                Warningln("'--apc' is not supported for '--output-type=obj' when targeting " + target.OSToString() + ".")
            }
            if ((aggressiveParallelCompileSplitNum.ToOption() ?? 0u64) > 1u64) {
                Warningln("'--apc-split-num' is not supported for '--output-type=obj' when targeting " +
                    target.OSToString() + ".")
            }
            aggressiveParallelCompile = MaybeUInt64(1u64)
            return
        }
        if (IsObfuscationEnabled() || IsLTOEnabled() || enableCoverage) {
            aggressiveParallelCompile = MaybeUInt64(1u64)
            return
        }
        if (frontendMode && !IsDir(output)) {
            if ((aggressiveParallelCompile.ToOption() ?? 0u64) > 1u64 || aggressiveParallelCompileWithoutArg) {
                Warningln("'--apc' is not supported for a frontend output file.")
            }
            aggressiveParallelCompile = MaybeUInt64(1u64)
            return
        }
        if (let Some(count) <- aggressiveParallelCompile.ToOption()) {
            UtilsSemaphore.Get().SetCount(Int64(count + 2u64))
            return
        }
        if (aggressiveParallelCompileWithoutArg) {
            aggressiveParallelCompile = jobs
            UtilsSemaphore.Get().SetCount(Int64(jobCount + 2u64))
        } else if (aggressiveParallelCompileSplitNum.hasValue) {
            aggressiveParallelCompile = aggressiveParallelCompileSplitNum
            UtilsSemaphore.Get().SetCount(Int64(jobCount + 2u64))
        } else if (target.IsWasm() && wasmThreads) {
            // The bundled wasm-ld cannot resolve external TLS in a relocatable link.
            aggressiveParallelCompile = MaybeUInt64(1u64)
        } else if (enumIndex(optimizationLevel) >= enumIndex(OptimizationLevel.O2)) {
            // Keep option normalization compatible with single-partition defaults while allowing
            // CHIRSplitter to adaptively partition packages in non-incremental native -O2+ builds.
            aggressiveParallelCompile = MaybeUInt64(1u64)
            if (!enIncrementalCompilation && !target.IsWasm()) {
                adaptiveOptimizedAPC = true
                if (jobCount > 1u64) {
                    UtilsSemaphore.Get().SetCount(Int64(jobCount + 2u64))
                }
            } else if (enIncrementalCompilation && backend == BackendType.CJNATIVE && !target.IsWasm() && !compileCjd &&
                !(isAppleTarget && outputMode == OutputMode.OBJ)) {
                // One partition would make every edit re-optimize the whole package. Mach-O objects
                // stay whole because their partial link is not reliable.
                aggressiveParallelCompile = MaybeUInt64(INCREMENTAL_MICRO_CGU_LIMIT)
                adaptiveIncrementalAPC = true
                UtilsSemaphore.Get().SetCount(Int64(jobCount + 2u64))
            }
        } else {
            aggressiveParallelCompile = MaybeUInt64(4u64)
            let canAdaptLowOpt = backend == BackendType.CJNATIVE && !target.IsWasm() &&
                !enIncrementalCompilation && !frontendMode && !compileCjd
            adaptiveUnoptimizedAPC = canAdaptLowOpt
            // Small single-file builds can use the in-process backend when codegen emits one module.
            limitDefaultAPCForSmallPackages = canAdaptLowOpt && !compilePackage && srcFiles.size == 1
            UtilsSemaphore.Get().SetCount(Int64(jobCount + 2u64))
        }
    }

    private func CheckLTOStaticLibFormatOptions(): Bool {
        if (let None <- emitStaticLibInLTO) {
            return true
        }
        if (!IsLTOEnabled()) {
            Errorln("Option '--lto-staticlib-format' only takes effect when lto mode is enabled.")
            return false
        }
        if (outputMode != OutputMode.STATIC_LIB) {
            Errorln("Option '--lto-staticlib-format' requires '--output-type=staticlib'.")
            return false
        }
        if (target.os != OSType.IOS) {
            Errorln("Option '--lto-staticlib-format' is only supported on iOS platforms.")
            return false
        }
        return true
    }
}
