package cjcj::codegen

import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::basic.DiagnosticEngine
import cjcj::chir.{Attribute, CustomDefKind, FuncId, TypeKind, TypeKindName}
import cjcj::option.{ArchType, EnvironmentType, GlobalOptions, OSType, TripleInfo, Vendor}

@Test
class ArenaCGTargetABITest {
    @TestCase
    func crossTargetTripleUsesRequestedArchitectureAndEnvironment(): Unit {
        let target = TripleInfo()
        target.vendor = Vendor.UNKNOWN
        target.os = OSType.LINUX
        target.arch = ArchType.AARCH64
        target.env = EnvironmentType.GNU
        @Expect(CGModule.GetTargetTripleString(target).startsWith("aarch64-"))
        target.env = EnvironmentType.ANDROID
        target.apiLevel = "29"
        @Expect(CGModule.GetTargetTripleString(target), "aarch64-linux-android29")
        target.arch = ArchType.ARM32
        @Expect(CGModule.GetTargetTripleString(target), "armv7a-linux-androideabi29")
        target.arch = ArchType.X86_64
        target.os = OSType.WINDOWS
        target.env = EnvironmentType.GNU
        target.vendor = Vendor.PC
        @Expect(CGModule.GetTargetTripleString(target), "x86_64-w64-mingw32")
    }

    @TestCase
    func narrowCRecordCoercionDependsOnTargetAndDirection(): Unit {
        let f = DeclarationFixture()
        let byte = f.Ty(TypeKind.TYPE_INT8)
        let (_, record) = f.Nominal("ByteRecord", CustomDefKind.TYPE_STRUCT, fields: [byte])
        let id = f.Foreign("@roundTrip", [record, record])
        for ((arch, os, expected) in [
            (ArchType.X86_64, OSType.LINUX, "i8 (i8)"),
            (ArchType.X86_64, OSType.WINDOWS, "i8 (i8)"),
            (ArchType.AARCH64, OSType.LINUX, "i64 (i64)"),
            (ArchType.AARCH64, OSType.DARWIN, "i8 (i64)"),
            (ArchType.ARM64, OSType.IOS, "i8 (i64)"),
            (ArchType.ARM32, OSType.LINUX, "i32 ([1 x i32])"),
            (ArchType.WASM32, OSType.WASI, "i8 (i8)")]) {
            let target = TripleInfo()
            target.arch = arch
            target.os = os
            let (decls, module) = DeclarationModule(f.pkg, target: target)
            try {
                let ty = decls.FindFunction("@roundTrip").GetFuncType().getOrThrow()
                let signature = ty.id
                @Expect(DeclarationTypeText(module.GetCSignature(signature).getOrThrow().LLVMType()), expected)
                @Expect(module.GetCABI(signature).GetLoweredParamCount(0), 1i64)
                let fn = module.GetArenaLLVMDeclarations().TryDeclareFunction(id).getOrThrow()
                @Expect(DeclarationTypeText(unsafe { LLVMGlobalGetValueType(fn) }), expected)
            } finally { module.Clear() }
        }
    }

