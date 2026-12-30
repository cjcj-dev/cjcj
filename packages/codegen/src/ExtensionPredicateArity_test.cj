package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{Attribute, ChirTypeId, CustomDefKind}
import cjcj::option.{ArchType, GlobalOptions, OSType}
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ExtensionPredicateArityTest {
    @TestCase
    func repeatedGenericTypeArgsNeedWhereCondition(): Unit {
        let distinct = ArrayList<ChirTypeId>()
        distinct.add(ChirTypeId(3u32))
        distinct.add(ChirTypeId(4u32))
        @Expect(HasRepeatedTypeArgIds(distinct), false)
        let repeated = ArrayList<ChirTypeId>()
        repeated.add(ChirTypeId(3u32))
        repeated.add(ChirTypeId(3u32))
        @Expect(HasRepeatedTypeArgIds(repeated), true)
        @Expect(HasRepeatedTypeArgIds(ArrayList<ChirTypeId>()), false)
    }

    @TestCase
    func functionTypeArgsMapToRuntimeSignatureSlots(): Unit {
        // CHIR stores (P0, P1) -> R as [P0, P1, R]; the runtime TypeInfo stores [R, P0, P1].
        @Expect(GetRuntimeFuncTypeArgIndex(0, 3), 1)
        @Expect(GetRuntimeFuncTypeArgIndex(1, 3), 2)
        @Expect(GetRuntimeFuncTypeArgIndex(2, 3), 0)
        // () -> R has only the return slot.
        @Expect(GetRuntimeFuncTypeArgIndex(0, 1), 0)
    }

    @TestCase
    func getAlignZeroExtendsByteAlignment(): Unit {
        let chir = CGFixture("get_align_zext_pkg")
        let t = chir.GetGenericTy("T")
        let opts = GlobalOptions()
        opts.target.os = OSType.LINUX
        opts.target.arch = ArchType.X86_64
        let pkgCtx = TestCodeGenContext(FrozenPackage(chir.pkg), opts, false, DiagnosticEngine())
        try {
            let mod = CGModule(SubCHIRPackage(1, index: 0), pkgCtx)
            let llvmCtx = mod.GetLLVMContext()
            let i64Ty = unsafe { LLVMInt64TypeInContext(llvmCtx.raw) }
            let arenaFn = chir.CreateFunction(
                chir.GetFuncTy(ArrayList<ArenaTypeRef>(), chir.GetInt64Ty()), "test_get_align")
            let cgFn = mod.GetOrInsertCGFunction(arenaFn)
            let tiPtrTy = ArenaCGType.GetOrCreateTypeInfoPtrType(llvmCtx)
            let dummyTi = GetOrInsertCodeGenGlobal(mod, "dummy.ti", ArenaCGType.GetOrCreateTypeInfoType(llvmCtx))
            cgFn.genericParamsMap[t.id] = { _: IRBuilder2 => unsafe { LLVMConstBitCast(dummyTi, tiPtrTy) } }
            try (builder = IRBuilder2(mod)) {
                let entry = builder.CreateEntryBasicBlock(cgFn.GetRawFunction(), "entry")
                builder.SetInsertPoint(entry)
                builder.cgFunction = Some(cgFn)
                let alignVal = builder.GetAlign(t, i64Ty)
                builder.CreateRet(alignVal)
            }
            let ir = mod.GetLLVMModule().getOrThrow().PrintToString()
            @Expect(ir.contains("zext i8"), true)
            @Expect(ir.contains("sext i8"), false)
        } finally {
            pkgCtx.Clear()
        }
    }

    @TestCase
    func runtimeTypeArgExtractionUsesSuperTypeInfoAndVArrayLength(): Unit {
        let chir = CGFixture("runtime_ti_extract_pkg")
        let t = chir.GetGenericTy("T")
        let u = chir.GetGenericTy("U")
        let rawArrTy = chir.GetRawArrayTy(t)
        let varr4Ty = chir.GetVArrayTy(t, 4u64)
        let cptrTy = chir.GetCPointerTy(t)
        let cfuncTy = chir.GetFuncTy(ArrayList<ArenaTypeRef>([t, chir.GetInt64Ty()]), u, isCFunc: true)

        @Expect(UsesSuperTypeInfoAsElementArg(rawArrTy), true)
        @Expect(UsesSuperTypeInfoAsElementArg(varr4Ty), true)
        @Expect(UsesSuperTypeInfoAsElementArg(cptrTy), true)
        @Expect(UsesSuperTypeInfoAsElementArg(cfuncTy), false)

        let wrapperDef = chir.CreateClassDef("runtime_ti_extract_pkg", "Wrap")
        let wParam = chir.GetGenericTy("W")
        wrapperDef.AddGenericTypeParam(wParam)
        wrapperDef.SetType(chir.GetClassTy(wrapperDef, ArrayList<ArenaTypeRef>([wParam])))
        wrapperDef.EnableAttr(Attribute.IMPORTED)
        chir.pkg.definitions.add(wrapperDef.id)

        let ifaceDef = chir.CreateClassDef("runtime_ti_extract_pkg", "Marker", isClass: false)
        let iParam = chir.GetGenericTy("E")
        ifaceDef.AddGenericTypeParam(iParam)
        ifaceDef.SetType(chir.GetClassTy(ifaceDef, ArrayList<ArenaTypeRef>([iParam])))
        chir.pkg.definitions.add(ifaceDef.id)

        // extend<T> Wrap<VArray<T, $4>> <: Marker<T>
        let extVArr = chir.Nominal(CustomDefKind.TYPE_EXTEND, "runtime_ti_extract_pkg", "ExtWrapVArr4")
        extVArr.AddGenericTypeParam(t)
        extVArr.SetType(chir.GetClassTy(wrapperDef, ArrayList<ArenaTypeRef>([varr4Ty])))
        extVArr.AddImplementedInterfaceTy(chir.GetClassTy(ifaceDef, ArrayList<ArenaTypeRef>([t])))
        chir.pkg.definitions.add(extVArr.id)

        // extend<T> RawArray<T> <: Marker<T> with a method so GenerateOuterTiFn is emitted.
        let extRawArr = chir.Nominal(CustomDefKind.TYPE_EXTEND, "runtime_ti_extract_pkg", "ExtRawArr")
        let t2 = chir.GetGenericTy("T2")
        let rawArrT2 = chir.GetRawArrayTy(t2)
        let markerT2 = chir.GetClassTy(ifaceDef, ArrayList<ArenaTypeRef>([t2]))
        extRawArr.AddGenericTypeParam(t2)
        extRawArr.SetType(rawArrT2)
        extRawArr.AddImplementedInterfaceTy(markerT2)
        let rawMethod = chir.CreateFunction(
            chir.GetFuncTy(ArrayList<ArenaTypeRef>([rawArrT2]), chir.GetVoidTy()), "raw_arr_marker_fn",
            packageName: "runtime_ti_extract_pkg")
        extRawArr.AddMethod(rawMethod)
        extRawArr.SetDispatch(markerT2, [("m", rawMethod)])
        chir.pkg.definitions.add(extRawArr.id)

        let opts = GlobalOptions()
        opts.target.os = OSType.LINUX
        opts.target.arch = ArchType.X86_64
        let pkgCtx = TestCodeGenContext(FrozenPackage(chir.pkg), opts, false, DiagnosticEngine())
        try {
            let mod = CGModule(SubCHIRPackage(1, index: 0), pkgCtx)
            mod.GetCGContext().GetSubCHIRPackage().chirCustomDefs.add(extVArr)
            mod.GetCGContext().GetSubCHIRPackage().chirCustomDefs.add(extRawArr)
            GenerateInterfaceExtensionDefs(mod)

            // Also directly test LoadRuntimeTypeArgFromTypeInfo on RawArray, VArray, CPointer, and CFunc.
            let llvmCtx = mod.GetLLVMContext()
            let tiPtrTy = ArenaCGType.GetOrCreateTypeInfoPtrType(llvmCtx)
            let fnTy = ArenaCGType.GetCodeGenFunctionType(llvmCtx, tiPtrTy, ArrayList<LLVMTypeRef>([tiPtrTy]))
            let fn = mod.GetOrInsertFunction("test_extract_args", fnTy)
            try (builder = IRBuilder2(mod)) {
                let entry = builder.CreateEntryBasicBlock(fn, "entry")
                builder.SetInsertPoint(entry)
                let p = unsafe { LLVMGetParam(fn, 0u32) }
                let _ = LoadRuntimeTypeArgFromTypeInfo(builder, rawArrTy, p, 0, prefix: "ra")
                let _ = LoadRuntimeTypeArgFromTypeInfo(builder, varr4Ty, p, 0, prefix: "va")
                let _ = LoadRuntimeTypeArgFromTypeInfo(builder, cptrTy, p, 0, prefix: "cp")
                let cfRet = LoadRuntimeTypeArgFromTypeInfo(builder, cfuncTy, p, 2, prefix: "cf_ret")
                let _ = LoadRuntimeTypeArgFromTypeInfo(builder, cfuncTy, p, 0, prefix: "cf_p0")
                builder.CreateRet(cfRet)
            }

            let moduleHandle = mod.GetLLVMModule().getOrThrow()
            @Assert(VerifyModule(moduleHandle).ok)
            let ir = moduleHandle.PrintToString()
            // VArray length check reads fieldNumIndex (3) and compares against 4, then reads superTypeInfoIndex (14).
            @Expect(ir.contains("i32 0, i32 3"), true)
            @Expect(ir.contains("icmp eq i16"), true)
            @Expect(ir.contains(", 4"), true)
            @Expect(ir.contains("i32 0, i32 14"), true)
            // OuterTiFn for extend<T> RawArray<T> <: Marker<T> reads superTypeInfoIndex (14) instead of typeArgsIndex (12).
            @Expect(ir.contains("_GetOuterTiFn"), true)
            @Expect(ir.contains("path_elem"), true)
            // CFunc maps CHIR arg 2 (return) -> runtime slot 0 and CHIR arg 0 (param 0) -> runtime slot 1.
            @Expect(ir.contains("cf_ret_ti"), true)
            @Expect(ir.contains("cf_p0_ti"), true)
        } finally {
            pkgCtx.Clear()
        }
    }
}
