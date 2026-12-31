package cjcj::option

import cjcj::basic.DEFAULT_POSITION as BasicDefaultPosition
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.WarnGroup as BasicWarnGroup
import cjcj::basic.WarnGroupIndex as BasicWarnGroupIndex
import cjcj::basic.WarningOptionMgr as BasicWarningOptionMgr
import cjcj::basic.applyLocaleOption
import cjcj::basic.tr
import cjcj::utils.FileUtil
import cjcj::utils.NFC as UtilsNFC
import cjcj::utils.Stoi as UtilsStoi
import cjcj::utils.Stod as UtilsStod
import cjcj::utils.StrToLower as UtilsStrToLower
import cjcj::utils.StringToOverflowStrategy
import cjcj::utils.TryParseInt as UtilsTryParseInt
import cjcj::utils.ValidOverflowStrategy
import std.collection.*
import std.convert.*

public class ActionResult {
    public let handled: Bool
    public let success: Bool
    public let skipParsing: Bool
    public init(handled: Bool, success: Bool, skipParsing!: Bool = false) {
        this.handled = handled
        this.success = success
        this.skipParsing = skipParsing
    }
}

private func handled(success!: Bool = true): ActionResult { return ActionResult(true, success) }
private func missing(): ActionResult { return ActionResult(false, true) }

private func emitDiag(kind: BasicDiagKindRefactor, diag!: ?BasicDiagnosticEngine = None): Unit {
    (diag ?? BasicDiagnosticEngine()).DiagnoseRefactor(kind, BasicDefaultPosition).Emit()
}

private func emitDiag(kind: BasicDiagKindRefactor, arg: String): Unit {
    let diag = BasicDiagnosticEngine()
    diag.DiagnoseRefactor(kind, BasicDefaultPosition, arguments: [arg]).Emit()
}

public func ParsePreAction(opts: GlobalOptions, arg: OptionArgInstance): ActionResult {
    let id = arg.info.GetID()
    if (id == ID.VERBOSE) {
        opts.enableVerbose = true
        return ActionResult(true, true)
    }
    if (id == ID.VERSION) {
        opts.printVersionOnly = true
        return ActionResult(true, true, skipParsing: true)
    }
    if (id == ID.HELP) {
        opts.showUsage = true
        return ActionResult(true, true, skipParsing: true)
    }
    if (id == ID.LANG) {
        if (!applyLocaleOption(arg.value)) {
            Errorln(tr("invalid --lang value: '" + arg.value + "'.", "--lang 值无效：'" + arg.value + "'。"))
            return ActionResult(true, false)
        }
        return ActionResult(true, true)
    }
    if (id == ID.EXPERIMENTAL) {
        opts.experimentalMode = true
        return ActionResult(true, true)
    }
    if (id == ID.BACKEND_MODE) {
        if (arg.value == "llvm") {
            opts.backend = BackendType.CJNATIVE
            return ActionResult(true, true)
        }
        return ActionResult(true, false)
    }
    return missing()
}

