package cjcj::codegen

import std.collection.HashMap
import std.sync.{AtomicReference, Mutex}

// Match LLVM's opaque C pointer types. Only the pointers cross the ABI.
// Passing a one-field struct by value can introduce byval after the SysV
// argument registers fill up, or coerce the pointer to i64 on other targets.
@C public struct LLVMOpaqueContext {}
@C public struct LLVMOpaqueModule {}
@C public struct LLVMOpaqueType {}
@C public struct LLVMOpaqueValue {}
@C public struct LLVMOpaqueBasicBlock {}
@C public struct LLVMOpaqueBuilder {}
@C public struct LLVMOpaqueMemoryBuffer {}
@C public struct LLVMOpaqueMetadata {}
@C public struct LLVMOpaqueNamedMDNode {}
@C public struct LLVMOpaqueValueMetadataEntry {}
@C public struct LLVMOpaqueAttribute {}
@C public struct LLVMOpaqueUse {}
@C public struct LLVMOpaqueComdat {}
@C public struct LLVMOpaqueDIBuilder {}
@C public struct LLVMOpaqueSelfhostLoopInfo {}
@C public struct LLVMOpaqueSelfhostLoop {}
@C public struct LLVMOpaqueSelfhostValueToValueMap {}
@C public struct LLVMOpaqueTargetData {}

public type LLVMContextRef = CPointer<LLVMOpaqueContext>
public type LLVMModuleRef = CPointer<LLVMOpaqueModule>
public type LLVMTypeRef = CPointer<LLVMOpaqueType>
public type LLVMValueRef = CPointer<LLVMOpaqueValue>
public type LLVMBasicBlockRef = CPointer<LLVMOpaqueBasicBlock>
public type LLVMBuilderRef = CPointer<LLVMOpaqueBuilder>
public type LLVMMemoryBufferRef = CPointer<LLVMOpaqueMemoryBuffer>
public type LLVMMetadataRef = CPointer<LLVMOpaqueMetadata>
public type LLVMNamedMDNodeRef = CPointer<LLVMOpaqueNamedMDNode>
public type LLVMValueMetadataEntry = CPointer<LLVMOpaqueValueMetadataEntry>
public type LLVMAttributeRef = CPointer<LLVMOpaqueAttribute>
public type LLVMUseRef = CPointer<LLVMOpaqueUse>
public type LLVMComdatRef = CPointer<LLVMOpaqueComdat>
public type LLVMDIBuilderRef = CPointer<LLVMOpaqueDIBuilder>
public type LLVMSelfhostLoopInfoRef = CPointer<LLVMOpaqueSelfhostLoopInfo>
public type LLVMSelfhostLoopRef = CPointer<LLVMOpaqueSelfhostLoop>
public type LLVMSelfhostValueToValueMapRef = CPointer<LLVMOpaqueSelfhostValueToValueMap>
public type LLVMTargetDataRef = CPointer<LLVMOpaqueTargetData>

public enum LLVMLinkage {
    | External
    | AvailableExternally
    | LinkOnceAny
    | LinkOnceODR
    | WeakAny
    | WeakODR
    | Appending
    | Internal
    | Private
    | ExternalWeak
    | Common
}

public enum LLVMUnnamedAddr {
    | NoUnnamedAddr
    | LocalUnnamedAddr
    | GlobalUnnamedAddr
}

public enum LLVMVerifierFailureAction {
    | AbortProcess
    | PrintMessage
    | ReturnStatus
}

public enum LLVMIntPredicate {
    | EQ | NE | UGT | UGE | ULT | ULE | SGT | SGE | SLT | SLE
}

public enum LLVMRealPredicate {
    | False | OEQ | OGT | OGE | OLT | OLE | ONE | ORD | UNO | UEQ | UGT | UGE | ULT | ULE | UNE | True
}

public func LLVMLinkageValue(linkage: LLVMLinkage): Int32 {
    return match (linkage) {
        case LLVMLinkage.External => 0
        case LLVMLinkage.AvailableExternally => 1
        case LLVMLinkage.LinkOnceAny => 2
        case LLVMLinkage.LinkOnceODR => 3
        case LLVMLinkage.WeakAny => 5
        case LLVMLinkage.WeakODR => 6
        case LLVMLinkage.Appending => 7
        case LLVMLinkage.Internal => 8
        case LLVMLinkage.Private => 9
        case LLVMLinkage.ExternalWeak => 12
        case LLVMLinkage.Common => 14
    }
}

public func LLVMUnnamedAddrValue(value: LLVMUnnamedAddr): Int32 {
    return match (value) {
        case LLVMUnnamedAddr.NoUnnamedAddr => 0
        case LLVMUnnamedAddr.LocalUnnamedAddr => 1
        case LLVMUnnamedAddr.GlobalUnnamedAddr => 2
    }
}

public func LLVMVerifierFailureActionValue(action: LLVMVerifierFailureAction): Int32 {
    return match (action) {
        case LLVMVerifierFailureAction.AbortProcess => 0
        case LLVMVerifierFailureAction.PrintMessage => 1
        case LLVMVerifierFailureAction.ReturnStatus => 2
    }
}

public func LLVMIntPredicateValue(predicate: LLVMIntPredicate): Int32 {
    return match (predicate) {
        case LLVMIntPredicate.EQ => 32
        case LLVMIntPredicate.NE => 33
        case LLVMIntPredicate.UGT => 34
        case LLVMIntPredicate.UGE => 35
        case LLVMIntPredicate.ULT => 36
        case LLVMIntPredicate.ULE => 37
        case LLVMIntPredicate.SGT => 38
        case LLVMIntPredicate.SGE => 39
        case LLVMIntPredicate.SLT => 40
        case LLVMIntPredicate.SLE => 41
    }
}

public func LLVMRealPredicateValue(predicate: LLVMRealPredicate): Int32 {
    return match (predicate) {
        case LLVMRealPredicate.False => 0
        case LLVMRealPredicate.OEQ => 1
        case LLVMRealPredicate.OGT => 2
        case LLVMRealPredicate.OGE => 3
        case LLVMRealPredicate.OLT => 4
        case LLVMRealPredicate.OLE => 5
        case LLVMRealPredicate.ONE => 6
        case LLVMRealPredicate.ORD => 7
        case LLVMRealPredicate.UNO => 8
        case LLVMRealPredicate.UEQ => 9
        case LLVMRealPredicate.UGT => 10
        case LLVMRealPredicate.UGE => 11
        case LLVMRealPredicate.ULT => 12
        case LLVMRealPredicate.ULE => 13
        case LLVMRealPredicate.UNE => 14
        case LLVMRealPredicate.True => 15
    }
}

