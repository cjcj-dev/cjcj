package cjcj::codegen

import cjcj::chir.ChirTypeId
import cjcj::utils.CJC_ASSERT
import std.collection.*

// Existing LLVM Core C API, kept local to the debug call rewrite.
@When[os != "JS"]
foreign {
    func LLVMCountIncoming(phi: LLVMValueRef): UInt32
    func LLVMGetIncomingValue(phi: LLVMValueRef, index: UInt32): LLVMValueRef
    func LLVMGetIncomingBlock(phi: LLVMValueRef, index: UInt32): LLVMBasicBlockRef
    func LLVMIsAPHINode(value: LLVMValueRef): LLVMValueRef
}

private func RedirectReceiverWritebackPHIs(builder: IRBuilder2, destination: LLVMBasicBlockRef,
    oldPredecessor: LLVMBasicBlockRef, edge: LLVMBasicBlockRef): Unit {
    var phi = unsafe { LLVMGetFirstInstruction(destination) }
    while (!phi.isNull() && !unsafe { LLVMIsAPHINode(phi) }.isNull()) {
        let next = unsafe { LLVMGetNextInstruction(phi) }
        let values = ArrayList<LLVMValueRef>()
        let blocks = ArrayList<LLVMBasicBlockRef>()
        let count = unsafe { LLVMCountIncoming(phi) }
        var index = 0u32
        while (index < count) {
            values.add(unsafe { LLVMGetIncomingValue(phi, index) })
            let incoming = unsafe { LLVMGetIncomingBlock(phi, index) }
            blocks.add(if (incoming.toUIntNative() == oldPredecessor.toUIntNative()) { edge } else { incoming })
            index++
        }
        builder.SetInsertPointBefore(phi)
        let replacement = builder.CreatePHI(unsafe { LLVMTypeOf(phi) }, name: "receiver.writeback.phi")
        builder.AddIncoming(replacement, values, blocks)
        unsafe {
            LLVMSelfhostInstructionCopyMetadata(replacement, phi)
            LLVMReplaceAllUsesWith(phi, replacement)
            LLVMInstructionEraseFromParent(phi)
        }
        phi = next
    }
}