public func ParseAction(opts: GlobalOptions, arg: OptionArgInstance): ActionResult {
    let id = arg.info.GetID()
    if (id == ID.OUTPUT_FILE) {
        if (arg.value.isEmpty()) {
            Errorln(tr("'" + arg.name + "' requires a non-empty value.", "'" + arg.name + "' 需要非空值。"))
            return handled(success: false)
        }
        opts.output = arg.value
        return handled()
    }
    if (id == ID.OUTPUT_DIR) {
        if (!IsDir(arg.value)) {
            emitDiag(BasicDiagKindRefactor.no_such_directory, arg.value)
            return handled(success: false)
        }
        opts.outputDir = MaybeString(arg.value)
        return handled()
    }
    if (id == ID.OUTPUT_JAVA_GEN_DIR) { opts.outputJavaGenDir = MaybeString(arg.value); return handled() }
    if (id == ID.OUTPUT_OBJC_GEN_DIR) { opts.outputObjCGenDir = arg.value; return handled() }
    if (id == ID.MODULE_NAME) { emitDiag(BasicDiagKindRefactor.driver_useless_option, arg.name); return handled() }
    if (id == ID.PACKAGE_COMPILE) { opts.compilePackage = true; return handled() }
    if (id == ID.IMPORT_PATH) {
        if (let Some(path) <- opts.CheckedDirectoryPath(arg.value)) { opts.importPaths.add(path) }
        return handled()
    }
    if (id == ID.PLUGIN_OPTION) {
        let raw = arg.value
        let colon = raw.indexOf(":") ?? -1
        let equals = raw.indexOf("=") ?? -1
        if (colon <= 0 || equals <= colon + 1 || equals == raw.size - 1 ||
            !IsPluginName(raw[..colon]) || !IsPluginName(raw[colon + 1..equals])) {
            Errorln(tr(arg.name + " requires <id>:<key>=<value>.", arg.name + " 需要 <id>:<key>=<value>。"))
            return handled(success: false)
        }
        let pluginId = raw[..colon]
        let values = opts.pluginOptions.get(pluginId) ?? HashMap<String, String>()
        values[raw[colon + 1..equals]] = raw[equals + 1..]
        opts.pluginOptions[pluginId] = values
        return handled()
    }
    if (id == ID.PLUGIN_PATH) {
        if (let Some(path) <- opts.CheckInputFilePath(arg.value)) {
            if (["so", "dylib", "dll", "wasm"].contains(GetFileExtension(path))) {
                opts.pluginPaths.add(path)
                return handled()
            }
        }
        Errorln(tr("--plugin requires an existing .so, .dylib, .dll or .wasm file.",
            "--plugin 需要已存在的 .so、.dylib、.dll 或 .wasm 文件。"))
        return handled(success: false)
    }
    if (id == ID.COMMON_PART_CJO || id == ID.COMMON_PART_CHIR) {
        let isCjo = id == ID.COMMON_PART_CJO
        let error = if (isCjo) { BasicDiagKindRefactor.driver_invalid_binary_file }
            else { BasicDiagKindRefactor.no_such_file_or_directory }
        if (let Some(path) <- GlobalOptions.ValidateInputFilePath(arg.value, error, None)) {
            let paths = if (isCjo) { opts.commonPartCjos } else { opts.commonPartChirs }
            paths.add(path)
        } else {
            emitDiag(BasicDiagKindRefactor.no_such_file_or_directory, arg.value)
        }
        return handled()
    }
    if (id == ID.INCRE_COMPILE) { opts.enIncrementalCompilation = true; return handled() }
    if (id == ID.INCRE_DEBUG) { opts.printIncrementalInfo = true; return handled() }
    if (id == ID.DUMP_DEPENDENT_PACKAGE) { opts.scanDepPkg = true; return handled() }
    if (id == ID.NO_SUB_PACKAGE) { opts.noSubPkg = true; return handled() }
    if (id == ID.TARGET) { return handled(success: ParseTargetTriple(opts, arg.value)) }
    if (id == ID.OUTPUT_TYPE) { return parseOutputType(opts, arg.value) }
    if (id == ID.COMPILE_TARGET) { return parseCompileTarget(opts, arg.value) }
    if (id == ID.OPTIMIZATION_0) { return handled(success: opts.SetOptimizationLevel(OptimizationLevel.O0)) }
    if (id == ID.OPTIMIZATION_1) { return handled(success: opts.SetOptimizationLevel(OptimizationLevel.O1)) }
    if (id == ID.OPTIMIZATION_2) { return handled(success: opts.SetOptimizationLevel(OptimizationLevel.O2)) }
    if (id == ID.OPTIMIZATION_3) { return handled(success: opts.SetOptimizationLevel(OptimizationLevel.O3)) }
    if (id == ID.OPTIMIZATION_S) { return handled(success: opts.SetOptimizationLevel(OptimizationLevel.Os)) }
    if (id == ID.OPTIMIZATION_Z) { return handled(success: opts.SetOptimizationLevel(OptimizationLevel.Oz)) }
    if (id == ID.DIFF_OPT) { opts.enableDiffOpt = true; return handled() }
    if (id == ID.OPTIMIZATION_CUSTOM) { return parseCustomOptimization(opts, arg.value) }
    if (id == ID.WARN_OFF) { return handled(success: parseWarn(arg.value, true)) }
    if (id == ID.WARN_ON) { return handled(success: parseWarn(arg.value, false)) }
    if (id == ID.ERROR_COUNT_LIMIT) { return parseErrorLimit(opts, arg) }
    if (id == ID.DIAG_FORMAT) { return parseDiagFormat(opts, arg.value) }
    if (id == ID.CONDITIONAL_COMPILATION_CONFIG) { return parsePassedWhen(opts, arg.value) }
    if (id == ID.COMPILE_CJD) { opts.compileCjd = true; return handled() }
    if (id == ID.COMPILE_DEBUG_MACRO) { opts.enableMacroDebug = true; return handled() }
    if (id == ID.PARALLEL_MACRO_EXPANSION) { opts.enableParallelMacro = true; return handled() }
    if (id == ID.COMPILE_DEBUG) { opts.enableCompileDebug = true; return handled() }
    if (id == ID.TRIMPATH) {
        let normalized = NormalizeRawPath(arg.value)
        if (!normalized.isEmpty()) {
            // C++: src/Option/OptionAction.cpp:711-720
            // Windows keeps a trailing backslash; other hosts keep a trailing slash.
            opts.removedPathPrefix.add(appendTrimPathSeparator(normalized))
        }
        return handled()
    }
    if (id == ID.NO_STACKTRACE_INFO) { opts.displayLineInfo = false; return handled() }
    if (id == ID.COMPILE_TEST) {
        opts.parseTest = true
        opts.enableCompileTest = true
        return handled()
    }
    if (id == ID.COMPILE_TESTS_ONLY) {
        opts.parseTest = true
        opts.enableCompileTest = true
        opts.compileTestsOnly = true
        return handled()
    }
    if (id == ID.EXPORT_FOR_TESTS) {
        opts.exportForTest = true
        opts.enableCompileTest = true
        return handled()
    }
    if (id == ID.MOCK) { return parseMockMode(opts, arg.value) }
    if (id == ID.NO_PRELUDE) { opts.implicitPrelude = false; return handled() }
    if (id == ID.FREESTANDING) {
        opts.freestanding = true
        opts.implicitPrelude = false
        opts.disableReflection = true
        return handled()
    }
    if (id == ID.PROFILE_COMPILE_TIME) { opts.enableTimer = true; return handled() }
    if (id == ID.OPT_REMARKS) {
        opts.enableOptRemarks = true
        opts.optRemarksPath = arg.value
        return handled()
    }
    if (id == ID.OPT_REMARKS_FORMAT) {
        opts.optRemarksFormat = arg.value
        return handled()
    }
    if (id == ID.TIME_TRACE) {
        opts.enableTimeTrace = true
        opts.timeTracePath = if (arg.value.isEmpty()) { "cjc-time-trace.json" } else { arg.value }
        return handled()
    }
    if (id == ID.PROFILE_COMPILE_MEMORY) { opts.enableMemoryCollect = true; return handled() }
    if (id == ID.ENABLE_EFFECTS) { opts.enableEH = true; return handled() }
    if (id == ID.WASM_THREADS) { opts.wasmThreads = true; return handled() }
    if (id == ID.WASM_ASYNC) { opts.wasmAsync = true; return handled() }
    if (id == ID.WASM_TAIL_CALL) { opts.wasmTailCall = true; return handled() }
    if (id == ID.WASM_RELAXED_SIMD) { opts.wasmRelaxedSimd = true; return handled() }
    if (id == ID.WASM_JSPI) { opts.wasmJspi = true; return handled() }
    if (id == ID.WASM_STACK_SWITCHING) { opts.wasmStackSwitching = true; return handled() }
    if (id == ID.WASM_WIDE_ARITHMETIC) { opts.wasmWideArithmetic = true; return handled() }
    if (id == ID.WASM_FP16) { opts.wasmFp16 = true; return handled() }
    if (id == ID.WASM_WIT || id == ID.WASM_WORLD || id == ID.WASM_ADAPTER) {
        if (arg.value.isEmpty()) {
            Errorln(tr("Option '" + arg.name + "' requires a non-empty value.", "选项 '" + arg.name + "' 需要非空值。"))
            return handled(success: false)
        }
        if (id == ID.WASM_WIT) { opts.wasmWit = arg.value }
        else if (id == ID.WASM_WORLD) { opts.wasmWorld = arg.value }
        else { opts.wasmAdapter = arg.value }
        return handled()
    }
    if (id == ID.WASM_JS_ASSET) { opts.wasmJsAssets.add(arg.value); return handled() }
    if (id == ID.TARGET_CPU) { opts.targetCPU = arg.value; return handled() }
    if (id == ID.TARGET_FEATURES) {
        if (let Some(err) <- ValidateTargetFeatures(arg.value)) {
            Errorln(err)
            return handled(success: false)
        }
        opts.targetFeatures = AppendTargetFeatures(opts.targetFeatures, arg.value)
        return handled()
    }
    if (id == ID.ENABLE_LOCAL_MODE) {
        opts.enableLocalMode = true
        return handled()
    }
    if (id == ID.STATIC_STD) { opts.linkStaticStd = Some(true); return handled() }
    if (id == ID.DY_STD) { opts.linkStaticStd = Some(false); return handled() }
    if (id == ID.STATIC_LIBS || id == ID.DY_LIBS || id == ID.STATIC) { return handled() }
    if (id == ID.RUNTIME_ABI) { return parseRuntimeABI(opts, arg.value) }
    if (id == ID.LTO) { return parseLto(opts, arg.value) }
    if (id == ID.LTO_STATICLIB_FORMAT) {
        opts.emitStaticLibInLTO = Some(arg.value == "native")
        return handled()
    }
    if (id == ID.COMPILE_AS_EXE) { opts.enableCompileAsExe = true; return handled() }
    if (id == ID.EXPERIMENTAL_WPD) { opts.enableExperimentalWpd = true; return handled() }
    if (id == ID.WPD) { opts.enableWpd = true; return handled() }
    if (id == ID.LTO_KEEP_PKG_VISIBILITY) {
        if (arg.value.isEmpty()) {
            opts.ltoHideAllPkgs = true
        } else {
            for (pkgRaw in SplitString(arg.value, ",")) {
                let pkg = pkgRaw.trimAscii()
                if (!pkg.isEmpty()) { opts.AddLtoVisiblePkg(pkg) }
            }
        }
        return handled()
    }
    if (id == ID.DUMP_AST) { opts.dumpAST = true; return handled() }
    if (id == ID.DUMP_CHIR) { opts.dumpCHIR = true; return handled() }
    if (id == ID.DUMP_IR) { opts.dumpIR = true; return handled() }
    if (id == ID.DUMP_ALL) { opts.dumpAll = true; return handled() }
    if (id == ID.DUMP_TO_SCREEN) { opts.dumpToScreen = true; return handled() }
    if (id == ID.DUMP_ANNOTATIONS_DEBUG) { opts.computeAnnotationsDebug = true; return handled() }
    if (id == ID.DESERIALIZE_CHIR_AND_DUMP) {
        opts.chirDeserialize = true
        opts.chirDeserializePath = arg.value
        return handled()
    }
    if (id == ID.EMIT_CHIR) { return parseEmitCHIR(opts, arg.value) }
    if (id == ID.CHIR_WFC) {
        if (arg.value != "on" && arg.value != "off") { return handled(success: false) }
        opts.chirWFC = arg.value == "on"
        return handled()
    }
    if (id == ID.DISABLE_CHIR_OPT) { opts.disableChirOpt = true; return handled() }
    if (id == ID.DISABLE_BACKEND_OPT) { opts.disableBackendOpt = true; return handled() }
    if (id == ID.DISABLE_MANGLING_CONCURRENCY) { opts.disableManglingConcurrency = true; return handled() }
    if (id == ID.CJCJ_DISABLE_PARSE_CONCURRENCY) { opts.disableParseConcurrency = true; return handled() }
    if (id == ID.CJCJ_DISABLE_GENERIC_CONCURRENCY) { opts.disableGenericConcurrency = true; return handled() }
    if (id == ID.CJCJ_DISABLE_LOWERING_CONCURRENCY) { opts.disableLoweringConcurrency = true; return handled() }
    if (id == ID.CJCJ_DISABLE_CODEGEN_CONCURRENCY) { opts.disableCodegenConcurrency = true; return handled() }
    if (id == ID.RUNTIME_CONFIG) { return parseRuntimeConfig(opts, arg.value) }
    if (id == ID.ENABLE_CHIR_REDUNDANT_GETORTHROW_ELIMINATION) {
        opts.SelectCHIROpt(OptimizationFlag.REDUNDANT_LOAD)
        opts.enableChirRGetOrThrowE = true
        return handled()
    }
    if (id == ID.DISABLE_SEMA_VIC) { opts.disableSemaVic = true; return handled() }
    if (id == ID.DEBUG_CODEGEN) { opts.codegenDebugMode = true; return handled() }
    if (id == ID.CHIR_OPT_DEBUG) { opts.chirDebugOptimizer = true; return handled() }
    if (id == ID.RENDER_CHIR) { return parseChirMode(opts, arg.value) }
    if (id == ID.INT_OVERFLOW_MODE) { return parseOverflowStrategy(opts, arg.value) }
    if (id == ID.FAST_MATH_MODE) { opts.fastMathMode = true; return handled() }
    if (id == ID.OPT_PASS_OPTIONS) { opts.optPassOptions = arg.value; return handled() }
    if (id == ID.CONST_PROPAGATION) { opts.SelectCHIROpt(OptimizationFlag.CONST_PROPAGATION); return handled() }
    if (id == ID.NO_CONST_PROPAGATION) { opts.DeselectCHIROpt(OptimizationFlag.CONST_PROPAGATION); return handled() }
    if (id == ID.FUNC_INLINING) { opts.SelectCHIROpt(OptimizationFlag.FUNC_INLINING); return handled() }
    if (id == ID.NO_FUNC_INLINING) { opts.DeselectCHIROpt(OptimizationFlag.FUNC_INLINING); return handled() }
    if (id == ID.NO_CHIR_MERGE_BLOCKS) { opts.disableChirMergeBlocks = true; return handled() }
    if (id == ID.DEVIRTUALIZATION) { opts.SelectCHIROpt(OptimizationFlag.DEVIRTUALIZATION); return handled() }
    if (id == ID.NO_DEVIRTUALIZATION) { opts.DeselectCHIROpt(OptimizationFlag.DEVIRTUALIZATION); return handled() }
    if (id == ID.SROA_OPT) { opts.SelectCHIROpt(OptimizationFlag.SROA_OPT); return handled() }
    if (id == ID.NO_SROA_OPT) { opts.DeselectCHIROpt(OptimizationFlag.SROA_OPT); return handled() }
    if (id == ID.REDUANDANT_RETURN_REMOVAL) { opts.SelectCHIROpt(OptimizationFlag.REDUNDANT_RETURNS); return handled() }
    if (id == ID.NO_REDUANDANT_RETURN_REMOVAL) { opts.DeselectCHIROpt(OptimizationFlag.REDUNDANT_RETURNS); return handled() }
    if (id == ID.REDUNDANT_FUTURE_REMOVAL) { opts.SelectCHIROpt(OptimizationFlag.REDUNDANT_FUTURE); return handled() }
    if (id == ID.NO_REDUNDANT_FUTURE_REMOVAL) { opts.DeselectCHIROpt(OptimizationFlag.REDUNDANT_FUTURE); return handled() }
    if (id == ID.REDUANDANT_ASSIGN_REMOVAL) { opts.SelectCHIROpt(OptimizationFlag.REMOVE_REDUNDANT_ASG); return handled() }
    if (id == ID.NO_REDUANDANT_ASSIGN_REMOVAL) { opts.DeselectCHIROpt(OptimizationFlag.REMOVE_REDUNDANT_ASG); return handled() }
    if (id == ID.LETC_FOLDING) { opts.SelectCHIROpt(OptimizationFlag.LETC_FOLDING); return handled() }
    if (id == ID.SWITCH_OPT) { opts.SelectCHIROpt(OptimizationFlag.SWITCH_OPT); return handled() }
    if (id == ID.REF_FOLDING) { opts.SelectCHIROpt(OptimizationFlag.REF_FOLDING); return handled() }
    if (id == ID.ARRAY_LAMBDA_OPT) { opts.SelectCHIROpt(OptimizationFlag.ARRAY_LAMBDA_OPT); return handled() }
    if (id == ID.SANCOV_INLINE_8BIT) { opts.sancovOption.inline8bitCounters = true; return handled() }
    if (id == ID.SANCOV_INLINE_BOOL_FLAG) { opts.sancovOption.inlineBoolFlag = true; return handled() }
    if (id == ID.SANCOV_TRACE_PC_GUARD) { opts.sancovOption.tracePCGuard = true; return handled() }
    if (id == ID.SANCOV_PC_TABLE) { opts.sancovOption.pcTable = true; return handled() }
    if (id == ID.SANCOV_STACK_DEPTH) { opts.sancovOption.stackDepth = true; return handled() }
    if (id == ID.SANCOV_TRACE_COMPARES) { opts.sancovOption.traceCmp = true; return handled() }
    if (id == ID.SANCOV_TRACE_MEM_COMPARES) { opts.sancovOption.traceMemCmp = true; return handled() }
    if (id == ID.SANCOV_LEVEL_0) { opts.sancovOption.SetSancovLevel(SanitizerCoverageType.SCK_NONE); return handled() }
    if (id == ID.SANCOV_LEVEL_1) { opts.sancovOption.SetSancovLevel(SanitizerCoverageType.SCK_FUNCTION); return handled() }
    if (id == ID.SANCOV_LEVEL_2) { opts.sancovOption.SetSancovLevel(SanitizerCoverageType.SCK_BB); return handled() }
    if (id == ID.SANCOV_LEVEL_CUSTOM) { return parseSancovLevel(opts, arg.value) }
    if (id == ID.PRINT_BCHIR) { return parsePrintBCHIR(opts, arg.value) }
    if (id == ID.INTERP_CONST_EVAL_DEBUG) { opts.constEvalDebug = true; return handled() }
    if (id == ID.DISABLE_CODEGEN) { opts.disableCodeGen = true; return handled() }
    if (id == ID.DISABLE_REFLECTION) { opts.disableReflection = true; return handled() }
    if (id == ID.SANITIZE) { return parseSanitizer(opts, arg.value) }
    if (id == ID.ENABLE_COVERAGE) { opts.enableCoverage = true; return handled() }
    if (id == ID.COMPILE_MACRO) {
        opts.compileMacroPackage = true
        opts.outputMode = OutputMode.SHARED_LIB
        return handled()
    }
    if (id == ID.SAVE_TEMPS) {
        if (!IsDir(arg.value)) {
            emitDiag(BasicDiagKindRefactor.no_such_directory, arg.value)
            return handled(success: false)
        }
        opts.saveTemps = true
        opts.tempFolderPath = arg.value
        return handled()
    }
    if (id == ID.FUNC_SECTIONS) { opts.enableFuncSections = true; return handled() }
    if (id == ID.NO_FUNC_SECTIONS) { opts.enableFuncSections = false; return handled() }
    if (id == ID.DATA_SECTIONS) { opts.enableDataSections = true; return handled() }
    if (id == ID.NO_DATA_SECTIONS) { opts.enableDataSections = false; return handled() }
    if (id == ID.GC_SECTIONS) { opts.enableGcSections = true; return handled() }
    if (id == ID.NO_GC_SECTIONS) { opts.enableGcSections = false; return handled() }
    if (id == ID.PGO_SAMPLE_USE) {
        if (arg.value.isEmpty()) {
            Errorln("--fprofile-sample-use requires a profile file.")
            return handled(success: false)
        }
        opts.sampleProfileFile = arg.value
        return handled()
    }
    if (id == ID.PGO_INSTR_GEN) {
        opts.enablePgoInstrGen = true
        if (!arg.value.isEmpty()) { opts.pgoProfileFile = arg.value }
        return handled()
    }
    if (id == ID.PGO_INSTR_USE) {
        opts.enablePgoInstrUse = true
        opts.pgoProfileFile = arg.value
        return handled()
    }
    if (id == ID.BASIC_BLOCK_ADDRESS_MAP) {
        opts.enableBasicBlockAddressMap = true
        return handled()
    }
    if (id == ID.BASIC_BLOCK_SECTIONS) {
        if (arg.value == "labels") {
            opts.enableBasicBlockAddressMap = true
            return handled()
        }
        if (arg.value == "none") {
            opts.enableBasicBlockAddressMap = false
            return handled()
        }
        if (arg.value == "all" || arg.value.startsWith("list=")) {
            Errorln("Option '--basic-block-sections=" + arg.value +
                "' splits functions across ELF sections, which is incompatible with Cangjie GC stack maps; use '--basic-block-sections=labels' or '--basic-block-address-map'.")
            return handled(success: false)
        }
        Errorln("Invalid value '" + arg.value + "' for '--basic-block-sections'. Expected 'labels' or 'none'.")
        return handled(success: false)
    }
    if (id == ID.STACK_TRACE_FORMAT) { return parseStackTraceFormat(opts, arg.value) }
    if (id == ID.DISCARD_EH_FRAME) { opts.discardEhFrame = true; return handled() }
    if (id == ID.JOBS) { return parseJobs(opts, arg, false) }
    if (id == ID.AGGRESSIVE_PARALLEL_COMPILE) { return parseJobs(opts, arg, true) }
    if (id == ID.APC_SPLIT_NUM) {
        let count = parseJobsValue(arg.name, arg.value, clampToHardware: false) ?? return handled(success: false)
        opts.aggressiveParallelCompileSplitNum = MaybeUInt64(count)
        return handled()
    }
    return missing()
}

