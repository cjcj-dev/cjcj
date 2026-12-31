package cjcj::option

private let EMPTY_VALUES: Array<OptionValue> = Array<OptionValue>()

private func value(
    name: String,
    help: String,
    backends: Array<Backend>,
    groups: Array<Group>
): OptionValue {
    return OptionValue(name, help, backends, groups)
}

internal enum OptionValueKind {
    | NoValues | BackendValue | WarnGroup | DiagnosticValue | EmitChirPhase | ChirMode | SimpleOnOffMode
    | IntegerOverflowMode | SanitizerType | StackTraceFormat | OutputTypeList | CompileTargetList
    | LtoMode | LtoStaticlibFormatValue | BchirPrintMode | MockMode
    | RuntimeABIValue | LangValue | OptRemarksFormat
}

private func optionValues(kind: OptionValueKind): Array<OptionValue> {
    return match (kind) {
        case OptionValueKind.BackendValue => [
            value("llvm", "compile with cjcj backend (default)", [Backend.ALL], [Group.STABLE])
        ]
        case OptionValueKind.WarnGroup => [
            value("all", "", [Backend.ALL], [Group.GLOBAL, Group.STABLE, Group.VISIBLE]),
            value("unused", "", [Backend.ALL], [Group.GLOBAL, Group.STABLE, Group.VISIBLE]),
            value("unused-main", "", [Backend.ALL], [Group.GLOBAL, Group.STABLE, Group.VISIBLE]),
            value("driver-arg", "", [Backend.ALL], [Group.GLOBAL, Group.STABLE, Group.VISIBLE]),
            value("deprecated", "", [Backend.ALL], [Group.GLOBAL, Group.STABLE, Group.VISIBLE]),
            value("unsupport-compile-source", "", [Backend.ALL], [Group.GLOBAL, Group.STABLE, Group.VISIBLE]),
            value("package-import", "", [Backend.ALL], [Group.GLOBAL, Group.STABLE, Group.VISIBLE]),
            value("parser", "", [Backend.ALL], [Group.GLOBAL, Group.STABLE, Group.VISIBLE]),
            value("semantics", "", [Backend.ALL], [Group.GLOBAL, Group.STABLE, Group.VISIBLE]),
            value("interpreter", "", [Backend.ALL], [Group.GLOBAL, Group.STABLE, Group.VISIBLE]),
            value("apilevel-check", "", [Backend.ALL], [Group.GLOBAL, Group.STABLE, Group.VISIBLE]),
            value("unexpected-cfg", "", [Backend.ALL], [Group.GLOBAL, Group.STABLE, Group.VISIBLE])
        ]
        case OptionValueKind.OptRemarksFormat => [
            value("text", "", [Backend.ALL], [Group.STABLE, Group.VISIBLE]),
            value("json", "", [Backend.ALL], [Group.STABLE, Group.VISIBLE])
        ]
        case OptionValueKind.DiagnosticValue => [
            value("json", "", [Backend.ALL], [Group.STABLE, Group.VISIBLE]),
            value("noColor", "", [Backend.ALL], [Group.STABLE, Group.VISIBLE]),
            value("default", "", [Backend.ALL], [Group.STABLE, Group.VISIBLE])
        ]
        case OptionValueKind.LangValue => [
            value("auto", "detect language from the environment", [Backend.ALL], [Group.STABLE, Group.VISIBLE]),
            value("zh", "Chinese diagnostics", [Backend.ALL], [Group.STABLE, Group.VISIBLE]),
            value("en", "English diagnostics", [Backend.ALL], [Group.STABLE, Group.VISIBLE]),
            value("zh-CN", "Chinese diagnostics", [Backend.ALL], [Group.STABLE, Group.VISIBLE]),
            value("zh_CN", "Chinese diagnostics", [Backend.ALL], [Group.STABLE, Group.VISIBLE]),
            value("en-US", "English diagnostics", [Backend.ALL], [Group.STABLE, Group.VISIBLE]),
            value("en_US", "English diagnostics", [Backend.ALL], [Group.STABLE, Group.VISIBLE])
        ]
        case OptionValueKind.EmitChirPhase => [
            value("raw", "emit CHIR before compiler optimization", [Backend.ALL], [Group.STABLE, Group.VISIBLE]),
            value("opt", "emit CHIR after compiler optimization (default)", [Backend.ALL], [Group.STABLE, Group.VISIBLE])
        ]
        case OptionValueKind.ChirMode => [
            value("standard", "", [Backend.ALL], [Group.STABLE, Group.VISIBLE]),
            value("withID", "", [Backend.ALL], [Group.STABLE, Group.VISIBLE]),
            value("all", "", [Backend.ALL], [Group.STABLE, Group.VISIBLE])
        ]
        case OptionValueKind.SimpleOnOffMode => [
            value("on", "", [Backend.ALL], [Group.STABLE, Group.VISIBLE]),
            value("off", "", [Backend.ALL], [Group.STABLE, Group.VISIBLE])
        ]
        case OptionValueKind.IntegerOverflowMode => [
            value("throwing", "", [Backend.ALL], [Group.STABLE, Group.VISIBLE]),
            value("wrapping", "", [Backend.ALL], [Group.STABLE, Group.VISIBLE]),
            value("saturating", "", [Backend.ALL], [Group.STABLE, Group.VISIBLE])
        ]
        case OptionValueKind.SanitizerType => [
            value("address", "enable address sanitizer", [Backend.CJNATIVE], [Group.STABLE, Group.VISIBLE]),
            value("thread", "enable thread sanitizer", [Backend.CJNATIVE], [Group.STABLE, Group.VISIBLE]),
            value(
                "hwaddress",
                "enable hardware-assisted address sanitizer",
                [Backend.CJNATIVE],
                [Group.STABLE, Group.VISIBLE]
            )
        ]
        case OptionValueKind.StackTraceFormat => [
            value("default", "", [Backend.CJNATIVE], [Group.STABLE, Group.VISIBLE]),
            value("simple", "", [Backend.CJNATIVE], [Group.STABLE, Group.VISIBLE]),
            value("all", "", [Backend.CJNATIVE], [Group.STABLE, Group.VISIBLE])
        ]
        case OptionValueKind.OutputTypeList => [
            value("exe", "emit executable (default)", [Backend.CJNATIVE], [Group.STABLE, Group.VISIBLE]),
            value("staticlib", "emit static library", [Backend.CJNATIVE], [Group.STABLE, Group.VISIBLE]),
            value("dylib", "emit dynamic library", [Backend.CJNATIVE], [Group.STABLE, Group.VISIBLE]),
            value("cjo", "emit a package interface without native code", [Backend.CJNATIVE], [Group.VISIBLE]),
            value("chir", "emit partially compiled package", [Backend.CJNATIVE], [Group.VISIBLE]),
            value("obj", "emit obj", [Backend.CJNATIVE], [Group.STABLE, Group.VISIBLE])
        ]
        case OptionValueKind.CompileTargetList => [
            value("exe", "compile executable (default)", [Backend.CJNATIVE], [Group.STABLE, Group.VISIBLE]),
            value("staticlib", "compile static library", [Backend.CJNATIVE], [Group.STABLE, Group.VISIBLE]),
            value("dylib", "compile dynamic library", [Backend.CJNATIVE], [Group.STABLE, Group.VISIBLE])
        ]
        case OptionValueKind.LtoMode => [
            value("full", "", [Backend.CJNATIVE], [Group.STABLE, Group.VISIBLE]),
            value("thin", "", [Backend.CJNATIVE], [Group.STABLE, Group.VISIBLE])
        ]
        case OptionValueKind.RuntimeABIValue => [
            value("legacy-c", "call CJ_MCC_* entry points through their C ABI stubs", [Backend.ALL],
                [Group.GLOBAL, Group.STABLE, Group.VISIBLE]),
            value("cangjie", "call pure-Cangjie runtime functions directly (default on native 64-bit targets)", [Backend.ALL],
                [Group.GLOBAL, Group.STABLE, Group.VISIBLE])
        ]
        case OptionValueKind.LtoStaticlibFormatValue => [
            value("bitcode", "", [Backend.CJNATIVE], [Group.STABLE, Group.VISIBLE]),
            value("native", "", [Backend.CJNATIVE], [Group.STABLE, Group.VISIBLE])
        ]
        case OptionValueKind.BchirPrintMode => [
            value("deserialized", "after deserialisation", [Backend.CJNATIVE], [Group.STABLE]),
            value("linked", "after linkage", [Backend.CJNATIVE], [Group.STABLE]),
            value("chir2bchir", "after chir2bchir", [Backend.CJNATIVE], [Group.STABLE]),
            value("interpreter", "interpretation trace", [Backend.CJNATIVE], [Group.STABLE]),
            value("ce-linked", "const eval after linkage", [Backend.CJNATIVE], [Group.STABLE]),
            value("ce-chir2bchir", "const eval after chir2bchir", [Backend.CJNATIVE], [Group.STABLE]),
            value("all", "all of the above", [Backend.CJNATIVE], [Group.STABLE])
        ]
        case OptionValueKind.MockMode => [
            value("on", "", [Backend.ALL], [Group.STABLE, Group.VISIBLE]),
            value("off", "", [Backend.ALL], [Group.STABLE, Group.VISIBLE]),
            value("runtime-error", "", [Backend.ALL], [Group.STABLE, Group.VISIBLE])
        ]
        case OptionValueKind.NoValues => EMPTY_VALUES
    }
}

