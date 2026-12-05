package cjcj::codegen

import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::basic.DiagnosticEngine
import cjcj::chir.*
import cjcj::option.{ArchType, GlobalOptions, TripleInfo}

private class DeclarationFixture {
    let types = ChirTypeArena()
    let pkg: ChirArenaPackage

    init() { pkg = ChirArenaPackage(types, name: "decls") }

    func Ty(kind: TypeKind, args!: Array<ChirTypeId> = []): ChirTypeId {
        var row = TypeSlot()
        row.kind = UInt8(TypeKindIndex(kind))
        return types.InternType(row, args)
    }

    func Nominal(name: String, kind: CustomDefKind, fields!: Array<ChirTypeId> = [],
        parent!: ChirTypeId = ARENA_INVALID_ID): (DefId, ChirTypeId) {
        var def = DefSlot()
        def.kind = UInt8(CustomDefKindIndex(kind))
        def.name = types.strings.Intern("_" + name)
        def.sourceName = types.strings.Intern(name)
        def.packageName = types.strings.Intern(pkg.name)
        def.superClass = parent
        let id = types.ReserveDefinition(def)
        pkg.definitions.add(id)
        var ty = TypeSlot()
        let typeKind = match (kind) {
            case CustomDefKind.TYPE_CLASS => TypeKind.TYPE_CLASS
            case CustomDefKind.TYPE_STRUCT => TypeKind.TYPE_STRUCT
            case CustomDefKind.TYPE_ENUM => TypeKind.TYPE_ENUM
            case _ => throw IllegalArgumentException("expected a nominal type")
        }
        ty.kind = UInt8(TypeKindIndex(typeKind))
        ty.defId = id
        def.typeId = types.InternType(ty, [])
        def.members = types.StoreDeclarationIds(Array<UInt32>(fields.size, { i =>
            var field = ArenaMemberSlot()
            field.name = types.strings.Intern(name + i.toString())
            field.typeId = fields[i]
            field.owner = id
            types.AddMember(field)
        }))
        types.SetDefinition(id, def)
        return (id, def.typeId)
    }
    func EnumCase(name: String, exhaustive: Bool, cases: Array<Array<ChirTypeId>>): ChirTypeId {
        let (id, ty) = Nominal(name, CustomDefKind.TYPE_ENUM)
        var def = types.ReadDefinition(id)
        def.isExhaustive = exhaustive
        def.constructors = types.StoreDeclarationIds(Array<UInt32>(cases.size, { i =>
            var ctor = ArenaEnumConstructorSlot()
            ctor.name = types.strings.Intern("case" + i.toString())
            ctor.mangledName = types.strings.Intern(name + i.toString())
            let args = ArrayList<ChirTypeId>(cases[i])
            ctor.payloadTypes = types.StoreDeclarationIds(args.toArray())
            args.add(ty)
            ctor.signature = Ty(TypeKind.TYPE_FUNC, args: args.toArray())
            types.AddEnumConstructor(ctor)
        }))
        types.SetDefinition(id, def)
        return ty
    }

}

@Test
class ArenaCGDeclarationsTest {
    private func Target(): TripleInfo {
        let target = TripleInfo()
        target.arch = ArchType.X86_64
        return target
    }

    private func SyncedModule(arena: ChirArenaPackage): (Package, CGModule) {
        let builder = CHIRBuilder(CHIRContext())
        let cold = builder.CreatePackage(arena.name)
        SyncArenaDeclarationsToColdPackage(arena, cold, builder)
        let options = GlobalOptions()
        options.target = Target()
        let context = TestCodeGenContext(CHIRData(builder.context, cold), options, false, DiagnosticEngine(),
            arenaPackage: Some(arena))
        return (cold, CGModule(SubCHIRPackage(1), context))
    }

    private func Print(ty: LLVMTypeRef): String {
        LLVMConsumeMessage(unsafe { LLVMPrintTypeToString(ty) })
    }