@When[os == "Windows"]
private func appendTrimPathSeparator(normalized: String): String {
    return if (normalized[normalized.size - 1] == b'\\') { normalized } else { normalized + "\\" }
}

@When[os != "Windows"]
private func appendTrimPathSeparator(normalized: String): String {
    return if (normalized[normalized.size - 1] == b'/') { normalized } else { normalized + "/" }
}

private func parseOutputType(opts: GlobalOptions, value: String): ActionResult {
    if (value == "exe") {
        opts.outputMode = OutputMode.EXECUTABLE
        opts.enableHotReload = false
    }
    else if (value == "staticlib") {
        opts.outputMode = OutputMode.STATIC_LIB
        opts.enableHotReload = false
    }
    else if (value == "dylib") {
        opts.outputMode = OutputMode.SHARED_LIB
        opts.enableHotReload = false
    }
    else if (value == "cjo") {
        opts.outputMode = OutputMode.CJO
        opts.enableHotReload = false
    }
    else if (value == "chir") {
        opts.outputMode = OutputMode.CHIR
        opts.enableHotReload = false
    }
    else if (value == "obj") {
        opts.outputMode = OutputMode.OBJ
        opts.enableHotReload = false
    }
    // Internal only. The public OutputTypeList deliberately excludes hot reload.
    else if (value == "hotreload") {
        opts.outputMode = OutputMode.SHARED_LIB
        opts.enableHotReload = true
        opts.linkStaticStd = Some(false)
    }
    else { return handled(success: false) }
    opts.enableOutputType = true
    return handled()
}