// Keep the list of groups in its original order when exposing an OptionInfo.
internal enum OptionGroups {
    | FrontendStable | GlobalStable | GlobalStableVisible | GlobalVisibleStable | GlobalVisible | Global
    | DriverStable | DriverStableVisible | DriverVisible

    func toArray(): Array<Group> {
        return match (this) {
            case FrontendStable => [Group.FRONTEND, Group.STABLE]
            case GlobalStable => [Group.GLOBAL, Group.STABLE]
            case GlobalStableVisible => [Group.GLOBAL, Group.STABLE, Group.VISIBLE]
            case GlobalVisibleStable => [Group.GLOBAL, Group.VISIBLE, Group.STABLE]
            case GlobalVisible => [Group.GLOBAL, Group.VISIBLE]
            case Global => [Group.GLOBAL]
            case DriverStable => [Group.DRIVER, Group.STABLE]
            case DriverStableVisible => [Group.DRIVER, Group.STABLE, Group.VISIBLE]
            case DriverVisible => [Group.DRIVER, Group.VISIBLE]
        }
    }

    func isVisible(): Bool {
        return match (this) {
            case GlobalStableVisible | GlobalVisibleStable | GlobalVisible | DriverStableVisible | DriverVisible => true
            case _ => false
        }
    }

    func isEnabled(frontendMode: Bool): Bool {
        return match (this) {
            case FrontendStable => frontendMode
            case DriverStable | DriverStableVisible | DriverVisible => !frontendMode
            case _ => true
        }
    }
}

internal struct OptionDefinition {
    let name: String
    let alias: String
    let id: ID
    let kind: Kind
    let backend: Backend
    let groups: OptionGroups
    let occurrence: Occurrence
    private let help: String
    private let values: OptionValueKind

