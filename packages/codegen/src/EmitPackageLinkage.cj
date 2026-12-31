package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::option.{OSType, StableHashString, TripleInfo}

// A linkonce_odr owner with no local uses can disappear during per-module optimization.
// Inspect the final LLVM linkage: some definitions (e.g. type info) have no CHIR linkage metadata.
private func RetainCrossModuleODROwner(value: LLVMValueRef, pkgCtx: CGPkgContext,
    moduleHandle: LLVMModuleHandle): Unit {
    if (pkgCtx.IsCGParallelEnabled() &&
        unsafe { LLVMGetLinkage(value) } == LLVMLinkageValue(LLVMLinkage.LinkOnceODR) &&
        unsafe { LLVMIsDeclaration(value) } == 0 &&
        let Some(name) <- LLVMCStringToString(unsafe { LLVMGetValueName(value) }) &&
        pkgCtx.IsCrossModuleReferenced(name)) {
        unsafe { LLVMSetLinkage(value, LLVMLinkageValue(LLVMLinkage.WeakODR)) }
        if (pkgCtx.GetGlobalOptions().target.os == OSType.WINDOWS) {
            AttachComdatIfSupported(value, name, moduleHandle, pkgCtx.GetGlobalOptions().target)
        }
    }
}

func AttachComdatIfSupported(value: LLVMValueRef, name: String, moduleHandle: LLVMModuleHandle,
    target: TripleInfo): Unit {
    if (target.os != OSType.LINUX && target.os != OSType.WINDOWS) {
        return
    }
    if (name.isEmpty()) { return }
    try (cname = unsafe { LibC.mallocCString(name) }.asResource()) {
        unsafe {
            LLVMSetComdat(value, LLVMGetOrInsertComdat(moduleHandle.raw, cname.value))
        }
    }
}

private func LookupCHIRGlobalForDeduplication(name: String, pkgCtx: CGPkgContext): Option<ArenaSymbol> {
    if (name.isEmpty()) { return None }
    let lookupName = if (name.endsWith(POSTFIX_WITHOUT_TI)) {
        name[0..name.size - POSTFIX_WITHOUT_TI.size]
    } else {
        name
    }
    return pkgCtx.FindCHIRGlobalValue(lookupName)
}

private func IsHiddenInternalODRHelper(name: String, pkgCtx: CGPkgContext): Bool {
    // Cross-package inlining can reference user-defined internal ODR symbols across DSOs.
    if (let Some(chirVal) <- LookupCHIRGlobalForDeduplication(name, pkgCtx)) {
        return chirVal.TestAttr(Attribute.INTERNAL) && chirVal.TestAttr(Attribute.COMPILER_ADD)
    }
    return false
}

private func NeedsCrossPackageDeduplication(name: String, pkgCtx: CGPkgContext): Bool {
    if (name.isEmpty()) { return false }
    // Package-init once flags are unqualified; pinned to mainModule, guarded here as defense-in-depth.
    if (name == GV_PKG_INIT_ONCE_FLAG || name == HAS_INVOKED_PKG_INIT_LITERAL) { return true }
    let currentPkg = pkgCtx.GetCurrentPkgName()
    if (let Some(chirVal) <- LookupCHIRGlobalForDeduplication(name, pkgCtx)) {
        if (chirVal.TestAttr(Attribute.GENERIC_INSTANTIATED) || chirVal.GetPackageName() != currentPkg) {
            return true
        }
        return false
    }
    return false
}

// Keep all partitions of a split package linked as one archive extraction unit so static
// libraries (`libpkg.a`) without `ld -r` pull in every partition's extensions, reflection
// metadata, and static generic TypeInfos whenever any partition is referenced.
func EmitPartitionArchiveAnchor(cgMod: CGModule): Unit {
    let total = cgMod.GetCGContext().GetCGPkgContext().GetCGModules().size
    if (total <= 1) { return }
    let moduleHandle = cgMod.GetLLVMModule() ?? return
    let sub = cgMod.GetCGContext().GetSubCHIRPackage()
    let idx = sub.subCHIRPackageIdx
    if (idx < 0 || idx >= total) { return }
    let nextIdx = (idx + 1) % total
    let pkgHash = StableHashString(cgMod.GetCGContext().GetCurrentPkgName())
    // Leading '.' keeps the anchor out of MinGW/COFF `--export-all-symbols` tables (lld/COFF/MinGW.cpp:71).
    let myAnchorName = ".cj.part." + pkgHash + "." + idx.toString()
    let nextAnchorName = ".cj.part." + pkgHash + "." + nextIdx.toString()
    let linkGlobalName = ".cj.part.link." + pkgHash + "." + idx.toString()
    let ctx = cgMod.GetLLVMContext().raw
    let i8Ty = unsafe { LLVMInt8TypeInContext(ctx) }
    let i8PtrTy = unsafe { LLVMPointerType(i8Ty, 0u32) }
    let myAnchor = GetOrInsertLLVMGlobal(moduleHandle, myAnchorName, i8Ty)
    unsafe {
        LLVMSetInitializer(myAnchor, LLVMConstInt(i8Ty, 0u64, 0))
        LLVMSetGlobalConstant(myAnchor, 1)
        LLVMSetLinkage(myAnchor, LLVMLinkageValue(LLVMLinkage.External))
        LLVMSetVisibility(myAnchor, 1) // LLVMHiddenVisibility
        LLVMSetDLLStorageClass(myAnchor, 0) // LLVMDefaultStorageClass
    }
    let nextAnchor = GetOrInsertLLVMGlobal(moduleHandle, nextAnchorName, i8Ty)
    unsafe {
        LLVMSetGlobalConstant(nextAnchor, 1)
        LLVMSetVisibility(nextAnchor, 1) // LLVMHiddenVisibility
        LLVMSetDLLStorageClass(nextAnchor, 0) // LLVMDefaultStorageClass
    }
    let linkGlobal = GetOrInsertLLVMGlobal(moduleHandle, linkGlobalName, i8PtrTy)
    unsafe {
        LLVMSetInitializer(linkGlobal, nextAnchor)
        LLVMSetGlobalConstant(linkGlobal, 1)
        LLVMSetLinkage(linkGlobal, LLVMLinkageValue(LLVMLinkage.Private))
    }
    cgMod.GetCGContext().AddLLVMUsedVars(myAnchorName)
    cgMod.GetCGContext().AddLLVMUsedVars(linkGlobalName)
}

