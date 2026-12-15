package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::basic.Linkage as BasicLinkage
import cjcj::option.{ArchType, MockMode, OutputMode}

private func IsClosureAdapterSlowWrapper(chirFunc: ArenaFunction): Bool {
    if (!chirFunc.TestAttr(Attribute.COMPILER_ADD)) { return false }
    let name = chirFunc.GetIdentifierWithoutPrefix()
    return name.startsWith("_CC$Cw$") && name.endsWith("$w")
}

private func IsClosureAdapterFactory(cgMod: CGModule, chirFunc: ArenaFunction, cgFunc: CGFunction): Bool {
    if (!chirFunc.TestAttr(Attribute.COMPILER_ADD)) { return false }
    let name = chirFunc.GetIdentifierWithoutPrefix()
    if (!name.startsWith("_CC$Cw$") || !name.endsWith("$a")) { return false }
    if (cgMod.GetCodeGenParamCount(chirFunc) != 1) { return false }
    if (cgFunc.IsSRet()) { return false }
    let retTy = chirFunc.GetReturnType() ?? return false
    return retTy.IsRef() && IsAutoEnvInstBaseType(retTy)
}

private func EmitClosureAdapterFactoryFastPath(cgMod: CGModule, chirFunc: ArenaFunction,
    body: ArenaEmitState, cgFunc: CGFunction): Unit {
    let rawFunction = cgFunc.GetRawFunction()
    let param = cgMod.GetCodeGenParameter(chirFunc, 0)
    let inputVal = cgMod.GetMappedCGValue(param).GetRawValue()
    let wantedBaseTy = DeRef(chirFunc.GetReturnType().getOrThrow())
    try (builder = IRBuilder2(cgMod)) {
        builder.SetInsertCGFunction(cgFunc)
        let fastEntryBB = builder.CreateBasicBlockAtEnd(rawFunction, "adapt.entry")
        let checkTiBB = builder.CreateBasicBlockAtEnd(rawFunction, "adapt.check.ti")
        let checkSlotBB = builder.CreateBasicBlockAtEnd(rawFunction, "adapt.check.slot")
        let fastRetBB = builder.CreateBasicBlockAtEnd(rawFunction, "adapt.fast")
        let slowBB = cgMod.CreateOrGetMappedBB(builder, rawFunction, body.Root().entry)

        let llvmCtx = cgMod.GetLLVMContext()
        let refType = ArenaCGType.GetRefType(llvmCtx)
        let i8Type = unsafe { LLVMInt8TypeInContext(llvmCtx.raw) }
        let i8PtrType = unsafe { LLVMPointerType(i8Type, 0u32) }
        let i8PtrSlotType = unsafe { LLVMPointerType(i8PtrType, 1u32) }
        let typeInfoType = ArenaCGType.GetOrCreateTypeInfoType(llvmCtx)
        let typeInfoPtrType = ArenaCGType.GetOrCreateTypeInfoPtrType(llvmCtx)

        builder.SetInsertPoint(fastEntryBB)
        let isNull = builder.CreateICmp(LLVMIntPredicate.EQ, inputVal, unsafe { LLVMConstNull(refType) },
            name: "adapt.isnull")
        let nullBr = builder.CreateCondBr(isNull, slowBB, checkTiBB)
        builder.AttachColdBranchWeights(nullBr, true)

        builder.SetInsertPoint(checkTiBB)
        let objTi = builder.GetTypeInfoFromObject(inputVal)
        let superTiSlot = builder.CreateStructGEP(typeInfoType, objTi, UInt32(TypeInfoLayout.superTypeInfoIndex),
            name: "adapt.super.slot")
        let superTi = builder.CreateLoad(typeInfoPtrType, superTiSlot, name: "adapt.super.ti")
        LLVMSetInstructionMetadata(llvmCtx, superTi, "invariant.load", cgMod.GetCGContext().GetEmptyMDTuple())
        let expectedTiRaw = builder.CreateTypeInfo(wantedBaseTy)
        let expectedTi = builder.CreateBitCast(expectedTiRaw, typeInfoPtrType, name: "adapt.expected.ti")
        let tiMatch = builder.CreateICmp(LLVMIntPredicate.EQ, superTi, expectedTi, name: "adapt.ti.match")
        let tiBr = builder.CreateCondBr(tiMatch, checkSlotBB, slowBB)
        builder.AttachColdBranchWeights(tiBr, false)

        builder.SetInsertPoint(checkSlotBB)
        let payload = builder.GetPayloadFromObject(inputVal)
        let typedPayload = builder.CreateBitCast(payload, i8PtrSlotType, name: "adapt.payload")
        let slot1Idx = ArrayList<LLVMValueRef>([unsafe { LLVMConstInt(LLVMInt32TypeInContext(llvmCtx.raw), 1u64, 0) }])
        let slot1Ptr = builder.CreateRawGEP(i8PtrType, typedPayload, slot1Idx, name: "adapt.slot1.ptr")
        let slot1 = builder.CreateLoad(i8PtrType, slot1Ptr, name: "adapt.slot1")
        LLVMSetInstructionMetadata(llvmCtx, slot1, "invariant.load", cgMod.GetCGContext().GetEmptyMDTuple())
        let hasInst = builder.CreateICmp(LLVMIntPredicate.NE, slot1, unsafe { LLVMConstNull(i8PtrType) },
            name: "adapt.has.inst")
        let slotBr = builder.CreateCondBr(hasInst, fastRetBB, slowBB)
        builder.AttachColdBranchWeights(slotBr, false)

        builder.SetInsertPoint(fastRetBB)
        builder.CreateRet(inputVal)
    }
    AddFnAttr(rawFunction, "inlinehint")
}

