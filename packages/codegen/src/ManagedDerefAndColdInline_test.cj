package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{Attribute, ChirArenaPackage, FuncKind, INVALID_LOCATION, Linkage}
import cjcj::option.{ArchType, GlobalOptions, InProcessBackendConfig, MockMode, OSType, OptimizationLevel, TripleInfo}
import std.collection.ArrayList
import std.fs.{Directory, exists, remove}
import std.unittest.*
import std.unittest.testmacro.*

@Test
public class ManagedDerefAndColdInlineTest {
    private func NewModule(pkg: ChirArenaPackage, part!: SubCHIRPackage = SubCHIRPackage(1),
        level!: OptimizationLevel = OptimizationLevel.O2, arch!: ArchType = ArchType.X86_64,
        mock!: MockMode = MockMode.DEFAULT, compileTest!: Bool = false, exportForTest!: Bool = false): CGModule {
        let options = GlobalOptions()
        options.optimizationLevel = level
        options.mock = mock
        options.enableCompileTest = compileTest
        options.exportForTest = exportForTest
        options.target = TripleInfo()
        options.target.arch = arch
        options.target.os = if (arch == ArchType.WASM32) { OSType.WASI } else { OSType.LINUX }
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
    public func managedClassParamsEmitAlignAndDereferenceable(): Unit {
        let b = CGFixture("managed_param_attrs")
        let pkg = b.pkg
        let boxDef = b.CreateClassDef(pkg.name, "Box", "Box")
        pkg.definitions.add(boxDef.id)
        boxDef.AddField("x", b.GetInt64Ty())
        boxDef.AddField("y", b.GetInt64Ty())
        let boxTy = b.GetClassTy(boxDef, ArrayList<ArenaTypeRef>())
        boxDef.SetType(boxTy)
        let refBox = b.GetRefTy(boxTy)

        let optDef = b.CreateEnumDef(pkg.name, "OptionBox")
        pkg.definitions.add(optDef.id)
        let optTy = b.GetEnumTy(optDef, ArrayList<ArenaTypeRef>())
        optDef.SetType(optTy)
        optDef.AddCtor("None", ArrayList<ArenaTypeRef>())
        optDef.AddCtor("Some", ArrayList<ArenaTypeRef>([refBox]))

        let rawArrTy = b.GetRefTy(b.GetRawArrayTy(b.GetInt64Ty()))
        let fnTy = b.GetFuncTy(ArrayList<ArenaTypeRef>([refBox, refBox, optTy, rawArrTy]), b.GetInt64Ty())
        let method = b.CreateFunction(fnTy, "use_boxes", packageName: pkg.name)
        boxDef.AddMethod(method)
        let _ = method.Param(refBox, INVALID_LOCATION)
        let _ = method.Param(refBox, INVALID_LOCATION)
        let _ = method.Param(optTy, INVALID_LOCATION)
        let _ = method.Param(rawArrTy, INVALID_LOCATION)
        let group = CGGroup(method)
        let entry = group.Block()
        let retSlot = entry.Allocate(b.GetRefTy(b.GetInt64Ty()), b.GetInt64Ty())
        retSlot.ReturnSlot()
        entry.Store(entry.Constant(b.GetInt64Ty(), 0u64), retSlot)
        entry.Exit()

        let part = SubCHIRPackage(1)
        part.AddFunction(method)
        let module = NewModule(pkg, part: part)
        try {
            EmitFunctionIR(module, method)
            let rawFn = module.GetOrInsertCGFunction(method).GetRawFunction()
            let _ = VerifiedIR(module)

            // param 0: this (Box: 8B header + 16B payload = 24B)
            @Expect(HasAttributeAtIndex(rawFn, 1u32, "align"), true)
            @Expect(unsafe { LLVMGetEnumAttributeValue(GetAttributeAtIndex(rawFn, 1u32, "align")) }, 8u64)
            @Expect(HasAttributeAtIndex(rawFn, 1u32, "dereferenceable"), true)
            @Expect(unsafe { LLVMGetEnumAttributeValue(GetAttributeAtIndex(rawFn, 1u32, "dereferenceable")) }, 24u64)
            @Expect(HasAttributeAtIndex(rawFn, 1u32, "nonnull"), true)

            // param 1: non-receiver concrete Box parameter
            @Expect(HasAttributeAtIndex(rawFn, 2u32, "align"), true)
            @Expect(unsafe { LLVMGetEnumAttributeValue(GetAttributeAtIndex(rawFn, 2u32, "align")) }, 8u64)
            @Expect(HasAttributeAtIndex(rawFn, 2u32, "dereferenceable"), true)
            @Expect(unsafe { LLVMGetEnumAttributeValue(GetAttributeAtIndex(rawFn, 2u32, "dereferenceable")) }, 24u64)
            @Expect(HasAttributeAtIndex(rawFn, 2u32, "nonnull"), true)

            // param 2: Option<Box> (enum) must NOT get dereferenceable or align
            @Expect(HasAttributeAtIndex(rawFn, 3u32, "dereferenceable"), false)
            @Expect(HasAttributeAtIndex(rawFn, 3u32, "dereferenceable_or_null"), false)
            @Expect(HasAttributeAtIndex(rawFn, 3u32, "align"), false)
            @Expect(HasAttributeAtIndex(rawFn, 3u32, "nonnull"), false)

            // param 3: RawArray<Int64> gets align 8 + dereferenceable(16)
            @Expect(HasAttributeAtIndex(rawFn, 4u32, "align"), true)
            @Expect(unsafe { LLVMGetEnumAttributeValue(GetAttributeAtIndex(rawFn, 4u32, "align")) }, 8u64)
            @Expect(HasAttributeAtIndex(rawFn, 4u32, "dereferenceable"), true)
            @Expect(unsafe { LLVMGetEnumAttributeValue(GetAttributeAtIndex(rawFn, 4u32, "dereferenceable")) }, 16u64)
            @Expect(HasAttributeAtIndex(rawFn, 4u32, "nonnull"), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func constructorReturnGetsNonnullOnlyWithDereferenceable(): Unit {
        let b = CGFixture("ctor_ret_nonnull")
        let pkg = b.pkg
        let boxDef = b.CreateClassDef(pkg.name, "CtorBox", "CtorBox")
        pkg.definitions.add(boxDef.id)
        boxDef.AddField("x", b.GetInt64Ty())
        boxDef.AddField("y", b.GetInt64Ty())
        let boxTy = b.GetClassTy(boxDef, ArrayList<ArenaTypeRef>())
        boxDef.SetType(boxTy)
        let refBox = b.GetRefTy(boxTy)

        // Constructor returning its receiver: ret gets align 8 + dereferenceable(24) + nonnull.
        let ctor = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>([refBox]), refBox), "ctor_ret_self",
            packageName: pkg.name)
        boxDef.AddMethod(ctor)
        ctor.SetFuncKind(FuncKind.CLASS_CONSTRUCTOR)
        let cThis = ctor.Param(refBox, INVALID_LOCATION)
        let cEntry = CGGroup(ctor).Block()
        let cRet = cEntry.Allocate(b.GetRefTy(refBox), refBox)
        cRet.ReturnSlot()
        cEntry.Store(cThis, cRet)
        cEntry.Exit()

        // Ordinary method returning a Box: ret keeps align only (no dereferenceable/nonnull).
        let getter = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>([refBox]), refBox), "plain_ret_self",
            packageName: pkg.name)
        boxDef.AddMethod(getter)
        let gThis = getter.Param(refBox, INVALID_LOCATION)
        let gEntry = CGGroup(getter).Block()
        let gRet = gEntry.Allocate(b.GetRefTy(refBox), refBox)
        gRet.ReturnSlot()
        gEntry.Store(gThis, gRet)
        gEntry.Exit()

        let part = SubCHIRPackage(1)
        part.AddFunction(ctor)
        part.AddFunction(getter)
        let module = NewModule(pkg, part: part)
        try {
            EmitFunctionIR(module, ctor)
            EmitFunctionIR(module, getter)
            let rawCtor = module.GetOrInsertCGFunction(ctor).GetRawFunction()
            let rawGetter = module.GetOrInsertCGFunction(getter).GetRawFunction()
            let _ = VerifiedIR(module)

            @Expect(HasAttributeAtIndex(rawCtor, 0u32, "align"), true)
            @Expect(HasAttributeAtIndex(rawCtor, 0u32, "dereferenceable"), true)
            @Expect(unsafe { LLVMGetEnumAttributeValue(GetAttributeAtIndex(rawCtor, 0u32, "dereferenceable")) }, 24u64)
            @Expect(HasAttributeAtIndex(rawCtor, 0u32, "nonnull"), true)
            @Expect(HasAttributeAtIndex(rawCtor, 1u32, "nonnull"), true)

            @Expect(HasAttributeAtIndex(rawGetter, 0u32, "align"), true)
            @Expect(HasAttributeAtIndex(rawGetter, 0u32, "dereferenceable"), false)
            @Expect(HasAttributeAtIndex(rawGetter, 0u32, "nonnull"), false)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }

        // Mock/test modes: ctor return stays align-only, never nonnull.
        for ((mockMode, compileTest, exportTest) in [(MockMode.ON, false, false),
            (MockMode.DEFAULT, true, false), (MockMode.DEFAULT, false, true)]) {
            let partM = SubCHIRPackage(1)
            partM.AddFunction(ctor)
            let mockMod = NewModule(pkg, part: partM, mock: mockMode, compileTest: compileTest,
                exportForTest: exportTest)
            try {
                EmitFunctionIR(mockMod, ctor)
                let rawFn = mockMod.GetOrInsertCGFunction(ctor).GetRawFunction()
                let _ = VerifiedIR(mockMod)
                @Expect(HasAttributeAtIndex(rawFn, 0u32, "align"), true)
                @Expect(HasAttributeAtIndex(rawFn, 0u32, "dereferenceable"), false)
                @Expect(HasAttributeAtIndex(rawFn, 0u32, "nonnull"), false)
            } finally {
                mockMod.Clear()
                mockMod.GetCGContext().GetCGPkgContext().Clear()
            }
        }
    }

