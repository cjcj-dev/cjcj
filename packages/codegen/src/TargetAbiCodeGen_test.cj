package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{Attribute, ChirArenaPackage, ConstSlot, INVALID_LOCATION}
import cjcj::option.{ArchType, EnvironmentType, GlobalOptions, OSType, OutputMode, TripleInfo, Vendor}
import cjcj::utils.OverflowStrategy
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

private class TargetAbiCodeGenFixture {
    let c = CGFixture("target_abi")
    prop pkg: ChirArenaPackage { get() { c.pkg } }

    func Module(arch: ArchType, os: OSType): CGModule {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = arch
        options.target.os = os
        options.outputMode = OutputMode.SHARED_LIB
        let context = TestCodeGenContext(FrozenPackage(pkg), options, false, DiagnosticEngine())
        let module = CGModule(SubCHIRPackage(1), context, llvmContext: LLVMContextHandle.Create())
        context.AddCGModule(module)
        return module
    }

    func CStruct(name: String, fields: Array<ArenaTypeRef>): ArenaTypeRef {
        let def = c.CreateStructDef(pkg.name, name)
        var row = def.row
        row.isCStruct = true
        pkg.typeArena.SetDefinition(def.id, row)
        pkg.definitions.add(def.id)
        let ty = c.GetStructTy(def, ArrayList<ArenaTypeRef>())
        def.SetType(ty)
        for (i in 0..fields.size) {
            def.AddField("f" + i.toString(), fields[i])
        }
        return ty
    }
}

private func EmitAndVerify(module: CGModule): String {
    module.FinalizeDebugInfo()
    let handle = module.GetLLVMModule().getOrThrow()
    let verified = VerifyModule(handle)
    if (!verified.ok) { throw IllegalStateException(verified.message) }
    return handle.PrintToString()
}

@Test
class TargetAbiCodeGenTest {
    @TestCase
    func nonSysVTargetsClassifyAndCoerceVariadicCStructArgs(): Unit {
        let targets: Array<(ArchType, OSType, String)> = [
            (ArchType.X86_64, OSType.WINDOWS, "i64"),
            (ArchType.AARCH64, OSType.LINUX, "i64"),
            (ArchType.AARCH64, OSType.DARWIN, "i64"),
            (ArchType.WASM32, OSType.WASI, "byval(")
        ]
        for ((arch, os, expectedToken) in targets) {
            let f = TargetAbiCodeGenFixture()
            let c = f.c
            let pairTy = f.CStruct("Pair", [c.GetInt32Ty(), c.GetInt32Ty()])
            let varSig = c.GetFuncTy(ArrayList<ArenaTypeRef>([c.GetInt32Ty()]), c.GetInt32Ty(),
                hasVarLenParam: true, isCFunc: true)
            let extFn = c.CreateFunction(varSig, "c_vararg_pair", srcCodeIdentifier: "c_vararg_pair",
                packageName: f.pkg.name)
            extFn.EnableAttr(Attribute.FOREIGN)

            let callerSig = c.GetFuncTy(ArrayList<ArenaTypeRef>([c.GetInt32Ty(), pairTy]), c.GetInt32Ty())
            let caller = c.CreateFunction(callerSig, "call_vararg_pair", packageName: f.pkg.name)
            let tag = caller.Param(c.GetInt32Ty(), INVALID_LOCATION)
            let pair = caller.Param(pairTy, INVALID_LOCATION)
            let entry = CGGroup(caller).Block()
            let retSlot = entry.Allocate(c.GetRefTy(c.GetInt32Ty()), c.GetInt32Ty())
            retSlot.ReturnSlot()
            let res = entry.Apply(c.GetInt32Ty(), extFn, args: [tag, pair])
            entry.Store(res, retSlot)
            entry.Exit()

            let module = f.Module(arch, os)
            try {
                let _ = EmitFunctionIR(module, caller)
                let ir = EmitAndVerify(module)
                @Expect(ir.contains("call i32 (i32, ...) @c_vararg_pair("), true)
                @Expect(ir.contains(expectedToken), true)
            } finally { module.GetCGContext().GetCGPkgContext().Clear() }
        }
    }

