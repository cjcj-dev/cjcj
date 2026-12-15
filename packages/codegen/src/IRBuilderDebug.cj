package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::utils.CJC_ASSERT

public class TemporarilySetDebugLocInThisScope <: Resource {
    private let irBuilder: IRBuilder2
    private let oldLocation: LLVMMetadataRef
    private var closed: Bool = false

    public init(irBuilder: IRBuilder2, newLocation: LLVMMetadataRef) {
        this.irBuilder = irBuilder
        oldLocation = unsafe { LLVMGetCurrentDebugLocation2(irBuilder.GetBuilder().raw) }
        unsafe { LLVMSetCurrentDebugLocation2(irBuilder.GetBuilder().raw, newLocation) }
    }

    public func close(): Unit {
        if (closed) {
            return
        }
        unsafe { LLVMSetCurrentDebugLocation2(irBuilder.GetBuilder().raw, oldLocation) }
        closed = true
    }

    public func isClosed(): Bool {
        return closed
    }
}

extend IRBuilder2 {
    public func EmitLocation(debugNode: ArenaExpr, removable!: Bool = false): Unit {
        if (!cgMod.GetCGContext().IsLineInfoEnabled()) {
            return
        }
        if (let Some(diBuilder) <- cgMod.GetDIBuilder()) {
            let diLoc = diBuilder.CreateDILoc(debugNode, removable: removable)
            unsafe { LLVMSetCurrentDebugLocation2(builder.raw, diLoc) }
        }
    }

    public func EmitDeclare(debugNode: ArenaExpr, pointerWrapper!: Bool = false): Unit {
        CJC_ASSERT(cgMod.GetCGContext().GetCompileOptions().enableCompileDebug)
        cgMod.GetDIBuilder().getOrThrow().EmitDeclare(debugNode, GetInsertBlock(), pointerWrapper: pointerWrapper)
        EmitLocation(debugNode)
    }

    public func CreateLocalVarPointer(debugNode: ArenaExpr, cgValue: CGValue): Unit {
        CJC_ASSERT(cgMod.GetCGContext().GetCompileOptions().enableCompileDebug)
        let cgType = cgValue.GetCGType().getOrThrow()
        let arg = cgValue.GetRawValue()
        let argType = unsafe { LLVMTypeOf(arg) }
        let tmpArg = CreateEntryAlloca(argType, name: debugNode.DebugName() + ".debug")
        let inst = CreateStore(arg, tmpArg)
        unsafe {
            LLVMInstructionSetDebugLoc(tmpArg, LLVMNullMetadata())
            LLVMInstructionSetDebugLoc(inst, LLVMNullMetadata())
        }
        cgMod.SetOrUpdateMappedCGValue(debugNode.Operand(0), CGValue(tmpArg, cgType))
        EmitDeclare(debugNode)
        cgMod.SetValuesToLoad(debugNode.Operand(0), argType, tmpArg)
        cgMod.SetOrUpdateMappedCGValue(debugNode.Operand(0), CGValue(arg, cgType))
    }

    public func CreateUnBoxDeclare(debugNode: ArenaExpr, cgValue: CGValue): Unit {
        let operandTy = DeRef(debugNode.Operand(0).GetType().getOrThrow())
        CJC_ASSERT(operandTy.IsClass())
        let capturedTy = operandTy.GetClassDef().GetDirectInstanceVar(0).ty
        let capturedCGType = cgMod.GetArenaCGType(capturedTy)
        let load = CreateLoad(cgValue)
        let eleType = cgValue.GetCGType().getOrThrow().GetPointeeCGType().getOrThrow()
            .GetPointeeCGType().getOrThrow()
        var ret = GetPayloadFromObject(load)
        let layoutType = eleType.GetLayoutType()
        ret = CreateBitCast(ret, unsafe { LLVMPointerType(layoutType, 1u32) })
        ret = CreateStructGEP(layoutType, ret, 0u32)
        CJC_ASSERT(unsafe { LLVMGetTypeKind(LLVMTypeOf(ret)) } == BUILDER_LLVM_POINTER_TYPE_KIND)
        let i8PtrTy1 = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 1u32) }
        let alloca = if (capturedCGType.IsRefType() || capturedCGType.IsStructType()) {
            let value = CreateEntryAlloca(i8PtrTy1, name: debugNode.DebugName() + ".debug")
            let bitCast = CreateBitCast(ret, i8PtrTy1)
            CreateStore(bitCast, value)
            value
        } else {
            let value = CreateEntryAlloca(unsafe { LLVMTypeOf(ret) },
                name: debugNode.DebugName() + ".debug")
            CreateStore(ret, value)
            value
        }
        cgMod.GetDIBuilder().getOrThrow().EmitUnBoxDeclare(debugNode, DeRef(capturedTy),
            debugNode.DebugName(), alloca, GetInsertBlock())
        EmitLocation(debugNode)
    }

    public func HandleArgPointerType(argType: ArenaCGType): LLVMTypeRef {
        let elementType = argType.GetPointeeCGType().getOrThrow().GetLLVMType()
        return unsafe { LLVMPointerType(elementType, if (argType.IsRefType()) { 1u32 } else { 0u32 }) }
    }

    public func CreateValuePointer(debugNode: ArenaExpr, cgValue: CGValue): Unit {
        let cgType = cgValue.GetCGType().getOrThrow()
        let isRefType = cgType.IsRefType()
        let arg = cgValue.GetRawValue()
        var argType = unsafe { LLVMTypeOf(arg) }
        let isDeriveType = unsafe { LLVMGetTypeKind(argType) } == BUILDER_LLVM_POINTER_TYPE_KIND && !isRefType
        argType = if (cgType.IsPointerType()) { HandleArgPointerType(cgType) } else { argType }
        let debugArg = if (isDeriveType) { CreateAddrSpaceCast(arg, argType) } else { arg }
        let argName = LLVMCStringToString(unsafe { LLVMGetValueName(arg) }) ?? ""
        let tmpArg = CreateEntryAlloca(argType, name: argName + ".debug")
        let inst = CreateStore(debugArg, tmpArg)
        unsafe {
            LLVMInstructionSetDebugLoc(tmpArg, LLVMNullMetadata())
            LLVMInstructionSetDebugLoc(inst, LLVMNullMetadata())
        }
        cgMod.SetOrUpdateMappedCGValue(debugNode.Operand(0), CGValue(tmpArg, cgType))
        EmitDeclare(debugNode)
        if (!isDeriveType) {
            cgMod.SetValuesToLoad(debugNode.Operand(0), argType, tmpArg)
        }
        cgMod.SetOrUpdateMappedCGValue(debugNode.Operand(0), CGValue(arg, cgType))
    }

    public func CreateBoxedValueForValueType(debugNode: ArenaExpr, cgValue: CGValue): Unit {
        let curLoc = unsafe { LLVMGetCurrentDebugLocation2(builder.raw) }
        unsafe { LLVMSetCurrentDebugLocation2(builder.raw, LLVMNullMetadata()) }
        let arg = cgValue.GetRawValue()
        let cgType = cgValue.GetCGType().getOrThrow()
        let payloadSize = GetLayoutSize_32(debugNode.Operand(0).GetType().getOrThrow())
        let argType = unsafe { LLVMTypeOf(arg) }
        let argName = LLVMCStringToString(unsafe { LLVMGetValueName(arg) }) ?? ""
        let tiValue = CreateTypeInfo(DeRef(debugNode.Operand(0).GetType().getOrThrow()))
        let thisDebug = CallIntrinsicAllocaGeneric(ArrayList<LLVMValueRef>([tiValue, payloadSize]))
        try (nameCString = unsafe { LibC.mallocCString(argName + ".generic.alloca") }.asResource()) {
            unsafe { LLVMSetValueName2(thisDebug, nameCString.value, UIntNative((argName + ".generic.alloca").size)) }
        }
        let ty = DeRef(debugNode.Operand(0).GetType().getOrThrow())
        if (debugNode.Operand(0).IsParameter()) {
            let payload = GetPayloadFromObject(thisDebug)
            let castedPtr = CreateBitCast(payload, unsafe { LLVMPointerType(argType, 1u32) })
            let addrType = cgMod.GetArenaCGType(
                ArenaCGType.GetRefTypeOf(cgMod.GetCGContext().declarations, debugNode.Operand(0).GetType().getOrThrow()),
                addrSpace: 1u32)
            CreateStore(cgValue, CGValue(castedPtr, addrType))
            if (ty.IsStruct()) {
                let curCHIRFunc = (GetInsertCGFunction().getOrThrow().GetOriginal() as ArenaFunction).getOrThrow()
                let shouldUpdateThis = curCHIRFunc.GetSrcCodeIdentifier() == "init" ||
                    curCHIRFunc.TestAttr(Attribute.MUT)
                if (shouldUpdateThis && argName == "this") {
                    cgMod.GetCGContext().debugValue = thisDebug
                }
            }
        }
        var tempAlloca = thisDebug
        var pointerWrapper = false
        let isZeroSize = cgMod.GetArenaCGType(ty).GetSize() == Some(0)
        if (argName != "this" || unsafe { LLVMGetTypeKind(argType) } != BUILDER_LLVM_POINTER_TYPE_KIND || isZeroSize) {
            let i8PtrTy1 = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 1u32) }
            tempAlloca = CreateEntryAlloca(i8PtrTy1, name: argName + ".debug")
            CreateStore(thisDebug, tempAlloca)
            pointerWrapper = true
        } else {
            try (nameCString = unsafe { LibC.mallocCString(argName + ".debug") }.asResource()) {
                unsafe { LLVMSetValueName2(thisDebug, nameCString.value, UIntNative((argName + ".debug").size)) }
            }
        }
        cgMod.SetOrUpdateMappedCGValue(debugNode.Operand(0), CGValue(tempAlloca, cgType))
        EmitDeclare(debugNode, pointerWrapper: pointerWrapper)
        let isStructThis = ty.IsStruct() && debugNode.DebugName() == "this"
        if (!debugNode.Operand(0).IsParameter() || isStructThis) {
            cgMod.SetBoxedValuesToLoad(debugNode.Operand(0), argType, thisDebug)
        }
        cgMod.SetOrUpdateMappedCGValue(debugNode.Operand(0), CGValue(arg, cgType))
        unsafe { LLVMSetCurrentDebugLocation2(builder.raw, curLoc) }
    }

    public func CreateLoadInstForParameter(chirExpression: ArenaExpr): Unit {
        let operands = chirExpression.Operands(0)
        for (operandIndex in 0..operands.size) {
            let operand = operands[operandIndex]
            if (let Some((elementType, valueToLoad)) <- cgMod.GetValuesToLoad(operand)) {
                let loadInst = unsafe { LLVMBuildLoad2(builder.raw, elementType, valueToLoad, EMPTY_CSTRING) }
                SetMemoryAlignment(loadInst, valueToLoad)
                if (let Some(basePtr) <-
                    GetCGContext().GetBasePtrOf(cgMod.GetMappedCGValue(operand).GetRawValue())) {
                    GetCGContext().SetBasePtr(loadInst, basePtr)
                }
                FixedCGTypeOfFuncArg(cgMod, operand, loadInst)
            }
            if (let Some((pointerType, boxedValue)) <- cgMod.GetBoxedValuesToLoad(operand)) {
                let operandType = operand.GetType().getOrThrow()
                let storageType = if (let Some(refType) <- (operandType.AsRefType())) { refType.GetBaseType() }
                    else { operandType }
                let elementType = cgMod.GetArenaCGType(storageType).GetLLVMType()
                let managedPointerType = unsafe { LLVMPointerType(elementType, 1u32) }
                if (chirExpression.Kind() == ExprKind.STORE_ELEMENT_REF &&
                    chirExpression.Operand(1) == operand) {
                    let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
                    let gep = CreateGEP(i8Type, boxedValue, ArrayList<LLVMValueRef>([GetInt64(Int64(GetPayloadOffset()))]))
                    // The debug box's payload remains in managed memory.
                    TrackBasePtr(gep, boxedValue)
                    let castToCurrentValue = CreateBitCast(gep, managedPointerType)
                    FixedCGTypeOfFuncArg(cgMod, operand, castToCurrentValue)
                    continue
                }
                let payload = GetPayloadFromObject(boxedValue)
                let castedPtr = CreateBitCast(payload, managedPointerType)
                if (chirExpression.Kind() == ExprKind.STORE && chirExpression.Operand(1) == operand) {
                    FixedCGTypeOfFuncArg(cgMod, operand, castedPtr)
                    continue
                }
                let castedPtrType = unsafe { LLVMTypeOf(castedPtr) }
                CJC_ASSERT(unsafe { LLVMGetTypeKind(castedPtrType) } == BUILDER_LLVM_POINTER_TYPE_KIND &&
                    unsafe { LLVMGetTypeKind(pointerType) } == BUILDER_LLVM_POINTER_TYPE_KIND)
                var temp = castedPtr
                if (unsafe { LLVMGetTypeKind(elementType) } == BUILDER_LLVM_STRUCT_TYPE_KIND &&
                    unsafe { LLVMGetPointerAddressSpace(pointerType) } == 0u32) {
                    let boxedValueName = LLVMCStringToString(unsafe { LLVMGetValueName(boxedValue) }) ?? ""
                    temp = CreateEntryAlloca(elementType, name: boxedValueName + ".copied")
                    let size = unsafe {
                        LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw), cgMod.GetTypeSize(elementType), 0)
                    }
                    // A boxed value's payload is always in managed address space (1).
                    // Reference aggregates use the typed GC read; non-reference
                    // aggregates retain their managed addresses through typed copies.
                    if (IsTypeContainsRef(elementType)) {
                        let untrusted = operand.GetType().map({ t => IsUntrustedRefCHIRType(t) }) ?? false
                        CallGCReadAgg(elementType,
                            ArrayList<LLVMValueRef>([temp, boxedValue, castedPtr, size]), untrustedRef: untrusted)
                    } else {
                        CopyNoRefOrMemCpy(elementType, temp, castedPtr, size)
                    }
                }
                FixedCGTypeOfFuncArg(cgMod, operand, temp)
            }
        }
    }

    // Mirrors CodeGen/IRBuilder.cpp:467-495 IRBuilder2::CreateGenericParaDeclare.
    public func CreateGenericParaDeclare(cgFunc: CGFunction): Unit {
        if (!cgMod.GetCGContext().GetCompileOptions().enableCompileDebug) {
            return
        }
        let chirFunc = (cgFunc.GetOriginal() as ArenaFunction).getOrThrow()
        if (chirFunc.TestAttr(Attribute.NO_DEBUG_INFO)) {
            return
        }
        var genericIndex: Int64 = 0
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        let nullValue = unsafe { LLVMConstNull(i8PtrType) }
        let curBB = GetInsertBlock()
        if (cgFunc.signature.GetOuterTypeInfoIndex().isSome()) {
            let outerDef = chirFunc.GetParentCustomTypeDef().getOrThrow()
            for (genericTy in outerDef.GetGenericTypeParams()) {
                cgMod.GetDIBuilder().getOrThrow().EmitGenericDeclare(genericTy, nullValue, curBB, genericIndex)
                genericIndex++
            }
        }
        for (genericTy in chirFunc.GetGenericTypeParams()) {
            cgMod.GetDIBuilder().getOrThrow().EmitGenericDeclare(genericTy, nullValue, curBB, genericIndex)
            genericIndex++
        }
    }
}