    @TestCase
    func nestedPackedReferenceRecordMatchesSyncedLLVM(): Unit {
        let f = DeclarationFixture()
        let byte = f.Ty(TypeKind.TYPE_UINT8)
        let word = f.Ty(TypeKind.TYPE_INT64)
        let (_, cls) = f.Nominal("Object", CustomDefKind.TYPE_CLASS)
        let refTy = f.Ty(TypeKind.TYPE_REFTYPE, args: [cls])
        let (inner, innerTy) = f.Nominal("Inner", CustomDefKind.TYPE_STRUCT, fields: [byte, word])
        var aligned = f.types.ReadDefinition(inner)
        aligned.hasAlignment = true
        aligned.alignment = 32
        f.types.SetDefinition(inner, aligned)
        let (outer, outerTy) = f.Nominal("Outer", CustomDefKind.TYPE_STRUCT, fields: [byte, innerTy, refTy])
        var packed = f.types.ReadDefinition(outer)
        packed.isPacked = true
        f.types.SetDefinition(outer, packed)
        let target = Target()
        try (ctx = LLVMContextHandle.Create(),
            data = LLVMTargetDataHandle.Create(CGModule.GetDataLayoutString(target)).getOrThrow()) {
            let direct = ArenaCGTypeLayouts(ArenaCGDeclarations(f.pkg), ctx, data, target)
            // Finish the native arm before creating a CHIRContext or a cold package.
            let actual = direct.TryGetLayout(outerTy).getOrThrow()
            let innerLayout = direct.TryGetLayout(innerTy).getOrThrow()
            @Assert(innerLayout.alignment, 32)
            @Assert(data.GetOffsetOfElement(actual.layoutType, 1u32), 1u64)
            let (cold, module) = SyncedModule(f.pkg)
            try {
                for ((name, layout) in [("_Outer", actual), ("_Inner", innerLayout)]) {
                    let decl = cold.TryGetStructDef(name).getOrThrow()
                    let expected = CGType.GetOrCreate(module, decl.GetType().getOrThrow())
                    @Expect(Print(layout.valueType), Print(expected.GetLLVMType()))
                    @Expect(Print(layout.layoutType), Print(expected.GetLayoutType()))
                    @Expect(layout.size, expected.GetSize().getOrThrow())
                    @Expect(layout.alignment, expected.GetAlign().getOrThrow())
                    for (i in 0..unsafe { LLVMCountStructElementTypes(layout.layoutType) }) {
                        @Expect(data.GetOffsetOfElement(layout.layoutType, i),
                            module.GetOffsetOfElement(expected.GetLayoutType(), i))
                    }
                }
            } finally { module.Clear() }
        }
    }

    @TestCase
    func enumStorageMatchesSyncedConstructors(): Unit {
        let f = DeclarationFixture()
        let byte = f.Ty(TypeKind.TYPE_UINT8)
        let word = f.Ty(TypeKind.TYPE_INT64)
        let (_, cls) = f.Nominal("Object", CustomDefKind.TYPE_CLASS)
        let refTy = f.Ty(TypeKind.TYPE_REFTYPE, args: [cls])
        let samples = [
            f.EnumCase("Empty", true, [[]]), f.EnumCase("Tag", true, [[], []]),
            f.EnumCase("MaybeInt", true, [[word], []]), f.EnumCase("MaybeRef", true, [[], [refTy]]),
            f.EnumCase("Values", true, [[byte, word], [word]]), f.EnumCase("Refs", true, [[byte, refTy], []]),
            f.EnumCase("OpenTag", false, [[], []]), f.EnumCase("OpenPayload", false, [[byte]])
        ]
        let view = ArenaCGDeclarations(f.pkg)
        let target = Target()
        try (ctx = LLVMContextHandle.Create(),
            data = LLVMTargetDataHandle.Create(CGModule.GetDataLayoutString(target)).getOrThrow()) {
            let native = ArenaCGTypeLayouts(view, ctx, data, target)
            let layouts = samples.map({ id => native.TryGetLayout(id).getOrThrow() })
            let (cold, module) = SyncedModule(f.pkg)
            try {
                for (i in 0..samples.size) {
                    let def = view.DefinitionOf(samples[i])
                    let restored = cold.TryGetEnumDef(view.Name(def.name)).getOrThrow()
                    let expected = CGType.GetOrCreate(module, restored.GetType().getOrThrow())
                    @Expect(Print(layouts[i].valueType), Print(expected.GetLLVMType()))
                    @Expect(Print(layouts[i].layoutType), Print(expected.GetLayoutType()))
                    @Expect(layouts[i].size, expected.GetSize().getOrThrow())
                    @Expect(layouts[i].alignment, expected.GetAlign().getOrThrow())
                    for (j in 0..def.constructors.len) {
                        let ctor = view.ConstructorAt(def.constructors, j)
                        let info = restored.GetCtors()[Int64(j)]
                        @Expect(view.Name(ctor.mangledName), info.mangledName)
                        @Expect(Int64(ctor.payloadTypes.len), info.payloadTypes.size)
                    }
                }
            } finally { module.Clear() }
        }
    }

