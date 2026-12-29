package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::option.OptimizationLevel
import cjcj::utils.CJC_ASSERT

private let LLVM_ALLOCA_OPCODE: Int32 = 26
private let LLVM_STORE_OPCODE: Int32 = 28
private let LLVM_STRUCT_TYPE_KIND: Int32 = 10

// The caller has matched a store to this alloca. With opaque pointers the
// stored type can still differ from the allocated type.
func IsPlainStructZeroStore(store: LLVMValueRef, allocatedType: LLVMTypeRef): Bool {
    let value = unsafe { LLVMGetOperand(store, 0u32) }
    return unsafe { LLVMTypeOf(value) }.toUIntNative() == allocatedType.toUIntNative() &&
        unsafe { LLVMIsNull(value) } != 0 && unsafe { LLVMGetVolatile(store) } == 0 &&
        unsafe { LLVMGetOrdering(store) } == 0
}

// !2316: declare the headered entry while the payload entry is still being
// constructed. The temporary CHIR mapping selects this body during emission;
// GetOrInsertCGFunction installs the outer entry after its constructor returns.
private func CreateFunctionWrapperForWithTIBody(chirFunc: ArenaFunction, cgMod: CGModule): LLVMValueRef {
    let cgFunc = cgMod.GetOrInsertCGFunction(chirFunc, forWithTIWrapper: true)
    let reader = cgMod.GetFrozenBody(chirFunc).getOrThrow()
    cgMod.WithArenaBody(chirFunc, reader, { body =>
        try (unwindBlockScope = CodeGenUnwindBlockScope(cgMod, LLVMNullBasicBlock())) {
            cgMod.MapFunctionParameters(chirFunc, cgFunc)
            EmitArenaBasicBlocks(cgMod, body, cgFunc)
        }
        for (i in 0..body.mappedBlocks.size) { body.mappedBlocks[i] = None }
    })
    return cgFunc.GetRawFunction()
}