    @TestCase
    func directVariadicPointerStructsDoNotReceiveBogusByVal(): Unit {
        for ((arch, os, twoPtrsByVal) in [
            (ArchType.X86_64, OSType.LINUX, false),
            (ArchType.WASM32, OSType.WASI, true)
        ]) {
            let f = TargetAbiCodeGenFixture()
            let c = f.c
            let i8Ptr = c.GetCPointerTy(c.GetInt8Ty())
            let wrapPtrTy = f.CStruct("WrapPtr", [i8Ptr])
            let twoPtrsTy = f.CStruct("TwoPtrs", [i8Ptr, i8Ptr])
            let bigTy = f.CStruct("BigStruct", [c.GetInt64Ty(), c.GetInt64Ty(), c.GetInt64Ty()])
            let varSig = c.GetFuncTy(ArrayList<ArenaTypeRef>([c.GetInt32Ty()]), c.GetInt32Ty(),
                hasVarLenParam: true, isCFunc: true)
            let extFn = c.CreateFunction(varSig, "c_vararg_ptrs", srcCodeIdentifier: "c_vararg_ptrs",
                packageName: f.pkg.name)
            extFn.EnableAttr(Attribute.FOREIGN)

            let callerSig = c.GetFuncTy(
                ArrayList<ArenaTypeRef>([c.GetInt32Ty(), wrapPtrTy, twoPtrsTy, bigTy]), c.GetInt32Ty())
            let caller = c.CreateFunction(callerSig, "call_vararg_ptrs", packageName: f.pkg.name)
            let tag = caller.Param(c.GetInt32Ty(), INVALID_LOCATION)
            let wrap = caller.Param(wrapPtrTy, INVALID_LOCATION)
            let two = caller.Param(twoPtrsTy, INVALID_LOCATION)
            let big = caller.Param(bigTy, INVALID_LOCATION)
            let entry = CGGroup(caller).Block()
            let retSlot = entry.Allocate(c.GetRefTy(c.GetInt32Ty()), c.GetInt32Ty())
            retSlot.ReturnSlot()
            let res = entry.Apply(c.GetInt32Ty(), extFn, args: [tag, wrap, two, big])
            entry.Store(res, retSlot)
            entry.Exit()

            let module = f.Module(arch, os)
            try {
                let _ = EmitFunctionIR(module, caller)
                let ir = EmitAndVerify(module)
                @Expect(ir.contains("call i32 (i32, ...) @c_vararg_ptrs("), true)
                // WrapPtr is DIRECT(ptr) on both SysV and Wasm: must never get byval.
                @Expect(ir.contains("byval(%\"record.target_abi:_WrapPtr\")"), false)
                // TwoPtrs is EXPAND(ptr, ptr) on SysV (no byval), INDIRECT on Wasm (byval).
                @Expect(ir.contains("byval(%\"record.target_abi:_TwoPtrs\")"), twoPtrsByVal)
                // BigStruct (24B) is INDIRECT on both SysV and Wasm: must get byval.
                @Expect(ir.contains("byval(%\"record.target_abi:_BigStruct\")"), true)
            } finally { module.GetCGContext().GetCGPkgContext().Clear() }
        }
    }

