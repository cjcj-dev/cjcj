package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.Attribute
import cjcj::option.{ArchType, GlobalOptions, LTOMode, OutputMode, TripleInfo}
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

// Tier-3 WPD metadata on `.ft` function tables
// (docs/design/thinlto_wpd_devirtualization.md 3.1-3.2).
@Test
class WPDTypeMetadataTest {
    private func NewModule(builder: ArenaCGDeclarations, lto: LTOMode): CGModule {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.ltoMod = lto
        let diag = DiagnosticEngine()
        return CGModule(SubCHIRPackage(1), TestCodeGenContext(FrozenPackage(builder.pkg), options, false, diag))
    }

    private func NewWPDModule(builder: ArenaCGDeclarations): CGModule {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.ltoMod = LTOMode.THIN_LTO
        options.enableExperimentalWpd = true
        options.disableReflection = true
        let diag = DiagnosticEngine()
        return CGModule(SubCHIRPackage(1), TestCodeGenContext(FrozenPackage(builder.pkg), options, false, diag))
    }

    // One class with a single own vtable slot; returns its module, its own `.ft`
    // global (null if missing) and the class type.
    private func EmitOwnTable(owner: String, generic: Bool, lto: LTOMode): (CGModule, LLVMValueRef, ArenaTypeRef) {
        let context = CGFixture(owner)
        let def = context.CreateClassDef(owner, "$wpd_base")
        let args = ArrayList<ArenaTypeRef>()
        if (generic) {
            args.add(context.GetInt64Ty())
        }
        let inst = context.GetClassTy(def, args)
        def.SetType(inst)
        let sig = context.GetFuncTy(ArrayList<ArenaTypeRef>(), context.GetUnitTy())
        let impl = context.CreateFunction(sig, "wpd_slot", packageName: owner)
        impl.EnableAttr(Attribute.STATIC)
        def.SetDispatch(inst, [("slot", impl)])
        context.pkg.definitions.add(def.id)
        let module = NewModule(context, lto)
        module.GetCGContext().GetSubCHIRPackage().chirCustomDefs.add(def)
        GenerateInterfaceExtensionDefs(module)
        let name = ArenaQualifiedName(inst)
        return (module, NamedGlobal(module, name + "_ed_" + name + ".ft"), inst)
    }

    private func NamedGlobal(module: CGModule, name: String): LLVMValueRef {
        var global = LLVMNullValue()
        try (cName = unsafe { LibC.mallocCString(name) }.asResource()) {
            global = unsafe { LLVMGetNamedGlobal(module.GetLLVMModule().getOrThrow().raw, cName.value) }
        }
        return global
    }

    private func Release(module: CGModule): Unit {
        module.Clear()
        module.GetCGContext().GetCGPkgContext().Clear()
    }

    @TestCase
    func classFunctionTableCarriesTypeMetadataUnderLTO(): Unit {
        let (module, table, inst) = EmitOwnTable("wpd_lto", false, LTOMode.FULL_LTO)
        try {
            @Assert(table.isNull(), false)
            let ctx = module.GetLLVMContext()
            let node = LLVMGetGlobalMetadata(ctx, table, "type")
            @Assert(node.isSome(), true)
            let ops = LLVMGetMDNodeOperands(node.getOrThrow())
            @Assert(ops.size, 2)
            // !{i64 0, !"_CJT.vt.<qualified(I)>"}
            @Assert(ops[0].isNull(), false)
            @Expect(unsafe { LLVMGetIntTypeWidth(LLVMTypeOf(ops[0])) }, 64u32)
            @Expect(unsafe { LLVMConstIntGetZExtValue(ops[0]) }, 0u64)
            let typeId = "_CJT.vt." + ArenaQualifiedName(inst)
            @Expect(LLVMGetMDStringValue(ops[1]), Some(typeId))
            @Expect(WPDClassVTableTypeId(inst), typeId)
            @Expect(module.Verify(), true)
        } finally {
            Release(module)
        }
    }

    @TestCase
    func functionTableHasNoTypeMetadataWithoutLTO(): Unit {
        let (module, table, _) = EmitOwnTable("wpd_nolto", false, LTOMode.NO_LTO)
        try {
            @Assert(table.isNull(), false)
            @Expect(LLVMGlobalHasMetadata(module.GetLLVMContext(), table, "type"), false)
            @Expect(module.Verify(), true)
        } finally {
            Release(module)
        }
    }