private func parseCompileTarget(opts: GlobalOptions, value: String): ActionResult {
    if (value == "exe") { opts.compileTarget = CompileTarget.EXECUTABLE }
    else if (value == "staticlib") { opts.compileTarget = CompileTarget.STATIC_LIB }
    else if (value == "dylib") { opts.compileTarget = CompileTarget.SHARED_LIB }
    else { return handled(success: false) }
    return handled()
}

private func parseDiagFormat(opts: GlobalOptions, value: String): ActionResult {
    if (value == "json") { opts.diagFormat = DiagFormat.JSON; return handled() }
    if (value == "noColor") { opts.diagFormat = DiagFormat.NO_COLOR; return handled() }
    if (value == "default") { opts.diagFormat = DiagFormat.DEFAULT; return handled() }
    return handled(success: false)
}

private func parseMockMode(opts: GlobalOptions, value: String): ActionResult {
    if (value == "on") { opts.mock = MockMode.ON; return handled() }
    if (value == "off") { opts.mock = MockMode.OFF; return handled() }
    if (value == "runtime-error") { opts.mock = MockMode.RUNTIME_ERROR; return handled() }
    return handled(success: false)
}

private func parseCustomOptimization(opts: GlobalOptions, value: String): ActionResult {
    if (let Some(level) <- UtilsTryParseInt(value)) {
        if (level < 0) {
            Errorln(tr("Optimization level " + value + " is invalid", "优化级别 " + value + " 无效"))
            return handled(success: false)
        }
        if (level == 0) { return handled(success: opts.SetOptimizationLevel(OptimizationLevel.O0)) }
        if (level == 1) { return handled(success: opts.SetOptimizationLevel(OptimizationLevel.O1)) }
        if (level == 2) { return handled(success: opts.SetOptimizationLevel(OptimizationLevel.O2)) }
        return handled(success: opts.SetOptimizationLevel(OptimizationLevel.O3))
    }
    Errorln(tr("Optimization level " + value + " is invalid", "优化级别 " + value + " 无效"))
    return handled(success: false)
}

private func parseWarn(value: String, suppress: Bool): Bool {
    if (value == "all") {
        BasicWarningOptionMgr.UpdateFlags(Array<Bool>(BasicWarnGroupIndex(BasicWarnGroup.NONE), repeat: suppress))
    } else if (value == "unused") {
        BasicWarningOptionMgr.UpdateFlag(UInt64(BasicWarnGroupIndex(BasicWarnGroup.UNUSED)), suppress)
    } else if (value == "unused-main") {
        BasicWarningOptionMgr.UpdateFlag(UInt64(BasicWarnGroupIndex(BasicWarnGroup.UNUSED_MAIN)), suppress)
    } else if (value == "driver-arg") {
        BasicWarningOptionMgr.UpdateFlag(UInt64(BasicWarnGroupIndex(BasicWarnGroup.DRIVER_ARG)), suppress)
    } else if (value == "deprecated") {
        BasicWarningOptionMgr.UpdateFlag(UInt64(BasicWarnGroupIndex(BasicWarnGroup.DEPRECATED)), suppress)
    } else if (value == "unsupport-compile-source") {
        BasicWarningOptionMgr.UpdateFlag(UInt64(BasicWarnGroupIndex(BasicWarnGroup.UNSUPPORT_COMPILE_SOURCE)), suppress)
    } else if (value == "package-import") {
        BasicWarningOptionMgr.UpdateFlag(UInt64(BasicWarnGroupIndex(BasicWarnGroup.PACKAGE_IMPORT)), suppress)
    } else if (value == "parser") {
        BasicWarningOptionMgr.UpdateFlag(UInt64(BasicWarnGroupIndex(BasicWarnGroup.PARSER)), suppress)
    } else if (value == "semantics") {
        BasicWarningOptionMgr.UpdateFlag(UInt64(BasicWarnGroupIndex(BasicWarnGroup.SEMANTICS)), suppress)
    } else if (value == "interpreter") {
        BasicWarningOptionMgr.UpdateFlag(UInt64(BasicWarnGroupIndex(BasicWarnGroup.INTERPRETER)), suppress)
    } else if (value == "apilevel-check") {
        BasicWarningOptionMgr.UpdateFlag(UInt64(BasicWarnGroupIndex(BasicWarnGroup.APILEVEL_CHECK)), suppress)
    } else if (value == "unexpected-cfg") {
        BasicWarningOptionMgr.UpdateFlag(UInt64(BasicWarnGroupIndex(BasicWarnGroup.UNEXPECTED_CFG)), suppress)
    } else {
        return false
    }
    return true
}

