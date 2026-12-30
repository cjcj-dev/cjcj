package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{ARENA_INVALID_ID, Attribute, CHIRMode, FuncKind, INVALID_LOCATION, ModalInfo}
import cjcj::option.{ArchType, EnvironmentType, GlobalOptions, OptimizationLevel, OSType, TripleInfo}
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ModalCodeGenTest {
    private func NewModule(c: ArenaCGDeclarations, level!: OptimizationLevel = OptimizationLevel.O0,
        debug!: Bool = false): CGModule {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.target.os = OSType.LINUX
        options.target.env = EnvironmentType.GNU
        options.optimizationLevel = level
        options.enableCompileDebug = debug
        return CGModule(SubCHIRPackage(1), TestCodeGenContext(FrozenPackage(c.pkg), options, false, DiagnosticEngine()))
    }

    private func ObjectType(c: ArenaCGDeclarations): ArenaTypeRef {
        let def = c.CreateClassDef("std.core", "Object", "Object")
        let ty = c.GetClassTy(def, ArrayList<ArenaTypeRef>())
        def.SetType(ty)
        c.pkg.typeArena.SetObjectDef(def.id)
        return ty
    }

    private func RecordType(c: ArenaCGDeclarations, objectTy: ArenaTypeRef): ArenaTypeRef {
        let def = c.CreateStructDef(c.pkg.name, "Record")
        let ty = c.GetStructTy(def, ArrayList<ArenaTypeRef>())
        def.SetType(ty)
        def.AddField("ref", c.GetRefTy(objectTy))
        c.pkg.definitions.add(def.id)
        return ty
    }

    private func CheckedIR(module: CGModule): String {
        let llvm = module.GetLLVMModule().getOrThrow()
        let result = VerifyModule(llvm)
        @Expect(result.message, "")
        @Expect(result.ok, true)
        return llvm.PrintToString()
    }

    private func CheckAggregateBarrier(ir: String, local: Bool): Unit {
        let expected = if (local) { "maybe.local.write.struct" } else { "gcwrite.struct" }
        let calls = ir.split("\n").filter({ line =>
            line.contains("call void @llvm.cj.maybe.local.write.struct.") ||
            line.contains("call void @llvm.cj.gcwrite.struct.")
        }).toArray()
        @Assert(calls.size, 1)
        @Expect(calls[0].contains("@llvm.cj." + expected + ".p0.i64("), true)
        @Expect(calls[0].contains("!AggType"), true)
    }

    private func CheckMemberWrite(mode: CHIRMode, demode: Bool, local: Bool): Unit {
        let c = CGFixture("modal_member_write")
        let objectTy = ObjectType(c)
        let recordTy = RecordType(c, objectTy)
        let holder = c.CreateClassDef(c.pkg.name, "Holder")
        holder.SetSuperClassTy(objectTy)
        let holderTy = c.GetClassTy(holder, ArrayList<ArenaTypeRef>())
        holder.SetType(holderTy)
        c.pkg.definitions.add(holder.id)
        holder.AddField("record", if (demode) { recordTy } else {
            c.WithModal(recordTy, ModalInfo(mode))
        }, demode: demode)

        let owner = c.GetRefTy(c.WithModal(holderTy, ModalInfo(mode)))
        let source = c.GetRefTy(recordTy)
        let fn = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>([owner, source]), c.GetVoidTy()),
            "store_record")
        let dest = fn.Param(owner, INVALID_LOCATION)
        let value = fn.Param(source, INVALID_LOCATION)
        let block = CGGroup(fn).Block()
        block.StoreElementRef(value, dest, ArrayList<UInt64>([0u64]))
        block.Exit()

        let module = NewModule(c)
        try {
            EmitFunctionIR(module, fn)
            CheckAggregateBarrier(CheckedIR(module), local)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func ModalMemberUsesLocalAggregateBarrier(): Unit {
        CheckMemberWrite(CHIRMode.MAYBE, false, true)
    }

    @TestCase
    func DemodeMemberUsesLocalAggregateBarrier(): Unit {
        CheckMemberWrite(CHIRMode.MUST, true, true)
    }

    @TestCase
    func HeapMemberUsesOrdinaryAggregateBarrier(): Unit {
        CheckMemberWrite(CHIRMode.NONE, true, false)
    }

    @TestCase
    func LocalArrayLiteralUsesLocalAggregateBarrier(): Unit {
        let c = CGFixture("local_array_literal")
        let record = RecordType(c, ObjectType(c))
        let array = c.GetRefTy(c.GetRawArrayTy(record, modal: ModalInfo(CHIRMode.MUST)))
        let source = c.GetRefTy(record)
        let fn = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>([array, source]), c.GetVoidTy()),
            "init_array")
        let dest = fn.Param(array, INVALID_LOCATION)
        let value = fn.Param(source, INVALID_LOCATION)
        let block = CGGroup(fn).Block()
        block.RawArrayLiteralInit(c.GetUnitTy(), dest, [value])
        block.Exit()

        let module = NewModule(c)
        try {
            EmitFunctionIR(module, fn)
            CheckAggregateBarrier(CheckedIR(module), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func LocalEnumUsesResultRegionForAllocationAndPayload(): Unit {
        let c = CGFixture("local_enum_constructor")
        let record = RecordType(c, ObjectType(c))
        let choice = c.CreateEnumDef(c.pkg.name, "Choice")
        let plainTy = c.GetEnumTy(choice, ArrayList<ArenaTypeRef>())
        choice.SetType(plainTy)
        choice.AddCtor("Empty", ArrayList<ArenaTypeRef>())
        choice.AddCtor("First", ArrayList<ArenaTypeRef>([record]))
        choice.AddCtor("Second", ArrayList<ArenaTypeRef>([record]))
        c.pkg.definitions.add(choice.id)
        let enumTy = c.WithModal(plainTy, ModalInfo(CHIRMode.MUST))
        let fn = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>([record]), c.GetVoidTy()),
            "make_choice")
        let value = fn.Param(record, INVALID_LOCATION)
        let block = CGGroup(fn).Block()
        let tag = block.Constant(c.GetUInt32Ty(), 1u64)
        block.Tuple(enumTy, [tag, value])
        block.Exit()

        let module = NewModule(c, level: OptimizationLevel.O2)
        try {
            EmitFunctionIR(module, fn)
            let ir = CheckedIR(module)
            @Expect(ir.contains("call noalias ptr addrspace(1) @llvm.cj.malloc.local.object("), true)
            CheckAggregateBarrier(ir, true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    private func CheckBox(sourceMode: CHIRMode, targetMode: CHIRMode, local: Bool): Unit {
        let c = CGFixture("result_directed_box")
        let objectTy = ObjectType(c)
        let source = c.WithModal(RecordType(c, objectTy), ModalInfo(sourceMode))
        let target = c.GetRefTy(c.WithModal(objectTy, ModalInfo(targetMode)))
        let module = NewModule(c)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let ref = ArenaCGType.GetRefType(ctx)
            let layout = module.GetArenaCGType(source).GetLLVMType()
            let fn = module.GetOrInsertFunction("box_record", ArenaCGType.GetCodeGenFunctionType(ctx, ref,
                ArrayList<LLVMTypeRef>([layout])))
            SetCangjieGC(fn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let box = CastValueToType(ir, unsafe { LLVMGetParam(fn, 0u32) }, source, target, ref)
            let alloc = if (local) { "llvm.cj.malloc.local.object" } else { "llvm.cj.malloc.object" }
            @Expect(ir.DirectCalleeName(box), alloc)
            ir.CreateRet(box)
            CheckAggregateBarrier(CheckedIR(module), local)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func HeapValueBoxesInResultRegion(): Unit {
        CheckBox(CHIRMode.NONE, CHIRMode.MUST, true)
    }

    @TestCase
    func ModalValueBoxesOnHeapForHeapResult(): Unit {
        CheckBox(CHIRMode.MUST, CHIRMode.NONE, false)
    }

    private func CheckInvokeWriteback(mode: CHIRMode, isMut: Bool, expected: String): Unit {
        let c = CGFixture("invoke_writeback")
        let receiverType = c.WithModal(c.GetGenericTy("T"), ModalInfo(mode))
        let module = NewModule(c)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let ref = ArenaCGType.GetRefType(ctx)
            let fn = module.GetOrInsertFunction("write_back", ArenaCGType.GetCodeGenFunctionType(ctx,
                unsafe { LLVMVoidTypeInContext(ctx.raw) }, ArrayList<LLVMTypeRef>([ref, ref])))
            SetCangjieGC(fn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let receiver = unsafe { LLVMGetParam(fn, 0u32) }
            let owner = unsafe { LLVMGetParam(fn, 1u32) }
            ir.GetCGContext().SetBoxedValueMap(receiver, ir.GetPayloadFromObject(owner))
            GenIRToUnboxResult(ir, receiver, receiverType, isMut)
            ir.CreateRetVoid()
            let calls = CheckedIR(module).split("\n").filter({ line =>
                line.contains("call void @llvm.cj.maybe.local.write.generic(") ||
                line.contains("call void @llvm.cj.gcwrite.generic(")
            }).toArray()
            if (expected.isEmpty()) {
                @Expect(calls.size, 0)
            } else {
                @Assert(calls.size, 1)
                // The original object's base and the boxed receiver remain separate operands.
                @Expect(calls[0].contains("@" + expected + "(ptr addrspace(1) %1,"), true)
                @Expect(calls[0].contains("ptr addrspace(1) %0, i32"), true)
            }
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func MutatingInvokePreservesLocalWriteback(): Unit {
        CheckInvokeWriteback(CHIRMode.MAYBE, true, "llvm.cj.maybe.local.write.generic")
    }

    @TestCase
    func MutatingInvokeKeepsHeapWriteback(): Unit {
        CheckInvokeWriteback(CHIRMode.NONE, true, "llvm.cj.gcwrite.generic")
    }

    @TestCase
    func NonMutatingInvokeSkipsWriteback(): Unit {
        CheckInvokeWriteback(CHIRMode.MUST, false, "")
    }

    @TestCase
    func DebugCallCopiesAndWritesBackLocalReceiver(): Unit {
        let c = CGFixture("debug_local_receiver")
        let objectTy = ObjectType(c)
        let box = c.CreateStructDef(c.pkg.name, "Record")
        let t = c.GetGenericTy("T")
        box.AddGenericTypeParam(t)
        box.SetType(c.GetStructTy(box, ArrayList<ArenaTypeRef>([t])))
        box.AddField("value", t)
        c.pkg.definitions.add(box.id)
        let concrete = c.GetStructTy(box, ArrayList<ArenaTypeRef>([c.GetRefTy(objectTy)]))
        let receiver = c.GetRefTy(c.WithModal(concrete, ModalInfo(CHIRMode.MUST)))
        let signature = c.GetFuncTy(ArrayList<ArenaTypeRef>([receiver]), c.GetVoidTy())
        let method = c.CreateFunction(signature, "mutate", packageName: c.pkg.name)
        box.AddMethod(method)
        method.EnableAttr(Attribute.MUT)
        method.Param(receiver, INVALID_LOCATION)
        CGGroup(method).Block().Exit()
        let caller = c.CreateFunction(signature, "call_mutate", packageName: c.pkg.name)
        let value = caller.Param(receiver, INVALID_LOCATION)
        let block = CGGroup(caller).Block()
        let call = block.Apply(c.GetUnitTy(), method, args: [value])
        block.group.body.SetExprPayload(call.id, [0u64, UInt64(receiver.id), 0u64])
        block.Exit()

        let packageInit = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>(), c.GetVoidTy()), "package_init",
            packageName: c.pkg.name)
        packageInit.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        c.pkg.typeArena.SetPackageInitFuncIds(packageInit.id, ARENA_INVALID_ID)
        let module = NewModule(c, debug: true)
        let ctx = module.GetCGContext()
        let part = ctx.GetSubCHIRPackage()
        part.AddFunction(method)
        part.AddFunction(caller)
        let pkgCtx = ctx.GetCGPkgContext()
        pkgCtx.AddCGModule(module)
        try {
            GenSubCHIRPackages(pkgCtx)
            let ir = CheckedIR(module)
            let writes = ir.split("\n").filter({ line => line.contains("call void @llvm.cj.maybe.local.write.struct.") })
                .toArray()
            @Assert(writes.size, 2)
            for (write in writes) { @Expect(write.contains("!AggType"), true) }
            @Expect(ir.contains("call void @llvm.cj.gcwrite.struct."), false)
        } finally {
            pkgCtx.Clear()
        }
    }

    @TestCase
    func CallGCReadGenericPromotesInvokeAndLocalMallocBase(): Unit {
        let c = CGFixture("gcread_generic_invoke_local")
        let module = NewModule(c)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let i8Ptr = unsafe { LLVMPointerType(LLVMInt8TypeInContext(ctx.raw), 0u32) }
            let i32Ty = unsafe { LLVMInt32TypeInContext(ctx.raw) }
            let voidTy = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            let fn = module.GetOrInsertFunction("read_in_try",
                ArenaCGType.GetCodeGenFunctionType(ctx, voidTy, ArrayList<LLVMTypeRef>([i8Ptr, i32Ty])))
            SetCangjieGC(fn)
            let pers = module.GetOrInsertFunction("__cj_personality_v0",
                unsafe { LLVMFunctionType(i32Ty, CPointer<LLVMTypeRef>(), 0u32, 1) })
            unsafe { LLVMSetPersonalityFn(fn, pers) }
            let entry = ir.CreateEntryBasicBlock(fn, "entry")
            ir.SetInsertPoint(entry)
            let blocks = ir.CreateAndInsertBasicBlocks(ArrayList<String>(["cont", "lpad"]))
            let cont = blocks[0]
            let lpad = blocks[1]
            let ti = unsafe { LLVMGetParam(fn, 0u32) }
            let sz = unsafe { LLVMGetParam(fn, 1u32) }
            let baseObj = ir.CreateIntrinsicCallNoInvoke("llvm.cj.malloc.local.object",
                ArrayList<LLVMTypeRef>(), ArrayList<LLVMValueRef>([ti, sz]), name: "local.base")
            let allocaDecl = ir.GetOrInsertIntrinsicDeclaration(ALLOCA_GENERIC_INTRINSIC_NAME)
            let destInvoke = ir.CreateInvoke(allocaDecl, unsafe { LLVMGlobalGetValueType(allocaDecl) },
                cont, lpad, ArrayList<LLVMValueRef>([ti, sz]), name: "dest.box")
            ir.SetInsertPoint(cont)
            let srcPayload = ir.GetPayloadFromObject(baseObj)
            let _ = ir.CallGCReadGeneric(destInvoke, baseObj, srcPayload, sz)
            ir.CreateRetVoid()
            ir.SetInsertPoint(lpad)
            let lp = ir.CreateLandingPad(1u32)
            ir.AddLandingPadCatchAllClause(lp)
            ir.CreateRetVoid()
            @Expect(ir.DirectCalleeName(destInvoke), "llvm.cj.alloca.local.generic")
            let irText = CheckedIR(module)
            @Expect(irText.contains("invoke ptr addrspace(1) @llvm.cj.alloca.local.generic("), true)
            @Expect(irText.contains("invoke ptr addrspace(1) @llvm.cj.alloca.generic("), false)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }
}
