package cjcj::option

import std.collection.ArrayList
import std.core.Option as CoreOption

public enum LLVMCodeGenOptLevel {
    | CodeGenLevelNone | CodeGenLevelLess | CodeGenLevelDefault | CodeGenLevelAggressive
}

public enum LLVMRelocMode {
    | RelocDefault | RelocStatic | RelocPIC | RelocDynamicNoPic | RelocROPI | RelocRWPI | RelocROPI_RWPI
}

public enum CGUOptTier <: Equatable<CGUOptTier> {
    | MetadataOnly | ColdGlue | Hot

    public operator func ==(rhs: CGUOptTier): Bool {
        match ((this, rhs)) {
            case (MetadataOnly, MetadataOnly) => true
            case (ColdGlue, ColdGlue) => true
            case (Hot, Hot) => true
            case _ => false
        }
    }

    public operator func !=(rhs: CGUOptTier): Bool { !(this == rhs) }
}

// Per-tier scheduling cost multiplier (mirrors Blood's libllvm_tile_weight):
// hot O3/O2 shards schedule ahead of equal-sized cold/metadata shards.
public func CGUOptTierWeight(tier: CGUOptTier, level: OptimizationLevel): Int64 {
    match (tier) {
        case CGUOptTier.MetadataOnly | CGUOptTier.ColdGlue => 1
        case CGUOptTier.Hot =>
            match (level) {
                case OptimizationLevel.O3 => 4
                case OptimizationLevel.O2 => 3
                case OptimizationLevel.O1 | OptimizationLevel.Os | OptimizationLevel.Oz => 2
                case _ => 1
            }
    }
}

public func CanUseTieredCGUOpt(opts: GlobalOptions, pgoAction!: UInt8 = 0): Bool {
    if (opts.disableBackendOpt || opts.enableCoverage || opts.EnableAsan() || opts.EnableTsan() ||
        opts.EnableHwAsan() || !opts.optPassOptions.isEmpty() || pgoAction != 0 ||
        opts.enablePgoInstrGen || opts.enablePgoInstrUse || !opts.sampleProfileFile.isEmpty() ||
        opts.IsLTOEnabled()) {
        return false
    }
    return opts.optimizationLevel == OptimizationLevel.O2 || opts.optimizationLevel == OptimizationLevel.O3
}

public func TieredCGUPassPipeline(opts: GlobalOptions, tier: CGUOptTier): String {
    match (tier) {
        case CGUOptTier.MetadataOnly =>
            if (opts.freestanding) {
                if (opts.target.IsWasm()) { "cj-wasm-lower-addrspace,module(default<O0>)" } else { "module(default<O0>)" }
            } else {
                "cangjie-o0"
            }
        case CGUOptTier.ColdGlue =>
            if (opts.freestanding) {
                if (opts.target.IsWasm()) {
                    "cj-wasm-lower-addrspace,always-inline,function(sroa,early-cse,simplifycfg,dce)"
                } else {
                    "always-inline,function(sroa,early-cse,simplifycfg,dce)"
                }
            } else {
                "function(sroa,early-cse,simplifycfg,dce),cangjie-o0"
            }
        case CGUOptTier.Hot =>
            let name = opts.OptimizationLevelToSerializedString()
            if (opts.freestanding) {
                if (opts.target.IsWasm()) {
                    "cj-wasm-lower-addrspace,module(default<" + name + ">)"
                } else {
                    "module(default<" + name + ">)"
                }
            } else {
                "default<" + name + ">"
            }
    }
}

public func ResolveTieredPassPipeline(opts: GlobalOptions, tier: CGUOptTier, basePipeline: String): String {
    if (tier == CGUOptTier.Hot || !CanUseTieredCGUOpt(opts)) {
        return basePipeline
    }
    return TieredCGUPassPipeline(opts, tier)
}