private func parseErrorLimit(opts: GlobalOptions, arg: OptionArgInstance): ActionResult {
    if (arg.value == "all") {
        opts.errorCountLimit = MaybeUInt64()
        return handled()
    }
    if (let Some(limit) <- UtilsTryParseInt(arg.value)) {
        if (limit < 0) {
            Errorln(tr("The value of " + arg.name + " is invalid.", arg.name + " 的值无效。"))
            return handled(success: false)
        }
        opts.errorCountLimit = MaybeUInt64(UInt64(limit))
        return handled()
    }
    Errorln(tr("The value of " + arg.name + " is invalid.", arg.name + " 的值无效。"))
    return handled(success: false)
}

private func parsePassedWhen(opts: GlobalOptions, value: String): ActionResult {
    if (value.isEmpty()) {
        emitDiag(BasicDiagKindRefactor.driver_cfg_value_err)
        return handled(success: false)
    }
    if (isCfgPathMode(value)) {
        let path = value.replace("\\=", "=")
        if (!IsDir(path)) {
            emitDiag(BasicDiagKindRefactor.dirver_cfg_not_a_dir, path)
            return handled(success: false)
        }
        opts.passedWhenCfgPaths.add(path)
        return handled()
    }
    let parts = SplitString(value, ",")
    for (part in parts) {
        let kv = SplitString(part, "=")
        if (kv.size != 2) {
            emitDiag(BasicDiagKindRefactor.driver_cfg_value_err)
            return handled(success: false)
        }
        let rawKey = kv[0].trimAscii()
        let val = kv[1].trimAscii()
        if (rawKey.isEmpty() || val.isEmpty()) {
            emitDiag(BasicDiagKindRefactor.driver_cfg_value_err)
            return handled(success: false)
        }
        let key = parseCfgKey(rawKey, opts.passedWhenKeyValue) ?? return handled(success: false)
        opts.passedWhenKeyValue.add(key, val)
    }
    return handled()
}

private func isPositiveRuntimeInteger(value: String): Bool {
    return (TryParseUInt64(value) ?? 0u64) > 0u64
}

private func isRuntimeSize(value: String): Bool {
    if (value.size <= 2) { return false }
    let normalized = UtilsStrToLower(value)
    let unit = normalized[normalized.size - 2..normalized.size]
    if (unit != "kb" && unit != "mb" && unit != "gb") { return false }
    return isPositiveRuntimeInteger(normalized[0..normalized.size - 2])
}

private func isRuntimeTime(value: String): Bool {
    if (value.size <= 1) { return false }
    if (value[value.size - 1] == b's' && isPositiveRuntimeInteger(value[0..value.size - 1])) {
        return true
    }
    if (value.size <= 2) { return false }
    let normalized = UtilsStrToLower(value)
    let unit = normalized[normalized.size - 2..normalized.size]
    if (unit != "ns" && unit != "us" && unit != "ms") { return false }
    return isPositiveRuntimeInteger(normalized[0..normalized.size - 2])
}

private func isRuntimeDecimal(value: String, includeZero: Bool): Bool {
    if (value.isEmpty()) { return false }
    var dots: Int64 = 0
    var digits: Int64 = 0
    for (byte in value.toArray()) {
        if (byte == b'.') {
            dots++
            if (dots > 1) { return false }
        } else if (byte >= b'0' && byte <= b'9') {
            digits++
        } else {
            return false
        }
    }
    if (digits == 0) { return false }
    if (let Some(number) <- UtilsStod(value)) {
        return if (includeZero) { number >= 0.0 && number <= 1.0 } else { number > 0.0 }
    }
    return false
}

private func isSupportedRuntimeConfig(name: String): Bool {
    return name == "cjSoftMaxHeapSize" || name == "cjHeapSize" || name == "cjHeapSwap" || name == "cjRegionSize" ||
        name == "cjExemptionThreshold" || name == "cjHeapUtilization" || name == "cjHeapGrowth" ||
        name == "cjGCThreshold" ||
        name == "cjGarbageThreshold" || name == "cjGCInterval" || name == "cjBackupGCInterval" ||
        name == "cjStackSize" || name == "cjProcessorNum" || name == "cjEnableGC" ||
        name == "cjPinnedRegionSize" || name == "cjLargeThresholdSize" || name == "cjCacheRatio" ||
        name == "cjMutatorLockTimeout" || name == "MRT_STACK_CHECK"
}

private func isValidRuntimeConfigValue(name: String, value: String): Bool {
    // HotSpot arguments.cpp:1669 / jvmFlagConstraintsGC.cpp:292: the VM
    // owns memory parsing and the soft <= max constraint. Preserve this text
    // through codegen and let runtime reject invalid values at initialization.
    if (name == "cjSoftMaxHeapSize") { return true }
    if (name == "cjHeapSize" || name == "cjRegionSize" || name == "cjGCThreshold" ||
        name == "cjStackSize" || name == "cjPinnedRegionSize" || name == "cjLargeThresholdSize") {
        return isRuntimeSize(value)
    }
    if (name == "cjGCInterval" || name == "cjBackupGCInterval") {
        return isRuntimeTime(value)
    }
    if (name == "cjExemptionThreshold" || name == "cjHeapUtilization" || name == "cjCacheRatio") {
        if (!isRuntimeDecimal(value, false)) { return false }
        if (let Some(number) <- UtilsStod(value)) { return number <= 1.0 }
        return false
    }
    if (name == "cjGarbageThreshold") { return isRuntimeDecimal(value, true) }
    if (name == "cjHeapGrowth") {
        return isRuntimeDecimal(value, false)
    }
    if (name == "cjProcessorNum" || name == "cjMutatorLockTimeout") {
        return isPositiveRuntimeInteger(value)
    }
    if (name == "cjHeapSwap") { return value == "on" }
    if (name == "cjEnableGC") { return value == "0" || value == "1" }
    if (name == "MRT_STACK_CHECK") { return value == "1" || value == "true" || value == "TRUE" }
    return false
}

private func parseRuntimeConfig(opts: GlobalOptions, rawValue: String): ActionResult {
    let parts = SplitString(rawValue, "=")
    if (parts.size != 2) {
        Errorln(tr(
            "Option '--runtime-config' requires exactly one name=value pair.",
            "选项 '--runtime-config' 必须恰好包含一个 name=value 对。"
        ))
        return handled(success: false)
    }
    let name = parts[0].trimAscii()
    let value = if (name == "cjSoftMaxHeapSize") { parts[1] } else { parts[1].trimAscii() }
    if (name.isEmpty() || value.isEmpty()) {
        Errorln(tr(
            "Option '--runtime-config' requires a non-empty name and value.",
            "选项 '--runtime-config' 需要非空的名称和值。"
        ))
        return handled(success: false)
    }
    if (!isSupportedRuntimeConfig(name)) {
        Errorln(tr(
            "Unsupported compile-time runtime config: '" + name + "'.",
            "不支持的编译时运行时配置：'" + name + "'。"
        ))
        return handled(success: false)
    }
    if (opts.runtimeConfigs.contains(name)) {
        Errorln(tr(
            "Duplicate compile-time runtime config: '" + name + "'.",
            "重复的编译时运行时配置：'" + name + "'。"
        ))
        return handled(success: false)
    }
    if (!isValidRuntimeConfigValue(name, value)) {
        Errorln(tr(
            "Invalid value '" + value + "' for compile-time runtime config '" + name + "'.",
            "编译时运行时配置 '" + name + "' 的值 '" + value + "' 无效。"
        ))
        return handled(success: false)
    }
    opts.runtimeConfigs.add(name, value)
    return handled()
}

private func countOccurrences(input: String, needle: String): Int64 {
    if (needle.isEmpty()) { return 0 }
    var count: Int64 = 0
    var offset: Int64 = 0
    var foundPos = input.indexOf(needle, offset)
    while (let Some(found) <- foundPos) {
        count++
        offset = found + needle.size
        foundPos = input.indexOf(needle, offset)
    }
    return count
}

private func isCfgPathMode(value: String): Bool {
    return countOccurrences(value, "=") == countOccurrences(value, "\\=")
}

