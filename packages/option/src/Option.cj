package cjcj::option

import cjcj::basic.DEFAULT_POSITION as BasicDefaultPosition
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.tr
import cjcj::utils.AccessResultType as UtilsAccessResultType
import cjcj::utils.CJC_ABORT
import cjcj::utils.CJC_ASSERT
import cjcj::utils.ConcurrencyBudget
import cjcj::utils.FileMode as UtilsFileMode
import cjcj::utils.Out64
import cjcj::utils.OverflowStrategy
import cjcj::utils.Semaphore as UtilsSemaphore
import cjcj::utils.TryParseInt as UtilsTryParseInt
import std.collection.*
import std.core.Option as CoreOption

private let ARGUMENT_IGNORED_SUFFIX: String = " The argument is ignored."
private let CJO_EXTENSION: String = "cjo"
private let BC_EXTENSION: String = "bc"
private let CJ_EXTENSION: String = "cj"
private let CHIR_EXTENSION: String = "chir"
private let ARCHIVE_EXTENSION: String = "a"
private let OBJECT_EXTENSION: String = "o"
private let COFF_OBJECT_EXTENSION: String = "obj"

private func emitOptionDiag(kind: BasicDiagKindRefactor): Unit {
    let diag = BasicDiagnosticEngine()
    diag.DiagnoseRefactor(kind, BasicDefaultPosition).Emit()
}

private func emitOptionDiag(kind: BasicDiagKindRefactor, arg: String, diag!: ?BasicDiagnosticEngine = None): Unit {
    (diag ?? BasicDiagnosticEngine()).DiagnoseRefactor(kind, BasicDefaultPosition, arguments: [arg]).Emit()
}

private func emitOptionDiag(kind: BasicDiagKindRefactor, first: String, second: String): Unit {
    let diag = BasicDiagnosticEngine()
    diag.DiagnoseRefactor(kind, BasicDefaultPosition, arguments: [first, second]).Emit()
}

private func emitOptionDiag(
    kind: BasicDiagKindRefactor,
    first: String,
    second: String,
    third: String,
    fourth: String
): Unit {
    let diag = BasicDiagnosticEngine()
    diag.DiagnoseRefactor(kind, BasicDefaultPosition, arguments: [first, second, third, fourth]).Emit()
}

private func emitDirectoryAccessFailure(path: String, result: UtilsAccessResultType): Unit {
    match (result) {
        case UtilsAccessResultType.NO_PERMISSION => emitOptionDiag(BasicDiagKindRefactor.permission_denied, path)
        case _ => emitOptionDiag(BasicDiagKindRefactor.no_such_directory, path)
    }
}

private func ltoUnsupportedOSName(target: TripleInfo): String {
    let osFamily = target.GetOSFamily()
    if (osFamily == OSType.IOS) { return "iOS" }
    if (osFamily == OSType.DARWIN) { return "Darwin" }
    if (osFamily == OSType.WINDOWS) { return "Windows" }
    return target.OSToString()
}

public class Path {
    public var pathType: PathType
    public var path: String
    public init(pathType: PathType, path: String) {
        this.pathType = pathType
        this.path = path
    }
}

public open class Option {
    public var argList: ArgList
    public init() { argList = ArgList() }
    protected init(argList: ArgList) { this.argList = argList }
    public open func ParseFromArgs(argList: ArgList): Bool {
        this.argList = argList
        return false
    }
}

public class EnvironmentOptions {
    public let allVariables: HashMap<String, String>
    public var cangjieHome: MaybeString
    public let cangjiePaths: ArrayList<String>
    public let libraryPaths: ArrayList<String>
    public let paths: ArrayList<String>
    public var macOSSDKRoot: MaybeString
    public init() {
        allVariables = HashMap<String, String>()
        cangjieHome = MaybeString()
        cangjiePaths = ArrayList<String>()
        libraryPaths = ArrayList<String>()
        paths = ArrayList<String>()
        macOSSDKRoot = MaybeString()
    }

    internal init(other: EnvironmentOptions) {
        allVariables = other.allVariables.clone()
        cangjieHome = MaybeString(other.cangjieHome)
        cangjiePaths = other.cangjiePaths.clone()
        libraryPaths = other.libraryPaths.clone()
        paths = other.paths.clone()
        macOSSDKRoot = MaybeString(other.macOSSDKRoot)
    }
}

public class SanitizerCoverageOptions {
    public var coverageType: SanitizerCoverageType = SanitizerCoverageType.SCK_UNKNOW
    public var traceCmp: Bool = false
    public var traceMemCmp: Bool = false
    public var tracePCGuard: Bool = false
    public var inline8bitCounters: Bool = false
    public var inlineBoolFlag: Bool = false
    public var pcTable: Bool = false
    public var stackDepth: Bool = false
    public init() {}
    public func SetSancovLevel(level: SanitizerCoverageType): Unit { coverageType = level }
    public func IsSancovEnabled(): Bool {
        return traceCmp || traceMemCmp || tracePCGuard || inline8bitCounters || inlineBoolFlag || pcTable || stackDepth
    }
    public func ToSerializedString(): String {
        var result = "coverageType:"
        if (coverageType == SanitizerCoverageType.SCK_UNKNOW) { result += "K" }
        else if (coverageType == SanitizerCoverageType.SCK_NONE) { result += "N" }
        else if (coverageType == SanitizerCoverageType.SCK_FUNCTION) { result += "F" }
        else if (coverageType == SanitizerCoverageType.SCK_BB) { result += "BB" }
        result += ",traceCmp:" + BoolToSerializedString(traceCmp)
        result += ",traceMemCmp" + BoolToSerializedString(traceMemCmp)
        result += ",tracePCGuard:" + BoolToSerializedString(tracePCGuard)
        result += ",inline8bitCounters:" + BoolToSerializedString(inline8bitCounters)
        result += ",inlineBoolFlag:" + BoolToSerializedString(inlineBoolFlag)
        result += ",pcTable:" + BoolToSerializedString(pcTable)
        result += ",stackDepth:" + BoolToSerializedString(stackDepth)
        return result
    }
}

public class OrderedInput {
    public let value: String
    public let index: UInt64
    public init(value: String, index: UInt64) {
        this.value = value
        this.index = index
    }
}

public struct TempFileInfo {
    public var fileName: String
    public var filePath: String
    public var rawPath: String
    public var isFrontendOutput: Bool
    public var isForeignInput: Bool
    public var isPartitionOutput: Bool
    public var cguOptTier: CGUOptTier
    public init(
        fileName!: String = "",
        filePath!: String = "",
        rawPath!: String = "",
        isFrontendOutput!: Bool = false,
        isForeignInput!: Bool = false,
        isPartitionOutput!: Bool = false,
        cguOptTier!: CGUOptTier = CGUOptTier.Hot
    ) {
        this.fileName = fileName
        this.filePath = filePath
        this.rawPath = rawPath
        this.isFrontendOutput = isFrontendOutput
        this.isForeignInput = isForeignInput
        this.isPartitionOutput = isPartitionOutput
        this.cguOptTier = cguOptTier
    }
}

public class CachePathName {
    public let dir: String
    public let file: String
    public init(dir: String, file: String) {
        this.dir = dir
        this.file = file
    }
}

private class CfgPair {
    let key: String
    let value: String
    init(key: String, value: String) {
        this.key = key
        this.value = value
    }
}

private func initPrintBCHIR(): ArrayList<Bool> {
    let ret = ArrayList<Bool>()
    var idx: Int64 = 0
    while (idx < 7) {
        ret.add(false)
        idx++
    }
    return ret
}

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
    var idx: Int64 = 0
    while (idx < values.size) {
        if (values[idx] == flag) {
            values.remove(at: idx)
            return
        }
        idx++
    }
}

private func vectorStrToSerializedString(values: ArrayList<String>, delimiter: String): String {
    var result = ""
    for (value in values) {
        result += value + delimiter
    }
    return result
}

private func appendSortedString(values: ArrayList<String>, value: String): Unit {
    values.add(value)
}