    @TestCase
    func overAlignedCRecordParameterKeepsAppleAndSysVTargetABI(): Unit {
        let f = DeclarationFixture()
        let unit = f.Ty(TypeKind.TYPE_UNIT)
        let int32 = f.Ty(TypeKind.TYPE_INT32)
        let int64 = f.Ty(TypeKind.TYPE_INT64)
        let makeAligned = { name: String, align: Int64 =>
            let (def, record) = f.Nominal(name, CustomDefKind.TYPE_STRUCT, fields: [int32, int32])
            var row = f.types.ReadDefinition(def)
            row.isCStruct = true
            row.hasAlignment = true
            row.alignment = align
            f.types.SetDefinition(def, row)
            record
        }
        let aligned16 = makeAligned("Aligned16", 16)
        let aligned32 = makeAligned("Aligned32", 32)
        let aligned64 = makeAligned("Aligned64", 64)
        let (outerDef, outer16) = f.Nominal("Outer16", CustomDefKind.TYPE_STRUCT, fields: [aligned16])
        var outerRow = f.types.ReadDefinition(outerDef)
        outerRow.isCStruct = true
        f.types.SetDefinition(outerDef, outerRow)

        let reg16 = f.Foreign("@reg16", [int32, aligned16, unit])
        let spill16 = f.Foreign("@spill16", [int64, int64, int64, int64, int64, int64, int64, int64, int32, aligned16, unit])
        let ret16 = f.Foreign("@ret16", [aligned16, aligned16])
        let regOuter16 = f.Foreign("@regOuter16", [int32, outer16, unit])
        let reg32 = f.Foreign("@reg32", [int32, aligned32, unit])
        let spill32 = f.Foreign("@spill32", [int64, int64, int64, int64, int64, int64, int64, int64, int32, aligned32, unit])
        let ret32 = f.Foreign("@ret32", [aligned32, aligned32])
        let reg64 = f.Foreign("@reg64", [int32, aligned64, unit])
        let spill64 = f.Foreign("@spill64", [int64, int64, int64, int64, int64, int64, int64, int64, int32, aligned64, unit])
        let ret64 = f.Foreign("@ret64", [aligned64, aligned64])

        // Clang passes 16-byte @C[align: 16] records as i128 on DarwinPCS (forcing 16-byte stack slot alignment
        // when spilled), as [2 x i64] parameters (i128 return) on AAPCS64, and in GPRs (i64) or spilled
        // `byval(...) align 16` on x86_64 SysV (including x86_64-apple-darwin). >16-byte @C[align: 32/64]
        // records use `byval(...) align 32/64` on x86_64 SysV and pointer-to-aligned-copy on AArch64/Win64.
        for ((arch, os, expectedReg16, expectedSpill16, expectedRet16, expectedOuter16, sysVByVal) in [
            (ArchType.AARCH64, OSType.DARWIN, "void (i32, i128)",
                "void (i64, i64, i64, i64, i64, i64, i64, i64, i32, i128)", "i128 (i128)", "void (i32, i128)", false),
            (ArchType.ARM64, OSType.IOS, "void (i32, i128)",
                "void (i64, i64, i64, i64, i64, i64, i64, i64, i32, i128)", "i128 (i128)", "void (i32, i128)", false),
            (ArchType.AARCH64, OSType.LINUX, "void (i32, [2 x i64])",
                "void (i64, i64, i64, i64, i64, i64, i64, i64, i32, [2 x i64])", "i128 ([2 x i64])",
                "void (i32, i128)", false),
            (ArchType.X86_64, OSType.DARWIN, "void (i32, i64)",
                "void (i64, i64, i64, i64, i64, i64, i64, i64, i32, ptr)", "i64 (i64)", "void (i32, i64)", true),
            (ArchType.X86_64, OSType.LINUX, "void (i32, i64)",
                "void (i64, i64, i64, i64, i64, i64, i64, i64, i32, ptr)", "i64 (i64)", "void (i32, i64)", true)]) {
            let target = TripleInfo()
            target.arch = arch
            target.os = os
            let (_, module) = DeclarationModule(f.pkg, target: target)
            try {
                let decls = module.GetArenaLLVMDeclarations()
                let fnReg16 = decls.TryDeclareFunction(reg16).getOrThrow()
                let fnSpill16 = decls.TryDeclareFunction(spill16).getOrThrow()
                let fnRet16 = decls.TryDeclareFunction(ret16).getOrThrow()
                let fnOuter16 = decls.TryDeclareFunction(regOuter16).getOrThrow()
                @Expect(DeclarationTypeText(unsafe { LLVMGlobalGetValueType(fnReg16) }), expectedReg16)
                @Expect(DeclarationTypeText(unsafe { LLVMGlobalGetValueType(fnSpill16) }), expectedSpill16)
                @Expect(DeclarationTypeText(unsafe { LLVMGlobalGetValueType(fnRet16) }), expectedRet16)
                @Expect(DeclarationTypeText(unsafe { LLVMGlobalGetValueType(fnOuter16) }), expectedOuter16)
                @Expect(HasAttributeAtIndex(fnSpill16, 10u32, "byval"), sysVByVal)
                if (sysVByVal) {
                    let align16Attr = GetAttributeAtIndex(fnSpill16, 10u32, "align")
                    @Expect(unsafe { LLVMGetEnumAttributeValue(align16Attr) }, 16u64)
                }

                for ((regId, spillId, retId, expectedAlign) in [
                    (reg32, spill32, ret32, 32u64),
                    (reg64, spill64, ret64, 64u64)]) {
                    let fnReg = decls.TryDeclareFunction(regId).getOrThrow()
                    let fnSpill = decls.TryDeclareFunction(spillId).getOrThrow()
                    let fnRet = decls.TryDeclareFunction(retId).getOrThrow()
                    @Expect(DeclarationTypeText(unsafe { LLVMGlobalGetValueType(fnReg) }), "void (i32, ptr)")
                    @Expect(DeclarationTypeText(unsafe { LLVMGlobalGetValueType(fnSpill) }),
                        "void (i64, i64, i64, i64, i64, i64, i64, i64, i32, ptr)")
                    @Expect(DeclarationTypeText(unsafe { LLVMGlobalGetValueType(fnRet) }), "void (ptr, ptr)")
                    @Expect(HasAttributeAtIndex(fnRet, 1u32, "sret"))
                    let sretAlign = GetAttributeAtIndex(fnRet, 1u32, "align")
                    @Expect(unsafe { LLVMGetEnumAttributeValue(sretAlign) }, expectedAlign)
                    @Expect(HasAttributeAtIndex(fnReg, 2u32, "byval"), sysVByVal)
                    @Expect(HasAttributeAtIndex(fnSpill, 10u32, "byval"), sysVByVal)
                    if (sysVByVal) {
                        @Expect(unsafe { LLVMGetEnumAttributeValue(GetAttributeAtIndex(fnReg, 2u32, "align")) },
                            expectedAlign)
                        @Expect(unsafe { LLVMGetEnumAttributeValue(GetAttributeAtIndex(fnSpill, 10u32, "align")) },
                            expectedAlign)
                    }
                }
            } finally { module.Clear() }
        }
    }

