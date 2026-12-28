package cjcj::codegen

@When[os != "JS"]
foreign {
    func LLVMGetDefaultTargetTriple(): CString
    func LLVMGetModuleDataLayout(module: LLVMModuleRef): LLVMTargetDataRef
    func LLVMCreateTargetData(stringRep: CString): LLVMTargetDataRef
    func LLVMDisposeTargetData(targetData: LLVMTargetDataRef): Unit
    func LLVMCopyStringRepOfTargetData(targetData: LLVMTargetDataRef): CString
    func LLVMPointerSize(targetData: LLVMTargetDataRef): UInt32
    func LLVMPointerSizeForAS(targetData: LLVMTargetDataRef, addressSpace: UInt32): UInt32
    func LLVMIntPtrTypeInContext(context: LLVMContextRef, targetData: LLVMTargetDataRef): LLVMTypeRef
    func LLVMIntPtrTypeForASInContext(context: LLVMContextRef, targetData: LLVMTargetDataRef,
        addressSpace: UInt32): LLVMTypeRef
    func LLVMSizeOfTypeInBits(targetData: LLVMTargetDataRef, valueType: LLVMTypeRef): UInt64
    func LLVMStoreSizeOfType(targetData: LLVMTargetDataRef, valueType: LLVMTypeRef): UInt64
    func LLVMABISizeOfType(targetData: LLVMTargetDataRef, valueType: LLVMTypeRef): UInt64
    func LLVMABIAlignmentOfType(targetData: LLVMTargetDataRef, valueType: LLVMTypeRef): UInt32
    func LLVMCallFrameAlignmentOfType(targetData: LLVMTargetDataRef, valueType: LLVMTypeRef): UInt32
    func LLVMPreferredAlignmentOfType(targetData: LLVMTargetDataRef, valueType: LLVMTypeRef): UInt32
    func LLVMPreferredAlignmentOfGlobal(targetData: LLVMTargetDataRef, globalVar: LLVMValueRef): UInt32
    func LLVMElementAtOffset(targetData: LLVMTargetDataRef, structTy: LLVMTypeRef, offset: UInt64): UInt32
    func LLVMOffsetOfElement(targetData: LLVMTargetDataRef, structTy: LLVMTypeRef, element: UInt32): UInt64
}

public func LLVMNullTargetData(): LLVMTargetDataRef { return LLVMTargetDataRef() }

public func LLVMGetDefaultTargetTripleString(): String {
    return LLVMConsumeMessage(unsafe { LLVMGetDefaultTargetTriple() })
}

public class LLVMTargetDataHandle <: Resource {
    public let raw: LLVMTargetDataRef
    private let owned: Bool
    private var closed: Bool = false

    public init(raw: LLVMTargetDataRef, owned!: Bool = true) {
        this.raw = raw
        this.owned = owned
    }

    public static func Create(dataLayout: String): Option<LLVMTargetDataHandle> {
        var result: Option<LLVMTargetDataHandle> = None
        try (layoutCString = unsafe { LibC.mallocCString(dataLayout) }.asResource()) {
            let targetData = unsafe { LLVMCreateTargetData(layoutCString.value) }
            if (!targetData.isNull()) {
                result = LLVMTargetDataHandle(targetData)
            }
        }
        return result
    }

    public static func FromModule(module: LLVMModuleHandle): LLVMTargetDataHandle {
        return LLVMTargetDataHandle(unsafe { LLVMGetModuleDataLayout(module.raw) }, owned: false)
    }

    public func CopyStringRep(): String {
        if (raw.isNull()) {
            return ""
        }
        return LLVMConsumeMessage(unsafe { LLVMCopyStringRepOfTargetData(raw) })
    }

    public func GetPointerSize(addressSpace!: UInt32 = 0u32): UInt32 {
        if (raw.isNull()) {
            return 0u32
        }
        if (addressSpace == 0u32) {
            return unsafe { LLVMPointerSize(raw) }
        }
        return unsafe { LLVMPointerSizeForAS(raw, addressSpace) }
    }

    public func GetIntPtrType(context: LLVMContextHandle, addressSpace!: UInt32 = 0u32): LLVMTypeRef {
        if (raw.isNull()) {
            return LLVMNullType()
        }
        if (addressSpace == 0u32) {
            return unsafe { LLVMIntPtrTypeInContext(context.raw, raw) }
        }
        return unsafe { LLVMIntPtrTypeForASInContext(context.raw, raw, addressSpace) }
    }

    public func GetTypeSizeInBits(valueType: LLVMTypeRef): UInt64 {
        if (raw.isNull() || valueType.isNull()) {
            return 0u64
        }
        return unsafe { LLVMSizeOfTypeInBits(raw, valueType) }
    }