    @TestCase
    func indirectVariadicCFuncWrapperForwardsVariadicArgs(): Unit {
        let f = TargetAbiCodeGenFixture()
        let c = f.c
        let varSig = c.GetFuncTy(ArrayList<ArenaTypeRef>([c.GetInt32Ty()]), c.GetInt32Ty(),
            hasVarLenParam: true, isCFunc: true)
        let callerSig = c.GetFuncTy(
            ArrayList<ArenaTypeRef>([varSig, c.GetInt32Ty(), c.GetInt32Ty(), c.GetInt32Ty()]),
            c.GetInt32Ty())
        let caller = c.CreateFunction(callerSig, "call_indirect_vararg", packageName: f.pkg.name)
        let fp = caller.Param(varSig, INVALID_LOCATION)
        let a0 = caller.Param(c.GetInt32Ty(), INVALID_LOCATION)
        let a1 = caller.Param(c.GetInt32Ty(), INVALID_LOCATION)
        let a2 = caller.Param(c.GetInt32Ty(), INVALID_LOCATION)
        let entry = CGGroup(caller).Block()
        let retSlot = entry.Allocate(c.GetRefTy(c.GetInt32Ty()), c.GetInt32Ty())
        retSlot.ReturnSlot()
        let res = entry.Apply(c.GetInt32Ty(), fp, args: [a0, a1, a2])
        entry.Store(res, retSlot)
        entry.Exit()

        let module = f.Module(ArchType.X86_64, OSType.LINUX)
        try {
            let _ = EmitFunctionIR(module, caller)
            let ir = EmitAndVerify(module)
            @Expect(ir.contains("wrapper.vararg."), true)
            @Expect(ir.contains("call i32 (i32, ...) %0(i32 %1, i32 %2, i32 %3)"), true)
        } finally { module.GetCGContext().GetCGPkgContext().Clear() }
    }

    @TestCase
    func byValWithoutExplicitAlignmentMakesNoEightBytePromise(): Unit {
        for ((arch, os) in [(ArchType.WASM32, OSType.WASI), (ArchType.ARM32, OSType.LINUX)]) {
            let f = TargetAbiCodeGenFixture()
            let record = f.CStruct("Words", [f.c.GetIntNativeTy(), f.c.GetUIntNativeTy()])
            let module = f.Module(arch, os)
            try (ir = IRBuilder2(module)) {
                let storage = module.GetArenaCGType(record).GetLLVMType()
                let ptr = unsafe { LLVMPointerType(storage, 0u32) }
                let signature = ir.MakeFunctionType(ptr, ArrayList<LLVMTypeRef>([ptr]))
                let fn = module.GetOrInsertFunction("byval_default", signature)
                AddByValAttribute(fn, storage)
                @Expect(HasAttributeAtIndex(fn, 1u32, "byval"))
                @Expect(!HasAttributeAtIndex(fn, 1u32, "align"))
                let _ = EmitAndVerify(module)
            } finally { module.GetCGContext().GetCGPkgContext().Clear() }
        }
    }

    @TestCase
    func wrappingFloatCastsReduceBeforeNarrowing(): Unit {
        let f = TargetAbiCodeGenFixture()
        let source = f.c.GetFloat64Ty()
        let target = f.c.GetInt8Ty()
        let module = f.Module(ArchType.X86_64, OSType.LINUX)
        try (ir = IRBuilder2(module)) {
            let input = module.GetArenaCGType(source).GetLLVMType()
            let output = module.GetArenaCGType(target).GetLLVMType()
            let signature = ir.MakeFunctionType(output, ArrayList<LLVMTypeRef>([input]))
            let fn = module.GetOrInsertFunction("wrap_byte", signature)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            ir.CreateRet(CastValueToType(ir, unsafe { LLVMGetParam(fn, 0u32) }, source, target, output,
                overflowStrategy: OverflowStrategy.WRAPPING))
            let llvm = EmitAndVerify(module)
            @Expect(!llvm.contains("llvm.fptosi.sat.i8"))
            @Expect(llvm.contains("trunc i64"))
        } finally { module.GetCGContext().GetCGPkgContext().Clear() }
    }

    @TestCase
    func checkedNativeFloatCastsUseTargetIntegerBounds(): Unit {
        for ((arch, os, width) in [(ArchType.WASM32, OSType.WASI, "32"), (ArchType.ARM32, OSType.LINUX, "32"),
            (ArchType.ARM64, OSType.DARWIN, "64"), (ArchType.X86_64, OSType.LINUX, "64")]) {
            let f = TargetAbiCodeGenFixture()
            let source = f.c.GetFloat64Ty()
            let signed = f.c.GetIntNativeTy()
            let unsigned = f.c.GetUIntNativeTy()
            let module = f.Module(arch, os)
            try (ir = IRBuilder2(module)) {
                let input = module.GetArenaCGType(source).GetLLVMType()
                for (target in [signed, unsigned]) {
                    let output = module.GetArenaCGType(target).GetLLVMType()
                    let signature = ir.MakeFunctionType(output, ArrayList<LLVMTypeRef>([input]))
                    let fn = module.GetOrInsertFunction("cast_" + target.ToString(), signature)
                    ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
                    let result = CastValueToType(ir, unsafe { LLVMGetParam(fn, 0u32) }, source, target, output,
                        overflowStrategy: OverflowStrategy.THROWING)
                    ir.CreateRet(result)
                }
                let llvm = EmitAndVerify(module)
                @Expect(llvm.contains("fptosi double"))
                @Expect(llvm.contains("fptoui double"))
                @Expect(llvm.contains(" to i" + width))
            } finally { module.GetCGContext().GetCGPkgContext().Clear() }
        }
    }