    @TestCase
    public func genericInstantiatedAndGenericParamsUseDereferenceableOrNull(): Unit {
        let b = CGFixture("generic_inst_zero_value")
        let pkg = b.pkg
        let boxDef = b.CreateClassDef(pkg.name, "Item", "Item")
        pkg.definitions.add(boxDef.id)
        boxDef.AddField("v", b.GetInt64Ty())
        let boxTy = b.GetClassTy(boxDef, ArrayList<ArenaTypeRef>())
        boxDef.SetType(boxTy)
        let refBox = b.GetRefTy(boxTy)

        let fnTy = b.GetFuncTy(ArrayList<ArenaTypeRef>([refBox, refBox]), b.GetInt64Ty())
        let instMethod = b.CreateFunction(fnTy, "set_item_inst", packageName: pkg.name)
        boxDef.AddMethod(instMethod)
        instMethod.EnableAttr(Attribute.GENERIC_INSTANTIATED)
        let _ = instMethod.Param(refBox, INVALID_LOCATION)
        let _ = instMethod.Param(refBox, INVALID_LOCATION)
        let instEntry = CGGroup(instMethod).Block()
        let instRet = instEntry.Allocate(b.GetRefTy(b.GetInt64Ty()), b.GetInt64Ty())
        instRet.ReturnSlot()
        instEntry.Store(instEntry.Constant(b.GetInt64Ty(), 0u64), instRet)
        instEntry.Exit()

        let genMethod = b.CreateFunction(fnTy, "set_item_generic", packageName: pkg.name)
        boxDef.AddMethod(genMethod)
        genMethod.EnableAttr(Attribute.GENERIC)
        let _ = genMethod.Param(refBox, INVALID_LOCATION)
        let _ = genMethod.Param(refBox, INVALID_LOCATION)
        let genEntry = CGGroup(genMethod).Block()
        let genRet = genEntry.Allocate(b.GetRefTy(b.GetInt64Ty()), b.GetInt64Ty())
        genRet.ReturnSlot()
        genEntry.Store(genEntry.Constant(b.GetInt64Ty(), 0u64), genRet)
        genEntry.Exit()

        let part = SubCHIRPackage(1)
        part.AddFunction(instMethod)
        part.AddFunction(genMethod)
        let module = NewModule(pkg, part: part)
        try {
            EmitFunctionIR(module, instMethod)
            EmitFunctionIR(module, genMethod)
            let _ = VerifiedIR(module)

            for (fn in [instMethod, genMethod]) {
                let rawFn = module.GetOrInsertCGFunction(fn).GetRawFunction()
                // Receiver keeps dereferenceable(16) + align 8
                @Expect(HasAttributeAtIndex(rawFn, 1u32, "dereferenceable"), true)
                @Expect(unsafe { LLVMGetEnumAttributeValue(GetAttributeAtIndex(rawFn, 1u32, "dereferenceable")) }, 16u64)
                @Expect(HasAttributeAtIndex(rawFn, 1u32, "align"), true)

                // Non-receiver param uses dereferenceable_or_null(16) + align 8
                @Expect(HasAttributeAtIndex(rawFn, 2u32, "dereferenceable"), false)
                @Expect(HasAttributeAtIndex(rawFn, 2u32, "dereferenceable_or_null"), true)
                @Expect(unsafe { LLVMGetEnumAttributeValue(GetAttributeAtIndex(rawFn, 2u32, "dereferenceable_or_null")) }, 16u64)
                @Expect(HasAttributeAtIndex(rawFn, 2u32, "nonnull"), false)
                @Expect(HasAttributeAtIndex(rawFn, 2u32, "align"), true)
            }
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func zeroPayloadObjectMockModeAndAutoEnvStayNullSafe(): Unit {
        // 1. (Object, Object) refEq-shape (0 payload bytes -> dereferenceable_or_null(8), not dereferenceable)
        // 2. MockMode.ON / enableCompileTest / exportForTest downgrade non-receiver params to dereferenceable_or_null
        let b = CGFixture("mock_and_object_safety")
        let pkg = b.pkg
        let objDef = b.CreateClassDef(pkg.name, "EmptyObj", "EmptyObj")
        pkg.definitions.add(objDef.id)
        let objTy = b.GetClassTy(objDef, ArrayList<ArenaTypeRef>())
        objDef.SetType(objTy)
        let refObj = b.GetRefTy(objTy)

        let boxDef = b.CreateClassDef(pkg.name, "PayloadBox", "PayloadBox")
        pkg.definitions.add(boxDef.id)
        boxDef.AddField("x", b.GetInt64Ty())
        let boxTy = b.GetClassTy(boxDef, ArrayList<ArenaTypeRef>())
        boxDef.SetType(boxTy)
        let refBox = b.GetRefTy(boxTy)

        let refEqFn = b.CreateFunction(
            b.GetFuncTy(ArrayList<ArenaTypeRef>([refObj, refObj]), b.GetInt64Ty()), "ref_eq_shape",
            packageName: pkg.name)
        let _ = refEqFn.Param(refObj, INVALID_LOCATION)
        let _ = refEqFn.Param(refObj, INVALID_LOCATION)
        let refEqEntry = CGGroup(refEqFn).Block()
        let refEqRet = refEqEntry.Allocate(b.GetRefTy(b.GetInt64Ty()), b.GetInt64Ty())
        refEqRet.ReturnSlot()
        refEqEntry.Store(refEqEntry.Constant(b.GetInt64Ty(), 0u64), refEqRet)
        refEqEntry.Exit()

        let mockMethod = b.CreateFunction(
            b.GetFuncTy(ArrayList<ArenaTypeRef>([refBox, refBox]), b.GetInt64Ty()), "mockable_method",
            packageName: pkg.name)
        boxDef.AddMethod(mockMethod)
        let _ = mockMethod.Param(refBox, INVALID_LOCATION)
        let _ = mockMethod.Param(refBox, INVALID_LOCATION)
        let mEntry = CGGroup(mockMethod).Block()
        let mRet = mEntry.Allocate(b.GetRefTy(b.GetInt64Ty()), b.GetInt64Ty())
        mRet.ReturnSlot()
        mEntry.Store(mEntry.Constant(b.GetInt64Ty(), 0u64), mRet)
        mEntry.Exit()

        let part1 = SubCHIRPackage(1)
        part1.AddFunction(refEqFn)
        let normalMod = NewModule(pkg, part: part1)
        try {
            EmitFunctionIR(normalMod, refEqFn)
            let rawFn = normalMod.GetOrInsertCGFunction(refEqFn).GetRawFunction()
            let _ = VerifiedIR(normalMod)
            for (idx in [1u32, 2u32]) {
                @Expect(HasAttributeAtIndex(rawFn, idx, "dereferenceable"), false)
                @Expect(HasAttributeAtIndex(rawFn, idx, "dereferenceable_or_null"), true)
                @Expect(unsafe { LLVMGetEnumAttributeValue(GetAttributeAtIndex(rawFn, idx, "dereferenceable_or_null")) }, 8u64)
                @Expect(HasAttributeAtIndex(rawFn, idx, "align"), true)
                @Expect(HasAttributeAtIndex(rawFn, idx, "nonnull"), false)
            }
        } finally {
            normalMod.Clear()
            normalMod.GetCGContext().GetCGPkgContext().Clear()
        }

        for ((mockMode, compileTest, exportTest) in [(MockMode.ON, false, false),
            (MockMode.DEFAULT, true, false), (MockMode.DEFAULT, false, true)]) {
            let partM = SubCHIRPackage(1)
            partM.AddFunction(mockMethod)
            let mockMod = NewModule(pkg, part: partM, mock: mockMode, compileTest: compileTest,
                exportForTest: exportTest)
            try {
                EmitFunctionIR(mockMod, mockMethod)
                let rawFn = mockMod.GetOrInsertCGFunction(mockMethod).GetRawFunction()
                let _ = VerifiedIR(mockMod)
                // Receiver keeps dereferenceable; non-receiver downgrades to dereferenceable_or_null
                @Expect(HasAttributeAtIndex(rawFn, 1u32, "dereferenceable"), true)
                @Expect(HasAttributeAtIndex(rawFn, 2u32, "dereferenceable"), false)
                @Expect(HasAttributeAtIndex(rawFn, 1u32, "nonnull"), true)
                @Expect(HasAttributeAtIndex(rawFn, 2u32, "nonnull"), false)
                @Expect(HasAttributeAtIndex(rawFn, 2u32, "dereferenceable_or_null"), true)
                @Expect(HasAttributeAtIndex(rawFn, 2u32, "align"), true)
            } finally {
                mockMod.Clear()
                mockMod.GetCGContext().GetCGPkgContext().Clear()
            }
        }

        // 3. AutoEnv class parameter must not receive dereferenceable / dereferenceable_or_null / align
        let envFix = CGFixture("auto_env_param")
        let envPkg = envFix.pkg
        let envDef = envFix.CreateClassDef(envPkg.name, "AutoEnvCls", "AutoEnvCls")
        envPkg.definitions.add(envDef.id)
        envDef.AddField("cap", envFix.GetInt64Ty())
        let envTy = envFix.GetClassTy(envDef, ArrayList<ArenaTypeRef>())
        envDef.SetType(envTy)
        let refEnv = envFix.GetRefTy(envTy)
        let envFn = envFix.CreateFunction(
            envFix.GetFuncTy(ArrayList<ArenaTypeRef>([refEnv]), envFix.GetInt64Ty()), "take_env",
            packageName: envPkg.name)
        let _ = envFn.Param(refEnv, INVALID_LOCATION)
        let envEntry = CGGroup(envFn).Block()
        let envRet = envEntry.Allocate(envFix.GetRefTy(envFix.GetInt64Ty()), envFix.GetInt64Ty())
        envRet.ReturnSlot()
        envEntry.Store(envEntry.Constant(envFix.GetInt64Ty(), 0u64), envRet)
        envEntry.Exit()

        let annotatedPkg = WithAnnotations(envPkg, env: true, linkage: Linkage.INTERNAL)
        @Assert(annotatedPkg.IsAutoEnvClass(annotatedPkg.definitions[0]), true)
        let envMod = NewModule(annotatedPkg)
        try {
            let fnRef = envMod.GetCGContext().declarations.FunctionReference(0u32)
            let rawFn = envMod.GetOrInsertCGFunction(fnRef).GetRawFunction()
            @Expect(HasAttributeAtIndex(rawFn, 1u32, "dereferenceable"), false)
            @Expect(HasAttributeAtIndex(rawFn, 1u32, "dereferenceable_or_null"), false)
            @Expect(HasAttributeAtIndex(rawFn, 1u32, "align"), false)
        } finally {
            envMod.Clear()
            envMod.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func heapFieldAlignmentPropagatesThroughGEPsAndRespectsPackedOffsets(): Unit {
        let b = CGFixture("heap_field_alignment")
        let module = NewModule(b.pkg)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let ref = ArenaCGType.GetRefType(ctx)
            let i32Ty = unsafe { LLVMInt32TypeInContext(ctx.raw) }
            let i64Ty = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            let unit = unsafe { LLVMVoidTypeInContext(ctx.raw) }

            let packedLayout = GetOrCreateNamedStructType(ctx, "ObjLayout.test:Packed")
            SetStructTypeBody(packedLayout, ArrayList<LLVMTypeRef>([i32Ty, i64Ty]), packed: true)

            let fn = module.GetOrInsertFunction("check_align",
                ArenaCGType.GetCodeGenFunctionType(ctx, unit, ArrayList<LLVMTypeRef>([ref, ref])))
            AddAlignParamAttribute(fn, 0u32, 8u64)
            SetCangjieGC(fn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))

            let alignedParam = unsafe { LLVMGetParam(fn, 0u32) }
            let unalignedParam = unsafe { LLVMGetParam(fn, 1u32) }

            let payloadAligned = ir.GetPayloadFromObject(alignedParam)
            let field0 = ir.CreateStructGEP(packedLayout, payloadAligned, 0u32)
            let field1 = ir.CreateStructGEP(packedLayout, payloadAligned, 1u32)
            // +8 from base -> align 8; +8+4 = +12 -> align 4
            @Expect(ir.GetAddressAlignment(field0), 8u32)
            @Expect(ir.GetAddressAlignment(field1), 4u32)

            // Unaligned AS1 param (e.g. struct mut interior pointer) must stay align 1
            let payloadUnaligned = ir.GetPayloadFromObject(unalignedParam)
            let uField0 = ir.CreateStructGEP(packedLayout, payloadUnaligned, 0u32)
            @Expect(ir.GetAddressAlignment(uField0), 1u32)

            // gcread.ref always returns an 8-byte aligned heap object base
            let loadedRef = ir.CallGCReadRef(alignedParam, payloadAligned)
            let loadedPayload = ir.GetPayloadFromObject(loadedRef)
            @Expect(ir.GetAddressAlignment(loadedPayload), 8u32)

            ir.CreateRetVoid()
            let _ = VerifiedIR(module)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func nonOptionClassFieldGcreadEmitsCjDerefAndSkipsUnsafeCases(): Unit {
        let b = CGFixture("cj_deref_field")
        let pkg = b.pkg

        let leafDef = b.CreateClassDef(pkg.name, "Leaf", "Leaf")
        pkg.definitions.add(leafDef.id)
        leafDef.AddField("a", b.GetInt64Ty())
        leafDef.AddField("b", b.GetInt64Ty())
        let leafTy = b.GetClassTy(leafDef, ArrayList<ArenaTypeRef>())
        leafDef.SetType(leafTy)
        let refLeaf = b.GetRefTy(leafTy)

        let emptyObjDef = b.CreateClassDef(pkg.name, "EmptyObject", "EmptyObject")
        pkg.definitions.add(emptyObjDef.id)
        let emptyObjTy = b.GetClassTy(emptyObjDef, ArrayList<ArenaTypeRef>())
        emptyObjDef.SetType(emptyObjTy)
        let refEmptyObj = b.GetRefTy(emptyObjTy)

        let javaMirrorDef = b.CreateClassDef(pkg.name, "JavaPeer", "JavaPeer")
        pkg.definitions.add(javaMirrorDef.id)
        javaMirrorDef.AddField("handle", b.GetInt64Ty())
        javaMirrorDef.EnableAttr(Attribute.JAVA_FOREIGN)
        let javaMirrorTy = b.GetClassTy(javaMirrorDef, ArrayList<ArenaTypeRef>())
        javaMirrorDef.SetType(javaMirrorTy)
        let refJavaMirror = b.GetRefTy(javaMirrorTy)

        let optDef = b.CreateEnumDef(pkg.name, "OptLeaf")
        pkg.definitions.add(optDef.id)
        let optLeafTy = b.GetEnumTy(optDef, ArrayList<ArenaTypeRef>())
        optDef.SetType(optLeafTy)
        optDef.AddCtor("None", ArrayList<ArenaTypeRef>())
        optDef.AddCtor("Some", ArrayList<ArenaTypeRef>([refLeaf]))

        let embeddedStructDef = b.CreateStructDef(pkg.name, "WrapStruct")
        pkg.definitions.add(embeddedStructDef.id)
        embeddedStructDef.AddField("inner", refLeaf)
        let embeddedStructTy = b.GetStructTy(embeddedStructDef, ArrayList<ArenaTypeRef>())
        embeddedStructDef.SetType(embeddedStructTy)

        let holderDef = b.CreateClassDef(pkg.name, "Holder", "Holder")
        pkg.definitions.add(holderDef.id)
        holderDef.AddField("leaf", refLeaf)
        holderDef.AddField("optLeaf", optLeafTy)
        holderDef.AddField("emptyObj", refEmptyObj)
        holderDef.AddField("javaPeer", refJavaMirror)
        holderDef.AddField("nested", embeddedStructTy)
        let holderTy = b.GetClassTy(holderDef, ArrayList<ArenaTypeRef>())
        holderDef.SetType(holderTy)
        let refHolder = b.GetRefTy(holderTy)

        let getterTy = b.GetFuncTy(ArrayList<ArenaTypeRef>([refHolder]), refLeaf)
        let getter = b.CreateFunction(getterTy, "read_fields", packageName: pkg.name)
        holderDef.AddMethod(getter)
        let pThis = getter.Param(refHolder, INVALID_LOCATION)
        let gEntry = CGGroup(getter).Block()
        let retSlot = gEntry.Allocate(b.GetRefTy(refLeaf), refLeaf)
        retSlot.ReturnSlot()
        let leafSlot = gEntry.GetElementRef(b.GetRefTy(refLeaf), pThis, ArrayList<UInt64>([0u64]))
        let leafVal = gEntry.Load(refLeaf, leafSlot)
        let optSlot = gEntry.GetElementRef(b.GetRefTy(optLeafTy), pThis, ArrayList<UInt64>([1u64]))
        let _ = gEntry.Load(optLeafTy, optSlot)
        gEntry.Store(leafVal, retSlot)
        gEntry.Exit()

        let unsafeFieldsFn = b.CreateFunction(
            b.GetFuncTy(ArrayList<ArenaTypeRef>([refHolder]), b.GetUnitTy()), "read_unsafe_fields",
            packageName: pkg.name)
        holderDef.AddMethod(unsafeFieldsFn)
        let uThis = unsafeFieldsFn.Param(refHolder, INVALID_LOCATION)
        let uEntry = CGGroup(unsafeFieldsFn).Block()
        let _ = uEntry.Load(refEmptyObj, uEntry.GetElementRef(b.GetRefTy(refEmptyObj), uThis, ArrayList<UInt64>([2u64])))
        let _ = uEntry.Load(refJavaMirror, uEntry.GetElementRef(b.GetRefTy(refJavaMirror), uThis, ArrayList<UInt64>([3u64])))
        let _ = uEntry.Load(refLeaf, uEntry.GetElementRef(b.GetRefTy(refLeaf), uThis, ArrayList<UInt64>([4u64, 0u64])))
        uEntry.Exit()

        let ctorTy = b.GetFuncTy(ArrayList<ArenaTypeRef>([refHolder]), b.GetUnitTy())
        let ctor = b.CreateFunction(ctorTy, "ctor_read", packageName: pkg.name)
        holderDef.AddMethod(ctor)
        ctor.SetFuncKind(FuncKind.CLASS_CONSTRUCTOR)
        let cThis = ctor.Param(refHolder, INVALID_LOCATION)
        let cEntry = CGGroup(ctor).Block()
        let cLeafSlot = cEntry.GetElementRef(b.GetRefTy(refLeaf), cThis, ArrayList<UInt64>([0u64]))
        let _ = cEntry.Load(refLeaf, cLeafSlot)
        cEntry.Exit()

        let part = SubCHIRPackage(1)
        part.AddFunction(getter)
        part.AddFunction(unsafeFieldsFn)
        part.AddFunction(ctor)
        let module = NewModule(pkg, part: part)
        try {
            EmitFunctionIR(module, getter)
            EmitFunctionIR(module, unsafeFieldsFn)
            EmitFunctionIR(module, ctor)
            let irText = VerifiedIR(module)

            let getterBody = irText.split("@read_fields(")[1].split("\n}")[0]
            @Expect(getterBody.contains("!cj.deref"), true)
            @Expect(getterBody.contains("!untrusted_ref"), true)
            // Concrete Leaf is 8B header + 16B payload = 24B
            @Expect(irText.contains("!{i64 24}"), true)

            // Zero-payload Object, JavaMirror, and nested struct fields must NOT emit !cj.deref
            let unsafeBody = irText.split("@read_unsafe_fields(")[1].split("\n}")[0]
            @Expect(unsafeBody.contains("!cj.deref"), false)

            // Constructor must NOT emit !cj.deref
            let ctorBody = irText.split("@ctor_read(")[1].split("\n}")[0]
            @Expect(ctorBody.contains("!cj.deref"), false)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }

        // Mock mode must suppress !cj.deref on even concrete non-Option fields
        let mockPart = SubCHIRPackage(1)
        mockPart.AddFunction(getter)
        let mockModule = NewModule(pkg, part: mockPart, mock: MockMode.ON)
        try {
            EmitFunctionIR(mockModule, getter)
            let mockText = VerifiedIR(mockModule)
            let mockBody = mockText.split("@read_fields(")[1].split("\n}")[0]
            @Expect(mockBody.contains("!cj.deref"), false)
        } finally {
            mockModule.Clear()
            mockModule.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func coldRaiseOutlinerWeightsOptionDiamondAndHintsSmallAcyclicDispatcher(): Unit {
        let b = CGFixture("cold_dispatcher_and_diamond")
        let module = NewModule(b.pkg)
        try (ir = IRBuilder2(module)) {
            let ctx = ir.GetLLVMContext()
            let i64Ty = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            let fnTy = ArenaCGType.GetCodeGenFunctionType(ctx, i64Ty, ArrayList<LLVMTypeRef>([i64Ty]))
            let fn2Ty = ArenaCGType.GetCodeGenFunctionType(ctx, i64Ty, ArrayList<LLVMTypeRef>([i64Ty, i64Ty]))

            // Helper defined AFTER dispatcher (tests module-wide HintColdExitDispatchers)
            let dispatcher = module.GetOrInsertFunction("small_dispatcher", fnTy)
            let cyclic = module.GetOrInsertFunction("cyclic_dispatcher", fnTy)
            let optsizeFn = module.GetOrInsertFunction("optsize_dispatcher", fnTy)
            let unrelatedBranchFn = module.GetOrInsertFunction("unrelated_hot_branch", fn2Ty)
            let helper = module.GetOrInsertFunction("local_helper", fnTy)
            let coldRaise = module.GetOrInsertFunction("cold_raise_stub",
                ArenaCGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) }))
            AddFnAttr(coldRaise, "cold")
            AddFnAttr(coldRaise, "noreturn")
            AddFnAttr(coldRaise, "noinline")
            AddFnAttr(optsizeFn, "optsize")
            AddFnAttr(optsizeFn, "minsize")

            // Build dispatcher with Option.getOrThrow()-style 2-step diamond + call to local_helper
            let dEntry = AppendBlock(ir, dispatcher, "entry")
            let dSome = AppendBlock(ir, dispatcher, "some")
            let dRecheck = AppendBlock(ir, dispatcher, "recheck")
            let dCold = AppendBlock(ir, dispatcher, "cold")
            let dMerge = AppendBlock(ir, dispatcher, "merge")
            let x = unsafe { LLVMGetParam(dispatcher, 0u32) }
            ir.SetInsertPoint(dEntry)
            let isNonZero = ir.CreateICmp(LLVMIntPredicate.NE, x, ir.GetInt64(0))
            let outerBr = ir.CreateCondBr(isNonZero, dSome, dRecheck)
            ir.SetInsertPoint(dSome)
            let _ = ir.CreateBr(dMerge)
            ir.SetInsertPoint(dRecheck)
            let isZero = ir.CreateICmp(LLVMIntPredicate.EQ, x, ir.GetInt64(0))
            let _ = ir.CreateCondBr(isZero, dCold, dMerge)
            ir.SetInsertPoint(dCold)
            let _ = ir.CreateCall(coldRaise, ArenaCGType.GetCodeGenFunctionType(ctx,
                unsafe { LLVMVoidTypeInContext(ctx.raw) }), ArrayList<LLVMValueRef>())
            let _ = ir.CreateUnreachable()
            ir.SetInsertPoint(dMerge)
            let res = ir.CreateCall(helper, fnTy, ArrayList<LLVMValueRef>([x]))
            let _ = ir.CreateRet(res)

            // Build unrelated hot branch: `if (cond != 0) { ... } else { if (err == 0) throw }`
            // Different tested operands (cond vs err) must NOT weight outer branch as 1:2000 cold!
            let uEntry = AppendBlock(ir, unrelatedBranchFn, "entry")
            let uThen = AppendBlock(ir, unrelatedBranchFn, "then")
            let uElse = AppendBlock(ir, unrelatedBranchFn, "else")
            let uCold = AppendBlock(ir, unrelatedBranchFn, "cold")
            let uMerge = AppendBlock(ir, unrelatedBranchFn, "merge")
            let uCond = unsafe { LLVMGetParam(unrelatedBranchFn, 0u32) }
            let uErr = unsafe { LLVMGetParam(unrelatedBranchFn, 1u32) }
            ir.SetInsertPoint(uEntry)
            let uOuterBr = ir.CreateCondBr(ir.CreateICmp(LLVMIntPredicate.NE, uCond, ir.GetInt64(0)), uThen, uElse)
            ir.SetInsertPoint(uThen)
            let _ = ir.CreateBr(uMerge)
            ir.SetInsertPoint(uElse)
            let _ = ir.CreateCondBr(ir.CreateICmp(LLVMIntPredicate.EQ, uErr, ir.GetInt64(0)), uCold, uMerge)
            ir.SetInsertPoint(uCold)
            let _ = ir.CreateCall(coldRaise, ArenaCGType.GetCodeGenFunctionType(ctx,
                unsafe { LLVMVoidTypeInContext(ctx.raw) }), ArrayList<LLVMValueRef>())
            let _ = ir.CreateUnreachable()
            ir.SetInsertPoint(uMerge)
            let _ = ir.CreateRet(uCond)

            // Build cyclic dispatcher (has a loop -> must NOT receive inlinehint)
            let cEntry = AppendBlock(ir, cyclic, "entry")
            let cLoop = AppendBlock(ir, cyclic, "loop")
            let cCold = AppendBlock(ir, cyclic, "cold")
            let cExit = AppendBlock(ir, cyclic, "exit")
            let cx = unsafe { LLVMGetParam(cyclic, 0u32) }
            ir.SetInsertPoint(cEntry)
            let _ = ir.CreateCondBr(ir.CreateICmp(LLVMIntPredicate.EQ, cx, ir.GetInt64(0)), cCold, cLoop)
            ir.SetInsertPoint(cCold)
            let _ = ir.CreateCall(coldRaise, ArenaCGType.GetCodeGenFunctionType(ctx,
                unsafe { LLVMVoidTypeInContext(ctx.raw) }), ArrayList<LLVMValueRef>())
            let _ = ir.CreateUnreachable()
            ir.SetInsertPoint(cLoop)
            let cRes = ir.CreateCall(helper, fnTy, ArrayList<LLVMValueRef>([cx]))
            let _ = ir.CreateCondBr(ir.CreateICmp(LLVMIntPredicate.NE, cRes, ir.GetInt64(0)), cLoop, cExit)
            ir.SetInsertPoint(cExit)
            let _ = ir.CreateRet(cRes)

            // Build optsize/minsize function (like GLOBALVAR_INIT -> must NOT receive inlinehint)
            let oEntry = AppendBlock(ir, optsizeFn, "entry")
            let oCold = AppendBlock(ir, optsizeFn, "cold")
            let oHot = AppendBlock(ir, optsizeFn, "hot")
            let ox = unsafe { LLVMGetParam(optsizeFn, 0u32) }
            ir.SetInsertPoint(oEntry)
            let _ = ir.CreateCondBr(ir.CreateICmp(LLVMIntPredicate.EQ, ox, ir.GetInt64(0)), oCold, oHot)
            ir.SetInsertPoint(oCold)
            let _ = ir.CreateCall(coldRaise, ArenaCGType.GetCodeGenFunctionType(ctx,
                unsafe { LLVMVoidTypeInContext(ctx.raw) }), ArrayList<LLVMValueRef>())
            let _ = ir.CreateUnreachable()
            ir.SetInsertPoint(oHot)
            let _ = ir.CreateRet(ox)

            // Before helper has a body: dispatcher sees helper as declaration -> no inlinehint yet,
            // while outerBr still gets !prof from the 2-step cold-check diamond, and uOuterBr does NOT!
            let _ = OutlineColdRaiseBlocks(module, dispatcher)
            let _ = OutlineColdRaiseBlocks(module, unrelatedBranchFn)
            @Expect(LLVMGetInstructionMetadata(ctx, outerBr, "prof").isSome(), true)
            @Expect(LLVMGetInstructionMetadata(ctx, uOuterBr, "prof").isSome(), false)
            @Expect(HasAttributeAtIndex(dispatcher, UInt32.Max, "inlinehint"), false)

            // Define helper body later in module and run HintColdExitDispatchers
            let hEntry = AppendBlock(ir, helper, "entry")
            ir.SetInsertPoint(hEntry)
            let _ = ir.CreateRet(unsafe { LLVMGetParam(helper, 0u32) })

            HintColdExitDispatchers(module.GetLLVMModule().getOrThrow().raw)
            @Expect(HasAttributeAtIndex(dispatcher, UInt32.Max, "inlinehint"), true)
            @Expect(HasAttributeAtIndex(cyclic, UInt32.Max, "inlinehint"), false)
            @Expect(HasAttributeAtIndex(optsizeFn, UInt32.Max, "inlinehint"), false)
            let _ = VerifiedIR(module)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func inProcessBackendPromotesCjDerefHoistsLoopLoadAndStripsBeforeRestore(): Unit {
        let b = CGFixture("inprocess_cj_deref")
        let module = NewModule(b.pkg)
        let tmpDir = Directory.createTemp(".").toString()
        let objPath = tmpDir + "/cj_deref_promote.o"
        try (ir = IRBuilder2(module)) {
            let (initOk, initErr) = InitInProcessLLVMBackend(["backend", "--cangjie-pipeline"])
            @Assert(initOk, true)
            let _ = initErr

            let ctx = ir.GetLLVMContext()
            let ref = ArenaCGType.GetRefType(ctx)
            let i64Ty = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            let fnTy = ArenaCGType.GetCodeGenFunctionType(ctx, i64Ty, ArrayList<LLVMTypeRef>([ref, i64Ty]))
            let fn = module.GetOrInsertFunction("hoist_via_cj_deref", fnTy)
            SetCangjieGC(fn)
            AddAlignParamAttribute(fn, 0u32, 8u64)
            AddDereferenceableParamAttribute(fn, 0u32, 32u64)

            let entry = AppendBlock(ir, fn, "entry")
            let loopBB = AppendBlock(ir, fn, "loop")
            let condBB = AppendBlock(ir, fn, "cond")
            let exitBB = AppendBlock(ir, fn, "exit")
            let base = unsafe { LLVMGetParam(fn, 0u32) }
            let n = unsafe { LLVMGetParam(fn, 1u32) }

            ir.SetInsertPoint(entry)
            let fieldSlot = ir.GetPayloadFromObject(base)
            let child = ir.CallGCReadRef(base, fieldSlot)
            let bytesVal = unsafe { LLVMConstInt(i64Ty, 32u64, 0) }
            LLVMSetInstructionMetadata(ctx, child, "cj.deref", LLVMCreateMDTuple(ctx, LLVMValueToMetadata(bytesVal)))
            let _ = ir.CreateBr(loopBB)

            ir.SetInsertPoint(loopBB)
            let iv = ir.CreatePHI(i64Ty, name: "iv")
            let acc = ir.CreatePHI(i64Ty, name: "acc")
            let check = ir.CreateICmp(LLVMIntPredicate.SLT, iv, n)
            let _ = ir.CreateCondBr(check, condBB, exitBB)

            ir.SetInsertPoint(condBB)
            let childPayload = ir.GetPayloadFromObject(child)
            let v = ir.CreateLoad(i64Ty, childPayload, name: "v")
            let nextAcc = unsafe { LLVMBuildAdd(ir.GetBuilder().raw, acc, v, EMPTY_CSTRING) }
            let nextIv = unsafe { LLVMBuildAdd(ir.GetBuilder().raw, iv, ir.GetInt64(1), EMPTY_CSTRING) }
            let _ = ir.CreateBr(loopBB)

            ir.AddIncoming(iv, ArrayList<LLVMValueRef>([ir.GetInt64(0), nextIv]),
                ArrayList<LLVMBasicBlockRef>([entry, condBB]))
            ir.AddIncoming(acc, ArrayList<LLVMValueRef>([ir.GetInt64(0), nextAcc]),
                ArrayList<LLVMBasicBlockRef>([entry, condBB]))

            ir.SetInsertPoint(exitBB)
            let _ = ir.CreateRet(acc)

            // Pre-opt IR contains !cj.deref and verifies cleanly (also valid for external opt)
            let preIR = VerifiedIR(module)
            @Expect(preIR.contains("!cj.deref"), true)

            let cfg = InProcessBackendConfig()
            cfg.passes = "default<O2>"
            cfg.triple = "x86_64-unknown-linux-gnu"
            cfg.cpu = "x86-64"
            cfg.cgOptLevel = 2
            cfg.verifyOut = true
            let (ok, err) = CompileModuleToObjectInProcess(module.GetLLVMModule().getOrThrow(), cfg, objPath)
            @Assert(ok, true)
            let _ = err
            @Expect(exists(objPath), true)

            // Post-opt mutated IR: !cj.deref promoted & stripped, !dereferenceable stripped before
            // CJGCInstrRestore, and the loop-invariant load `%v` was hoisted out of the loop!
            let postIR = module.GetLLVMModule().getOrThrow().PrintToString()
            @Expect(postIR.contains("!cj.deref"), false)
            @Expect(postIR.contains("!dereferenceable"), false)
            // After hoisting %v out of the loop, the counted loop `acc += v` folds to `v * n`!
            @Expect(postIR.contains("mul i64"), true)
        } finally {
            if (exists(objPath)) { remove(objPath) }
            if (exists(tmpDir)) { remove(tmpDir, recursive: true) }
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }
}
