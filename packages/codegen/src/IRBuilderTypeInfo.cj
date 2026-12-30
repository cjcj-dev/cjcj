package cjcj::codegen

import std.collection.*
import cjcj::chir.ChirTypeId
import cjcj::utils.CJC_ASSERT

let GET_TYPE_INFO_INTRINSIC_NAME: String = "llvm.cj.get.type.info"
let IS_REFERENCE_INTRINSIC_NAME: String = "llvm.cj.is.reference"
private let GET_FIELD_OFFSET_INTRINSIC_NAME: String = "llvm.cj.get.field.offset"

extend IRBuilder2 {
    public func GetUUIDFromTypeInfo(typeInfo: LLVMValueRef): LLVMValueRef {
        let typeInfoType = ArenaCGType.GetOrCreateTypeInfoType(GetLLVMContext())
        let typeInfoPtrType = unsafe { LLVMPointerType(typeInfoType, 0u32) }
        let ptr = CreateStructGEP(typeInfoType, CreateBitCast(typeInfo, typeInfoPtrType),
            UInt32(TypeInfoLayout.uuidIndex), name: "ti.uuid")
        let uuid = CreateLoad(unsafe { LLVMInt32TypeInContext(GetLLVMContext().raw) }, ptr, name: "ti.uuid")
        LLVMSetInstructionMetadata(GetLLVMContext(), uuid, "invariant.load", GetCGContext().GetEmptyMDTuple())
        return uuid
    }

    public func GetTypeKindFromTypeInfo(typeInfo: LLVMValueRef): LLVMValueRef {
        let typeInfoType = ArenaCGType.GetOrCreateTypeInfoType(GetLLVMContext())
        let typeInfoPtrType = unsafe { LLVMPointerType(typeInfoType, 0u32) }
        let ptr = CreateStructGEP(typeInfoType, CreateBitCast(typeInfo, typeInfoPtrType),
            UInt32(TypeInfoLayout.typeIndex), name: "ti.kind")
        let kind = CreateLoad(unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }, ptr, name: "ti.kind")
        LLVMSetInstructionMetadata(GetLLVMContext(), kind, "invariant.load", GetCGContext().GetEmptyMDTuple())
        return kind
    }

    internal func GetRealUUIDForAutoEnvClass(obj: LLVMValueRef): LLVMValueRef {
        let i8PtrTy0 = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        let i8PtrTy1 = ArenaCGType.GetRefType(GetLLVMContext())
        let blocks = CreateAndInsertBasicBlocks(ArrayList<String>(["judge", "wrapperClass", "end"]))
        CJC_ASSERT(blocks.size == 3)
        let judgeBB = blocks[0]
        let wrapperClassBB = blocks[1]
        let endBB = blocks[2]
        let newObjPtr = CreateEntryAlloca(i8PtrTy1, name: "obj")
        CreateStore(obj, newObjPtr)
        CreateBr(judgeBB)

        SetInsertPoint(judgeBB)
        let newObj0 = CreateLoad(i8PtrTy1, newObjPtr)
        let typeInfoValue = CreateBitCast(GetTypeInfoFromObject(newObj0), i8PtrTy0)
        let cgTi = CGValue(typeInfoValue,
            cgMod.GetArenaCGType(ArenaCGType.GetRefTypeOfCHIRInt8(GetCGContext().declarations)))
        let wrapperArgs = ArrayList<CGValue>()
        wrapperArgs.add(cgTi)
        let isWrapperClass = CallIntrinsicFunction(unsafe { LLVMInt1TypeInContext(GetLLVMContext().raw) },
            "CJ_MCC_IsWrapperClassForAutoEnv", wrapperArgs, ArrayList<String>())
        CreateCondBr(isWrapperClass, wrapperClassBB, endBB)

        SetInsertPoint(wrapperClassBB)
        let newObj1 = CreateLoad(i8PtrTy1, newObjPtr)
        let payload = GetPayloadFromObject(newObj1)
        let realAutoEnvClassPtrType = unsafe { LLVMPointerType(i8PtrTy1, 1u32) }
        let realAutoEnvClass = CreateGEP(i8PtrTy1, CreateBitCast(payload, realAutoEnvClassPtrType),
            ArrayList<LLVMValueRef>([GetInt32(2)]), name: "realAutoEnvClass")
        let loadInst = CallGCRead(ArrayList<LLVMValueRef>([newObj1, realAutoEnvClass]))
        CreateStore(loadInst, newObjPtr)
        CreateBr(judgeBB)

        SetInsertPoint(endBB)
        let newObj2 = CreateLoad(i8PtrTy1, newObjPtr)
        return GetUUIDFromTypeInfo(GetTypeInfoFromObject(newObj2))
    }

    public func CallGetFieldOffset(typeInfo: LLVMValueRef, index: UInt64, preOffset: UInt64): LLVMValueRef {
        let args = ArrayList<LLVMValueRef>()
        args.add(typeInfo)
        args.add(unsafe { LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw), index, 0) })
        args.add(unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), preOffset, 0) })
        return CallIntrinsicGetFieldOffset(args)
    }

    public func CallIntrinsicGetFieldOffset(parameters: ArrayList<LLVMValueRef>): LLVMValueRef {
        CJC_ASSERT(parameters.size == 2 || parameters.size == 3)
        CJC_ASSERT(unsafe { LLVMGetTypeKind(LLVMTypeOf(parameters[1])) } == BUILDER_LLVM_INTEGER_TYPE_KIND &&
            unsafe { LLVMGetIntTypeWidth(LLVMTypeOf(parameters[1])) } == 64u32)
        let fixedArgs = ArrayList<LLVMValueRef>()
        fixedArgs.add(CreatePointerCast(parameters[0],
            unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) },
            name: "field.offset.ti"))
        fixedArgs.add(parameters[1])
        if (parameters.size == 2) {
            fixedArgs.add(GetInt32(0))
        } else {
            fixedArgs.add(parameters[2])
        }
        return CreateIntrinsicCallNoInvoke(GET_FIELD_OFFSET_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(), fixedArgs)
    }

    public func CallClassIntrinsicInstanceOf(instance: LLVMValueRef, targetTy: ArenaTypeRef): LLVMValueRef {
        let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let i8PtrType = unsafe { LLVMPointerType(i8Type, 0u32) }
        let i8PtrPtrType = unsafe { LLVMPointerType(i8PtrType, 1u32) }
        let instanceInt8Ptr = CreateBitCast(instance, i8PtrPtrType, name: "inst.i8ptr")
        let instanceTypeInfo = CreateLoad(i8PtrType, instanceInt8Ptr, name: "inst.ti")
        let targetTypeInfo = CreateBitCast(CreateTypeInfo(targetTy), i8PtrType, name: "target.ti")
        let args = ArrayList<LLVMValueRef>()
        args.add(instanceTypeInfo)
        args.add(targetTypeInfo)
        return CreateIntrinsicCallNoInvoke("llvm.cj.is.subtype", ArrayList<LLVMTypeRef>(), args, name: "is.subtype")
    }

    public func CallIntrinsicIsSubtype(parameters: ArrayList<LLVMValueRef>): LLVMValueRef {
        CJC_ASSERT(parameters.size == 2)
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        let args = ArrayList<LLVMValueRef>()
        args.add(CreateBitCast(parameters[0], i8PtrType))
        args.add(CreateBitCast(parameters[1], i8PtrType))
        return CreateIntrinsicCallNoInvoke("llvm.cj.is.subtype", ArrayList<LLVMTypeRef>(), args)
    }

    public func CallIntrinsicIsTupleTypeOf(parameters: ArrayList<LLVMValueRef>): LLVMValueRef {
        CJC_ASSERT(parameters.size == 3)
        let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let i8PtrType = unsafe { LLVMPointerType(i8Type, 0u32) }
        let i8PtrType1 = unsafe { LLVMPointerType(i8Type, 1u32) }
        let objectLLVMType = unsafe { LLVMTypeOf(parameters[0]) }
        let isRefType = unsafe { LLVMGetTypeKind(objectLLVMType) } == BUILDER_LLVM_POINTER_TYPE_KIND &&
            unsafe { LLVMGetPointerAddressSpace(objectLLVMType) } == 1u32
        let objectParamType = if (isRefType) { i8PtrType1 } else { i8PtrType }
        let args = ArrayList<LLVMValueRef>([
            CreateBitCast(parameters[0], objectParamType),
            CreateBitCast(parameters[1], i8PtrType),
            CreateBitCast(parameters[2], i8PtrType)
        ])
        return CreateIntrinsicCallNoInvoke("llvm.cj.is.tupletype.of", ArrayList<LLVMTypeRef>([objectParamType]), args)
    }

    public func CallIntrinsicIsTypeEqualTo(parameters: ArrayList<LLVMValueRef>): LLVMValueRef {
        CJC_ASSERT(parameters.size == 2)
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        let args = ArrayList<LLVMValueRef>()
        args.add(CreateBitCast(parameters[0], i8PtrType))
        args.add(CreateBitCast(parameters[1], i8PtrType))
        return CreateIntrinsicCallNoInvoke("llvm.cj.is.typeinfo.equal", ArrayList<LLVMTypeRef>(), args)
    }

    public func CallIntrinsicGetVTableFunc(ti: LLVMValueRef, introTypeIdx: LLVMValueRef,
        funcOffset: LLVMValueRef, introTI: LLVMValueRef): LLVMValueRef {
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        let args = ArrayList<LLVMValueRef>()
        args.add(CreateBitCast(ti, i8PtrType))
        args.add(introTypeIdx)
        args.add(funcOffset)
        args.add(CreateBitCast(introTI, i8PtrType))
        return CreateIntrinsicCallNoInvoke("llvm.cj.get.vtable.func", ArrayList<LLVMTypeRef>(), args)
    }

    public func CallIntrinsicMTable(parameters: ArrayList<LLVMValueRef>): LLVMValueRef {
        CJC_ASSERT(parameters.size == 3)
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        let args = ArrayList<LLVMValueRef>()
        args.add(CreateBitCast(parameters[0], i8PtrType))
        args.add(CreateBitCast(parameters[1], i8PtrType))
        args.add(parameters[2])
        return CreateIntrinsicCallNoInvoke("llvm.cj.get.mtable.func", ArrayList<LLVMTypeRef>(), args)
    }

    // {method pointer, outer TypeInfo} of one interface dispatch in a single
    // runtime lookup. Operands are those of CallIntrinsicMTable.
    public func CallIntrinsicMTableAndOuterType(parameters: ArrayList<LLVMValueRef>): LLVMValueRef {
        CJC_ASSERT(parameters.size == 3)
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        let args = ArrayList<LLVMValueRef>()
        args.add(CreateBitCast(parameters[0], i8PtrType))
        args.add(CreateBitCast(parameters[1], i8PtrType))
        args.add(parameters[2])
        return CreateIntrinsicCallNoInvoke("llvm.cj.get.mtable.func.outertype", ArrayList<LLVMTypeRef>(), args)
    }

    public func SetFusedOuterTypeInfo(expr: ArenaExpr, outerTypeInfo: LLVMValueRef): Unit {
        CJC_ASSERT(fusedOuterTypeInfo.isNone())
        fusedOuterTypeInfo = Some((expr, outerTypeInfo))
    }

    public func HasFusedOuterTypeInfo(): Bool {
        return fusedOuterTypeInfo.isSome()
    }

    public func CallIntrinsicMethodOuterType(parameters: ArrayList<LLVMValueRef>): LLVMValueRef {
        CJC_ASSERT(parameters.size == 3)
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        let args = ArrayList<LLVMValueRef>()
        args.add(CreateBitCast(parameters[0], i8PtrType))
        args.add(CreateBitCast(parameters[1], i8PtrType))
        args.add(parameters[2])
        return CreateIntrinsicCallNoInvoke("llvm.cj.get.method.outertype", ArrayList<LLVMTypeRef>(), args)
    }

    public func GetLayoutSize32(chirTy: ArenaTypeRef, cgType: ArenaCGType): LLVMValueRef {
        let sizeValue = if (chirTy.StripAllRefs().IsClass()) {
            cgMod.GetTypeSize(cgType.GetLayoutType())
        } else if (let Some(staticSize) <- cgType.GetSize()) {
            UInt64(staticSize)
        } else {
            return GetLayoutSize32ForAllocaGeneric(cgType, CreateTypeInfo(chirTy))
        }
        return unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), sizeValue, 0) }
    }

    public func GetLayoutSize_32(chirTy: ArenaTypeRef): LLVMValueRef {
        let baseType = DeRef(chirTy)
        let cgType = cgMod.GetArenaCGType(baseType)
        if (let Some(staticSize) <- cgType.GetSize()) {
            return unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), UInt64(staticSize), 0) }
        }
        return GetSizeFromTypeInfo(CreateTypeInfo(baseType))
    }

    internal func GetLayoutSize_Native(chirTy: ArenaTypeRef): LLVMValueRef {
        return if (GetCGContext().GetCompileOptions().target.Is32BitPointer()) {
            GetLayoutSize_32(chirTy)
        } else {
            GetLayoutSize_64(chirTy)
        }
    }

    public func GetLayoutSize_64(chirTy: ArenaTypeRef): LLVMValueRef {
        let baseType = DeRef(chirTy)
        let cgType = cgMod.GetArenaCGType(baseType)
        if (let Some(staticSize) <- cgType.GetSize()) {
            return unsafe { LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw), UInt64(staticSize), 0) }
        }
        let typeInfo = CreateTypeInfo(baseType)
        return CreateSExt(GetSizeFromTypeInfo(typeInfo), unsafe { LLVMInt64TypeInContext(GetLLVMContext().raw) })
    }

    public func GetSize_32(chirTy: ArenaTypeRef): LLVMValueRef {
        let baseType = DeRef(chirTy)
        if (baseType.IsGeneric()) {
            let blocks = CreateAndInsertBasicBlocks(ArrayList<String>([GenNameForBB("get_ref_size"),
                GenNameForBB("get_non_ref_size"), GenNameForBB("get_size_exit")]))
            CreateCondBr(CreateTypeInfoIsReferenceCall(chirTy), blocks[0], blocks[1])
            SetInsertPoint(blocks[0])
            CreateBr(blocks[2])
            SetInsertPoint(blocks[1])
            let nonRefSize = GetLayoutSize_32(chirTy)
            CreateBr(blocks[2])
            SetInsertPoint(blocks[2])
            let sizePhi = CreatePHI(unsafe { LLVMInt32TypeInContext(GetLLVMContext().raw) })
            AddIncoming(sizePhi, ArrayList<LLVMValueRef>([
                unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), GetPtrSize(), 0) }, nonRefSize]),
                ArrayList<LLVMBasicBlockRef>([blocks[0], blocks[1]]))
            return sizePhi
        } else if (cgMod.GetArenaCGType(chirTy).IsReference()) {
            return unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), GetPtrSize(), 0) }
        } else {
            return GetLayoutSize_32(chirTy)
        }
    }

    public func GetSize_64(chirTy: ArenaTypeRef): LLVMValueRef {
        return CreateSExt(GetSize_32(chirTy), unsafe { LLVMInt64TypeInContext(GetLLVMContext().raw) })
    }

    // Mirrors CodeGen/CJNative/CJNativeIRBuilder.cpp:1876-1879 IRBuilder2::GetSize_Native.
    public func GetSize_Native(chirTy: ArenaTypeRef): LLVMValueRef {
        return if (GetCGContext().GetCompileOptions().target.Is32BitPointer()) {
            GetSize_32(chirTy)
        } else {
            GetSize_64(chirTy)
        }
    }

    // Mirrors CJNativeIRBuilder.cpp:2109-2130: alignment comes from instantiated typeinfo.
    public func GetAlign(chirTy: ArenaTypeRef, targetType: LLVMTypeRef): LLVMValueRef {
        let baseType = DeRef(chirTy)
        if (!baseType.IsGeneric()) {
            let cgType = cgMod.GetArenaCGType(baseType)
            if (cgType.IsReference()) {
                return unsafe { LLVMConstInt(targetType, GetPtrSize(), 0) }
            }
            if (let Some(staticAlign) <- cgType.GetAlign()) {
                return unsafe { LLVMConstInt(targetType, UInt64(staticAlign), 0) }
            }
        }
        let typeInfo = CreateTypeInfo(chirTy)
        let blocks = CreateAndInsertBasicBlocks(ArrayList<String>([GenNameForBB("get_ref_align"),
            GenNameForBB("get_non_ref_align"), GenNameForBB("get_align_exit")]))
        CreateCondBr(CreateTypeInfoIsReferenceCall(chirTy), blocks[0], blocks[1])
        SetInsertPoint(blocks[0])
        CreateBr(blocks[2])
        SetInsertPoint(blocks[1])
        let typeInfoType = ArenaCGType.GetOrCreateTypeInfoType(GetLLVMContext())
        let typeInfoPtrType = unsafe { LLVMPointerType(typeInfoType, 0u32) }
        let ptr = CreateStructGEP(typeInfoType, CreateBitCast(typeInfo, typeInfoPtrType),
            UInt32(TypeInfoLayout.alignIndex), name: "ti.align")
        let alignValue = CreateLoad(unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }, ptr,
            name: "ti.align")
        LLVMSetInstructionMetadata(GetLLVMContext(), alignValue, "invariant.load", GetCGContext().GetEmptyMDTuple())
        let nonRefAlign = CreateZExt(alignValue, targetType)
        CreateBr(blocks[2])
        SetInsertPoint(blocks[2])
        let alignPhi = CreatePHI(targetType)
        AddIncoming(alignPhi, ArrayList<LLVMValueRef>([
            unsafe { LLVMConstInt(targetType, GetPtrSize(), 0) }, nonRefAlign]),
            ArrayList<LLVMBasicBlockRef>([blocks[0], blocks[1]]))
        return alignPhi
    }

    public func GetSizeFromTypeInfo(typeInfo: LLVMValueRef): LLVMValueRef {
        let currentBlock = GetInsertBlock()
        let blockKey = currentBlock.toUIntNative()
        let typeInfoKey = typeInfo.toUIntNative()
        let cacheMap = GetCGContext().genericParamsSizeBlockLevelCacheMap
        if (cacheMap.contains(blockKey)) {
            let blockCacheMap = cacheMap[blockKey]
            if (blockCacheMap.contains(typeInfoKey)) {
                return blockCacheMap[typeInfoKey]
            }
        }
        let typeInfoType = ArenaCGType.GetOrCreateTypeInfoType(GetLLVMContext())
        let typeInfoPtrType = unsafe { LLVMPointerType(typeInfoType, 0u32) }
        let ptr = CreateStructGEP(typeInfoType, CreateBitCast(typeInfo, typeInfoPtrType), UInt32(TypeInfoLayout.instanceSizeIndex),
            name: "ti.size")
        var sizeValue = LLVMNullValue()
        try (nameCString = InstructionName("")) {
            sizeValue = unsafe {
                LLVMBuildLoad2(builder.raw, LLVMInt32TypeInContext(GetLLVMContext().raw), ptr, nameCString.value)
            }
        }
        LLVMSetInstructionMetadata(GetLLVMContext(), sizeValue, "invariant.load", GetCGContext().GetEmptyMDTuple())
        if (!cacheMap.contains(blockKey)) {
            cacheMap[blockKey] = HashMap<UIntNative, LLVMValueRef>()
        }
        cacheMap[blockKey][typeInfoKey] = sizeValue
        return sizeValue
    }

    public func GetSize32(chirTy: ArenaTypeRef, cgType: ArenaCGType): LLVMValueRef {
        let baseTy = chirTy.StripAllRefs()
        if (baseTy.IsGeneric()) {
            let blockNames = ArrayList<String>()
            blockNames.add("get_ref_size")
            blockNames.add("get_non_ref_size")
            blockNames.add("get_size_exit")
            let blocks = CreateAndInsertBasicBlocks(blockNames)
            if (blocks.size < 3) {
                return GetLayoutSize32(baseTy, cgType)
            }
            CreateCondBr(CreateTypeInfoIsReferenceCall(baseTy), blocks[0], blocks[1])
            SetInsertPoint(blocks[0])
            CreateBr(blocks[2])
            SetInsertPoint(blocks[1])
            let nonRefSize = GetLayoutSize32(baseTy, cgType)
            CreateBr(blocks[2])
            SetInsertPoint(blocks[2])
            let sizePhi = CreatePHI(unsafe { LLVMInt32TypeInContext(GetLLVMContext().raw) }, name: "generic.size")
            let values = ArrayList<LLVMValueRef>()
            values.add(unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), GetPtrSize(), 0) })
            values.add(nonRefSize)
            let incomingBlocks = ArrayList<LLVMBasicBlockRef>()
            incomingBlocks.add(blocks[0])
            incomingBlocks.add(blocks[1])
            AddIncoming(sizePhi, values, incomingBlocks)
            return sizePhi
        }
        if (cgType.IsReference()) {
            return unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), GetPtrSize(), 0) }
        }
        return GetLayoutSize32(baseTy, cgType)
    }

    public func CreateTypeInfo(chirTy: ArenaTypeRef): LLVMValueRef {
        let typeInfoProviders = if (let Some(currentFunction) <- cgFunction) {
            currentFunction.genericParamsMap
        } else {
            HashMap<ChirTypeId, (IRBuilder2) -> LLVMValueRef>()
        }
        return CreateTypeInfo(chirTy, typeInfoProviders)
    }

    public func CreateTypeInfo(chirTy: ArenaTypeRef, typeInfoProviders: HashMap<ChirTypeId, (IRBuilder2) -> LLVMValueRef>,
        canChangeBB!: Bool = true): LLVMValueRef {
        if (GetCGContext().GetCompileOptions().freestanding) {
            return unsafe { LLVMConstNull(ArenaCGType.GetOrCreateTypeInfoPtrType(GetLLVMContext())) }
        }
        let baseTy = chirTy.StripAllRefs().GetDataType(GetCGContext().declarations)
        if (baseTy.IsThis()) {
            let currentFunction = cgFunction ?? throw IllegalStateException("ThisType requires current CGFunction")
            let cgFuncType = currentFunction.signature
            if (cgFuncType.IsStaticMethodType()) {
                let thisTypeInfoIndex = cgFuncType.GetThisTypeInfoIndex() ??
                    throw IllegalStateException("static method ThisType has no TypeInfo parameter")
                return unsafe { LLVMGetParam(currentFunction.GetRawFunction(), UInt32(thisTypeInfoIndex)) }
            }
            if (!cgFuncType.IsMethodType()) {
                throw IllegalStateException("ThisType is used outside a method")
            }
            let rawFunction = currentFunction.GetRawFunction()
            let thisArgIndex: UInt32 = if (currentFunction.IsSRet() || unsafe { LLVMSelfhostFunctionHasStructRetAttr(rawFunction) } != 0) {
                1u32
            } else {
                0u32
            }
            let thisArg = unsafe { LLVMGetParam(rawFunction, thisArgIndex) }
            let thisArgTy = unsafe { LLVMTypeOf(thisArg) }
            CJC_ASSERT(unsafe { LLVMGetTypeKind(thisArgTy) } == BUILDER_LLVM_POINTER_TYPE_KIND &&
                unsafe { LLVMGetPointerAddressSpace(thisArgTy) } == 1u32)
            return GetTypeInfoFromObject(thisArg)
        }

        let insertFunction = GetInsertFunction()
        let functionKey = insertFunction.toUIntNative()
        let cacheMaps = GetCGContext().genericParamsCacheMap
        if (!cacheMaps.contains(functionKey)) {
            cacheMaps[functionKey] = HashMap<ChirTypeId, LLVMValueRef>()
        }
        let cacheMap = cacheMaps[functionKey]
        if (let Some(cached) <- cacheMap.get(baseTy.id)) {
            return cached
        }

        let cgTy = cgMod.GetArenaCGType(baseTy)
        let typeInfoPtrType = ArenaCGType.GetOrCreateTypeInfoPtrType(GetLLVMContext())
        var result = LLVMNullValue()
        try (debugLocGuard = TemporarilySetDebugLocInThisScope(this, LLVMNullMetadata())) {
            if (let Some(typeInfoProvider) <- typeInfoProviders.get(baseTy.id)) {
                let currentBlock = GetInsertBlock()
                let currentInsertPoint = unsafe { LLVMSelfhostGetInsertPointInstruction(builder.raw) }
                if (canChangeBB) {
                    SetInsertPointForPreparingTypeInfo()
                }
                result = typeInfoProvider(this)
                RestoreInsertPoint(currentBlock, currentInsertPoint)
            } else if (baseTy.IsGeneric()) {
                CJC_ASSERT(false)
                return LLVMNullValue()
            } else if (cgTy.IsConcrete() || cgTy.IsStaticGI()) {
                result = cgTy.GetTypeInfo()
            } else {
                let genericArgs = RuntimeTypeArguments(baseTy)
                let typeTemplate = cgTy.GetTypeTemplate()
                let currentBlock = GetInsertBlock()
                let currentInsertPoint = unsafe { LLVMSelfhostGetInsertPointInstruction(builder.raw) }
                if (canChangeBB) {
                    SetInsertPointForPreparingTypeInfo()
                }
                let typeArgsArray = CreateTypeInfoArray(genericArgs, typeInfoProviders, canChangeBB: canChangeBB)
                result = CallIntrinsicGetTypeInfo(ArrayList<LLVMValueRef>([
                    typeTemplate,
                    unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), UInt64(genericArgs.size), 0) },
                    typeArgsArray
                ]))
                RestoreInsertPoint(currentBlock, currentInsertPoint)
            }
        }

        if (!result.isNull() && !unsafe { LLVMIsAGlobalVariable(result) }.isNull() &&
            unsafe { LLVMGlobalGetValueType(result) }.toUIntNative() == typeInfoPtrType.toUIntNative()) {
            if (!canChangeBB) { return CreateLoad(typeInfoPtrType, result) }
            let currentBlock = GetInsertBlock()
            let currentInsertPoint = unsafe { LLVMSelfhostGetInsertPointInstruction(builder.raw) }
            SetInsertPointForPreparingTypeInfo()
            result = CreateLoad(typeInfoPtrType, result)
            RestoreInsertPoint(currentBlock, currentInsertPoint)
        }
        cacheMap[baseTy.id] = result
        return result
    }

    private func RuntimeTypeArguments(ty: ArenaTypeRef): ArrayList<ArenaTypeRef> {
        if (let Some(fn) <- (ty.AsFuncType())) {
            let args = ArrayList<ArenaTypeRef>([fn.GetReturnType()])
            args.add(all: fn.GetParamTypes())
            return args
        }
        if (let Some(array) <- (ty.AsVArrayType())) {
            return ArrayList<ArenaTypeRef>(Int64(array.GetSize()), { _ => array.GetElementType() })
        }
        if (let Some(cls) <- (ty.AsClassType()) && cls.IsAutoEnvBase()) {
            let builder = GetCGContext().declarations
            let base = if (cls.IsAutoEnvInstBase()) { cls.GetSuperClassTy(builder: Some(builder)).getOrThrow() } else { cls }
            CJC_ASSERT(base.IsAutoEnvGenericBase())
            let signature = base.GetTypeArgs()
            let params = ArrayList<ArenaTypeRef>(signature.size - 1, { i => signature[i] })
            return ArrayList<ArenaTypeRef>([builder.GetFuncTy(params, signature[signature.size - 1])])
        }
        return ty.GetTypeArgs()
    }

    public func GetSuperTypeInfoFromTypeInfo(typeInfo: LLVMValueRef, name!: String = "ti.super"): LLVMValueRef {
        let typeInfoType = ArenaCGType.GetOrCreateTypeInfoType(GetLLVMContext())
        let typeInfoPtrType = ArenaCGType.GetOrCreateTypeInfoPtrType(GetLLVMContext())
        var typedTypeInfo = LLVMNullValue()
        try (typedTypeInfoName = InstructionName("")) {
            typedTypeInfo = unsafe { LLVMBuildBitCast(builder.raw, typeInfo, typeInfoPtrType, typedTypeInfoName.value) }
        }
        let superPtr = CreateStructGEP(typeInfoType, typedTypeInfo, UInt32(TypeInfoLayout.superTypeInfoIndex),
            name: name)
        var superTi = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            superTi = unsafe { LLVMBuildLoad2(builder.raw, typeInfoPtrType, superPtr, nameCString.value) }
        }
        LLVMSetInstructionMetadata(GetLLVMContext(), superTi, "invariant.load", GetCGContext().GetEmptyMDTuple())
        return superTi
    }

    public func GetTypeArgsFromTypeInfo(typeInfo: LLVMValueRef): LLVMValueRef {
        let typeInfoType = ArenaCGType.GetOrCreateTypeInfoType(GetLLVMContext())
        let typeInfoPtrType = ArenaCGType.GetOrCreateTypeInfoPtrType(GetLLVMContext())
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        var typedTypeInfo = LLVMNullValue()
        try (typedTypeInfoName = InstructionName("")) {
            typedTypeInfo = unsafe { LLVMBuildBitCast(builder.raw, typeInfo, typeInfoPtrType, typedTypeInfoName.value) }
        }
        let typeArgsPtr = CreateStructGEP(typeInfoType, typedTypeInfo, UInt32(TypeInfoLayout.typeArgsIndex), name: "ti.typeArgs")
        var typeArgsRaw = LLVMNullValue()
        try (typeArgsName = InstructionName("")) {
            typeArgsRaw = unsafe { LLVMBuildLoad2(builder.raw, i8PtrType, typeArgsPtr, typeArgsName.value) }
        }
        LLVMSetInstructionMetadata(GetLLVMContext(), typeArgsRaw, "invariant.load", GetCGContext().GetEmptyMDTuple())
        var typedTypeArgs = LLVMNullValue()
        try (typedTypeArgsName = InstructionName("")) {
            typedTypeArgs = unsafe {
                LLVMBuildBitCast(builder.raw, typeArgsRaw, unsafe { LLVMPointerType(typeInfoPtrType, 0u32) },
                    typedTypeArgsName.value)
            }
        }
        return typedTypeArgs
    }

    // Mirrors CodeGen/CJNative/CJNativeIRBuilder.cpp:1929-1939 IRBuilder2::GetTypeForTypeParameter.
    public func GetTypeForTypeParameter(typeInfo: LLVMValueRef): LLVMValueRef {
        let typeInfoType = ArenaCGType.GetOrCreateTypeInfoType(GetLLVMContext())
        let typeInfoPtrType = unsafe { LLVMPointerType(typeInfoType, 0u32) }
        let typedTypeInfo = CreateBitCast(typeInfo, typeInfoPtrType)
        let namePtr = CreateStructGEP(typeInfoType, typedTypeInfo, UInt32(TypeInfoLayout.typeInfoNameIndex))
        let nameType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        let typeInfoName = CreateLoad(nameType, namePtr, name: "ti.typeInfoName")
        LLVMSetInstructionMetadata(GetLLVMContext(), typeInfoName, "invariant.load", GetCGContext().GetEmptyMDTuple())
        return typeInfoName
    }

    public func GetTypeInfoFromTiArray(tiArray: LLVMValueRef, index: Int64, name!: String = ""): LLVMValueRef {
        let typeInfoPtrType = ArenaCGType.GetOrCreateTypeInfoPtrType(GetLLVMContext())
        let indices = ArrayList<LLVMValueRef>()
        indices.add(unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), UInt64(index), 0) })
        let typeInfoSlot = CreateInBoundsGEP(typeInfoPtrType, tiArray, indices)
        var typeInfo = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            typeInfo = unsafe { LLVMBuildLoad2(builder.raw, typeInfoPtrType, typeInfoSlot, nameCString.value) }
        }
        LLVMSetInstructionMetadata(GetLLVMContext(), typeInfo, "invariant.load", GetCGContext().GetEmptyMDTuple())
        return typeInfo
    }

    public func GetTypeInfoFromTypeInfoArgs(typeInfo: LLVMValueRef, index: Int64): LLVMValueRef {
        let typeInfoPtrType = ArenaCGType.GetOrCreateTypeInfoPtrType(GetLLVMContext())
        let typeArgs = GetTypeArgsFromTypeInfo(typeInfo)
        let indices = ArrayList<LLVMValueRef>()
        indices.add(unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), UInt64(index), 0) })
        let typeInfoSlot = CreateInBoundsGEP(typeInfoPtrType, typeArgs, indices, name: "ti.arg")
        var argTypeInfo = LLVMNullValue()
        try (nameCString = InstructionName("ti.arg")) {
            argTypeInfo = unsafe { LLVMBuildLoad2(builder.raw, typeInfoPtrType, typeInfoSlot, nameCString.value) }
        }
        LLVMSetInstructionMetadata(GetLLVMContext(), argTypeInfo, "invariant.load", GetCGContext().GetEmptyMDTuple())
        return argTypeInfo
    }

    public func GetTypeInfoFromObject(obj: LLVMValueRef): LLVMValueRef {
        let typeInfoPtrType = ArenaCGType.GetOrCreateTypeInfoPtrType(GetLLVMContext())
        let typeInfoSlotType = unsafe { LLVMPointerType(typeInfoPtrType, 1u32) }
        // C++: CJNativeIRBuilder.cpp:2190-2196 GetTypeInfoFromObject; peel the AS1 load base with
        // CJBarrierLowering.cpp:1217-1227 uncolorIfGCPtr before reading the object header.
        let typeInfoSlot = CreateBitCast(obj, typeInfoSlotType, name: "obj.ti.slot")
        var typeInfo = LLVMNullValue()
        try (nameCString = InstructionName("ti")) {
            typeInfo = unsafe { LLVMBuildLoad2(builder.raw, typeInfoPtrType, typeInfoSlot, nameCString.value) }
        }
        LLVMSetInstructionMetadata(GetLLVMContext(), typeInfo, "invariant.load", GetCGContext().GetEmptyMDTuple())
        return typeInfo
    }

    public func CallIntrinsicGetTypeInfo(args: ArrayList<LLVMValueRef>): LLVMValueRef {
        let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let i8PtrType = unsafe { LLVMPointerType(i8Type, 0u32) }
        let i8PtrPtrType = unsafe { LLVMPointerType(i8PtrType, 0u32) }
        let fixedArgs = ArrayList<LLVMValueRef>()
        fixedArgs.add(CreateBitCast(args[0], i8PtrType, name: "ti.template.raw"))
        fixedArgs.add(args[1])
        fixedArgs.add(CreateBitCast(args[2], i8PtrPtrType, name: "ti.args.i8"))
        return CreateIntrinsicCallNoInvoke(GET_TYPE_INFO_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(), fixedArgs, name: "ti")
    }

    public func CreateTypeInfoArray(typeArgs: ArrayList<ArenaTypeRef>): LLVMValueRef {
        let typeInfoProviders = if (let Some(currentFunction) <- cgFunction) {
            currentFunction.genericParamsMap
        } else {
            HashMap<ChirTypeId, (IRBuilder2) -> LLVMValueRef>()
        }
        return CreateTypeInfoArray(typeArgs, typeInfoProviders)
    }

    public func CreateTypeInfoArray(typeArgs: ArrayList<ArenaTypeRef>,
        typeInfoProviders: HashMap<ChirTypeId, (IRBuilder2) -> LLVMValueRef>, canChangeBB!: Bool = true): LLVMValueRef {
        let typeInfoPtrType = ArenaCGType.GetOrCreateTypeInfoPtrType(GetLLVMContext())
        let arrayType = unsafe { LLVMArrayType(typeInfoPtrType, UInt32(typeArgs.size)) }
        let slot = CreateEntryAlloca(arrayType, name: "ti.args")
        let storeInst = CreateStore(unsafe { LLVMConstNull(arrayType) }, slot)
        let typeInfoElements = ArrayList<LLVMValueRef>()
        var hasStaticTypeInfo = false
        let i32Type = unsafe { LLVMInt32TypeInContext(GetLLVMContext().raw) }
        var idx: Int64 = 0
        while (idx < typeArgs.size) {
            let argTy = typeArgs[idx].StripAllRefs()
            let argCGType = cgMod.GetArenaCGType(argTy)
            if (argCGType.IsDynamicGI()) {
                typeInfoElements.add(unsafe { LLVMConstNull(typeInfoPtrType) })
                let rawTypeInfo = CreateTypeInfo(argTy, typeInfoProviders, canChangeBB: canChangeBB)
                let argTypeInfo = CreateBitCast(rawTypeInfo, typeInfoPtrType, name: "ti.arg.cast")
                let indices = ArrayList<LLVMValueRef>()
                indices.add(unsafe { LLVMConstInt(i32Type, 0u64, 0) })
                indices.add(unsafe { LLVMConstInt(i32Type, UInt64(idx), 0) })
                let argSlot = CreateInBoundsGEP(arrayType, slot, indices, name: "ti.arg")
                CreateStore(argTypeInfo, argSlot)
            } else {
                typeInfoElements.add(unsafe {
                    LLVMConstBitCast(argCGType.GetTypeInfo(), typeInfoPtrType)
                })
                hasStaticTypeInfo = true
            }
            idx++
        }
        if (!hasStaticTypeInfo) {
            unsafe { LLVMInstructionEraseFromParent(storeInst) }
        } else {
            unsafe { LLVMSetOperand(storeInst, 0u32, TypeInfoConstArray(typeInfoPtrType, typeInfoElements)) }
        }
        return slot
    }

    public func CreateTypeInfoIsReferenceCall(chirTy: ArenaTypeRef): LLVMValueRef {
        let baseTy = chirTy.StripAllRefs()
        if (!baseTy.IsGeneric()) {
            return if (cgMod.GetArenaCGType(baseTy).IsReference()) { GetTrue() } else { GetFalse() }
        }
        let typeInfoValue = CreateTypeInfo(baseTy)
        return CreateTypeInfoIsReferenceCall(typeInfoValue)
    }

    public func CreateTypeInfoIsReferenceCall(typeInfoValue: LLVMValueRef): LLVMValueRef {
        let functionType = GetIntrinsicFunctionType(IS_REFERENCE_INTRINSIC_NAME)
        let parameterType = GetLLVMFunctionParamType(functionType, 0u32).getOrThrow()
        let args = ArrayList<LLVMValueRef>()
        args.add(CreateBitCast(typeInfoValue, parameterType, name: "isref.ti"))
        return CreateIntrinsicCallNoInvoke(IS_REFERENCE_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(), args, name: "isref")
    }
}