@When[os != "JS"]
foreign {
    func LLVMContextCreate(): LLVMContextRef
    func LLVMContextDispose(context: LLVMContextRef): Unit
    func LLVMModuleCreateWithNameInContext(moduleID: CString, context: LLVMContextRef): LLVMModuleRef
    func LLVMDisposeModule(module: LLVMModuleRef): Unit
    func LLVMSetDataLayout(module: LLVMModuleRef, dataLayout: CString): Unit
    func LLVMSetTarget(module: LLVMModuleRef, triple: CString): Unit
    @FastNative
    func LLVMGetModuleContext(module: LLVMModuleRef): LLVMContextRef
    func LLVMSetSourceFileName(module: LLVMModuleRef, name: CString, len: UIntNative): Unit
    @FastNative
    func LLVMGetSourceFileName(module: LLVMModuleRef, len: CPointer<UIntNative>): CString
    func LLVMAddModuleFlag(module: LLVMModuleRef, behavior: Int32, key: CString, keyLen: UIntNative,
        value: LLVMMetadataRef): Unit
    @FastNative
    func LLVMGetFirstNamedMetadata(module: LLVMModuleRef): LLVMNamedMDNodeRef
    @FastNative
    func LLVMGetLastNamedMetadata(module: LLVMModuleRef): LLVMNamedMDNodeRef
    @FastNative
    func LLVMGetNextNamedMetadata(namedMDNode: LLVMNamedMDNodeRef): LLVMNamedMDNodeRef
    @FastNative
    func LLVMGetPreviousNamedMetadata(namedMDNode: LLVMNamedMDNodeRef): LLVMNamedMDNodeRef
    func LLVMGetNamedMetadata(module: LLVMModuleRef, name: CString, nameLen: UIntNative): LLVMNamedMDNodeRef
    func LLVMGetOrInsertNamedMetadata(module: LLVMModuleRef, name: CString, nameLen: UIntNative): LLVMNamedMDNodeRef
    @FastNative
    func LLVMGetNamedMetadataName(namedMDNode: LLVMNamedMDNodeRef, nameLen: CPointer<UIntNative>): CString
    func LLVMGetNamedMetadataNumOperands(module: LLVMModuleRef, name: CString): UInt32
    func LLVMGetNamedMetadataOperands(module: LLVMModuleRef, name: CString, dest: CPointer<LLVMValueRef>): Unit
    func LLVMAddNamedMetadataOperand(module: LLVMModuleRef, name: CString, value: LLVMValueRef): Unit
    func LLVMWriteBitcodeToFile(module: LLVMModuleRef, path: CString): Int32
    func LLVMPrintModuleToString(module: LLVMModuleRef): CString
    func LLVMPrintTypeToString(ty: LLVMTypeRef): CString
    func LLVMPrintValueToString(value: LLVMValueRef): CString
    func LLVMDisposeMessage(message: CString): Unit

    func LLVMVoidTypeInContext(context: LLVMContextRef): LLVMTypeRef
    func LLVMInt1TypeInContext(context: LLVMContextRef): LLVMTypeRef
    func LLVMInt8TypeInContext(context: LLVMContextRef): LLVMTypeRef
    func LLVMInt16TypeInContext(context: LLVMContextRef): LLVMTypeRef
    func LLVMInt32TypeInContext(context: LLVMContextRef): LLVMTypeRef
    func LLVMInt64TypeInContext(context: LLVMContextRef): LLVMTypeRef
    func LLVMIntTypeInContext(context: LLVMContextRef, numBits: UInt32): LLVMTypeRef
    func LLVMHalfTypeInContext(context: LLVMContextRef): LLVMTypeRef
    func LLVMFloatTypeInContext(context: LLVMContextRef): LLVMTypeRef
    func LLVMDoubleTypeInContext(context: LLVMContextRef): LLVMTypeRef
    func LLVMX86FP80TypeInContext(context: LLVMContextRef): LLVMTypeRef
    func LLVMFP128TypeInContext(context: LLVMContextRef): LLVMTypeRef
    func LLVMTokenTypeInContext(context: LLVMContextRef): LLVMTypeRef
    func LLVMPointerType(elementType: LLVMTypeRef, addressSpace: UInt32): LLVMTypeRef
    func LLVMArrayType(elementType: LLVMTypeRef, elementCount: UInt32): LLVMTypeRef
    func LLVMSelfhostArrayType64(elementType: LLVMTypeRef, elementCount: UInt64): LLVMTypeRef
    func LLVMVectorType(elementType: LLVMTypeRef, elementCount: UInt32): LLVMTypeRef
    func LLVMStructTypeInContext(context: LLVMContextRef, elementTypes: CPointer<LLVMTypeRef>,
        elementCount: UInt32, packed: Int32): LLVMTypeRef
    func LLVMGetTypeByName2(context: LLVMContextRef, name: CString): LLVMTypeRef
    func LLVMStructCreateNamed(context: LLVMContextRef, name: CString): LLVMTypeRef
    @FastNative
    func LLVMGetStructName(structTy: LLVMTypeRef): CString
    func LLVMSelfhostSetStructBodyForCJ(structTy: LLVMTypeRef, elementTypes: CPointer<LLVMTypeRef>, elementCount: UInt32,
        packed: Int32): Unit
    @FastNative
    func LLVMIsPackedStruct(structTy: LLVMTypeRef): Int32
    @FastNative
    func LLVMIsLiteralStruct(structTy: LLVMTypeRef): Int32
    @FastNative
    func LLVMIsOpaqueStruct(structTy: LLVMTypeRef): Int32
    func LLVMTypeIsSized(ty: LLVMTypeRef): Int32
    func LLVMFunctionType(returnType: LLVMTypeRef, paramTypes: CPointer<LLVMTypeRef>, paramCount: UInt32, isVarArg: Int32): LLVMTypeRef
    @FastNative
    func LLVMGetTypeKind(valueType: LLVMTypeRef): Int32
    @FastNative
    func LLVMCountStructElementTypes(structTy: LLVMTypeRef): UInt32
    @FastNative
    func LLVMStructGetTypeAtIndex(structTy: LLVMTypeRef, index: UInt32): LLVMTypeRef
    func LLVMGetStructElementTypes(structTy: LLVMTypeRef, dest: CPointer<LLVMTypeRef>): Unit
    @FastNative
    func LLVMGetArrayLength(arrayTy: LLVMTypeRef): UInt32

    @FastNative
    func LLVMGetAllocatedType(alloca: LLVMValueRef): LLVMTypeRef
    func LLVMGetGEPSourceElementType(gep: LLVMValueRef): LLVMTypeRef
    func LLVMPointerTypeIsOpaque(ty: LLVMTypeRef): Int32
    func LLVMGetElementType(valueType: LLVMTypeRef): LLVMTypeRef
    @FastNative
    func LLVMGetReturnType(functionType: LLVMTypeRef): LLVMTypeRef
    @FastNative
    func LLVMIsFunctionVarArg(functionType: LLVMTypeRef): Int32
    @FastNative
    func LLVMCountParamTypes(functionType: LLVMTypeRef): UInt32
    func LLVMGetParamTypes(functionType: LLVMTypeRef, dest: CPointer<LLVMTypeRef>): Unit

    func LLVMAddFunction(module: LLVMModuleRef, name: CString, functionType: LLVMTypeRef): LLVMValueRef
    func LLVMGetNamedFunction(module: LLVMModuleRef, name: CString): LLVMValueRef
    func LLVMLookupIntrinsicID(name: CString, nameLen: UIntNative): UInt32
    func LLVMGetIntrinsicDeclaration(module: LLVMModuleRef, id: UInt32, paramTypes: CPointer<LLVMTypeRef>,
        paramCount: UIntNative): LLVMValueRef
    func LLVMIntrinsicGetType(context: LLVMContextRef, id: UInt32, paramTypes: CPointer<LLVMTypeRef>,
        paramCount: UIntNative): LLVMTypeRef
    @FastNative
    func LLVMGetFirstFunction(module: LLVMModuleRef): LLVMValueRef
    @FastNative
    func LLVMGetNextFunction(fn: LLVMValueRef): LLVMValueRef
    func LLVMDeleteFunction(fn: LLVMValueRef): Unit
    func LLVMSetGC(fn: LLVMValueRef, name: CString): Unit
    func LLVMAddGlobal(module: LLVMModuleRef, globalType: LLVMTypeRef, name: CString): LLVMValueRef
    func LLVMGetNamedGlobal(module: LLVMModuleRef, name: CString): LLVMValueRef
    func LLVMGetNamedGlobalAlias(module: LLVMModuleRef, name: CString, nameLen: UIntNative): LLVMValueRef
    func LLVMGetNamedGlobalIFunc(module: LLVMModuleRef, name: CString, nameLen: UIntNative): LLVMValueRef
    @FastNative
    func LLVMGlobalGetValueType(global: LLVMValueRef): LLVMTypeRef
    @FastNative
    func LLVMGetFirstGlobal(module: LLVMModuleRef): LLVMValueRef
    @FastNative
    func LLVMGetNextGlobal(global: LLVMValueRef): LLVMValueRef
    func LLVMDeleteGlobal(global: LLVMValueRef): Unit
    @FastNative
    func LLVMGetGlobalParent(global: LLVMValueRef): LLVMModuleRef
    func LLVMGetValueName(value: LLVMValueRef): CString
    func LLVMSetValueName2(value: LLVMValueRef, name: CString, nameLen: UIntNative): Unit
    @FastNative
    func LLVMGetLinkage(global: LLVMValueRef): Int32
    func LLVMSetLinkage(global: LLVMValueRef, linkage: Int32): Unit
    @FastNative
    func LLVMGetUnnamedAddress(global: LLVMValueRef): Int32
    @FastNative
    func LLVMSetUnnamedAddress(global: LLVMValueRef, unnamedAddr: Int32): Unit
    @FastNative
    func LLVMIsDeclaration(global: LLVMValueRef): Int32
    @FastNative
    func LLVMIsGlobalConstant(global: LLVMValueRef): Int32
    @FastNative
    func LLVMSetGlobalConstant(global: LLVMValueRef, isConstant: Int32): Unit
    @FastNative
    func LLVMGetVisibility(global: LLVMValueRef): Int32
    @FastNative
    func LLVMSetVisibility(global: LLVMValueRef, visibility: Int32): Unit
    @FastNative
    func LLVMSetDLLStorageClass(global: LLVMValueRef, storageClass: Int32): Unit
    @FastNative
    func LLVMGetThreadLocalMode(global: LLVMValueRef): Int32
    @FastNative
    func LLVMSetThreadLocalMode(global: LLVMValueRef, mode: Int32): Unit
    @FastNative
    func LLVMGetInitializer(global: LLVMValueRef): LLVMValueRef
    func LLVMSetInitializer(global: LLVMValueRef, constantVal: LLVMValueRef): Unit
    @FastNative
    func LLVMGetAlignment(value: LLVMValueRef): UInt32
    @FastNative
    func LLVMSetAlignment(value: LLVMValueRef, bytes: UInt32): Unit
    func LLVMSetSection(global: LLVMValueRef, section: CString): Unit
    func LLVMGetOrInsertComdat(module: LLVMModuleRef, name: CString): LLVMComdatRef
    func LLVMSetComdat(global: LLVMValueRef, comdat: LLVMComdatRef): Unit
    func LLVMGlobalSetMetadata(global: LLVMValueRef, kind: UInt32, metadata: LLVMMetadataRef): Unit
    func LLVMGlobalEraseMetadata(global: LLVMValueRef, kind: UInt32): Unit
    func LLVMGlobalClearMetadata(global: LLVMValueRef): Unit
    func LLVMGlobalCopyAllMetadata(value: LLVMValueRef, numEntries: CPointer<UIntNative>): LLVMValueMetadataEntry
    func LLVMDisposeValueMetadataEntries(entries: LLVMValueMetadataEntry): Unit
    @FastNative
    func LLVMValueMetadataEntriesGetKind(entries: LLVMValueMetadataEntry, index: UInt32): UInt32
    @FastNative
    func LLVMValueMetadataEntriesGetMetadata(entries: LLVMValueMetadataEntry, index: UInt32): LLVMMetadataRef
    func LLVMGlobalObjectAddStringAttribute(gv: LLVMValueRef, k: CString, kLen: UInt32, v: CString,
        vLen: UInt32): Unit
    func LLVMSelfhostGlobalVariableAddDebugInfo(gv: LLVMValueRef, expression: LLVMMetadataRef): Unit
    func LLVMSelfhostGlobalVariableAddEnumAttribute(gv: LLVMValueRef, kindId: UInt32): Unit
    @FastNative
    func LLVMCountParams(fn: LLVMValueRef): UInt32
    func LLVMGetParam(fn: LLVMValueRef, index: UInt32): LLVMValueRef
    func LLVMGetParamParent(arg: LLVMValueRef): LLVMValueRef
    func LLVMGetFirstParam(fn: LLVMValueRef): LLVMValueRef
    func LLVMGetNextParam(arg: LLVMValueRef): LLVMValueRef
    func LLVMGetPreviousParam(arg: LLVMValueRef): LLVMValueRef
    @FastNative
    func LLVMHasPersonalityFn(fn: LLVMValueRef): Int32
    @FastNative
    func LLVMGetPersonalityFn(fn: LLVMValueRef): LLVMValueRef
    func LLVMSetPersonalityFn(fn: LLVMValueRef, personalityFn: LLVMValueRef): Unit
    func LLVMCountBasicBlocks(fn: LLVMValueRef): UInt32
    func LLVMGetBasicBlocks(fn: LLVMValueRef, basicBlocks: CPointer<LLVMBasicBlockRef>): Unit
    @FastNative
    func LLVMGetFirstBasicBlock(fn: LLVMValueRef): LLVMBasicBlockRef
    @FastNative
    func LLVMGetNextBasicBlock(block: LLVMBasicBlockRef): LLVMBasicBlockRef
    @FastNative
    func LLVMGetEntryBasicBlock(fn: LLVMValueRef): LLVMBasicBlockRef
    @FastNative
    func LLVMGetBasicBlockParent(block: LLVMBasicBlockRef): LLVMValueRef
    func LLVMGetBasicBlockName(block: LLVMBasicBlockRef): CString
    @FastNative
    func LLVMGetBasicBlockTerminator(block: LLVMBasicBlockRef): LLVMValueRef
    @FastNative
    func LLVMGetNumSuccessors(term: LLVMValueRef): UInt32
    @FastNative
    func LLVMGetSuccessor(term: LLVMValueRef, index: UInt32): LLVMBasicBlockRef
    func LLVMSetSuccessor(term: LLVMValueRef, index: UInt32, block: LLVMBasicBlockRef): Unit
    func LLVMDeleteBasicBlock(block: LLVMBasicBlockRef): Unit
    @FastNative
    func LLVMGetFirstInstruction(block: LLVMBasicBlockRef): LLVMValueRef
    func LLVMGetLastInstruction(block: LLVMBasicBlockRef): LLVMValueRef
    @FastNative
    func LLVMGetNextInstruction(inst: LLVMValueRef): LLVMValueRef
    @FastNative
    func LLVMGetCalledValue(inst: LLVMValueRef): LLVMValueRef
    @FastNative
    func LLVMGetNumArgOperands(inst: LLVMValueRef): UInt32
    @FastNative
    func LLVMGetInstructionParent(inst: LLVMValueRef): LLVMBasicBlockRef
    @FastNative
    func LLVMGetInstructionOpcode(inst: LLVMValueRef): Int32
    @FastNative
    func LLVMIsTailCall(call: LLVMValueRef): Int32
    @FastNative
    func LLVMGetFirstUse(value: LLVMValueRef): LLVMUseRef
    @FastNative
    func LLVMGetNextUse(useRef: LLVMUseRef): LLVMUseRef
    @FastNative
    func LLVMGetUser(useRef: LLVMUseRef): LLVMValueRef
    func LLVMSelfhostGetNearestCommonAncestorOfBasicBlocks(basicBlocks: CPointer<LLVMBasicBlockRef>,
        count: UInt32): LLVMBasicBlockRef
    func LLVMSelfhostCreateLoopInfo(fn: LLVMValueRef): LLVMSelfhostLoopInfoRef
    func LLVMSelfhostDisposeLoopInfo(loopInfo: LLVMSelfhostLoopInfoRef): Unit
    func LLVMSelfhostLoopInfoGetLoopFor(loopInfo: LLVMSelfhostLoopInfoRef,
        block: LLVMBasicBlockRef): LLVMSelfhostLoopRef
    func LLVMSelfhostLoopGetOutermostLoop(loopRef: LLVMSelfhostLoopRef): LLVMSelfhostLoopRef
    func LLVMSelfhostLoopGetLoopPreheader(loopRef: LLVMSelfhostLoopRef): LLVMBasicBlockRef
    func LLVMSelfhostLoopGetHeader(loopRef: LLVMSelfhostLoopRef): LLVMBasicBlockRef
    func LLVMSelfhostLoopContainsBasicBlock(loopRef: LLVMSelfhostLoopRef, block: LLVMBasicBlockRef): Int32
    func LLVMSelfhostGetBasicBlockPredecessorCount(block: LLVMBasicBlockRef): UInt32
    func LLVMSelfhostGetBasicBlockPredecessors(block: LLVMBasicBlockRef,
        predecessors: CPointer<LLVMBasicBlockRef>): Unit
    func LLVMSelfhostBasicBlockGetUniqueSuccessor(block: LLVMBasicBlockRef): LLVMBasicBlockRef
    @FastNative
    func LLVMSelfhostIsBranchInst(inst: LLVMValueRef): Int32
    func LLVMSelfhostSplitBasicBlock(block: LLVMBasicBlockRef, beforeInst: LLVMValueRef,
        name: CString): LLVMBasicBlockRef
    func LLVMSelfhostRemoveUnreachableBlocks(fn: LLVMValueRef): Unit
    func LLVMSelfhostInstructionComesBefore(inst: LLVMValueRef, other: LLVMValueRef): Int32
    func LLVMSelfhostInstructionMoveBefore(inst: LLVMValueRef, other: LLVMValueRef): Unit
    @FastNative
    func LLVMSelfhostIsCallInst(inst: LLVMValueRef): Int32
    @FastNative
    func LLVMSelfhostIsInvokeInst(inst: LLVMValueRef): Int32
    @FastNative
    func LLVMSelfhostIsConstant(value: LLVMValueRef): Int32
    @FastNative
    func LLVMSelfhostIsConstantInt(value: LLVMValueRef): Int32
    // AddrSpaceCastOperator covers both instructions and constant expressions.
    @FastNative
    func LLVMSelfhostIsAddrSpaceCastOperator(value: LLVMValueRef): Int32
    @FastNative
    func LLVMSelfhostAddrSpaceCastOperatorGetOperand(value: LLVMValueRef): LLVMValueRef
    func LLVMSelfhostIsNullConstant(value: LLVMValueRef): Int32
    func LLVMSelfhostCallBaseHasStructRetAttr(callBase: LLVMValueRef): Int32
    func LLVMSelfhostFunctionHasStructRetAttr(fn: LLVMValueRef): Int32
    @FastNative
    func LLVMSelfhostCallBaseArgSize(callBase: LLVMValueRef): UInt32
    @FastNative
    func LLVMSelfhostCallBaseGetArgOperand(callBase: LLVMValueRef, index: UInt32): LLVMValueRef
    func LLVMSelfhostCallBaseGetStructRetAttr(callBase: LLVMValueRef): LLVMAttributeRef
    func LLVMSelfhostMarkPackageInitFunctions(root: LLVMValueRef): Unit
    func LLVMSelfhostGlobalObjectHasEmptySection(globalObject: LLVMValueRef): Int32
    func LLVMSelfhostCallBaseAddAttributeAtIndex(callBase: LLVMValueRef, index: UInt32,
        attr: LLVMAttributeRef): Unit
    @FastNative
    func LLVMSelfhostInvokeGetNormalDest(invokeInst: LLVMValueRef): LLVMBasicBlockRef
    @FastNative
    func LLVMSelfhostInvokeGetUnwindDest(invokeInst: LLVMValueRef): LLVMBasicBlockRef
    func LLVMSelfhostBasicBlockGetFirstInsertionPoint(block: LLVMBasicBlockRef): LLVMValueRef
    func LLVMSelfhostMarkNoTail(call: LLVMValueRef): Unit
    @FastNative
    func LLVMSelfhostGetInsertPointInstruction(builder: LLVMBuilderRef): LLVMValueRef
    func LLVMSelfhostCreateCall(builder: LLVMBuilderRef, functionTy: LLVMTypeRef, callee: LLVMValueRef,
        args: CPointer<LLVMValueRef>, argCount: UInt32, name: CString): LLVMValueRef
    func LLVMSelfhostCreatePointerCast(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef,
        name: CString): LLVMValueRef
    func LLVMSelfhostSetAnyRegCallingConv(inst: LLVMValueRef): Unit
    @FastNative
    func LLVMSelfhostGetGEPResultElementType(gep: LLVMValueRef): LLVMTypeRef
    func LLVMSelfhostStripInBoundsOffsets(value: LLVMValueRef): LLVMValueRef
    func LLVMSelfhostBuilderSetFastMath(builder: LLVMBuilderRef): Unit
    func LLVMSelfhostCreateAtomicCmpXchg(builder: LLVMBuilderRef, ptr: LLVMValueRef, cmp: LLVMValueRef,
        newValue: LLVMValueRef, alignBytes: UInt32, successOrdering: UInt32, failureOrdering: UInt32,
        isWeak: Int32): LLVMValueRef
    func LLVMSelfhostCreateAtomicRMW(builder: LLVMBuilderRef, op: UInt32, ptr: LLVMValueRef,
        value: LLVMValueRef, alignBytes: UInt32, ordering: UInt32): LLVMValueRef
    func LLVMSelfhostCreateAtomicLoad(builder: LLVMBuilderRef, valueType: LLVMTypeRef, ptr: LLVMValueRef,
        alignBytes: UInt32, ordering: UInt32, name: CString): LLVMValueRef
    func LLVMSelfhostCreateAtomicStore(builder: LLVMBuilderRef, value: LLVMValueRef, ptr: LLVMValueRef,
        alignBytes: UInt32, ordering: UInt32): LLVMValueRef
    func LLVMSelfhostCreateFence(builder: LLVMBuilderRef, ordering: UInt32, singleThread: Int32): LLVMValueRef
    func LLVMSelfhostCreateVolatileLoad(builder: LLVMBuilderRef, valueType: LLVMTypeRef, ptr: LLVMValueRef,
        alignBytes: UInt32, name: CString): LLVMValueRef
    func LLVMSelfhostCreateVolatileStore(builder: LLVMBuilderRef, value: LLVMValueRef, ptr: LLVMValueRef,
        alignBytes: UInt32): LLVMValueRef
    func LLVMSelfhostInstructionSetMetadata(inst: LLVMValueRef, kind: CString, kindLen: UInt32,
        metadata: LLVMMetadataRef): Unit
    func LLVMSelfhostInstructionCopyMetadata(dest: LLVMValueRef, src: LLVMValueRef): Unit
    func LLVMSelfhostCreateGCReadStaticAgg(builder: LLVMBuilderRef, module: LLVMModuleRef, aggType: LLVMTypeRef,
        dest: LLVMValueRef, source: LLVMValueRef, size: LLVMValueRef, sizeType: LLVMTypeRef): LLVMValueRef
    func LLVMSelfhostCreateGCWriteStaticAgg(builder: LLVMBuilderRef, module: LLVMModuleRef, aggType: LLVMTypeRef,
        dest: LLVMValueRef, source: LLVMValueRef, size: LLVMValueRef, sizeType: LLVMTypeRef): LLVMValueRef
    func LLVMSelfhostCreateCopyNoRefStruct(builder: LLVMBuilderRef, module: LLVMModuleRef, aggType: LLVMTypeRef,
        dest: LLVMValueRef, source: LLVMValueRef, size: LLVMValueRef, sizeType: LLVMTypeRef): LLVMValueRef
    func LLVMSelfhostGetPrimitiveSizeInBits(ty: LLVMTypeRef): UInt64
    @FastNative
    func LLVMSelfhostGetFirstUse(value: LLVMValueRef): LLVMUseRef
    @FastNative
    func LLVMSelfhostGetNextUse(useRef: LLVMUseRef): LLVMUseRef
    @FastNative
    func LLVMSelfhostGetUserInstruction(useRef: LLVMUseRef): LLVMValueRef
    func LLVMReplaceAllUsesWith(oldValue: LLVMValueRef, newValue: LLVMValueRef): Unit
    func LLVMInstructionEraseFromParent(inst: LLVMValueRef): Unit
    func LLVMMoveBasicBlockAfter(block: LLVMBasicBlockRef, movePos: LLVMBasicBlockRef): Unit
    func LLVMSizeOf(ty: LLVMTypeRef): LLVMValueRef
    func LLVMConstNull(valueType: LLVMTypeRef): LLVMValueRef
    func LLVMIsNull(value: LLVMValueRef): Int32
    func LLVMGetUndef(valueType: LLVMTypeRef): LLVMValueRef
    func LLVMGetPoison(valueType: LLVMTypeRef): LLVMValueRef
    func LLVMConstInt(intType: LLVMTypeRef, value: UInt64, signExtend: Int32): LLVMValueRef
    func LLVMConstVector(scalarConstantVals: CPointer<LLVMValueRef>, size: UInt32): LLVMValueRef
    func LLVMConstIntGetZExtValue(constantVal: LLVMValueRef): UInt64
    func LLVMConstReal(realType: LLVMTypeRef, value: Float64): LLVMValueRef
    func LLVMConstStringInContext(context: LLVMContextRef, str: CString, length: UInt32, dontNullTerminate: Int32): LLVMValueRef
    func LLVMConstArray(elementType: LLVMTypeRef, constantVals: CPointer<LLVMValueRef>, length: UInt32): LLVMValueRef
    func LLVMConstNamedStruct(structTy: LLVMTypeRef, constantVals: CPointer<LLVMValueRef>,
        count: UInt32): LLVMValueRef
    func LLVMConstStructInContext(context: LLVMContextRef, constantVals: CPointer<LLVMValueRef>,
        count: UInt32, packed: Int32): LLVMValueRef
    func LLVMConstBitCast(constantVal: LLVMValueRef, toType: LLVMTypeRef): LLVMValueRef
    func LLVMConstIntToPtr(constantVal: LLVMValueRef, toType: LLVMTypeRef): LLVMValueRef
    func LLVMConstAddrSpaceCast(constantVal: LLVMValueRef, toType: LLVMTypeRef): LLVMValueRef
    func LLVMConstInBoundsGEP2(ty: LLVMTypeRef, constantVal: LLVMValueRef, constantIndices: CPointer<LLVMValueRef>,
        numIndices: UInt32): LLVMValueRef
    func LLVMGetMDKindIDInContext(context: LLVMContextRef, name: CString, nameLen: UInt32): UInt32
    func LLVMGetMDKindID(name: CString, nameLen: UInt32): UInt32
    func LLVMMDStringInContext2(context: LLVMContextRef, str: CString, length: UIntNative): LLVMMetadataRef
    func LLVMMDNodeInContext2(context: LLVMContextRef, metadata: CPointer<LLVMMetadataRef>,
        count: UIntNative): LLVMMetadataRef
    func LLVMMetadataAsValue(context: LLVMContextRef, metadata: LLVMMetadataRef): LLVMValueRef
    func LLVMValueAsMetadata(value: LLVMValueRef): LLVMMetadataRef
    @FastNative
    func LLVMGetMDString(value: LLVMValueRef, len: CPointer<UInt32>): CString
    @FastNative
    func LLVMGetMDNodeNumOperands(value: LLVMValueRef): UInt32
    func LLVMGetMDNodeOperands(value: LLVMValueRef, dest: CPointer<LLVMValueRef>): Unit
    @FastNative
    func LLVMHasMetadata(value: LLVMValueRef): Int32
    func LLVMGetMetadata(value: LLVMValueRef, kindID: UInt32): LLVMValueRef
    func LLVMSetMetadata(value: LLVMValueRef, kindID: UInt32, node: LLVMValueRef): Unit
    @FastNative
    func LLVMTypeOf(value: LLVMValueRef): LLVMTypeRef
    @FastNative
    func LLVMGetTypeContext(ty: LLVMTypeRef): LLVMContextRef
    func LLVMGetValueContext(value: LLVMValueRef): LLVMContextRef
    @FastNative
    func LLVMIsAMDNode(value: LLVMValueRef): LLVMValueRef
    @FastNative
    func LLVMIsAMDString(value: LLVMValueRef): LLVMValueRef
    @FastNative
    func LLVMIsAGlobalVariable(value: LLVMValueRef): LLVMValueRef
    @FastNative
    func LLVMIsAGlobalObject(value: LLVMValueRef): LLVMValueRef
    @FastNative
    func LLVMIsAAllocaInst(value: LLVMValueRef): LLVMValueRef
    @FastNative
    func LLVMIsAFunction(value: LLVMValueRef): LLVMValueRef
    @FastNative
    func LLVMIsAArgument(value: LLVMValueRef): LLVMValueRef
    @FastNative
    func LLVMIsAInstruction(value: LLVMValueRef): LLVMValueRef
    @FastNative
    func LLVMIsAConstant(value: LLVMValueRef): LLVMValueRef
    @FastNative
    func LLVMIsAConstantExpr(value: LLVMValueRef): LLVMValueRef
    @FastNative
    func LLVMGetConstOpcode(constantVal: LLVMValueRef): Int32
    @FastNative
    func LLVMIsACallInst(value: LLVMValueRef): LLVMValueRef
    @FastNative
    func LLVMIsAInvokeInst(value: LLVMValueRef): LLVMValueRef
    @FastNative
    func LLVMIsASelectInst(value: LLVMValueRef): LLVMValueRef
    @FastNative
    func LLVMIsALoadInst(value: LLVMValueRef): LLVMValueRef
    @FastNative
    func LLVMIsAConstantPointerNull(value: LLVMValueRef): LLVMValueRef
    @FastNative
    func LLVMIsAGetElementPtrInst(value: LLVMValueRef): LLVMValueRef
    @FastNative
    func LLVMIsABitCastInst(value: LLVMValueRef): LLVMValueRef
    @FastNative
    func LLVMIsAAddrSpaceCastInst(value: LLVMValueRef): LLVMValueRef
    @FastNative
    func LLVMGetIntTypeWidth(integerTy: LLVMTypeRef): UInt32

    func LLVMCreateBuilderInContext(context: LLVMContextRef): LLVMBuilderRef
    func LLVMDisposeBuilder(builder: LLVMBuilderRef): Unit
    func LLVMGetCurrentDebugLocation2(builder: LLVMBuilderRef): LLVMMetadataRef
    func LLVMSetCurrentDebugLocation2(builder: LLVMBuilderRef, location: LLVMMetadataRef): Unit
    func LLVMInstructionSetDebugLoc(inst: LLVMValueRef, location: LLVMMetadataRef): Unit
    @FastNative
    func LLVMGetInsertBlock(builder: LLVMBuilderRef): LLVMBasicBlockRef
    @FastNative
    func LLVMClearInsertionPosition(builder: LLVMBuilderRef): Unit
    func LLVMAppendBasicBlockInContext(context: LLVMContextRef, fn: LLVMValueRef, name: CString): LLVMBasicBlockRef
    func LLVMInsertBasicBlockInContext(context: LLVMContextRef, insertBeforeBB: LLVMBasicBlockRef,
        name: CString): LLVMBasicBlockRef
    @FastNative
    func LLVMPositionBuilderAtEnd(builder: LLVMBuilderRef, block: LLVMBasicBlockRef): Unit
    func LLVMPositionBuilderBefore(builder: LLVMBuilderRef, inst: LLVMValueRef): Unit
    func LLVMPositionBuilderBeforeInstrAndDbgRecords(builder: LLVMBuilderRef, inst: LLVMValueRef): Unit
    func LLVMBuildRetVoid(builder: LLVMBuilderRef): LLVMValueRef
    func LLVMBuildRet(builder: LLVMBuilderRef, value: LLVMValueRef): LLVMValueRef
    func LLVMBuildBr(builder: LLVMBuilderRef, dest: LLVMBasicBlockRef): LLVMValueRef
    func LLVMBuildCondBr(builder: LLVMBuilderRef, cond: LLVMValueRef, trueDest: LLVMBasicBlockRef, falseDest: LLVMBasicBlockRef): LLVMValueRef
    func LLVMBuildSwitch(builder: LLVMBuilderRef, value: LLVMValueRef, elseBlock: LLVMBasicBlockRef,
        numCases: UInt32): LLVMValueRef
    func LLVMAddCase(switchValue: LLVMValueRef, onValue: LLVMValueRef, dest: LLVMBasicBlockRef): Unit
    func LLVMBuildAlloca(builder: LLVMBuilderRef, valueType: LLVMTypeRef, name: CString): LLVMValueRef
    func LLVMBuildArrayAlloca(builder: LLVMBuilderRef, valueType: LLVMTypeRef, value: LLVMValueRef,
        name: CString): LLVMValueRef
    func LLVMBuildLoad2(builder: LLVMBuilderRef, valueType: LLVMTypeRef, pointer: LLVMValueRef, name: CString): LLVMValueRef
    func LLVMBuildStore(builder: LLVMBuilderRef, value: LLVMValueRef, pointer: LLVMValueRef): LLVMValueRef
    @FastNative
    func LLVMSetVolatile(memoryAccessInst: LLVMValueRef, isVolatile: Int32): Unit
    func LLVMBuildMemSet(builder: LLVMBuilderRef, pointer: LLVMValueRef, value: LLVMValueRef, len: LLVMValueRef,
        align: UInt32): LLVMValueRef
    func LLVMBuildMemCpy(builder: LLVMBuilderRef, dest: LLVMValueRef, destAlign: UInt32, src: LLVMValueRef,
        srcAlign: UInt32, size: LLVMValueRef): LLVMValueRef
    func LLVMBuildMemMove(builder: LLVMBuilderRef, dest: LLVMValueRef, destAlign: UInt32, src: LLVMValueRef,
        srcAlign: UInt32, size: LLVMValueRef): LLVMValueRef
    @FastNative
    func LLVMGetPointerAddressSpace(pointerType: LLVMTypeRef): UInt32
    func LLVMBuildAdd(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef
    func LLVMBuildSub(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef
    func LLVMBuildMul(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef
    func LLVMBuildSDiv(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef
    func LLVMBuildUDiv(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef
    func LLVMBuildSRem(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef
    func LLVMBuildURem(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef
    func LLVMBuildShl(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef
    func LLVMBuildAShr(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef
    func LLVMBuildLShr(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef
    func LLVMBuildFAdd(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef
    func LLVMBuildFSub(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef
    func LLVMBuildFMul(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef
    func LLVMBuildFDiv(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef
    func LLVMBuildFRem(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef
    func LLVMBuildNeg(builder: LLVMBuilderRef, value: LLVMValueRef, name: CString): LLVMValueRef
    func LLVMBuildFNeg(builder: LLVMBuilderRef, value: LLVMValueRef, name: CString): LLVMValueRef
    func LLVMBuildNot(builder: LLVMBuilderRef, value: LLVMValueRef, name: CString): LLVMValueRef
    func LLVMBuildAnd(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef
    func LLVMBuildOr(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef
    func LLVMBuildXor(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef
    func LLVMBuildICmp(builder: LLVMBuilderRef, op: Int32, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef
    func LLVMBuildFCmp(builder: LLVMBuilderRef, op: Int32, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef
    func LLVMBuildTrunc(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef, name: CString): LLVMValueRef
    func LLVMBuildZExt(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef, name: CString): LLVMValueRef
    func LLVMBuildSExt(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef, name: CString): LLVMValueRef
    func LLVMBuildFPTrunc(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef, name: CString): LLVMValueRef
    func LLVMBuildFPExt(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef, name: CString): LLVMValueRef
    func LLVMBuildFPToUI(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef, name: CString): LLVMValueRef
    func LLVMBuildFPToSI(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef, name: CString): LLVMValueRef
    func LLVMBuildUIToFP(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef, name: CString): LLVMValueRef
    func LLVMBuildSIToFP(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef, name: CString): LLVMValueRef
    func LLVMBuildPtrToInt(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef, name: CString): LLVMValueRef
    func LLVMBuildIntToPtr(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef, name: CString): LLVMValueRef
    func LLVMBuildPointerCast(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef, name: CString): LLVMValueRef
    func LLVMBuildBitCast(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef, name: CString): LLVMValueRef
    func LLVMBuildAddrSpaceCast(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef, name: CString): LLVMValueRef
    func LLVMBuildInsertValue(builder: LLVMBuilderRef, aggregate: LLVMValueRef, element: LLVMValueRef, index: UInt32, name: CString): LLVMValueRef
    func LLVMBuildExtractValue(builder: LLVMBuilderRef, aggregate: LLVMValueRef, index: UInt32, name: CString): LLVMValueRef
    func LLVMBuildInsertElement(builder: LLVMBuilderRef, vector: LLVMValueRef, element: LLVMValueRef,
        index: LLVMValueRef, name: CString): LLVMValueRef
    func LLVMBuildShuffleVector(builder: LLVMBuilderRef, vector1: LLVMValueRef, vector2: LLVMValueRef,
        mask: LLVMValueRef, name: CString): LLVMValueRef
    func LLVMBuildCall2(builder: LLVMBuilderRef, functionType: LLVMTypeRef, fn: LLVMValueRef, args: CPointer<LLVMValueRef>, numArgs: UInt32, name: CString): LLVMValueRef
    func LLVMBuildInvoke2(builder: LLVMBuilderRef, functionType: LLVMTypeRef, fn: LLVMValueRef,
        args: CPointer<LLVMValueRef>, numArgs: UInt32, thenBlock: LLVMBasicBlockRef, catchBlock: LLVMBasicBlockRef,
        name: CString): LLVMValueRef
    func LLVMBuildResume(builder: LLVMBuilderRef, exception: LLVMValueRef): LLVMValueRef
    func LLVMBuildLandingPad(builder: LLVMBuilderRef, valueType: LLVMTypeRef, personality: LLVMValueRef,
        numClauses: UInt32, name: CString): LLVMValueRef
    func LLVMBuildCleanupRet(builder: LLVMBuilderRef, catchPad: LLVMValueRef, block: LLVMBasicBlockRef): LLVMValueRef
    func LLVMBuildCatchRet(builder: LLVMBuilderRef, catchPad: LLVMValueRef, block: LLVMBasicBlockRef): LLVMValueRef
    func LLVMBuildCatchPad(builder: LLVMBuilderRef, parentPad: LLVMValueRef, args: CPointer<LLVMValueRef>,
        numArgs: UInt32, name: CString): LLVMValueRef
    func LLVMBuildCleanupPad(builder: LLVMBuilderRef, parentPad: LLVMValueRef, args: CPointer<LLVMValueRef>,
        numArgs: UInt32, name: CString): LLVMValueRef
    func LLVMBuildCatchSwitch(builder: LLVMBuilderRef, parentPad: LLVMValueRef, unwindBlock: LLVMBasicBlockRef,
        numHandlers: UInt32, name: CString): LLVMValueRef
    @FastNative
    func LLVMGetNumClauses(landingPad: LLVMValueRef): UInt32
    @FastNative
    func LLVMGetClause(landingPad: LLVMValueRef, index: UInt32): LLVMValueRef
    func LLVMAddClause(landingPad: LLVMValueRef, clauseVal: LLVMValueRef): Unit
    @FastNative
    func LLVMIsCleanup(landingPad: LLVMValueRef): Int32
    @FastNative
    func LLVMSetCleanup(landingPad: LLVMValueRef, value: Int32): Unit
    func LLVMAddHandler(catchSwitch: LLVMValueRef, dest: LLVMBasicBlockRef): Unit
    func LLVMBuildGEP2(builder: LLVMBuilderRef, elementType: LLVMTypeRef, pointer: LLVMValueRef, indices: CPointer<LLVMValueRef>, numIndices: UInt32, name: CString): LLVMValueRef
    func LLVMBuildInBoundsGEP2(builder: LLVMBuilderRef, elementType: LLVMTypeRef, pointer: LLVMValueRef,
        indices: CPointer<LLVMValueRef>, numIndices: UInt32, name: CString): LLVMValueRef
    func LLVMBuildStructGEP2(builder: LLVMBuilderRef, elementType: LLVMTypeRef, pointer: LLVMValueRef, index: UInt32,
        name: CString): LLVMValueRef
    func LLVMBuildPhi(builder: LLVMBuilderRef, valueType: LLVMTypeRef, name: CString): LLVMValueRef
    func LLVMAddIncoming(phiNode: LLVMValueRef, incomingValues: CPointer<LLVMValueRef>,
        incomingBlocks: CPointer<LLVMBasicBlockRef>, count: UInt32): Unit
    func LLVMBuildSelect(builder: LLVMBuilderRef, cond: LLVMValueRef, trueValue: LLVMValueRef,
        falseValue: LLVMValueRef, name: CString): LLVMValueRef
    func LLVMBuildUnreachable(builder: LLVMBuilderRef): LLVMValueRef
    func LLVMCanValueUseFastMathFlags(inst: LLVMValueRef): Int32
    func LLVMSetFastMathFlags(inst: LLVMValueRef, flags: UInt32): Unit
    func LLVMGetEnumAttributeKindForName(name: CString, len: UIntNative): UInt32
    func LLVMCreateEnumAttribute(context: LLVMContextRef, kindID: UInt32, value: UInt64): LLVMAttributeRef
    func LLVMCreateTypeAttribute(context: LLVMContextRef, kindID: UInt32, attrType: LLVMTypeRef): LLVMAttributeRef
    func LLVMCreateStringAttribute(context: LLVMContextRef, key: CString, keyLen: UInt32, attrValue: CString,
        attrValueLen: UInt32): LLVMAttributeRef
    @FastNative
    func LLVMGetEnumAttributeKind(attr: LLVMAttributeRef): UInt32
    @FastNative
    func LLVMGetEnumAttributeValue(attr: LLVMAttributeRef): UInt64
    @FastNative
    func LLVMGetTypeAttributeValue(attr: LLVMAttributeRef): LLVMTypeRef
    @FastNative
    func LLVMGetStringAttributeKind(attr: LLVMAttributeRef, len: CPointer<UInt32>): CString
    @FastNative
    func LLVMGetStringAttributeValue(attr: LLVMAttributeRef, len: CPointer<UInt32>): CString
    @FastNative
    func LLVMIsEnumAttribute(attr: LLVMAttributeRef): Int32
    @FastNative
    func LLVMIsStringAttribute(attr: LLVMAttributeRef): Int32
    @FastNative
    func LLVMIsTypeAttribute(attr: LLVMAttributeRef): Int32
    func LLVMAddAttributeAtIndex(fn: LLVMValueRef, index: UInt32, attr: LLVMAttributeRef): Unit
    func LLVMAddCallSiteAttribute(callSite: LLVMValueRef, index: UInt32, attr: LLVMAttributeRef): Unit
    func LLVMGetAttributeCountAtIndex(fn: LLVMValueRef, index: UInt32): UInt32
    func LLVMGetAttributesAtIndex(fn: LLVMValueRef, index: UInt32, attrs: CPointer<LLVMAttributeRef>): Unit
    func LLVMGetEnumAttributeAtIndex(fn: LLVMValueRef, index: UInt32, kindID: UInt32): LLVMAttributeRef
    func LLVMSetOperand(user: LLVMValueRef, index: UInt32, value: LLVMValueRef): Unit
    func LLVMGetOperand(value: LLVMValueRef, index: UInt32): LLVMValueRef
    @FastNative
    func LLVMGetNumOperands(value: LLVMValueRef): Int32
    func LLVMGetStringAttributeAtIndex(fn: LLVMValueRef, index: UInt32, key: CString,
        keyLen: UInt32): LLVMAttributeRef
    func LLVMRemoveEnumAttributeAtIndex(fn: LLVMValueRef, index: UInt32, kindID: UInt32): Unit
    func LLVMRemoveStringAttributeAtIndex(fn: LLVMValueRef, index: UInt32, key: CString, keyLen: UInt32): Unit
    func LLVMRemoveCallSiteEnumAttribute(callSite: LLVMValueRef, index: UInt32, kindID: UInt32): Unit
    func LLVMRemoveCallSiteStringAttribute(callSite: LLVMValueRef, index: UInt32, key: CString, keyLen: UInt32): Unit
    func strcmp(lhs: CString, rhs: CString): Int32
    func strlen(str: CString): UIntNative
    func memcpy(dest: CPointer<UInt8>, src: CString, count: UIntNative): CPointer<UInt8>

    func LLVMDebugMetadataVersion(): UInt32
    func LLVMCreateDIBuilder(module: LLVMModuleRef): LLVMDIBuilderRef
    func LLVMDisposeDIBuilder(builder: LLVMDIBuilderRef): Unit
    func LLVMDIBuilderFinalize(builder: LLVMDIBuilderRef): Unit
    func LLVMDIBuilderFinalizeSubprogram(builder: LLVMDIBuilderRef, subprogram: LLVMMetadataRef): Unit
    func LLVMDIBuilderCreateFile(builder: LLVMDIBuilderRef, filename: CString, filenameLen: UIntNative,
        directory: CString, directoryLen: UIntNative): LLVMMetadataRef
    func LLVMDIBuilderCreateCompileUnit(builder: LLVMDIBuilderRef, language: Int32, fileRef: LLVMMetadataRef,
        producer: CString, producerLen: UIntNative, isOptimized: Int32, flags: CString, flagsLen: UIntNative,
        runtimeVersion: UInt32, splitName: CString, splitNameLen: UIntNative, emissionKind: Int32, dwoId: UInt32,
        splitDebugInlining: Int32, debugInfoForProfiling: Int32, sysRoot: CString, sysRootLen: UIntNative,
        sdk: CString, sdkLen: UIntNative): LLVMMetadataRef
    func LLVMDIBuilderCreateNameSpace(builder: LLVMDIBuilderRef, parentScope: LLVMMetadataRef, name: CString,
        nameLen: UIntNative, exportSymbols: Int32): LLVMMetadataRef
    func LLVMDIBuilderCreateDebugLocation(context: LLVMContextRef, line: UInt32, column: UInt32,
        scope: LLVMMetadataRef, inlinedAt: LLVMMetadataRef): LLVMMetadataRef
    func LLVMDIBuilderCreateExpression(builder: LLVMDIBuilderRef, addr: CPointer<UInt64>,
        length: UIntNative): LLVMMetadataRef
    func LLVMSelfhostDIBuilderInsertDeclareAtEnd(builder: LLVMDIBuilderRef, storage: LLVMValueRef,
        varInfo: LLVMMetadataRef, expr: LLVMMetadataRef, debugLoc: LLVMMetadataRef,
        block: LLVMBasicBlockRef): LLVMValueRef
    func LLVMDIBuilderCreateAutoVariable(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef, name: CString,
        nameLen: UIntNative, file: LLVMMetadataRef, lineNo: UInt32, ty: LLVMMetadataRef,
        alwaysPreserve: Int32, flags: UInt32, alignInBits: UInt32): LLVMMetadataRef
    func LLVMDIBuilderCreateParameterVariable(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef, name: CString,
        nameLen: UIntNative, argNo: UInt32, file: LLVMMetadataRef, lineNo: UInt32, ty: LLVMMetadataRef,
        alwaysPreserve: Int32, flags: UInt32): LLVMMetadataRef
    func LLVMDIBuilderGetOrCreateTypeArray(builder: LLVMDIBuilderRef, data: CPointer<LLVMMetadataRef>,
        numElements: UIntNative): LLVMMetadataRef
    func LLVMDIBuilderCreateLexicalBlock(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef, file: LLVMMetadataRef,
        line: UInt32, column: UInt32): LLVMMetadataRef
    func LLVMDIScopeGetFile(scope: LLVMMetadataRef): LLVMMetadataRef
    func LLVMDIBuilderCreateSubroutineType(builder: LLVMDIBuilderRef, file: LLVMMetadataRef,
        parameterTypes: CPointer<LLVMMetadataRef>, numParameterTypes: UInt32, flags: UInt32): LLVMMetadataRef
    func LLVMDIBuilderCreateFunction(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef, name: CString,
        nameLen: UIntNative, linkageName: CString, linkageNameLen: UIntNative, file: LLVMMetadataRef,
        lineNo: UInt32, ty: LLVMMetadataRef, isLocalToUnit: Int32, isDefinition: Int32, scopeLine: UInt32,
        flags: UInt32, isOptimized: Int32): LLVMMetadataRef
    func LLVMDIBuilderCreateGlobalVariableExpression(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef,
        name: CString, nameLen: UIntNative, linkageName: CString, linkageNameLen: UIntNative,
        file: LLVMMetadataRef, lineNo: UInt32, ty: LLVMMetadataRef, localToUnit: Int32,
        expression: LLVMMetadataRef, declaration: LLVMMetadataRef, alignInBits: UInt32): LLVMMetadataRef
    func LLVMDIBuilderCreateBasicType(builder: LLVMDIBuilderRef, name: CString, nameLen: UIntNative,
        sizeInBits: UInt64, encoding: UInt32, flags: UInt32): LLVMMetadataRef
    func LLVMDIBuilderCreateQualifiedType(builder: LLVMDIBuilderRef, tag: UInt32,
        fromTy: LLVMMetadataRef): LLVMMetadataRef
    func LLVMDIBuilderCreateTypedef(builder: LLVMDIBuilderRef, ty: LLVMMetadataRef, name: CString,
        nameLen: UIntNative, file: LLVMMetadataRef, lineNo: UInt32, scope: LLVMMetadataRef,
        alignInBits: UInt32): LLVMMetadataRef
    func LLVMDIBuilderCreateStructType(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef, name: CString,
        nameLen: UIntNative, file: LLVMMetadataRef, lineNo: UInt32, sizeInBits: UInt64, alignInBits: UInt32,
        flags: UInt32, derivedFrom: LLVMMetadataRef, elements: CPointer<LLVMMetadataRef>, numElements: UInt32,
        runtimeLang: UInt32, vtableHolder: LLVMMetadataRef, uniqueId: CString,
        uniqueIdLen: UIntNative): LLVMMetadataRef
    func LLVMDIBuilderCreateReplaceableCompositeType(builder: LLVMDIBuilderRef, tag: UInt32, name: CString,
        nameLen: UIntNative, scope: LLVMMetadataRef, file: LLVMMetadataRef, lineNo: UInt32, runtimeLang: UInt32,
        sizeInBits: UInt64, alignInBits: UInt32, flags: UInt32, uniqueId: CString,
        uniqueIdLen: UIntNative): LLVMMetadataRef
    func LLVMDIBuilderGetOrCreateSubrange(builder: LLVMDIBuilderRef, lowerBound: Int64,
        count: Int64): LLVMMetadataRef
    func LLVMDIBuilderGetOrCreateArray(builder: LLVMDIBuilderRef, data: CPointer<LLVMMetadataRef>,
        numElements: UIntNative): LLVMMetadataRef
    func LLVMDIBuilderCreateInheritance(builder: LLVMDIBuilderRef, ty: LLVMMetadataRef,
        baseTy: LLVMMetadataRef, baseOffset: UInt64, vbPtrOffset: UInt32, flags: UInt32): LLVMMetadataRef
    func LLVMDIBuilderCreateEnumerator(builder: LLVMDIBuilderRef, name: CString, nameLen: UIntNative,
        value: Int64, isUnsigned: Int32): LLVMMetadataRef
    func LLVMDIBuilderCreateEnumerationType(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef, name: CString,
        nameLen: UIntNative, file: LLVMMetadataRef, lineNo: UInt32, sizeInBits: UInt64, alignInBits: UInt32,
        elements: CPointer<LLVMMetadataRef>, numElements: UInt32, classTy: LLVMMetadataRef): LLVMMetadataRef
    func LLVMDITypeGetSizeInBits(diType: LLVMMetadataRef): UInt64
    func LLVMDITypeGetAlignInBits(diType: LLVMMetadataRef): UInt32
    func LLVMDIBuilderCreatePointerType(builder: LLVMDIBuilderRef, pointeeTy: LLVMMetadataRef, sizeInBits: UInt64,
        alignInBits: UInt32, addressSpace: UInt32, name: CString, nameLen: UIntNative): LLVMMetadataRef
    func LLVMDIBuilderCreateMemberPointerType(builder: LLVMDIBuilderRef, pointeeType: LLVMMetadataRef,
        classType: LLVMMetadataRef, sizeInBits: UInt64, alignInBits: UInt32, flags: UInt32): LLVMMetadataRef
    func LLVMDIBuilderCreateNullPtrType(builder: LLVMDIBuilderRef): LLVMMetadataRef
    func LLVMDIBuilderCreateMemberType(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef, name: CString,
        nameLen: UIntNative, file: LLVMMetadataRef, lineNo: UInt32, sizeInBits: UInt64, alignInBits: UInt32,
        offsetInBits: UInt64, flags: UInt32, ty: LLVMMetadataRef): LLVMMetadataRef
    func LLVMGetSubprogram(function: LLVMValueRef): LLVMMetadataRef
    func LLVMSetSubprogram(function: LLVMValueRef, subprogram: LLVMMetadataRef): Unit
    func LLVMDISubprogramGetLine(subprogram: LLVMMetadataRef): UInt32
    func LLVMSelfhostDIBuilderCreateSubroutineType(builder: LLVMDIBuilderRef, parameterTypes: CPointer<LLVMMetadataRef>,
        numParameterTypes: UIntNative, flags: UInt32): LLVMMetadataRef
    func LLVMSelfhostDIBuilderCreateFunction(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef, name: CString,
        nameLen: UIntNative, linkageName: CString, linkageNameLen: UIntNative, file: LLVMMetadataRef,
        lineNo: UInt32, ty: LLVMMetadataRef, scopeLine: UInt32, flags: UInt32, spFlags: UInt32,
        templateParams: LLVMMetadataRef, declaration: LLVMMetadataRef): LLVMMetadataRef
    func LLVMSelfhostDIBuilderCreateMethod(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef, name: CString,
        nameLen: UIntNative, linkageName: CString, linkageNameLen: UIntNative, file: LLVMMetadataRef,
        lineNo: UInt32, ty: LLVMMetadataRef, vtableIndex: UInt32, thisAdjustment: Int32,
        vtableHolder: LLVMMetadataRef, flags: UInt32, spFlags: UInt32): LLVMMetadataRef
    func LLVMSelfhostDIBuilderReplaceArrays(builder: LLVMDIBuilderRef, composite: LLVMMetadataRef,
        elements: LLVMMetadataRef): LLVMMetadataRef
    func LLVMSelfhostDIBuilderCreateArrayType(builder: LLVMDIBuilderRef, sizeInBits: UInt64,
        alignInBits: UInt32, ty: LLVMMetadataRef, subscripts: LLVMMetadataRef): LLVMMetadataRef
    func LLVMSelfhostMDNodeReplaceWithDistinct(composite: LLVMMetadataRef): LLVMMetadataRef
    func LLVMSelfhostDIBuilderCreateEnumerationType(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef,
        name: CString, nameLen: UIntNative, file: LLVMMetadataRef, lineNo: UInt32, sizeInBits: UInt64,
        alignInBits: UInt32, elements: CPointer<LLVMMetadataRef>, count: UIntNative,
        underlyingType: LLVMMetadataRef, uniqueIdentifier: CString, uniqueIdentifierLen: UIntNative,
        isScoped: Bool): LLVMMetadataRef
    func LLVMSelfhostDICompositeTypeGetElements(composite: LLVMMetadataRef,
        elements: CPointer<LLVMMetadataRef>, capacity: UIntNative): UIntNative
    func LLVMSelfhostDINodeGetTag(node: LLVMMetadataRef): UInt32
    func LLVMSelfhostDIDerivedTypeGetBaseType(diType: LLVMMetadataRef): LLVMMetadataRef
    func LLVMSelfhostDISubprogramGetLinkageName(subprogram: LLVMMetadataRef,
        length: CPointer<UIntNative>): CString
    func LLVMSelfhostDILocationGet(context: LLVMContextRef, line: UInt32, column: UInt32,
        scope: LLVMMetadataRef, inlinedAt: LLVMMetadataRef, isImplicitCode: Bool): LLVMMetadataRef
    func LLVMSelfhostCreateValueToValueMap(): LLVMSelfhostValueToValueMapRef
    func LLVMSelfhostDisposeValueToValueMap(valueMap: LLVMSelfhostValueToValueMapRef): Unit
    func LLVMSelfhostValueToValueMapSet(valueMap: LLVMSelfhostValueToValueMapRef,
        source: LLVMValueRef, dest: LLVMValueRef): Unit
    func LLVMSelfhostMapValue(value: LLVMValueRef,
        valueMap: LLVMSelfhostValueToValueMapRef): LLVMValueRef
    func LLVMSelfhostMapMetadata(metadata: LLVMMetadataRef,
        valueMap: LLVMSelfhostValueToValueMapRef): LLVMMetadataRef
    func LLVMSelfhostCloneFunctionInto(newFunction: LLVMValueRef, oldFunction: LLVMValueRef,
        valueMap: LLVMSelfhostValueToValueMapRef): Unit
    func LLVMSelfhostThreadJspiOwner(module: LLVMModuleRef, roots: CPointer<LLVMValueRef>, rootCount: UInt32,
        imports: CPointer<LLVMValueRef>, fibers: CPointer<LLVMValueRef>, legacies: CPointer<LLVMValueRef>,
        importCount: UInt32): Unit
    func LLVMSelfhostCloneBasicBlock(basicBlock: LLVMBasicBlockRef,
        valueMap: LLVMSelfhostValueToValueMapRef, function: LLVMValueRef): LLVMBasicBlockRef
    func LLVMSelfhostGlobalVariableCopyAttributes(dest: LLVMValueRef, source: LLVMValueRef): Unit
    func LLVMSelfhostGlobalVariableCopyAttributesFrom(dest: LLVMValueRef, source: LLVMValueRef): Unit
    func LLVMSelfhostGlobalVariableHasAttribute(gv: LLVMValueRef, kind: CString, kindLen: UInt32): Int32
    func LLVMSelfhostGlobalVariableRemoveAttribute(gv: LLVMValueRef, kind: CString, kindLen: UInt32): Unit
    func LLVMSelfhostFunctionGetAddressSpace(function: LLVMValueRef): UInt32
    func LLVMSelfhostFunctionCreateWithAddressSpace(fnTy: LLVMTypeRef, linkage: UInt32, addrSpace: UInt32,
        name: CString, nameLen: UInt32, module: LLVMModuleRef): LLVMValueRef
    func LLVMSelfhostFunctionCopyAttributesFrom(dest: LLVMValueRef, source: LLVMValueRef): Unit
    func LLVMSelfhostDISubprogramReplaceUnit(subprogram: LLVMMetadataRef, compileUnit: LLVMMetadataRef): Unit
    func LLVMSelfhostBasicBlockDropAllReferences(basicBlock: LLVMBasicBlockRef): Unit
    func LLVMSelfhostGlobalObjectClearMetadata(globalObject: LLVMValueRef): Unit
    func LLVMSelfhostModuleGetFirstDICompileUnit(module: LLVMModuleRef): LLVMMetadataRef
    func LLVMSelfhostDICompileUnitGetGlobalVariables(compileUnit: LLVMMetadataRef): LLVMMetadataRef
    func LLVMSelfhostCreateTempGlobalsTuple(module: LLVMModuleRef,
        currentGlobalVars: LLVMMetadataRef): LLVMMetadataRef
    func LLVMSelfhostTempTuplePushBack(temp: LLVMMetadataRef, metadata: LLVMMetadataRef): Unit
    func LLVMSelfhostTempTupleReplaceWithPermanent(temp: LLVMMetadataRef): LLVMMetadataRef
    func LLVMSelfhostDICompileUnitReplaceGlobalVariables(compileUnit: LLVMMetadataRef,
        permanent: LLVMMetadataRef): Unit
    func LLVMSelfhostGetUser(useRef: LLVMUseRef): LLVMValueRef
    func LLVMSelfhostGlobalValueRemoveDeadConstantUsers(globalValue: LLVMValueRef): Unit
    func LLVMSelfhostGlobalValueSetDSOLocal(globalValue: LLVMValueRef, local: Int32): Unit
    func LLVMSelfhostNamedMetadataClearOperands(module: LLVMModuleRef, name: CString, nameLen: UInt32): Unit
    func LLVMSelfhostNamedMetadataEraseFromParent(module: LLVMModuleRef, name: CString, nameLen: UInt32): Unit
    func CJCLLVMHasStoreCJStrength(): UInt8
    func CJCSetStoreCJStrength(storeInst: LLVMValueRef, strength: UInt32): Unit
    func LLVMSelfhostGetInlineAsm(fnTy: LLVMTypeRef, asmStr: CString, asmLen: UIntNative,
        constraints: CString, constraintsLen: UIntNative, hasSideEffects: Int32,
        isAlignStack: Int32, dialect: Int32, canThrow: Int32): LLVMValueRef
    func LLVMSelfhostAppendModuleInlineAsm(module: LLVMModuleRef, asmStr: CString, asmLen: UIntNative): Unit
}

public func HasLLVMStoreCJStrength(): Bool {
    return unsafe { CJCLLVMHasStoreCJStrength() != 0u8 }
}

public func LLVMNullContext(): LLVMContextRef { return LLVMContextRef() }
public func LLVMNullModule(): LLVMModuleRef { return LLVMModuleRef() }
public func LLVMNullType(): LLVMTypeRef { return LLVMTypeRef() }
public func LLVMNullValue(): LLVMValueRef { return LLVMValueRef() }
public func LLVMNullBasicBlock(): LLVMBasicBlockRef { return LLVMBasicBlockRef() }
public func LLVMNullBuilder(): LLVMBuilderRef { return LLVMBuilderRef() }
public func LLVMNullMetadata(): LLVMMetadataRef { return LLVMMetadataRef() }
public func LLVMNullAttribute(): LLVMAttributeRef { return LLVMAttributeRef() }
public func LLVMNullUse(): LLVMUseRef { return LLVMUseRef() }
public func LLVMNullDIBuilder(): LLVMDIBuilderRef { return LLVMDIBuilderRef() }
public func LLVMSelfhostNullLoopInfo(): LLVMSelfhostLoopInfoRef { return LLVMSelfhostLoopInfoRef() }
public func LLVMSelfhostNullLoop(): LLVMSelfhostLoopRef { return LLVMSelfhostLoopRef() }

// Process-lifetime read-only CStrings for the highest-frequency LLVM-C calls.
internal let EMPTY_CSTRING: CString = unsafe { LibC.mallocCString("") }
internal let ALLOCAS_CSTRING: CString = unsafe { LibC.mallocCString("allocas") }
internal let CANGJIE_GC_CSTRING: CString = unsafe { LibC.mallocCString("cangjie") }

public func LLVMCStringToString(raw: CString): Option<String> {
    if (raw.isNull()) {
        return None
    }
    return LLVMCStringToString(raw, unsafe { strlen(raw) })
}

public func LLVMCStringToString(raw: CString, len: UIntNative): Option<String> {
    if (raw.isNull()) {
        return None
    }
    if (len == 0) {
        return Some("")
    }
    let bytes = Array<UInt8>(Int64(len), repeat: 0u8)
    let handle = unsafe { acquireArrayRawData(bytes) }
    try {
        unsafe { memcpy(handle.pointer, raw, len) }
    } finally {
        unsafe { releaseArrayRawData(handle) }
    }
    return String.fromUtf8(bytes)
}

public func LLVMConsumeMessage(message: CString): String {
    if (message.isNull()) {
        return ""
    }
    let converted = LLVMCStringToString(message) ?? ""
    unsafe { LLVMDisposeMessage(message) }
    return converted
}

public func getZExtValue(constantVal: LLVMValueRef): UInt64 {
    return unsafe { LLVMConstIntGetZExtValue(constantVal) }
}

// LLVM IDs are process-wide. Workers read immutable snapshots and serialize first lookups.
class LLVMNameIDCache {
    private let ids = AtomicReference<HashMap<String, UInt32>>(HashMap<String, UInt32>())
    private let missLock = Mutex()
    private let lookup: (CString, UIntNative) -> UInt32

    init(lookup: (CString, UIntNative) -> UInt32) {
        this.lookup = lookup
    }

    func Get(name: String): UInt32 {
        if (let Some(id) <- ids.load().get(name)) {
            return id
        }
        var result = 0u32
        synchronized(missLock) {
            let published = ids.load()
            if (let Some(id) <- published.get(name)) {
                return id
            }
            try (rawName = unsafe { LibC.mallocCString(name) }.asResource()) {
                result = lookup(rawName.value, UIntNative(name.size))
                let updated = published.clone()
                updated[name] = result
                ids.store(updated)
            }
        }
        return result
    }
}

// Borrowed handles for compiler-owned contexts share the owner's metadata kind IDs.
private let metadataKindsByContext = HashMap<UIntNative, HashMap<String, UInt32>>()
private let metadataKindsLock = Mutex()

public class LLVMContextHandle <: Resource {
    public let raw: LLVMContextRef
    private let owned: Bool
    private var closed: Bool = false

    // Owned by the same compilation unit as the LLVM context.
    let metadataKindIDs: HashMap<String, UInt32>
    var typeInfoType = LLVMNullType()
    var typeTemplateType = LLVMNullType()
    var extensionDefType = LLVMNullType()

    public init(raw: LLVMContextRef, owned!: Bool = true) {
        this.raw = raw
        this.owned = owned
        metadataKindIDs = synchronized(metadataKindsLock) {
            let key = raw.toUIntNative()
            if (!owned && let Some(kinds) <- metadataKindsByContext.get(key)) {
                kinds
            } else {
                let kinds = HashMap<String, UInt32>()
                if (owned && !raw.isNull()) {
                    metadataKindsByContext[key] = kinds
                }
                kinds
            }
        }
    }

    public static func Create(): LLVMContextHandle {
        let context = unsafe { LLVMContextCreate() }
        return LLVMContextHandle(context)
    }

    public func close(): Unit {
        if (closed) {
            return
        }
        if (owned && !raw.isNull()) {
            synchronized(metadataKindsLock) {
                metadataKindsByContext.remove(raw.toUIntNative())
            }
            unsafe { LLVMContextDispose(raw) }
        }
        closed = true
    }

    public func isClosed(): Bool {
        return closed
    }
}

public class LLVMModuleHandle <: Resource {
    public let raw: LLVMModuleRef
    public let name: String
    public let context: Option<LLVMContextHandle>
    private var disposeContextOnClose: Bool
    private var closed: Bool = false

    public init(raw: LLVMModuleRef, name: String, context!: Option<LLVMContextHandle> = None,
        disposeContextOnClose!: Bool = false) {
        this.raw = raw
        this.name = name
        this.context = context
        this.disposeContextOnClose = disposeContextOnClose
    }

    public static func Create(name: String, context: LLVMContextHandle): LLVMModuleHandle {
        var moduleRaw = LLVMNullModule()
        try (moduleName = unsafe { LibC.mallocCString(name) }.asResource()) {
            moduleRaw = unsafe { LLVMModuleCreateWithNameInContext(moduleName.value, context.raw) }
            unsafe { LLVMSetSourceFileName(moduleRaw, moduleName.value, UIntNative(name.size)) }
        }
        return LLVMModuleHandle(moduleRaw, name, context: Some(context))
    }

    public func SetDataLayout(layout: String): Unit {
        try (layoutCString = unsafe { LibC.mallocCString(layout) }.asResource()) {
            unsafe { LLVMSetDataLayout(raw, layoutCString.value) }
        }
    }

    public func SetTargetTriple(triple: String): Unit {
        try (tripleCString = unsafe { LibC.mallocCString(triple) }.asResource()) {
            unsafe { LLVMSetTarget(raw, tripleCString.value) }
        }
    }

    public func GetSourceFileName(): String {
        var result = ""
        try (lenPtr = LibC.malloc<UIntNative>().asResource()) {
            let rawName = unsafe { LLVMGetSourceFileName(raw, lenPtr.value) }
            let nameLen = unsafe { lenPtr.value.read() }
            result = LLVMCStringToString(rawName, nameLen) ?? ""
        }
        return result
    }

    public func PrintToString(): String {
        return LLVMConsumeMessage(unsafe { LLVMPrintModuleToString(raw) })
    }

    public func EnableContextDisposalOnClose(): Unit {
        disposeContextOnClose = true
    }

    public func DisposeModuleOnly(): Unit {
        if (closed) {
            return
        }
        if (!raw.isNull()) {
            unsafe { LLVMDisposeModule(raw) }
        }
        closed = true
    }

    public func DisposeWithContext(): Unit {
        disposeContextOnClose = true
        close()
    }

    public func close(): Unit {
        if (closed) {
            return
        }
        if (!raw.isNull()) {
            unsafe { LLVMDisposeModule(raw) }
        }
        closed = true
        if (disposeContextOnClose) {
            if (let Some(contextHandle) <- context) {
                contextHandle.close()
            }
        }
    }

    public func isClosed(): Bool {
        return closed
    }
}

public class LLVMBuilderHandle <: Resource {
    public let raw: LLVMBuilderRef
    private var closed: Bool = false

    public init(raw: LLVMBuilderRef) {
        this.raw = raw
    }

    public static func Create(context: LLVMContextHandle): LLVMBuilderHandle {
        return LLVMBuilderHandle(unsafe { LLVMCreateBuilderInContext(context.raw) })
    }

    public func close(): Unit {
        if (closed) {
            return
        }
        if (!raw.isNull()) {
            unsafe { LLVMDisposeBuilder(raw) }
        }
        closed = true
    }

    public func isClosed(): Bool {
        return closed
    }
}