    @TestCase
    func globalStorageAlignmentIncludesTheValueABI(): Unit {
        for ((arch, os) in [(ArchType.WASM32, OSType.WASI), (ArchType.ARM32, OSType.LINUX),
            (ArchType.X86_64, OSType.LINUX)]) {
            let f = TargetAbiCodeGenFixture()
            let globals = ArrayList<ArenaGlobal>()
            for (ty in [f.c.GetIntNativeTy(), f.c.GetUIntNativeTy(), f.c.GetInt64Ty()]) {
                let gv = f.c.CreateGlobalVar(f.c.GetRefTy(ty), "g_" + ty.ToString(), packageName: f.pkg.name)
                var cs = ConstSlot()
                cs.kind = 2u8
                cs.typeId = ty.id
                cs.bits = 42u64
                var row = gv.row
                row.initializerKind = 1u8
                row.initializer = f.pkg.typeArena.InternConstant(cs)
                f.pkg.typeArena.SetGlobal(gv.id, row)
                globals.add(gv)
            }
            let module = f.Module(arch, os)
            try {
                EmitGlobalVariableIR(module, globals, 1)
                let _ = EmitAndVerify(module)
                for (gv in globals) {
                    let raw = module.GetOrInsertGlobalVariable(gv).GetRawValue()
                    let storage = unsafe { LLVMGlobalGetValueType(raw) }
                    @Expect(unsafe { LLVMGetAlignment(raw) }, module.GetABITypeAlignment(storage))
                }
            } finally { module.GetCGContext().GetCGPkgContext().Clear() }
        }
    }

    @TestCase
    func readonlyGlobalDoesNotEmitOptForFuzzingAttribute(): Unit {
        let f = TargetAbiCodeGenFixture()
        let c = f.c
        let gv = c.CreateGlobalVar(c.GetRefTy(c.GetInt64Ty()), "g_const", packageName: f.pkg.name)
        gv.EnableAttr(Attribute.READONLY)
        var cs = ConstSlot()
        cs.kind = 2u8
        cs.typeId = c.GetInt64Ty().id
        cs.bits = 12345u64
        var gvRow = gv.row
        gvRow.initializerKind = 1u8
        gvRow.initializer = f.pkg.typeArena.InternConstant(cs)
        f.pkg.typeArena.SetGlobal(gv.id, gvRow)

        let module = f.Module(ArchType.X86_64, OSType.LINUX)
        try {
            EmitGlobalVariableIR(module, ArrayList<ArenaGlobal>([gv]), 1)
            let ir = EmitAndVerify(module)
            @Expect(ir.contains("constant i64 12345"), true)
            @Expect(ir.contains("optforfuzzing"), false)
        } finally { module.GetCGContext().GetCGPkgContext().Clear() }
    }

