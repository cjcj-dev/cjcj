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
        let name = ArenaQualifiedName(target) + "_ed_" + ArenaQualifiedName(parent)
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
}
