package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{Attribute, CHIRMode, ChirTypeId, CustomDefKind, ModalInfo}
import cjcj::option.{ArchType, GlobalOptions, TripleInfo}
import cjcj::utils.OverflowStrategy
import std.collection.*
import std.core.Box as CoreBox
import std.unittest.*
import std.unittest.testmacro.*

@Test
class TypeInfoAndAllocationTest {
    private func NewModule(builder: ArenaCGDeclarations, incremental!: Bool = false): CGModule {
        let options = GlobalOptions()
        options.enIncrementalCompilation = incremental
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        let diag = DiagnosticEngine()
        return CGModule(SubCHIRPackage(1), TestCodeGenContext(FrozenPackage(builder.pkg), options, false, diag))
    }

    private func OneParamFunction(result: LLVMTypeRef, param: LLVMTypeRef): LLVMTypeRef {
        var functionType = LLVMNullType()
        try (storage = LibC.malloc<LLVMTypeRef>(count: 1).asResource()) {
            functionType = unsafe {
                storage.value.write(param)
                LLVMFunctionType(result, storage.value, 1u32, 0)
            }
        }
        return functionType
    }

    @TestCase
    func packageRootComparisonRespectsSegmentsOrganizationsAndQuotes(): Unit {
        for ((left, right, expected) in [
            ("foo", "foobar", false),
            ("foo", "foo.bar", true),
            ("foo.bar", "foo.baz", true),
            ("foo::a", "foo::b", false),
            ("foo::a.bar", "foo::a.baz", true),
            ("foo::a", "other::a", false),
            ("`foo.bar`", "`foo.bar`.baz", true),
            ("`foo.bar`", "`foo.baz`", false),
            ("org::`foo.bar`.a", "org::`foo.bar`.b", true),
            ("org::`foo.bar`.a", "org::`foo.baz`.a", false),
            ("foo.`bar.baz`", "foo.bar", true),
            ("foo.`bar", "foo", false),
            ("foo$test", "foo", true),
            ("foo.bar$test", "foo", true),
            ("foobar$test", "foo", false),
            ("$test", "default", false),
            ("", "", false),
            (".bar", ".baz", false)
        ]) {
            @Expect(IsSameRootPackage(left, right), expected)
            @Expect(IsSameRootPackage(right, left), expected)
        }
    }

