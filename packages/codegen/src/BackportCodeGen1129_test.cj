package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.*
import cjcj::option.{ArchType, GlobalOptions, TripleInfo}
import cjcj::utils.OverflowStrategy
import std.collection.*
import std.core.Box as CoreBox
import std.unittest.*
import std.unittest.testmacro.*

@Test
class BackportCodeGen1129Test {
    private func NewModule(builder: CHIRBuilder, pkg!: Option<Package> = None): CGModule {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        let diag = DiagnosticEngine()
        let data = pkg ?? builder.CreatePackage("ti_guard")
        return CGModule(SubCHIRPackage(1), TestCodeGenContext(data, options, false, diag))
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
    func throwingFloatCastAcceptsModalTypes(): Unit {
        let module = NewModule(CHIRBuilder(CHIRContext()))
        try (ir = IRBuilder2(module)) {
            let modal = ModalInfo(CHIRMode.MAYBE)
            let source = FloatType(TypeKind.TYPE_FLOAT64, modal: modal)
            let target = IntType(TypeKind.TYPE_INT64, modal: modal)
            let sourceType = module.GetArenaCGType(source).GetLLVMType()
            let targetType = module.GetArenaCGType(target).GetLLVMType()
            let fn = module.GetOrInsertFunction("checked_cast", OneParamFunction(targetType, sourceType))
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            var emissionError = ""
            try {
                let result = CastValueToType(ir, unsafe { LLVMGetParam(fn, 0u32) }, module.FixtureType(source), module.FixtureType(target), targetType,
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
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let pkg = builder.CreatePackage("ti_guard")
        let t = context.GetGenericTy("T")
        let u = context.GetGenericTy("U")
        let boxDef = builder.CreateClassDef("ti_guard", "$Box")
        let boxed = context.GetGenericTy("BoxParam")
        boxDef.AddGenericTypeParam(boxed)
        boxDef.SetType(context.GetClassTy(boxDef, ArrayList<Type>([boxed])))
        pkg.AddClass(boxDef)
        let boxT = context.GetClassTy(boxDef, ArrayList<Type>([t]))
        let boxU = context.GetClassTy(boxDef, ArrayList<Type>([u]))
        let bound = builder.CreateClassDef("ti_guard", "$J", isClass: false)
        let boundParam = context.GetGenericTy("BoundParam")
        bound.AddGenericTypeParam(boundParam)
        bound.SetType(context.GetClassTy(bound, ArrayList<Type>([boundParam])))
        pkg.AddClass(bound)
        t.SetUpperBounds(ArrayList<Type>([context.GetClassTy(bound, ArrayList<Type>([boxU]))]))
        let marker = builder.CreateClassDef("ti_guard", "$Marker", isClass: false)
        let markerType = context.GetClassTy(marker, ArrayList<Type>())
        marker.SetType(markerType)
        pkg.AddClass(marker)
        let target = context.GetTupleTy(ArrayList<Type>([boxT, boxU]))
        let extension = builder.CreateExtendDef("ti_guard", "TupleExtension")
        extension.SetExtendedType(target)
        extension.AddGenericTypeParam(t)
        extension.AddGenericTypeParam(u)
        extension.AddImplementedInterfaceTy(markerType)
        pkg.AddExtend(extension)

        let module = NewModule(builder, pkg: pkg)
        try {
            module.GetCGContext().GetSubCHIRPackage().chirCustomDefs.add(module.FixtureDef(extension))
            GenerateInterfaceExtensionDefs(module)
            let name = GetTypeQualifiedName(target) + "_ed_" + GetTypeQualifiedName(markerType) + "_cs"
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
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let module = NewModule(builder)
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
            let inner = context.GetTupleTy(ArrayList<Type>([t, context.GetInt64Ty()]))
            let outer = context.GetTupleTy(ArrayList<Type>([inner, context.GetInt64Ty()]))
            let providers = HashMap<ChirTypeId, (IRBuilder2) -> LLVMValueRef>()
            let observed = CoreBox<LLVMBasicBlockRef>(LLVMNullBasicBlock())
            providers[module.FixtureType(t).id] = { current: IRBuilder2 =>
                observed.value = current.GetInsertBlock()
                current.CreateLoad(ti, slot, name: "child.ti")
            }
            let generated = ir.CreateTypeInfo(module.FixtureType(outer), providers, canChangeBB: false)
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
        let module = NewModule(CHIRBuilder(CHIRContext()))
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
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let pkg = builder.CreatePackage("ti_guard")
        let def = builder.CreateClassDef("ti_guard", "$outer_fixture")
        let intTy = context.GetInt64Ty()
        let inst = context.GetClassTy(def, ArrayList<Type>([intTy]))
        def.SetType(inst)
        let unitTy = context.GetUnitTy()
        let sig = context.GetFuncTy(ArrayList<Type>(), unitTy)
        let dispatch = builder.CreateFunction(sig, "outer_dispatch", packageName: "ti_guard")
        dispatch.EnableAttr(Attribute.STATIC)
        let first = VirtualMethodInfo(FuncSigInfo(sig, funcName: "first"), dispatch,
            AttributeInfo(), sig, inst, unitTy)
        let second = VirtualMethodInfo(FuncSigInfo(sig, funcName: "second"), dispatch,
            AttributeInfo(), sig, inst, unitTy)
        def.GetModifiableDefVTable().AddNewItemToTypeVTable(inst, ArrayList<VirtualMethodInfo>([first, second]))
        pkg.AddClass(def)
        let module = NewModule(builder, pkg: pkg)
        try {
            module.GetCGContext().GetSubCHIRPackage().chirCustomDefs.add(module.FixtureDef(def))

            GenerateInterfaceExtensionDefs(module)

            let name = GetTypeQualifiedName(inst)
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
