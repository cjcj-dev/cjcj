package cjcj::option

import cjcj::utils.OverflowStrategy
import std.collection.*
import std.core.Option as CoreOption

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

private func initPrintBCHIR(): ArrayList<Bool> {
    ArrayList<Bool>(7, { _ => false })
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
    internal var compilationCacheNamespace = ".cached"
    internal var outputsReprocessed = false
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

    public var enableEH: Bool = false
    public var mock: MockMode = MockMode.DEFAULT
    public var diagFormat: DiagFormat = DiagFormat.DEFAULT
    public var parseTest: Bool = false
    public var implicitPrelude: Bool = true
    public var freestanding: Bool = false
    // Monomorphize the generic functions of the compiled source at every optimization level, for a
    // backend that cannot pass every value through a type parameter. Generic types, their members
    // and imported generics keep the uniform representation.
    public var instantiateSourceFunctions: Bool = false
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

    // Keep this copy constructor in sync with all GlobalOptions fields.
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
        instantiateSourceFunctions = other.instantiateSourceFunctions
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
        let options: GlobalOptions = this
        options.ParseArguments(argList)
    }

    protected open func ParseOption(arg: OptionArgInstance): CoreOption<Bool> {
        let result = ParseAction(this, arg)
        if (result.handled) { Some(result.success) } else { None }
    }

    public open func IsObfuscationEnabled(): Bool { return false }
    public open func ReprocessObfuseOption(): Bool { return true }

    protected open func PerformPostActions(): Bool {
        let options: GlobalOptions = this
        options.ApplyPostActions()
    }
}
