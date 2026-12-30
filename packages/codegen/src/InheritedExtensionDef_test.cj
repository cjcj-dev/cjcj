package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.CustomDefKind
import cjcj::option.{ArchType, GlobalOptions, TripleInfo}
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

// Upstream eb6df5b6ea: a subclass inherits the interface extensions declared on its parent classes.
@Test
class InheritedExtensionDefTest {
    private func Interface(context: ArenaCGDeclarations, name: String): ArenaDefinition {
        let def = context.CreateClassDef("inherit_ext", name, isClass: false)
        context.pkg.definitions.add(def.id)
        return def
    }

    private func Args(types: Array<ArenaTypeRef>): ArrayList<ArenaTypeRef> {
        return ArrayList<ArenaTypeRef>(types)
    }

    private func Emit(context: ArenaCGDeclarations, def: ArenaDefinition): CGModule {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        let module = CGModule(SubCHIRPackage(1),
            TestCodeGenContext(FrozenPackage(context.pkg), options, false, DiagnosticEngine()))
        module.GetCGContext().GetSubCHIRPackage().chirCustomDefs.add(def)
        GenerateInterfaceExtensionDefs(module)
        return module
    }

    private func HasExtensionDef(module: CGModule, target: ArenaTypeRef, parent: ArenaTypeRef): Bool {
        let name = ExtensionDefSymbolName(ArenaQualifiedName(target), ArenaQualifiedName(parent))
        var found = false
        try (cName = unsafe { LibC.mallocCString(name) }.asResource()) {
            found = !unsafe { LLVMGetNamedGlobal(module.GetLLVMModule().getOrThrow().raw, cName.value) }.isNull()
        }
        return found
    }

    private func Release(module: CGModule): Unit {
        module.Clear()
        module.GetCGContext().GetCGPkgContext().Clear()
    }

    @TestCase
    func subclassEmitsExtensionDefOfParentExtension(): Unit {
        let context = CGFixture("inherit_ext")
        let marker = Interface(context, "$I")
        let markerType = context.GetClassTy(marker, Args([]))
        marker.SetType(markerType)
        let base = context.CreateClassDef("inherit_ext", "$A")
        let baseType = context.GetClassTy(base, Args([]))
        base.SetType(baseType)
        context.pkg.definitions.add(base.id)
        let derived = context.CreateClassDef("inherit_ext", "$B")
        let derivedType = context.GetClassTy(derived, Args([]))
        derived.SetType(derivedType)
        derived.SetSuperClassTy(baseType)
        context.pkg.definitions.add(derived.id)
        let extension = context.Nominal(CustomDefKind.TYPE_EXTEND, "inherit_ext", "ExtendA")
        extension.SetType(baseType)
        extension.AddImplementedInterfaceTy(markerType)
        context.pkg.definitions.add(extension.id)

        let module = Emit(context, derived)
        try {
            @Expect(HasExtensionDef(module, derivedType, baseType), true)
            @Expect(HasExtensionDef(module, derivedType, markerType), true)
        } finally {
            Release(module)
        }
    }

    @TestCase
    func genericParentExtensionIsInstantiatedAndConstrainedOneIsSkipped(): Unit {
        let context = CGFixture("inherit_ext")
        let marker = Interface(context, "$J")
        let element = context.GetGenericTy("E")
        marker.AddGenericTypeParam(element)
        marker.SetType(context.GetClassTy(marker, Args([element])))
        let bound = Interface(context, "$Bound")
        let boundType = context.GetClassTy(bound, Args([]))
        bound.SetType(boundType)
        let constrained = Interface(context, "$K")
        let constrainedType = context.GetClassTy(constrained, Args([]))
        constrained.SetType(constrainedType)

        let base = context.CreateClassDef("inherit_ext", "$G")
        let t = context.GetGenericTy("T")
        base.AddGenericTypeParam(t)
        base.SetType(context.GetClassTy(base, Args([t])))
        context.pkg.definitions.add(base.id)
        let derived = context.CreateClassDef("inherit_ext", "$D")
        let derivedType = context.GetClassTy(derived, Args([]))
        derived.SetType(derivedType)
        derived.SetSuperClassTy(context.GetClassTy(base, Args([context.GetInt64Ty()])))
        context.pkg.definitions.add(derived.id)

        let u = context.GetGenericTy("U")
        let extension = context.Nominal(CustomDefKind.TYPE_EXTEND, "inherit_ext", "ExtendG")
        extension.SetType(context.GetClassTy(base, Args([u])))
        extension.AddGenericTypeParam(u)
        extension.AddImplementedInterfaceTy(context.GetClassTy(marker, Args([u])))
        context.pkg.definitions.add(extension.id)
        let v = context.GetGenericTy("V")
        v.decls.interner.SetGenericBounds(v.id, [boundType.id])
        let guarded = context.Nominal(CustomDefKind.TYPE_EXTEND, "inherit_ext", "ExtendGuarded")
        guarded.SetType(context.GetClassTy(base, Args([v])))
        guarded.AddGenericTypeParam(v)
        guarded.AddImplementedInterfaceTy(constrainedType)
        context.pkg.definitions.add(guarded.id)

        let instantiated = context.GetClassTy(marker, Args([context.GetInt64Ty()]))
        let module = Emit(context, derived)
        try {
            @Expect(HasExtensionDef(module, derivedType, instantiated), true)
            @Expect(HasExtensionDef(module, derivedType, constrainedType), false)
        } finally {
            Release(module)
        }
    }