    @TestCase
    func sysvNarrowScalarsAarch64WindowsAndZeroLenVArrayHfa(): Unit {
        let f = TargetAbiCodeGenFixture()
        let c = f.c
        let i8Ty = c.GetInt8Ty()
        let u8Ty = c.GetUInt8Ty()
        let i16Ty = c.GetInt16Ty()
        let u16Ty = c.GetUInt16Ty()
        let boolTy = c.GetBoolTy()
        let f32Ty = c.GetFloat32Ty()
        let zeroVArr = c.GetVArrayTy(c.GetInt32Ty(), 0)
        let hfaPair = f.CStruct("HfaPair", [f32Ty, f32Ty])
        let nonHfaZeroArr = f.CStruct("NonHfaZeroArr", [f32Ty, zeroVArr])
        let bigStruct = f.CStruct("BigWinArm64", [c.GetInt64Ty(), c.GetInt64Ty(), c.GetInt64Ty()])

        let narrowSig = c.GetFuncTy(ArrayList<ArenaTypeRef>([i8Ty, u8Ty, i16Ty, u16Ty, boolTy]), i8Ty, isCFunc: true)
        let narrowFn = c.CreateFunction(narrowSig, "c_narrow", srcCodeIdentifier: "c_narrow", packageName: f.pkg.name)
        narrowFn.EnableAttr(Attribute.FOREIGN)
        let hfaSig = c.GetFuncTy(ArrayList<ArenaTypeRef>([hfaPair, nonHfaZeroArr, bigStruct]), hfaPair, isCFunc: true)
        let hfaFn = c.CreateFunction(hfaSig, "c_hfa", srcCodeIdentifier: "c_hfa", packageName: f.pkg.name)
        hfaFn.EnableAttr(Attribute.FOREIGN)

        // 1) x86-64 SysV (Linux & Darwin) must mark Int8/Int16 signext and UInt8/UInt16/Bool zeroext.
        for (os in [OSType.LINUX, OSType.DARWIN]) {
            let mod = f.Module(ArchType.X86_64, os)
            try {
                let raw = mod.GetOrInsertCGFunction(narrowFn).GetRawFunction()
                @Expect(HasAttributeAtIndex(raw, 0u32, "signext"), true)
                @Expect(HasAttributeAtIndex(raw, 1u32, "signext"), true)
                @Expect(HasAttributeAtIndex(raw, 2u32, "zeroext"), true)
                @Expect(HasAttributeAtIndex(raw, 3u32, "signext"), true)
                @Expect(HasAttributeAtIndex(raw, 4u32, "zeroext"), true)
                @Expect(HasAttributeAtIndex(raw, 5u32, "zeroext"), true)
            } finally { mod.GetCGContext().GetCGPkgContext().Clear() }
        }

        // 2) AArch64 + WINDOWS uses AAPCS64 (not SysV): HFA is [2 x float], zero-len VArray disqualifies HFA,
        //    and 24B struct is indirect without byval.
        let winArm64 = f.Module(ArchType.AARCH64, OSType.WINDOWS)
        try {
            @Expect(winArm64.GetArenaLLVMDeclarations().layouts.cABI.aarch64, true)
            @Expect(winArm64.GetArenaLLVMDeclarations().layouts.cABI.sysV, false)
            let raw = winArm64.GetOrInsertCGFunction(hfaFn).GetRawFunction()
            let text = LLVMConsumeMessage(unsafe { LLVMPrintValueToString(raw) })
            @Expect(text.contains("[2 x float]"), true)
            @Expect(text.contains("byval("), false)
            // Param 0 is HfaPair ([2 x float]), param 1 is NonHfaZeroArr (i64, NOT [1 x float]).
            @Expect(LLVMConsumeMessage(unsafe { LLVMPrintTypeToString(LLVMTypeOf(LLVMGetParam(raw, 0u32))) }), "[2 x float]")
            @Expect(LLVMConsumeMessage(unsafe { LLVMPrintTypeToString(LLVMTypeOf(LLVMGetParam(raw, 1u32))) }), "i64")
        } finally { winArm64.GetCGContext().GetCGPkgContext().Clear() }
    }