    init(name: String, id: ID, kind: Kind, backend: Backend, groups: OptionGroups, help: String,
        alias!: String = "", values!: OptionValueKind = OptionValueKind.NoValues,
        occurrence!: Occurrence = Occurrence.MULTIPLE_OCCURRENCE) {
        this.name = name
        this.alias = alias
        this.id = id
        this.kind = kind
        this.backend = backend
        this.groups = groups
        this.help = help
        this.values = values
        this.occurrence = occurrence
    }

    func makeInfo(): OptionInfo {
        return OptionInfo(name, id, kind, [backend], groups.toArray(), alias, optionValues(values), occurrence, help)
    }
}

@When[env == "ohos"]
private func supportedDefinitions(definitions: Array<OptionDefinition>): Array<OptionDefinition> {
    return definitions[0..definitions.size - 1]
}

@When[env != "ohos"]
private func supportedDefinitions(definitions: Array<OptionDefinition>): Array<OptionDefinition> {
    return definitions
}

internal func CreateOptionDefinitions(): Array<OptionDefinition> {
    let definitions: Array<OptionDefinition> = [
        OptionDefinition("--dump-tokens", ID.DUMP_TOKENS, Kind.FLAG, Backend.ALL,
            OptionGroups.FrontendStable, "Print all of the tokens in one compile unit"),
        OptionDefinition("--dump-symbols", ID.DUMP_SYMBOLS, Kind.FLAG, Backend.ALL,
            OptionGroups.FrontendStable, "Print symbols after semantic analysis"),
        OptionDefinition("--typecheck", ID.TYPE_CHECK, Kind.FLAG, Backend.ALL,
            OptionGroups.FrontendStable, "Parse and check type of input file(s)"),
        OptionDefinition("-d", ID.COMPILE_CJD, Kind.FLAG, Backend.ALL,
            OptionGroups.FrontendStable, "Compile declaration file(s) (.cj.d)"),
        OptionDefinition("--diagnostic-format", ID.DIAG_FORMAT, Kind.SEPARATED, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Diagnostic format. Candidate modes: ",
            values: OptionValueKind.DiagnosticValue, occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--backend", ID.BACKEND_MODE, Kind.SEPARATED, Backend.ALL,
            OptionGroups.GlobalStable, "Specify backend toolchain",
            values: OptionValueKind.BackendValue, occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--scan-dependency", ID.DUMP_DEPENDENT_PACKAGE, Kind.FLAG, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Get the package(s) which the current package depends on"),
        OptionDefinition("--no-sub-pkg", ID.NO_SUB_PACKAGE, Kind.FLAG, Backend.ALL,
            OptionGroups.GlobalStableVisible, "The package doesn't have sub-packages"),
        OptionDefinition("--cfg", ID.CONDITIONAL_COMPILATION_CONFIG, Kind.SEPARATED, Backend.ALL,
            OptionGroups.GlobalStableVisible, "User defined condition to compile"),
        OptionDefinition("--debug-macro", ID.COMPILE_DEBUG_MACRO, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Enable debug macro"),
        OptionDefinition("--parallel-macro-expansion", ID.PARALLEL_MACRO_EXPANSION, Kind.FLAG, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Enable parallel macro expansion"),
        OptionDefinition("-g", ID.COMPILE_DEBUG, Kind.FLAG, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Enable compile debug version target"),
        OptionDefinition("--trimpath", ID.TRIMPATH, Kind.SEPARATED, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Remove a specified path prefix in debuginfo"),
        OptionDefinition("--strip-all", ID.STRIP_ALL, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Strip the symbol table from executable and dynamic library", alias: "-s"),
        OptionDefinition("--no-stacktrace-info", ID.NO_STACKTRACE_INFO, Kind.FLAG, Backend.ALL,
            OptionGroups.GlobalStable, "Do not display the line number and file name information"),
        OptionDefinition("--test", ID.COMPILE_TEST, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Enable compile test"),
        OptionDefinition("--test-only", ID.COMPILE_TESTS_ONLY, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Compile test files only (`<filename>_test.cj`), production parts should be added as a dependency separately"),
        OptionDefinition("--export-for-test", ID.EXPORT_FOR_TESTS, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Export some additional kinds of declaration specifically for using them in tests"),
        OptionDefinition("--mock", ID.MOCK, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Specify whether mock features are enabled, or disabled, or a runtime exception is thrown when trying to use mock features",
            values: OptionValueKind.MockMode, occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--output", ID.OUTPUT_FILE, Kind.SEPARATED, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Specify product name or output directory when compiling a package",
            alias: "-o", occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--output-dir", ID.OUTPUT_DIR, Kind.SEPARATED, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Specify output directory (it affects '--output' option)",
            occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--output-javagen-dir", ID.OUTPUT_JAVA_GEN_DIR, Kind.SEPARATED, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Specify output directory for javagen", occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--objc-interop-output-dir", ID.OUTPUT_OBJC_GEN_DIR, Kind.SEPARATED, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Specify output directory for Objective-C generated sources",
            occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--no-prelude", ID.NO_PRELUDE, Kind.FLAG, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Not import cangjie std.core package by default, only applicable when compiling std.core"),
        OptionDefinition("--freestanding", ID.FREESTANDING, Kind.FLAG, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Compile in freestanding mode without implicit std.core prelude or Cangjie runtime"),
        OptionDefinition("--runtime-abi", ID.RUNTIME_ABI, Kind.SEPARATED, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Specify how generated code calls the Cangjie runtime",
            values: OptionValueKind.RuntimeABIValue, occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--static", ID.STATIC, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Statically link cangjie library"),
        OptionDefinition("--static-std", ID.STATIC_STD, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Statically link packages of the std module"),
        OptionDefinition("--dy-std", ID.DY_STD, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Dynamically link packages of the std module"),
        OptionDefinition("--static-libs", ID.STATIC_LIBS, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Statically link packages of other modules except std"),
        OptionDefinition("--dy-libs", ID.DY_LIBS, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Dynamically link packages of other modules except std"),
        OptionDefinition("--lto", ID.LTO, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Enable LTO to either 'full' or 'thin' (Not available for Windows target)",
            values: OptionValueKind.LtoMode, occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--lto-staticlib-format", ID.LTO_STATICLIB_FORMAT, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.DriverVisible, "Specify the format of static library output in LTO mode. Candidate formats: ",
            values: OptionValueKind.LtoStaticlibFormatValue, occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--compile-as-exe", ID.COMPILE_AS_EXE, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Hide symbols from bitcode files in LTO mode, and only the package init symbols remain visible"),
        OptionDefinition("--lto-keep-pkg-visibility", ID.LTO_KEEP_PKG_VISIBILITY, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Specify packages that remain visible in LTO mode. Use \"\" to hide all packages"),
        OptionDefinition("--experimental-wpd", ID.EXPERIMENTAL_WPD, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverVisible, "Emit whole-program devirtualization type tests on class function table loads (requires '--lto=thin')"),
        OptionDefinition("--fwhole-program-devirt", ID.WPD, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Enable closed-world ThinLTO whole-program devirtualization for classes and interfaces (requires '--lto=thin')",
            alias: "--wpd"),
        OptionDefinition("--opt-remarks", ID.OPT_REMARKS, Kind.FLAG_WITH_ARG, Backend.ALL,
            OptionGroups.GlobalVisibleStable, "Report CHIR optimization decisions as text on stderr or use --opt-remarks=<path> to write a JSON file",
            occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--opt-remarks-format", ID.OPT_REMARKS_FORMAT, Kind.SEPARATED, Backend.ALL,
            OptionGroups.GlobalVisibleStable, "Set the output format for --opt-remarks. Available formats: ",
            values: OptionValueKind.OptRemarksFormat, occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--time-trace", ID.TIME_TRACE, Kind.FLAG_WITH_ARG, Backend.ALL,
            OptionGroups.GlobalVisibleStable, "Write per-phase compilation spans as Chrome Trace Event JSON. --time-trace=<path> sets the file (default: cjc-time-trace.json)",
            occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--profile-compile-time", ID.PROFILE_COMPILE_TIME, Kind.FLAG, Backend.ALL,
            OptionGroups.GlobalVisibleStable, "Write time spent of all phases to <package>.time.prof in the output directory"),
        OptionDefinition("--profile-compile-memory", ID.PROFILE_COMPILE_MEMORY, Kind.FLAG, Backend.ALL,
            OptionGroups.GlobalVisibleStable, "Write memory usage of all phases to <package>.mem.prof in the output directory"),
        OptionDefinition("--enable-eh", ID.ENABLE_EFFECTS, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalVisible, "Enables experimental support for effect handlers"),
        OptionDefinition("--dump-ast", ID.DUMP_AST, Kind.FLAG, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Dump human readable AST when compiling for debug"),
        OptionDefinition("--dump-chir", ID.DUMP_CHIR, Kind.FLAG, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Dump human readable CHIR when compiling for debug"),
        OptionDefinition("--dump-ir", ID.DUMP_IR, Kind.FLAG, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Dump human readable IR"),
        OptionDefinition("--dump-all", ID.DUMP_ALL, Kind.FLAG, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Dump all of AST, CHIR, IR"),
        OptionDefinition("--dump-to-screen", ID.DUMP_TO_SCREEN, Kind.FLAG, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Dump to screen instead of file"),
        OptionDefinition("--debug-annotations", ID.DUMP_ANNOTATIONS_DEBUG, Kind.FLAG, Backend.ALL,
            OptionGroups.GlobalStable, "Debug computing annotations stage"),
        OptionDefinition("--deserialize-chir-and-dump", ID.DESERIALIZE_CHIR_AND_DUMP, Kind.SEPARATED, Backend.ALL,
            OptionGroups.FrontendStable, "Deserialize CHIR and dump CHIL to file", occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--emit-chir", ID.EMIT_CHIR, Kind.FLAG_WITH_ARG, Backend.ALL,
            OptionGroups.GlobalVisibleStable, "emit CHIR serialization file of the specified phase. Candidate phases:",
            values: OptionValueKind.EmitChirPhase, occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--chir-wfc", ID.CHIR_WFC, Kind.SEPARATED, Backend.ALL,
            OptionGroups.GlobalStable, "Well-formedness check for CHIR. Candidate modes: ",
            values: OptionValueKind.SimpleOnOffMode, occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--enable-chir-redundant-getorthrow-elimination", ID.ENABLE_CHIR_REDUNDANT_GETORTHROW_ELIMINATION, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStable, "Enable CHIR redundant GetOrThrow elimination."),
        OptionDefinition("--fchir-constant-propagation", ID.CONST_PROPAGATION, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Enable constant propagation optimizaion in CHIR"),
        OptionDefinition("--fno-chir-constant-propagation", ID.NO_CONST_PROPAGATION, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Disable constant propagation optimizaion in CHIR"),
        OptionDefinition("--fchir-function-inlining", ID.FUNC_INLINING, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Enable function inlining optimizaion in CHIR"),
        OptionDefinition("--fno-chir-function-inlining", ID.NO_FUNC_INLINING, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Disable function inlining optimizaion in CHIR"),
        OptionDefinition("--fno-chir-merge-blocks", ID.NO_CHIR_MERGE_BLOCKS, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Disable merging blocks in CHIR"),
        OptionDefinition("--fchir-devirtualization", ID.DEVIRTUALIZATION, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Enable devirtualization optimizaion in CHIR"),
        OptionDefinition("--fno-chir-devirtualization", ID.NO_DEVIRTUALIZATION, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Disable devirtualization optimizaion in CHIR"),
        OptionDefinition("--fchir-redundant-return-removal", ID.REDUANDANT_RETURN_REMOVAL, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStable, "Enable redundant return removal in CHIR"),
        OptionDefinition("--fno-chir-redundant-return-removal", ID.NO_REDUANDANT_RETURN_REMOVAL, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStable, "Disable redundant return removal in CHIR"),
        OptionDefinition("--fchir-redundant-future-removal", ID.REDUNDANT_FUTURE_REMOVAL, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStable, "Enable redundant future removal in CHIR"),
        OptionDefinition("--fno-chir-redundant-future-removal", ID.NO_REDUNDANT_FUTURE_REMOVAL, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStable, "Disable redundant future removal in CHIR"),
        OptionDefinition("--fchir-redundant-assign-removal", ID.REDUANDANT_ASSIGN_REMOVAL, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStable, "Enable redundant assign removal in CHIR"),
        OptionDefinition("--fno-chir-redundant-assign-removal", ID.NO_REDUANDANT_ASSIGN_REMOVAL, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStable, "Disable redundant assign removal in CHIR"),
        OptionDefinition("--fchir-sroa", ID.SROA_OPT, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStable, "Enable scalar replacement of aggregates in CHIR"),
        OptionDefinition("--fno-chir-sroa", ID.NO_SROA_OPT, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStable, "Disable scalar replacement of aggregates in CHIR"),
        OptionDefinition("--fchir-switch-opt", ID.SWITCH_OPT, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStable, "Enable switch opt optimizaion in CHIR"),
        OptionDefinition("--fchir-letc-folding", ID.LETC_FOLDING, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStable, "Enable letc folding optimizaion in CHIR"),
        OptionDefinition("--fchir-ref-folding", ID.REF_FOLDING, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStable, "Enable ref folding optimizaion in CHIR"),
        OptionDefinition("--fchir-array-lambda", ID.ARRAY_LAMBDA_OPT, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStable, "Enable array lambda optimizaion in CHIR"),
        OptionDefinition("--sanitizer-coverage-inline-8bit-counters", ID.SANCOV_INLINE_8BIT, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Enable sanitizer-coverage-inline-8bit-counters in CHIR"),
        OptionDefinition("--sanitizer-coverage-inline-bool-flag", ID.SANCOV_INLINE_BOOL_FLAG, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Enable sanitizer-coverage-inline-bool-flag in CHIR"),
        OptionDefinition("--sanitizer-coverage-trace-pc-guard", ID.SANCOV_TRACE_PC_GUARD, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Enable sanitizer-coverage-trace-pc-guard in CHIR"),
        OptionDefinition("--sanitizer-coverage-pc-table", ID.SANCOV_PC_TABLE, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Enable sanitizer-coverage-pc-table in CHIR"),
        OptionDefinition("--sanitizer-coverage-stack-depth", ID.SANCOV_STACK_DEPTH, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Enable sanitizer-coverage-stack-depth in CHIR"),
        OptionDefinition("--sanitizer-coverage-trace-compares", ID.SANCOV_TRACE_COMPARES, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Enable sanitizer-coverage-trace-compares in CHIR"),
        OptionDefinition("--sanitizer-coverage-trace-memcmp", ID.SANCOV_TRACE_MEM_COMPARES, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Enable sanitizer-coverage-trace-memcmp in CHIR"),
        OptionDefinition("--sanitizer-coverage-level=0", ID.SANCOV_LEVEL_0, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "sancov level 0"),
        OptionDefinition("--sanitizer-coverage-level=1", ID.SANCOV_LEVEL_1, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "sancov level 1"),
        OptionDefinition("--sanitizer-coverage-level=2", ID.SANCOV_LEVEL_2, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "sancov level 2"),
        OptionDefinition("--sanitizer-coverage-level", ID.SANCOV_LEVEL_CUSTOM, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Set sanitizer-coverage level"),
        OptionDefinition("--disable-sema-vic", ID.DISABLE_SEMA_VIC, Kind.FLAG, Backend.ALL,
            OptionGroups.GlobalStable, "Disable variable initialization check in SEMA"),
        OptionDefinition("--disable-chir-opt", ID.DISABLE_CHIR_OPT, Kind.FLAG, Backend.ALL,
            OptionGroups.GlobalStable, "Disable optimizaion in CHIR"),
        OptionDefinition("--disable-backend-opt", ID.DISABLE_BACKEND_OPT, Kind.FLAG, Backend.ALL,
            OptionGroups.GlobalStable, "Disable optimizaion in Backend"),
        OptionDefinition("--chir-opt-debug", ID.CHIR_OPT_DEBUG, Kind.FLAG, Backend.ALL,
            OptionGroups.GlobalStable, "Debug optimizer"),
        OptionDefinition("--render-chir", ID.RENDER_CHIR, Kind.SEPARATED, Backend.ALL,
            OptionGroups.GlobalStable, "Render CHIR as graph. Candidate modes: ",
            values: OptionValueKind.ChirMode, occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--int-overflow", ID.INT_OVERFLOW_MODE, Kind.SEPARATED, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Specify default integer overflow strategy: ",
            values: OptionValueKind.IntegerOverflowMode, occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--fast-math", ID.FAST_MATH_MODE, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Enable fast-math mode"),
        OptionDefinition("--opt-options", ID.OPT_OPTIONS, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.DriverStable, "Options directly passed to opt, put the value into \"\" when there is space in it",
            occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--llc-options", ID.LLC_OPTIONS, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.DriverStable, "Options directly passed to llc, put the value into \"\" when there is space in it",
            occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--link-option", ID.LINK_OPTION, Kind.SEPARATED, Backend.ALL,
            OptionGroups.DriverStableVisible, "An option directly passed to linker"),
        OptionDefinition("--link-options", ID.LINK_OPTIONS, Kind.SEPARATED, Backend.ALL,
            OptionGroups.DriverStableVisible, "Options directly passed to linker"),
        OptionDefinition("--library-path", ID.LIBRARY_PATH, Kind.SEPARATED, Backend.ALL,
            OptionGroups.DriverStableVisible, "Add directory to library search path", alias: "-L"),
        OptionDefinition("--library", ID.LIBRARY, Kind.SEPARATED, Backend.ALL,
            OptionGroups.DriverStableVisible, "Link library", alias: "-l"),
        OptionDefinition("--set-runtime-rpath", ID.USE_RUNTIME_RPATH, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Add cangjie runtime directory to rpath"),
        OptionDefinition("--toolchain", ID.TOOLCHAIN, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Use toolchain binaries and object files at the given directory", alias: "-B"),
        OptionDefinition("--target", ID.TARGET, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Generate code for the given target platform",
            occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--wasm-threads", ID.WASM_THREADS, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Enable Wasm shared memory and atomics"),
        OptionDefinition("--wasm-async", ID.WASM_ASYNC, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Use Component Model async for wasm32-wasip3 (default for that target)"),
        OptionDefinition("--wasm-tail-call", ID.WASM_TAIL_CALL, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Enable Wasm tail calls"),
        OptionDefinition("--wasm-relaxed-simd", ID.WASM_RELAXED_SIMD, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Enable Wasm relaxed SIMD"),
        OptionDefinition("--wasm-jspi", ID.WASM_JSPI, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Require native WebAssembly JSPI for JavaScript adapters"),
        OptionDefinition("--wasm-stack-switching", ID.WASM_STACK_SWITCHING, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalVisible, "Opt in to unstable multi-stack JSPI runtime support (implies JSPI)"),
        OptionDefinition("--wasm-wide-arithmetic", ID.WASM_WIDE_ARITHMETIC, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Enable Wasm wide arithmetic instructions"),
        OptionDefinition("--wasm-fp16", ID.WASM_FP16, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Enable Wasm half-precision SIMD instructions"),
        OptionDefinition("--wasm-wit", ID.WASM_WIT, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Embed a WIT file or package directory in a wasm32-wasip2 or wasm32-wasip3 component",
            occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--wasm-world", ID.WASM_WORLD, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Select the WIT world from --wasm-wit",
            occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--wasm-adapter", ID.WASM_ADAPTER, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Override the WASI Preview 1 adapter for a wasm32-wasip2 or wasm32-wasip3 component",
            occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--wasm-js-asset", ID.WASM_JS_ASSET, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Include a package-relative JavaScript provider asset"),
        OptionDefinition("--target-cpu", ID.TARGET_CPU, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Select a target CPU (generic, native, x86-64-v2/v3/v4 or LLVM processor name)",
            alias: "-mcpu", occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("-march", ID.TARGET_CPU, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Select a target CPU or ISA level using the same names as --target-cpu",
            occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--target-features", ID.TARGET_FEATURES, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible,
            "Enable or disable target CPU features (comma-separated LLVM +feat/-feat list, e.g. +avx2,-avx512f)"),
        OptionDefinition("--sysroot", ID.SYSROOT, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Set the system root directory under which bin, lib and include can be found",
            occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--output-type", ID.OUTPUT_TYPE, Kind.SEPARATED, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Specify output file type",
            values: OptionValueKind.OutputTypeList, occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--compile-target", ID.COMPILE_TARGET, Kind.SEPARATED, Backend.ALL,
            OptionGroups.DriverStableVisible, "Specify compile target for obj",
            values: OptionValueKind.CompileTargetList, occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("-O0", ID.OPTIMIZATION_0, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Optimization level 0 (default)"),
        OptionDefinition("-O1", ID.OPTIMIZATION_1, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalVisibleStable, "Optimization level 1", alias: "-O"),
        OptionDefinition("-O2", ID.OPTIMIZATION_2, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Optimization level 2"),
        OptionDefinition("-O3", ID.OPTIMIZATION_3, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStable, "Optimization level 3"),
        OptionDefinition("-Os", ID.OPTIMIZATION_S, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Optimization level s, like -O2 with extra optimizations for size"),
        OptionDefinition("-Oz", ID.OPTIMIZATION_Z, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Optimization level z, like -Os but reduces code size further"),
        OptionDefinition("--diff-opt", ID.DIFF_OPT, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Compile at -O0 and the requested level, then compare execution"),
        OptionDefinition("-O", ID.OPTIMIZATION_CUSTOM, Kind.CONTINOUS, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Set Optimization level"),
        OptionDefinition("--opt-pass-options", ID.OPT_PASS_OPTIONS, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.GlobalStable, "Set opt pass options", occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--module-name", ID.MODULE_NAME, Kind.SEPARATED, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Tell compiler name of the module", occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--package", ID.PACKAGE_COMPILE, Kind.FLAG, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Specify package directory to be compiled", alias: "-p"),
        OptionDefinition("--import-path", ID.IMPORT_PATH, Kind.SEPARATED, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Add .cjo search path"),
        OptionDefinition("--plugin", ID.PLUGIN_PATH, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Load a native or WASI compiler plugin (.so, .dylib, .dll, .wasm). Repeatable"),
        OptionDefinition("--plugin-option", ID.PLUGIN_OPTION, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Set a compiler plugin option <id>:<key>=<value>. Repeatable"),
        OptionDefinition("--plugin-arg", ID.PLUGIN_OPTION, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Alias for --plugin-option"),
        OptionDefinition("--common-part-cjo", ID.COMMON_PART_CJO, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.GlobalVisible, "Add .cjo file of package common part"),
        OptionDefinition("--common-part-chir", ID.COMMON_PART_CHIR, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.GlobalVisible, "Add .chir file of package common part"),
        OptionDefinition("--incremental-compile", ID.INCRE_COMPILE, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalVisible, "Enable incremental compilation."),
        OptionDefinition("--incremental-debug", ID.INCRE_DEBUG, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.Global, "Print debug message during incremental compilation."),
        OptionDefinition("--obj-cache-dir", ID.OBJ_CACHE_DIR, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Cache native objects in this directory (overrides CJCJ_OBJ_CACHE_DIR)",
            occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--save-temps", ID.SAVE_TEMPS, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Save intermediate compilation results. <value>: path to save temp files.",
            occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--warn-off", ID.WARN_OFF, Kind.SEPARATED, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Suppress a specific group of warning",
            alias: "-Woff", values: OptionValueKind.WarnGroup),
        OptionDefinition("--warn-on", ID.WARN_ON, Kind.SEPARATED, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Report a specific group of warning", alias: "-Won", values: OptionValueKind.WarnGroup),
        OptionDefinition("--error-count-limit", ID.ERROR_COUNT_LIMIT, Kind.SEPARATED, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Emit specified <number> of errors only. Available options: all, <number> (8 by default)",
            occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--verbose", ID.VERBOSE, Kind.FLAG, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Enable verbose", alias: "-V"),
        OptionDefinition("--version", ID.VERSION, Kind.FLAG, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Print compiler version information ", alias: "-v"),
        OptionDefinition("--help", ID.HELP, Kind.FLAG, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Show usage", alias: "-h"),
        OptionDefinition("--lang", ID.LANG, Kind.SEPARATED, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Select diagnostic language", values: OptionValueKind.LangValue),
        OptionDefinition("--compile-macro", ID.COMPILE_MACRO, Kind.FLAG, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Options to compile the macro define package"),
        OptionDefinition("--coverage", ID.ENABLE_COVERAGE, Kind.FLAG, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Enable coverage"),
        OptionDefinition("--experimental", ID.EXPERIMENTAL, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Enable experimental options"),
        OptionDefinition("--debug-codegen", ID.DEBUG_CODEGEN, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStable, "Debug codeGen mode (execute the codeGen sub-tasks in series and dump debug-ir to file)"),
        OptionDefinition("--jobs", ID.JOBS, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Number of tasks to run at once",
            alias: "-j", occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--aggressive-parallel-compile", ID.AGGRESSIVE_PARALLEL_COMPILE, Kind.FLAG_WITH_ARG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Enable agrressive parallel compile and specify the number of tasks to run at once",
            alias: "--apc", occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--apc-split-num", ID.APC_SPLIT_NUM, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Specify the number of APC partitions independently of the job count",
            occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--sanitize", ID.SANITIZE, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Enable sanitizer: ",
            values: OptionValueKind.SanitizerType, occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--sanitize-set-rpath", ID.SANITIZE_SET_RPATH, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStable, "Add -rpath with cangjie runtime directory to linker flags for sanitizer-enabled product"),
        OptionDefinition("--fobf-string", ID.OBF_STRING, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Enable string literal obfuscation"),
        OptionDefinition("--fno-obf-string", ID.NO_OBF_STRING, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Disable string literal obfuscation"),
        OptionDefinition("--fobf-const", ID.OBF_CONST, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Enable constant literal obfuscation"),
        OptionDefinition("--fno-obf-const", ID.NO_OBF_CONST, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Disable constant literal obfuscation"),
        OptionDefinition("--fobf-layout", ID.OBF_LAYOUT, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Enable code layout obfuscation"),
        OptionDefinition("--fno-obf-layout", ID.NO_OBF_LAYOUT, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Disable code layout obfuscation"),
        OptionDefinition("--fobf-cf-flatten", ID.OBF_CF_FLATTEN, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Enable control flow flatten obfuscation"),
        OptionDefinition("--fno-obf-cf-flatten", ID.NO_OBF_CF_FLATTEN, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Disable control flow flatten obfuscation"),
        OptionDefinition("--fobf-cf-bogus", ID.OBF_CF_BOGUS, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Enable control flow bogus obfuscation"),
        OptionDefinition("--fno-obf-cf-bogus", ID.NO_OBF_CF_BOGUS, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Disable control flow bogus obfuscation"),
        OptionDefinition("--fobf-all", ID.OBF_ALL, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Enable all obfuscations"),
        OptionDefinition("--fobf-export-symbols", ID.OBF_EXPORT_SYMS, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Obfuscate export symbols when layout obfuscation is enabled"),
        OptionDefinition("--fno-obf-export-symbols", ID.NO_OBF_EXPORT_SYMS, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Don't obfuscate export symbols when layout obfuscation is enabled"),
        OptionDefinition("--obf-sym-input-mapping", ID.OBF_SYM_INPUT_MAPPING, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Specify the input files of symbol mapping for layout obfuscation",
            occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--obf-sym-output-mapping", ID.OBF_SYM_OUTPUT_MAPPING, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Specify the output file of symbol mapping for layout obfuscation",
            occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--obf-apply-mapping-file", ID.OBF_MAP_FILE, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Supply user-defined symbol mapping file for layout obfuscation",
            occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--obf-sym-prefix", ID.OBF_SYM_PREFIX, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Specify the prefix of obfuscated symbols for layout obfuscation",
            occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--fobf-source-path", ID.OBF_SOURCE_PATH, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Obfuscate source path of symbols when layout obfuscation is enabled"),
        OptionDefinition("--fno-obf-source-path", ID.NO_OBF_SOURCE_PATH, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Don't obfuscate source path of symbols when layout obfuscation is enabled"),
        OptionDefinition("--fobf-line-number", ID.OBF_LINE_NUMBER, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Obfuscate line number of symbols when layout obfuscation is enabled"),
        OptionDefinition("--fno-obf-line-number", ID.NO_OBF_LINE_NUMBER, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Don't obfuscate line number of symbols when layout obfuscation is enabled"),
        OptionDefinition("--obf-config", ID.OBF_CONFIG, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Specify obfuscation configure file", occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--obf-level", ID.OBF_LEVEL, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Specify obfuscation level. Available value: 1 to 9 (5 by default)",
            occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--obf-seed", ID.OBF_SEED, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Specify random seed for obfuscation algorithm. Available value: <number>",
            occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--interp-const-eval-debug", ID.INTERP_CONST_EVAL_DEBUG, Kind.FLAG, Backend.ALL,
            OptionGroups.GlobalStable, "Enable debug logging in const evaluation"),
        OptionDefinition("--print-bchir", ID.PRINT_BCHIR, Kind.SEPARATED, Backend.ALL,
            OptionGroups.GlobalStable, "Print BCHIR", values: OptionValueKind.BchirPrintMode),
        OptionDefinition("--disable-codegen", ID.DISABLE_CODEGEN, Kind.FLAG, Backend.ALL,
            OptionGroups.GlobalStable, "Disable code generation"),
        OptionDefinition("--disable-reflection", ID.DISABLE_REFLECTION, Kind.FLAG, Backend.ALL,
            OptionGroups.GlobalStableVisible, "Disable reflection"),
        OptionDefinition("--stack-trace-format", ID.STACK_TRACE_FORMAT, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Specify stack trace format",
            values: OptionValueKind.StackTraceFormat, occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--ffunction-sections", ID.FUNC_SECTIONS, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "enable function-sections"),
        OptionDefinition("--fno-function-sections", ID.NO_FUNC_SECTIONS, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "disable function-sections"),
        OptionDefinition("--fdata-sections", ID.DATA_SECTIONS, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "enable data-sections"),
        OptionDefinition("--fno-data-sections", ID.NO_DATA_SECTIONS, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "disable data-sections"),
        OptionDefinition("--gc-sections", ID.GC_SECTIONS, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "enable gc-sections"),
        OptionDefinition("--no-gc-sections", ID.NO_GC_SECTIONS, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "disable gc-sections"),
        OptionDefinition("--pgo-gen", ID.PGO_INSTR_GEN, Kind.FLAG_WITH_ARG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Generate native LLVM instrumentation PGO data", alias: "--fprofile-generate"),
        OptionDefinition("--pgo-instr-gen", ID.PGO_INSTR_GEN, Kind.FLAG_WITH_ARG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "PGO instrumentation"),
        OptionDefinition("--pgo-use", ID.PGO_INSTR_USE, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Use a native LLVM .profdata profile", occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--pgo-instr-use", ID.PGO_INSTR_USE, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Read PGO instrumentation profile", occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--fprofile-sample-use", ID.PGO_SAMPLE_USE, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Use an LLVM sample profile (AutoFDO)",
            occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--emit-relocs", ID.EMIT_RELOCS, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Keep ELF relocations and symbols for post-link analysis", alias: "-q"),
        OptionDefinition("--bolt-relocs", ID.EMIT_RELOCS, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Alias for --emit-relocs. BOLT rewriting can invalidate GC stack maps"),
        OptionDefinition("--basic-block-sections", ID.BASIC_BLOCK_SECTIONS, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Emit basic block address map metadata for code layout ('labels' or 'none')",
            alias: "--fbasic-block-sections", occurrence: Occurrence.SINGLE_OCCURRENCE),
        OptionDefinition("--basic-block-address-map", ID.BASIC_BLOCK_ADDRESS_MAP, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Emit .llvm_bb_addr_map metadata for Propeller/PGO layout (preserves GC stack maps)",
            alias: "--fbasic-block-address-map"),
        OptionDefinition("--discard-eh-frame", ID.DISCARD_EH_FRAME, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.DriverStableVisible, "Discard the eh_frame section"),
        OptionDefinition("--cjcj-disable-mangling-concurrency", ID.DISABLE_MANGLING_CONCURRENCY, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Disable concurrent mangling batches"),
        OptionDefinition("--cjcj-disable-parse-concurrency", ID.CJCJ_DISABLE_PARSE_CONCURRENCY, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Disable concurrent parsing of source files"),
        OptionDefinition("--cjcj-disable-codegen-concurrency", ID.CJCJ_DISABLE_CODEGEN_CONCURRENCY, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Disable concurrent module code generation"),
        OptionDefinition("--cjcj-disable-lowering-concurrency", ID.CJCJ_DISABLE_LOWERING_CONCURRENCY, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Disable concurrent function body lowering"),
        OptionDefinition("--cjcj-disable-generic-concurrency", ID.CJCJ_DISABLE_GENERIC_CONCURRENCY, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Disable concurrent generic AST cloning"),
        OptionDefinition("--runtime-config", ID.RUNTIME_CONFIG, Kind.SEPARATED, Backend.CJNATIVE,
            OptionGroups.GlobalStableVisible, "Embed a runtime configuration as an environment-variable name/value pair"),
        // Keep this entry last. OHOS excludes it from the table.
        OptionDefinition("--enable-local-mode", ID.ENABLE_LOCAL_MODE, Kind.FLAG, Backend.CJNATIVE,
            OptionGroups.GlobalVisible, "Enable local allocation, region lifetime checks, and modal types"),
    ]
    return supportedDefinitions(definitions)
}

public func CreateOptionInfos(): Array<OptionInfo> {
    let definitions = CreateOptionDefinitions()
    return Array<OptionInfo>(definitions.size, { i => definitions[i].makeInfo() })
}
