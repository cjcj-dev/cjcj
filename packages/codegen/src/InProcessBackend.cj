package cjcj::codegen

import std.collection.ArrayList
import cjcj::option.{ArchType, GlobalOptions, OptimizationLevel, OSType}

public enum LLVMCodeGenOptLevel {
    | CodeGenLevelNone | CodeGenLevelLess | CodeGenLevelDefault | CodeGenLevelAggressive
}

public enum LLVMRelocMode {
    | RelocDefault | RelocStatic | RelocPIC | RelocDynamicNoPic | RelocROPI | RelocRWPI | RelocROPI_RWPI
}

public func LLVMCodeGenOptLevelValue(level: LLVMCodeGenOptLevel): Int32 {
    return match (level) {
        case LLVMCodeGenOptLevel.CodeGenLevelNone => 0
        case LLVMCodeGenOptLevel.CodeGenLevelLess => 1
        case LLVMCodeGenOptLevel.CodeGenLevelDefault => 2
        case LLVMCodeGenOptLevel.CodeGenLevelAggressive => 3
    }
}

public func LLVMRelocModeValue(mode: LLVMRelocMode): Int32 {
    return match (mode) {
        case LLVMRelocMode.RelocDefault => 0
        case LLVMRelocMode.RelocStatic => 1
        case LLVMRelocMode.RelocPIC => 2
        case LLVMRelocMode.RelocDynamicNoPic => 3
        case LLVMRelocMode.RelocROPI => 4
        case LLVMRelocMode.RelocRWPI => 5
        case LLVMRelocMode.RelocROPI_RWPI => 6
    }
}

// Resolve target-machine policy before translating to the shim's integer ABI.
public struct BackendOptions {
    public let level: OptimizationLevel
    public let relocation: LLVMRelocMode
    public let largeCodeModel: Bool
    public let framePointer: String
    public let triple: String
    public let cpu: String
    public let features: String
    public let functionSections: Bool
    public let dataSections: Bool
    public let fastMathContract: Bool
    public let passes: String

    public init(opts: GlobalOptions, cpu: String) {
        level = if (opts.disableBackendOpt) { OptimizationLevel.O0 } else { opts.optimizationLevel }
        relocation = if (opts.target.IsWasm()) { LLVMRelocMode.RelocStatic } else { LLVMRelocMode.RelocPIC }
        largeCodeModel = opts.target.os == OSType.IOS && opts.target.arch == ArchType.AARCH64
        framePointer = if (opts.target.arch == ArchType.ARM32 && opts.optimizationLevel == OptimizationLevel.O2) {
            "all"
        } else { "non-leaf" }
        triple = if (opts.IsCrossCompiling() || opts.target.IsMinGW()) {
            opts.target.GetEffectiveTripleString()
        } else { "" }
        this.cpu = cpu
        let attrs = ArrayList<String>()
        if (opts.EnableHwAsan()) { attrs.add("+tagged-globals") }
        if (!cpu.isEmpty() && opts.target.arch == ArchType.X86_64) { attrs.add("-avx") }
        features = String.join(attrs.toArray(), delimiter: ",")
        functionSections = opts.enableFuncSections
        dataSections = opts.enableDataSections
        fastMathContract = opts.fastMathMode
        let name = if (opts.disableBackendOpt) { "O0" } else { opts.OptimizationLevelToSerializedString() }
        let pipeline = ArrayList<String>(["default<" + name + ">"])
        if (opts.enableCoverage) { pipeline.add("insert-gcov-profiling") }
        if (opts.EnableAsan()) { pipeline.add("asan-module") }
        if (opts.EnableTsan()) { pipeline.add("tsan") }
        if (opts.EnableHwAsan()) { pipeline.add("hwasan") }
        if (!opts.optPassOptions.isEmpty()) { pipeline.add(opts.optPassOptions) }
        passes = String.join(pipeline.toArray(), delimiter: ",")
    }

    public prop codegenLevel: LLVMCodeGenOptLevel {
        get() {
            match (level) {
                case OptimizationLevel.O0 => LLVMCodeGenOptLevel.CodeGenLevelNone
                case OptimizationLevel.O1 => LLVMCodeGenOptLevel.CodeGenLevelLess
                case OptimizationLevel.O3 => LLVMCodeGenOptLevel.CodeGenLevelAggressive
                case _ => LLVMCodeGenOptLevel.CodeGenLevelDefault
            }
        }
    }
}

public class InProcessBackendConfig {
    public var clArgs = Array<String>()
    public var passes = "default<O2>"
    public var triple = ""
    public var cpu = ""
    public var features = ""
    public var framePointer = ""
    public var cgOptLevel: Int32 = 2
    // 0 = target default, 1 = static, 2 = PIC.
    public var relocMode: Int32 = 0
    // 0 = module/target default, 1 = large.
    public var codeModel: Int32 = 0
    public var functionSections = false
    public var dataSections = false
    public var useDefaultDataSections = true
    public var fastMathContract = false
    public var verifyOut = true

    public init() {}