public func ResolveTieredLlcOptFlag(opts: GlobalOptions, tier: CGUOptTier, baseFlag: String): String {
    if (tier == CGUOptTier.Hot || !CanUseTieredCGUOpt(opts)) {
        return baseFlag
    }
    return "-O0"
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

// Validate a comma-separated LLVM +feat/-feat list (e.g. "+avx2,-avx512f").
// Returns None when valid, or Some(errorMessage) when invalid.
public func ValidateTargetFeatures(raw: String): CoreOption<String> {
    if (raw.isEmpty()) {
        return Some("Option '--target-features' requires a non-empty comma-separated list of '+feature' or '-feature' items.")
    }
    for (item in SplitString(raw, ",")) {
        if (item.isEmpty()) {
            return Some("Invalid '--target-features' value '" + raw + "': empty feature item is not allowed.")
        }
        let sign = item[0]
        if (sign != b'+' && sign != b'-') {
            return Some("Invalid '--target-features' item '" + item + "': each feature must start with '+' or '-'.")
        }
        let name = item[1..]
        if (name.isEmpty()) {
            return Some("Invalid '--target-features' item '" + item + "': feature name after '+' or '-' cannot be empty.")
        }
        let first = name[0]
        let validFirst = (first >= b'a' && first <= b'z') || (first >= b'A' && first <= b'Z') ||
            (first >= b'0' && first <= b'9')
        if (!validFirst) {
            return Some("Invalid '--target-features' item '" + item + "': invalid feature name '" + name + "'.")
        }
        for (b in name.toArray()) {
            let ok = (b >= b'a' && b <= b'z') || (b >= b'A' && b <= b'Z') || (b >= b'0' && b <= b'9') ||
                b == b'-' || b == b'_' || b == b'.'
            if (!ok) {
                return Some("Invalid '--target-features' item '" + item + "': invalid feature name '" + name + "'.")
            }
        }
    }
    return None
}

public func AppendTargetFeatures(existing: CoreOption<String>, raw: String): CoreOption<String> {
    if (let Some(prev) <- existing) {
        if (!prev.isEmpty()) {
            return Some(prev + "," + raw)
        }
    }
    return Some(raw)
}

// Merge target-required features (Wasm baseline/extensions, HwAsan +tagged-globals) with user
// --target-features appended last so user +feat/-feat overrides take effect without dropping
// target defaults.
public func EffectiveTargetFeatures(opts: GlobalOptions): String {
    let attrs = ArrayList<String>()
    if (opts.target.IsWasm()) { attrs.add(WasmTargetFeatures(opts)) }
    if (opts.EnableHwAsan()) { attrs.add("+tagged-globals") }
    if (let Some(tf) <- opts.targetFeatures) {
        if (!tf.isEmpty()) { attrs.add(tf) }
    }
    return String.join(attrs.toArray(), delimiter: ",")
}

// Shared by opt, llc and the in-process target machine. JSPI and stack switching
// belong to the host/runtime ABI, not the LLVM subtarget.
public func WasmTargetFeatures(opts: GlobalOptions): String {
    // Wasm i128 libcalls return through a hidden result pointer on both WASI and JS.
    var features = "+bulk-memory,+sign-ext,+nontrapping-fptoint,+mutable-globals,+simd128," +
        "-multivalue,+reference-types,+extended-const,+exception-handling"
    if (opts.wasmThreads) { features += ",+atomics" }
    if (opts.wasmTailCall) { features += ",+tail-call" }
    if (opts.wasmRelaxedSimd) { features += ",+relaxed-simd" }
    if (opts.wasmWideArithmetic) { features += ",+wide-arithmetic" }
    if (opts.wasmFp16) { features += ",+fp16" }
    return features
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
        features = EffectiveTargetFeatures(opts)
        functionSections = opts.enableFuncSections
        dataSections = opts.enableDataSections
        fastMathContract = opts.fastMathMode
        let name = if (opts.disableBackendOpt) { "O0" } else { opts.OptimizationLevelToSerializedString() }
        let defaultPass = if (opts.freestanding) {
            if (opts.target.IsWasm()) {
                "cj-wasm-lower-addrspace,module(default<" + name + ">)"
            } else {
                "module(default<" + name + ">)"
            }
        } else {
            "default<" + name + ">"
        }
        let pipeline = ArrayList<String>([defaultPass])
        if (opts.enableCoverage) { pipeline.add("insert-gcov-profiling") }
        if (opts.EnableAsan()) { pipeline.add("asan-module") }
        if (opts.EnableTsan()) { pipeline.add("cj-tsan") }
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
    public var freestanding = false
    // 0 = disabled, 1 = native IR instrumentation generation, 2 = profile use.
    public var pgoAction: UInt8 = 0
    public var pgoProfileFile = ""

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
        freestanding = opts.freestanding
        pgoProfileFile = opts.pgoProfileFile
        pgoAction = if (opts.enablePgoInstrGen) { 1 } else if (opts.enablePgoInstrUse) { 2 } else { 0 }
    }

    public func Clone(): InProcessBackendConfig {
        let copy = InProcessBackendConfig()
        copy.clArgs = clArgs
        copy.passes = passes
        copy.triple = triple
        copy.cpu = cpu
        copy.features = features
        copy.framePointer = framePointer
        copy.cgOptLevel = cgOptLevel
        copy.relocMode = relocMode
        copy.codeModel = codeModel
        copy.functionSections = functionSections
        copy.dataSections = dataSections
        copy.useDefaultDataSections = useDefaultDataSections
        copy.fastMathContract = fastMathContract
        copy.verifyOut = verifyOut
        copy.freestanding = freestanding
        copy.pgoAction = pgoAction
        copy.pgoProfileFile = pgoProfileFile
        return copy
    }
}

public func ResolveTieredBackendConfig(base: InProcessBackendConfig, tier: CGUOptTier,
    opts: GlobalOptions): InProcessBackendConfig {
    if (tier == CGUOptTier.Hot || !CanUseTieredCGUOpt(opts, pgoAction: base.pgoAction)) {
        return base
    }
    let tiered = base.Clone()
    tiered.passes = TieredCGUPassPipeline(opts, tier)
    tiered.cgOptLevel = LLVMCodeGenOptLevelValue(LLVMCodeGenOptLevel.CodeGenLevelNone)
    return tiered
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
