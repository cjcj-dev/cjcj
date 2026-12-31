package cjcj::codegen

import cjcj::chir.*
import std.collection.*

// Name of the internal 1-byte .bss guard emitted next to zero-sized globals (upstream !2302).
private let ZERO_SIZE_GV_GUARD = ".cjzsguard"

private class GlobalVariableGeneratorImpl {
    private let cgMod: CGModule
    private let chirGVs: ArrayList<ArenaGlobal>
    private let splitNum: Int64

    public init(cgMod: CGModule, chirGVs: ArrayList<ArenaGlobal>, splitNum: Int64) {
        this.cgMod = cgMod
        this.chirGVs = chirGVs
        this.splitNum = splitNum
    }

    public func EmitIR(): Unit {
        let quickGVs = HashSet<ArenaGlobal>()
        for (chirGV in chirGVs) {
            quickGVs.add(chirGV)
        }
        var needZeroSizeGuard = false
        for (chirGV in cgMod.GetCGContext().GetDeclarations().GetGlobalVarsWithInit()) {
            let globalValue = cgMod.GetOrInsertGlobalVariable(chirGV)
            let rawGlobal = globalValue.GetRawValue()
            cgMod.GetDIBuilder().getOrThrow().CreateGlobalVar(chirGV)
            if (!quickGVs.contains(chirGV)) {
                continue
            }
            // The global handle is a pointer. Its alignment alone is insufficient
            // for wider storage such as an i64 on ARM32 or wasm32.
            let storageType = unsafe { LLVMGlobalGetValueType(rawGlobal) }
            var preferredAlignment = max(cgMod.GetPrefTypeAlignment(unsafe { LLVMTypeOf(rawGlobal) }),
                cgMod.GetABITypeAlignment(storageType))
            if (let Some(chirTy) <- chirGV.GetType()) {
                if (let Some(typeAlignment) <- cgMod.GetArenaCGType(chirTy).GetAlign()) {
                    if (UInt32(typeAlignment) > preferredAlignment) { preferredAlignment = UInt32(typeAlignment) }
                }
            }
            if (let Some(typeAlignment) <- cgMod.GetCGContext().GetLLVMTypeAlignment(storageType)) {
                if (typeAlignment > preferredAlignment) { preferredAlignment = typeAlignment }
            }
            if (preferredAlignment != 0u32) {
                unsafe { LLVMSetAlignment(rawGlobal, preferredAlignment) }
            }
            if (let Some(initializer) <- chirGV.GetInitializer()) {
                try (builder = IRBuilder2(cgMod)) {
                    let ty = chirGV.decls.TypeAt(initializer.typeId)
                    let literalValue = builder.CreateLiteralValue(initializer, ty)
                    if (ty.IsString()) {
                        unsafe { LLVMSetInitializer(rawGlobal, LLVMConstNull(cgMod.GetCGContext().GetCjStringType())) }
                        cgMod.GetCGContext().AddCJString(
                            LLVMCStringToString(unsafe { LLVMGetValueName(rawGlobal) }) ?? "", chirGV.decls.Name(UInt32(initializer.bits)))
                    } else {
                        unsafe { LLVMSetInitializer(rawGlobal, literalValue) }
                    }
                }
                if (chirGV.TestAttr(Attribute.READONLY) && !chirGV.decls.TypeAt(initializer.typeId).IsString()) {
                    unsafe {
                        LLVMSetGlobalConstant(rawGlobal, 1)
                    }
                }
            } else if (chirGV.GetInitFunc().isSome()) {
                unsafe { LLVMSetInitializer(rawGlobal, LLVMConstNull(LLVMGlobalGetValueType(rawGlobal))) }
            }
            if (!cgMod.GetCGContext().GetCompileOptions().freestanding &&
                chirGV.GetParentCustomTypeDef().isNone()) {
                if (let Some(chirTy) <- chirGV.GetType()) {
                    let metadata = LLVMCreateMDTupleFromString(cgMod.GetLLVMContext(), MangleArenaType(chirTy))
                    LLVMSetGlobalMetadata(cgMod.GetLLVMContext(), rawGlobal, GC_GLOBAL_VAR_TYPE, metadata)
                }
            }
            // Latch: once this module holds a zero-sized zero-initialized (.bss) global,
            // the module gets one guard byte (EmitGlobalVariableIR.cpp, upstream !2302).
            if (!needZeroSizeGuard && unsafe { LLVMIsGlobalConstant(rawGlobal) } == 0) {
                let initValue = unsafe { LLVMGetInitializer(rawGlobal) }
                if (!initValue.isNull() && unsafe { LLVMIsNull(initValue) } != 0) {
                    needZeroSizeGuard = cgMod.GetTypeSize(unsafe { LLVMGlobalGetValueType(rawGlobal) }) == 0u64
                }
            }
        }
        if (splitNum > 1 && needZeroSizeGuard) {
            AppendZeroSizeGVGuard(cgMod)
        }
    }
}

// A zero-sized global (e.g. a Unit-typed one) occupies no storage. If it is the last .bss
// fragment after linking, its address equals the end of the output section, so no section
// covers it and a debugger cannot apply the per-section PIE bias to its DW_OP_addr
// ("read memory failed"). One internal 1-byte .bss guard per module, kept alive through
// llvm.used, moves the section end past it.
private func AppendZeroSizeGVGuard(cgMod: CGModule): Unit {
    if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
        try (guardName = unsafe { LibC.mallocCString(ZERO_SIZE_GV_GUARD) }.asResource()) {
            let guardType = unsafe { LLVMInt8TypeInContext(cgMod.GetLLVMContext().raw) }
            var guardGlobal = unsafe { LLVMGetNamedGlobal(moduleHandle.raw, guardName.value) }
            if (guardGlobal.isNull()) {
                guardGlobal = unsafe { LLVMAddGlobal(moduleHandle.raw, guardType, guardName.value) }
            }
            unsafe {
                LLVMSetLinkage(guardGlobal, LLVMLinkageValue(LLVMLinkage.Internal))
                LLVMSetAlignment(guardGlobal, 1u32)
                LLVMSetInitializer(guardGlobal, LLVMConstNull(guardType))
            }
            cgMod.GetCGContext().AddLLVMUsedVars(ZERO_SIZE_GV_GUARD)
        }
    }
}


public func EmitGlobalVariableIR(cgMod: CGModule, chirGVs: ArrayList<ArenaGlobal>, splitNum: Int64): Unit {
    let generator = GlobalVariableGeneratorImpl(cgMod, chirGVs, splitNum)
    generator.EmitIR()
}