    private func TrustedAllocationSizes(incremental: Bool): Array<Bool> {
        let builder = CGFixture("foo")
        let types = ArrayList<ArenaTypeRef>()
        for (owner in ["foo", "foo.bar", "foobar"]) {
            let def = builder.CreateClassDef(owner, "$SizedClass_" + owner)
            let ty = builder.GetClassTy(def, ArrayList<ArenaTypeRef>())
            def.SetType(ty)
            def.AddField("value", builder.GetInt64Ty())
            builder.pkg.definitions.add(def.id)
            types.add(ty)
        }
        let module = NewModule(builder, incremental: incremental)
        try {
            return types.toArray().map({ ty => IsSizeTrustedInCompileUnit(module, ty) })
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func allocationSizeIsTrustedOnlyInTheDefiningPackage(): Unit {
        @Expect(TrustedAllocationSizes(false), [true, false, false])
    }

    @TestCase
    func allocationSizeIsNotTrustedInIncrementalBuilds(): Unit {
        @Expect(TrustedAllocationSizes(true), [false, false, false])
    }

    // Each function table holds the method pointers first and the outer type info entries after them.
    private func PureAbstractSlotIsNull(owner: String, generic: Bool): (Bool, Bool) {
        let builder = CGFixture(owner)
        let def = builder.CreateClassDef(owner, "$abstract_slot")
        let args = ArrayList<ArenaTypeRef>()
        if (generic) {
            args.add(builder.GetInt64Ty())
        }
        let inst = builder.GetClassTy(def, args)
        def.SetType(inst)
        let method = builder.CreateFunction(
            builder.GetFuncTy(ArrayList<ArenaTypeRef>(), builder.GetUnitTy()), "abstract_slot_method", packageName: owner)
        method.EnableAttr(Attribute.ABSTRACT)
        def.SetDispatch(inst, [("slot", method)])
        builder.pkg.definitions.add(def.id)
        let module = NewModule(builder)
        try {
            module.GetCGContext().GetSubCHIRPackage().chirCustomDefs.add(def)
            GenerateInterfaceExtensionDefs(module)
            let name = ArenaQualifiedName(inst)
            var table = LLVMNullValue()
            try (cName = unsafe { LibC.mallocCString(name + "_ed_" + name + ".ft") }.asResource()) {
                table = unsafe { LLVMGetNamedGlobal(module.GetLLVMModule().getOrThrow().raw, cName.value) }
            }
            @Assert(table.isNull(), false)
            let entries = unsafe { LLVMGetInitializer(table) }
            // LLVM folds an all-null table into a zero initializer, which has no operands.
            if (unsafe { LLVMIsNull(entries) } != 0) {
                return (true, true)
            }
            return unsafe {
                (LLVMIsNull(LLVMGetOperand(entries, 0u32)) != 0, LLVMIsNull(LLVMGetOperand(entries, 1u32)) != 0)
            }
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func genericTargetHasNoOuterTypeFunctionForPureAbstractMethod(): Unit {
        let (methodIsNull, outerIsNull) = PureAbstractSlotIsNull("abstract_generic", true)
        @Expect(methodIsNull, true)
        @Expect(outerIsNull, true)
    }

    @TestCase
    func plainTargetKeepsOuterTypeSentinelForPureAbstractMethod(): Unit {
        let (methodIsNull, outerIsNull) = PureAbstractSlotIsNull("abstract_plain", false)
        @Expect(methodIsNull, true)
        @Expect(outerIsNull, false)
    }

    @TestCase
    func throwingFloatCastAcceptsModalTypes(): Unit {
        let module = NewModule(CGFixture("ti_guard"))
        try (ir = IRBuilder2(module)) {
            let types = module.GetCGContext().declarations
            let modal = ModalInfo(CHIRMode.MAYBE)
            let source = types.WithModal(types.GetFloat64Ty(), modal)
            let target = types.WithModal(types.GetInt64Ty(), modal)
            let sourceType = module.GetArenaCGType(source).GetLLVMType()
            let targetType = module.GetArenaCGType(target).GetLLVMType()
            let fn = module.GetOrInsertFunction("checked_cast", OneParamFunction(targetType, sourceType))
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            var emissionError = ""
            try {
                let result = CastValueToType(ir, unsafe { LLVMGetParam(fn, 0u32) }, source, target, targetType,
                    overflowStrategy: OverflowStrategy.THROWING)
                ir.CreateRet(result)
            } catch (e: Exception) {
                emissionError = e.message
            }
            @Assert(emissionError, "")
            let llvm = module.GetLLVMModule().getOrThrow().PrintToString()
            @Expect(llvm.contains("f2i.lt.min"), true)
            @Expect(llvm.contains("f2i.gt.max"), true)
            for (message in ["The result would be less than Int64.Min.", "The result would be greater than Int64.Max."]) {
                @Expect(module.GetCGContext().GetCJString(GetCjStringLiteralName(message)), Some(message))
            }
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func extensionUpperBoundsFollowBothNestedTemplateChecks(): Unit {
        let context = CGFixture("ti_guard")
        let pkg = context.pkg
        let t = context.GetGenericTy("T")
        let u = context.GetGenericTy("U")
        let boxDef = context.CreateClassDef("ti_guard", "$Box")
        let boxed = context.GetGenericTy("BoxParam")
        boxDef.AddGenericTypeParam(boxed)
        boxDef.SetType(context.GetClassTy(boxDef, ArrayList<ArenaTypeRef>([boxed])))
        pkg.definitions.add(boxDef.id)
        let boxT = context.GetClassTy(boxDef, ArrayList<ArenaTypeRef>([t]))
        let boxU = context.GetClassTy(boxDef, ArrayList<ArenaTypeRef>([u]))
        let bound = context.CreateClassDef("ti_guard", "$J", isClass: false)
        let boundParam = context.GetGenericTy("BoundParam")
        bound.AddGenericTypeParam(boundParam)
        bound.SetType(context.GetClassTy(bound, ArrayList<ArenaTypeRef>([boundParam])))
        pkg.definitions.add(bound.id)
        t.decls.interner.SetGenericBounds(t.id, [context.GetClassTy(bound, ArrayList<ArenaTypeRef>([boxU])).id])
        let marker = context.CreateClassDef("ti_guard", "$Marker", isClass: false)
        let markerType = context.GetClassTy(marker, ArrayList<ArenaTypeRef>())
        marker.SetType(markerType)
        pkg.definitions.add(marker.id)
        let target = context.GetTupleTy(ArrayList<ArenaTypeRef>([boxT, boxU]))
        let extension = context.Nominal(CustomDefKind.TYPE_EXTEND, "ti_guard", "TupleExtension")
        extension.SetType(target)
        extension.AddGenericTypeParam(t)
        extension.AddGenericTypeParam(u)
        extension.AddImplementedInterfaceTy(markerType)
        pkg.definitions.add(extension.id)

        let module = NewModule(context)
        try {
            module.GetCGContext().GetSubCHIRPackage().chirCustomDefs.add(extension)
            GenerateInterfaceExtensionDefs(module)
            let name = ArenaQualifiedName(target) + "_ed_" + ArenaQualifiedName(markerType) + "_cs"
            var predicate = LLVMNullValue()
            try (cName = unsafe { LibC.mallocCString(name) }.asResource()) {
                predicate = unsafe { LLVMGetNamedFunction(module.GetLLVMModule().getOrThrow().raw, cName.value) }
            }
            @Assert(predicate.isNull(), false)
            @Assert(module.Verify(), true)

            // Follow the matching edge of each guard to the subtype test for T <: J<Box<U>>.
            var templateChecks = 0
            var boundChecks = 0
            var block = unsafe { LLVMGetFirstBasicBlock(predicate) }
            while (!block.isNull()) {
                var instruction = unsafe { LLVMGetFirstInstruction(block) }
                while (!instruction.isNull()) {
                    if (!unsafe { LLVMIsACallInst(instruction) }.isNull()) {
                        let callee = unsafe { LLVMGetCalledValue(instruction) }
                        let calleeName = LLVMCStringToString(unsafe { LLVMGetValueName(callee) }) ?? ""
                        if (calleeName.startsWith("llvm.cj.is.subtype")) {
                            @Expect(templateChecks, 2)
                            boundChecks++
                        }
                    }
                    instruction = unsafe { LLVMGetNextInstruction(instruction) }
                }
                let terminator = unsafe { LLVMGetBasicBlockTerminator(block) }
                let successors = unsafe { LLVMGetNumSuccessors(terminator) }
                if (successors == 0u32) {
                    break
                }
                block = unsafe { LLVMGetSuccessor(terminator, 0u32) }
                let blockName = LLVMCStringToString(unsafe { LLVMGetBasicBlockName(block) }) ?? ""
                if (blockName.startsWith("_0_tt_true") || blockName.startsWith("_1_tt_true")) {
                    templateChecks++
                }
            }
            @Expect(templateChecks, 2)
            @Expect(boundChecks, 1)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func nestedTypeInfoReadsStayInGuardedBlock(): Unit {
        let context = CGFixture("ti_guard")
        let module = NewModule(context)
        try (ir = IRBuilder2(module)) {
            let ti = ArenaCGType.GetOrCreateTypeInfoPtrType(module.GetLLVMContext())
            let slotTy = unsafe { LLVMPointerType(ti, 0u32) }
            let predicate = module.GetOrInsertFunction("predicate", OneParamFunction(ti, slotTy))
            let slot = unsafe { LLVMGetParam(predicate, 0u32) }
            let entry = ir.CreateEntryBasicBlock(predicate, "entry")
            let guarded = ir.CreateBasicBlockAtEnd(predicate, "guarded")
            let miss = ir.CreateBasicBlockAtEnd(predicate, "miss")
            ir.SetInsertPoint(entry)
            let hasSlot = ir.CreateICmp(LLVMIntPredicate.NE, slot, unsafe { LLVMConstNull(slotTy) })
            ir.CreateCondBr(hasSlot, guarded, miss)
            ir.SetInsertPoint(miss)
            ir.CreateRet(unsafe { LLVMConstNull(ti) })
            ir.SetInsertPoint(guarded)
            let t = context.GetGenericTy("T")
            let inner = context.GetTupleTy(ArrayList<ArenaTypeRef>([t, context.GetInt64Ty()]))
            let outer = context.GetTupleTy(ArrayList<ArenaTypeRef>([inner, context.GetInt64Ty()]))
            let providers = HashMap<ChirTypeId, (IRBuilder2) -> LLVMValueRef>()
            let observed = CoreBox<LLVMBasicBlockRef>(LLVMNullBasicBlock())
            providers[t.id] = { current: IRBuilder2 =>
                observed.value = current.GetInsertBlock()
                current.CreateLoad(ti, slot, name: "child.ti")
            }
            let generated = ir.CreateTypeInfo(outer, providers, canChangeBB: false)
            ir.CreateRet(ir.CreateBitCast(generated, ti))
            @Expect(observed.value.toUIntNative(), guarded.toUIntNative())
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func runtimeHeaderLoadPreservesTheExistingAS1Slot(): Unit {
        let module = NewModule(CGFixture("ti_guard"))
        try (ir = IRBuilder2(module)) {
            let ti = ArenaCGType.GetOrCreateTypeInfoPtrType(module.GetLLVMContext())
            let receiver = unsafe { LLVMPointerType(ti, 1u32) }
            let method = module.GetOrInsertFunction("read_header", OneParamFunction(ti, receiver))
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(method, "entry"))
            ir.CreateRet(ir.GetTypeInfoFromObject(unsafe { LLVMGetParam(method, 0u32) }))
            let llvm = module.GetLLVMModule().getOrThrow().PrintToString()
            @Expect(llvm.contains("addrspace(1)"), true)
            @Expect(llvm.contains("inttoptr"), false)
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func repeatedOuterTypeInfoSlotsReferToTheSameHelper(): Unit {
        let context = CGFixture("ti_guard")
        let pkg = context.pkg
        let def = context.CreateClassDef("ti_guard", "$outer_fixture")
        let intTy = context.GetInt64Ty()
        let inst = context.GetClassTy(def, ArrayList<ArenaTypeRef>([intTy]))
        def.SetType(inst)
        let unitTy = context.GetUnitTy()
        let sig = context.GetFuncTy(ArrayList<ArenaTypeRef>(), unitTy)
        let dispatch = context.CreateFunction(sig, "outer_dispatch", packageName: "ti_guard")
        dispatch.EnableAttr(Attribute.STATIC)
        def.SetDispatch(inst, [("first", dispatch), ("second", dispatch)])
        pkg.definitions.add(def.id)
        let module = NewModule(context)
        try {
            module.GetCGContext().GetSubCHIRPackage().chirCustomDefs.add(def)

            GenerateInterfaceExtensionDefs(module)

            let name = ArenaQualifiedName(inst)
            var fnTable = LLVMNullValue()
            try (cName = unsafe { LibC.mallocCString(name + "_ed_" + name + ".ft") }.asResource()) {
                fnTable = unsafe { LLVMGetNamedGlobal(module.GetLLVMModule().getOrThrow().raw, cName.value) }
            }
            @Assert(fnTable.isNull(), false)
            let (a, b) = unsafe {
                let data = LLVMGetInitializer(fnTable)
                (LLVMGetOperand(data, 2u32), LLVMGetOperand(data, 3u32))
            }
            @Assert(a.isNull(), false)
            @Expect(unsafe { LLVMIsNull(a) }, 0)
            @Expect(a.toUIntNative(), b.toUIntNative())
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }
}