private func CreateFunctionWrapperForNormalCases(function: LLVMValueRef, wrapperF: LLVMValueRef,
    signature: ArenaCGFunctionSignature, cgMod: CGModule): Unit {
    cgMod.SetExceptionIntrinsicPersonality(wrapperF)
    SetCangjieGC(wrapperF)

    let args = ArrayList<LLVMValueRef>()
    let paramCount = unsafe { LLVMCountParams(wrapperF) }
    var paramIdx: UInt32 = 0u32
    while (paramIdx < paramCount) {
        args.add(unsafe { LLVMGetParam(wrapperF, paramIdx) })
        paramIdx++
    }

    var bb = LLVMNullBasicBlock()
    try (nameCString = unsafe { LibC.mallocCString("entry") }.asResource()) {
        bb = unsafe { LLVMAppendBasicBlockInContext(cgMod.GetLLVMContext().raw, wrapperF, nameCString.value) }
    }
    try (builder = IRBuilder2(cgMod, bb),
        unwindBlockScope = CodeGenUnwindBlockScope(cgMod, LLVMNullBasicBlock())) {
        if (cgMod.GetCGContext().GetCompileOptions().enableCompileDebug) {
            let allocasBB = builder.CreateEntryBasicBlockBeforeFirst(wrapperF, "allocas")
            builder.SetInsertPoint(allocasBB)
            builder.CreateBr(bb)
            builder.SetInsertPoint(bb)
        }
        let p1i8 = unsafe { LLVMPointerType(LLVMInt8TypeInContext(cgMod.GetLLVMContext().raw), 1u32) }
        let thisValOffset = signature.GetReceiverIndex()
        let thisVal = unsafe { LLVMGetParam(wrapperF, UInt32(thisValOffset)) }
        try (nameCString = unsafe { LibC.mallocCString("this.withTI") }.asResource()) {
            unsafe { LLVMSetValueName2(thisVal, nameCString.value, UIntNative("this.withTI".size)) }
        }
        let receiverType = cgMod.GetArenaCGType(DeRef(signature.GetParamType(cgMod, 0).GetOriginal()))
        let paramDerefType = receiverType.GetLLVMType()
        let p1This = unsafe { LLVMPointerType(paramDerefType, 1u32) }
        var dataPtr = if (signature.HasHeaderedValueReceiver()) {
            builder.CreateReceiverCopyFromHeader(thisVal,
                DeRef(signature.GetParamType(cgMod, 0).GetOriginal()))
        } else {
            builder.CreateBitCast(builder.GetPayloadFromObject(thisVal), p1This)
        }
        if (!signature.HasHeaderedValueReceiver() && !signature.ReceiverHasBasePtr()) {
            if (let Some(size) <- receiverType.GetSize()) {
                // A specialized wrapper copies one concrete receiver. A TypeInfo byte
                // count is not an element count for a typed alloca.
                let tmp = builder.CreateEntryAlloca(paramDerefType)
                if (builder.IsTypeContainsRef(paramDerefType)) {
                    builder.CreateCJMemSetStructWith0(tmp)
                    builder.CallGCReadStruct(tmp, thisVal, dataPtr, builder.GetSizeT(UInt64(size)), paramDerefType,
                        untrustedRef: builder.IsUntrustedRefCHIRType(receiverType.GetOriginal()))
                } else {
                    builder.CallGCReadGenericPayload(tmp, thisVal, builder.GetInt32(size))
                }
                dataPtr = tmp
            } else {
                let ti = builder.GetTypeInfoFromObject(thisVal)
                let size = builder.GetSizeFromTypeInfo(ti)
                let byte = unsafe { LLVMInt8TypeInContext(cgMod.GetLLVMContext().raw) }
                let tmp = unsafe { LLVMBuildArrayAlloca(builder.GetBuilder().raw, byte, size, EMPTY_CSTRING) }
                builder.CallGCReadGenericPayload(tmp, thisVal, size)
                dataPtr = tmp
            }
        }

        let callArgs = ArrayList<LLVMValueRef>()
        var argIdx: Int64 = 0
        while (argIdx < args.size) {
            if (argIdx == thisValOffset) {
                callArgs.add(dataPtr)
                if (signature.ReceiverHasBasePtr()) {
                    callArgs.add(builder.CreateBitCast(thisVal, p1i8))
                }
            } else {
                callArgs.add(args[argIdx])
            }
            argIdx++
        }
        let res = builder.CreateCallOrInvoke(function, callArgs)
        let retInst = if (unsafe { LLVMGetTypeKind(LLVMGetReturnType(LLVMGlobalGetValueType(function))) } == 0) {
            builder.CreateRetVoid()
        } else {
            builder.CreateRet(res)
        }
        cgMod.GetCGContext().AddCallBaseToInline(res, retInst)
    }
}

private func CreateFunctionWrapper(function: LLVMValueRef, signature: ArenaCGFunctionSignature, chirFunc: ArenaFunction,
    cgMod: CGModule): LLVMValueRef {
    if (HasAttributeAtIndex(function, UInt32.Max, "wrapper") ||
        HasAttributeAtIndex(function, UInt32.Max, THIS_PARAM_HAS_TI_ATTR)) {
        return function
    }
    let cgCtx = cgMod.GetCGContext()
    if (chirFunc.TestAttr(Attribute.STATIC) || signature.wrapped) {
        return LLVMNullValue()
    }

    let outerType = chirFunc.GetParentCustomTypeOrExtendedType() ?? return LLVMNullValue()
    if (!outerType.IsStruct()) { return LLVMNullValue() }
    let receiver = cgMod.GetArenaCGType(outerType)
    if (receiver.GetSize().isSome()) { return LLVMNullValue() }

    let wrapperFName = LLVMCStringToString(unsafe { LLVMGetValueName(function) }) ?? ""
    let withoutTIName = wrapperFName + POSTFIX_WITHOUT_TI
    try (nameCString = unsafe { LibC.mallocCString(withoutTIName) }.asResource()) {
        unsafe { LLVMSetValueName2(function, nameCString.value, UIntNative(withoutTIName.size)) }
    }
    AddFnAttr(function, HAS_WITH_TI_WRAPPER_ATTR)

    if (!cgCtx.GetCompileOptions().enableCompileDebug && !signature.ReceiverHasBasePtr() &&
        receiver.IsDynamicStruct() && !cgCtx.IsValueOfOtherLLVMModule(chirFunc)) {
        return CreateFunctionWrapperForWithTIBody(chirFunc, cgMod)
    }

    let wrapper = signature.ReceiverWrapper()
    let wrapperF = cgMod.GetOrInsertFunction(wrapperFName, wrapper.LLVMType())
    wrapper.SetAggregateParamAttributes(wrapperF)
    wrapper.SetSRetAttributes(wrapperF)
    AddLinkageTypeMetadata(wrapperF, GetLinkageTypeOfGlobalObject(function), cgCtx.IsCGParallelEnabled())
    if (!cgCtx.IsValueOfOtherLLVMModule(chirFunc)) {
        CreateFunctionWrapperForNormalCases(function, wrapperF, signature, cgMod)
    }
    return wrapperF
}

