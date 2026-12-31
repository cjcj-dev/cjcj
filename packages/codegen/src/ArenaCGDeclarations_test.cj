package cjcj::codegen

import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::basic.DiagnosticEngine
import cjcj::basic.Linkage as BasicLinkage
import cjcj::basic.LinkageToInt as BasicLinkageIndex
import cjcj::chir.{ARENA_INVALID_ID, ArenaEnumConstructorSlot, ArenaIsProvisionalId, ArenaMemberSlot,
    ArenaPhase5BWirePackage, ArenaVTableSlot, ArenaVirtualMethodSlot, Attribute, AttributeIndex, ChirArenaPackage,
    ChirTypeArena, ChirTypeId, CustomDefKind, CustomDefKindIndex, DefId, DefSlot, FuncId, FuncSlot, GlobalSlot,
    Linkage, LinkageToInt, TypeKind, TypeKindIndex, TypeKindName, TypeSlot}
import cjcj::chir.ser.{ChirArenaDeserializer, ChirArenaSerializer}
import cjcj::option.{ArchType, EnvironmentType, GlobalOptions, OptimizationLevel, OSType, TripleInfo, Vendor}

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
        types.SetDefinition(id, def)
        SetFields(id, fields)
        return (id, def.typeId)
    }

    func Binder(name: String): ChirTypeId {
        var binder = TypeSlot()
        binder.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
        binder.binderId = types.ReserveBinder()
        binder.nameId = types.strings.Intern(name)
        binder.auxBits = UInt64(binder.nameId)
        return types.InternType(binder, [])
    }

    func GenericSource(id: ChirTypeId, params: Array<ChirTypeId>): ChirTypeId {
        let row = types.ReadType(id)
        var def = types.ReadDefinition(row.defId)
        def.typeId = types.InternType(row, params)
        def.genericParams = types.StoreDeclarationIds(params)
        def.attrBits |= 1u64 << UInt64(AttributeIndex(Attribute.GENERIC))
        types.SetDefinition(row.defId, def)
        return def.typeId
    }

    func SetFields(id: DefId, fields: Array<ChirTypeId>): Unit {
        var def = types.ReadDefinition(id)
        let name = types.ReadString(def.sourceName)
        def.members = types.StoreDeclarationIds(Array<UInt32>(fields.size, { i =>
            var field = ArenaMemberSlot()
            field.name = types.strings.Intern(name + i.toString())
            field.typeId = fields[i]
            field.owner = id
            types.AddMember(field)
        }))
        types.SetDefinition(id, def)
    }
    func Foreign(name: String, args: Array<ChirTypeId>): FuncId {
        var sig = TypeSlot()
        sig.kind = UInt8(TypeKindIndex(TypeKind.TYPE_FUNC))
        sig.flags = 2
        var fn = FuncSlot()
        fn.name = types.strings.Intern(name)
        fn.packageName = types.strings.Intern(pkg.name)
        fn.linkage = UInt8(LinkageToInt(Linkage.EXTERNAL))
        fn.signature = types.InternType(sig, args)
        return types.AddFunction(fn)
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

    private func FixtureModule(arena: ChirArenaPackage, target!: TripleInfo = Target(),
        ownedDef!: Option<String> = None): (ArenaCGDeclarations, CGModule) {
        let options = GlobalOptions()
        options.target = target
        let context = TestCodeGenContext(FrozenPackage(arena), options, false, DiagnosticEngine())
        let split = SubCHIRPackage(1)
        let decls = context.arenaDeclarations
        for (def in decls.GetAllCustomTypeDef() where ownedDef.isNone() || ownedDef == Some(def.GetIdentifier())) {
            split.AddCustomDef(def)
        }
        return (decls, CGModule(split, context))
    }

    private func Print(ty: LLVMTypeRef): String {
        LLVMConsumeMessage(unsafe { LLVMPrintTypeToString(ty) })
    }

    private func ValueText(value: LLVMValueRef): String {
        if (value.isNull()) { return "" }
        return LLVMConsumeMessage(unsafe { LLVMPrintValueToString(value) })
    }

    // Compare every emitted auxiliary global as well as the top-level TypeInfo.
    // Module-local metadata node numbering depends on unrelated module flags.
    private func LayoutMetadata(context: LLVMContextHandle, gv: LLVMValueRef): Option<String> {
        let node = LLVMGetGlobalMetadata(context, gv, GC_TYPE_META_NAME) ?? return None
        let layoutTy = LLVMGetLayoutMetadataType(node) ?? return None
        return Some(Print(layoutTy))
    }

    private func CompareGlobals(actual: LLVMModuleHandle, expected: LLVMModuleHandle): Unit {
        var gv = unsafe { LLVMGetFirstGlobal(actual.raw) }
        while (!gv.isNull()) {
            let name = LLVMCStringToString(unsafe { LLVMGetValueName(gv) }).getOrThrow()
            try (symbol = unsafe { LibC.mallocCString(name) }.asResource()) {
                let other = unsafe { LLVMGetNamedGlobal(expected.raw, symbol.value) }
                @Assert(!other.isNull())
                @Expect(Print(unsafe { LLVMGlobalGetValueType(gv) }), Print(unsafe { LLVMGlobalGetValueType(other) }))
                @Expect(ValueText(unsafe { LLVMGetInitializer(gv) }), ValueText(unsafe { LLVMGetInitializer(other) }))
                @Expect(unsafe { LLVMGetLinkage(gv) }, unsafe { LLVMGetLinkage(other) })
                @Expect(LayoutMetadata(actual.context.getOrThrow(), gv), LayoutMetadata(expected.context.getOrThrow(), other))
                @Expect(unsafe { LLVMGetVisibility(gv) }, unsafe { LLVMGetVisibility(other) })
            }
            gv = unsafe { LLVMGetNextGlobal(gv) }
        }
        var other = unsafe { LLVMGetFirstGlobal(expected.raw) }
        while (!other.isNull()) {
            let name = LLVMCStringToString(unsafe { LLVMGetValueName(other) }).getOrThrow()
            try (symbol = unsafe { LibC.mallocCString(name) }.asResource()) {
                @Expect(!unsafe { LLVMGetNamedGlobal(actual.raw, symbol.value) }.isNull(), true)
            }
            other = unsafe { LLVMGetNextGlobal(other) }
        }
    }

    // LLVM serializes only reachable named types. Retain the storage layouts as
    // ordinary declarations, as users of these records would in a complete module.
    private func RetainLayout(mod: LLVMModuleHandle, id: ChirTypeId, layout: LLVMTypeRef): Unit {
        if (!layout.isNull()) { let _ = GetOrInsertLLVMGlobal(mod, "storage." + id.toString(), layout) }
    }

    private func CheckDeepTypeInfoGraph(deferred: Bool): Unit {
        let f = DeclarationFixture()
        let (tailDef, tail) = f.Nominal("Tail", CustomDefKind.TYPE_CLASS)
        let tailRef = f.Ty(TypeKind.TYPE_REFTYPE, args: [tail])
        let chain = ArrayList<ChirTypeId>([tail])
        var next = tailRef
        for (i in 0..767) {
            let (_, node) = f.Nominal("Link" + i.toString(), CustomDefKind.TYPE_CLASS, fields: [next])
            chain.add(node)
            next = f.Ty(TypeKind.TYPE_REFTYPE, args: [node])
        }
        f.SetFields(tailDef, [next, tailRef])
        let root = chain[chain.size - 1]
        let options = GlobalOptions()
        options.target = Target()
        let dataLayout = CGModule.GetDataLayoutString(options.target)
        try (ctx = LLVMContextHandle.Create(), mod = LLVMModuleHandle.Create("deep-typeinfos", ctx),
            data = LLVMTargetDataHandle.Create(dataLayout).getOrThrow()) {
            mod.SetDataLayout(dataLayout)
            let decls = ArenaCGDeclarations(f.pkg)
            let emitter = ArenaCGModuleDeclarations(ArenaCGTypeLayouts(decls, ctx, data, options.target), mod, options)
            // Reference fields exercise the TypeInfo walk independently of record layout recursion.
            if (deferred) {
                let info = emitter.RequestTypeInfo(root)
                @Assert(unsafe { LLVMIsDeclaration(info) }, 1)
                @Assert(emitter.RequestTypeInfo(root).toUIntNative(), info.toUIntNative())
                let worker = spawn { emitter.DrainTypeInfos() }
                worker.get()
            } else {
                let worker = spawn { emitter.GetTypeInfo(root) }
                let _ = worker.get()
            }
            // LLVM preserves global insertion order. For these classes, the name
            // marks the start of the body and the field array follows its only
            // dependency lookup. Recursive definition starts another name first.
            var started = 0
            var fieldsEmitted = 0
            var global = unsafe { LLVMGetFirstGlobal(mod.raw) }
            while (!global.isNull()) {
                let name = LLVMCStringToString(unsafe { LLVMGetValueName(global) }).getOrThrow()
                if (name.endsWith(".name")) {
                    @Assert(started, fieldsEmitted)
                    started++
                } else if (name.endsWith(".fields")) {
                    fieldsEmitted++
                }
                global = unsafe { LLVMGetNextGlobal(global) }
            }
            @Assert(started, chain.size)
            @Assert(fieldsEmitted, chain.size)
            for (id in chain) {
                let name = ArenaCGTypeUse(decls, id).Name() + ".ti"
                try (symbol = unsafe { LibC.mallocCString(name) }.asResource()) {
                    let info = unsafe { LLVMGetNamedGlobal(mod.raw, symbol.value) }
                    @Assert(!info.isNull())
                    @Assert(!unsafe { LLVMGetInitializer(info) }.isNull())
                }
            }
            let verified = VerifyModule(mod)
            if (!verified.ok) { throw IllegalStateException(verified.message) }
            let (_, synced) = FixtureModule(f.pkg)
            try {
                let old = synced.GetCGContext().GetCGPkgContext().arenaDeclarations
                let _ = synced.GetArenaCGType(old.TypeAt(root)).GetTypeInfo()
                synced.GenTypeInfo()
                CompareGlobals(mod, synced.GetLLVMModule().getOrThrow())
            } finally { synced.Clear() }
        }
    }

    @TestCase
    func deepTypeInfoGraphDefinesOnGet(): Unit { CheckDeepTypeInfoGraph(false) }

    @TestCase
    func deepTypeInfoGraphDefinesOnDrain(): Unit { CheckDeepTypeInfoGraph(true) }

    @TestCase
    func lateTypeInfoRequestsOnlyDirtyTheQueueForNewDefinitions(): Unit {
        let f = DeclarationFixture()
        let (_, first) = f.Nominal("First", CustomDefKind.TYPE_CLASS)
        let (_, late) = f.Nominal("Late", CustomDefKind.TYPE_CLASS)
        let (_, module) = FixtureModule(f.pkg)
        try {
            @Expect(!module.HasPendingTypeInfos())
            let emitter = module.GetArenaLLVMDeclarations()
            let _ = emitter.RequestTypeInfo(first)
            module.GenTypeInfo()
            let _ = emitter.RequestTypeInfo(first)
            @Expect(!module.HasPendingTypeInfos())
            let info = emitter.RequestTypeInfo(late)
            @Assert(module.HasPendingTypeInfos())
            module.GenTypeInfo()
            @Expect(!module.HasPendingTypeInfos())
            @Expect(unsafe { LLVMIsDeclaration(info) }, 0)
        } finally { module.Clear() }
    }

    @TestCase
    func dynamicTypeInfosDefineWhileConcreteBoundsDefer(): Unit {
        let f = DeclarationFixture()
        let (_, bound) = f.Nominal("Bound", CustomDefKind.TYPE_CLASS)
        let generic = f.Binder("T")
        f.types.SetTypeAuxiliary(generic, [bound])
        let tuple = f.Ty(TypeKind.TYPE_TUPLE, args: [generic])
        let options = GlobalOptions()
        options.target = Target()
        try (ctx = LLVMContextHandle.Create(), mod = LLVMModuleHandle.Create("dynamic-typeinfos", ctx),
            data = LLVMTargetDataHandle.Create(CGModule.GetDataLayoutString(options.target)).getOrThrow()) {
            let decls = ArenaCGDeclarations(f.pkg)
            let emitter = ArenaCGModuleDeclarations(ArenaCGTypeLayouts(decls, ctx, data, options.target), mod, options)
            let info = emitter.RequestTypeInfo(tuple)
            let initializer = unsafe { LLVMGetInitializer(info) }
            @Assert(!initializer.isNull())
            let args = unsafe { LLVMGetOperand(initializer, 3) }
            let argList = unsafe { LLVMGetInitializer(args) }
            @Assert(!argList.isNull())
            let genericInfo = unsafe { LLVMGetOperand(argList, 0) }
            let genericInitializer = unsafe { LLVMGetInitializer(genericInfo) }
            @Assert(!genericInitializer.isNull())
            let bounds = unsafe { LLVMGetOperand(genericInitializer, 3) }
            let boundList = unsafe { LLVMGetInitializer(bounds) }
            @Assert(!boundList.isNull())
            let boundInfo = unsafe { LLVMGetOperand(boundList, 0) }
            @Assert(unsafe { LLVMIsDeclaration(boundInfo) }, 1)
            emitter.DrainTypeInfos()
            @Assert(!unsafe { LLVMGetInitializer(boundInfo) }.isNull())
        }
    }

    @TestCase
    func enumCtorFieldInfosWaitForExtensionRegistration(): Unit {
        let f = DeclarationFixture()
        let (_, payload) = f.Nominal("Payload", CustomDefKind.TYPE_STRUCT)
        let options = GlobalOptions()
        options.target = Target()
        try (ctx = LLVMContextHandle.Create(), mod = LLVMModuleHandle.Create("ctor-fields", ctx),
            data = LLVMTargetDataHandle.Create(CGModule.GetDataLayoutString(options.target)).getOrThrow()) {
            let layouts = ArenaCGTypeLayouts(ArenaCGDeclarations(f.pkg), ctx, data, options.target)
            let emitter = ArenaCGModuleDeclarations(layouts, mod, options)
            let fields = emitter.TypeInfos.EnumCtorFieldInfos("decls:E:1.ti", [payload])
            let info = unsafe { LLVMGetOperand(LLVMGetInitializer(fields), 0) }
            @Assert(unsafe { LLVMIsDeclaration(info) }, 1)
            let _ = ExtensionTable(mod, ctx)
            emitter.RegisterExtensions(payload, 1, [None])
            emitter.DrainTypeInfos()
            let record = unsafe { LLVMGetInitializer(info) }
            @Assert(!record.isNull())
            let extensions = unsafe { LLVMGetOperand(record, UInt32(TypeInfoLayout.vExtensionDataStartIndex)) }
            @Expect(ValueText(extensions).contains("NonExternalExtensionDefs"))
            let verified = VerifyModule(mod)
            if (!verified.ok) { throw IllegalStateException(verified.message) }
        }
    }

    @TestCase
    func unsizedEnumPayloadsEmitTemplateAndConstructorCallbacks(): Unit {
        let f = DeclarationFixture()
        let param = f.Binder("T")
        let tag = f.Ty(TypeKind.TYPE_BOOLEAN)
        var array = TypeSlot()
        array.kind = UInt8(TypeKindIndex(TypeKind.TYPE_VARRAY))
        array.auxBits = 4
        let varray = f.types.InternType(array, [param])
        let callback = f.types.ReadFunction(f.Foreign("callback", [param, f.Ty(TypeKind.TYPE_UNIT)])).signature
        let tuple = f.Ty(TypeKind.TYPE_TUPLE, args: [callback, varray])
        let options = GlobalOptions()
        options.target = Target()
        try (ctx = LLVMContextHandle.Create(), mod = LLVMModuleHandle.Create("unsized-enum", ctx),
            data = LLVMTargetDataHandle.Create(CGModule.GetDataLayoutString(options.target)).getOrThrow()) {
            let layouts = ArenaCGTypeLayouts(ArenaCGDeclarations(f.pkg), ctx, data, options.target)
            let emitter = ArenaCGModuleDeclarations(layouts, mod, options)
            for ((name, payload, expected, sized) in [("E", varray, "VArray.tt", false),
                ("F", callback, "CFunc.tt", true), ("Pair", tuple, "Tuple.tt", false)]) {
                let ty = f.GenericSource(f.EnumCase(name, true, [[], [payload]]), [param])
                let layout = layouts.TryGetLayout(ty).getOrThrow()
                @Assert(layout.enumKind == CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_NONREF)
                @Expect(layout.unionSize.isSome(), sized)
                @Expect(layout.knownSize.isSome(), sized)
                let ctor = "decls:" + name + ":1.tt"
                let callbacks = emitter.TypeInfos.GenEnumCtorFields(ty, ctor, [tag, payload])
                let tt = emitter.RequestTypeTemplate(ty)
                emitter.DrainTypeInfos()
                let fields = unsafe { LLVMGetOperand(LLVMGetInitializer(tt), 5) }
                for (table in [fields, callbacks]) {
                    let value = unsafe { LLVMGetOperand(LLVMGetInitializer(table), 1) }
                    @Expect(ValueText(value).contains(expected))
                }
            }
            let (_, recordBase) = f.Nominal("CallbackStruct", CustomDefKind.TYPE_STRUCT,
                fields: [f.Ty(TypeKind.TYPE_INT64), callback])
            let recordTy = f.GenericSource(recordBase, [param])
            let recordLayout = layouts.TryGetLayout(recordTy).getOrThrow()
            @Expect(recordLayout.knownSize, Some(16i64))
            @Expect(recordLayout.knownAlignment, Some(8i64))
            let verified = VerifyModule(mod)
            if (!verified.ok) { throw IllegalStateException(verified.message) }
        }
    }

    @TestCase
    func referenceEnumTemplateQueuesArenaObjectInfo(): Unit {
        let f = DeclarationFixture()
        let (id, _) = f.Nominal("Object", CustomDefKind.TYPE_CLASS)
        var def = f.types.ReadDefinition(id)
        def.packageName = f.types.strings.Intern("std.core")
        f.types.SetDefinition(id, def)
        let param = f.Binder("T")
        let array = f.Ty(TypeKind.TYPE_RAWARRAY, args: [param])
        let payload = f.Ty(TypeKind.TYPE_REFTYPE, args: [array])
        let ty = f.GenericSource(f.EnumCase("RefOption", true, [[], [payload]]), [param])
        let ref = f.Ty(TypeKind.TYPE_REFTYPE, args: [ty])
        let options = GlobalOptions()
        options.target = Target()
        try (ctx = LLVMContextHandle.Create(), mod = LLVMModuleHandle.Create("ref-enum", ctx),
            data = LLVMTargetDataHandle.Create(CGModule.GetDataLayoutString(options.target)).getOrThrow()) {
            let layouts = ArenaCGTypeLayouts(ArenaCGDeclarations(f.pkg), ctx, data, options.target)
            let emitter = ArenaCGModuleDeclarations(layouts, mod, options)
            let tt = emitter.RequestTypeTemplate(ref)
            @Expect(emitter.HasPendingTypeInfos())
            @Assert(tt.toUIntNative(), emitter.RequestTypeTemplate(ty).toUIntNative())
            emitter.DrainTypeTemplates()
            let fields = unsafe { LLVMGetInitializer(LLVMGetOperand(LLVMGetInitializer(tt), 5)) }
            @Expect(ValueText(unsafe { LLVMGetOperand(fields, 1) }).contains("std.core:Object.ti"))
            try (symbol = unsafe { LibC.mallocCString("std.core:Object.ti") }.asResource()) {
                let info = unsafe { LLVMGetNamedGlobal(mod.raw, symbol.value) }
                @Assert(!info.isNull())
                @Expect(unsafe { LLVMIsDeclaration(info) }, 1)
                emitter.DrainTypeInfos()
                @Expect(unsafe { LLVMIsDeclaration(info) }, 0)
                @Expect(LayoutMetadata(ctx, info).isSome())
            }
            let verified = VerifyModule(mod)
            if (!verified.ok) { throw IllegalStateException(verified.message) }
        }
    }

    @TestCase
    func optionLikeTemplateSelectsTagFromPayloadBinder(): Unit {
        let f = DeclarationFixture()
        let first = f.Binder("A")
        let payload = f.Binder("B")
        let ty = f.GenericSource(f.EnumCase("Maybe", true, [[], [payload]]), [first, payload])
        let options = GlobalOptions()
        options.target = Target()
        try (ctx = LLVMContextHandle.Create(), mod = LLVMModuleHandle.Create("option-template", ctx),
            data = LLVMTargetDataHandle.Create(CGModule.GetDataLayoutString(options.target)).getOrThrow()) {
            let layouts = ArenaCGTypeLayouts(ArenaCGDeclarations(f.pkg), ctx, data, options.target)
            let emitter = ArenaCGModuleDeclarations(layouts, mod, options)
            let tt = emitter.RequestTypeTemplate(ty)
            @Assert(unsafe { LLVMIsDeclaration(tt) }, 1)
            @Expect(emitter.RequestTypeTemplate(ty).toUIntNative(), tt.toUIntNative())
            emitter.DrainTypeTemplates()
            let initValue = unsafe { LLVMGetInitializer(tt) }
            @Assert(!initValue.isNull())
            let fields = unsafe { LLVMGetInitializer(LLVMGetOperand(initValue, 5)) }
            let tag = ValueText(unsafe { LLVMGetOperand(fields, 0) })
            let value = ValueText(unsafe { LLVMGetOperand(fields, 1) })
            @Expect(tag.contains("llvm.cj.is.reference"))
            @Expect(tag.contains("VArray<Int8,0>.ti"))
            @Expect(tag.contains("Bool.ti"))
            @Expect(tag.contains("i32 1"))
            @Expect(value.contains("i32 1"))
            @Expect(!value.contains("llvm.cj.is.reference"))
            emitter.DrainTypeInfos()
            let verified = VerifyModule(mod)
            if (!verified.ok) { throw IllegalStateException(verified.message) }
        }
    }

    @TestCase
    func genericSuperTemplateSubstitutesInheritedFieldAndNestedArgument(): Unit {
        let f = DeclarationFixture()
        let param = f.Binder("T")
        let (_, base) = f.Nominal("Base", CustomDefKind.TYPE_CLASS, fields: [param])
        let source = f.GenericSource(base, [param])
        let childParam = f.Binder("U")
        let pair = f.Ty(TypeKind.TYPE_TUPLE, args: [childParam, f.Ty(TypeKind.TYPE_INT64)])
        let parent = f.types.InternType(f.types.ReadType(base), [pair])
        let (_, child) = f.Nominal("Child", CustomDefKind.TYPE_CLASS, parent: parent)
        let childSource = f.GenericSource(child, [childParam])
        let options = GlobalOptions()
        options.target = Target()
        try (ctx = LLVMContextHandle.Create(), mod = LLVMModuleHandle.Create("super-template", ctx),
            data = LLVMTargetDataHandle.Create(CGModule.GetDataLayoutString(options.target)).getOrThrow()) {
            let layouts = ArenaCGTypeLayouts(ArenaCGDeclarations(f.pkg), ctx, data, options.target)
            let emitter = ArenaCGModuleDeclarations(layouts, mod, options)
            let tt = emitter.RequestTypeTemplate(childSource)
            emitter.DrainTypeTemplates()
            let initValue = unsafe { LLVMGetInitializer(tt) }
            @Assert(!initValue.isNull())
            let fields = unsafe { LLVMGetInitializer(LLVMGetOperand(initValue, 5)) }
            let inherited = ValueText(unsafe { LLVMGetOperand(fields, 0) })
            let parentFn = ValueText(unsafe { LLVMGetOperand(initValue, 6) })
            @Expect(inherited.contains("Tuple.tt"))
            @Expect(parentFn.contains("superTiFn"))
            @Expect(parentFn.contains("llvm.cj.get.type.info"))
            @Expect(parentFn.contains("Tuple.tt"))
            @Expect(parentFn.contains("decls:Base.tt"))
            @Expect(parentFn.contains("Int64.ti"))
            @Expect(unsafe { LLVMIsDeclaration(emitter.RequestTypeTemplate(source)) }, 0)
            @Expect(unsafe { LLVMIsDeclaration(emitter.RequestTypeTemplate(pair)) }, 1)
            emitter.DrainTypeInfos()
            let verified = VerifyModule(mod)
            if (!verified.ok) { throw IllegalStateException(verified.message) }
        }
    }

    @TestCase
    func mutuallyRecursiveEnumAndRecordResolveInEitherOrder(): Unit {
        for (treeFirst in [true, false]) {
            let f = DeclarationFixture()
            let (pairDef, pair) = f.Nominal("Pair", CustomDefKind.TYPE_STRUCT)
            let tree = f.EnumCase("Tree", true, [[], [pair]])
            f.SetFields(pairDef, [tree, tree])
            let (_, module) = FixtureModule(f.pkg)
            try {
                let _ = module.ResolveType(if (treeFirst) { tree } else { pair })
                let node = module.ResolveType(tree)
                @Expect(node.GetEnumKind() == CGEnumTypeKind.EXHAUSTIVE_OTHER)
                @Expect(node.GetUnionSize().isNone())
                @Expect(Print(node.GetLLVMType()), "ptr addrspace(1)")
                let record = module.ResolveType(pair)
                @Expect(record.GetSize(), Some(16i64))
                @Expect(Print(record.GetLLVMType()).endsWith("{ ptr addrspace(1), ptr addrspace(1) }"))
            } finally { module.Clear() }
        }
    }

    @TestCase
    func pointerToActiveEnumKeepsInlinePayload(): Unit {
        let f = DeclarationFixture()
        let (linkDef, link) = f.Nominal("Link", CustomDefKind.TYPE_STRUCT)
        let chain = f.EnumCase("Chain", true, [[], [link]])
        f.SetFields(linkDef, [f.Ty(TypeKind.TYPE_CPOINTER, args: [chain])])
        let (_, module) = FixtureModule(f.pkg)
        try {
            let node = module.ResolveType(chain)
            @Expect(node.IsOptionLikeNonRef())
            @Expect(node.GetUnionSize(), Some(8i64))
            @Expect(node.GetSize(), Some(16i64))
        } finally { module.Clear() }
    }

    @TestCase
    func provisionalGenericBindsUpperBoundBodyType(): Unit {
        let builder = CGFixture("bounds")
        let pkg = builder.pkg
        let def = builder.CreateClassDef(pkg.name, "Bound")
        let base = builder.GetClassTy(def, ArrayList<ArenaTypeRef>())
        def.SetType(base)
        pkg.definitions.add(def.id)
        let baseId = base.id
        let context = TestCodeGenContext(pkg, GlobalOptions(), false, DiagnosticEngine())
        let module = CGModule(SubCHIRPackage(1), context)
        try {
            let pool = module.GetCGContext().declarations.interner
            let bound = pool.GetRefTy(baseId)
            let id = pool.InternGenericType("T", "T")
            pool.SetGenericBounds(id, [bound])
            @Assert(ArenaIsProvisionalId(id))
            let boundId = module.GetArenaTypeLayouts().declarations.Bound(id, 0)
            @Assert(ArenaIsProvisionalId(boundId))
            @Expect(module.BodyType(boundId).id == bound)
        } finally { module.Clear() }
    }

    @TestCase
    func thisReferenceAndDynamicCFunctionHavePointerStorage(): Unit {
        let f = DeclarationFixture()
        let selfTy = f.Ty(TypeKind.TYPE_THIS)
        let ref = f.Ty(TypeKind.TYPE_REFTYPE, args: [selfTy])
        let callback = f.types.ReadFunction(f.Foreign("callback", [selfTy])).signature
        try (ctx = LLVMContextHandle.Create(),
            data = LLVMTargetDataHandle.Create(CGModule.GetDataLayoutString(Target())).getOrThrow()) {
            let layouts = ArenaCGTypeLayouts(ArenaCGDeclarations(f.pkg), ctx, data, Target())
            @Expect(Print(layouts.TryGetLayout(ref).getOrThrow().valueType), "ptr")
            @Expect(Print(layouts.TryGetLayout(callback).getOrThrow().valueType), "ptr")
        }
    }

    @TestCase
    func sizeLevelsMarkDefinedFunctionsOnly(): Unit {
        let f = DeclarationFixture()
        let word = f.Ty(TypeKind.TYPE_INT64)
        let signature = f.Ty(TypeKind.TYPE_FUNC, args: [word, word])
        let ids = [true, false].map({ defined =>
            var fn = FuncSlot()
            fn.name = f.types.strings.Intern(if (defined) { "@user" } else { "@external" })
            fn.packageName = f.types.strings.Intern(f.pkg.name)
            fn.linkage = UInt8(LinkageToInt(Linkage.EXTERNAL))
            fn.signature = signature
            fn.defined = defined
            f.types.AddFunction(fn)
        })
        for ((level, optsize, minsize) in [(OptimizationLevel.O0, false, false), (OptimizationLevel.O1, false, false),
            (OptimizationLevel.O2, false, false), (OptimizationLevel.O3, false, false),
            (OptimizationLevel.Os, true, false), (OptimizationLevel.Oz, true, true)]) {
            let options = GlobalOptions()
            options.target = Target()
            options.optimizationLevel = level
            try (ctx = LLVMContextHandle.Create(), mod = LLVMModuleHandle.Create("size", ctx),
                data = LLVMTargetDataHandle.Create(CGModule.GetDataLayoutString(options.target)).getOrThrow()) {
                let layouts = ArenaCGTypeLayouts(ArenaCGDeclarations(f.pkg), ctx, data, options.target)
                let emitter = ArenaCGModuleDeclarations(layouts, mod, options)
                let user = emitter.TryDeclareFunction(ids[0]).getOrThrow()
                @Expect(HasAttributeAtIndex(user, UInt32.Max, "optsize"), optsize)
                @Expect(HasAttributeAtIndex(user, UInt32.Max, "minsize"), minsize)
                @Expect(HasAttributeAtIndex(user, UInt32.Max, "nooutline"), minsize)
                let external = emitter.TryDeclareFunction(ids[1]).getOrThrow()
                @Expect(!HasAttributeAtIndex(external, UInt32.Max, "optsize"))
                @Expect(!HasAttributeAtIndex(external, UInt32.Max, "minsize"))
                @Expect(!HasAttributeAtIndex(external, UInt32.Max, "nooutline"))
            }
        }
    }

    @TestCase
    func recursiveRecordCallbackMatchesSyncedLLVM(): Unit {
        let f = DeclarationFixture()
        let (id, record) = f.Nominal("Callback", CustomDefKind.TYPE_STRUCT)
        var cFunc = TypeSlot()
        cFunc.kind = UInt8(TypeKindIndex(TypeKind.TYPE_FUNC))
        cFunc.flags = 2
        let fnTy = f.types.InternType(cFunc, [record, f.Ty(TypeKind.TYPE_INT64)])
        var field = ArenaMemberSlot()
        field.typeId = fnTy
        field.owner = id
        field.name = f.types.strings.Intern("callback")
        var def = f.types.ReadDefinition(id)
        let callbackMember = f.types.AddMember(field)
        var array = TypeSlot()
        array.kind = UInt8(TypeKindIndex(TypeKind.TYPE_VARRAY))
        array.auxBits = 5
        field.name = f.types.strings.Intern("payload")
        field.typeId = f.types.InternType(array, [f.Ty(TypeKind.TYPE_INT64)])
        def.members = f.types.StoreDeclarationIds([callbackMember, f.types.AddMember(field)])
        f.types.SetDefinition(id, def)
        let target = Target()
        try (ctx = LLVMContextHandle.Create(), data = LLVMTargetDataHandle.Create(CGModule.GetDataLayoutString(target)).getOrThrow()) {
            let layouts = ArenaCGTypeLayouts(ArenaCGDeclarations(f.pkg), ctx, data, target)
            let body = layouts.TryGetLayout(record).getOrThrow()
            let callback = layouts.TryGetLayout(fnTy).getOrThrow()
            @Expect(callback.incompleteCFunc, false)
            @Expect(!callback.layoutType.isNull())
            let (_, module) = FixtureModule(f.pkg)
            try {
                let old = module.GetCGContext().GetCGPkgContext().arenaDeclarations
                let expected = module.GetArenaCGType(old.TypeAt(record))
                @Expect(Print(body.layoutType), Print(expected.GetLayoutType()))
                @Expect(Print(callback.valueType), Print(module.GetArenaCGType(old.TypeAt(fnTy)).GetLLVMType()))
            } finally { module.Clear() }
        }
    }

    @TestCase
    func crossTargetTripleUsesRequestedArchitectureAndEnvironment(): Unit {
        let target = TripleInfo()
        target.vendor = Vendor.UNKNOWN
        target.os = OSType.LINUX
        target.arch = ArchType.AARCH64
        target.env = EnvironmentType.GNU
        @Expect(CGModule.GetTargetTripleString(target).startsWith("aarch64-"))
        target.env = EnvironmentType.ANDROID
        target.apiLevel = "29"
        @Expect(CGModule.GetTargetTripleString(target), "aarch64-linux-android29")
        target.arch = ArchType.ARM32
        @Expect(CGModule.GetTargetTripleString(target), "armv7a-linux-androideabi29")
        target.arch = ArchType.X86_64
        target.os = OSType.WINDOWS
        target.env = EnvironmentType.GNU
        target.vendor = Vendor.PC
        @Expect(CGModule.GetTargetTripleString(target), "x86_64-w64-mingw32")
    }

    @TestCase
    func narrowCRecordCoercionDependsOnTargetAndDirection(): Unit {
        let f = DeclarationFixture()
        let byte = f.Ty(TypeKind.TYPE_INT8)
        let (_, record) = f.Nominal("ByteRecord", CustomDefKind.TYPE_STRUCT, fields: [byte])
        let id = f.Foreign("@roundTrip", [record, record])
        for ((arch, os, expected) in [
            (ArchType.X86_64, OSType.LINUX, "i8 (i8)"),
            (ArchType.X86_64, OSType.WINDOWS, "i8 (i8)"),
            (ArchType.AARCH64, OSType.LINUX, "i64 (i64)"),
            (ArchType.AARCH64, OSType.DARWIN, "i8 (i64)"),
            (ArchType.ARM64, OSType.IOS, "i8 (i64)"),
            (ArchType.ARM32, OSType.LINUX, "i32 ([1 x i32])"),
            (ArchType.WASM32, OSType.WASI, "i8 (i8)")]) {
            let target = TripleInfo()
            target.arch = arch
            target.os = os
            let (decls, module) = FixtureModule(f.pkg, target: target)
            try {
                let ty = decls.FindFunction("@roundTrip").GetFuncType().getOrThrow()
                let signature = ty.id
                @Expect(Print(module.GetCSignature(signature).getOrThrow().LLVMType()), expected)
                @Expect(module.GetCABI(signature).GetLoweredParamCount(0), 1i64)
                let fn = module.GetArenaLLVMDeclarations().TryDeclareFunction(id).getOrThrow()
                @Expect(Print(unsafe { LLVMGlobalGetValueType(fn) }), expected)
            } finally { module.Clear() }
        }
    }

    @TestCase
    func overAlignedCRecordParameterKeepsAppleAndSysVTargetABI(): Unit {
        let f = DeclarationFixture()
        let unit = f.Ty(TypeKind.TYPE_UNIT)
        let int32 = f.Ty(TypeKind.TYPE_INT32)
        let int64 = f.Ty(TypeKind.TYPE_INT64)
        let makeAligned = { name: String, align: Int64 =>
            let (def, record) = f.Nominal(name, CustomDefKind.TYPE_STRUCT, fields: [int32, int32])
            var row = f.types.ReadDefinition(def)
            row.isCStruct = true
            row.hasAlignment = true
            row.alignment = align
            f.types.SetDefinition(def, row)
            record
        }
        let aligned16 = makeAligned("Aligned16", 16)
        let aligned32 = makeAligned("Aligned32", 32)
        let aligned64 = makeAligned("Aligned64", 64)
        let (outerDef, outer16) = f.Nominal("Outer16", CustomDefKind.TYPE_STRUCT, fields: [aligned16])
        var outerRow = f.types.ReadDefinition(outerDef)
        outerRow.isCStruct = true
        f.types.SetDefinition(outerDef, outerRow)

        let reg16 = f.Foreign("@reg16", [int32, aligned16, unit])
        let spill16 = f.Foreign("@spill16", [int64, int64, int64, int64, int64, int64, int64, int64, int32, aligned16, unit])
        let ret16 = f.Foreign("@ret16", [aligned16, aligned16])
        let regOuter16 = f.Foreign("@regOuter16", [int32, outer16, unit])
        let reg32 = f.Foreign("@reg32", [int32, aligned32, unit])
        let spill32 = f.Foreign("@spill32", [int64, int64, int64, int64, int64, int64, int64, int64, int32, aligned32, unit])
        let ret32 = f.Foreign("@ret32", [aligned32, aligned32])
        let reg64 = f.Foreign("@reg64", [int32, aligned64, unit])
        let spill64 = f.Foreign("@spill64", [int64, int64, int64, int64, int64, int64, int64, int64, int32, aligned64, unit])
        let ret64 = f.Foreign("@ret64", [aligned64, aligned64])

        // Clang passes 16-byte @C[align: 16] records as i128 on DarwinPCS (forcing 16-byte stack slot alignment
        // when spilled), as [2 x i64] parameters (i128 return) on AAPCS64, and in GPRs (i64) or spilled
        // `byval(...) align 16` on x86_64 SysV (including x86_64-apple-darwin). >16-byte @C[align: 32/64]
        // records use `byval(...) align 32/64` on x86_64 SysV and pointer-to-aligned-copy on AArch64/Win64.
        for ((arch, os, expectedReg16, expectedSpill16, expectedRet16, expectedOuter16, sysVByVal) in [
            (ArchType.AARCH64, OSType.DARWIN, "void (i32, i128)",
                "void (i64, i64, i64, i64, i64, i64, i64, i64, i32, i128)", "i128 (i128)", "void (i32, i128)", false),
            (ArchType.ARM64, OSType.IOS, "void (i32, i128)",
                "void (i64, i64, i64, i64, i64, i64, i64, i64, i32, i128)", "i128 (i128)", "void (i32, i128)", false),
            (ArchType.AARCH64, OSType.LINUX, "void (i32, [2 x i64])",
                "void (i64, i64, i64, i64, i64, i64, i64, i64, i32, [2 x i64])", "i128 ([2 x i64])",
                "void (i32, i128)", false),
            (ArchType.X86_64, OSType.DARWIN, "void (i32, i64)",
                "void (i64, i64, i64, i64, i64, i64, i64, i64, i32, ptr)", "i64 (i64)", "void (i32, i64)", true),
            (ArchType.X86_64, OSType.LINUX, "void (i32, i64)",
                "void (i64, i64, i64, i64, i64, i64, i64, i64, i32, ptr)", "i64 (i64)", "void (i32, i64)", true)]) {
            let target = TripleInfo()
            target.arch = arch
            target.os = os
            let (_, module) = FixtureModule(f.pkg, target: target)
            try {
                let decls = module.GetArenaLLVMDeclarations()
                let fnReg16 = decls.TryDeclareFunction(reg16).getOrThrow()
                let fnSpill16 = decls.TryDeclareFunction(spill16).getOrThrow()
                let fnRet16 = decls.TryDeclareFunction(ret16).getOrThrow()
                let fnOuter16 = decls.TryDeclareFunction(regOuter16).getOrThrow()
                @Expect(Print(unsafe { LLVMGlobalGetValueType(fnReg16) }), expectedReg16)
                @Expect(Print(unsafe { LLVMGlobalGetValueType(fnSpill16) }), expectedSpill16)
                @Expect(Print(unsafe { LLVMGlobalGetValueType(fnRet16) }), expectedRet16)
                @Expect(Print(unsafe { LLVMGlobalGetValueType(fnOuter16) }), expectedOuter16)
                @Expect(HasAttributeAtIndex(fnSpill16, 10u32, "byval"), sysVByVal)
                if (sysVByVal) {
                    let align16Attr = GetAttributeAtIndex(fnSpill16, 10u32, "align")
                    @Expect(unsafe { LLVMGetEnumAttributeValue(align16Attr) }, 16u64)
                }

                for ((regId, spillId, retId, expectedAlign) in [
                    (reg32, spill32, ret32, 32u64),
                    (reg64, spill64, ret64, 64u64)]) {
                    let fnReg = decls.TryDeclareFunction(regId).getOrThrow()
                    let fnSpill = decls.TryDeclareFunction(spillId).getOrThrow()
                    let fnRet = decls.TryDeclareFunction(retId).getOrThrow()
                    @Expect(Print(unsafe { LLVMGlobalGetValueType(fnReg) }), "void (i32, ptr)")
                    @Expect(Print(unsafe { LLVMGlobalGetValueType(fnSpill) }),
                        "void (i64, i64, i64, i64, i64, i64, i64, i64, i32, ptr)")
                    @Expect(Print(unsafe { LLVMGlobalGetValueType(fnRet) }), "void (ptr, ptr)")
                    @Expect(HasAttributeAtIndex(fnRet, 1u32, "sret"))
                    let sretAlign = GetAttributeAtIndex(fnRet, 1u32, "align")
                    @Expect(unsafe { LLVMGetEnumAttributeValue(sretAlign) }, expectedAlign)
                    @Expect(HasAttributeAtIndex(fnReg, 2u32, "byval"), sysVByVal)
                    @Expect(HasAttributeAtIndex(fnSpill, 10u32, "byval"), sysVByVal)
                    if (sysVByVal) {
                        @Expect(unsafe { LLVMGetEnumAttributeValue(GetAttributeAtIndex(fnReg, 2u32, "align")) },
                            expectedAlign)
                        @Expect(unsafe { LLVMGetEnumAttributeValue(GetAttributeAtIndex(fnSpill, 10u32, "align")) },
                            expectedAlign)
                    }
                }
            } finally { module.Clear() }
        }
    }

    @TestCase
    func sysVClassifiesRepeatedRecordsByParameterPosition(): Unit {
        let f = DeclarationFixture()
        let word = f.Ty(TypeKind.TYPE_UINT64)
        let (_, pair) = f.Nominal("Pair", CustomDefKind.TYPE_STRUCT, fields: [word, word])
        let id = f.Foreign("@repeated", [pair, word, word, word, pair, word])
        let (decls, module) = FixtureModule(f.pkg)
        try {
            let ty = decls.FindFunction("@repeated").GetFuncType().getOrThrow()
            let abi = module.GetCABI(ty.id)
            @Expect(abi.GetLoweredParamCount(0), 2i64)
            @Expect(abi.NeedProcessParam(0))
            @Expect(abi.GetLoweredParamCount(4), 1i64)
            @Expect(abi.IsIndirectParam(4))
            @Expect(!abi.NeedProcessParam(4))
            let fn = module.GetArenaLLVMDeclarations().TryDeclareFunction(id).getOrThrow()
            @Expect(HasAttributeAtIndex(fn, 6u32, "byval"))
        } finally { module.Clear() }
    }

    @TestCase
    func cFunctionSignaturesMatchTargetABI(): Unit {
        let f = DeclarationFixture()
        let word = f.Ty(TypeKind.TYPE_UINT64)
        let flag = f.Ty(TypeKind.TYPE_BOOLEAN)
        let floatTy = f.Ty(TypeKind.TYPE_FLOAT32)
        let (_, sse) = f.Nominal("TwoFloats", CustomDefKind.TYPE_STRUCT, fields: [floatTy, floatTy])
        let (_, mixed) = f.Nominal("Mixed", CustomDefKind.TYPE_STRUCT, fields: [word, floatTy])
        let (_, memory) = f.Nominal("Large", CustomDefKind.TYPE_STRUCT, fields: [word, word, word])
        let ids = ArrayList<FuncId>()
        for (args in [[flag, flag], [word, sse, sse], [mixed, mixed], [memory, memory], [word, word, word, word, word, word, mixed, mixed]]) {
            ids.add(f.Foreign("@foreign" + ids.size.toString(), args))
        }
        for ((arch, os) in [(ArchType.X86_64, OSType.LINUX), (ArchType.AARCH64, OSType.LINUX),
            (ArchType.AARCH64, OSType.DARWIN), (ArchType.ARM32, OSType.LINUX),
            (ArchType.X86_64, OSType.WINDOWS), (ArchType.WASM32, OSType.WASI)]) {
            let options = GlobalOptions()
            options.target.arch = arch
            options.target.os = os
            try (ctx = LLVMContextHandle.Create(), mod = LLVMModuleHandle.Create("c_abi", ctx),
                data = LLVMTargetDataHandle.Create(CGModule.GetDataLayoutString(options.target)).getOrThrow()) {
                let layouts = ArenaCGTypeLayouts(ArenaCGDeclarations(f.pkg), ctx, data, options.target)
                let emitter = ArenaCGModuleDeclarations(layouts, mod, options)
                let printed = ids.toArray().map({ id => ValueText(emitter.TryDeclareFunction(id).getOrThrow()) })
                let (decls, module) = FixtureModule(f.pkg, target: options.target)
                try {
                    for (i in 0..ids.size) {
                        let actual = decls.FindFunction("@foreign" + i.toString())
                        @Expect(printed[i], ValueText(module.GetOrInsertCGFunction(actual).GetRawFunction()))
                    }
                } finally { module.Clear() }
            }
        }
    }

    @TestCase
    func wasmSmallScalarsAndStructsMatchSyncedABI(): Unit {
        let f = DeclarationFixture()
        let byte = f.Ty(TypeKind.TYPE_INT8)
        let (_, single) = f.Nominal("Single", CustomDefKind.TYPE_STRUCT, fields: [byte])
        let (_, pair) = f.Nominal("Pair", CustomDefKind.TYPE_STRUCT, fields: [byte, byte])
        let options = GlobalOptions()
        options.target.arch = ArchType.WASM32
        options.target.os = OSType.WASI
        let kinds = [TypeKind.TYPE_INT8, TypeKind.TYPE_UINT8, TypeKind.TYPE_INT16, TypeKind.TYPE_UINT16]
        let ids = kinds.map({ kind =>
            let scalar = f.Ty(kind)
            f.Foreign("@narrow" + TypeKindName(kind), [single, pair, scalar, scalar])
        })
        let aggregate = f.Foreign("@aggregate", [byte, single, pair, pair])
        let singleton = f.Foreign("@singleton", [single, single])
        try (ctx = LLVMContextHandle.Create(), mod = LLVMModuleHandle.Create("narrow", ctx),
            data = LLVMTargetDataHandle.Create(CGModule.GetDataLayoutString(options.target)).getOrThrow()) {
            let emitter = ArenaCGModuleDeclarations(ArenaCGTypeLayouts(ArenaCGDeclarations(f.pkg), ctx, data, options.target), mod, options)
            let narrow = ids.map({ id => emitter.TryDeclareFunction(id).getOrThrow() })
            let indirect = emitter.TryDeclareFunction(aggregate).getOrThrow()
            let direct = emitter.TryDeclareFunction(singleton).getOrThrow()
            let (decls, module) = FixtureModule(f.pkg, target: options.target)
            try {
                for (i in 0..ids.size) {
                    let fn = narrow[i]
                    let expected = decls.FindFunction("@narrow" + TypeKindName(kinds[i]))
                    @Expect(ValueText(fn), ValueText(module.GetOrInsertCGFunction(expected).GetRawFunction()))
                    @Assert(unsafe { LLVMCountParams(fn) }, 3u32)
                    @Expect(Print(unsafe { LLVMTypeOf(LLVMGetParam(fn, 0)) }), "i8")
                    @Expect(HasAttributeAtIndex(fn, 2u32, "byval"))
                    for (attr in ["signext", "zeroext"]) {
                        let signed = kinds[i] == TypeKind.TYPE_INT8 || kinds[i] == TypeKind.TYPE_INT16
                        let extended = attr == (if (signed) { "signext" } else { "zeroext" })
                        @Expect(HasAttributeAtIndex(fn, 0u32, attr), extended)
                        @Expect(HasAttributeAtIndex(fn, 1u32, attr), false)
                        @Expect(HasAttributeAtIndex(fn, 3u32, attr), extended)
                    }
                }
                let expected = decls.FindFunction("@aggregate")
                @Expect(ValueText(indirect), ValueText(module.GetOrInsertCGFunction(expected).GetRawFunction()))
                @Expect(HasAttributeAtIndex(indirect, 1u32, "sret"))
                @Expect(HasAttributeAtIndex(indirect, 2u32, "signext"))
                @Expect(HasAttributeAtIndex(indirect, 4u32, "byval"))
                let singleFn = decls.FindFunction("@singleton")
                @Expect(ValueText(direct), ValueText(module.GetOrInsertCGFunction(singleFn).GetRawFunction()))
                @Expect(Print(unsafe { LLVMGetReturnType(LLVMGlobalGetValueType(direct)) }), "i8")
                @Expect(!HasAttributeAtIndex(direct, 0u32, "signext"))
                @Expect(!HasAttributeAtIndex(direct, 0u32, "zeroext"))
            } finally { module.Clear() }
        }
    }

    private func CheckIndirectReturn(arch: ArchType, os: OSType, fixedSize: Bool): Unit {
        let builder = CGFixture("indirect")
        let pkg = builder.pkg
        let word = builder.GetInt64Ty()
        let result: ArenaTypeRef = if (fixedSize) {
            let record = builder.CreateStructDef(pkg.name, "Record")
            pkg.definitions.add(record.id)
            record.AddField("value", word)
            let ty = builder.GetStructTy(record, ArrayList<ArenaTypeRef>())
            record.SetType(ty)
            ty
        } else {
            builder.GetTupleTy(ArrayList<ArenaTypeRef>([word, builder.GetGenericTy("T")]))
        }
        let producer = builder.CreateFunction(builder.GetFuncTy(ArrayList<ArenaTypeRef>(), result), "produce", packageName: pkg.name)
        let options = GlobalOptions()
        options.target.arch = arch
        options.target.os = os
        let context = TestCodeGenContext(pkg, options, false, DiagnosticEngine())
        let module = CGModule(SubCHIRPackage(1), context)
        try {
            let id = producer.id
            let fn = module.GetArenaLLVMDeclarations().TryDeclareFunction(id).getOrThrow()
            @Expect(HasAttributeAtIndex(fn, 1u32, "noalias"))
            let storage = GetTypeAttributeValueAtIndex(fn, 1u32, "sret")
            if (fixedSize) {
                @Expect(storage.getOrThrow().toUIntNative(), module.GetArenaCGType(result).GetLLVMType().toUIntNative())
            } else if (arch == ArchType.WASM32) {
                @Expect(storage.isNone())
            } else {
                @Expect(unsafe { LLVMTypeIsSized(storage.getOrThrow()) } == 0)
                @Expect(!HasAttributeAtIndex(fn, 1u32, "dereferenceable"))
            }
            let bound = module.GetOrInsertCGFunction(producer)
            @Expect(bound.GetRawFunction().toUIntNative(), fn.toUIntNative())
            @Expect(bound.signature.HasSRet())
        } finally { module.Clear() }
    }

    @TestCase
    func wasmUnsizedReturnOmitsSRet(): Unit { CheckIndirectReturn(ArchType.WASM32, OSType.WASI, false) }

    @TestCase
    func nativeUnsizedReturnKeepsOpaqueSRet(): Unit {
        for (os in [OSType.LINUX, OSType.DARWIN]) {
            CheckIndirectReturn(ArchType.X86_64, os, false)
            CheckIndirectReturn(ArchType.AARCH64, os, false)
        }
        CheckIndirectReturn(ArchType.X86_64, OSType.WINDOWS, false)
    }

    @TestCase
    func wasmFixedStructReturnKeepsTypedSRet(): Unit { CheckIndirectReturn(ArchType.WASM32, OSType.WASI, true) }

    @TestCase
    func functionAttributesMatchSyncedDeclarations(): Unit {
        let builder = CGFixture("attributes")
        let pkg = builder.pkg
        let signature = builder.GetFuncTy(ArrayList<ArenaTypeRef>(), builder.GetInt32Ty(), isCFunc: true)
        let fast = builder.CreateFunction(signature, "fast", packageName: pkg.name)
        fast.EnableAttr(Attribute.FAST_NATIVE)
        fast.EnableAttr(Attribute.FOREIGN)
        let foreignFn = builder.CreateFunction(signature, "external", packageName: pkg.name)
        foreignFn.EnableAttr(Attribute.FOREIGN)
        foreignFn.EnableAttr(Attribute.DOES_NOT_THROW)
        let leaf = builder.CreateFunction(signature, "leaf", packageName: pkg.name)
        leaf.EnableAttr(Attribute.NO_STACK_GROW)
        let managedFast = builder.CreateFunction(signature, "managedFast", packageName: pkg.name)
        managedFast.EnableAttr(Attribute.FAST_NATIVE)
        let options = GlobalOptions()
        options.target = Target()
        try (ctx = LLVMContextHandle.Create(), mod = LLVMModuleHandle.Create("attributes", ctx),
            data = LLVMTargetDataHandle.Create(CGModule.GetDataLayoutString(options.target)).getOrThrow()) {
            let emitter = ArenaCGModuleDeclarations(ArenaCGTypeLayouts(ArenaCGDeclarations(pkg), ctx, data, options.target), mod, options)
            let (decls, module) = FixtureModule(pkg)
            try {
                // Only a foreign FAST_NATIVE callee is a GC leaf; NO_STACK_GROW and a
                // managed FAST_NATIVE body must not hide safepoints from their callers.
                for ((original, leafAttr, cj2c, nounwind) in [(fast, FAST_NATIVE_ATTR, false, false),
                    (foreignFn, "", true, true), (leaf, NO_STACK_GROW_ATTR, false, false),
                    (managedFast, "", false, false)]) {
                    let id = original.id
                    let fn = emitter.TryDeclareFunction(id).getOrThrow()
                    let synced = decls.FindFunction(original.GetIdentifier())
                    let oracle = module.GetOrInsertCGFunction(synced).GetRawFunction()
                    for ((attr, enabled) in [(FAST_NATIVE_ATTR, leafAttr == FAST_NATIVE_ATTR),
                        (NO_STACK_GROW_ATTR, leafAttr == NO_STACK_GROW_ATTR), (CJ2C_ATTR, cj2c), ("nounwind", nounwind)]) {
                        @Expect(HasAttributeAtIndex(oracle, UInt32.Max, attr), enabled)
                        @Expect(HasAttributeAtIndex(fn, UInt32.Max, attr), enabled)
                    }
                }
            } finally { module.Clear() }
        }
    }

    private func ExtensionTable(mod: LLVMModuleHandle, ctx: LLVMContextHandle): LLVMValueRef {
        let element = ArenaCGType.GetOrCreateExtensionDefPtrType(ctx)
        return GetOrInsertLLVMGlobal(mod, "NonExternalExtensionDefs", unsafe { LLVMArrayType(element, 3) })
    }

    @TestCase
    func receiverWrappersKeepOtherPayloadBasePairs(): Unit {
        let f = DeclarationFixture()
        let word = f.Ty(TypeKind.TYPE_INT64)
        let (owner, record) = f.Nominal("Record", CustomDefKind.TYPE_STRUCT, fields: [word])
        let ref = f.Ty(TypeKind.TYPE_REFTYPE, args: [record])
        var row = FuncSlot()
        row.owner = owner
        row.signature = f.Ty(TypeKind.TYPE_FUNC, args: [ref, ref, record])
        let id = f.types.AddFunction(row)
        let options = GlobalOptions()
        options.target = Target()
        try (ctx = LLVMContextHandle.Create(), mod = LLVMModuleHandle.Create("receiver", ctx),
            data = LLVMTargetDataHandle.Create(CGModule.GetDataLayoutString(options.target)).getOrThrow()) {
            let emitter = ArenaCGModuleDeclarations(ArenaCGTypeLayouts(ArenaCGDeclarations(f.pkg), ctx, data, options.target), mod, options)
            let body = emitter.BuildCallSignature(row.signature, declId: id)
            @Expect(body.HasSRet())
            @Expect(body.GetReceiverIndex(), 1i64)
            @Expect(body.ReceiverHasBasePtr())
            @Expect(body.GetRealArgIndices()[1], 3i64)
            @Expect(body.GetOuterTypeInfoIndex(), Some(5i64))
            for (wrapper in [emitter.BuildCallSignature(row.signature, declId: id, forWrapper: true),
                emitter.BuildCallSignature(row.signature, declId: id, forWithTIWrapper: true), body.ReceiverWrapper()]) {
                @Expect(wrapper.IsReceiverWrapper())
                @Expect(!wrapper.ReceiverHasBasePtr())
                @Expect(wrapper.GetRealArgIndices()[1], 2i64)
                @Expect(wrapper.GetStructParamNeedsBasePtrIndices().size, 1i64)
                @Expect(wrapper.GetStructParamNeedsBasePtrIndices()[2], 2i64)
                @Expect(wrapper.GetOuterTypeInfoIndex(), Some(4i64))
            }
            let specialized = f.Ty(TypeKind.TYPE_FUNC, args: [record, ref, record])
            let valueBody = emitter.BuildCallSignature(specialized, declId: id)
            let valueWrapper = valueBody.ReceiverWrapper()
            @Expect(unsafe { LLVMGetPointerAddressSpace(valueBody.args[1]) }, 0u32)
            @Expect(unsafe { LLVMGetPointerAddressSpace(valueWrapper.args[1]) }, 1u32)
            @Expect(!valueWrapper.HasHeaderedValueReceiver())
            @Expect(valueWrapper.GetStructParamNeedsBasePtrIndices()[2], 2i64)
            let indirect = emitter.BuildCallSignature(row.signature, instantiatedCount: 2, isMethod: true,
                isStatic: true, allowBasePtr: false)
            @Expect(!indirect.HasBasePtr())
            @Expect(indirect.GetGenericParamIndices()[1], 4i64)
            @Expect(indirect.GetThisTypeInfoIndex(), Some(6i64))
        }
    }

    @TestCase
    func aggregateValueParametersNameTheirStorage(): Unit {
        let f = DeclarationFixture()
        let word = f.Ty(TypeKind.TYPE_INT64)
        let (_, objectTy) = f.Nominal("Object", CustomDefKind.TYPE_CLASS)
        let ref = f.Ty(TypeKind.TYPE_REFTYPE, args: [objectTy])
        let (_, record) = f.Nominal("Record", CustomDefKind.TYPE_STRUCT, fields: [ref])
        let pair = f.Ty(TypeKind.TYPE_TUPLE, args: [word, ref])
        let maybe = f.EnumCase("MaybeInt", true, [[word], []])
        var array = TypeSlot()
        array.kind = UInt8(TypeKindIndex(TypeKind.TYPE_VARRAY))
        array.auxBits = 2
        let refs = f.types.InternType(array, [ref])
        var row = FuncSlot()
        row.name = f.types.strings.Intern("@take")
        row.packageName = f.types.strings.Intern(f.pkg.name)
        row.signature = f.Ty(TypeKind.TYPE_FUNC, args: [record, pair, refs, ref, maybe, record])
        let id = f.types.AddFunction(row)
        let options = GlobalOptions()
        options.target = Target()
        try (ctx = LLVMContextHandle.Create(), mod = LLVMModuleHandle.Create("attrs", ctx),
            data = LLVMTargetDataHandle.Create(CGModule.GetDataLayoutString(options.target)).getOrThrow()) {
            let layouts = ArenaCGTypeLayouts(ArenaCGDeclarations(f.pkg), ctx, data, options.target)
            let fn = ArenaCGModuleDeclarations(layouts, mod, options).TryDeclareFunction(id).getOrThrow()
            let (decls, module) = FixtureModule(f.pkg)
            try {
                let bound = module.GetOrInsertCGFunction(decls.FindFunction("@take"))
                @Expect(bound.signature.HasSRet())
                @Expect(bound.signature.GetRealArgIndices()[0], 1i64)
                @Expect(bound.signature.GetParamTypeId(2), refs)
                @Expect(Print(layouts.TryGetLayout(refs).getOrThrow().valueType), "[2 x ptr addrspace(1)]")
                for (decl in [fn, bound.GetRawFunction()]) {
                    @Expect(GetCJParamLayout(decl, 0u32).isNone()) // sret
                    for ((idx, ty) in [(1u32, record), (2u32, pair), (5u32, maybe)]) {
                        let raw = layouts.TryGetLayout(ty).getOrThrow().valueType
                        let layout = GetCJParamLayout(decl, idx).getOrThrow()
                        @Expect(Print(layout), Print(raw))
                        @Expect(!HasAttributeAtIndex(decl, idx + 1u32, "cj-agg-type"))
                    }
                    @Expect(GetCJParamLayout(decl, 3u32).isNone()) // LLVM array
                    @Expect(GetCJParamLayout(decl, 4u32).isNone()) // AS1 reference
                }
                // Metadata node numbering is module-local (!0 vs !6); strip it when comparing declarations across modules.
                let stripLayouts = { text: String =>
                    if (let Some(idx) <- text.indexOf("!cj.param.layouts !")) {
                        let tail = text[idx + "!cj.param.layouts !".size..]
                        let space = tail.indexOf(" ").getOrThrow()
                        return text[0..idx] + tail[space + 1..]
                    }
                    return text
                }
                @Expect(stripLayouts(ValueText(fn)), stripLayouts(ValueText(bound.GetRawFunction())))
            } finally { module.Clear() }
        }
    }

    @TestCase
    func instantiatedDeclarationsMatchSyncedLLVM(): Unit {
        let f = DeclarationFixture()
        let t = f.types
        let byte = f.Ty(TypeKind.TYPE_UINT8)
        let word = f.Ty(TypeKind.TYPE_INT64)
        let generic = f.Binder("T")
        let (bound, boundTy) = f.Nominal("Bound", CustomDefKind.TYPE_CLASS)
        var boundDef = t.ReadDefinition(bound)
        boundDef.isInterface = true
        t.SetDefinition(bound, boundDef)
        t.SetTypeAuxiliary(generic, [boundTy])
        let tuple = f.Ty(TypeKind.TYPE_TUPLE, args: [byte, generic])
        let (base, baseTy) = f.Nominal("Base", CustomDefKind.TYPE_CLASS, fields: [tuple])
        let source = t.InternType(t.ReadType(baseTy), [generic])
        let concrete = t.InternType(t.ReadType(baseTy), [word])
        var baseDef = t.ReadDefinition(base)
        baseDef.genericParams = t.StoreDeclarationIds([generic])
        baseDef.typeId = source
        baseDef.attrBits = (1u64 << UInt64(AttributeIndex(Attribute.GENERIC))) |
            (1u64 << UInt64(AttributeIndex(Attribute.VIRTUAL))) | (1u64 << UInt64(AttributeIndex(Attribute.ABSTRACT)))
        t.SetDefinition(base, baseDef)
        let (_, middle) = f.Nominal("Middle", CustomDefKind.TYPE_CLASS, fields: [byte], parent: concrete)
        let (leaf, leafTy) = f.Nominal("Node", CustomDefKind.TYPE_CLASS, parent: middle)
        let nodeRef = f.Ty(TypeKind.TYPE_REFTYPE, args: [leafTy])
        var member = ArenaMemberSlot()
        member.owner = leaf
        member.name = t.strings.Intern("next")
        member.typeId = nodeRef
        var leafDef = t.ReadDefinition(leaf)
        leafDef.members = t.StoreDeclarationIds([t.AddMember(member)])
        t.SetDefinition(leaf, leafDef)
        let box = f.Ty(TypeKind.TYPE_BOXTYPE, args: [word])
        let pair = f.Ty(TypeKind.TYPE_TUPLE, args: [word, nodeRef])
        var array = TypeSlot()
        array.kind = UInt8(TypeKindIndex(TypeKind.TYPE_RAWARRAY))
        array.auxBits = 3
        let rawArray = t.InternType(array, [word])
        let refArray = t.InternType(array, [nodeRef])
        array.kind = UInt8(TypeKindIndex(TypeKind.TYPE_VARRAY))
        let vArray = t.InternType(array, [word])
        array.auxBits = 70
        let padding = t.InternType(array, [word])
        let (_, wide) = f.Nominal("Wide", CustomDefKind.TYPE_CLASS, fields: [padding, nodeRef])
        let signature = f.Ty(TypeKind.TYPE_FUNC, args: [pair, generic, pair])
        var fn = FuncSlot()
        fn.signature = signature
        fn.name = t.strings.Intern("@apply")
        fn.packageName = t.strings.Intern(f.pkg.name)
        fn.owner = leaf
        fn.attrBits = 1u64 << UInt64(AttributeIndex(Attribute.STATIC))
        fn.genericParams = t.StoreDeclarationIds([generic])
        fn.linkage = UInt8(LinkageToInt(Linkage.EXTERNAL_WEAK))
        let fid = t.AddFunction(fn)
        fn.name = t.strings.Intern("@override")
        fn.sourceSignature = f.Ty(TypeKind.TYPE_FUNC, args: [pair, generic, tuple])
        let overrideId = t.AddFunction(fn)
        var global = GlobalSlot()
        global.name = t.strings.Intern("@root")
        global.typeId = f.Ty(TypeKind.TYPE_REFTYPE, args: [nodeRef])
        global.packageName = fn.packageName
        global.linkage = UInt8(LinkageToInt(Linkage.EXTERNAL))
        let gid = t.AddGlobal(global)
        f.pkg.globals.add(gid)

        let options = GlobalOptions()
        options.target = Target()
        var modalWord = t.ReadType(word)
        modalWord.modal = 2
        let localWord = t.InternType(modalWord, [])
        let localBox = f.Ty(TypeKind.TYPE_BOXTYPE, args: [localWord])
        let ids = [boundTy, wide, localWord, localBox, generic, tuple, source, concrete, middle, leafTy, nodeRef, box, pair, rawArray, refArray, vArray, signature]
        try (ctx = LLVMContextHandle.Create(), mod = LLVMModuleHandle.Create("declarations", ctx),
            data = LLVMTargetDataHandle.Create(CGModule.GetDataLayoutString(options.target)).getOrThrow()) {
            mod.SetDataLayout(CGModule.GetDataLayoutString(options.target))
            let before = [t.FunctionCount(), t.GlobalCount(), t.DefinitionCount(), t.TypeCount()]
            let layouts = ArenaCGTypeLayouts(ArenaCGDeclarations(f.pkg), ctx, data, options.target)
            let emitter = ArenaCGModuleDeclarations(layouts, mod, options)
            let _ = ExtensionTable(mod, ctx)
            emitter.RegisterExtensions(concrete, 1, [Some(byte), Some(source), None])
            let actual = ids.map({ id => layouts.TryGetLayout(id).getOrThrow() })
            for (i in 0..ids.size) { RetainLayout(mod, ids[i], actual[i].layoutType) }
            let infos = ArrayList<LLVMValueRef>()
            for (id in ids where id != nodeRef) { infos.add(emitter.GetTypeInfo(id)) }
            emitter.DrainTypeInfos()
            let call = emitter.BuildCallSignature(signature, declId: fid)
            @Expect(call.GetGenericParamIndices()[0], 3i64)
            @Expect(call.GetOuterTypeInfoIndex(), Some(4i64))
            @Expect(call.GetThisTypeInfoIndex(), Some(5i64))
            let applied = emitter.TryDeclareFunction(fid).getOrThrow()
            @Expect(call.LLVMType().toUIntNative(), unsafe { LLVMGlobalGetValueType(applied) }.toUIntNative())
            let overridden = emitter.TryDeclareFunction(overrideId).getOrThrow()
            let operand = emitter.BuildCallSignature(signature, declId: fid, operand: fn)
            @Expect(operand.unsizedSRet)
            @Expect(!call.unsizedSRet)
            @Expect(operand.LLVMType().toUIntNative(), unsafe { LLVMGlobalGetValueType(overridden) }.toUIntNative())
            let storage = GetTypeAttributeValueAtIndex(overridden, 1u32, "sret").getOrThrow()
            @Expect(storage.toUIntNative(), operand.sret.toUIntNative())
            @Expect(unsafe { LLVMTypeIsSized(storage) } == 0)
            let root = emitter.TryDeclareGlobal(gid).getOrThrow()
            @Assert(!root.isNull())
            let node = emitter.GetTypeInfo(leafTy)
            let record = unsafe { LLVMGetInitializer(node) }
            @Assert(!record.isNull())
            let gctib = ValueText(unsafe { LLVMGetOperand(record, UInt32(TypeInfoLayout.gctibIndex)) })
            @Expect(gctib, "ptr null")

            @Expect([t.FunctionCount(), t.GlobalCount(), t.DefinitionCount(), t.TypeCount()], before)
            let (decls, module) = FixtureModule(f.pkg)
            try {
                @Expect(decls.GetGlobalFunctions().size, Int64(before[0]))
                @Expect(decls.GetGlobalVars().size, Int64(before[1]))
                @Expect(decls.GetAllCustomTypeDef().size, Int64(before[2]))
                let old = module.GetCGContext().GetCGPkgContext().arenaDeclarations
                let table = ExtensionTable(module.GetLLVMModule().getOrThrow(), module.GetLLVMContext())
                module.AddNonExternalExtensionDef(table)
                module.RegisterExtensionDefStart(old.TypeAt(concrete), 1)
                let candidates = ArrayList<MTableInterfaceInfo>([MTableInterfaceInfo(old.TypeAt(concrete), old.TypeAt(byte)),
                    MTableInterfaceInfo(old.TypeAt(concrete), old.TypeAt(source)), MTableInterfaceInfo(old.TypeAt(concrete), None)])
                module.RegisterExtensionDefInterfaces(old.TypeAt(concrete), candidates)
                var infoIndex = 0
                for (i in 0..ids.size) {
                    let expected = module.GetArenaCGType(old.TypeAt(ids[i]))
                    RetainLayout(module.GetLLVMModule().getOrThrow(), ids[i], expected.GetLayoutType())
                    @Expect(Print(actual[i].valueType), Print(expected.GetLLVMType()))
                    @Expect(actual[i].layoutType.isNull(), expected.GetLayoutType().isNull())
                    if (!actual[i].layoutType.isNull()) {
                        @Expect(Print(actual[i].layoutType), Print(expected.GetLayoutType()))
                        for (j in 0..unsafe { LLVMCountStructElementTypes(actual[i].layoutType) }) {
                            @Expect(data.GetOffsetOfElement(actual[i].layoutType, j), module.GetOffsetOfElement(expected.GetLayoutType(), j))
                        }
                    }
                    @Expect(actual[i].knownSize, expected.GetSize())
                    @Expect(actual[i].knownAlignment, expected.GetAlign())
                    if (ids[i] != nodeRef) {
                        let ti = expected.GetTypeInfo()
                        @Expect(LLVMCStringToString(unsafe { LLVMGetValueName(infos[infoIndex]) }), LLVMCStringToString(unsafe { LLVMGetValueName(ti) }))
                        infoIndex++
                    }
                }
                module.GenTypeInfo()
                let syncedNode = module.GetArenaCGType(old.TypeAt(leafTy)).GetTypeInfo()
                @Expect(ValueText(unsafe { LLVMGetOperand(LLVMGetInitializer(syncedNode), UInt32(TypeInfoLayout.gctibIndex)) }), gctib)
                let normalizeDecl = { text: String =>
                    var out = text
                    if (let Some(idx) <- out.indexOf("!cj.param.layouts !")) {
                        let tail = out[idx + "!cj.param.layouts !".size..]
                        let space = tail.indexOf(" ").getOrThrow()
                        out = out[0..idx] + tail[space + 1..]
                    }
                    if (let Some(idx) <- out.indexOf(" #")) {
                        let tail = out[idx + 2..]
                        if (let Some(space) <- tail.indexOf(" ")) {
                            out = out[0..idx] + tail[space..]
                        }
                    }
                    return out
                }
                let fn = module.GetOrInsertCGFunction(decls.FindFunction("@apply")).GetRawFunction()
                @Expect(normalizeDecl(ValueText(applied)), normalizeDecl(ValueText(fn)))
                @Expect(GetCJParamLayout(applied, 1u32).map({ ty => Print(ty) }),
                    GetCJParamLayout(fn, 1u32).map({ ty => Print(ty) }))
                let overrideFn = module.GetOrInsertCGFunction(decls.FindFunction("@override"))
                @Expect(normalizeDecl(ValueText(overridden)), normalizeDecl(ValueText(overrideFn.GetRawFunction())))
                @Expect(GetCJParamLayout(overridden, 1u32).map({ ty => Print(ty) }),
                    GetCJParamLayout(overrideFn.GetRawFunction(), 1u32).map({ ty => Print(ty) }))
                let gv = module.GetOrInsertGlobalVariable(decls.FindGlobal("@root")).GetRawValue()
                @Expect(ValueText(root), ValueText(gv))
                CompareGlobals(mod, module.GetLLVMModule().getOrThrow())
            } finally { module.Clear() }
        }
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
            let actual = direct.TryGetLayout(outerTy).getOrThrow()
            let innerLayout = direct.TryGetLayout(innerTy).getOrThrow()
            @Assert(innerLayout.alignment, 32)
            @Assert(data.GetOffsetOfElement(actual.layoutType, 1u32), 1u64)
            let (decls, module) = FixtureModule(f.pkg)
            try {
                let registered = module.TryGetArenaTypeLayout(outerTy).getOrThrow()
                let nested = unsafe { LLVMStructGetTypeAtIndex(registered.layoutType, 1) }
                let rawInner = unsafe { LLVMStructGetTypeAtIndex(nested, 0) }
                @Expect(module.GetCGContext().GetLLVMTypeAlignment(rawInner), Some(32u32))
                try (key = unsafe { LibC.mallocCString(STRUCT_TYPE_PREFIX + "decls:Inner") }.asResource()) {
                    let innerStruct = unsafe { LLVMGetTypeByName2(module.GetLLVMContext().raw, key.value) }
                    @Expect(!innerStruct.isNull() && unsafe { LLVMIsOpaqueStruct(innerStruct) } == 0, true)
                }
                for ((name, layout) in [("_Outer", actual), ("_Inner", innerLayout)]) {
                    let decl = decls.GetStructs().filter({ item => item.GetIdentifier() == name })[0]
                    let expected = module.GetArenaCGType(decl.GetType().getOrThrow())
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
    func packedEnumConstructorTypeInfoMatchesRelatedType(): Unit {
        let f = DeclarationFixture()
        let payload = f.EnumCase("Payload", true, [[f.Ty(TypeKind.TYPE_UINT8), f.Ty(TypeKind.TYPE_INT64)], []])
        let (decls, module) = FixtureModule(f.pkg)
        try {
            let ty = decls.GetEnums()[0].GetType().getOrThrow()
            @Expect(module.ResolveType(payload).GetSize().getOrThrow(), 13)
            let ti = module.GetOrCreateEnumCtorTIOrTT(ty, 0)
            let values = unsafe { LLVMGetInitializer(ti) }
            @Assert(!values.isNull())
            let size = unsafe { LLVMGetOperand(values, UInt32(TypeInfoLayout.instanceSizeIndex)) }
            @Expect(unsafe { LLVMConstIntGetZExtValue(size) }, 13u64)
            let offsets = unsafe { LLVMGetOperand(values, UInt32(TypeInfoLayout.fieldOffsetsIndex)) }
            @Expect(ValueText(offsets).contains("[i32 0, i32 4, i32 5]"))
            let md = LLVMGetGlobalMetadata(module.GetLLVMContext(), ti, GC_TYPE_META_NAME).getOrThrow()
            let layout = LLVMGetLayoutMetadataType(md).getOrThrow()
            @Expect(module.GetTypeSize(layout), 13u64)
            @Expect(module.GetABITypeAlignment(layout), 1u32)
            @Expect(module.GetOffsetOfElement(layout, 2u32), 5u64)
        } finally { module.Clear() }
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
        try (ctx = LLVMContextHandle.Create(), mod = LLVMModuleHandle.Create("enums", ctx),
            data = LLVMTargetDataHandle.Create(CGModule.GetDataLayoutString(target)).getOrThrow()) {
            let native = ArenaCGTypeLayouts(view, ctx, data, target)
            let layouts = samples.map({ id => native.TryGetLayout(id).getOrThrow() })
            let options = GlobalOptions()
            options.target = target
            let emitter = ArenaCGModuleDeclarations(native, mod, options)
            for (id in samples) { let _ = emitter.GetTypeInfo(id) }
            let (decls, module) = FixtureModule(f.pkg)
            try {
                let maybeInt = module.ResolveType(samples[2])
                @Expect(maybeInt.IsOptionLikeNonRef())
                @Expect(maybeInt.GetAssociatedPayloadIndex(), 0u32)
                @Expect(maybeInt.GetContainedTypeAt(1).id, word)
                let maybeRef = module.ResolveType(samples[3])
                @Expect(maybeRef.IsOptionLikeRef() && maybeRef.IsAntiOptionLike())
                @Expect(maybeRef.GetPointeeCGType().getOrThrow().id, refTy)
                for (i in 0..samples.size) {
                    let def = view.DefinitionOf(samples[i])
                    let restored = decls.GetEnums().filter({ item => item.GetIdentifier() == view.Name(def.name) })[0]
                    let expected = module.GetArenaCGType(restored.GetType().getOrThrow())
                    let _ = expected.GetTypeInfo()
                    @Expect(Print(layouts[i].valueType), Print(expected.GetLLVMType()))
                    @Expect(Print(layouts[i].layoutType), Print(expected.GetLayoutType()))
                    @Expect(layouts[i].size, expected.GetSize().getOrThrow())
                    @Expect(layouts[i].alignment, expected.GetAlign().getOrThrow())
                    for (j in 0..def.constructors.len) {
                        let ctor = view.ConstructorAt(def.constructors, j)
                        let info = restored.GetCtors()[Int64(j)]
                        @Expect(view.Name(ctor.mangledName), info.mangledName)
                        @Expect(Int64(ctor.payloadTypes.len), info.funcType.getOrThrow().GetParamTypes().size)
                    }
                }
                module.GenTypeInfo()
                CompareGlobals(mod, module.GetLLVMModule().getOrThrow())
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
        let (decls, module) = FixtureModule(f.pkg)
        try {
            let def = decls.GetClasses().filter({ item => item.GetIdentifier() == "_Leaf" })[0]
            @Expect(names.toArray(), def.GetAllInstanceVars().toArray().map({ field => field.name }))
            @Expect(view.VTableSizeOf(leaf), module.GetCGContext().GetVTableSizeOf(
                def.GetType().getOrThrow()))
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
        let (decls, module) = FixtureModule(f.pkg)
        try {
            let extension = decls.Definition(id).getOrThrow()
            @Assert(extension.GetIdentifier(), view.Name(ext.name))
            let params = extension.GetGenericTypeParams()
            @Assert(params.size, 1)
            @Expect(params[0].GetSrcCodeIdentifier(), view.Name(UInt32(t.ReadType(binder).auxBits)))
            let target = extension.GetExtendedType().getOrThrow()
            @Expect(target.GetStructDef().GetIdentifier(), view.Name(view.DefinitionOf(ext.extendedType).name))
            let impl = extension.GetMethods()[0]
            @Expect(view.FunctionName(dispatch.implementation), impl.GetIdentifier())
            @Expect(view.Name(fn.linkageName), impl.GetRawMangledName())
            @Expect(Int64(fn.linkage), BasicLinkageIndex(impl.GetLinkTypeInfo()))
            let restored = decls.FindGlobal(view.GlobalName(gid))
            @Expect(view.Name(global.linkageName), restored.GetRawMangledName())
            @Expect(Int64(global.linkage), BasicLinkageIndex(restored.GetLinkTypeInfo()))
            let symbols = module.GetCGContext().GetCGPkgContext().arenaDeclarations
            let projected = symbols.VirtualMethods(extension.id, ifaceTy)
            @Assert(projected.len, methods.len)
            @Expect(symbols.VirtualMethodAt(projected, 0).implementation, dispatch.implementation)
        } finally { module.Clear() }
    }

    private func RoundTrip(pkg: ChirArenaPackage): ChirArenaPackage {
        let buf = ChirArenaSerializer.Serialize(ArenaPhase5BWirePackage(pkg))
        try { return ChirArenaPackage.BuildFromWirePackage(ChirArenaDeserializer.Deserialize(buf.GetBufferPointer(), buf.size)) }
        finally { buf.close() }
    }

    @TestCase
    func specializedClosureBaseUsesRuntimeSignature(): Unit {
        let builder = CGFixture("closures")
        let pkg = builder.pkg
        let base = builder.CreateClassDef(pkg.name, "ClosureBase", "ClosureBase")
        pkg.definitions.add(base.id)
        let formal = builder.GetGenericTy("A", "A")
        let result = builder.GetGenericTy("R", "R")
        base.AddGenericTypeParam(formal)
        base.AddGenericTypeParam(result)
        base.EnableAttr(Attribute.ABSTRACT)
        base.EnableAttr(Attribute.GENERIC)
        base.SetType(builder.GetClassTy(base, ArrayList<ArenaTypeRef>([formal, result])))
        let concrete = builder.CreateClassDef(pkg.name, "ClosureInst", "ClosureInst")
        pkg.definitions.add(concrete.id)
        concrete.EnableAttr(Attribute.ABSTRACT)
        concrete.SetSuperClassTy(builder.GetClassTy(base, ArrayList<ArenaTypeRef>([builder.GetInt64Ty(), builder.GetVoidTy()])))
        concrete.SetType(builder.GetClassTy(concrete, ArrayList<ArenaTypeRef>()))
        let arena = RoundTrip(WithAnnotations(pkg, env: true, linkage: Linkage.EXTERNAL))
        let options = GlobalOptions()
        options.target = Target()
        try (ctx = LLVMContextHandle.Create(), mod = LLVMModuleHandle.Create("closures", ctx),
            data = LLVMTargetDataHandle.Create(CGModule.GetDataLayoutString(options.target)).getOrThrow()) {
            let layouts = ArenaCGTypeLayouts(ArenaCGDeclarations(arena), ctx, data, options.target)
            let emitter = ArenaCGModuleDeclarations(layouts, mod, options)
            let ids = arena.definitions.toArray().map({ id => arena.typeArena.ReadDefinition(id).typeId })
            let pure = ids.map({ id => layouts.TryGetLayout(id).getOrThrow() })
            let names = ids.map({ id => LLVMCStringToString(unsafe { LLVMGetValueName(emitter.GetTypeInfo(id)) }).getOrThrow() })
            @Expect(names.contains("Closure<(Int64)->Unit.Type>.ti"), true)
            let (_, module) = FixtureModule(arena)
            try {
                let old = module.GetCGContext().GetCGPkgContext().arenaDeclarations
                for (i in 0..ids.size) {
                    let expected = module.GetArenaCGType(old.TypeAt(ids[i]))
                    @Expect(Print(pure[i].layoutType), Print(expected.GetLayoutType()))
                    @Expect(names[i], LLVMCStringToString(unsafe { LLVMGetValueName(expected.GetTypeInfo()) }).getOrThrow())
                }
                module.GenTypeInfo()
                CompareGlobals(mod, module.GetLLVMModule().getOrThrow())
            } finally { module.Clear() }
        }
    }

    @TestCase
    func serializedSymbolAnnotationsOverrideRowLinkage(): Unit {
        let builder = CGFixture("symbols")
        let word = builder.GetInt64Ty()
        let signature = builder.GetFuncTy(ArrayList<ArenaTypeRef>(), word)
        let function = builder.CreateFunction(signature, "load", packageName: builder.pkg.name)
        let global = builder.CreateGlobalVar(builder.GetRefTy(word), "data", packageName: builder.pkg.name)
        global.EnableAttr(Attribute.IMPORTED)
        let arena = RoundTrip(WithAnnotations(builder.pkg, env: false, linkage: Linkage.EXTERNAL_WEAK))
        let gid = arena.globals[0]
        let fid = 0u32
        var fn = arena.typeArena.ReadFunction(fid)
        var gv = arena.typeArena.ReadGlobal(gid)
        fn.linkage = UInt8(LinkageToInt(Linkage.EXTERNAL))
        gv.linkage = fn.linkage
        arena.typeArena.SetFunction(fid, fn)
        arena.typeArena.SetGlobal(gid, gv)
        @Expect(arena.FunctionLinkTypeInfo(fid), BasicLinkage.EXTERNAL_WEAK)
        @Expect(arena.GlobalLinkTypeInfo(gid), BasicLinkage.EXTERNAL_WEAK)
        let options = GlobalOptions()
        options.target = Target()
        try (ctx = LLVMContextHandle.Create(), mod = LLVMModuleHandle.Create("symbols", ctx),
            data = LLVMTargetDataHandle.Create(CGModule.GetDataLayoutString(options.target)).getOrThrow()) {
            let native = ArenaCGModuleDeclarations(ArenaCGTypeLayouts(ArenaCGDeclarations(arena), ctx, data, options.target), mod, options)
            let pureFn = ValueText(native.TryDeclareFunction(fid).getOrThrow())
            let pureGV = ValueText(native.TryDeclareGlobal(gid).getOrThrow())
            let (decls, module) = FixtureModule(arena)
            try {
                let expectedFn = decls.FindFunction(function.GetIdentifier())
                let expectedGV = decls.FindGlobal(global.GetIdentifier())
                @Expect(expectedFn.GetLinkTypeInfo(), arena.FunctionLinkTypeInfo(fid))
                @Expect(expectedGV.GetLinkTypeInfo(), arena.GlobalLinkTypeInfo(gid))
                @Expect(pureFn, ValueText(module.GetOrInsertCGFunction(expectedFn).GetRawFunction()))
                @Expect(pureGV, ValueText(module.GetOrInsertGlobalVariable(expectedGV).GetRawValue()))
            } finally { module.Clear() }
        }
    }

    @TestCase
    func concreteTypeInfoFollowsGenericDeclarationOwnership(): Unit {
        let f = DeclarationFixture()
        let (source, _) = f.Nominal("Source", CustomDefKind.TYPE_CLASS)
        let (instance, ty) = f.Nominal("Instance", CustomDefKind.TYPE_CLASS)
        var def = f.types.ReadDefinition(instance)
        def.genericDecl = source
        f.types.SetDefinition(instance, def)
        let splits: Array<Option<String>> = [Some("_Source"), Some("_Instance"), None]
        for (owner in splits) {
            let (_, native) = FixtureModule(f.pkg, ownedDef: owner)
            let (decls, module) = FixtureModule(f.pkg, ownedDef: owner)
            try {
                let info = native.GetArenaLLVMDeclarations().GetTypeInfo(ty)
                let instanceTy = decls.GetClasses().filter({ item => item.GetIdentifier() == "_Instance" })[0].GetType().getOrThrow()
                let expected = module.GetArenaCGType(instanceTy).GetTypeInfo()
                module.GenTypeInfo()
                let ext = "ext_" + LLVMCStringToString(unsafe { LLVMGetValueName(info) }).getOrThrow()
                try (symbol = unsafe { LibC.mallocCString(ext) }.asResource()) {
                    let emitted = unsafe { LLVMGetNamedGlobal(native.GetLLVMModule().getOrThrow().raw, symbol.value) }
                    let oracle = unsafe { LLVMGetNamedGlobal(module.GetLLVMModule().getOrThrow().raw, symbol.value) }
                    @Expect(emitted.isNull(), oracle.isNull())
                    @Expect(emitted.isNull(), owner == Some("_Source"))
                }
                @Expect(!unsafe { LLVMGetInitializer(expected) }.isNull(), owner.isNone())
                @Expect(ValueText(unsafe { LLVMGetInitializer(info) }), ValueText(unsafe { LLVMGetInitializer(expected) }))
            } finally { native.Clear(); module.Clear() }
        }
    }

    @TestCase
    func nominalAnnotationsAffectLLVMWithIdenticalTypeArena(): Unit {
        let builder = CGFixture("sidecar")
        let pkg = builder.pkg
        let def = builder.CreateClassDef(pkg.name, "LocalEnv", "Env")
        pkg.definitions.add(def.id)
        def.SetType(builder.GetClassTy(def, ArrayList<ArenaTypeRef>()))
        def.EnableAttr(Attribute.PRIVATE)
        let annotated = WithAnnotations(pkg, env: true, linkage: Linkage.INTERNAL)
        let plain = ChirArenaPackage(annotated.typeArena, name: pkg.name)
        plain.definitions.add(all: annotated.definitions)
        let counts = ArrayList<UInt32>()
        for (arena in [annotated, plain]) {
            let id = arena.definitions[0]
            let typeId = arena.typeArena.ReadDefinition(id).typeId
            let target = Target()
            try (ctx = LLVMContextHandle.Create(), mod = LLVMModuleHandle.Create("env", ctx),
                data = LLVMTargetDataHandle.Create(CGModule.GetDataLayoutString(target)).getOrThrow()) {
                let native = ArenaCGTypeLayouts(ArenaCGDeclarations(arena), ctx, data, target)
                let layout = native.TryGetLayout(typeId).getOrThrow()
                let options = GlobalOptions()
                options.target = target
                let emitter = ArenaCGModuleDeclarations(native, mod, options)
                let info = emitter.GetTypeInfo(typeId)
                counts.add(unsafe { LLVMCountStructElementTypes(layout.layoutType) })
                let (decls, module) = FixtureModule(arena)
                try {
                    let restored = decls.GetClasses().filter({ item => item.GetIdentifier() == def.GetIdentifier() })[0]
                    @Expect(arena.IsAutoEnvClass(id), refEq(arena, annotated))
                    @Expect(arena.DefinitionLinkTypeInfo(id), if (refEq(arena, annotated)) { BasicLinkage.INTERNAL } else { BasicLinkage.EXTERNAL })
                    let expected = module.GetArenaCGType(restored.GetType().getOrThrow())
                    let expectedInfo = expected.GetTypeInfo()
                    module.GenTypeInfo()
                    @Expect(LLVMCStringToString(unsafe { LLVMGetValueName(info) }), LLVMCStringToString(unsafe { LLVMGetValueName(expectedInfo) }))
                    CompareGlobals(mod, module.GetLLVMModule().getOrThrow())
                    @Expect(Print(layout.layoutType), Print(expected.GetLayoutType()))
                    @Expect(layout.size, expected.GetSize().getOrThrow())
                    @Expect(layout.alignment, expected.GetAlign().getOrThrow())
                } finally { module.Clear() }
            }
        }
        @Expect(counts.toArray(), [2u32, 0u32])
    }

    @TestCase
    func appleAarch64CffiAndMacX64LtoDataLayoutFromAnyHost(): Unit {
        let builder = CGFixture("apple_abi")
        let pkg = builder.pkg
        let mixedDef = builder.CreateStructDef(pkg.name, "Mixed")
        pkg.definitions.add(mixedDef.id)
        mixedDef.AddField("a", builder.GetInt32Ty())
        mixedDef.AddField("b", builder.GetFloat64Ty())
        let mixedTy = builder.GetStructTy(mixedDef, ArrayList<ArenaTypeRef>())
        mixedDef.SetType(mixedTy)

        let hfaDef = builder.CreateStructDef(pkg.name, "Vec3f")
        pkg.definitions.add(hfaDef.id)
        hfaDef.AddField("x", builder.GetFloat32Ty())
        hfaDef.AddField("y", builder.GetFloat32Ty())
        hfaDef.AddField("z", builder.GetFloat32Ty())
        let hfaTy = builder.GetStructTy(hfaDef, ArrayList<ArenaTypeRef>())
        hfaDef.SetType(hfaTy)

        let sig = builder.GetFuncTy(ArrayList<ArenaTypeRef>([mixedTy, hfaTy]), hfaTy, isCFunc: true)
        let fnDecl = builder.CreateFunction(sig, "apple_cfunc", packageName: pkg.name)
        fnDecl.EnableAttr(Attribute.FOREIGN)

        for (os in [OSType.DARWIN, OSType.IOS]) {
            let target = TripleInfo()
            target.vendor = Vendor.APPLE
            target.arch = ArchType.AARCH64
            target.os = os
            let options = GlobalOptions()
            options.target = target
            try (ctx = LLVMContextHandle.Create(), mod = LLVMModuleHandle.Create("apple_abi", ctx),
                data = LLVMTargetDataHandle.Create(CGModule.GetDataLayoutString(target)).getOrThrow()) {
                let layouts = ArenaCGTypeLayouts(ArenaCGDeclarations(pkg), ctx, data, target)
                let emitter = ArenaCGModuleDeclarations(layouts, mod, options)
                let id = fnDecl.id
                let fn = emitter.TryDeclareFunction(id).getOrThrow()
                let fnTy = unsafe { LLVMGlobalGetValueType(fn) }
                @Expect(unsafe { LLVMCountParamTypes(fnTy) }, 2u32)
                let printed = Print(fnTy)
                @Expect(printed.contains("[2 x i64]"))
                @Expect(printed.contains("[3 x float]"))
                @Expect(!HasAttributeAtIndex(fn, 1u32, "byval"))
                @Expect(!HasAttributeAtIndex(fn, 2u32, "byval"))
            }
        }

        let macX64 = TripleInfo()
        macX64.vendor = Vendor.APPLE
        macX64.arch = ArchType.X86_64
        macX64.os = OSType.DARWIN
        @Expect(CGModule.GetDataLayoutString(macX64, isLTO: true),
            "e-m:o-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128")
        @Expect(CGModule.GetDataLayoutString(macX64, isLTO: false),
            "e-m:o-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128")

        for ((arch, os, expectedPtrSize) in [(ArchType.WASM32, OSType.WASI, 4),
            (ArchType.ARM32, OSType.LINUX, 4), (ArchType.X86_64, OSType.LINUX, 8)]) {
            let targetOpts = GlobalOptions()
            targetOpts.target.arch = arch
            targetOpts.target.os = os
            let tPkg = builder.pkg
            let clsDef = builder.CreateClassDef(tPkg.name, "Box", "Box")
            tPkg.definitions.add(clsDef.id)
            let clsTy = builder.GetClassTy(clsDef, ArrayList<ArenaTypeRef>())
            clsDef.SetType(clsTy)
            let refTy = builder.GetRefTy(clsTy)
            let tCtx = TestCodeGenContext(FrozenPackage(tPkg), targetOpts, false, DiagnosticEngine())
            let tMod = CGModule(SubCHIRPackage(1), tCtx)
            try {
                let intNativeCG = tMod.GetArenaCGType(builder.GetIntNativeTy())
                let uintNativeCG = tMod.GetArenaCGType(builder.GetUIntNativeTy())
                @Expect(intNativeCG.GetSize(), Some(expectedPtrSize))
                @Expect(intNativeCG.GetAlign(), Some(expectedPtrSize))
                @Expect(uintNativeCG.GetSize(), Some(expectedPtrSize))
                @Expect(uintNativeCG.GetAlign(), Some(expectedPtrSize))

                let irBuilder = IRBuilder2(tMod)
                try {
                    let refCG = tMod.GetArenaCGType(refTy)
                    let sizeVal = irBuilder.GetSize32(refCG.GetOriginal(), refCG)
                    @Expect(unsafe { LLVMConstIntGetZExtValue(sizeVal) }, UInt64(expectedPtrSize))

                    let align = irBuilder.GetAlign(refTy, irBuilder.GetSizetLLVMType())
                    @Expect(unsafe { LLVMConstIntGetZExtValue(align) }, UInt64(expectedPtrSize))

                    let fnTy = unsafe { LLVMFunctionType(LLVMVoidTypeInContext(tMod.GetLLVMContext().raw), CPointer<LLVMTypeRef>(), 0u32, 0) }
                    try (fnName = unsafe { LibC.mallocCString("payload_probe") }.asResource(),
                        bbName = unsafe { LibC.mallocCString("entry") }.asResource()) {
                        let dummyFn = unsafe { LLVMAddFunction(tMod.GetLLVMModule().getOrThrow().raw, fnName.value, fnTy) }
                        let entryBb = unsafe { LLVMAppendBasicBlockInContext(tMod.GetLLVMContext().raw, dummyFn, bbName.value) }
                        irBuilder.SetInsertPoint(entryBb)
                        let nullObj = irBuilder.CallIntrinsicNull()
                        let payloadGep = irBuilder.GetPayloadFromObject(nullObj)
                        let gepText = ValueText(payloadGep)
                        let expectedIdx = if (expectedPtrSize == 4) { "i32 2" } else { "i32 1" }
                        @Expect(gepText.contains(expectedIdx))
                    }
                } finally { irBuilder.close() }
            } finally { tMod.Clear() }
        }
    }
}