    @TestCase
    func sysvFloat16AggregatesAndVarargsMatchClangAndAvoidStackOverwrite(): Unit {
        let f = TargetAbiCodeGenFixture()
        let c = f.c
        let f16 = c.TypeAt(f.pkg.typeArena.GetFloat16Ty())
        let f32 = c.GetFloat32Ty()
        let h1 = f.CStruct("H1", [f16])
        let h2 = f.CStruct("H2", [f16, f16])
        let h3 = f.CStruct("H3", [f16, f16, f16])

        // 1) Defined @C function taking {Float16; 3} (6B) must use <4 x half> and memcpy 6 bytes (not 8B store).
        let defSig = c.GetFuncTy(ArrayList<ArenaTypeRef>([h1, h2, h3]), h3, isCFunc: true)
        let defFn = c.CreateFunction(defSig, "c_f16_agg", srcCodeIdentifier: "c_f16_agg", packageName: f.pkg.name)
        let _ = defFn.Param(h1, INVALID_LOCATION)
        let _ = defFn.Param(h2, INVALID_LOCATION)
        let p3 = defFn.Param(h3, INVALID_LOCATION)
        let entry = CGGroup(defFn).Block()
        let retSlot = entry.Allocate(c.GetRefTy(h3), h3)
        retSlot.ReturnSlot()
        entry.Store(p3, retSlot)
        entry.Exit()

        // 2) C vararg call passing Float16 and Float32: Float32 promotes to double, Float16 stays half.
        let varSig = c.GetFuncTy(ArrayList<ArenaTypeRef>([c.GetInt32Ty()]), c.GetInt32Ty(),
            hasVarLenParam: true, isCFunc: true)
        let extVar = c.CreateFunction(varSig, "c_var_f16", srcCodeIdentifier: "c_var_f16", packageName: f.pkg.name)
        extVar.EnableAttr(Attribute.FOREIGN)
        let callerSig = c.GetFuncTy(ArrayList<ArenaTypeRef>([c.GetInt32Ty(), f16, f32]), c.GetInt32Ty())
        let caller = c.CreateFunction(callerSig, "call_var_f16", packageName: f.pkg.name)
        let tag = caller.Param(c.GetInt32Ty(), INVALID_LOCATION)
        let a16 = caller.Param(f16, INVALID_LOCATION)
        let a32 = caller.Param(f32, INVALID_LOCATION)
        let cEntry = CGGroup(caller).Block()
        let cRet = cEntry.Allocate(c.GetRefTy(c.GetInt32Ty()), c.GetInt32Ty())
        cRet.ReturnSlot()
        cEntry.Store(cEntry.Apply(c.GetInt32Ty(), extVar, args: [tag, a16, a32]), cRet)
        cEntry.Exit()

        let mod = f.Module(ArchType.X86_64, OSType.LINUX)
        try {
            let _ = EmitFunctionIR(mod, defFn)
            let _ = EmitFunctionIR(mod, caller)
            let ir = EmitAndVerify(mod)
            // Exact Clang SysV types: half, <2 x half>, <4 x half>.
            @Expect(ir.contains("<4 x half> @c_f16_agg(half %0, <2 x half> %1, <4 x half> %2)"), true)
            // StoreCoercion copies 6 bytes (not an 8-byte store directly into the 6B alloca).
            @Expect(ir.contains("llvm.memcpy"), true)
            @Expect(ir.contains("i64 6, i1 false"), true)
            // Vararg call passes half unpromoted and promotes float to double.
            @Expect(ir.contains("fpext half"), false)
            @Expect(ir.contains("fpext float"), true)
            @Expect(ir.contains("half %"), true)
        } finally { mod.GetCGContext().GetCGPkgContext().Clear() }

        // 3) DataLayout strings include i128:128 across Linux, MinGW, macOS LTO, and AArch64 Linux.
        for ((arch, os, lto) in [
            (ArchType.X86_64, OSType.LINUX, false),
            (ArchType.X86_64, OSType.WINDOWS, false),
            (ArchType.X86_64, OSType.DARWIN, true),
            (ArchType.AARCH64, OSType.LINUX, false)
        ]) {
            let t = TripleInfo()
            t.arch = arch
            t.os = os
            @Expect(CGModule.GetDataLayoutString(t, isLTO: lto).contains("i128:128"), true)
        }
    }