    @TestCase
    func collidingEdSubstringsEmitDistinctExtensionDefs(): Unit {
        let context = CGFixture("p")
        let iface1 = context.CreateClassDef("X_ed_q", "$J", isClass: false)
        let iface1Ty = context.GetClassTy(iface1, Args([]))
        iface1.SetType(iface1Ty)
        context.pkg.definitions.add(iface1.id)

        let iface2 = context.CreateClassDef("q", "$J", isClass: false)
        let iface2Ty = context.GetClassTy(iface2, Args([]))
        iface2.SetType(iface2Ty)
        context.pkg.definitions.add(iface2.id)

        let cls1 = context.CreateClassDef("p", "$A")
        let cls1Ty = context.GetClassTy(cls1, Args([]))
        cls1.SetType(cls1Ty)
        cls1.AddImplementedInterfaceTy(iface1Ty)
        context.pkg.definitions.add(cls1.id)

        let cls2 = context.CreateClassDef("p", "$A_ed_X")
        let cls2Ty = context.GetClassTy(cls2, Args([]))
        cls2.SetType(cls2Ty)
        cls2.AddImplementedInterfaceTy(iface2Ty)
        context.pkg.definitions.add(cls2.id)

        // Also test boundary overlap: "p:A_" + "_ed_" + "ed_q:J" vs "p:A__ed" + "_ed_" + "q:J".
        let iface3 = context.CreateClassDef("ed_q", "$J", isClass: false)
        let iface3Ty = context.GetClassTy(iface3, Args([]))
        iface3.SetType(iface3Ty)
        context.pkg.definitions.add(iface3.id)

        let cls3 = context.CreateClassDef("p", "$A_")
        let cls3Ty = context.GetClassTy(cls3, Args([]))
        cls3.SetType(cls3Ty)
        cls3.AddImplementedInterfaceTy(iface3Ty)
        context.pkg.definitions.add(cls3.id)

        let cls4 = context.CreateClassDef("p", "$A__ed")
        let cls4Ty = context.GetClassTy(cls4, Args([]))
        cls4.SetType(cls4Ty)
        cls4.AddImplementedInterfaceTy(iface2Ty)
        context.pkg.definitions.add(cls4.id)

        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        let module = CGModule(SubCHIRPackage(1),
            TestCodeGenContext(FrozenPackage(context.pkg), options, false, DiagnosticEngine()))
        for (def in [cls1, cls2, cls3, cls4]) {
            module.GetCGContext().GetSubCHIRPackage().chirCustomDefs.add(def)
        }
        GenerateInterfaceExtensionDefs(module)
        try {
            @Expect(ExtensionDefSymbolName(ArenaQualifiedName(cls1Ty), ArenaQualifiedName(iface1Ty)) !=
                ExtensionDefSymbolName(ArenaQualifiedName(cls2Ty), ArenaQualifiedName(iface2Ty)), true)
            @Expect(ExtensionDefSymbolName(ArenaQualifiedName(cls3Ty), ArenaQualifiedName(iface3Ty)) !=
                ExtensionDefSymbolName(ArenaQualifiedName(cls4Ty), ArenaQualifiedName(iface2Ty)), true)
            @Expect(HasExtensionDef(module, cls1Ty, iface1Ty), true)
            @Expect(HasExtensionDef(module, cls2Ty, iface2Ty), true)
            @Expect(HasExtensionDef(module, cls3Ty, iface3Ty), true)
            @Expect(HasExtensionDef(module, cls4Ty, iface2Ty), true)
            @Expect(module.Verify(), true)
        } finally {
            Release(module)
        }
    }
}