    @TestCase
    func sysVClassifiesRepeatedRecordsByParameterPosition(): Unit {
        let f = DeclarationFixture()
        let word = f.Ty(TypeKind.TYPE_UINT64)
        let (_, pair) = f.Nominal("Pair", CustomDefKind.TYPE_STRUCT, fields: [word, word])
        let id = f.Foreign("@repeated", [pair, word, word, word, pair, word])
        let (decls, module) = DeclarationModule(f.pkg)
        try {
            let ty = decls.FindFunction("@repeated").GetFuncType().getOrThrow()
            let abi = module.GetCABI(ty.id)
            @Expect(abi.GetLoweredParamCount(0), 2i64)
            @Expect(abi.NeedProcessParam(0))
            @Expect(abi.GetLoweredParamCount(4), 1i64)
            @Expect(abi.IsIndirectParam(4))
            @Expect(!abi.NeedProcessParam(4))
            let fn = module.GetArenaLLVMDeclarations().TryDeclareFunction(id).getOrThrow()
            @Expect(HasAttributeAtIndex(fn, 6u32, "byval"))
        } finally { module.Clear() }
    }

    @TestCase
    func cFunctionSignaturesMatchTargetABI(): Unit {
        let f = DeclarationFixture()
        let word = f.Ty(TypeKind.TYPE_UINT64)
        let flag = f.Ty(TypeKind.TYPE_BOOLEAN)
        let floatTy = f.Ty(TypeKind.TYPE_FLOAT32)
        let (_, sse) = f.Nominal("TwoFloats", CustomDefKind.TYPE_STRUCT, fields: [floatTy, floatTy])
        let (_, mixed) = f.Nominal("Mixed", CustomDefKind.TYPE_STRUCT, fields: [word, floatTy])
        let (_, memory) = f.Nominal("Large", CustomDefKind.TYPE_STRUCT, fields: [word, word, word])
        let ids = ArrayList<FuncId>()
        for (args in [[flag, flag], [word, sse, sse], [mixed, mixed], [memory, memory], [word, word, word, word, word, word, mixed, mixed]]) {
            ids.add(f.Foreign("@foreign" + ids.size.toString(), args))
        }
        for ((arch, os) in [(ArchType.X86_64, OSType.LINUX), (ArchType.AARCH64, OSType.LINUX),
            (ArchType.AARCH64, OSType.DARWIN), (ArchType.ARM32, OSType.LINUX),
            (ArchType.X86_64, OSType.WINDOWS), (ArchType.WASM32, OSType.WASI)]) {
            let options = GlobalOptions()
            options.target.arch = arch
            options.target.os = os
            try (ctx = LLVMContextHandle.Create(), mod = LLVMModuleHandle.Create("c_abi", ctx),
                data = LLVMTargetDataHandle.Create(CGModule.GetDataLayoutString(options.target)).getOrThrow()) {
                let layouts = ArenaCGTypeLayouts(ArenaCGDeclarations(f.pkg), ctx, data, options.target)
                let emitter = ArenaCGModuleDeclarations(layouts, mod, options)
                let printed = ids.toArray().map({ id => DeclarationValueText(emitter.TryDeclareFunction(id).getOrThrow()) })
                let (decls, module) = DeclarationModule(f.pkg, target: options.target)
                try {
                    for (i in 0..ids.size) {
                        let actual = decls.FindFunction("@foreign" + i.toString())
                        @Expect(printed[i], DeclarationValueText(module.GetOrInsertCGFunction(actual).GetRawFunction()))
                    }
                } finally { module.Clear() }
            }
        }
    }