private func isBuiltinCondition(key: String): Bool {
    return key == "os" || key == "backend" || key == "arch" || key == "debug" ||
        key == "cjc_version" || key == "test" || key == "wasm" || key == "wasm32_wasi" ||
        key == "wasm32_wasip2" || key == "wasm32_wasip3" || key == "wasm32_js" ||
        key == "wasm_stack_switching"
}

private func normalizeCfgName(rawName: String, diag: ?BasicDiagnosticEngine): ?String {
    if (!FileUtil.IsIdentifier(rawName)) {
        emitDiag(BasicDiagKindRefactor.dirver_cfg_invaild_identifier, diag: diag)
        return None
    }
    if (rawName.size > 2 && rawName[0] == b'`' && rawName[rawName.size - 1] == b'`') {
        return Some(UtilsNFC(rawName[1..rawName.size - 1]))
    }
    return Some(UtilsNFC(rawName))
}

private func parseCfgKey(rawKey: String, map: HashMap<String, String>, diag!: ?BasicDiagnosticEngine = None): ?String {
    let key = normalizeCfgName(rawKey, diag) ?? return None
    if (isBuiltinCondition(key)) {
        emitDiag(BasicDiagKindRefactor.dirver_cfg_same_with_builtin, diag: diag)
        return None
    }
    if (map.contains(key)) {
        emitDiag(BasicDiagKindRefactor.dirver_cfg_key_repeat, diag: diag)
        return None
    }
    return Some(key)
}

private func isEscaped(input: String, index: Int64): Bool {
    var count: Int64 = 0
    var idx = index
    while (idx >= 0 && input[idx] == b'\\') {
        count++
        idx--
    }
    return count % 2 == 1
}

private func findTomlComment(line: String): Int64 {
    var insideString = false
    var idx: Int64 = 0
    while (idx < line.size) {
        if (!insideString && line[idx] == b'#') {
            return idx
        }
        if (line[idx] == b'"' && (idx == 0 || !isEscaped(line, idx - 1))) {
            insideString = !insideString
        }
        idx++
    }
    return -1
}

private func parseConditionKeyValueLine(line: String, map: HashMap<String, String>,
    diag: BasicDiagnosticEngine): Bool {
    let commentPos = findTomlComment(line)
    let processedLine = if (commentPos >= 0) { line[0..commentPos] } else { line }
    let kv = SplitString(processedLine, "=")
    if (kv.size != 2) {
        emitDiag(BasicDiagKindRefactor.driver_cfg_toml_content_err, diag: diag)
        return false
    }
    let rawKey = kv[0].trimAscii()
    let quotedValue = kv[1].trimAscii()
    if (rawKey.isEmpty() || quotedValue.size <= 2 || quotedValue[0] != b'"' ||
        quotedValue[quotedValue.size - 1] != b'"') {
        emitDiag(BasicDiagKindRefactor.driver_cfg_toml_content_err, diag: diag)
        return false
    }
    let key = parseCfgKey(rawKey, map, diag: diag) ?? return false
    let unquotedValue = quotedValue[1..quotedValue.size - 1].replace("\\\"", "\"")
    map.add(key, unquotedValue)
    return true
}

private func collectCfgTomlStatements(content: String): Array<String> {
    let statements = ArrayList<String>()
    var statement = StringBuilder()
    var squareDepth: Int64 = 0
    var inString = false
    var escaped = false
    for (rawLine in SplitLines(content)) {
        let commentPos = findTomlComment(rawLine)
        let line = (if (commentPos >= 0) { rawLine[0..commentPos] } else { rawLine }).trimAscii()
        if (line.isEmpty()) { continue }
        if (statement.toString().isEmpty()) {
            statement.append(line)
        } else {
            statement.append(" " + line)
        }
        for (byte in line.toArray()) {
            if (inString) {
                if (escaped) {
                    escaped = false
                } else if (byte == b'\\') {
                    escaped = true
                } else if (byte == b'"') {
                    inString = false
                }
            } else if (byte == b'"') {
                inString = true
            } else if (byte == b'[') {
                squareDepth++
            } else if (byte == b']') {
                squareDepth--
            }
        }
        if (squareDepth <= 0 && !inString) {
            statements.add(statement.toString())
            statement = StringBuilder()
            squareDepth = 0
        }
    }
    let rest = statement.toString().trimAscii()
    if (!rest.isEmpty()) { statements.add(rest) }
    return statements.toArray()
}

private func parseExpectedCfgNames(value: String, expectedNames: HashSet<String>,
    diag: BasicDiagnosticEngine): Bool {
    let trimmed = value.trimAscii()
    if (trimmed.size < 2 || trimmed[0] != b'[' || trimmed[trimmed.size - 1] != b']') {
        emitDiag(BasicDiagKindRefactor.driver_cfg_toml_content_err, diag: diag)
        return false
    }
    let body = trimmed[1..trimmed.size - 1]
    var idx: Int64 = 0
    while (idx < body.size) {
        while (idx < body.size && (body[idx] == b' ' || body[idx] == b'\t' || body[idx] == b'\r' ||
            body[idx] == b'\n')) { idx++ }
        if (idx == body.size) { return true }
        if (body[idx] != b'"') {
            emitDiag(BasicDiagKindRefactor.driver_cfg_toml_content_err, diag: diag)
            return false
        }
        let nameBegin = idx + 1
        idx++
        while (idx < body.size && (body[idx] != b'"' || isEscaped(body, idx - 1))) { idx++ }
        if (idx == body.size) {
            emitDiag(BasicDiagKindRefactor.driver_cfg_toml_content_err, diag: diag)
            return false
        }
        let rawName = body[nameBegin..idx]
        let name = normalizeCfgName(rawName, diag) ?? return false
        expectedNames.add(name)
        idx++
        while (idx < body.size && (body[idx] == b' ' || body[idx] == b'\t' || body[idx] == b'\r' ||
            body[idx] == b'\n')) { idx++ }
        if (idx == body.size) { return true }
        if (body[idx] != b',') {
            emitDiag(BasicDiagKindRefactor.driver_cfg_toml_content_err, diag: diag)
            return false
        }
        idx++
    }
    return true
}

// The driver emits diagnostics immediately. LSP callers supply their own diagnostic engine.
public func LoadConditionalCompilationCfgFromFile(filePath: String, map: HashMap<String, String>,
    expectedNames: HashSet<String>, loadValues: Bool, diag!: BasicDiagnosticEngine = BasicDiagnosticEngine()): (Bool, Bool) {
    let failedReason = Box<String>("")
    if (let Some(content) <- FileUtil.ReadFileContent(filePath, failedReason)) {
        return parseCfgToml(content, map, expectedNames, loadValues, diag)
    }
    diag.DiagnoseRefactor(BasicDiagKindRefactor.driver_cfg_file_read_failed, BasicDefaultPosition,
        arguments: [filePath, failedReason.value]).Emit()
    return (false, false)
}

private func parseCfgToml(content: String, map: HashMap<String, String>, expectedNames: HashSet<String>,
    loadValues: Bool, diag: BasicDiagnosticEngine): (Bool, Bool) {
    var foundExpectedNames = false
    for (statement in collectCfgTomlStatements(content)) {
        let equalPos = statement.indexOf("=") ?? -1
        if (equalPos < 0) {
            if (loadValues) {
                emitDiag(BasicDiagKindRefactor.driver_cfg_toml_content_err, diag: diag)
                return (false, foundExpectedNames)
            }
            continue
        }
        let key = statement[0..equalPos].trimAscii()
        if (key == "cfg.names") {
            if (foundExpectedNames) {
                emitDiag(BasicDiagKindRefactor.driver_cfg_toml_content_err, diag: diag)
                return (false, true)
            }
            if (!parseExpectedCfgNames(statement[equalPos + 1..], expectedNames, diag)) {
                return (false, true)
            }
            foundExpectedNames = true
        } else if (loadValues && !parseConditionKeyValueLine(statement, map, diag)) {
            return (false, foundExpectedNames)
        }
    }
    return (true, foundExpectedNames)
}

public func SetupConditionalCompilationCfgFromFile(filePath: String, map: HashMap<String, String>): Bool {
    let expectedNames = HashSet<String>()
    let (success, _) = LoadConditionalCompilationCfgFromFile(filePath, map, expectedNames, true)
    return success
}