private func joinSortedStrings(values: ArrayList<String>): String {
    let used = ArrayList<Bool>()
    for (_ in 0..values.size) { used.add(false) }
    var result = ""
    var emitted: Int64 = 0
    while (emitted < values.size) {
        var bestIndex: Int64 = -1
        var idx: Int64 = 0
        while (idx < values.size) {
            if (!used[idx] && (bestIndex < 0 || values[idx] < values[bestIndex])) { bestIndex = idx }
            idx++
        }
        if (bestIndex < 0) { break }
        used[bestIndex] = true
        // Length-prefix each name so that different input lists never produce the same key.
        let name = values[bestIndex]
        result += "${name.size}:${name}"
        emitted++
    }
    return result
}

private func containsString(values: ArrayList<String>, target: String): Bool {
    for (value in values) {
        if (value == target) { return true }
    }
    return false
}

private func optionValueBelongsBackend(values: Array<Backend>, target: Backend): Bool {
    for (value in values) {
        if (value == Backend.ALL || value == target) { return true }
    }
    return false
}

private func optionValueBelongsGroup(values: Array<Group>, target: Group): Bool {
    for (value in values) {
        if (value == target) { return true }
    }
    return false
}

private func replaceStrings(target: ArrayList<String>, values: Array<String>): Unit {
    target.clear()
    for (value in values) { target.add(value) }
}

private func copyOrderedInputs(values: ArrayList<OrderedInput>): ArrayList<OrderedInput> {
    let result = ArrayList<OrderedInput>(values.size)
    for (value in values) {
        result.add(OrderedInput(value.value, value.index))
    }
    return result
}

// Upper bound on content-hashed CGUs of one incremental -O2+ package.
public let INCREMENTAL_MICRO_CGU_LIMIT: UInt64 = 24

public open class GlobalOptions <: Option {
    public var frontendMode: Bool = false
    public let environment: EnvironmentOptions
    public var host: TripleInfo
    public var wasmJsInterop: CoreOption<WasmJsInterop> = None
    public var wasmWit: String = ""
    public var wasmWorld: String = ""
    public var wasmAdapter: String = ""
    // On by default for wasm32-wasip3 and rejected everywhere else.
    public var wasmAsync: Bool = false
    public var wasmThreads: Bool = false
    public var wasmTailCall: Bool = false
    public var wasmRelaxedSimd: Bool = false
    public var wasmJspi: Bool = false
    public var wasmStackSwitching: Bool = false
    public var wasmWideArithmetic: Bool = false
    public var wasmFp16: Bool = false
    public let wasmJsAssets: ArrayList<String>
    public var target: TripleInfo
    public let passedWhenKeyValue: HashMap<String, String>
    public let passedWhenCfgPaths: ArrayList<String>
    public let expectedWhenNames: HashSet<String>
    public var checkUnexpectedCfgNames: Bool = false
    public var cangjieHome: String = ""
    public var output: String = "./"
    public var outputDir: MaybeString
    public var enableArktsInterop: Bool = true
    public var outputJavaGenDir: MaybeString
    public var outputObjCGenDir: String = ""
    public let importPaths: ArrayList<String>
    public let pluginPaths: ArrayList<String>
    public let pluginOptions = HashMap<String, HashMap<String, String>>()
    public var pluginFingerprint: String = ""
    public let commonPartCjos: ArrayList<String>
    public let commonPartChirs: ArrayList<String>
    public var enIncrementalCompilation: Bool = false
    public var printIncrementalInfo: Bool = false
    public var objCacheDir: String = ""
    public var compilationCachedPath: String = ""
    private var compilationCacheNamespace = ".cached"
    public var compilationCachedDir: String = ""
    public var compilationCachedFileName: String = ""
    public var executablePath: String = ""
    public var moduleSrcPath: String = ""
    public let packagePaths: ArrayList<String>
    public let srcFiles: ArrayList<String>
    public let inputObjs: ArrayList<String>
    public var inputCjoFile: String = ""
    public let inputPdbaFiles: ArrayList<String>
    public let directBuiltinDependencies: HashSet<String>
    public let indirectBuiltinDependencies: HashSet<String>
    public let frontendOutputFiles: ArrayList<TempFileInfo>
    // Serialized package .cjo outputs to publish next to the built library. Kept separate from
    // frontendOutputFiles, which the backend consumes as bitcode inputs (a .cjo there breaks opt).
    public let cjoOutputFiles: ArrayList<TempFileInfo>
    public let bcInputFiles: ArrayList<String>
    public let bcPackageNames: ArrayList<String>
    public let inputFileOrder: ArrayList<OrderedInput>
    public let inputLibraryOrder: ArrayList<OrderedInput>
    public let inputLinkOptionsOrder: ArrayList<OrderedInput>
    public let inputLinkOptionOrder: ArrayList<OrderedInput>
    public let removedPathPrefix: ArrayList<String>
    public var moduleName: String = ""
    public var compilePackage: Bool = false
    public var compileMacroPackage: Bool = false
    public var enableOutputType: Bool = false
    public var saveTemps: Bool = false
    public var tempFolderPath: String = "."
    public var backend: BackendType = BackendType.CJNATIVE
    public let macroLib: ArrayList<String>
    public var enableVerbose: Bool = false
    public var showUsage: Bool = false
    public var printVersionOnly: Bool = false
    public var experimentalMode: Bool = false
    public var scanDepPkg: Bool = false
    public var noSubPkg: Bool = false
    public var displayLineInfo: Bool = true
    public var enableCompileDebug: Bool = false
    public var enableAddCommentToAst: Bool = false
    public var enableMacroInLSP: Bool = false
    public var enableMacroDebug: Bool = false
    public var enableParallelMacro: Bool = false
    public var enableCompileTest: Bool = false
    public var compileTestsOnly: Bool = false
    public var exportForTest: Bool = false
    public var enableLocalMode: Bool = false

    // Parsed source, semantic lifetime checking and CHIR region placement share one selection.
    public func IsLocalModeAnalysis(): Bool { return enableLocalMode }

    public func SupportsLocalModeLowering(): Bool {
        return !target.IsWasm()
    }

    private func PassedLocalModeApiOn(): Bool {
        for ((key, value) in passedWhenKeyValue) {
            if (key == "local_mode_api" && value == "on") { return true }
        }
        return false
    }