    @TestCase
    func fastNativeForeignFuncStoreDoesNotAttachCj2c(): Unit {
        let f = TargetAbiCodeGenFixture()
        let c = f.c
        let sig = c.GetFuncTy(ArrayList<ArenaTypeRef>(), c.GetInt32Ty(), isCFunc: true)
        let fastFn = c.CreateFunction(sig, "fast_c_fn", srcCodeIdentifier: "fast_c_fn", packageName: f.pkg.name)
        fastFn.EnableAttr(Attribute.FOREIGN)
        fastFn.EnableAttr(Attribute.FAST_NATIVE)

        let holderSig = c.GetFuncTy(ArrayList<ArenaTypeRef>(), c.GetUnitTy())
        let holder = c.CreateFunction(holderSig, "store_fast_fn", packageName: f.pkg.name)
        let entry = CGGroup(holder).Block()
        let slot = entry.Allocate(c.GetRefTy(sig), sig)
        entry.Store(entry.Symbol(fastFn), slot)
        entry.Exit()

        let mod = f.Module(ArchType.X86_64, OSType.LINUX)
        try {
            let _ = EmitFunctionIR(mod, holder)
            let ir = EmitAndVerify(mod)
            @Expect(ir.contains(CJ2C_ATTR), false)
            @Expect(ir.contains("fast_c_fn"), true)
        } finally { mod.GetCGContext().GetCGPkgContext().Clear() }
    }

    @TestCase
    func iosTripleAArch64DataLayoutAndOverAlignedHfaPreserved(): Unit {
        // 1) iOS target triple must not collapse to arm64-apple-macosx12.0.0.
        let ios = TripleInfo()
        ios.vendor = Vendor.APPLE
        ios.arch = ArchType.ARM64
        ios.os = OSType.IOS
        ios.apiLevel = "17"
        let iosTriple = CGModule.GetTargetTripleString(ios)
        @Expect(iosTriple.contains("ios17"), true)
        @Expect(iosTriple.contains("macosx"), false)

        // 2) AArch64 Linux DataLayout uses AArch64 ELF layout (i8:8:32-i16:16:32, no f80).
        let armLinux = TripleInfo()
        armLinux.arch = ArchType.AARCH64
        armLinux.os = OSType.LINUX
        armLinux.env = EnvironmentType.GNU
        let armDl = CGModule.GetDataLayoutString(armLinux)
        @Expect(armDl.contains("i8:8:32-i16:16:32"), true)
        @Expect(armDl.contains("f80"), false)

        // 3) Over-aligned @C[align: 16] 4-float HFA struct still classifies as [4 x float] with alignstack(8) on AArch64 Linux,
        // and a nested wrapper around it (which carries synthetic [0 x <16 x i8>] alignment marker) remains an HFA too.
        let f = TargetAbiCodeGenFixture()
        let c = f.c
        let f32 = c.GetFloat32Ty()
        let hfaDef = c.CreateStructDef(f.pkg.name, "AlignedHfa4")
        var hfaRow = hfaDef.row
        hfaRow.isCStruct = true
        hfaRow.hasAlignment = true
        hfaRow.alignment = 16
        f.pkg.typeArena.SetDefinition(hfaDef.id, hfaRow)
        f.pkg.definitions.add(hfaDef.id)
        let hfaTy = c.GetStructTy(hfaDef, ArrayList<ArenaTypeRef>())
        hfaDef.SetType(hfaTy)
        for (idx in 0..4) {
            hfaDef.AddField("f${idx}", f32)
        }
        let wrapTy = f.CStruct("WrapAlignedHfa4", [hfaTy])

        let fnSig = c.GetFuncTy(ArrayList<ArenaTypeRef>([hfaTy, wrapTy]), c.GetUnitTy(), isCFunc: true)
        let fn = c.CreateFunction(fnSig, "take_hfa16", srcCodeIdentifier: "take_hfa16", packageName: f.pkg.name)
        fn.EnableAttr(Attribute.FOREIGN)
        let mod = f.Module(ArchType.AARCH64, OSType.LINUX)
        try {
            let _ = mod.GetArenaLLVMDeclarations().TryDeclareFunction(fn.id).getOrThrow()
            let ir = EmitAndVerify(mod)
            @Expect(ir.contains("[4 x float] alignstack(8)"), true)
            @Expect(ir.contains("byval("), false)
        } finally { mod.GetCGContext().GetCGPkgContext().Clear() }
    }
}