public class CGFunction <: CGValue {
    private let cgMod: CGModule
    private let chirFunc: ArenaSymbol
    public let signature: ArenaCGFunctionSignature
    private var wrapperF: LLVMValueRef = LLVMNullValue()
    public let genericParamsMap: HashMap<ChirTypeId, (IRBuilder2) -> LLVMValueRef> =
        HashMap<ChirTypeId, (IRBuilder2) -> LLVMValueRef>()
    public let genericParamsNameMap: HashMap<String, (IRBuilder2) -> LLVMValueRef> =
        HashMap<String, (IRBuilder2) -> LLVMValueRef>()

    public init(function: LLVMValueRef, signature: ArenaCGFunctionSignature, chirFunc: ArenaFunction, cgMod: CGModule) {
        super(function, cgMod.ResolveType(signature.signature.id))
        this.cgMod = cgMod
        this.chirFunc = chirFunc
        this.signature = signature
        if (signature.cABI.isSome()) {
            cgMod.RememberCSignature(signature)
            return
        }
        for ((structArgIdx, _) in signature.GetStructParamNeedsBasePtrIndices()) {
            let basePtrArg = unsafe { LLVMGetParam(function, UInt32(structArgIdx + 1)) }
            let curArg = unsafe { LLVMGetParam(function, UInt32(structArgIdx)) }
            let curArgName = LLVMCStringToString(unsafe { LLVMGetValueName(curArg) }) ?? ""
            let basePtrName = curArgName + BASEPTR_SUFFIX
            try (nameCString = unsafe { LibC.mallocCString(basePtrName) }.asResource()) {
                unsafe { LLVMSetValueName2(basePtrArg, nameCString.value, UIntNative(basePtrName.size)) }
            }
            cgMod.GetCGContext().SetBasePtr(curArg, basePtrArg)
        }
        wrapperF = CreateFunctionWrapper(function, signature, chirFunc, cgMod)
    }

    public func GetOriginal(): ArenaSymbol { return chirFunc }
    // A function used as a value must enter the copying wrapper. Direct body
    // calls explicitly use GetRawFunction and prepare their own fresh copy.
    public override func GetRawValue(): LLVMValueRef {
        if (!wrapperF.isNull() && signature.HasHeaderedValueReceiver()) { return wrapperF }
        return super.GetRawValue()
    }
    public func GetRawFunction(): LLVMValueRef { return super.GetRawValue() }
    public func IsSRet(): Bool { return signature.HasSRet() }

    public func GetWrapperFunction(): LLVMValueRef { return wrapperF }
    public func SetWrapperFunction(wrapper: LLVMValueRef): Unit { wrapperF = wrapper }

    public func GetArgByIndexFromCHIR(index: Int64): LLVMValueRef {
        return unsafe { LLVMGetParam(GetRawFunction(), UInt32(signature.GetRealArgIndices()[index])) }
    }