    public func GetTypeStoreSize(valueType: LLVMTypeRef): UInt64 {
        if (raw.isNull() || valueType.isNull()) {
            return 0u64
        }
        return unsafe { LLVMStoreSizeOfType(raw, valueType) }
    }

    public func GetTypeAllocSize(valueType: LLVMTypeRef): UInt64 {
        if (raw.isNull() || valueType.isNull()) {
            return 0u64
        }
        return unsafe { LLVMABISizeOfType(raw, valueType) }
    }

    public func GetABITypeAlignment(valueType: LLVMTypeRef): UInt32 {
        if (raw.isNull() || valueType.isNull()) {
            return 0u32
        }
        return unsafe { LLVMABIAlignmentOfType(raw, valueType) }
    }

    public func GetCallFrameTypeAlignment(valueType: LLVMTypeRef): UInt32 {
        if (raw.isNull() || valueType.isNull()) {
            return 0u32
        }
        return unsafe { LLVMCallFrameAlignmentOfType(raw, valueType) }
    }

    public func GetPrefTypeAlignment(valueType: LLVMTypeRef): UInt32 {
        if (raw.isNull() || valueType.isNull()) {
            return 0u32
        }
        return unsafe { LLVMPreferredAlignmentOfType(raw, valueType) }
    }

    public func GetPreferredAlignmentOfGlobal(globalVar: LLVMValueRef): UInt32 {
        if (raw.isNull() || globalVar.isNull()) {
            return 0u32
        }
        return unsafe { LLVMPreferredAlignmentOfGlobal(raw, globalVar) }
    }

    public func GetElementContainingOffset(structTy: LLVMTypeRef, offset: UInt64): UInt32 {
        if (raw.isNull() || structTy.isNull()) {
            return 0u32
        }
        return unsafe { LLVMElementAtOffset(raw, structTy, offset) }
    }

    public func GetOffsetOfElement(structTy: LLVMTypeRef, element: UInt32): UInt64 {
        if (raw.isNull() || structTy.isNull()) {
            return 0u64
        }
        return unsafe { LLVMOffsetOfElement(raw, structTy, element) }
    }

    public func close(): Unit {
        if (closed) {
            return
        }
        if (owned && !raw.isNull()) {
            unsafe { LLVMDisposeTargetData(raw) }
        }
        closed = true
    }

    public func isClosed(): Bool {
        return closed
    }
}

// Test pipelines operate on live modules so callers can inspect IR after each pass.
@When[test]
@C struct LLVMOpaqueTargetMachine {}
@When[test]
@C struct LLVMOpaquePassBuilderOptions {}
@When[test]
@C struct LLVMOpaqueError {}

@When[test]
type LLVMTargetMachineRef = CPointer<LLVMOpaqueTargetMachine>
@When[test]
type LLVMPassBuilderOptionsRef = CPointer<LLVMOpaquePassBuilderOptions>
@When[test]
type LLVMErrorRef = CPointer<LLVMOpaqueError>

@When[test]
foreign {
    func LLVMSelfhostRunCJPasses(module: LLVMModuleRef, passes: CString): LLVMErrorRef
    func LLVMRunPasses(module: LLVMModuleRef, passes: CString, targetMachine: LLVMTargetMachineRef,
        options: LLVMPassBuilderOptionsRef): LLVMErrorRef
    func LLVMCreatePassBuilderOptions(): LLVMPassBuilderOptionsRef
    func LLVMDisposePassBuilderOptions(options: LLVMPassBuilderOptionsRef): Unit
    func LLVMGetErrorMessage(error: LLVMErrorRef): CString
    func LLVMDisposeErrorMessage(message: CString): Unit
}

@When[test]
func RunLLVMPasses(module: LLVMModuleHandle, passes: String): LLVMModuleVerifyResult {
    try (pipeline = unsafe { LibC.mallocCString(passes) }.asResource()) {
        let error = if (passes.startsWith("cj-")) {
            unsafe { LLVMSelfhostRunCJPasses(module.raw, pipeline.value) }
        } else {
            let options = unsafe { LLVMCreatePassBuilderOptions() }
            let result = unsafe { LLVMRunPasses(module.raw, pipeline.value, LLVMTargetMachineRef(), options) }
            unsafe { LLVMDisposePassBuilderOptions(options) }
            result
        }
        if (!error.isNull()) {
            let message = unsafe { LLVMGetErrorMessage(error) }
            try {
                throw IllegalStateException(LLVMCStringToString(message) ?? "LLVM pass pipeline failed")
            } finally {
                unsafe { LLVMDisposeErrorMessage(message) }
            }
        }
    }
    return VerifyModule(module)
}