    public var enableEH: Bool = false
    public var mock: MockMode = MockMode.DEFAULT
    public var diagFormat: DiagFormat = DiagFormat.DEFAULT
    public var parseTest: Bool = false
    public var implicitPrelude: Bool = true
    public var freestanding: Bool = false
    // None selects the default of the target. See IsCangjieRuntimeABI.
    public var runtimeABI: ?RuntimeABI = None
    public var enableTimer: Bool = false
    // --time-trace[=<path>]: Chrome Trace Event Format spans of each compilation phase.
    public var enableTimeTrace: Bool = false
    public var timeTracePath: String = ""
    public var enableOptRemarks: Bool = false
    public var optRemarksPath: String = ""
    // An unspecified format selects text on stderr and JSON for files.
    public var optRemarksFormat: String = ""
    public var enableMemoryCollect: Bool = false
    public var linkStaticStd: CoreOption<Bool> = None
    public var ltoMod: LTOMode = LTOMode.NO_LTO
    public var emitStaticLibInLTO: CoreOption<Bool> = None
    public var enableCompileAsExe: Bool = false
    public var ltoHideAllPkgs: Bool = false
    public let ltoVisiblePkgs: ArrayList<String>
    public var outputMode: OutputMode = OutputMode.EXECUTABLE
    public var compileTarget: CompileTarget = CompileTarget.DEFAULT
    public var optimizationLevel: OptimizationLevel = OptimizationLevel.O0
    public var enableDiffOpt: Bool = false
    public var optPassOptions: String = ""
    public var optArg: String = ""
    public var llcArg: String = ""
    public var targetCPU: CoreOption<String> = None
    public var targetFeatures: CoreOption<String> = None
    public let backendCacheExtraArgs: ArrayList<String>
    public let backendCacheInputFiles: ArrayList<String>
    public var enableFuncSections: Bool = false
    public var enableDataSections: Bool = false
    public var enableGcSections: Bool = false
    public var enableHotReload: Bool = false
    public var disableReflection: Bool = false
    public var enablePgoInstrGen: Bool = false
    public var enablePgoInstrUse: Bool = false
    public var pgoProfileFile: String = ""
    public var sampleProfileFile: String = ""
    public var discardEhFrame: Bool = false
    public var disableChirOpt: Bool = false
    public var disableBackendOpt: Bool = false
    public var disableManglingConcurrency: Bool = false
    public var disableParseConcurrency: Bool = false
    public var disableCodegenConcurrency: Bool = false
    public var disableLoweringConcurrency: Bool = false
    public var disableGenericConcurrency: Bool = false
    public let runtimeConfigs: HashMap<String, String>
    public let selectedCHIROpts: ArrayList<OptimizationFlag>
    public var interpreter: Bool = false
    public let printBCHIR: ArrayList<Bool>
    public let interpreterSearchPaths: ArrayList<String>
    public let interpLoadLib: ArrayList<String>
    public let interpreterArgs: ArrayList<String>
    public var interpreterPrintResult: Bool = false
    public var interpFullBchir: Bool = false
    public var interpMainNoLinkage: Bool = false
    public var interpCHIR: Bool = false
    public var constEvalDebug: Bool = false
    public var computeAnnotationsDebug: Bool = false
    public var disableCodeGen: Bool = false
    public var chirDebugOptimizer: Bool = false
    public var chirWFC: Bool = false
    public var chirCC: Bool = false
    public var codegenDebugMode: Bool = false
    public var chirLLVM: Bool = false
    public var chirDeserialize: Bool = false
    public var chirDeserializePath: String = ""
    public var disableSemaVic: Bool = false
    public var enableChirRGetOrThrowE: Bool = false
    public var disableChirMergeBlocks: Bool = false
    // Opt-in Tier-3 ThinLTO whole-program devirtualization (--experimental-wpd / --fwhole-program-devirt).
    public var enableExperimentalWpd: Bool = false
    public var enableWpd: Bool = false
    // Emit .llvm_bb_addr_map metadata (--basic-block-address-map / --basic-block-sections=labels).
    public var enableBasicBlockAddressMap: Bool = false
    public var chirRenderMode: CHIRMode = CHIRMode.NA
    public var strictNumberMode: Bool = false
    public var fastMathMode: Bool = false
    public var enableCoverage: Bool = false
    public var compileCjd: Bool = false
    public var cjdbMode: Bool = false
    public var dumpAST: Bool = false
    public var dumpCHIR: Bool = false
    public var dumpIR: Bool = false
    public var dumpAll: Bool = false
    public var dumpToScreen: Bool = false
    public var sanitizerType: SanitizerType = SanitizerType.NONE
    public var stackTraceFmt: StackTraceFormat = StackTraceFormat.DEFAULT
    public var errorCountLimit: MaybeUInt64
    public var jobs: MaybeUInt64
    public var aggressiveParallelCompile: MaybeUInt64
    public var aggressiveParallelCompileWithoutArg: Bool = false
    public var aggressiveParallelCompileSplitNum: MaybeUInt64
    public var adaptiveOptimizedAPC: Bool = false
    public var adaptiveUnoptimizedAPC: Bool = false
    // Incremental -O2+ builds split into content-hashed micro-CGUs so an edit recompiles only its own CGU.
    public var adaptiveIncrementalAPC: Bool = false
    public var limitDefaultAPCForSmallPackages: Bool = false
    public let bitcodeFilesName: ArrayList<String>
    public let symbolsNeedLocalized: ArrayList<String>
    public let symbolsNeedLocalizedPerPkg: HashMap<String, ArrayList<String>>
    public var overflowStrategy: OverflowStrategy = OverflowStrategy.THROWING
    public var emitCHIRPhase: CandidateEmitCHIRPhase = CandidateEmitCHIRPhase.NA
    public let sancovOption: SanitizerCoverageOptions = SanitizerCoverageOptions()
    public init() {
        super()
        environment = EnvironmentOptions()
        host = TripleInfo()
        wasmJsAssets = ArrayList<String>()
        target = TripleInfo()
        passedWhenKeyValue = HashMap<String, String>()
        passedWhenCfgPaths = ArrayList<String>()
        expectedWhenNames = HashSet<String>()
        outputDir = MaybeString()
        outputJavaGenDir = MaybeString()
        importPaths = ArrayList<String>()
        pluginPaths = ArrayList<String>()
        commonPartCjos = ArrayList<String>()
        commonPartChirs = ArrayList<String>()
        packagePaths = ArrayList<String>()
        srcFiles = ArrayList<String>()
        inputObjs = ArrayList<String>()
        inputPdbaFiles = ArrayList<String>()
        directBuiltinDependencies = HashSet<String>()
        indirectBuiltinDependencies = HashSet<String>()
        frontendOutputFiles = ArrayList<TempFileInfo>()
        cjoOutputFiles = ArrayList<TempFileInfo>()
        bcInputFiles = ArrayList<String>()
        bcPackageNames = ArrayList<String>()
        inputFileOrder = ArrayList<OrderedInput>()
        inputLibraryOrder = ArrayList<OrderedInput>()
        inputLinkOptionsOrder = ArrayList<OrderedInput>()
        inputLinkOptionOrder = ArrayList<OrderedInput>()
        removedPathPrefix = ArrayList<String>()
        macroLib = ArrayList<String>()
        ltoVisiblePkgs = ArrayList<String>()
        backendCacheExtraArgs = ArrayList<String>()
        backendCacheInputFiles = ArrayList<String>()
        runtimeConfigs = HashMap<String, String>()
        selectedCHIROpts = ArrayList<OptimizationFlag>()
        printBCHIR = initPrintBCHIR()
        interpreterSearchPaths = ArrayList<String>()
        interpLoadLib = ArrayList<String>()
        interpreterArgs = ArrayList<String>()
        errorCountLimit = MaybeUInt64(8u64)
        jobs = MaybeUInt64()
        aggressiveParallelCompile = MaybeUInt64()
        aggressiveParallelCompileSplitNum = MaybeUInt64()
        bitcodeFilesName = ArrayList<String>()
        symbolsNeedLocalized = ArrayList<String>()
        symbolsNeedLocalizedPerPkg = HashMap<String, ArrayList<String>>()
    }