func RewriteDebugReceiverCalls(cgMod: CGModule): Unit {
    if (!cgMod.GetCGContext().GetCompileOptions().enableCompileDebug) {
        return
    }

    try (irBuilder = IRBuilder2(cgMod)) {
        let callBasesToReplace = cgMod.GetCGContext().GetCallBasesToReplace()
        for (item in callBasesToReplace) {
            irBuilder.SetInsertCGFunction(item.cgFuncCaller)
            let oldCall = item.callWithoutTI
            irBuilder.SetInsertPointBefore(oldCall)
            let hasSRet = unsafe { LLVMSelfhostCallBaseHasStructRetAttr(oldCall) } != 0
            let receiverType = item.cgFuncCallee.signature
            let thisParamOffset = receiverType.GetReceiverIndex()
            let thisParamWithoutTI = unsafe { LLVMSelfhostCallBaseGetArgOperand(oldCall, UInt32(thisParamOffset)) }
            let argsVal = ArrayList<LLVMValueRef>()
            let argCount = unsafe { LLVMSelfhostCallBaseArgSize(oldCall) }
            var argIdx: UInt32 = 0u32
            while (argIdx < argCount) {
                argsVal.add(unsafe { LLVMSelfhostCallBaseGetArgOperand(oldCall, argIdx) })
                argIdx++
            }
            var basePtr = LLVMNullValue()
            if (receiverType.ReceiverHasBasePtr()) {
                let basePtrIndex = thisParamOffset + 1
                basePtr = argsVal[basePtrIndex]
                argsVal.remove(at: basePtrIndex)
            }

            let thisCHIRType = DeRef(item.thisParamType)
            let writeKind = RegionWriteKind(thisCHIRType)
            let typeInfoCacheMap = cgMod.GetCGContext().genericParamsCacheMap
            let insertFunctionKey = irBuilder.GetInsertFunction().toUIntNative()
            if (!typeInfoCacheMap.contains(insertFunctionKey)) {
                typeInfoCacheMap[insertFunctionKey] = HashMap<ChirTypeId, LLVMValueRef>()
            }
            typeInfoCacheMap[insertFunctionKey].clear()
            let blockKey = irBuilder.GetInsertBlock().toUIntNative()
            let sizeCacheMap = cgMod.GetCGContext().genericParamsSizeBlockLevelCacheMap
            if (!sizeCacheMap.contains(blockKey)) {
                sizeCacheMap[blockKey] = HashMap<UIntNative, LLVMValueRef>()
            }
            sizeCacheMap[blockKey].clear()
            let thisParamTypeInfo = irBuilder.CreateTypeInfo(thisCHIRType)
            let size32 = irBuilder.GetLayoutSize_32(thisCHIRType)
            let nativeSize = irBuilder.CreateZExtOrTrunc(size32, irBuilder.GetSizetLLVMType())
            let thisParamWithTI = if (receiverType.HasHeaderedValueReceiver()) {
                thisParamWithoutTI
            } else {
                irBuilder.CallAllocaGenericWithTypeInfoAndSize(thisCHIRType, thisParamTypeInfo, size32)
            }
            argsVal[thisParamOffset] = thisParamWithTI

            let payloadPtr = irBuilder.GetPayloadFromObject(thisParamWithTI)
            let thisCGType = cgMod.GetArenaCGType(thisCHIRType)
            let thisLLVMType = thisCGType.GetLLVMType()
            if (receiverType.HasHeaderedValueReceiver()) {
                // Already a fresh headered value; the wrapper makes its own
                // shallow copy. Never interpret this header as native payload.
            } else if (irBuilder.IsTypeContainsRef(thisLLVMType)) {
                if (item.isCalleeMutOrCtor) {
                    let load = irBuilder.CreateEntryAlloca(thisLLVMType)
                    let _ = irBuilder.CreateCJMemSetStructWith0(load)
                    irBuilder.CallGCReadAgg(thisLLVMType, ArrayList<LLVMValueRef>(
                        [load, basePtr, thisParamWithoutTI, nativeSize]),
                        untrustedRef: irBuilder.IsUntrustedRefCHIRType(thisCHIRType))
                    irBuilder.CallGCWriteAgg(thisLLVMType, ArrayList<LLVMValueRef>(
                        [thisParamWithTI, payloadPtr, load, nativeSize]), writeKind: writeKind)
                } else {
                    let sourceBase: Option<LLVMValueRef> = if (basePtr.isNull()) { None } else { Some(basePtr) }
                    irBuilder.CallGCWriteAgg(thisLLVMType, ArrayList<LLVMValueRef>(
                        [thisParamWithTI, payloadPtr, thisParamWithoutTI, nativeSize]),
                        sourceBase: sourceBase, writeKind: writeKind)
                }
            } else {
                irBuilder.CallGCWriteGenericPayloadFromSrc(
                    thisParamWithTI, thisParamWithoutTI, size32, thisParamTypeInfo,
                    isLocal: thisCHIRType.IsLocalRegion())
            }

            let callee = item.cgFuncCallee.GetWrapperFunction()
            CJC_ASSERT(!callee.isNull())
            let calleeType = unsafe { LLVMGlobalGetValueType(callee) }
            var newCall = LLVMNullValue()
            var writebackDestination = LLVMNullBasicBlock()
            var writebackEdge = LLVMNullBasicBlock()
            if (unsafe { LLVMSelfhostIsCallInst(oldCall) } != 0) {
                newCall = irBuilder.CreateCall(callee, calleeType, argsVal)
                irBuilder.SetInsertPointBefore(unsafe { LLVMGetNextInstruction(oldCall) })
            } else if (unsafe { LLVMSelfhostIsInvokeInst(oldCall) } != 0) {
                let normalDest = unsafe { LLVMSelfhostInvokeGetNormalDest(oldCall) }
                let unwindDest = unsafe { LLVMSelfhostInvokeGetUnwindDest(oldCall) }
                if (item.isCalleeMutOrCtor) {
                    let parent = unsafe { LLVMGetBasicBlockParent(LLVMGetInstructionParent(oldCall)) }
                    writebackEdge = irBuilder.CreateBasicBlockAtEnd(parent, "receiver.writeback")
                    writebackDestination = normalDest
                    newCall = irBuilder.CreateInvoke(callee, calleeType, writebackEdge, unwindDest, argsVal)
                    RedirectReceiverWritebackPHIs(irBuilder, normalDest,
                        unsafe { LLVMGetInstructionParent(oldCall) }, writebackEdge)
                    irBuilder.SetInsertPoint(writebackEdge)
                } else {
                    newCall = irBuilder.CreateInvoke(callee, calleeType, normalDest, unwindDest, argsVal)
                }
            }
            CJC_ASSERT(!newCall.isNull())
            if (hasSRet) {
                let sretAttr = unsafe { LLVMSelfhostCallBaseGetStructRetAttr(oldCall) }
                unsafe { LLVMSelfhostCallBaseAddAttributeAtIndex(newCall, 1u32, sretAttr) }
                AddAttributeAtIndex(newCall, 1u32, "noalias")
            }
            unsafe {
                LLVMSelfhostInstructionCopyMetadata(newCall, oldCall)
                LLVMReplaceAllUsesWith(oldCall, newCall)
                LLVMInstructionEraseFromParent(oldCall)
            }

            if (!item.isCalleeMutOrCtor) {
                continue
            }
            if (let None <- thisCGType.GetSize()) {
                // The i8 representation of an unsized generic is not a
                // one-byte/no-reference layout. Keep the actual field owner
                // and let the generic barrier copy the boxed payload using
                // its dynamic size and reference layout.
                let owner = irBuilder.GetTrackedManagedBase(thisParamWithoutTI) ?? basePtr
                irBuilder.CallGCWriteGeneric(owner, thisParamWithoutTI, thisParamWithTI, size32, writeKind: writeKind)
            } else if (irBuilder.IsTypeContainsRef(thisLLVMType)) {
                let load = irBuilder.CreateEntryAlloca(thisLLVMType)
                let _ = irBuilder.CreateCJMemSetStructWith0(load)
                irBuilder.CallGCReadAgg(thisLLVMType, ArrayList<LLVMValueRef>(
                    [load, thisParamWithTI, payloadPtr, nativeSize]),
                    untrustedRef: irBuilder.IsUntrustedRefCHIRType(thisCHIRType))
                irBuilder.CallGCWriteAgg(thisLLVMType, ArrayList<LLVMValueRef>(
                    [basePtr, thisParamWithoutTI, load, nativeSize]), writeKind: writeKind)
            } else {
                // The original receiver is a headerless payload, not the boxed
                // destination expected by gcwrite/gcread.generic. For a native
                // AS0->AS1 view use its original storage, without introducing
                // typed-copy uses of the restricted addrspacecast result.
                var nativeReceiver = LLVMNullValue()
                if (unsafe { LLVMGetPointerAddressSpace(LLVMTypeOf(thisParamWithoutTI)) } == 0u32) {
                    nativeReceiver = thisParamWithoutTI
                } else if (unsafe { LLVMSelfhostIsAddrSpaceCastOperator(thisParamWithoutTI) } != 0) {
                    let origin = unsafe { LLVMSelfhostAddrSpaceCastOperatorGetOperand(thisParamWithoutTI) }
                    if (unsafe { LLVMGetPointerAddressSpace(LLVMTypeOf(origin)) } == 0u32) {
                        nativeReceiver = IRBuilder2.GetNativePayloadSource(thisParamWithoutTI)
                    }
                }
                if (!nativeReceiver.isNull()) {
                    irBuilder.CallGCReadGenericPayload(nativeReceiver, thisParamWithTI, size32)
                } else {
                    // A true managed field retains its address space and its
                    // known no-reference layout; never cast that field to AS0.
                    let load = irBuilder.CreateEntryAlloca(thisLLVMType)
                    irBuilder.CallGCReadGenericPayload(load, thisParamWithTI, size32)
                    irBuilder.CopyNoRefOrMemCpy(thisLLVMType, thisParamWithoutTI, load, nativeSize)
                }
            }
            if (!writebackDestination.isNull()) {
                irBuilder.CreateBr(writebackDestination)
            }
        }
    }
}