    @TestCase
    func wasmSmallScalarsAndStructsMatchSyncedABI(): Unit {
        let f = DeclarationFixture()
        let byte = f.Ty(TypeKind.TYPE_INT8)
        let (_, single) = f.Nominal("Single", CustomDefKind.TYPE_STRUCT, fields: [byte])
        let (_, pair) = f.Nominal("Pair", CustomDefKind.TYPE_STRUCT, fields: [byte, byte])
        let options = GlobalOptions()
        options.target.arch = ArchType.WASM32
        options.target.os = OSType.WASI
        let kinds = [TypeKind.TYPE_INT8, TypeKind.TYPE_UINT8, TypeKind.TYPE_INT16, TypeKind.TYPE_UINT16]
        let ids = kinds.map({ kind =>
            let scalar = f.Ty(kind)
            f.Foreign("@narrow" + TypeKindName(kind), [single, pair, scalar, scalar])
        })
        let aggregate = f.Foreign("@aggregate", [byte, single, pair, pair])
        let singleton = f.Foreign("@singleton", [single, single])
        try (ctx = LLVMContextHandle.Create(), mod = LLVMModuleHandle.Create("narrow", ctx),
            data = LLVMTargetDataHandle.Create(CGModule.GetDataLayoutString(options.target)).getOrThrow()) {
            let emitter = ArenaCGModuleDeclarations(ArenaCGTypeLayouts(ArenaCGDeclarations(f.pkg), ctx, data, options.target), mod, options)
            let narrow = ids.map({ id => emitter.TryDeclareFunction(id).getOrThrow() })
            let indirect = emitter.TryDeclareFunction(aggregate).getOrThrow()
            let direct = emitter.TryDeclareFunction(singleton).getOrThrow()
            let (decls, module) = DeclarationModule(f.pkg, target: options.target)
            try {
                for (i in 0..ids.size) {
                    let fn = narrow[i]
                    let expected = decls.FindFunction("@narrow" + TypeKindName(kinds[i]))
                    @Expect(DeclarationValueText(fn), DeclarationValueText(module.GetOrInsertCGFunction(expected).GetRawFunction()))
                    @Assert(unsafe { LLVMCountParams(fn) }, 3u32)
                    @Expect(DeclarationTypeText(unsafe { LLVMTypeOf(LLVMGetParam(fn, 0)) }), "i8")
                    @Expect(HasAttributeAtIndex(fn, 2u32, "byval"))
                    for (attr in ["signext", "zeroext"]) {
                        let signed = kinds[i] == TypeKind.TYPE_INT8 || kinds[i] == TypeKind.TYPE_INT16
                        let extended = attr == (if (signed) { "signext" } else { "zeroext" })
                        @Expect(HasAttributeAtIndex(fn, 0u32, attr), extended)
                        @Expect(HasAttributeAtIndex(fn, 1u32, attr), false)
                        @Expect(HasAttributeAtIndex(fn, 3u32, attr), extended)
                    }
                }
                let expected = decls.FindFunction("@aggregate")
                @Expect(DeclarationValueText(indirect), DeclarationValueText(module.GetOrInsertCGFunction(expected).GetRawFunction()))
                @Expect(HasAttributeAtIndex(indirect, 1u32, "sret"))
                @Expect(HasAttributeAtIndex(indirect, 2u32, "signext"))
                @Expect(HasAttributeAtIndex(indirect, 4u32, "byval"))
                let singleFn = decls.FindFunction("@singleton")
                @Expect(DeclarationValueText(direct), DeclarationValueText(module.GetOrInsertCGFunction(singleFn).GetRawFunction()))
                @Expect(DeclarationTypeText(unsafe { LLVMGetReturnType(LLVMGlobalGetValueType(direct)) }), "i8")
                @Expect(!HasAttributeAtIndex(direct, 0u32, "signext"))
                @Expect(!HasAttributeAtIndex(direct, 0u32, "zeroext"))
            } finally { module.Clear() }
        }
    }