    // A subclass's `.ft` for its superclass carries the superclass's type id (not
    // the subclass's); a class's `.ft` for an interface carries none (phase 3).
    @TestCase
    func subclassTableUsesInheritedClassIdAndInterfaceTableHasNone(): Unit {
        let owner = "wpd_sub"
        let context = CGFixture(owner)
        let unitSig = context.GetFuncTy(ArrayList<ArenaTypeRef>(), context.GetUnitTy())
        let base = context.CreateClassDef(owner, "$wpd_parent")
        let baseTy = context.GetClassTy(base, ArrayList<ArenaTypeRef>())
        base.SetType(baseTy)
        let iface = context.CreateClassDef(owner, "$wpd_iface", isClass: false)
        let ifaceTy = context.GetClassTy(iface, ArrayList<ArenaTypeRef>())
        iface.SetType(ifaceTy)
        let sub = context.CreateClassDef(owner, "$wpd_child")
        let subTy = context.GetClassTy(sub, ArrayList<ArenaTypeRef>())
        sub.SetType(subTy)
        sub.SetSuperClassTy(baseTy)
        let impl = context.CreateClassDef(owner, "$wpd_impl")
        let implTy = context.GetClassTy(impl, ArrayList<ArenaTypeRef>())
        impl.SetType(implTy)
        impl.AddImplementedInterfaceTy(ifaceTy)
        let baseImpl = context.CreateFunction(unitSig, "wpd_parent_slot", packageName: owner)
        baseImpl.EnableAttr(Attribute.STATIC)
        let ifaceImpl = context.CreateFunction(unitSig, "wpd_iface_slot", packageName: owner)
        ifaceImpl.EnableAttr(Attribute.STATIC)
        sub.SetDispatch(baseTy, [("p", baseImpl)])
        impl.SetDispatch(ifaceTy, [("i", ifaceImpl)])
        context.pkg.definitions.add(sub.id)
        context.pkg.definitions.add(impl.id)
        let module = NewModule(context, LTOMode.FULL_LTO)
        try {
            module.GetCGContext().GetSubCHIRPackage().chirCustomDefs.add(sub)
            module.GetCGContext().GetSubCHIRPackage().chirCustomDefs.add(impl)
            GenerateInterfaceExtensionDefs(module)
            let classTable = NamedGlobal(module,
                ArenaQualifiedName(subTy) + "_ed_" + ArenaQualifiedName(baseTy) + ".ft")
            let ifaceTable = NamedGlobal(module,
                ArenaQualifiedName(implTy) + "_ed_" + ArenaQualifiedName(ifaceTy) + ".ft")
            @Assert(classTable.isNull(), false)
            @Assert(ifaceTable.isNull(), false)
            let ctx = module.GetLLVMContext()
            let node = LLVMGetGlobalMetadata(ctx, classTable, "type")
            @Assert(node.isSome(), true)
            let ops = LLVMGetMDNodeOperands(node.getOrThrow())
            @Assert(ops.size, 2)
            @Expect(unsafe { LLVMConstIntGetZExtValue(ops[0]) }, 0u64)
            @Expect(LLVMGetMDStringValue(ops[1]), Some("_CJT.vt." + ArenaQualifiedName(baseTy)))
            @Expect(LLVMGlobalHasMetadata(ctx, ifaceTable, "type"), false)
            @Expect(module.Verify(), true)
        } finally {
            Release(module)
        }
    }

    @TestCase
    func genericIntroTypeStaysOutOfWPDUnderLTO(): Unit {
        let (module, table, _) = EmitOwnTable("wpd_generic", true, LTOMode.THIN_LTO)
        try {
            @Assert(table.isNull(), false)
            @Expect(LLVMGlobalHasMetadata(module.GetLLVMContext(), table, "type"), false)
            @Expect(module.Verify(), true)
        } finally {
            Release(module)
        }
    }

