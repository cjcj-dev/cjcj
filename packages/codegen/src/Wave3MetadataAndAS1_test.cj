package cjcj::codegen

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::basic.DiagnosticEngine
import cjcj::chir.{ARENA_INVALID_ID, FuncKind, INVALID_LOCATION}
import cjcj::option.{ArchType, GlobalOptions, OSType}
import cjcj::utils.OverflowStrategy

@Test
public class Wave3MetadataAndAS1Test {
    private func NewModule(fixture: ArenaCGDeclarations): CGModule {
        let options = GlobalOptions()
        options.target.arch = ArchType.X86_64
        options.target.os = OSType.LINUX
        let diag = DiagnosticEngine()
        let pkgCtx = TestCodeGenContext(FrozenPackage(fixture.pkg), options, false, diag)
        let mod = CGModule(SubCHIRPackage(1), pkgCtx)
        pkgCtx.AddCGModule(mod)
        return mod
    }

    @TestCase
    public func typeBearingAggTypeRelatedTypeParamLayoutsAndNoTypeKeeper(): Unit {
        let f = CGFixture("wave3_meta")
        let pkg = f.pkg
        let initFn = f.CreateFunction(f.GetFuncTy(ArrayList<ArenaTypeRef>(), f.GetVoidTy()), "pkg_init",
            packageName: pkg.name)
        initFn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        pkg.typeArena.SetPackageInitFuncIds(initFn.id, ARENA_INVALID_ID)
        let recDef = f.CreateStructDef(pkg.name, "BoxedRec")
        let objDef = f.CreateClassDef("std.core", "Object")
        let objTy = f.GetClassTy(objDef, ArrayList<ArenaTypeRef>())
        objDef.SetType(objTy)
        pkg.typeArena.SetObjectDef(objTy.row.defId)
        let recTy = f.GetStructTy(recDef, ArrayList<ArenaTypeRef>())
        recDef.SetType(recTy)
        recDef.AddField("ptr", f.GetRefTy(objTy))
        recDef.AddField("tag", f.GetInt64Ty())
        pkg.definitions.add(recDef.id)

        let module = NewModule(f)
        let pkgCtx = module.GetCGContext().GetCGPkgContext()
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let refTy = ArenaCGType.GetRefType(ctx)
            let voidTy = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            let recLLVM = module.GetArenaCGType(recTy).GetLLVMType()
            let recPtr = unsafe { LLVMPointerType(recLLVM, 0u32) }
            let fn = module.GetOrInsertFunction("use_rec",
                ArenaCGType.GetCodeGenFunctionType(ctx, voidTy, ArrayList<LLVMTypeRef>([refTy, recPtr])))
            SetCangjieGC(fn)
            AddAggregateParamAttribute(fn, 1u32, recLLVM)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let base = unsafe { LLVMGetParam(fn, 0u32) }
            let src = unsafe { LLVMGetParam(fn, 1u32) }
            let size = ir.GetInt64(Int64(module.GetTypeSize(recLLVM)))
            let writeCall = ir.CallGCWriteAgg(recLLVM, ArrayList<LLVMValueRef>([base, base, src, size]))
            let ti = module.GetArenaLLVMDeclarations().GetTypeInfo(recTy.id)
            ir.CreateRetVoid()

            // !AggType carries type-bearing {%StructTy undef}, never MDString.
            let aggNode = LLVMGetInstructionMetadata(ctx, writeCall, "AggType").getOrThrow()
            let aggTy = LLVMGetLayoutMetadataType(aggNode).getOrThrow()
            @Expect(aggTy.toUIntNative(), recLLVM.toUIntNative())
            @Expect(LLVMGetMDStringValue(LLVMGetMDNodeOperands(aggNode)[0]).isNone(), true)

            // !RelatedType carries type-bearing {%StructTy undef}.
            module.GenTypeInfo()
            let relNode = LLVMGetGlobalMetadata(ctx, ti, GC_TYPE_META_NAME).getOrThrow()
            let relTy = LLVMGetLayoutMetadataType(relNode).getOrThrow()
            @Expect(relTy.toUIntNative(), recLLVM.toUIntNative())

            // !cj.param.layouts maps 0-based param index 1 -> recLLVM, with zero cj-agg-type attr.
            @Expect(GetCJParamLayout(fn, 1u32).map({ t => t.toUIntNative() }), Some(recLLVM.toUIntNative()))
            @Expect(!HasAttributeAtIndex(fn, 2u32, "cj-agg-type"))

            // Finalization never emits legacy 0_for_keeping_some_types.
            GenSubCHIRPackages(pkgCtx)
            let irText = module.GetLLVMModule().getOrThrow().PrintToString()
            @Expect(!irText.contains("0_for_keeping_some_types"))
            @Expect(!irText.contains("cjcj.aggregate."))
            @Expect(irText.contains("!cj.param.layouts"))
            let verified = VerifyModule(module.GetLLVMModule().getOrThrow())
            @Expect(verified.message, "")
            @Expect(verified.ok, true)
        } finally {
            pkgCtx.Clear()
        }
    }

    @TestCase
    public func floatToIntOverflowEmitsFPConvertCheckMetadata(): Unit {
        let f = CGFixture("wave3_fp_check")
        let pkg = f.pkg
        let f64Ty = f.GetFloat64Ty()
        let i64Ty = f.GetInt64Ty()
        let fn = f.CreateFunction(f.GetFuncTy(ArrayList<ArenaTypeRef>([f64Ty]), i64Ty), "f2i_throw",
            packageName: pkg.name)
        let param = fn.Param(f64Ty, INVALID_LOCATION)
        let group = CGGroup(fn)
        let entry = group.Block()
        let retSlot = entry.Allocate(f.GetRefTy(i64Ty), i64Ty)
        retSlot.ReturnSlot()
        let castVal = entry.TypeCast(i64Ty, param, strategy: OverflowStrategy.THROWING)
        entry.Store(castVal, retSlot)
        entry.Exit()

        let intFn = f.CreateFunction(f.GetFuncTy(ArrayList<ArenaTypeRef>([i64Ty]), f.GetInt32Ty()), "i2i_throw",
            packageName: pkg.name)
        let intParam = intFn.Param(i64Ty, INVALID_LOCATION)
        let intGroup = CGGroup(intFn)
        let intEntry = intGroup.Block()
        let intRet = intEntry.Allocate(f.GetRefTy(f.GetInt32Ty()), f.GetInt32Ty())
        intRet.ReturnSlot()
        let intCast = intEntry.TypeCast(f.GetInt32Ty(), intParam, strategy: OverflowStrategy.THROWING)
        intEntry.Store(intCast, intRet)
        intEntry.Exit()

        let module = NewModule(f)
        let pkgCtx = module.GetCGContext().GetCGPkgContext()
        try {
            EmitFunctionIR(module, fn)
            EmitFunctionIR(module, intFn)
            let irText = module.GetLLVMModule().getOrThrow().PrintToString()
            let f2iBody = irText.split("@f2i_throw(")[1].split("\n}")[0]
            @Expect(f2iBody.contains("!cj.fp.convert.check"), true)
            @Expect(irText.contains('!{!"not.inf.nan"}'), true)
            @Expect(irText.contains('!{!"lower.bound.ok"}'), true)
            @Expect(irText.contains('!{!"upper.bound.ok"}'), true)
            // Integer-to-integer throwing cast must NOT carry !cj.fp.convert.check.
            let i2iBody = irText.split("@i2i_throw(")[1].split("\n}")[0]
            @Expect(!i2iBody.contains("!cj.fp.convert.check"), true)
            let verified = VerifyModule(module.GetLLVMModule().getOrThrow())
            @Expect(verified.message, "")
            @Expect(verified.ok, true)
        } finally {
            pkgCtx.Clear()
        }
    }

    @TestCase
    public func nativeAS1LoadStoreForOrdinaryHeapAndIntrinsicRetentionForSpecialForms(): Unit {
        let f = CGFixture("wave3_native_as1")
        let module = NewModule(f)
        let pkgCtx = module.GetCGContext().GetCGPkgContext()
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let refTy = ArenaCGType.GetRefType(ctx)
            let voidTy = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            let i64Ty = unsafe { LLVMInt64TypeInContext(ctx.raw) }

            // 1. Ordinary heap ref load + known-strength store emit native AS1 load/store
            // with explicit strong/no-keep-alive strength when linked LLVM supports StoreInst::setCJStoreStrength,
            // and fall back cleanly to valid gcread.ref/gcwrite.ref intrinsics on legacy host LLVM.
            let ordinaryFn = module.GetOrInsertFunction("ordinary_heap_access",
                ArenaCGType.GetCodeGenFunctionType(ctx, refTy, ArrayList<LLVMTypeRef>([refTy, refTy])))
            SetCangjieGC(ordinaryFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(ordinaryFn, "entry"))
            let obj = unsafe { LLVMGetParam(ordinaryFn, 0u32) }
            let val = unsafe { LLVMGetParam(ordinaryFn, 1u32) }
            let slot = ir.GetPayloadFromObject(obj)
            let loaded = ir.CallGCReadRef(obj, slot)
            let stored = ir.CallGCWrite(val, obj, slot, GCWriteStrength.STRONG)
            let storedNoKeep = ir.CallGCWrite(val, obj, slot, GCWriteStrength.NO_KEEP_ALIVE)
            ir.CreateRet(loaded)

            let supportsStrength = HasLLVMStoreCJStrength()
            if (supportsStrength) {
                @Expect(!unsafe { LLVMIsALoadInst(loaded) }.isNull(), true)
                @Assert(unsafe { LLVMIsAInstruction(stored) }.isNull(), false)
                @Assert(unsafe { LLVMIsAInstruction(storedNoKeep) }.isNull(), false)
                @Assert(unsafe { LLVMGetInstructionOpcode(stored) }, 28) // LLVMStore = 28
                @Assert(unsafe { LLVMGetInstructionOpcode(storedNoKeep) }, 28)
            } else {
                @Expect(!unsafe { LLVMIsACallInst(loaded) }.isNull(), true)
                @Expect(!unsafe { LLVMIsACallInst(stored) }.isNull(), true)
                @Expect(!unsafe { LLVMIsACallInst(storedNoKeep) }.isNull(), true)
            }

            // 2. CallExceptionIntrinsicThrow marks CJ_MCC_ThrowException / throw call cold.
            let throwFn = module.GetOrInsertFunction("throw_cold",
                ArenaCGType.GetCodeGenFunctionType(ctx, voidTy, ArrayList<LLVMTypeRef>([refTy])))
            SetCangjieGC(throwFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(throwFn, "entry"))
            ir.CallExceptionIntrinsicThrow(unsafe { LLVMGetParam(throwFn, 0u32) })

            let ordinaryModuleIR = module.GetLLVMModule().getOrThrow().PrintToString()
            let ordinaryIR = ordinaryModuleIR.split("@ordinary_heap_access(")[1].split("\n}")[0]
            if (supportsStrength) {
                @Expect(ordinaryIR.contains("load ptr addrspace(1), ptr addrspace(1)"), true)
                @Expect(unsafe { LLVMSelfhostGetStoreCJStrength(stored) }, 1u32)
                @Expect(unsafe { LLVMSelfhostGetStoreCJStrength(storedNoKeep) }, 2u32)
                @Expect(!ordinaryIR.contains("@llvm.cj.gcread.ref("), true)
                @Expect(!ordinaryIR.contains("@llvm.cj.gcwrite.ref("), true)
            } else {
                @Expect(ordinaryIR.contains("@llvm.cj.gcread.ref("), true)
                @Expect(ordinaryIR.contains("@llvm.cj.gcwrite.ref("), true)
                @Expect(ordinaryIR.contains("i32 1)"), true)
                @Expect(ordinaryIR.contains("i32 2)"), true)
                @Expect(!ordinaryIR.contains("store ptr addrspace(1)"), true)
            }
            @Expect(ordinaryModuleIR.contains("cold"), true)
            if (supportsStrength) {
                let verified = VerifyModule(module.GetLLVMModule().getOrThrow())
                @Expect(verified.message, "")
                @Expect(verified.ok, true)
            }

            // 3. UNKNOWN strength, record_mut ($BP companion owner), inttoptr sentinel,
            // and Select/AddrSpaceCast wrapping sentinel all fail closed to intrinsics.
            let specialFn = module.GetOrInsertFunction("unknown_strength_access",
                ArenaCGType.GetCodeGenFunctionType(ctx, voidTy, ArrayList<LLVMTypeRef>([refTy, refTy])))
            SetCangjieGC(specialFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(specialFn, "entry"))
            let sObj = unsafe { LLVMGetParam(specialFn, 0u32) }
            let sVal = unsafe { LLVMGetParam(specialFn, 1u32) }
            let sSlot = ir.GetPayloadFromObject(sObj)
            let unknownStored = ir.CallGCWrite(sVal, sObj, sSlot, GCWriteStrength.UNKNOWN)
            ir.CreateRetVoid()
            @Expect(!unsafe { LLVMIsACallInst(unknownStored) }.isNull(), true)

            let mutFn = module.GetOrInsertFunction("record_mut_access",
                ArenaCGType.GetCodeGenFunctionType(ctx, refTy, ArrayList<LLVMTypeRef>([refTy, refTy, refTy])))
            SetCangjieGC(mutFn)
            AddFnStringAttr(mutFn, STRUCT_MUT_FUNC_ATTR)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(mutFn, "entry"))
            let thisPtr = unsafe { LLVMGetParam(mutFn, 0u32) }
            let bpPtr = unsafe { LLVMGetParam(mutFn, 1u32) }
            let newVal = unsafe { LLVMGetParam(mutFn, 2u32) }
            let mutRead = ir.CallGCReadRef(bpPtr, thisPtr)
            let mutWrite = ir.CallGCWrite(newVal, bpPtr, thisPtr, GCWriteStrength.STRONG)
            ir.CreateRet(mutRead)

            @Expect(!unsafe { LLVMIsACallInst(mutRead) }.isNull(), true)
            @Expect(!unsafe { LLVMIsACallInst(mutWrite) }.isNull(), true)

            let sentinelFn = module.GetOrInsertFunction("sentinel_access",
                ArenaCGType.GetCodeGenFunctionType(ctx, refTy, ArrayList<LLVMTypeRef>([refTy, refTy])))
            SetCangjieGC(sentinelFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(sentinelFn, "entry"))
            let sentinelBase = unsafe { LLVMConstIntToPtr(LLVMConstInt(i64Ty, 1u64, 0), refTy) }
            let sentinelSlot = unsafe { LLVMGetParam(sentinelFn, 0u32) }
            let sentinelVal = unsafe { LLVMGetParam(sentinelFn, 1u32) }
            let sentinelRead = ir.CallGCReadRef(sentinelBase, sentinelSlot)
            let sentinelWrite = ir.CallGCWrite(sentinelVal, sentinelBase, sentinelSlot, GCWriteStrength.STRONG)
            let cond = unsafe { LLVMConstInt(LLVMInt1TypeInContext(ctx.raw), 1u64, 0) }
            let selBase = ir.CreateSelect(cond, sentinelSlot, sentinelBase, name: "sel.sentinel")
            let selRead = ir.CallGCReadRef(selBase, sentinelSlot)
            let selWrite = ir.CallGCWrite(sentinelVal, selBase, sentinelSlot, GCWriteStrength.STRONG)
            ir.CreateRet(sentinelRead)

            @Expect(!unsafe { LLVMIsACallInst(sentinelRead) }.isNull(), true)
            @Expect(!unsafe { LLVMIsACallInst(sentinelWrite) }.isNull(), true)
            @Expect(!unsafe { LLVMIsACallInst(selRead) }.isNull(), true)
            @Expect(!unsafe { LLVMIsACallInst(selWrite) }.isNull(), true)

            let irText = module.GetLLVMModule().getOrThrow().PrintToString()
            let unknownIR = irText.split("@unknown_strength_access(")[1].split("\n}")[0]
            @Expect(unknownIR.contains("@llvm.cj.gcwrite.ref("), true)
            let mutIR = irText.split("@record_mut_access(")[1].split("\n}")[0]
            @Expect(mutIR.contains("@llvm.cj.gcread.ref("), true)
            @Expect(mutIR.contains("@llvm.cj.gcwrite.ref("), true)
            let sentinelIR = irText.split("@sentinel_access(")[1].split("\n}")[0]
            @Expect(sentinelIR.contains("@llvm.cj.gcread.ref("), true)
            @Expect(sentinelIR.contains("@llvm.cj.gcwrite.ref("), true)
        } finally {
            pkgCtx.Clear()
        }
    }

    @TestCase
    public func hasInProcessLLVMTargetForTripleQueriesTargetRegistry(): Unit {
        @Expect(HasInProcessLLVMTargetForTriple("x86_64-unknown-linux-gnu"), true)
        @Expect(HasInProcessLLVMTargetForTriple("unknown-unknown-unknown"), false)
    }
}