    // C++: Driver.cpp:211 copies the GlobalOptions base subobject by value. The implicitly generated
    // copy operation covers every field declared by Option.h:285-1245.
    public init(other: GlobalOptions) {
        super(other.argList)
        frontendMode = other.frontendMode
        environment = EnvironmentOptions(other.environment)
        host = TripleInfo(other.host)
        target = TripleInfo(other.target)
        wasmJsInterop = other.wasmJsInterop
        wasmWit = other.wasmWit
        wasmWorld = other.wasmWorld
        wasmAdapter = other.wasmAdapter
        wasmAsync = other.wasmAsync
        wasmThreads = other.wasmThreads
        wasmTailCall = other.wasmTailCall
        wasmRelaxedSimd = other.wasmRelaxedSimd
        wasmJspi = other.wasmJspi
        wasmStackSwitching = other.wasmStackSwitching
        wasmWideArithmetic = other.wasmWideArithmetic
        wasmFp16 = other.wasmFp16
        wasmJsAssets = other.wasmJsAssets.clone()
        passedWhenKeyValue = other.passedWhenKeyValue.clone()
        passedWhenCfgPaths = other.passedWhenCfgPaths.clone()
        expectedWhenNames = other.expectedWhenNames.clone()
        checkUnexpectedCfgNames = other.checkUnexpectedCfgNames
        cangjieHome = other.cangjieHome
        output = other.output
        outputDir = MaybeString(other.outputDir)
        enableArktsInterop = other.enableArktsInterop
        outputJavaGenDir = MaybeString(other.outputJavaGenDir)
        outputObjCGenDir = other.outputObjCGenDir
        importPaths = other.importPaths.clone()
        pluginPaths = other.pluginPaths.clone()
        for ((id, values) in other.pluginOptions) { pluginOptions[id] = values.clone() }
        pluginFingerprint = other.pluginFingerprint
        commonPartCjos = other.commonPartCjos.clone()
        commonPartChirs = other.commonPartChirs.clone()
        enIncrementalCompilation = other.enIncrementalCompilation
        printIncrementalInfo = other.printIncrementalInfo
        objCacheDir = other.objCacheDir
        compilationCachedPath = other.compilationCachedPath
        compilationCacheNamespace = other.compilationCacheNamespace
        compilationCachedDir = other.compilationCachedDir
        compilationCachedFileName = other.compilationCachedFileName
        executablePath = other.executablePath
        moduleSrcPath = other.moduleSrcPath
        packagePaths = other.packagePaths.clone()
        srcFiles = other.srcFiles.clone()
        inputObjs = other.inputObjs.clone()
        inputCjoFile = other.inputCjoFile
        inputPdbaFiles = other.inputPdbaFiles.clone()
        directBuiltinDependencies = other.directBuiltinDependencies.clone()
        indirectBuiltinDependencies = other.indirectBuiltinDependencies.clone()
        frontendOutputFiles = other.frontendOutputFiles.clone()
        cjoOutputFiles = other.cjoOutputFiles.clone()
        bcInputFiles = other.bcInputFiles.clone()
        bcPackageNames = other.bcPackageNames.clone()
        inputFileOrder = copyOrderedInputs(other.inputFileOrder)
        inputLibraryOrder = copyOrderedInputs(other.inputLibraryOrder)
        inputLinkOptionsOrder = copyOrderedInputs(other.inputLinkOptionsOrder)
        inputLinkOptionOrder = copyOrderedInputs(other.inputLinkOptionOrder)
        removedPathPrefix = other.removedPathPrefix.clone()
        moduleName = other.moduleName
        compilePackage = other.compilePackage
        compileMacroPackage = other.compileMacroPackage
        enableOutputType = other.enableOutputType
        saveTemps = other.saveTemps
        tempFolderPath = other.tempFolderPath
        backend = other.backend
        macroLib = other.macroLib.clone()
        enableVerbose = other.enableVerbose
        showUsage = other.showUsage
        printVersionOnly = other.printVersionOnly
        experimentalMode = other.experimentalMode
        scanDepPkg = other.scanDepPkg
        noSubPkg = other.noSubPkg
        displayLineInfo = other.displayLineInfo
        enableCompileDebug = other.enableCompileDebug
        enableAddCommentToAst = other.enableAddCommentToAst
        enableMacroInLSP = other.enableMacroInLSP
        enableMacroDebug = other.enableMacroDebug
        enableParallelMacro = other.enableParallelMacro
        enableCompileTest = other.enableCompileTest
        compileTestsOnly = other.compileTestsOnly
        exportForTest = other.exportForTest
        enableLocalMode = other.enableLocalMode
        enableEH = other.enableEH
        mock = other.mock
        diagFormat = other.diagFormat
        parseTest = other.parseTest
        implicitPrelude = other.implicitPrelude
        freestanding = other.freestanding
        runtimeABI = other.runtimeABI
        enableTimer = other.enableTimer
        enableTimeTrace = other.enableTimeTrace
        timeTracePath = other.timeTracePath
        enableOptRemarks = other.enableOptRemarks
        optRemarksPath = other.optRemarksPath
        optRemarksFormat = other.optRemarksFormat
        enableMemoryCollect = other.enableMemoryCollect
        linkStaticStd = other.linkStaticStd
        ltoMod = other.ltoMod
        emitStaticLibInLTO = other.emitStaticLibInLTO
        enableCompileAsExe = other.enableCompileAsExe
        ltoHideAllPkgs = other.ltoHideAllPkgs
        ltoVisiblePkgs = other.ltoVisiblePkgs.clone()
        outputMode = other.outputMode
        compileTarget = other.compileTarget
        optimizationLevel = other.optimizationLevel
        enableDiffOpt = other.enableDiffOpt
        optPassOptions = other.optPassOptions
        optArg = other.optArg
        llcArg = other.llcArg
        targetCPU = other.targetCPU
        targetFeatures = other.targetFeatures
        backendCacheExtraArgs = other.backendCacheExtraArgs.clone()
        backendCacheInputFiles = other.backendCacheInputFiles.clone()
        enableFuncSections = other.enableFuncSections
        enableDataSections = other.enableDataSections
        enableGcSections = other.enableGcSections
        enableHotReload = other.enableHotReload
        disableReflection = other.disableReflection
        enablePgoInstrGen = other.enablePgoInstrGen
        enablePgoInstrUse = other.enablePgoInstrUse
        pgoProfileFile = other.pgoProfileFile
        sampleProfileFile = other.sampleProfileFile
        discardEhFrame = other.discardEhFrame
        disableChirOpt = other.disableChirOpt
        disableBackendOpt = other.disableBackendOpt
        disableManglingConcurrency = other.disableManglingConcurrency
        disableParseConcurrency = other.disableParseConcurrency
        disableCodegenConcurrency = other.disableCodegenConcurrency
        disableLoweringConcurrency = other.disableLoweringConcurrency
        disableGenericConcurrency = other.disableGenericConcurrency
        runtimeConfigs = other.runtimeConfigs.clone()
        selectedCHIROpts = other.selectedCHIROpts.clone()
        interpreter = other.interpreter
        printBCHIR = other.printBCHIR.clone()
        interpreterSearchPaths = other.interpreterSearchPaths.clone()
        interpLoadLib = other.interpLoadLib.clone()
        interpreterArgs = other.interpreterArgs.clone()
        interpreterPrintResult = other.interpreterPrintResult
        interpFullBchir = other.interpFullBchir
        interpMainNoLinkage = other.interpMainNoLinkage
        interpCHIR = other.interpCHIR
        constEvalDebug = other.constEvalDebug
        computeAnnotationsDebug = other.computeAnnotationsDebug
        disableCodeGen = other.disableCodeGen
        chirDebugOptimizer = other.chirDebugOptimizer
        chirWFC = other.chirWFC
        chirCC = other.chirCC
        codegenDebugMode = other.codegenDebugMode
        chirLLVM = other.chirLLVM
        chirDeserialize = other.chirDeserialize
        chirDeserializePath = other.chirDeserializePath
        disableSemaVic = other.disableSemaVic
        enableChirRGetOrThrowE = other.enableChirRGetOrThrowE
        disableChirMergeBlocks = other.disableChirMergeBlocks
        enableExperimentalWpd = other.enableExperimentalWpd
        enableWpd = other.enableWpd
        enableBasicBlockAddressMap = other.enableBasicBlockAddressMap
        chirRenderMode = other.chirRenderMode
        strictNumberMode = other.strictNumberMode
        fastMathMode = other.fastMathMode
        enableCoverage = other.enableCoverage
        compileCjd = other.compileCjd
        cjdbMode = other.cjdbMode
        dumpAST = other.dumpAST
        dumpCHIR = other.dumpCHIR
        dumpIR = other.dumpIR
        dumpAll = other.dumpAll
        dumpToScreen = other.dumpToScreen
        sanitizerType = other.sanitizerType
        stackTraceFmt = other.stackTraceFmt
        errorCountLimit = MaybeUInt64(other.errorCountLimit)
        jobs = MaybeUInt64(other.jobs)
        aggressiveParallelCompile = MaybeUInt64(other.aggressiveParallelCompile)
        aggressiveParallelCompileWithoutArg = other.aggressiveParallelCompileWithoutArg
        aggressiveParallelCompileSplitNum = MaybeUInt64(other.aggressiveParallelCompileSplitNum)
        adaptiveOptimizedAPC = other.adaptiveOptimizedAPC
        adaptiveUnoptimizedAPC = other.adaptiveUnoptimizedAPC
        adaptiveIncrementalAPC = other.adaptiveIncrementalAPC
        limitDefaultAPCForSmallPackages = other.limitDefaultAPCForSmallPackages
        bitcodeFilesName = other.bitcodeFilesName.clone()
        symbolsNeedLocalized = other.symbolsNeedLocalized.clone()
        symbolsNeedLocalizedPerPkg = HashMap<String, ArrayList<String>>()
        for ((key, values) in other.symbolsNeedLocalizedPerPkg) {
            symbolsNeedLocalizedPerPkg.add(key, values.clone())
        }
        overflowStrategy = other.overflowStrategy
        emitCHIRPhase = other.emitCHIRPhase
        sancovOption.coverageType = other.sancovOption.coverageType
        sancovOption.traceCmp = other.sancovOption.traceCmp
        sancovOption.traceMemCmp = other.sancovOption.traceMemCmp
        sancovOption.tracePCGuard = other.sancovOption.tracePCGuard
        sancovOption.inline8bitCounters = other.sancovOption.inline8bitCounters
        sancovOption.inlineBoolFlag = other.sancovOption.inlineBoolFlag
        sancovOption.pcTable = other.sancovOption.pcTable
        sancovOption.stackDepth = other.sancovOption.stackDepth
    }

