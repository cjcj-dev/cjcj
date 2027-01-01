package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.*
import cjcj::option.{ArchType, GlobalOptions, OptimizationLevel, TripleInfo}
import cjcj::utils.OverflowStrategy
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
public class CodeGenPerfOptimizationsTest {
    private func NewModule(builder: ArenaCGDeclarations, level!: OptimizationLevel = OptimizationLevel.O2): CGModule {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.optimizationLevel = level
        return CGModule(SubCHIRPackage(1),
            TestCodeGenContext(FrozenPackage(builder.pkg), options, false, DiagnosticEngine()))
    }

    private func MakeFnType(result: LLVMTypeRef, params: Array<LLVMTypeRef>): LLVMTypeRef {
        if (params.isEmpty()) {
            return unsafe { LLVMFunctionType(result, CPointer<LLVMTypeRef>(), 0u32, 0) }
        }
        var fnTy = LLVMNullType()
        try (storage = LibC.malloc<LLVMTypeRef>(count: params.size).asResource()) {
            for (i in 0..params.size) {
                unsafe { (storage.value + i).write(params[i]) }
            }
            fnTy = unsafe { LLVMFunctionType(result, storage.value, UInt32(params.size), 0) }
        }
        return fnTy
    }

    private func MakeNamedStruct(ctx: LLVMContextRef, name: String, fields: Array<LLVMTypeRef>): LLVMTypeRef {
        var ty = LLVMNullType()
        try (cname = unsafe { LibC.mallocCString(name) }.asResource()) {
            ty = unsafe { LLVMStructCreateNamed(ctx, cname.value) }
        }
        if (!fields.isEmpty()) {
            SetStructTypeBody(ty, ArrayList<LLVMTypeRef>(fields))
        }
        return ty
    }