    private func CheckIndirectReturn(arch: ArchType, os: OSType, fixedSize: Bool): Unit {
        let builder = CGFixture("indirect")
        let pkg = builder.pkg
        let word = builder.GetInt64Ty()
        let result: ArenaTypeRef = if (fixedSize) {
            let record = builder.CreateStructDef(pkg.name, "Record")
            pkg.definitions.add(record.id)
            record.AddField("value", word)
            let ty = builder.GetStructTy(record, ArrayList<ArenaTypeRef>())
            record.SetType(ty)
            ty
        } else {
            builder.GetTupleTy(ArrayList<ArenaTypeRef>([word, builder.GetGenericTy("T")]))
        }
        let producer = builder.CreateFunction(builder.GetFuncTy(ArrayList<ArenaTypeRef>(), result), "produce", packageName: pkg.name)
        let options = GlobalOptions()
        options.target.arch = arch
        options.target.os = os
        let context = TestCodeGenContext(pkg, options, false, DiagnosticEngine())
        let module = CGModule(SubCHIRPackage(1), context)
        try {
            let id = producer.id
            let fn = module.GetArenaLLVMDeclarations().TryDeclareFunction(id).getOrThrow()
            @Expect(HasAttributeAtIndex(fn, 1u32, "noalias"))
            let storage = GetTypeAttributeValueAtIndex(fn, 1u32, "sret")
            if (fixedSize) {
                @Expect(storage.getOrThrow().toUIntNative(), module.GetArenaCGType(result).GetLLVMType().toUIntNative())
            } else if (arch == ArchType.WASM32) {
                @Expect(storage.isNone())
            } else {
                @Expect(unsafe { LLVMTypeIsSized(storage.getOrThrow()) } == 0)
                @Expect(!HasAttributeAtIndex(fn, 1u32, "dereferenceable"))
            }
            let bound = module.GetOrInsertCGFunction(producer)
            @Expect(bound.GetRawFunction().toUIntNative(), fn.toUIntNative())
            @Expect(bound.signature.HasSRet())
        } finally { module.Clear() }
    }

    @TestCase
    func wasmUnsizedReturnOmitsSRet(): Unit { CheckIndirectReturn(ArchType.WASM32, OSType.WASI, false) }

    @TestCase
    func nativeUnsizedReturnKeepsOpaqueSRet(): Unit {
        for (os in [OSType.LINUX, OSType.DARWIN]) {
            CheckIndirectReturn(ArchType.X86_64, os, false)
            CheckIndirectReturn(ArchType.AARCH64, os, false)
        }
        CheckIndirectReturn(ArchType.X86_64, OSType.WINDOWS, false)
    }

    @TestCase
    func wasmFixedStructReturnKeepsTypedSRet(): Unit { CheckIndirectReturn(ArchType.WASM32, OSType.WASI, true) }