    @TestCase
    func activeThinLtoWpdAddsPublicVCallVisibility(): Unit {
        let context = CGFixture("wpd_visibility")
        let def = context.CreateClassDef("wpd_visibility", "$wpd_class")
        let inst = context.GetClassTy(def, ArrayList<ArenaTypeRef>())
        def.SetType(inst)
        let sig = context.GetFuncTy(ArrayList<ArenaTypeRef>(), context.GetUnitTy())
        let impl = context.CreateFunction(sig, "wpd_visibility_slot", packageName: "wpd_visibility")
        impl.EnableAttr(Attribute.STATIC)
        def.SetDispatch(inst, [("slot", impl)])
        context.pkg.definitions.add(def.id)
        let module = NewWPDModule(context)
        try {
            module.GetCGContext().GetSubCHIRPackage().chirCustomDefs.add(def)
            GenerateInterfaceExtensionDefs(module)
            let name = ArenaQualifiedName(inst)
            let table = NamedGlobal(module, name + "_ed_" + name + ".ft")
            @Assert(table.isNull(), false)
            let ctx = module.GetLLVMContext()
            @Expect(LLVMGlobalHasMetadata(ctx, table, "type"), true)
            @Expect(LLVMGlobalHasMetadata(ctx, table, "vcall_visibility"), true)
            let visibility = LLVMGetGlobalMetadata(ctx, table, "vcall_visibility")
            @Assert(visibility.isSome(), true)
            let operands = LLVMGetMDNodeOperands(visibility.getOrThrow())
            @Expect(operands.size, 1)
            @Expect(unsafe { LLVMConstIntGetZExtValue(operands[0]) }, 0u64)
            @Expect(module.Verify(), true)
        } finally {
            Release(module)
        }
    }

    @TestCase
    func disabledWpdDoesNotAddVCallVisibility(): Unit {
        let (module, table, _) = EmitOwnTable("wpd_visibility_disabled", false, LTOMode.THIN_LTO)
        try {
            @Assert(table.isNull(), false)
            @Expect(LLVMGlobalHasMetadata(module.GetLLVMContext(), table, "type"), true)
            @Expect(LLVMGlobalHasMetadata(module.GetLLVMContext(), table, "vcall_visibility"), false)
            @Expect(module.Verify(), true)
        } finally {
            Release(module)
        }
    }

    @TestCase
    func externallyVisibleTableIsRejectedForVCallVisibility(): Unit {
        let context = CGFixture("wpd_external_visibility")
        let module = NewWPDModule(context)
        try {
            let i8Type = unsafe { LLVMInt8TypeInContext(module.GetLLVMContext().raw) }
            let table = GetOrInsertCodeGenGlobal(module, "wpd_external_table", i8Type)
            unsafe { LLVMSetLinkage(table, LLVMLinkageValue(LLVMLinkage.External)) }
            @Expect(IsWPDVCallVisibilitySafe(table), false)
        } finally {
            Release(module)
        }
    }

    @TestCase
    func openOutputDoesNotAddVCallVisibility(): Unit {
        let context = CGFixture("wpd_shared")
        let def = context.CreateClassDef("wpd_shared", "$wpd_class")
        let inst = context.GetClassTy(def, ArrayList<ArenaTypeRef>())
        def.SetType(inst)
        let sig = context.GetFuncTy(ArrayList<ArenaTypeRef>(), context.GetUnitTy())
        let impl = context.CreateFunction(sig, "wpd_shared_slot", packageName: "wpd_shared")
        impl.EnableAttr(Attribute.STATIC)
        def.SetDispatch(inst, [("slot", impl)])
        context.pkg.definitions.add(def.id)
        let module = NewWPDModule(context)
        try {
            module.GetCGContext().GetCompileOptions().outputMode = OutputMode.SHARED_LIB
            module.GetCGContext().GetSubCHIRPackage().chirCustomDefs.add(def)
            GenerateInterfaceExtensionDefs(module)
            let name = ArenaQualifiedName(inst)
            let table = NamedGlobal(module, name + "_ed_" + name + ".ft")
            @Assert(table.isNull(), false)
            @Expect(LLVMGlobalHasMetadata(module.GetLLVMContext(), table, "type"), true)
            @Expect(LLVMGlobalHasMetadata(module.GetLLVMContext(), table, "vcall_visibility"), false)
        } finally {
            Release(module)
        }
    }
}