private class FunctionGeneratorImpl {
    private let cgMod: CGModule
    private let chirFunc: ArenaFunction
    private var cgFunction: Option<CGFunction> = None

    public init(cgMod: CGModule, chirFunc: ArenaFunction) {
        this.cgMod = cgMod
        this.chirFunc = chirFunc
    }

    func EmitIR(arena: Option<ArenaEmitState>): Unit {
        let cgFunc = cgMod.GetOrInsertCGFunction(chirFunc)
        cgFunction = cgFunc
        let rawFunction = cgFunc.GetRawFunction()
        let options = cgMod.GetCGContext().GetCompileOptions()
        let isMockMode = options.mock == MockMode.ON || options.enableCompileTest
        let shouldGenDebugInfo = isMockMode || arena.isSome()
        if (shouldGenDebugInfo) {
            if (let Some(diBuilder) <- cgMod.GetDIBuilder()) {
                diBuilder.SetSubprogram(chirFunc, rawFunction, isDefinition: arena.isSome() ||
                    unsafe { LLVMIsDeclaration(rawFunction) } == 0)
            }
        }
        if (let Some(body) <- arena) {
            cgMod.MapFunctionParameters(chirFunc, cgFunc)
            if (!ShouldReturnVoid(chirFunc)) {
                SetSRetNoAlias(rawFunction)
            }
            if (body.Root().entry != ARENA_INVALID_ID) {
                if (options.target.arch == ArchType.WASM32 && options.outputMode == OutputMode.SHARED_LIB &&
                    chirFunc.IsCFunc() && chirFunc.GetLinkTypeInfo() == BasicLinkage.EXTERNAL &&
                    !chirFunc.TestAttr(Attribute.FOREIGN) && !chirFunc.TestAttr(Attribute.PRIVATE) &&
                    !chirFunc.TestAttr(Attribute.IMPORTED) && !chirFunc.IsLambda()) {
                    let name = GetCodeGenGlobalName(chirFunc)
                    // The C entry has the source name. Wrappers for private and
                    // foreign functions carry a package-qualified name.
                    if (name == chirFunc.GetSrcCodeIdentifier() && !name.contains(":")) {
                        AddFnStringAttr(rawFunction, "wasm-export-name", attrValue: name)
                    }
                }
                if (IsClosureAdapterSlowWrapper(chirFunc)) {
                    AddFnAttr(rawFunction, "cold")
                } else if (IsClosureAdapterFactory(cgMod, chirFunc, cgFunc)) {
                    EmitClosureAdapterFactoryFastPath(cgMod, chirFunc, body, cgFunc)
                }
                EmitArenaBasicBlocks(cgMod, body, cgFunc)
                EmitCjStringInitializationCalls(cgMod, chirFunc)
                let _ = OutlineColdRaiseBlocks(cgMod, rawFunction)
            }
            if (!unsafe { LLVMGetSubprogram(rawFunction) }.isNull()) {
                cgMod.GetCGContext().debugValue = LLVMNullValue()
                if (let Some(diBuilder) <- cgMod.GetDIBuilder()) {
                    diBuilder.FinalizeSubProgram(rawFunction)
                }
            }
        }
        if ((options.enableTimer || options.enableMemoryCollect)) {
            if (let Some(genericDecl) <- chirFunc.GetGenericDecl()) {
                if (genericDecl.TestAttr(Attribute.IMPORTED)) {
                    AddFnAttr(rawFunction, GENERIC_DECL_IN_IMPORTED_PKG_ATTR)
                } else {
                    AddFnAttr(rawFunction, GENERIC_DECL_IN_CURRENT_PKG_ATTR)
                }
            }
        }
        if (chirFunc.IsLambda()) {
            AddFnAttr(rawFunction, FUNC_USED_BY_CLOSURE)
        }
    }

    public func GetCGFunction(): Option<CGFunction> {
        return cgFunction
    }
}

public func EmitFunctionIR(cgMod: CGModule, chirFunc: ArenaFunction, arenaOwner!: Bool = true): Option<CGFunction> {
    let generator = FunctionGeneratorImpl(cgMod, chirFunc)
    let context = cgMod.GetCGContext().GetCGPkgContext()
    if (let Some(reader) <- cgMod.GetFrozenBody(chirFunc)) {
        let symbols = context.arenaDeclarations
        let id = reader.FunctionId()
        try {
            cgMod.WithArenaBody(chirFunc, reader, { body => generator.EmitIR(Some(body)) })
            if (arenaOwner) { context.RecordArenaEmission() }
        } finally {
            if (arenaOwner) { symbols.pkg.DetachBody(id) }
            else { cgMod.ReleaseBorrowedArenaBody(id) }
        }
    } else {
        generator.EmitIR(None)
    }
    return generator.GetCGFunction()
}
