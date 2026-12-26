package cjcj::codegen

internal import cjcj::option.InProcessBackendConfig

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
    let freestanding: UInt8
    let pgoProfileFile: CString
    let pgoAction: UInt8

    init(cfg: InProcessBackendConfig, passes: CString, triple: CString, cpu: CString, features: CString,
        framePointer: CString, pgoProfileFile: CString) {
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
        freestanding = if (cfg.freestanding) { 1 } else { 0 }
        this.pgoProfileFile = pgoProfileFile
        pgoAction = cfg.pgoAction
    }
}

@When[os != "JS"]
foreign {
    func CJCLLVMHasTargetForTriple(triple: CString): UInt8
    func LLVMSelfhostInitBackend(argc: Int32, argv: CPointer<CString>, outError: CPointer<CString>): Int32
    func LLVMSelfhostCompileModuleToObject(mod: LLVMModuleRef, cfg: CPointer<NativeBackendConfig>, path: CString,
        outError: CPointer<CString>): Int32
}

public func HasInProcessLLVMTargetForTriple(triple: String): Bool {
    var available = false
    try (text = unsafe { LibC.mallocCString(triple) }.asResource()) {
        available = unsafe { CJCLLVMHasTargetForTriple(text.value) } != 0u8
    }
    return available
}

private func BackendResult(status: Int32, error: CString): (Bool, String) {
    try {
        return (status == 0, LLVMCStringToString(error) ?? "")
    } finally {
        if (!error.isNull()) { unsafe { LLVMDisposeMessage(error) } }
    }
}

// argv contains the program name and process-wide LLVM options.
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
        pgo = unsafe { LibC.mallocCString(cfg.pgoProfileFile) }.asResource(),
        path = unsafe { LibC.mallocCString(objPath) }.asResource(),
        native = LibC.malloc<NativeBackendConfig>().asResource(),
        error = LibC.malloc<CString>().asResource()) {
        unsafe { native.value.write(NativeBackendConfig(cfg, passes.value, triple.value, cpu.value, features.value,
            fp.value, pgo.value)) }
        let status = unsafe { LLVMSelfhostCompileModuleToObject(mod.raw, native.value, path.value, error.value) }
        result = BackendResult(status, unsafe { error.value.read() })
    }
    return result
}
