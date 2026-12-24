package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{ChirArenaPackage, FuncKind, INVALID_LOCATION}
import cjcj::option.{ArchType, GlobalOptions, InProcessBackendConfig, MockMode, OSType, OptimizationLevel, TripleInfo}
import std.collection.ArrayList
import std.fs.{Directory, exists, remove}
import std.unittest.*
import std.unittest.testmacro.*

@Test
public class ClassFinalFieldMetadataTest {
    private func NewModule(pkg: ChirArenaPackage, part!: SubCHIRPackage = SubCHIRPackage(1),
        level!: OptimizationLevel = OptimizationLevel.O2, mock!: MockMode = MockMode.DEFAULT,
        compileTest!: Bool = false, exportForTest!: Bool = false): CGModule {
        let options = GlobalOptions()
        options.optimizationLevel = level
        options.mock = mock
        options.enableCompileTest = compileTest
        options.exportForTest = exportForTest
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.target.os = OSType.LINUX
        let context = TestCodeGenContext(FrozenPackage(pkg), options, false, DiagnosticEngine())
        return CGModule(part, context, llvmContext: LLVMContextHandle.Create())
    }

    private func VerifiedIR(module: CGModule): String {
        module.FinalizeDebugInfo()
        let handle = module.GetLLVMModule().getOrThrow()
        let verified = VerifyModule(handle)
        if (!verified.ok) { throw IllegalStateException(verified.message) }
        return handle.PrintToString()
    }

    private func AppendBlock(ir: IRBuilder2, fn: LLVMValueRef, name: String): LLVMBasicBlockRef {
        var block = LLVMNullBasicBlock()
        try (text = unsafe { LibC.mallocCString(name) }.asResource()) {
            block = unsafe { LLVMAppendBasicBlockInContext(ir.GetLLVMContext().raw, fn, text.value) }
        }
        return block
    }