    @TestCase
    func superclassOrderAndInterfacesMatchSyncedMetadata(): Unit {
        let f = DeclarationFixture()
        let byte = f.Ty(TypeKind.TYPE_UINT8)
        let (iface, ifaceTy) = f.Nominal("I", CustomDefKind.TYPE_CLASS)
        var irow = f.types.ReadDefinition(iface)
        irow.isInterface = true
        f.types.SetDefinition(iface, irow)
        let (_, base) = f.Nominal("Base", CustomDefKind.TYPE_CLASS, fields: [byte])
        let (_, middle) = f.Nominal("Middle", CustomDefKind.TYPE_CLASS, fields: [byte], parent: base)
        let (leaf, _) = f.Nominal("Leaf", CustomDefKind.TYPE_CLASS, fields: [byte], parent: middle)
        var lrow = f.types.ReadDefinition(leaf)
        lrow.parents = f.types.StoreDeclarationIds([middle, ifaceTy])
        f.types.SetDefinition(leaf, lrow)
        let view = ArenaCGDeclarations(f.pkg)
        let names = ArrayList<String>()
        view.VisitDeclaredFields(leaf, { _, field => names.add(view.Name(field.name)) })
        @Assert(names.toArray(), ["Base0", "Middle0", "Leaf0"])
        @Expect(view.DirectInterfaces(leaf).toArray(), [ifaceTy])
        @Expect(view.VTableSizeOf(iface), 0u16)
        let (cold, module) = SyncedModule(f.pkg)
        try {
            let def = cold.TryGetClassDef("_Leaf").getOrThrow()
            @Expect(names.toArray(), def.GetAllInstanceVars().toArray().map({ field => field.name }))
            @Expect(view.VTableSizeOf(leaf), module.GetCGContext().GetVTableSizeOf(
                (def.GetType().getOrThrow() as ClassType).getOrThrow()))
            @Expect(def.GetImplementedInterfaceTys()[0].GetClassDef().GetSrcCodeIdentifier(),
                view.Name(view.DefinitionOf(ifaceTy).sourceName))
        } finally { module.Clear() }
    }