    @TestCase
    func appleAarch64CffiAndMacX64LtoDataLayoutFromAnyHost(): Unit {
        let builder = CGFixture("apple_abi")
        let pkg = builder.pkg
        let mixedDef = builder.CreateStructDef(pkg.name, "Mixed")
        pkg.definitions.add(mixedDef.id)
        mixedDef.AddField("a", builder.GetInt32Ty())
        mixedDef.AddField("b", builder.GetFloat64Ty())
        let mixedTy = builder.GetStructTy(mixedDef, ArrayList<ArenaTypeRef>())
        mixedDef.SetType(mixedTy)

        let hfaDef = builder.CreateStructDef(pkg.name, "Vec3f")
        pkg.definitions.add(hfaDef.id)
        hfaDef.AddField("x", builder.GetFloat32Ty())
        hfaDef.AddField("y", builder.GetFloat32Ty())
        hfaDef.AddField("z", builder.GetFloat32Ty())
        let hfaTy = builder.GetStructTy(hfaDef, ArrayList<ArenaTypeRef>())
        hfaDef.SetType(hfaTy)

        let sig = builder.GetFuncTy(ArrayList<ArenaTypeRef>([mixedTy, hfaTy]), hfaTy, isCFunc: true)
        let fnDecl = builder.CreateFunction(sig, "apple_cfunc", packageName: pkg.name)
        fnDecl.EnableAttr(Attribute.FOREIGN)

        for (os in [OSType.DARWIN, OSType.IOS]) {
            let target = TripleInfo()
            target.vendor = Vendor.APPLE
            target.arch = ArchType.AARCH64
            target.os = os
            let options = GlobalOptions()
            options.target = target
            try (ctx = LLVMContextHandle.Create(), mod = LLVMModuleHandle.Create("apple_abi", ctx),
                data = LLVMTargetDataHandle.Create(CGModule.GetDataLayoutString(target)).getOrThrow()) {
                let layouts = ArenaCGTypeLayouts(ArenaCGDeclarations(pkg), ctx, data, target)
                let emitter = ArenaCGModuleDeclarations(layouts, mod, options)
                let id = fnDecl.id
                let fn = emitter.TryDeclareFunction(id).getOrThrow()
                let fnTy = unsafe { LLVMGlobalGetValueType(fn) }
                @Expect(unsafe { LLVMCountParamTypes(fnTy) }, 2u32)
                let printed = DeclarationTypeText(fnTy)
                @Expect(printed.contains("[2 x i64]"))
                @Expect(printed.contains("[3 x float]"))
                @Expect(!HasAttributeAtIndex(fn, 1u32, "byval"))
                @Expect(!HasAttributeAtIndex(fn, 2u32, "byval"))
            }
        }

        let macX64 = TripleInfo()
        macX64.vendor = Vendor.APPLE
        macX64.arch = ArchType.X86_64
        macX64.os = OSType.DARWIN
        @Expect(CGModule.GetDataLayoutString(macX64, isLTO: true),
            "e-m:o-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128")
        @Expect(CGModule.GetDataLayoutString(macX64, isLTO: false),
            "e-m:o-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128")

        for ((arch, os, expectedPtrSize) in [(ArchType.WASM32, OSType.WASI, 4),
            (ArchType.ARM32, OSType.LINUX, 4), (ArchType.X86_64, OSType.LINUX, 8)]) {
            let targetOpts = GlobalOptions()
            targetOpts.target.arch = arch
            targetOpts.target.os = os
            let tPkg = builder.pkg
            let clsDef = builder.CreateClassDef(tPkg.name, "Box", "Box")
            tPkg.definitions.add(clsDef.id)
            let clsTy = builder.GetClassTy(clsDef, ArrayList<ArenaTypeRef>())
            clsDef.SetType(clsTy)
            let refTy = builder.GetRefTy(clsTy)
            let tCtx = TestCodeGenContext(FrozenPackage(tPkg), targetOpts, false, DiagnosticEngine())
            let tMod = CGModule(SubCHIRPackage(1), tCtx)
            try {
                let intNativeCG = tMod.GetArenaCGType(builder.GetIntNativeTy())
                let uintNativeCG = tMod.GetArenaCGType(builder.GetUIntNativeTy())
                @Expect(intNativeCG.GetSize(), Some(expectedPtrSize))
                @Expect(intNativeCG.GetAlign(), Some(expectedPtrSize))
                @Expect(uintNativeCG.GetSize(), Some(expectedPtrSize))
                @Expect(uintNativeCG.GetAlign(), Some(expectedPtrSize))

                let irBuilder = IRBuilder2(tMod)
                try {
                    let refCG = tMod.GetArenaCGType(refTy)
                    let sizeVal = irBuilder.GetSize32(refCG.GetOriginal(), refCG)
                    @Expect(unsafe { LLVMConstIntGetZExtValue(sizeVal) }, UInt64(expectedPtrSize))

                    let align = irBuilder.GetAlign(refTy, irBuilder.GetSizetLLVMType())
                    @Expect(unsafe { LLVMConstIntGetZExtValue(align) }, UInt64(expectedPtrSize))

                    let fnTy = unsafe { LLVMFunctionType(LLVMVoidTypeInContext(tMod.GetLLVMContext().raw), CPointer<LLVMTypeRef>(), 0u32, 0) }
                    try (fnName = unsafe { LibC.mallocCString("payload_probe") }.asResource(),
                        bbName = unsafe { LibC.mallocCString("entry") }.asResource()) {
                        let dummyFn = unsafe { LLVMAddFunction(tMod.GetLLVMModule().getOrThrow().raw, fnName.value, fnTy) }
                        let entryBb = unsafe { LLVMAppendBasicBlockInContext(tMod.GetLLVMContext().raw, dummyFn, bbName.value) }
                        irBuilder.SetInsertPoint(entryBb)
                        let nullObj = irBuilder.CallIntrinsicNull()
                        let payloadGep = irBuilder.GetPayloadFromObject(nullObj)
                        let gepText = DeclarationValueText(payloadGep)
                        let expectedIdx = if (expectedPtrSize == 4) { "i32 2" } else { "i32 1" }
                        @Expect(gepText.contains(expectedIdx))
                    }
                } finally { irBuilder.close() }
            } finally { tMod.Clear() }
        }
    }
}