/**
 * Runtime TypeInfo of RawArray<T>, VArray<T, $N>, and CPointer<T> stores the element TypeInfo*
 * in superTypeInfoIndex (TI_OFF_SUPER) rather than typeArgsIndex (which is NULL for RawArray/VArray
 * and dynamically instantiated CPointer).
 */
internal func UsesSuperTypeInfoAsElementArg(ty: ArenaTypeRef): Bool {
    let derefType = DeRef(ty)
    return derefType.IsRawArray() || derefType.IsVArray() || derefType.IsCPointer()
}

/**
 * Runtime TypeInfo of a function type stores [return type, parameter types...], while CHIR stores
 * [parameter types..., return type]. The last CHIR argument therefore maps to runtime slot 0.
 */
func GetRuntimeFuncTypeArgIndex(chirArgIdx: Int64, chirArgNum: Int64): Int64 {
    CJC_ASSERT(chirArgIdx >= 0 && chirArgIdx < chirArgNum)
    return if (chirArgIdx + 1 == chirArgNum) { 0 } else { chirArgIdx + 1 }
}

/**
 * Load the runtime TypeInfo of the `chirArgIdx`-th CHIR type argument of `parentType` from its
 * runtime `typeArgs` array (`TypeInfo**`).
 *
 * A closure class TypeInfo only records the function TypeInfo at typeArgs[0], so the CHIR arguments
 * of a closure type are stored one level deeper, in the type args of that function TypeInfo.
 */
