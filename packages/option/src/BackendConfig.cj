package cjcj::option

import std.collection.ArrayList
import std.core.Option as CoreOption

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
        if (opts.target.IsWasm()) {
            // Mirror ToolOptions.cj SetMtripleOption so Wasm in-process configs match opt+llc.
            attrs.add(all: ["+bulk-memory", "+sign-ext", "+nontrapping-fptoint", "+mutable-globals", "+simd128",
                "-multivalue", "+reference-types", "+extended-const", "+exception-handling"])
            if (opts.wasmThreads) { attrs.add("+atomics") }
            if (opts.wasmTailCall) { attrs.add("+tail-call") }
            if (opts.wasmRelaxedSimd) { attrs.add("+relaxed-simd") }
        }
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

// The frontend thread allocates output paths and publishes results in split order.
// Each finalizer owns its module through bitcode or object emission.
public interface FinalizedModuleStream {
    // The actual module count is available before the frontend plans output paths.
    func PrepareFinalizedBitcode(_: Int64): Unit {}
    func GetInProcessBackendConfig(): CoreOption<InProcessBackendConfig> { return None }
    // Calling thread, before any finalizer is queued. Returns one output path per split
    // module in split order, or None to keep every module for the caller.
    func PlanFinalizedBitcode(packageName: String, total: Int64): CoreOption<ArrayList<String>>
    // Calling thread, in split order, once module `index` is written and released.
    // `saved` is false when emission failed.
    func PublishFinalizedBitcode(index: Int64, saved: Bool): Unit
}

public func ShouldOptimizeFrontendLoops(options: GlobalOptions): Bool {
    return !options.disableBackendOpt && !options.target.IsWasm() && !options.target.Is32BitPointer() &&
        (options.optimizationLevel == OptimizationLevel.O2 || options.optimizationLevel == OptimizationLevel.O3)
}