    @TestCase
    func extendDispatchAndSymbolsMatchSyncedDeclarations(): Unit {
        let f = DeclarationFixture()
        let t = f.types
        let word = f.Ty(TypeKind.TYPE_INT64)
        let (iface, ifaceTy) = f.Nominal("I", CustomDefKind.TYPE_CLASS)
        var irow = t.ReadDefinition(iface)
        irow.isInterface = true
        t.SetDefinition(iface, irow)
        let (_, rec) = f.Nominal("S", CustomDefKind.TYPE_STRUCT)
        var ext = DefSlot()
        ext.name = t.strings.Intern("_Ext")
        ext.packageName = t.strings.Intern(f.pkg.name)
        ext.kind = UInt8(CustomDefKindIndex(CustomDefKind.TYPE_EXTEND))
        ext.extendedType = rec
        ext.parents = t.StoreDeclarationIds([ifaceTy])
        var generic = TypeSlot()
        generic.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
        generic.binderId = t.ReserveBinder()
        generic.nameId = t.strings.Intern("T")
        generic.auxBits = UInt64(generic.nameId)
        let binder = t.InternType(generic, [])
        ext.genericParams = t.StoreDeclarationIds([binder])
        let id = t.ReserveDefinition(ext)
        f.pkg.definitions.add(id)

        var fn = FuncSlot()
        fn.signature = f.Ty(TypeKind.TYPE_FUNC, args: [word, word])
        fn.name = t.strings.Intern("default_impl")
        fn.linkageName = t.strings.Intern("raw_impl")
        fn.packageName = ext.packageName
        fn.owner = id
        fn.linkage = UInt8(LinkageToInt(Linkage.EXTERNAL))
        let fid = t.AddFunction(fn)
        ext.methods = t.StoreDeclarationIds([fid])
        var method = ArenaVirtualMethodSlot()
        method.name = t.strings.Intern("dispatch")
        method.parent = ifaceTy
        method.signature = fn.signature
        method.originalType = fn.signature
        method.returnType = word
        method.implementation = fid
        var table = ArenaVTableSlot()
        table.parent = ifaceTy
        table.methods = t.StoreDeclarationIds([t.AddVirtualMethod(method)])
        ext.vtables = t.StoreDeclarationIds([t.AddVTable(table)])
        t.SetDefinition(id, ext)

        var global = GlobalSlot()
        global.name = t.strings.Intern("storage")
        global.typeId = f.Ty(TypeKind.TYPE_REFTYPE, args: [word])
        global.linkageName = t.strings.Intern("raw_storage")
        global.linkage = UInt8(LinkageToInt(Linkage.INTERNAL))
        global.packageName = ext.packageName
        let gid = t.AddGlobal(global)
        f.pkg.globals.add(gid)
        let view = ArenaCGDeclarations(f.pkg)
        let methods = view.VirtualMethods(id, ifaceTy)
        @Assert(methods.len, 1u32)
        @Expect(view.VirtualMethods(id, rec).len, 0u32)
        let dispatch = view.VirtualMethodAt(methods, 0)
        @Expect(dispatch.implementation, fid)
        @Expect(view.FunctionName(fid, referenceName: t.strings.Intern("local_impl")), "local_impl")
        let (cold, module) = SyncedModule(f.pkg)
        try {
            let extension = cold.TryGetExtendDef(view.Name(ext.name)).getOrThrow()
            let params = extension.GetGenericTypeParams()
            @Assert(params.size, 1)
            @Expect(params[0].GetSrcCodeIdentifier(), view.Name(UInt32(t.ReadType(binder).auxBits)))
            let target = (extension.GetExtendedType().getOrThrow() as StructType).getOrThrow()
            @Expect(target.GetStructDef().GetIdentifier(), view.Name(view.DefinitionOf(ext.extendedType).name))
            let impl = extension.GetMethods()[0]
            @Expect(view.FunctionName(dispatch.implementation), impl.GetIdentifier())
            @Expect(view.Name(fn.linkageName), impl.GetRawMangledName())
            @Expect(Int64(fn.linkage), LinkageToInt(impl.GetLinkage()))
            let restored = cold.TryGetGlobalVar(view.GlobalName(gid)).getOrThrow()
            @Expect(view.Name(global.linkageName), restored.GetRawMangledName())
            @Expect(Int64(global.linkage), LinkageToInt(restored.GetLinkage()))
            let symbols = module.GetCGContext().GetCGPkgContext().arenaSymbols
            let legacy = symbols.VirtualMethods(extension, symbols.TypeAt(ifaceTy))
            @Assert(legacy.len, methods.len)
            @Expect(symbols.VirtualMethod(legacy, 0).implementation, dispatch.implementation)
        } finally { module.Clear() }
    }

    @TestCase
    func nominalAnnotationsAffectLLVMWithIdenticalTypeArena(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let pkg = builder.CreatePackage("sidecar")
        let def = builder.CreateClass(INVALID_LOCATION, "Env", "Env", pkg.GetName(), true, false)
        def.SetType(builder.context.GetClassTy(def, ArrayList<Type>()))
        def.Set<IsAutoEnvClass, Bool>(true)
        let annotated = BuildArenaPhase5BPackage(pkg)
        let plain = ChirArenaPackage(annotated.typeArena, name: pkg.GetName())
        plain.definitions.add(all: annotated.definitions)
        let counts = ArrayList<UInt32>()
        for (arena in [annotated, plain]) {
            let (cold, module) = SyncedModule(arena)
            try {
                let ty = cold.TryGetClassDef(def.GetIdentifier()).getOrThrow().GetType().getOrThrow()
                let layout = CGType.GetOrCreate(module, ty).GetLayoutType()
                counts.add(unsafe { LLVMCountStructElementTypes(layout) })
            } finally { module.Clear() }
        }
        @Expect(counts.toArray(), [2u32, 0u32])
    }
}