internal func LoadRuntimeTypeArgFromTiArray(irBuilder: IRBuilder2, parentType: ArenaTypeRef,
    typeArgs: LLVMValueRef, chirArgIdx: Int64, prefix!: String = "ti"): LLVMValueRef {
    let derefType = DeRef(parentType)
    let argNum = derefType.GetTypeArgs().size
    CJC_ASSERT(chirArgIdx >= 0 && chirArgIdx < argNum)
    if (derefType.IsAutoEnvGenericBase()) {
        let funcTi = irBuilder.GetTypeInfoFromTiArray(typeArgs, 0, name: prefix + "_fnTi")
        let funcTypeArgs = irBuilder.GetTypeArgsFromTypeInfo(funcTi)
        return irBuilder.GetTypeInfoFromTiArray(funcTypeArgs, GetRuntimeFuncTypeArgIndex(chirArgIdx, argNum),
            name: prefix + "_ti")
    }
    if (derefType.IsFunc()) {
        return irBuilder.GetTypeInfoFromTiArray(typeArgs, GetRuntimeFuncTypeArgIndex(chirArgIdx, argNum),
            name: prefix + "_ti")
    }
    return irBuilder.GetTypeInfoFromTiArray(typeArgs, chirArgIdx, name: prefix + "_ti")
}