    @TestCase
    public func classFinalScalarLoadsEmitCjFinalAndRejectUnsafeCounterexamples(): Unit {
        let b = CGFixture("class_final_field_md")
        let pkg = b.pkg

        // Reference target class for GC-ref let field counterexample
        let nodeDef = b.CreateClassDef(pkg.name, "Node", "Node")
        pkg.definitions.add(nodeDef.id)
        nodeDef.AddField("id", b.GetInt64Ty(), readOnly: true)
        let nodeTy = b.GetClassTy(nodeDef, ArrayList<ArenaTypeRef>())
        nodeDef.SetType(nodeTy)
        let refNode = b.GetRefTy(nodeTy)

        // Value struct with a `let` scalar field (must NEVER be tagged: struct can be overwritten as a whole)
        let structDef = b.CreateStructDef(pkg.name, "Pair")
        pkg.definitions.add(structDef.id)
        structDef.AddField("letVal", b.GetInt64Ty(), readOnly: true)
        let structTy = b.GetStructTy(structDef, ArrayList<ArenaTypeRef>())
        structDef.SetType(structTy)
        let refStruct = b.GetRefTy(structTy)

        // Base class with an inherited `let` scalar field
        let baseDef = b.CreateClassDef(pkg.name, "Base", "Base")
        pkg.definitions.add(baseDef.id)
        baseDef.AddField("baseTag", b.GetInt64Ty(), readOnly: true)
        let baseTy = b.GetClassTy(baseDef, ArrayList<ArenaTypeRef>())
        baseDef.SetType(baseTy)

        // Subclass with:
        // 0: inherited baseTag (let Int64)  -> MUST emit !cj.final
        // 1: letScore (let Float64)         -> MUST emit !cj.final
        // 2: varCount (var Int64)           -> MUST NOT emit !cj.final
        // 3: letChild (let Ref(Node))       -> MUST NOT emit !cj.final (ZGC Iron Rule)
        // 4: nestedStruct (let Pair)        -> path [4, 0] MUST NOT emit !cj.final
        let subDef = b.CreateClassDef(pkg.name, "Sub", "Sub")
        pkg.definitions.add(subDef.id)
        subDef.SetSuperClassTy(baseTy)
        subDef.AddField("letScore", b.GetFloat64Ty(), readOnly: true)
        subDef.AddField("varCount", b.GetInt64Ty(), readOnly: false)
        subDef.AddField("letChild", refNode, readOnly: true)
        subDef.AddField("nestedStruct", structTy, readOnly: true)
        let subTy = b.GetClassTy(subDef, ArrayList<ArenaTypeRef>())
        subDef.SetType(subTy)
        let refSub = b.GetRefTy(subTy)

        // 1. Positive: direct & inherited `let` scalar fields outside constructors
        let readLetFn = b.CreateFunction(
            b.GetFuncTy(ArrayList<ArenaTypeRef>([refSub]), b.GetInt64Ty()), "read_let_scalars",
            packageName: pkg.name)
        subDef.AddMethod(readLetFn)
        let pSub = readLetFn.Param(refSub, INVALID_LOCATION)
        let rEntry = CGGroup(readLetFn).Block()
        let rRet = rEntry.Allocate(b.GetRefTy(b.GetInt64Ty()), b.GetInt64Ty())
        rRet.ReturnSlot()
        let baseTagVal = rEntry.Load(b.GetInt64Ty(),
            rEntry.GetElementRef(b.GetRefTy(b.GetInt64Ty()), pSub, ArrayList<UInt64>([0u64])))
        let _ = rEntry.Load(b.GetFloat64Ty(),
            rEntry.GetElementRef(b.GetRefTy(b.GetFloat64Ty()), pSub, ArrayList<UInt64>([1u64])))
        rEntry.Store(baseTagVal, rRet)
        rEntry.Exit()

        // 2. Negative: `var` scalar field
        let readVarFn = b.CreateFunction(
            b.GetFuncTy(ArrayList<ArenaTypeRef>([refSub]), b.GetInt64Ty()), "read_var_scalar",
            packageName: pkg.name)
        subDef.AddMethod(readVarFn)
        let vSub = readVarFn.Param(refSub, INVALID_LOCATION)
        let vEntry = CGGroup(readVarFn).Block()
        let vRet = vEntry.Allocate(b.GetRefTy(b.GetInt64Ty()), b.GetInt64Ty())
        vRet.ReturnSlot()
        let varVal = vEntry.Load(b.GetInt64Ty(),
            vEntry.GetElementRef(b.GetRefTy(b.GetInt64Ty()), vSub, ArrayList<UInt64>([2u64])))
        vEntry.Store(varVal, vRet)
        vEntry.Exit()

        // 3. Negative (ZGC Iron Rule): `let` GC-ref field
        let readRefFn = b.CreateFunction(
            b.GetFuncTy(ArrayList<ArenaTypeRef>([refSub]), refNode), "read_let_gcref",
            packageName: pkg.name)
        subDef.AddMethod(readRefFn)
        let gSub = readRefFn.Param(refSub, INVALID_LOCATION)
        let gEntry = CGGroup(readRefFn).Block()
        let gRet = gEntry.Allocate(b.GetRefTy(refNode), refNode)
        gRet.ReturnSlot()
        let refVal = gEntry.Load(refNode,
            gEntry.GetElementRef(b.GetRefTy(refNode), gSub, ArrayList<UInt64>([3u64])))
        gEntry.Store(refVal, gRet)
        gEntry.Exit()

        // 4. Negative: nested struct `let` field inside class (path len 2)
        let readNestedFn = b.CreateFunction(
            b.GetFuncTy(ArrayList<ArenaTypeRef>([refSub]), b.GetInt64Ty()), "read_nested_struct_let",
            packageName: pkg.name)
        subDef.AddMethod(readNestedFn)
        let nSub = readNestedFn.Param(refSub, INVALID_LOCATION)
        let nEntry = CGGroup(readNestedFn).Block()
        let nRet = nEntry.Allocate(b.GetRefTy(b.GetInt64Ty()), b.GetInt64Ty())
        nRet.ReturnSlot()
        let nestedVal = nEntry.Load(b.GetInt64Ty(),
            nEntry.GetElementRef(b.GetRefTy(b.GetInt64Ty()), nSub, ArrayList<UInt64>([4u64, 0u64])))
        nEntry.Store(nestedVal, nRet)
        nEntry.Exit()

        // 5. Negative: mutable struct `var s = Pair(...); s = Pair(...)` reading struct `let` field
        let readStructFn = b.CreateFunction(
            b.GetFuncTy(ArrayList<ArenaTypeRef>([refStruct]), b.GetInt64Ty()), "read_struct_let",
            packageName: pkg.name)
        let pStruct = readStructFn.Param(refStruct, INVALID_LOCATION)
        let sEntry = CGGroup(readStructFn).Block()
        let sRet = sEntry.Allocate(b.GetRefTy(b.GetInt64Ty()), b.GetInt64Ty())
        sRet.ReturnSlot()
        let sVal = sEntry.Load(b.GetInt64Ty(),
            sEntry.GetElementRef(b.GetRefTy(b.GetInt64Ty()), pStruct, ArrayList<UInt64>([0u64])))
        sEntry.Store(sVal, sRet)
        sEntry.Exit()

        // 6. Negative: inside CLASS_CONSTRUCTOR
        let ctorFn = b.CreateFunction(
            b.GetFuncTy(ArrayList<ArenaTypeRef>([refSub]), b.GetUnitTy()), "ctor_read_let",
            packageName: pkg.name)
        subDef.AddMethod(ctorFn)
        ctorFn.SetFuncKind(FuncKind.CLASS_CONSTRUCTOR)
        let cSub = ctorFn.Param(refSub, INVALID_LOCATION)
        let cEntry = CGGroup(ctorFn).Block()
        let _ = cEntry.Load(b.GetInt64Ty(),
            cEntry.GetElementRef(b.GetRefTy(b.GetInt64Ty()), cSub, ArrayList<UInt64>([0u64])))
        cEntry.Exit()

        // 7. Negative: inside FINALIZER
        let finFn = b.CreateFunction(
            b.GetFuncTy(ArrayList<ArenaTypeRef>([refSub]), b.GetUnitTy()), "finalizer_read_let",
            packageName: pkg.name)
        subDef.AddMethod(finFn)
        finFn.SetFuncKind(FuncKind.FINALIZER)
        let fSub = finFn.Param(refSub, INVALID_LOCATION)
        let fEntry = CGGroup(finFn).Block()
        let _ = fEntry.Load(b.GetInt64Ty(),
            fEntry.GetElementRef(b.GetRefTy(b.GetInt64Ty()), fSub, ArrayList<UInt64>([0u64])))
        fEntry.Exit()

        let part = SubCHIRPackage(1)
        part.AddFunction(readLetFn)
        part.AddFunction(readVarFn)
        part.AddFunction(readRefFn)
        part.AddFunction(readNestedFn)
        part.AddFunction(readStructFn)
        part.AddFunction(ctorFn)
        part.AddFunction(finFn)
        let module = NewModule(pkg, part: part)
        try {
            EmitFunctionIR(module, readLetFn)
            EmitFunctionIR(module, readVarFn)
            EmitFunctionIR(module, readRefFn)
            EmitFunctionIR(module, readNestedFn)
            EmitFunctionIR(module, readStructFn)
            EmitFunctionIR(module, ctorFn)
            EmitFunctionIR(module, finFn)
            let irText = VerifiedIR(module)

            let letBody = irText.split("@read_let_scalars(")[1].split("\n}")[0]
            @Expect(letBody.split("!cj.final").size - 1, 2)

            let varBody = irText.split("@read_var_scalar(")[1].split("\n}")[0]
            @Expect(varBody.contains("!cj.final"), false)

            let refBody = irText.split("@read_let_gcref(")[1].split("\n}")[0]
            @Expect(refBody.contains("!cj.final"), false)

            let nestedBody = irText.split("@read_nested_struct_let(")[1].split("\n}")[0]
            @Expect(nestedBody.contains("!cj.final"), false)

            let structBody = irText.split("@read_struct_let(")[1].split("\n}")[0]
            @Expect(structBody.contains("!cj.final"), false)

            let ctorBody = irText.split("@ctor_read_let(")[1].split("\n}")[0]
            @Expect(ctorBody.contains("!cj.final"), false)

            let finBody = irText.split("@finalizer_read_let(")[1].split("\n}")[0]
            @Expect(finBody.contains("!cj.final"), false)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }

        // Mock mode must suppress !cj.final
        let mockPart = SubCHIRPackage(1)
        mockPart.AddFunction(readLetFn)
        let mockModule = NewModule(pkg, part: mockPart, mock: MockMode.ON)
        try {
            EmitFunctionIR(mockModule, readLetFn)
            let mockText = VerifiedIR(mockModule)
            let mockBody = mockText.split("@read_let_scalars(")[1].split("\n}")[0]
            @Expect(mockBody.contains("!cj.final"), false)
        } finally {
            mockModule.Clear()
            mockModule.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func inProcessBackendCseFinalScalarAcrossCallAndRespectsStore(): Unit {
        let b = CGFixture("inprocess_cj_final")
        let module = NewModule(b.pkg)
        let tmpDir = Directory.createTemp(".").toString()
        let objPath = tmpDir + "/cj_final_cse.o"
        try (ir = IRBuilder2(module)) {
            let (initOk, _) = InitInProcessLLVMBackend(["backend"])
            @Assert(initOk, true)

            let ctx = ir.GetLLVMContext()
            let ref = ArenaCGType.GetRefType(ctx)
            let i64Ty = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            let voidTy = unsafe { LLVMVoidTypeInContext(ctx.raw) }

            let opaqueTy = ArenaCGType.GetCodeGenFunctionType(ctx, voidTy, ArrayList<LLVMTypeRef>([ref]))
            let opaqueCall = module.GetOrInsertFunction("opaque_side_effect", opaqueTy)
            SetCangjieGC(opaqueCall)

            // Function 1: load !cj.final -> opaque call -> load !cj.final -> return v1 + v2 (folds to v1 * 2)
            let fnTy = ArenaCGType.GetCodeGenFunctionType(ctx, i64Ty, ArrayList<LLVMTypeRef>([ref]))
            let fn = module.GetOrInsertFunction("final_cse_across_call", fnTy)
            SetCangjieGC(fn)
            let entry = AppendBlock(ir, fn, "entry")
            let obj = unsafe { LLVMGetParam(fn, 0u32) }
            ir.SetInsertPoint(entry)
            let slot1 = ir.GetPayloadFromObject(obj)
            let v1 = ir.CreateLoad(i64Ty, slot1, name: "v1")
            LLVMSetInstructionMetadata(ctx, v1, "cj.final", module.GetCGContext().GetEmptyMDTuple())
            let _ = ir.CreateCall(opaqueCall, opaqueTy, ArrayList<LLVMValueRef>([obj]))
            let slot2 = ir.GetPayloadFromObject(obj)
            let v2 = ir.CreateLoad(i64Ty, slot2, name: "v2")
            LLVMSetInstructionMetadata(ctx, v2, "cj.final", module.GetCGContext().GetEmptyMDTuple())
            let sum = unsafe { LLVMBuildAdd(ir.GetBuilder().raw, v1, v2, EMPTY_CSTRING) }
            let _ = ir.CreateRet(sum)

            // Function 2: load !cj.final -> direct store -> load !cj.final -> return v1 + v2 (must NOT fold)
            let storeFnTy = ArenaCGType.GetCodeGenFunctionType(ctx, i64Ty, ArrayList<LLVMTypeRef>([ref, i64Ty]))
            let storeFn = module.GetOrInsertFunction("final_blocked_by_store", storeFnTy)
            SetCangjieGC(storeFn)
            let sEntry = AppendBlock(ir, storeFn, "entry")
            let sObj = unsafe { LLVMGetParam(storeFn, 0u32) }
            let newVal = unsafe { LLVMGetParam(storeFn, 1u32) }
            ir.SetInsertPoint(sEntry)
            let sSlot = ir.GetPayloadFromObject(sObj)
            let sv1 = ir.CreateLoad(i64Ty, sSlot, name: "sv1")
            LLVMSetInstructionMetadata(ctx, sv1, "cj.final", module.GetCGContext().GetEmptyMDTuple())
            let _ = ir.CreateStore(newVal, sSlot)
            let sv2 = ir.CreateLoad(i64Ty, sSlot, name: "sv2")
            LLVMSetInstructionMetadata(ctx, sv2, "cj.final", module.GetCGContext().GetEmptyMDTuple())
            let sSum = unsafe { LLVMBuildAdd(ir.GetBuilder().raw, sv1, sv2, EMPTY_CSTRING) }
            let _ = ir.CreateRet(sSum)

            let preIR = VerifiedIR(module)
            @Expect(preIR.contains("!cj.final"), true)

            let cfg = InProcessBackendConfig()
            cfg.passes = "cangjie-o2"
            cfg.triple = "x86_64-unknown-linux-gnu"
            cfg.cpu = "x86-64"
            cfg.cgOptLevel = 2
            cfg.verifyOut = true
            let (ok, _) = CompileModuleToObjectInProcess(module.GetLLVMModule().getOrThrow(), cfg, objPath)
            @Assert(ok, true)
            @Expect(exists(objPath), true)

            let postIR = module.GetLLVMModule().getOrThrow().PrintToString()
            // !cj.final must be stripped before statepoint lowering
            @Expect(postIR.contains("!cj.final"), false)

            // final_cse_across_call must have only 1 load i64 and fold v1 + v1 to shl i64 %v1, 1
            let cseBody = postIR.split("@final_cse_across_call(")[1].split("\n}")[0]
            @Expect(cseBody.split("load i64").size - 1, 1)
            @Expect(cseBody.contains("shl i64"), true)

            // final_blocked_by_store must forward store (%newVal) rather than reusing %sv1 (add %sv1, %newVal)
            let storeBody = postIR.split("@final_blocked_by_store(")[1].split("\n}")[0]
            @Expect(storeBody.contains("shl i64"), false)
        } finally {
            if (exists(objPath)) { remove(objPath) }
            if (exists(tmpDir)) { remove(tmpDir, recursive: true) }
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }
}