    public override func ParseFromArgs(argList: ArgList): Bool {
        this.argList = argList
        let delayed = ArrayList<OptionArgInstance>()
        var rawArgIndex: UInt64 = 0u64
        var skipParsing = false
        for (entry in argList.entries) {
            CollectOrderedInputFiles(entry, rawArgIndex)
            rawArgIndex++
            if (entry.argInstanceType == ArgInstanceType.Input) {
                argList.AddInput(argList.inputArgs[entry.index].value)
            } else {
                let opt = argList.optionArgs[entry.index]
                let pre = ParsePreAction(this, opt)
                if (pre.handled) {
                    OccurrenceCheck(opt, argList)
                    DeprecatedOptionCheck(opt)
                    if (!pre.success) { return false }
                    skipParsing = skipParsing || pre.skipParsing
                } else {
                    delayed.add(opt)
                }
            }
        }
        if (skipParsing) { return true }
        for (opt in delayed) {
            if (!TryParseOption(opt, argList)) { return false }
        }
        if (!ProcessInputs(argList.GetInputs())) { return false }
        if (!PerformPostActions()) { return false }
        return true
    }

    protected open func ParseOption(arg: OptionArgInstance): CoreOption<Bool> {
        let result = ParseAction(this, arg)
        if (!result.handled) { return None }
        return Some(result.success)
    }

    private func ErrorExperimentalOption(argName: String): Unit {
        Errorln(tr(
            argName + " is an experimental feature. \"--experimental\" option is required to enable experimental features.",
            argName + " 是实验性功能。启用实验性功能需要使用 \"--experimental\" 选项。"
        ))
    }

    private func TryParseOption(arg: OptionArgInstance, argList: ArgList): Bool {
        if (CANGJIE_VISIBLE_OPTIONS_ONLY && !arg.info.BelongsGroup(Group.VISIBLE)) {
            return false
        }
        if (!experimentalMode && !arg.info.BelongsGroup(Group.STABLE)) {
            ErrorExperimentalOption(arg.str)
            return false
        }
        if (!arg.info.values.isEmpty()) {
            var matchedValue: CoreOption<OptionValue> = None
            for (optionValue in arg.info.values) {
                if (optionValue.value == arg.value &&
                    optionValueBelongsBackend(optionValue.backends, GetOptionsBackend())) {
                    matchedValue = Some(optionValue)
                    break
                }
            }
            if (let Some(optionValue) <- matchedValue) {
                if (CANGJIE_VISIBLE_OPTIONS_ONLY && !optionValueBelongsGroup(optionValue.groups, Group.VISIBLE)) {
                    Errorln(tr(
                        "invalid value: '" + optionValue.value + "'",
                        "值无效：'" + optionValue.value + "'"
                    ))
                    return false
                }
                if (!experimentalMode && !optionValueBelongsGroup(optionValue.groups, Group.STABLE)) {
                    ErrorExperimentalOption(arg.str)
                    return false
                }
            }
        }
        DeprecatedOptionCheck(arg)
        match (ParseOption(arg)) {
            case Some(success) =>
                OccurrenceCheck(arg, argList)
                return success
            case None =>
                // Every recognized option must have a handler.
                CJC_ASSERT(false)
                throw NoneValueException()
        }
    }

    private func DeprecatedOptionCheck(arg: OptionArgInstance): Unit {
        let id = arg.info.GetID()
        if (id == ID.STATIC_LIBS || id == ID.DY_LIBS || id == ID.COMPILE_AS_EXE) {
            emitOptionDiag(BasicDiagKindRefactor.driver_deprecated_option, arg.str, "")
        }
    }

    private func CollectOrderedInputFiles(entry: ArgListEntry, index: UInt64): Unit {
        if (entry.argInstanceType == ArgInstanceType.Input) {
            inputFileOrder.add(OrderedInput(argList.inputArgs[entry.index].value, index))
        } else {
            let opt = argList.optionArgs[entry.index]
            if (opt.info.GetID() == ID.LIBRARY) {
                inputLibraryOrder.add(OrderedInput(opt.value, index))
            } else if (opt.info.GetID() == ID.LINK_OPTION) {
                inputLinkOptionOrder.add(OrderedInput(opt.value, index))
            } else if (opt.info.GetID() == ID.LINK_OPTIONS) {
                inputLinkOptionsOrder.add(OrderedInput(opt.value, index))
            }
        }
    }

    private func ReplaceInputFileName(oldName: String, newName: String): Unit {
        var idx: Int64 = 0
        while (idx < inputFileOrder.size) {
            let oldInput = inputFileOrder[idx]
            if (oldInput.value == oldName) {
                inputFileOrder[idx] = OrderedInput(newName, oldInput.index)
            }
            idx++
        }
    }

    private func OccurrenceCheck(arg: OptionArgInstance, argList: ArgList): Unit {
        if (argList.IsSpecified(arg.info.GetID()) &&
            arg.info.GetOccurrenceType() == Occurrence.SINGLE_OCCURRENCE && !argList.IsWarned(arg.info.GetID())) {
            var name = arg.info.GetName()
            if (!arg.info.GetAlias().isEmpty()) { name += "' or '" + arg.info.GetAlias() }
            Warningln("'" + name + "' is specified multiple times. The last one is chosen.")
            argList.MarkWarned(arg.info.GetID())
        }
        argList.MarkSpecified(arg)
    }

    public func GenerateFrontendOptions(): Array<String> {
        let out = ArrayList<String>()
        var outputIndex: Int64 = -1
        for (i in 0..=argList.entries.size) {
            if (i == argList.endOfOptions) {
                outputIndex = out.size
                out.add("--")
            }
            if (i == argList.entries.size) { break }
            let entry = argList.entries[i]
            if (entry.argInstanceType == ArgInstanceType.Input) {
                out.add(argList.inputArgs[entry.index].value)
            } else {
                let opt = argList.optionArgs[entry.index]
                if (opt.info.GetID() != ID.OUTPUT_FILE && !opt.info.BelongsGroup(Group.DRIVER)) {
                    if (opt.argType == ArgType.PartiallyParsed) {
                        out.add(opt.name)
                        out.add(opt.value)
                    } else {
                        out.add(opt.str)
                    }
                }
            }
        }
        let multiBC = (aggressiveParallelCompile.ToOption() ?? 0u64) > 1u64
        if (!frontendOutputFiles.isEmpty() && !multiBC) {
            if (outputIndex < 0) { outputIndex = out.size }
            out.add("-o", at: outputIndex)
            out.add(frontendOutputFiles[0].filePath, at: outputIndex + 1)
        }
        return out.toArray()
    }