    public func Opt(): Unit {
        let rawFunction = GetRawFunction()
        CGFunction.RemoveUnreachableBlocks(rawFunction)
        CGFunction.EraseReplaceableAlloca(cgMod, rawFunction)
        CGFunction.AddZeroInitForStructWithRefField(cgMod, rawFunction)
        LICMOptimizer(cgMod, this).Run()
    }

    public func DumpIR(): Unit {
        println("CGFunction " + chirFunc.GetIdentifierWithoutPrefix())
    }

    public static func RemoveUnreachableBlocks(function: LLVMValueRef): Unit {
        if (function.isNull() || unsafe { LLVMIsDeclaration(function) } != 0) {
            return
        }
        unsafe { LLVMSelfhostRemoveUnreachableBlocks(function) }
    }

    public static func EraseUselessLoadAndAlloca(function: LLVMValueRef): Unit {
        if (function.isNull() || unsafe { LLVMIsDeclaration(function) } != 0) {
            return
        }
        let unusedLoads = ArrayList<LLVMValueRef>()
        var block = unsafe { LLVMGetFirstBasicBlock(function) }
        while (!block.isNull()) {
            CGFunction.CollectInstructions(block, 27, unusedLoads)
            block = unsafe { LLVMGetNextBasicBlock(block) }
        }
        CGFunction.EraseInstructions(unusedLoads)

        let unusedAllocas = ArrayList<LLVMValueRef>()
        let entryBlock = unsafe { LLVMGetEntryBasicBlock(function) }
        if (!entryBlock.isNull()) {
            CGFunction.CollectInstructions(entryBlock, 26, unusedAllocas)
        }
        CGFunction.EraseInstructions(unusedAllocas)
    }

    private static func CollectInstructions(block: LLVMBasicBlockRef, opcode: Int32,
        output: ArrayList<LLVMValueRef>): Unit {
        var inst = unsafe { LLVMGetFirstInstruction(block) }
        while (!inst.isNull()) {
            if (unsafe { LLVMGetInstructionOpcode(inst) } == opcode && CGFunction.HasNoUse(inst)) {
                output.add(inst)
            }
            inst = unsafe { LLVMGetNextInstruction(inst) }
        }
    }

    private static func EraseInstructions(instructions: ArrayList<LLVMValueRef>): Unit {
        var idx: Int64 = 0
        while (idx < instructions.size) {
            unsafe { LLVMInstructionEraseFromParent(instructions[idx]) }
            idx++
        }
    }

    public static func HasNoUse(value: LLVMValueRef): Bool {
        return unsafe { LLVMGetFirstUse(value) }.isNull()
    }

    public static func EraseReplaceableAlloca(cgMod: CGModule, function: LLVMValueRef): Unit {
        if (cgMod.GetCGContext().GetCompileOptions().enableCompileDebug || function.isNull() ||
            unsafe { LLVMIsDeclaration(function) } != 0) {
            return
        }
        let entryBlock = unsafe { LLVMGetEntryBasicBlock(function) }
        if (entryBlock.isNull()) {
            return
        }
        let unnamedAllocas = ArrayList<LLVMValueRef>()
        var inst = unsafe { LLVMGetFirstInstruction(entryBlock) }
        while (!inst.isNull()) {
            if (unsafe { LLVMGetInstructionOpcode(inst) } == LLVM_ALLOCA_OPCODE) {
                let elementType = unsafe { LLVMGetAllocatedType(inst) }
                if (unsafe { LLVMGetTypeKind(elementType) } == LLVM_STRUCT_TYPE_KIND) {
                    let typeName = LLVMCStringToString(unsafe { LLVMGetStructName(elementType) }) ?? ""
                    if (typeName == UNIT_TYPE_STR) {
                        unnamedAllocas.add(inst)
                    }
                }
            }
            inst = unsafe { LLVMGetNextInstruction(inst) }
        }
        CGFunction.EraseReplaceableInsts(function, unnamedAllocas)
    }