    @TestCase
    public func getTypeNameFastPathMatchesPrimitiveStructAndPointerTypes(): Unit {
        let c = CGFixture("type_name_fastpath")
        let sDef = c.CreateStructDef("type_name_fastpath", "Pair")
        let sTy = c.GetStructTy(sDef, ArrayList<ArenaTypeRef>())
        sDef.SetType(sTy)
        sDef.AddField("a", c.GetInt64Ty())
        sDef.AddField("b", c.GetInt32Ty())
        c.pkg.definitions.add(sDef.id)

        let module = NewModule(c)
        try {
            @Expect(GetTypeName(module.GetArenaCGType(c.GetBoolTy())), "i1")
            @Expect(GetTypeName(module.GetArenaCGType(c.GetInt8Ty())), "i8")
            @Expect(GetTypeName(module.GetArenaCGType(c.GetUInt16Ty())), "i16")
            @Expect(GetTypeName(module.GetArenaCGType(c.GetInt32Ty())), "i32")
            @Expect(GetTypeName(module.GetArenaCGType(c.GetInt64Ty())), "i64")
            @Expect(GetTypeName(module.GetArenaCGType(c.TypeAt(c.pkg.typeArena.GetFloat16Ty()))), "half")
            @Expect(GetTypeName(module.GetArenaCGType(c.GetFloat32Ty())), "float")
            @Expect(GetTypeName(module.GetArenaCGType(c.GetFloat64Ty())), "double")
            @Expect(GetTypeName(module.GetArenaCGType(c.GetUnitTy())), "Unit")

            let structName = GetTypeName(module.GetArenaCGType(sTy))
            @Expect(structName.contains("Pair"), true)
            let refToStructName = GetTypeName(module.GetArenaCGType(c.GetRefTy(sTy)))
            @Expect(refToStructName, structName)
            @Expect(IntegerTypeName(128u32), "i128")
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func cachedOverflowIntrinsicsAndExceptionHelpersResetAcrossModules(): Unit {
        let c = CGFixture("overflow_cache")
        let i64 = c.GetInt64Ty()
        let i32 = c.GetInt32Ty()
        let u64 = c.GetUInt64Ty()
        let fn1 = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>([i64, i64, i32, u64]), i64), "ov1",
            srcCodeIdentifier: "ov1", packageName: "overflow_cache")
        let p0 = fn1.Param(i64, FixtureLocation(1))
        let p1 = fn1.Param(i64, FixtureLocation(1))
        let p2 = fn1.Param(i32, FixtureLocation(1))
        let p3 = fn1.Param(u64, FixtureLocation(1))
        let body1 = FixtureBody(fn1)
        let b1 = body1.Entry()
        let ret1 = b1.Allocate(c.GetRefTy(i64), i64)
        ret1.ReturnSlot()
        let a1 = b1.Binary(ExprKind.ADD, i64, p0, p1, overflowStrategy: OverflowStrategy.THROWING)
        let a2 = b1.Binary(ExprKind.ADD, i64, a1, p1, overflowStrategy: OverflowStrategy.THROWING)
        let s1 = b1.Binary(ExprKind.SUB, i64, a2, p0, overflowStrategy: OverflowStrategy.THROWING)
        let m1 = b1.Binary(ExprKind.MUL, i64, s1, p1, overflowStrategy: OverflowStrategy.THROWING)
        let n1Val = body1.body.CreateValue(ARENA_LOCAL, i64.id)
        let n1Expr = body1.body.AppendExpr(b1.id, ExprKind.NEG, [m1.value], result: n1Val,
            payload: [3u64])
        let n1 = CGOperand(body1.body, n1Val, expr: n1Expr)
        let _ = b1.Binary(ExprKind.ADD, i32, p2, p2, overflowStrategy: OverflowStrategy.THROWING)
        let _ = b1.Binary(ExprKind.ADD, u64, p3, p3, overflowStrategy: OverflowStrategy.THROWING)
        b1.Store(n1, ret1)
        b1.Exit()

        let fn2 = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>([i64, i64]), i64), "ov2",
            srcCodeIdentifier: "ov2", packageName: "overflow_cache")
        let q0 = fn2.Param(i64, FixtureLocation(2))
        let q1 = fn2.Param(i64, FixtureLocation(2))
        let b2 = FixtureBody(fn2).Entry()
        let ret2 = b2.Allocate(c.GetRefTy(i64), i64)
        ret2.ReturnSlot()
        let r = b2.Binary(ExprKind.ADD, i64, q0, q1, overflowStrategy: OverflowStrategy.THROWING)
        b2.Store(r, ret2)
        b2.Exit()

        let arena = FrozenPackage(c.pkg)
        let part = SubCHIRPackage(1)
        part.AddFunction(fn1)
        part.AddFunction(fn2)
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.optimizationLevel = OptimizationLevel.O2
        let module = CGModule(part, TestCodeGenContext(arena, options, false, DiagnosticEngine()))
        try {
            @Expect(EmitFunctionIR(module, fn1).isSome(), true)
            @Expect(EmitFunctionIR(module, fn2).isSome(), true)
            let llvm1 = module.GetLLVMModule().getOrThrow()
            let v1 = VerifyModule(llvm1)
            @Expect(v1.message, "")
            @Assert(v1.ok)
            let ir1 = llvm1.PrintToString()
            @Expect(ir1.contains("@llvm.sadd.with.overflow.i64"), true)
            @Expect(ir1.contains("@llvm.ssub.with.overflow.i64"), true)
            @Expect(ir1.contains("@llvm.smul.with.overflow.i64"), true)
            @Expect(ir1.contains("@llvm.sadd.with.overflow.i32"), true)
            @Expect(ir1.contains("@llvm.uadd.with.overflow.i64"), true)
            @Expect(ir1.contains("@llvm.expect.i1"), true)
            // Negative control: ResetLLVMModule must invalidate cached intrinsics and cold helpers
            // so emitting into a fresh module never references values from the old module.
            let fresh = LLVMModuleHandle.Create("overflow_cache_reset", module.GetLLVMContext())
            fresh.SetDataLayout(CGModule.GetDataLayoutString(options.target))
            fresh.SetTargetTriple(CGModule.GetTargetTripleString(options.target))
            module.ResetLLVMModule(fresh)
            try (ir = IRBuilder2(module)) {
                let i1Ty = unsafe { LLVMInt1TypeInContext(ir.GetLLVMContext().raw) }
                let voidTy = unsafe { LLVMVoidTypeInContext(ir.GetLLVMContext().raw) }
                let checkFn = module.GetOrInsertFunction("after_reset_check", MakeFnType(voidTy, [i1Ty]))
                let entry = ir.CreateEntryBasicBlock(checkFn, "entry")
                ir.SetInsertPoint(entry)
                let _ = ir.GenerateCallExpectFunction(unsafe { LLVMGetParam(checkFn, 0u32) }, ir.GetFalse())
                ir.CreateOverflowOrArithmeticException("add")
            }
            let llvm2 = module.GetLLVMModule().getOrThrow()
            let v2 = VerifyModule(llvm2)
            @Expect(v2.message, "")
            @Assert(v2.ok)
            let ir2 = llvm2.PrintToString()
            @Expect(ir2.contains("@llvm.expect.i1"), true)
            @Expect(ir2.contains("rt$CreateOverflowException_msg.cold."), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func homePlanElidesNestedStructCopiesAndTryGetContainedTypeAtBoundsChecks(): Unit {
        let c = CGFixture("home_struct_fastpath")
        let i64 = c.GetInt64Ty()
        let boolTy = c.GetBoolTy()
        let vecDef = c.CreateStructDef("home_struct_fastpath", "Vec3")
        let vecTy = c.GetStructTy(vecDef, ArrayList<ArenaTypeRef>())
        vecDef.SetType(vecTy)
        vecDef.AddField("x", i64)
        vecDef.AddField("y", i64)
        vecDef.AddField("z", i64)
        c.pkg.definitions.add(vecDef.id)

        let boxDef = c.CreateStructDef("home_struct_fastpath", "Box2")
        let boxTy = c.GetStructTy(boxDef, ArrayList<ArenaTypeRef>())
        boxDef.SetType(boxTy)
        boxDef.AddField("a", vecTy)
        boxDef.AddField("b", vecTy)
        boxDef.AddField("w", i64)
        c.pkg.definitions.add(boxDef.id)

        let tupleTy = c.GetTupleTy(ArrayList<ArenaTypeRef>([i64, boolTy]))

        let fn = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>([boolTy, i64]), boxTy), "buildBox",
            srcCodeIdentifier: "buildBox", packageName: "home_struct_fastpath")
        let cond = fn.Param(boolTy, FixtureLocation(1))
        let val = fn.Param(i64, FixtureLocation(1))
        let body = FixtureBody(fn)
        let entry = body.Entry()
        let arithBB = body.Block()
        let joinBB = body.Block()
        let ret = entry.Allocate(c.GetRefTy(boxTy), boxTy)
        ret.ReturnSlot()
        let localBox = entry.Allocate(c.GetRefTy(boxTy), boxTy)
        let v1 = entry.Tuple(vecTy, [val, val, val])
        let v2 = entry.Tuple(vecTy, [val, val, val])
        let boxed = entry.Tuple(boxTy, [v1, v2, val])
        entry.Store(boxed, localBox)
        body.body.AppendExpr(entry.id, ExprKind.BRANCH,
            [cond.value, body.body.ReadBlock(arithBB.id).value, body.body.ReadBlock(joinBB.id).value], payload: [0u64])

        // Pure arithmetic block has no APPLY/TUPLE/LOAD and exercises early skip.
        let _ = arithBB.Binary(ExprKind.ADD, i64, val, val, overflowStrategy: OverflowStrategy.WRAPPING)
        arithBB.Jump(joinBB)

        let loaded = joinBB.Load(boxTy, localBox)
        joinBB.Store(loaded, ret)
        joinBB.Exit()

        let arena = FrozenPackage(c.pkg)
        let optionsO2 = GlobalOptions()
        optionsO2.target = TripleInfo()
        optionsO2.target.arch = ArchType.X86_64
        optionsO2.optimizationLevel = OptimizationLevel.O2
        let partO2 = SubCHIRPackage(1)
        partO2.AddFunction(fn)
        let modO2 = CGModule(partO2, TestCodeGenContext(arena, optionsO2, false, DiagnosticEngine()))
        try {
            let boxCG = modO2.GetArenaCGType(boxTy)
            @Expect(boxCG.TryGetContainedTypeAt(0u64).isSome(), true)
            @Expect(boxCG.TryGetContainedTypeAt(2u64).isSome(), true)
            @Expect(boxCG.TryGetContainedTypeAt(3u64).isNone(), true)
            let tupleCG = modO2.GetArenaCGType(tupleTy)
            @Expect(tupleCG.TryGetContainedTypeAt(0u64).isSome(), true)
            @Expect(tupleCG.TryGetContainedTypeAt(1u64).isSome(), true)
            @Expect(tupleCG.TryGetContainedTypeAt(2u64).isNone(), true)

            @Expect(EmitFunctionIR(modO2, fn).isSome(), true)
            let llvmO2 = modO2.GetLLVMModule().getOrThrow()
            let verified = VerifyModule(llvmO2)
            @Expect(verified.message, "")
            @Assert(verified.ok)
            let irO2 = llvmO2.PrintToString()
            // Nested Vec3 temporaries are placed directly into localBox, leaving no extra Vec3 allocas.
            @Expect(irO2.contains(" = alloca %record.home_struct_fastpath:Vec3"), false)
        } finally {
            modO2.Clear()
            modO2.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func coldRaiseOutlinerDedupsIdenticalAndSeparatesDistinctParamLayouts(): Unit {
        let builder = CGFixture("cold_raise_perf")
        let module = NewModule(builder)
        try (ir = IRBuilder2(module)) {
            let ctx = ir.GetLLVMContext().raw
            let i64 = unsafe { LLVMInt64TypeInContext(ctx) }
            let i32 = unsafe { LLVMInt32TypeInContext(ctx) }
            let voidTy = unsafe { LLVMVoidTypeInContext(ctx) }
            let i8Ptr1 = unsafe { LLVMPointerType(LLVMInt8TypeInContext(ctx), 1u32) }
            let recA = MakeNamedStruct(ctx, "record.cold_raise_perf:RecA", [i64, i64])
            let recB = MakeNamedStruct(ctx, "record.cold_raise_perf:RecB", [i64, i32])
            let ptrA = unsafe { LLVMPointerType(recA, 0u32) }
            let ptrB = unsafe { LLVMPointerType(recB, 0u32) }
            let readPtr = module.GetOrInsertFunction("cold.perf.read", MakeFnType(i64, [ptrA, i64, i64, i32]))
            let ctor = module.GetOrInsertFunction("cold.perf.ctor", MakeFnType(i8Ptr1, [i64]))
            let throwFn = module.GetOrInsertFunction("llvm.cj.throw.exception", MakeFnType(voidTy, [i8Ptr1]))
            AddFnAttr(throwFn, "noreturn")

            let buildParent = { name: String, recPtrTy: LLVMTypeRef, layoutTy: LLVMTypeRef =>
                let fn = module.GetOrInsertFunction(name, MakeFnType(voidTy, [i64, i64, i32, recPtrTy]))
                SetCangjieGC(fn)
                SetCJParamLayout(fn, 3u32, layoutTy)
                let entry = ir.CreateBasicBlockAtEnd(fn, "entry")
                let raiseBB = ir.CreateBasicBlockAtEnd(fn, "raise")
                let exitBB = ir.CreateBasicBlockAtEnd(fn, "exit")
                ir.SetInsertPoint(entry)
                let scratch = ir.CreateEntryAlloca(i64, name: "scratch")
                let cond = ir.CreateICmp(LLVMIntPredicate.EQ, unsafe { LLVMGetParam(fn, 0u32) },
                    unsafe { LLVMConstInt(i64, 0u64, 0) })
                ir.CreateCondBr(cond, raiseBB, exitBB)

                ir.SetInsertPoint(raiseBB)
                let _ = ir.CreateStore(unsafe { LLVMGetParam(fn, 1u32) }, scratch)
                let loaded = ir.CreateLoad(i64, scratch)
                let v = ir.CreateCall(readPtr, MakeFnType(i64, [ptrA, i64, i64, i32]),
                    ArrayList<LLVMValueRef>([unsafe { LLVMGetParam(fn, 3u32) }, loaded,
                        unsafe { LLVMGetParam(fn, 0u32) }, unsafe { LLVMGetParam(fn, 2u32) }]))
                let exc = ir.CreateCall(ctor, MakeFnType(i8Ptr1, [i64]), ArrayList<LLVMValueRef>([v]))
                let _ = ir.CreateCall(throwFn, MakeFnType(voidTy, [i8Ptr1]), ArrayList<LLVMValueRef>([exc]))
                let _ = ir.CreateUnreachable()

                ir.SetInsertPoint(exitBB)
                let _ = ir.CreateRetVoid()
                fn
            }

            let pA1 = buildParent("cold.perf.parentA1", ptrA, recA)
            let pA2 = buildParent("cold.perf.parentA2", ptrA, recA)
            let pB = buildParent("cold.perf.parentB", ptrB, recB)

            @Assert(OutlineColdRaiseBlocksUnchecked(module, pA1), 1)
            @Assert(OutlineColdRaiseBlocksUnchecked(module, pA2), 1)
            @Assert(OutlineColdRaiseBlocksUnchecked(module, pB), 1)

            let firstCallee = { fn: LLVMValueRef =>
                var found = LLVMNullValue()
                var bb = unsafe { LLVMGetFirstBasicBlock(fn) }
                while (!bb.isNull() && found.isNull()) {
                    var inst = unsafe { LLVMGetFirstInstruction(bb) }
                    while (!inst.isNull()) {
                        if (unsafe { LLVMGetInstructionOpcode(inst) } == 45i32) {
                            found = unsafe { LLVMGetCalledValue(inst) }
                            break
                        }
                        inst = unsafe { LLVMGetNextInstruction(inst) }
                    }
                    bb = unsafe { LLVMGetNextBasicBlock(bb) }
                }
                found
            }

            let helperA1 = firstCallee(pA1)
            let helperA2 = firstCallee(pA2)
            let helperB = firstCallee(pB)
            @Assert(!helperA1.isNull())
            @Assert(!helperA2.isNull())
            @Assert(!helperB.isNull())
            // Identical structure + identical param layout must deduplicate to the same helper.
            @Expect(helperA1.toUIntNative(), helperA2.toUIntNative())
            // Distinct param layout (RecB vs RecA) must NOT deduplicate into RecA's helper.
            @Expect(helperA1.toUIntNative() != helperB.toUIntNative(), true)
            let verified = VerifyModule(module.GetLLVMModule().getOrThrow())
            @Expect(verified.message, "")
            @Assert(verified.ok)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }
}