    public func SetOptimizationLevel(level: OptimizationLevel): Bool {
        optimizationLevel = level
        if (enumIndex(level) >= enumIndex(OptimizationLevel.O2)) {
            addOptimizationFlag(selectedCHIROpts, OptimizationFlag.CONST_PROPAGATION)
            addOptimizationFlag(selectedCHIROpts, OptimizationFlag.LETC_FOLDING)
            addOptimizationFlag(selectedCHIROpts, OptimizationFlag.REF_FOLDING)
            addOptimizationFlag(selectedCHIROpts, OptimizationFlag.REF_TO_LETC)
            addOptimizationFlag(selectedCHIROpts, OptimizationFlag.REDUNDANT_RETURNS)
            addOptimizationFlag(selectedCHIROpts, OptimizationFlag.REDUNDANT_FUTURE)
            addOptimizationFlag(selectedCHIROpts, OptimizationFlag.FUNC_INLINING)
            addOptimizationFlag(selectedCHIROpts, OptimizationFlag.DEVIRTUALIZATION)
            addOptimizationFlag(selectedCHIROpts, OptimizationFlag.ARRAY_LAMBDA_OPT)
            addOptimizationFlag(selectedCHIROpts, OptimizationFlag.SROA_OPT)
            addOptimizationFlag(selectedCHIROpts, OptimizationFlag.SWITCH_OPT)
            addOptimizationFlag(selectedCHIROpts, OptimizationFlag.VALUE_RANGE_ANALYSIS)
            addOptimizationFlag(selectedCHIROpts, OptimizationFlag.REDUNDANT_LOAD)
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
    public open func IsObfuscationEnabled(): Bool { return false }
    public open func ReprocessObfuseOption(): Bool { return true }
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

    public func ReadPathsFromEnvironmentVars(environmentVars: HashMap<String, String>): Unit {
        environment.allVariables.clear()
        for ((key, value) in environmentVars) {
            environment.allVariables.add(key, value)
        }
        if (let Some(value) <- environmentVars.get("CANGJIE_PATH")) {
            replaceStrings(environment.cangjiePaths, SplitEnvironmentPaths(value))
        }
        if (let Some(value) <- environmentVars.get("CANGJIE_HOME")) {
            environment.cangjieHome = MaybeString(GetAbsPath(value))
        }
        if (let Some(value) <- environmentVars.get("LIBRARY_PATH")) {
            replaceStrings(environment.libraryPaths, SplitEnvironmentPaths(value))
        }
        if (let Some(value) <- environmentVars.get("PATH")) {
            replaceStrings(environment.paths, SplitEnvironmentPaths(value))
        }
        if (let Some(value) <- environmentVars.get("SDKROOT")) {
            environment.macOSSDKRoot = MaybeString(GetAbsPath(value))
        }
    }

    public func GetCangjieLibHostPathName(): String {
        var name = host.OSToString()
        if (host.env == EnvironmentType.OHOS) { name += "_" + host.EnvironmentToString() }
        return name + "_" + host.ArchToString() + "_" + BackendToString(backend)
    }

    public func GetCangjieLibTargetPathName(): String {
        if (target.IsWasm()) {
            return target.ArchToString() + "_" + target.OSToString() + "_" + BackendToString(backend)
        }
        var name = target.OSToString()
        if (target.env != EnvironmentType.GNU && target.env != EnvironmentType.NOT_AVAILABLE) {
            var envName = target.EnvironmentToString()
            if (target.env == EnvironmentType.ANDROID && target.ArchToString() != "arm" &&
                !target.apiLevel.isEmpty() && envName.size >= target.apiLevel.size) {
                envName = envName[0..envName.size - target.apiLevel.size]
            }
            name += "_" + envName
        }
        return name + "_" + target.ArchToString() + "_" + BackendToString(backend)
    }

    public func SetCompilationCachedPath(): Unit {
        if (let Some(dir) <- outputDir.ToOption()) {
            compilationCachedPath = dir
        } else if (IsDir(output)) {
            compilationCachedPath = output
        } else {
            compilationCachedPath = GetDirPath(output)
        }
        CJC_ASSERT(!compilationCachedPath.isEmpty())
        compilationCacheNamespace = ".cached"
        if (target.IsWasm() && enIncrementalCompilation) {
            if (let Some(identity) <- GetWasmToolchainIdentity(cangjieHome, GetCangjieLibTargetPathName())) {
                compilationCacheNamespace = ".cached-wasm-" + identity
            } else {
                enIncrementalCompilation = false
                Warningln("The wasm toolchain identity (lib/" + GetCangjieLibTargetPathName() +
                    "/wasm-toolchain.id) is missing; compiling without the incremental cache.")
            }
        }
    }

    public func GetCacheRelativeFilePath(filePath: String): String {
        if (compilationCachedPath.isEmpty()) { return GetFileName(filePath) }
        let absFilePath = GetAbsPath(filePath) ?? return GetFileName(filePath)
        return GetRelativePath(JoinPath(compilationCachedPath, ""), absFilePath) ?? GetFileName(filePath)
    }

    public func GenerateNamesOfCachedDirAndFile(fullPackageName: String): CachePathName {
        var fileName = ""
        if (compilePackage) {
            fileName = fullPackageName
        } else {
            let sortedSrcFiles = ArrayList<String>()
            for (srcFile in srcFiles) {
                appendSortedString(sortedSrcFiles, GetCacheRelativeFilePath(srcFile))
            }
            fileName = joinSortedStrings(sortedSrcFiles)
        }
        let folder = JoinPath(compilationCachedPath, compilationCacheNamespace)
        return CachePathName(folder, StableHashString(fileName))
    }

    public func GenerateCachedPathName(fullPackageName: String, extension: String): String {
        let names = GenerateNamesOfCachedDirAndFile(fullPackageName)
        if (!FileExist(names.dir)) { let _ = CreateDirectory(names.dir) }
        return JoinPath(names.dir, names.file + extension)
    }

    public func GenerateCachedPathNameForCodeGen(subModuleName: String, extension: String): String {
        let hashedFileName = if (codegenDebugMode) { subModuleName } else { StableHashString(subModuleName) }
        let folder = JoinPath(compilationCachedPath, compilationCacheNamespace)
        if (!FileExist(folder)) { let _ = CreateDirectory(folder) }
        return JoinPath(folder, hashedFileName + extension)
    }

    public func GetHashedObjFileName(objFileName: String): String {
        return JoinPath(compilationCachedDir, StableHashString(compilationCachedFileName + objFileName))
    }

    public func GetHashedObjFileNameForPackage(fullPackageName: String, objFileName: String): String {
        let names = GenerateNamesOfCachedDirAndFile(fullPackageName)
        return JoinPath(names.dir, StableHashString(names.file + objFileName))
    }

    public func UpdateCachedDirName(fullPackageName: String): Unit {
        let names = GenerateNamesOfCachedDirAndFile(fullPackageName)
        compilationCachedDir = names.dir
        compilationCachedFileName = names.file
    }

    // Keep the MaybeString overloads for callers that use hasValue and value.
    public func CheckDirectoryPath(path: String): MaybeString {
        return MaybeString(CheckedDirectoryPath(path))
    }

    public static func ValidateInputFilePath(path: String, notFoundError: BasicDiagKindRefactor): MaybeString {
        return MaybeString(ValidateInputFilePath(path, notFoundError, None))
    }

    internal func CheckedDirectoryPath(path: String): ?String {
        if (!FileExist(path)) {
            emitOptionDiag(BasicDiagKindRefactor.driver_warning_no_such_directory, path, ARGUMENT_IGNORED_SUFFIX)
            return None
        }
        if (!IsDir(path)) {
            emitOptionDiag(BasicDiagKindRefactor.driver_warning_not_a_directory, path, ARGUMENT_IGNORED_SUFFIX)
            return None
        }
        let absPath = GetAbsPath(path)
        if (absPath.isNone()) {
            emitOptionDiag(BasicDiagKindRefactor.driver_warning_invalid_path, path, ARGUMENT_IGNORED_SUFFIX)
        }
        return absPath
    }

    public func ValidateDirectoryPath(path: String, mode!: UtilsFileMode = UtilsFileMode.FM_EXIST): ?String {
        let accessResult = AccessFileWithResult(path, mode)
        if (!IsAccessOK(accessResult)) {
            emitDirectoryAccessFailure(path, accessResult)
            return None
        }
        if (!IsDir(path)) {
            emitOptionDiag(BasicDiagKindRefactor.not_a_directory, path)
            return None
        }
        if (mode == UtilsFileMode.FM_WRITE) {
            let execResult = AccessFileWithResult(path, UtilsFileMode.FM_EXE)
            if (!IsAccessOK(execResult)) {
                emitDirectoryAccessFailure(path, execResult)
                return None
            }
        }
        let absPath = GetAbsPath(path)
        if (absPath.isNone()) {
            emitOptionDiag(BasicDiagKindRefactor.invalid_path, path)
        }
        return absPath
    }

    public func CheckInputFilePath(path: String): ?String {
        if (!FileExist(path)) {
            emitOptionDiag(BasicDiagKindRefactor.driver_warning_no_such_file_or_directory, path, ARGUMENT_IGNORED_SUFFIX)
            return None
        }
        if (!CanAccessFile(path, UtilsFileMode.FM_READ)) {
            emitOptionDiag(BasicDiagKindRefactor.driver_warning_permission_denied, path, ARGUMENT_IGNORED_SUFFIX)
            return None
        }
        if (IsDir(path)) {
            emitOptionDiag(BasicDiagKindRefactor.driver_warning_not_a_file, path, ARGUMENT_IGNORED_SUFFIX)
            return None
        }
        let absPath = GetAbsPath(path)
        if (absPath.isNone()) {
            emitOptionDiag(BasicDiagKindRefactor.driver_warning_invalid_path, path, ARGUMENT_IGNORED_SUFFIX)
        }
        return absPath
    }

    public static func ValidateInputFilePath(path: String): ?String {
        return ValidateInputFilePath(path, BasicDiagKindRefactor.driver_invalid_source_file, None)
    }

    public static func ValidateInputFilePath(
        path: String,
        notFoundError: BasicDiagKindRefactor,
        diag: ?BasicDiagnosticEngine
    ): ?String {
        if (IsPathAboveLengthLimit(path)) {
            (diag ?? BasicDiagnosticEngine()).DiagnoseRefactor(
                BasicDiagKindRefactor.driver_path_exceeds_length_limit,
                BasicDefaultPosition,
                path,
                FILE_PATH_MAX_LENGTH.toString()).Emit()
            return None
        }
        if (!FileExist(path)) {
            emitOptionDiag(notFoundError, path, diag: diag)
            return None
        }
        if (!CanAccessFile(path, UtilsFileMode.FM_READ)) {
            emitOptionDiag(BasicDiagKindRefactor.permission_denied, path, diag: diag)
            return None
        }
        if (IsDir(path)) {
            emitOptionDiag(BasicDiagKindRefactor.not_a_file, path, diag: diag)
            return None
        }
        let absPath = GetAbsPath(path)
        if (absPath.isNone()) {
            emitOptionDiag(BasicDiagKindRefactor.invalid_path, path, diag: diag)
        }
        return absPath
    }

    public static func ParseIntOptionValue(
        arg: OptionArgInstance,
        from!: Int64 = -2147483648,
        to!: Int64 = 2147483647
    ): CoreOption<Int64> {
        if (let Some(number) <- UtilsTryParseInt(arg.value)) {
            let parsedValue = Int64(number)
            if (parsedValue >= from && parsedValue <= to) {
                return Some(parsedValue)
            }
        }
        Errorln(tr("The value of " + arg.name + " is invalid.", arg.name + " 的值无效。"))
        return None
    }

    public static func GetSharedLibraryExtension(osType: OSType): String {
        return match (osType) {
            case OSType.WINDOWS => ".dll"
            case OSType.DARWIN => ".dylib"
            case OSType.IOS => ".dylib"
            case OSType.LINUX => ".so"
            case OSType.WASI | OSType.WASIP2 | OSType.WASIP3 | OSType.JS => ".a"
            case OSType.UNKNOWN => ".so"
        }
    }

    private func VerifyFileExtension(file: String, fullPath: String, extension: String): Bool {
        if (GetFileExtension(fullPath) != extension) {
            emitOptionDiag(
                BasicDiagKindRefactor.driver_warning_unexpected_file_extension,
                extension,
                file,
                fullPath,
                ARGUMENT_IGNORED_SUFFIX
            )
            return false
        }
        return true
    }

    private func HandleArchiveExtension(value: String): Bool {
        let fullPath = ValidateInputFilePath(value, BasicDiagKindRefactor.driver_invalid_binary_file, None) ?? return false
        let extension = GetFileExtension(value)
        if (!VerifyFileExtension(value, fullPath, extension)) { return true }
        inputObjs.add(fullPath)
        ReplaceInputFileName(value, fullPath)
        return true
    }

    private func HandleCJOExtension(value: String): Bool {
        let fullPath = ValidateInputFilePath(value, BasicDiagKindRefactor.driver_invalid_binary_file, None) ?? return false
        if (!VerifyFileExtension(value, fullPath, CJO_EXTENSION)) { return true }
        if (!inputCjoFile.isEmpty()) {
            emitOptionDiag(BasicDiagKindRefactor.driver_require_one_package_directory_scan_dependency, "--scan-dependency")
            return false
        }
        inputCjoFile = value
        return true
    }

    private func HandleCJExtension(value: String): Bool {
        if (compilePackage) {
            emitOptionDiag(BasicDiagKindRefactor.driver_unsupport_compile_package_with_source_file, value)
            return false
        }
        let fullPath = ValidateInputFilePath(value) ?? return false
        if (!VerifyFileExtension(value, fullPath, CJ_EXTENSION)) { return true }
        srcFiles.add(value)
        return true
    }

    private func HandleCJDExtension(value: String): Bool {
        if (compilePackage) {
            emitOptionDiag(BasicDiagKindRefactor.driver_unsupport_compile_package_with_source_file, value)
            return false
        }
        if (ValidateInputFilePath(value).isNone()) { return false }
        srcFiles.add(value)
        return true
    }

    private func HandleBCExtension(value: String): Bool {
        let fullPath = ValidateInputFilePath(value) ?? return false
        if (!VerifyFileExtension(value, fullPath, BC_EXTENSION)) { return true }
        bcInputFiles.add(fullPath)
        ReplaceInputFileName(value, fullPath)
        return true
    }

    private func HandleNoExtension(value: String): Bool {
        if (IsPathAboveLengthLimit(value)) {
            emitOptionDiag(
                BasicDiagKindRefactor.driver_path_exceeds_length_limit,
                value,
                FILE_PATH_MAX_LENGTH.toString()
            )
            return false
        }
        if (!FileExist(value)) {
            emitOptionDiag(BasicDiagKindRefactor.driver_invalid_file_or_directory, value)
            return false
        }
        if (IsDir(value)) {
            if (!compilePackage) {
                emitOptionDiag(BasicDiagKindRefactor.driver_unsupport_compile_source_file_with_path, value)
            }
            if (ValidateDirectoryPath(value).isNone()) { return false }
            packagePaths.add(value)
        } else {
            emitOptionDiag(BasicDiagKindRefactor.driver_warning_argument_unused, value)
        }
        return true
    }

    private func ProcessInputs(inputs: Array<String>): Bool {
        for (input in inputs) {
            let ext = GetFileExtension(input)
            if (ext == OBJECT_EXTENSION || ext == ARCHIVE_EXTENSION || ext == COFF_OBJECT_EXTENSION) {
                if (!HandleArchiveExtension(input)) { return false }
            } else if (ext == CJ_EXTENSION && !compileCjd) {
                if (!HandleCJExtension(input)) { return false }
            } else if (ext == BC_EXTENSION) {
                if (!HandleBCExtension(input)) { return false }
            } else if (ext == CJO_EXTENSION) {
                if (!HandleCJOExtension(input)) { return false }
            } else if (HasCJDExtension(input) && compileCjd) {
                if (!HandleCJDExtension(input)) { return false }
            } else if (!HandleNoExtension(input)) {
                return false
            }
        }
        if (compilePackage && packagePaths.isEmpty()) {
            emitOptionDiag(BasicDiagKindRefactor.driver_require_package_directory)
            return false
        }
        // C++ src/Option/Option.cpp:894-908 (dev_perf ancestor 18da0bfb).
        if (compilePackage && packagePaths.size > 1) {
            let seenPaths = ArrayList<String>()
            for (packagePath in packagePaths) {
                let canonical = GetAbsPath(packagePath) ?? NormalizePath(packagePath)
                if (containsString(seenPaths, canonical)) {
                    Errorln(tr(
                        "duplicate package path '" + packagePath + "' specified with '-p'",
                        "使用 '-p' 指定了重复的包路径 '" + packagePath + "'"
                    ))
                    return false
                }
                seenPaths.add(canonical)
            }
        }
        return true
    }

    private func CheckOutputPathLength(): Bool {
        let defaultOutputNameLen = GetDefaultOutputNameLength(target: target)
        let fullLength = if (IsDir(output)) { output.size + defaultOutputNameLen } else { output.size }
        if (fullLength > FILE_PATH_MAX_LENGTH) {
            emitOptionDiag(
                BasicDiagKindRefactor.driver_path_exceeds_length_limit,
                "the output file",
                FILE_PATH_MAX_LENGTH.toString()
            )
            return false
        }
        if (fullLength > FILE_PATH_MAX_LENGTH - 15) {
            emitOptionDiag(
                BasicDiagKindRefactor.driver_warning_path_close_to_length_limit,
                "the output file",
                FILE_PATH_MAX_LENGTH.toString()
            )
        }
        return true
    }

    private var outputsReprocessed: Bool = false

    private func ReprocessOutputs(): Bool {
        if (outputsReprocessed) { return true }
        if (let Some(dir) <- outputDir.ToOption()) {
            if (IsAbsolutePath(output)) {
                Errorln(tr(
                    "'-o' does not accept absolute path when '--output-dir' is specified",
                    "指定 '--output-dir' 时，'-o' 不接受绝对路径"
                ))
                return false
            }
            output = JoinPath(dir, output)
            let outputDirAbs = ValidateDirectoryPath(dir, mode: UtilsFileMode.FM_WRITE) ?? return false
            outputDir = MaybeString(outputDirAbs)
        }

        let outputIsDir = IsDir(output)
        let dirPath = GetDirPath(output)
        let saveDir = if (outputIsDir) { output } else if (dirPath.isEmpty()) { "/" } else { dirPath }
        let saveDirAbs = ValidateDirectoryPath(saveDir, mode: UtilsFileMode.FM_WRITE) ?? return false
        output = if (outputIsDir) { saveDirAbs } else { JoinPath(saveDirAbs, GetFileName(output)) }
        if (!CheckOutputPathLength()) { return false }
        if (!compileMacroPackage && StartsWith(GetFileName(output), "lib-macro_")) {
                Errorln(tr(
                    "Cannot support specify file prefix 'lib-macro_' without '--compile-macro' option.",
                    "未使用 '--compile-macro' 选项时，不能指定文件前缀 'lib-macro_'。"
                ))
            return false
        }
        outputsReprocessed = true
        return true
    }

    // The driver also checks the resolved filename and SDK adapter when either was implicit.
    public func CheckWasmComponentOutput(file: String, adapter: String): Bool {
        // Both callers resolve the parent directory even when the output does not exist yet.
        let destination = GetAbsPath(file) ?? file
        for (input in [adapter, wasmWit] where !input.isEmpty()) {
            if (let Some(source) <- GetAbsPath(input)) {
                @When[os == "Windows"]
                let (src, dest, path) = (source.toAsciiLower(), destination.toAsciiLower(), file.toAsciiLower())
                @When[os != "Windows"]
                let (src, dest, path) = (source, destination, file)
                // Atomic publication replaces the directory entry even if it is a symlink.
                let prefix = JoinPath(src, "")
                let insideWit = input == wasmWit && IsDir(source) &&
                    (path.startsWith(prefix) || dest.startsWith(prefix))
                if (src == dest || insideWit) {
                    emitOptionDiag(BasicDiagKindRefactor.input_file_overwritten_by_generated_output, input)
                    return false
                }
            }
        }
        return true
    }

    private func ReprocessInputs(): Bool {
        if (IsDir(output)) { return true }
        if (target.IsWasiComponent() && !CheckWasmComponentOutput(output, wasmAdapter)) { return false }
        let inputsToCheck = ArrayList<String>()
        for (input in argList.GetInputs()) { inputsToCheck.add(input) }
        if (compilePackage) {
            for (packagePath in packagePaths) {
                for (fileName in GetAllFilesUnderCurrentPath(packagePath, "cj")) {
                    inputsToCheck.add(JoinPath(packagePath, fileName))
                }
            }
        }
        for (inputFile in inputsToCheck) {
            if (let Some(absInputFile) <- GetAbsPath(inputFile)) {
                if (absInputFile != output) { continue }
                emitOptionDiag(BasicDiagKindRefactor.input_file_overwritten_by_generated_output, inputFile)
            } else {
                emitOptionDiag(BasicDiagKindRefactor.no_such_file_or_directory, inputFile)
            }
            return false
        }
        return true
    }

    private func WasmFeatureFlags(): Array<(String, Bool)> {
        return [("wasm-threads", wasmThreads), ("wasm-tail-call", wasmTailCall),
            ("wasm-relaxed-simd", wasmRelaxedSimd), ("wasm-jspi", wasmJspi),
            ("wasm-stack-switching", wasmStackSwitching), ("wasm-wide-arithmetic", wasmWideArithmetic),
            ("wasm-fp16", wasmFp16)]
    }

    protected open func PerformPostActions(): Bool {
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
        if (enableLocalMode && (backend != BackendType.CJNATIVE || interpreter ||
            enIncrementalCompilation || compileCjd || !commonPartChirs.isEmpty() ||
            IsEmitCHIREnable())) {
            Errorln("local mode requires CJNATIVE source compilation without interpreter, incremental compilation, declaration files, common-part CHIR, or CHIR emission")
            return false
        }
        if (enableLocalMode && !SupportsLocalModeLowering() && PassedLocalModeApiOn()) {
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
        chirCC = chirCC || chirLLVM
        if (interpreter) { chirCC = true }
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
        if (EnableSanitizer()) {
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
        }
        if (!ReprocessObfuseOption()) { return false }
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
        if (!CheckLTOStaticLibFormatOptions()) { return false }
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
            if (let Some(staticStd) <- linkStaticStd) {
                if (staticStd) {
                    emitOptionDiag(BasicDiagKindRefactor.driver_static_std_for_ohos)
                }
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
        if (aggressiveParallelCompile.hasValue) {
            UtilsSemaphore.Get().SetCount(Int64(aggressiveParallelCompile.value + 2u64))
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

    public func PassedWhenKeyValueToSerializedString(): String {
        let pairs = ArrayList<CfgPair>()
        for ((key, value) in passedWhenKeyValue) {
            pairs.add(CfgPair(key, value))
        }
        let used = ArrayList<Bool>()
        for (_ in 0..pairs.size) { used.add(false) }
        var result = ""
        var emitted: Int64 = 0
        while (emitted < pairs.size) {
            var bestIndex: Int64 = -1
            var idx: Int64 = 0
            while (idx < pairs.size) {
                if (!used[idx] && (bestIndex < 0 || pairs[idx].key < pairs[bestIndex].key)) {
                    bestIndex = idx
                }
                idx++
            }
            if (bestIndex < 0) { break }
            used[bestIndex] = true
            result += pairs[bestIndex].key + pairs[bestIndex].value
            emitted++
        }
        return result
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
        if (compileTarget == CompileTarget.EXECUTABLE) { return "E" }
        if (compileTarget == CompileTarget.STATIC_LIB) { return "C" }
        if (compileTarget == CompileTarget.SHARED_LIB) { return "S" }
        CJC_ABORT()
        return ""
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
        if (overflowStrategy == OverflowStrategy.NA) { return "N" }
        if (overflowStrategy == OverflowStrategy.CHECKED) { return "C" }
        if (overflowStrategy == OverflowStrategy.WRAPPING) { return "W" }
        if (overflowStrategy == OverflowStrategy.THROWING) { return "T" }
        if (overflowStrategy == OverflowStrategy.SATURATING) { return "S" }
        CJC_ABORT()
        return ""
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
        let hasTargetFeatures = if (let Some(tf) <- targetFeatures) { !tf.isEmpty() } else { false }
        if (!target.IsWasm() && !adaptiveUnoptimizedAPC && !adaptiveIncrementalAPC && !disableChirMergeBlocks &&
            !enableExperimentalWpd && !enableWpd && !enableBasicBlockAddressMap &&
            pluginFingerprint.isEmpty() && cpu == "generic" && sampleProfileFile.isEmpty() &&
            !hasTargetFeatures && !freestanding && !IsCangjieRuntimeABI()) {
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
        if (let Some(tf) <- targetFeatures) {
            if (!tf.isEmpty()) { args.add("target-features=" + tf) }
        }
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