/**
 * Load the runtime TypeInfo of the `chirArgIdx`-th CHIR type argument of `parentType` from its
 * runtime `TypeInfo*`.
 *
 * Handles RawArray/VArray/CPointer (element TypeInfo* in superTypeInfoIndex), closure classes
 * (function TypeInfo at typeArgs[0] with reordered signature), CFunc (reordered signature), and
 * ordinary generic/tuple types (direct typeArgs[chirArgIdx]).
 */
internal func LoadRuntimeTypeArgFromTypeInfo(irBuilder: IRBuilder2, parentType: ArenaTypeRef,
    parentTypeInfo: LLVMValueRef, chirArgIdx: Int64, prefix!: String = "ti"): LLVMValueRef {
    let derefType = DeRef(parentType)
    let argNum = derefType.GetTypeArgs().size
    CJC_ASSERT(chirArgIdx >= 0 && chirArgIdx < argNum)
    if (UsesSuperTypeInfoAsElementArg(derefType)) {
        CJC_ASSERT(chirArgIdx == 0)
        return irBuilder.GetSuperTypeInfoFromTypeInfo(parentTypeInfo, name: prefix + "_elem")
    }
    let typeArgs = irBuilder.GetTypeArgsFromTypeInfo(parentTypeInfo)
    return LoadRuntimeTypeArgFromTiArray(irBuilder, derefType, typeArgs, chirArgIdx, prefix: prefix)
}