private func loadExpectedCfgNamesForKeyValueMode(opts: GlobalOptions): Bool {
    for (path in opts.passedWhenCfgPaths) {
        let filePath = JoinPath(path, "cfg.toml")
        if (FileExist(filePath)) {
            let (success, foundExpectedNames) = LoadConditionalCompilationCfgFromFile(
                filePath, opts.passedWhenKeyValue, opts.expectedWhenNames, false)
            opts.checkUnexpectedCfgNames = foundExpectedNames
            return success
        }
    }
    if (opts.packagePaths.isEmpty()) { return true }
    let filePath = JoinPath(opts.packagePaths[0], "cfg.toml")
    if (!FileExist(filePath)) { return true }
    let (success, foundExpectedNames) = LoadConditionalCompilationCfgFromFile(
        filePath, opts.passedWhenKeyValue, opts.expectedWhenNames, false)
    opts.checkUnexpectedCfgNames = foundExpectedNames
    return success
}

public func SetupConditionalCompilationCfg(opts: GlobalOptions): Bool {
    if (!opts.passedWhenKeyValue.isEmpty()) {
        if (!opts.passedWhenCfgPaths.isEmpty()) {
            emitDiag(BasicDiagKindRefactor.driver_cfg_path_ignored)
        }
        return loadExpectedCfgNamesForKeyValueMode(opts)
    }
    for (path in opts.passedWhenCfgPaths) {
        let filePath = JoinPath(path, "cfg.toml")
        if (FileExist(filePath)) {
            let (success, foundExpectedNames) = LoadConditionalCompilationCfgFromFile(
                filePath, opts.passedWhenKeyValue, opts.expectedWhenNames, true)
            opts.checkUnexpectedCfgNames = foundExpectedNames
            return success
        }
        emitDiag(BasicDiagKindRefactor.driver_warning_no_such_file, filePath)
    }
    let defaultCfgFilePath = if (opts.packagePaths.isEmpty()) { "cfg.toml" } else { JoinPath(opts.packagePaths[0], "cfg.toml") }
    if (!FileExist(defaultCfgFilePath)) { return true }
    let (success, foundExpectedNames) = LoadConditionalCompilationCfgFromFile(
        defaultCfgFilePath, opts.passedWhenKeyValue, opts.expectedWhenNames, true)
    opts.checkUnexpectedCfgNames = foundExpectedNames
    return success
}

private func parseRuntimeABI(opts: GlobalOptions, value: String): ActionResult {
    if (value == "legacy-c") { opts.runtimeABI = RuntimeABI.LEGACY_C; return handled() }
    if (value == "cangjie") { opts.runtimeABI = RuntimeABI.CANGJIE; return handled() }
    return handled(success: false)
}

private func parseLto(opts: GlobalOptions, value: String): ActionResult {
    if (value == "full") { opts.ltoMod = LTOMode.FULL_LTO; return handled() }
    if (value == "thin") { opts.ltoMod = LTOMode.THIN_LTO; return handled() }
    return handled(success: false)
}

private func parseEmitCHIR(opts: GlobalOptions, value: String): ActionResult {
    if (value.isEmpty() || value == "opt") { opts.emitCHIRPhase = CandidateEmitCHIRPhase.OPT; return handled() }
    if (value == "raw") { opts.emitCHIRPhase = CandidateEmitCHIRPhase.RAW; return handled() }
    return handled(success: false)
}

private func parseChirMode(opts: GlobalOptions, value: String): ActionResult {
    if (value == "na") { opts.chirRenderMode = CHIRMode.NA; return handled() }
    if (value == "standard") { opts.chirRenderMode = CHIRMode.STANDARD; return handled() }
    if (value == "withID") { opts.chirRenderMode = CHIRMode.WITH_ID; return handled() }
    if (value == "all") { opts.chirRenderMode = CHIRMode.ALL; return handled() }
    return handled(success: false)
}

private func parseOverflowStrategy(opts: GlobalOptions, value: String): ActionResult {
    if (!ValidOverflowStrategy(value)) { return handled(success: false) }
    opts.overflowStrategy = StringToOverflowStrategy(value)
    return handled()
}

private func parseSancovLevel(opts: GlobalOptions, value: String): ActionResult {
    if (let Some(level) <- UtilsTryParseInt(value)) {
        if (level < 0) {
            Errorln(tr("Sancov level " + value + " is invalid", "Sancov 级别 " + value + " 无效"))
            return handled(success: false)
        }
        if (level == 0) { opts.sancovOption.SetSancovLevel(SanitizerCoverageType.SCK_NONE); return handled() }
        if (level == 1) { opts.sancovOption.SetSancovLevel(SanitizerCoverageType.SCK_FUNCTION); return handled() }
        opts.sancovOption.SetSancovLevel(SanitizerCoverageType.SCK_BB)
        return handled()
    }
    Errorln(tr("Sancov level " + value + " is invalid", "Sancov 级别 " + value + " 无效"))
    return handled(success: false)
}

private func parsePrintBCHIR(opts: GlobalOptions, value: String): ActionResult {
    if (value == "deserialized") { opts.SetPrintBCHIR(PrintBCHIROption.DESERIALIED); return handled() }
    if (value == "linked") { opts.SetPrintBCHIR(PrintBCHIROption.LINKED); return handled() }
    if (value == "chir2bchir") { opts.SetPrintBCHIR(PrintBCHIROption.CHIR2BCHIR); return handled() }
    if (value == "ce-chir2bchir") { opts.SetPrintBCHIR(PrintBCHIROption.CE_CHIR2BCHIR); return handled() }
    if (value == "interpreter") { opts.SetPrintBCHIR(PrintBCHIROption.INTERPRETER); return handled() }
    if (value == "ce-linked") { opts.SetPrintBCHIR(PrintBCHIROption.CE_LINKED); return handled() }
    if (value == "all") { opts.SetPrintBCHIR(PrintBCHIROption.ALL); return handled() }
    return handled(success: false)
}

private func parseSanitizer(opts: GlobalOptions, value: String): ActionResult {
    if (value == "address") { opts.sanitizerType = SanitizerType.ADDRESS; return handled() }
    if (value == "thread") { opts.sanitizerType = SanitizerType.THREAD; return handled() }
    if (value == "hwaddress") { opts.sanitizerType = SanitizerType.HWADDRESS; return handled() }
    return handled(success: false)
}

private func parseStackTraceFormat(opts: GlobalOptions, value: String): ActionResult {
    if (value == "default") { opts.stackTraceFmt = StackTraceFormat.DEFAULT; return handled() }
    if (value == "simple") { opts.stackTraceFmt = StackTraceFormat.SIMPLE; return handled() }
    if (value == "all") { opts.stackTraceFmt = StackTraceFormat.ALL; return handled() }
    return handled(success: false)
}

private func isAsciiDigitsOnly(value: String): Bool {
    for (byte in value.toArray()) {
        if (byte < b'0' || byte > b'9') { return false }
    }
    return true
}

public func TryParseUInt64(value: String): ?UInt64 {
    if (!isAsciiDigitsOnly(value)) { return None }
    return UInt64.tryParse(value, radix: 10)
}

private func parseJobsValue(optionName: String, value: String, clampToHardware!: Bool = true): ?UInt64 {
    let maxLen: Int64 = 9
    if (value.isEmpty()) {
        Errorln(tr("'" + optionName + "' requires a non-empty value.", "'" + optionName + "' 需要非空值。"))
        return None
    }
    if (!isAsciiDigitsOnly(value)) {
        Errorln(tr(
            "'" + optionName + "' only accepts a positive integer number as value.",
            "'" + optionName + "' 的值必须是正整数。"
        ))
        return None
    }
    if (value.size > maxLen) {
        Errorln(tr("'" + optionName + "' gets an invalid number input.", "'" + optionName + "' 收到无效的数字输入。"))
        return None
    }
    let parsedValue = UInt64.tryParse(value, radix: 10) ?? return None
    if (parsedValue < 1u64) {
        Warningln("'" + optionName + "' value must be greater than 0, the compiler will use 1 as the value.")
        return Some(1u64)
    }
    if (clampToHardware) {
        let threadNum = GetHardwareConcurrency()
        if (parsedValue > threadNum) { return Some(threadNum) }
    }
    return Some(parsedValue)
}