    public init(opts: GlobalOptions, cpu: String) {
        let options = BackendOptions(opts, cpu)
        passes = options.passes
        triple = options.triple
        this.cpu = options.cpu
        features = options.features
        framePointer = options.framePointer
        cgOptLevel = LLVMCodeGenOptLevelValue(options.codegenLevel)
        relocMode = LLVMRelocModeValue(options.relocation)
        codeModel = if (options.largeCodeModel) { 1 } else { 0 }
        functionSections = options.functionSections
        dataSections = options.dataSections
        useDefaultDataSections = !options.dataSections
        fastMathContract = options.fastMathContract
    }
}

@C
struct NativeBackendConfig {
    let passes: CString
    let triple: CString
    let cpu: CString
    let features: CString
    let framePointer: CString
    let cgOptLevel: Int32
    let relocMode: Int32
    let codeModel: Int32
    let functionSections: UInt8
    let dataSections: UInt8
    let useDefaultDataSections: UInt8
    let fastMathContract: UInt8
    let verifyOut: UInt8

    init(cfg: InProcessBackendConfig, passes: CString, triple: CString, cpu: CString, features: CString,
        framePointer: CString) {
        this.passes = passes
        this.triple = triple
        this.cpu = cpu
        this.features = features
        this.framePointer = framePointer
        cgOptLevel = cfg.cgOptLevel
        relocMode = cfg.relocMode
        codeModel = cfg.codeModel
        functionSections = if (cfg.functionSections) { 1 } else { 0 }
        dataSections = if (cfg.dataSections) { 1 } else { 0 }
        useDefaultDataSections = if (cfg.useDefaultDataSections) { 1 } else { 0 }
        fastMathContract = if (cfg.fastMathContract) { 1 } else { 0 }
        verifyOut = if (cfg.verifyOut) { 1 } else { 0 }
    }
}

foreign {
    func LLVMSelfhostBeginFrontendLoops(): Unit
    func LLVMSelfhostEndFrontendLoops(): Unit
    func LLVMSelfhostOptimizeFrontendLoops(module: LLVMModuleRef): Unit
    func LLVMSelfhostInitBackend(argc: Int32, argv: CPointer<CString>, outError: CPointer<CString>): Int32
    func LLVMSelfhostCompileModuleToObject(mod: LLVMModuleRef, cfg: CPointer<NativeBackendConfig>, path: CString,
        outError: CPointer<CString>): Int32
}

private func BackendResult(status: Int32, error: CString): (Bool, String) {
    try {
        return (status == 0, LLVMCStringToString(error) ?? "")
    } finally {
        if (!error.isNull()) { unsafe { LLVMDisposeMessage(error) } }
    }
}

// argv contains the program name and process-wide LLVM options (such as --cangjie-pipeline).
// Set per-module options on InProcessBackendConfig before dispatching workers.
public func InitInProcessLLVMBackend(argv: Array<String>): (Bool, String) {
    if (argv.isEmpty()) { return (false, "expected LLVM argv including the program name") }
    var result = (false, "could not initialize the LLVM backend")
    try (args = LibC.malloc<CString>(count: argv.size + 1).asResource(),
        error = LibC.malloc<CString>().asResource()) {
        var count = 0
        try {
            while (count < argv.size) {
                unsafe { args.value.write(count, LibC.mallocCString(argv[count])) }
                count++
            }
            unsafe { args.value.write(count, CString(CPointer<UInt8>())) }
            let status = unsafe { LLVMSelfhostInitBackend(Int32(count), args.value, error.value) }
            result = BackendResult(status, unsafe { error.value.read() })
        } finally {
            for (i in 0..count) { unsafe { LibC.free(args.value.read(i)) } }
        }
    }
    return result
}

// The caller retains ownership of the module and its worker-local context.
// Optimization and code generation mutate the module.
public func CompileModuleToObjectInProcess(mod: LLVMModuleHandle, cfg: InProcessBackendConfig,
    objPath: String): (Bool, String) {
    if (mod.isClosed()) { return (false, "LLVM module is closed") }
    var result = (false, "could not compile the LLVM module")
    try (passes = unsafe { LibC.mallocCString(cfg.passes) }.asResource(),
        triple = unsafe { LibC.mallocCString(cfg.triple) }.asResource(),
        cpu = unsafe { LibC.mallocCString(cfg.cpu) }.asResource(),
        features = unsafe { LibC.mallocCString(cfg.features) }.asResource(),
        fp = unsafe { LibC.mallocCString(cfg.framePointer) }.asResource(),
        path = unsafe { LibC.mallocCString(objPath) }.asResource(),
        native = LibC.malloc<NativeBackendConfig>().asResource(),
        error = LibC.malloc<CString>().asResource()) {
        unsafe { native.value.write(NativeBackendConfig(cfg, passes.value, triple.value, cpu.value, features.value,
            fp.value)) }
        let status = unsafe { LLVMSelfhostCompileModuleToObject(mod.raw, native.value, path.value, error.value) }
        result = BackendResult(status, unsafe { error.value.read() })
    }
    return result
}