    private static func EraseReplaceableInsts(function: LLVMValueRef, insts: ArrayList<LLVMValueRef>): Unit {
        if (insts.size <= 1) {
            return
        }
        let specificInst = insts[0]
        let entryBlock = unsafe { LLVMGetEntryBasicBlock(function) }
        let firstInst = unsafe { LLVMGetFirstInstruction(entryBlock) }
        unsafe { LLVMSelfhostInstructionMoveBefore(specificInst, firstInst) }

        var replaceIdx: Int64 = 1
        while (replaceIdx < insts.size) {
            unsafe { LLVMReplaceAllUsesWith(insts[replaceIdx], specificInst) }
            replaceIdx++
        }
        var eraseIdx: Int64 = 1
        while (eraseIdx < insts.size) {
            unsafe { LLVMInstructionEraseFromParent(insts[eraseIdx]) }
            eraseIdx++
        }
        if (CGFunction.HasNoUse(specificInst)) {
            unsafe { LLVMInstructionEraseFromParent(specificInst) }
        }
    }

    public static func AddZeroInitForStructWithRefField(cgMod: CGModule, function: LLVMValueRef): Unit {
        if (function.isNull() || unsafe { LLVMIsDeclaration(function) } != 0) {
            return
        }
        let entryBlock = unsafe { LLVMGetFirstBasicBlock(function) }
        CJC_ASSERT(!entryBlock.isNull())

        try (builder = IRBuilder2(cgMod)) {
            let structAllocas = ArrayList<LLVMValueRef>()
            var inst = unsafe { LLVMGetFirstInstruction(entryBlock) }
            while (!inst.isNull()) {
                if (unsafe { LLVMGetInstructionOpcode(inst) } == LLVM_ALLOCA_OPCODE) {
                    let allocatedType = unsafe { LLVMGetAllocatedType(inst) }
                    if (!allocatedType.isNull() && unsafe { LLVMGetTypeKind(allocatedType) } == LLVM_STRUCT_TYPE_KIND &&
                        builder.IsTypeContainsRef(allocatedType)) {
                        structAllocas.add(inst)
                    }
                }
                inst = unsafe { LLVMGetNextInstruction(inst) }
            }

            let options = cgMod.GetCGContext().GetCompileOptions()
            let foldZeroStore = !options.enableCompileDebug &&
                (options.optimizationLevel == OptimizationLevel.O2 || options.optimizationLevel == OptimizationLevel.O3)
            var loopInfo = LLVMSelfhostNullLoopInfo()
            for (alloca in structAllocas) {
                // The verifier requires cj.memset. When it immediately precedes
                // the full zero store from CreateEntryAlloca, it already clears
                // every root before the first possible safepoint.
                let next = unsafe { LLVMGetNextInstruction(alloca) }
                if (!next.isNull() && unsafe { LLVMGetInstructionOpcode(next) } == LLVM_STORE_OPCODE &&
                    unsafe { LLVMGetOperand(next, 1u32) }.toUIntNative() == alloca.toUIntNative()) {
                    builder.SetInsertPointBefore(next)
                    let clear = builder.CreateCJMemSetStructWith0(alloca)
                    if (foldZeroStore && !clear.isNull() &&
                        IsPlainStructZeroStore(next, unsafe { LLVMGetAllocatedType(alloca) })) {
                        unsafe { LLVMInstructionEraseFromParent(next) }
                    }
                    continue
                }
                if (loopInfo.isNull()) {
                    loopInfo = unsafe { LLVMSelfhostCreateLoopInfo(function) }
                    CJC_ASSERT(!loopInfo.isNull())
                }
                let basicBlocks = ArrayList<LLVMBasicBlockRef>()
                var useRef = unsafe { LLVMSelfhostGetFirstUse(alloca) }
                while (!useRef.isNull()) {
                    let userInstruction = unsafe { LLVMSelfhostGetUserInstruction(useRef) }
                    if (!userInstruction.isNull()) {
                        let userBlock = unsafe { LLVMGetInstructionParent(userInstruction) }
                        if (!userBlock.isNull()) {
                            var containsUserBlock = false
                            for (basicBlock in basicBlocks) {
                                if (basicBlock.toUIntNative() == userBlock.toUIntNative()) {
                                    containsUserBlock = true
                                    break
                                }
                            }
                            if (!containsUserBlock) {
                                basicBlocks.add(userBlock)
                            }
                        }
                    }
                    useRef = unsafe { LLVMSelfhostGetNextUse(useRef) }
                }

                let nearestCommonAncestor = if (basicBlocks.isEmpty()) {
                    unsafe { LLVMGetInstructionParent(alloca) }
                } else {
                    CGFunction.GetNearestCommonAncestorOfBasicBlocks(basicBlocks)
                }
                CJC_ASSERT(!nearestCommonAncestor.isNull())
                var insertPoint = unsafe { LLVMGetBasicBlockTerminator(nearestCommonAncestor) }
                useRef = unsafe { LLVMSelfhostGetFirstUse(alloca) }
                while (!useRef.isNull()) {
                    let userInstruction = unsafe { LLVMSelfhostGetUserInstruction(useRef) }
                    if (!userInstruction.isNull() &&
                        unsafe { LLVMGetInstructionParent(userInstruction) }.toUIntNative() ==
                        nearestCommonAncestor.toUIntNative() &&
                        unsafe { LLVMSelfhostInstructionComesBefore(userInstruction, insertPoint) } != 0) {
                        insertPoint = userInstruction
                    }
                    useRef = unsafe { LLVMSelfhostGetNextUse(useRef) }
                }
                CJC_ASSERT(!insertPoint.isNull())

                let loopRef = unsafe { LLVMSelfhostLoopInfoGetLoopFor(loopInfo, unsafe {
                    LLVMGetInstructionParent(insertPoint)
                }) }
                if (!loopRef.isNull()) {
                    let outermostLoop = unsafe { LLVMSelfhostLoopGetOutermostLoop(loopRef) }
                    let header = unsafe { LLVMSelfhostLoopGetHeader(outermostLoop) }
                    let predecessorCount = unsafe { LLVMSelfhostGetBasicBlockPredecessorCount(header) }
                    try (predecessors = LibC.malloc<LLVMBasicBlockRef>(count: Int64(predecessorCount)).asResource()) {
                        unsafe { LLVMSelfhostGetBasicBlockPredecessors(header, predecessors.value) }
                        var predecessorIdx: UInt32 = 0u32
                        while (predecessorIdx < predecessorCount) {
                            let predecessor = unsafe { (predecessors.value + Int64(predecessorIdx)).read() }
                            if (unsafe { LLVMSelfhostLoopContainsBasicBlock(outermostLoop, predecessor) } == 0) {
                                let predecessorTerminator = unsafe { LLVMGetBasicBlockTerminator(predecessor) }
                                CJC_ASSERT(!predecessorTerminator.isNull())
                                builder.SetInsertPointBefore(predecessorTerminator)
                                builder.CreateCJMemSetStructWith0(alloca)
                            }
                            predecessorIdx++
                        }
                    }
                } else {
                    builder.SetInsertPointBefore(insertPoint)
                    builder.CreateCJMemSetStructWith0(alloca)
                }
            }
            if (!loopInfo.isNull()) { unsafe { LLVMSelfhostDisposeLoopInfo(loopInfo) } }
        }
    }

    private static func GetNearestCommonAncestorOfBasicBlocks(
        basicBlocks: ArrayList<LLVMBasicBlockRef>): LLVMBasicBlockRef {
        if (basicBlocks.isEmpty()) {
            return LLVMNullBasicBlock()
        }
        var result = LLVMNullBasicBlock()
        try (blockPtr = LibC.malloc<LLVMBasicBlockRef>(count: basicBlocks.size).asResource()) {
            var blockIdx: Int64 = 0
            while (blockIdx < basicBlocks.size) {
                unsafe { (blockPtr.value + blockIdx).write(basicBlocks[blockIdx]) }
                blockIdx++
            }
            result = unsafe {
                LLVMSelfhostGetNearestCommonAncestorOfBasicBlocks(blockPtr.value, UInt32(basicBlocks.size))
            }
        }
        return result
    }
}