func SetSymbolLinkageType(cgMod: CGModule): ArrayList<String> {
    let names = ArrayList<String>()
    let moduleHandle = cgMod.GetLLVMModule() ?? return names
    let pkgCtx = cgMod.GetCGContext().GetCGPkgContext()
    let context = cgMod.GetLLVMContext()
    let kind = LLVMGetMDKindID(context, "LinkageType")
    // LLVM uniques the LinkageType tuples in this context. Decode each distinct
    // tuple once, including its string operand, while the module is alive.
    let decoded = HashMap<UIntNative, LLVMLinkage>()
    try (count = LibC.malloc<UIntNative>().asResource()) {
        let visit = { value: LLVMValueRef =>
            if (let Some(linkage) <- ReadSymbolLinkage(value, context, kind, count.value, decoded)) {
                unsafe { LLVMGlobalEraseMetadata(value, kind) }
                if (unsafe { LLVMIsDeclaration(value) } == 0) {
                    ApplySymbolLinkage(value, linkage, pkgCtx, moduleHandle, names)
                }
            } else if (unsafe { LLVMIsDeclaration(value) } == 0) {
                // Single-partition (`--apc=1`, `markByMD = false`) definitions carry their
                // LLVM linkage directly without LinkageType metadata; still attach ELF/COFF
                // COMDAT and hide synthesized internal ODR helpers.
                let currentLinkage = unsafe { LLVMGetLinkage(value) }
                let isODR = currentLinkage == LLVMLinkageValue(LLVMLinkage.WeakODR) ||
                    currentLinkage == LLVMLinkageValue(LLVMLinkage.LinkOnceAny) ||
                    currentLinkage == LLVMLinkageValue(LLVMLinkage.LinkOnceODR)
                if (isODR) {
                    let name = LLVMCStringToString(unsafe { LLVMGetValueName(value) }) ?? ""
                    AttachComdatIfSupported(value, name, moduleHandle, pkgCtx.GetGlobalOptions().target)
                    if (IsHiddenInternalODRHelper(name, pkgCtx)) {
                        names.add(name)
                        unsafe {
                            LLVMSetVisibility(value, 1) // LLVMHiddenVisibility
                            LLVMSetDLLStorageClass(value, 0) // LLVMDefaultStorageClass
                        }
                    }
                }
            }
            // Some ODR definitions have no LinkageType annotation.
            RetainCrossModuleODROwner(value, pkgCtx, moduleHandle)
        }
        var global = unsafe { LLVMGetFirstGlobal(moduleHandle.raw) }
        while (!global.isNull()) {
            visit(global)
            global = unsafe { LLVMGetNextGlobal(global) }
        }
        var fn = unsafe { LLVMGetFirstFunction(moduleHandle.raw) }
        while (!fn.isNull()) {
            visit(fn)
            fn = unsafe { LLVMGetNextFunction(fn) }
        }
    }
    return names
}

private func ReadSymbolLinkage(value: LLVMValueRef, context: LLVMContextHandle, kind: UInt32,
    count: CPointer<UIntNative>, decoded: HashMap<UIntNative, LLVMLinkage>): Option<LLVMLinkage> {
    let entries = unsafe { LLVMGlobalCopyAllMetadata(value, count) }
    if (entries.isNull()) { return None }
    try {
        for (i in 0u32..UInt32(unsafe { count.read() })) {
            if (unsafe { LLVMValueMetadataEntriesGetKind(entries, i) } != kind) { continue }
            let md = unsafe { LLVMValueMetadataEntriesGetMetadata(entries, i) }
            let key = md.toUIntNative()
            if (let Some(linkage) <- decoded.get(key)) { return linkage }
            let linkage = DecodeSymbolLinkage(context, md)
            decoded[key] = linkage
            return linkage
        }
        return None
    } finally {
        unsafe { LLVMDisposeValueMetadataEntries(entries) }
    }
}