private func parseJobs(opts: GlobalOptions, arg: OptionArgInstance, aggressive: Bool): ActionResult {
    if (arg.value.isEmpty() && aggressive) {
        opts.aggressiveParallelCompile = MaybeUInt64()
        opts.aggressiveParallelCompileWithoutArg = true
        return handled()
    }
    let count = parseJobsValue(arg.name, arg.value) ?? return handled(success: false)
    if (aggressive) {
        opts.aggressiveParallelCompile = MaybeUInt64(count)
        opts.aggressiveParallelCompileWithoutArg = false
    } else {
        opts.jobs = MaybeUInt64(count)
    }
    return handled()
}

// All Wasm host profiles accept an optional unknown vendor.
private func ParseWasmTargetTriple(opts: GlobalOptions, parts: Array<String>): Bool {
    let sys = parts[parts.size - 1]
    let vendorOk = parts.size == 2 || (parts.size == 3 && parts[1] == "unknown")
    if (!vendorOk || (sys != "wasi" && sys != "wasip1" && sys != "wasip2" && sys != "wasip3" && sys != "js")) {
        Errorln("The wasm32 target must be one of wasm32-wasi, wasm32-wasip1, wasm32-unknown-wasi, wasm32-unknown-wasip1, wasm32-wasip2, wasm32-unknown-wasip2, wasm32-wasip3, wasm32-unknown-wasip3, wasm32-js, wasm32-unknown-js.")
        return false
    }
    opts.target.arch = ArchType.WASM32
    opts.target.vendor = Vendor.UNKNOWN
    opts.target.os = match (sys) {
        case "js" => OSType.JS
        case "wasip2" => OSType.WASIP2
        case "wasip3" => OSType.WASIP3
        case _ => OSType.WASI
    }
    opts.target.apiLevel = ""
    opts.target.env = EnvironmentType.NOT_AVAILABLE
    return true
}

private func isValidIosVersion(ver: String): Bool {
    if (ver.isEmpty()) { return true }
    var sawDot = false
    var sawDigitInSegment = false
    for (ch in ver.toArray()) {
        if (ch >= b'0' && ch <= b'9') {
            sawDigitInSegment = true
        } else if (ch == b'.' && !sawDot && sawDigitInSegment) {
            sawDot = true
            sawDigitInSegment = false
        } else {
            return false
        }
    }
    return sawDigitInSegment
}

private func parseAppleTargetTriple(opts: GlobalOptions, parts: Array<String>): Bool {
    if (parts.size < 3 || parts[1] != "apple") {
        return false
    }
    if (parts[2] == "darwin") {
        if (parts.size != 3) { return false }
        opts.target.vendor = Vendor.APPLE
        opts.target.os = OSType.DARWIN
        opts.target.apiLevel = ""
        opts.target.env = EnvironmentType.NOT_AVAILABLE
        return true
    }
    if (StartsWith(parts[2], "ios")) {
        let ver = parts[2][3..]
        if (!isValidIosVersion(ver)) { return false }
        if (parts.size == 4 && parts[3] == "simulator") {
            opts.target.vendor = Vendor.APPLE
            opts.target.os = OSType.IOS
            opts.target.apiLevel = if (ver.isEmpty()) { "11" } else { ver }
            opts.target.env = EnvironmentType.SIMULATOR
            return true
        }
        if (parts.size == 3) {
            opts.target.vendor = Vendor.APPLE
            opts.target.os = OSType.IOS
            opts.target.apiLevel = if (ver.isEmpty()) { "11" } else { ver }
            opts.target.env = EnvironmentType.NOT_AVAILABLE
            return true
        }
    }
    return false
}

public func ParseTargetTriple(opts: GlobalOptions, triple: String): Bool {
    let parts = SplitString(triple, "-")
    if (parts.size >= 2 && parts[0] == "wasm32") {
        return ParseWasmTargetTriple(opts, parts)
    }
    if (parts.size != 3 && parts.size != 4) {
        Errorln("The target must be in either form of {ARCH}-{VENDOR}-{SYSTEM}-{ENV} or {ARCH}-{SYSTEM}-{ENV}.")
        return false
    }
    let parsedArch = if (parts[0] == "x86_64") { ArchType.X86_64 }
    else if (parts[0] == "aarch64" || parts[0] == "arm64") { ArchType.AARCH64 }
    else if (parts[0] == "arm") { ArchType.ARM32 }
    else if (parts[0] == "unknown") { ArchType.UNKNOWN }
    else {
        Errorln("The architecture \"" + parts[0] + "\" is not found or supported!")
        return false
    }
    if (parts[1] == "apple") {
        opts.target.arch = parsedArch
        if (parseAppleTargetTriple(opts, parts)) { return true }
        Errorln("The target \"" + triple + "\" is not found or supported!")
        return false
    }
    let osStr = parts[parts.size - 2]
    let parsedOs = if (osStr == "linux") { OSType.LINUX }
    else if (osStr == "windows" || osStr == "w64") { OSType.WINDOWS }
    else if (osStr == "darwin") { OSType.DARWIN }
    else if (osStr == "ios") { OSType.IOS }
    else if (osStr == "unknown") { OSType.UNKNOWN }
    else {
        Errorln("The OS \"" + osStr + "\" is not found or supported!")
        return false
    }
    let envStr = parts[parts.size - 1]
    if ((envStr == "mingw32" && parsedOs != OSType.WINDOWS) ||
        (StartsWith(envStr, "android") && parsedOs != OSType.LINUX)) {
        Errorln("The environment '" + envStr + "' is not supported on '" + osStr + "'.")
        return false
    }
    var parsedEnv = EnvironmentType.NOT_AVAILABLE
    var parsedApi = ""
    if (envStr == "gnu" || envStr == "mingw32") { parsedEnv = EnvironmentType.GNU }
    else if (envStr == "ohos") { parsedEnv = EnvironmentType.OHOS }
    else if (envStr == "android") {
        parsedEnv = EnvironmentType.ANDROID
        parsedApi = MIN_ANDROID_API
        Infoln("ANDROID API level is not suggested in the target. Use API level " + parsedApi +
            " by default.")
    }
    else if (StartsWith(envStr, "android")) {
        let apiStr = envStr["android".size..]
        var allDigits = !apiStr.isEmpty()
        for (ch in apiStr.toArray()) {
            if (ch < b'0' || ch > b'9') {
                allDigits = false
                break
            }
        }
        if (!allDigits) {
            Errorln("The Android API level is illegal. Please use a valid API level which is greater than or equal to 23.")
            return false
        }
        if (let Some(apiLevel) <- UtilsStoi(apiStr)) {
            if (apiLevel < 23 || apiLevel > 10000) {
                Errorln("The Android API level is not supported in the target. Please use a valid API level which is larger than 23.")
                return false
            }
            parsedEnv = EnvironmentType.ANDROID
            parsedApi = apiStr
        } else {
            Errorln("The Android API level is illegal. Please use a valid API level which is greater than or equal to 23.")
            return false
        }
    }
    else if (envStr == "simulator") { parsedEnv = EnvironmentType.SIMULATOR }
    else if (envStr == "") { parsedEnv = EnvironmentType.NOT_AVAILABLE }
    else {
        Errorln("The environment \"" + envStr + "\" is not found or supported!")
        return false
    }
    opts.target.arch = parsedArch
    opts.target.vendor = Vendor.UNKNOWN
    opts.target.os = parsedOs
    opts.target.env = parsedEnv
    opts.target.apiLevel = parsedApi
    return true
}

public func IsPluginName(name: String): Bool {
    if (name.isEmpty()) { return false }
    for (ch in name.toArray()) {
        if (!(ch >= b'a' && ch <= b'z' || ch >= b'A' && ch <= b'Z' ||
            ch >= b'0' && ch <= b'9' || ch == b'_' || ch == b'.' || ch == b'-')) { return false }
    }
    return true
}