private func DecodeSymbolLinkage(context: LLVMContextHandle, md: LLVMMetadataRef): LLVMLinkage {
    let operands = LLVMGetMDNodeOperands(LLVMMetadataToValue(context, md))
    if (operands.isEmpty()) { throw IllegalArgumentException("unexpected LinkageType metadata") }
    let name = LLVMGetMDStringValue(operands[0]) ?? throw IllegalArgumentException("unexpected LinkageType metadata")
    return match (name) {
        case "AvailableExternallyLinkage" => LLVMLinkage.AvailableExternally
        case "WeakODRLinkage" => LLVMLinkage.WeakODR
        case "LinkOnceAnyLinkage" => LLVMLinkage.LinkOnceAny
        case "LinkOnceODRLinkage" => LLVMLinkage.LinkOnceODR
        case "InternalLinkage" => LLVMLinkage.Internal
        case "PrivateLinkage" => LLVMLinkage.Private
        case "ExternalLinkage" => LLVMLinkage.External
        case "WeakAnyLinkage" => LLVMLinkage.WeakAny
        case "AppendingLinkage" => LLVMLinkage.Appending
        case "ExternalWeakLinkage" => LLVMLinkage.ExternalWeak
        case "CommonLinkage" => LLVMLinkage.Common
        case _ => throw IllegalArgumentException("unexpected LinkageType metadata: " + name)
    }
}

private func ApplySymbolLinkage(value: LLVMValueRef, linkage: LLVMLinkage, pkgCtx: CGPkgContext,
    moduleHandle: LLVMModuleHandle, names: ArrayList<String>): Unit {
    match (linkage) {
        case AvailableExternally =>
            unsafe { LLVMSetLinkage(value, LLVMLinkageValue(linkage)) }
        case WeakODR | LinkOnceAny | LinkOnceODR =>
            let name = LLVMCStringToString(unsafe { LLVMGetValueName(value) }) ?? ""
            let isLinkOnceODR = match (linkage) {
                case LinkOnceODR => true
                case _ => false
            }
            let effectiveLinkage = if (isLinkOnceODR &&
                pkgCtx.IsCGParallelEnabled() && pkgCtx.IsCrossModuleReferenced(name)) {
                LLVMLinkage.WeakODR
            } else {
                linkage
            }
            unsafe { LLVMSetLinkage(value, LLVMLinkageValue(effectiveLinkage)) }
            AttachComdatIfSupported(value, name, moduleHandle, pkgCtx.GetGlobalOptions().target)
            if (IsHiddenInternalODRHelper(name, pkgCtx)) {
                names.add(name)
                unsafe {
                    LLVMSetVisibility(value, 1) // LLVMHiddenVisibility
                    LLVMSetDLLStorageClass(value, 0) // LLVMDefaultStorageClass
                }
            }
        case Internal | Private =>
            let name = LLVMCStringToString(unsafe { LLVMGetValueName(value) }) ?? ""
            names.add(name)
            var referencedByModuleAsm = false
            if (pkgCtx.IsCGParallelEnabled()) {
                for (symName in pkgCtx.arenaDeclarations.pkg.moduleInlineAsmSymbols) {
                    if (symName == name) {
                        referencedByModuleAsm = true
                        break
                    }
                }
            }
            if (pkgCtx.IsCrossModuleReferenced(name) || referencedByModuleAsm) {
                // Keep promoted cross-partition symbols out of dynamic export tables
                // (STV_HIDDEN on ELF, N_PEXT on Mach-O, hidden on Wasm, non-dllexport on COFF).
                unsafe {
                    LLVMSetVisibility(value, 1) // LLVMHiddenVisibility
                    LLVMSetDLLStorageClass(value, 0) // LLVMDefaultStorageClass
                }
                if (NeedsCrossPackageDeduplication(name, pkgCtx)) {
                    unsafe { LLVMSetLinkage(value, LLVMLinkageValue(LLVMLinkage.WeakODR)) }
                    AttachComdatIfSupported(value, name, moduleHandle, pkgCtx.GetGlobalOptions().target)
                }
                return
            }
            let current = unsafe { LLVMGetLinkage(value) }
            if (current != LLVMLinkageValue(LLVMLinkage.LinkOnceODR) &&
                current != LLVMLinkageValue(LLVMLinkage.WeakODR) &&
                current != LLVMLinkageValue(LLVMLinkage.LinkOnceAny) &&
                current != LLVMLinkageValue(LLVMLinkage.WeakAny)) {
                unsafe { LLVMSetLinkage(value, LLVMLinkageValue(linkage)) }
            }
        case _ => ()
    }
}
