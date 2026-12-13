package cjcj::chir.tests

import cjcj::chir.*
import cjcj::chir.opt.{ArenaClosureConversion, ArenaSmallOpts}
import cjcj::chir.ser.{CHIRDeserializer, ChirArenaSerializer}
import std.collection.*
import cjcj::basic.Linkage as BasicLinkage
import std.unittest.*
import std.unittest.testmacro.*

private class ColdSyncFixture {
    let builder = CHIRBuilder(CHIRContext())
    let cold: Package
    let unit: Type
    let signature: FuncType

    init() {
        cold = builder.CreatePackage("sync")
        unit = builder.context.GetUnitTy()
        signature = builder.context.GetFuncTy(ArrayList<Type>(), unit)
    }

    func LegacyFunction(name: String): Function {
        let fn = builder.CreateFunction(signature, name, packageName: cold.GetName())
        let group = builder.CreateBlockGroup(fn)
        fn.InitBody(group)
        let entry = builder.CreateBlock(group)
        group.SetEntryBlock(entry)
        entry.AppendExpression(builder.CreateExit(None, entry))
        return fn
    }
}

@Test
class ArenaDeclarationSyncTest {
    @TestCase
    func unitToVoidUpdatesExistingShellAndDetachesDeadFunction(): Unit {
        let f = ColdSyncFixture()
        let live = f.LegacyFunction("init")
        live.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        live.EnableAttr(Attribute.EXCLAVE)
        let dead = f.LegacyFunction("dead")
        dead.SetLinkage(Linkage.INTERNAL)
        dead.EnableAttr(Attribute.PRIVATE)
        let arena = ChirArenaPackage.BuildFromLegacyPackageParallel(f.cold, 1)
        let id = arena.FindFunctionId(live).getOrThrow()
        let deadId = arena.FindFunctionId(dead).getOrThrow()
        let opts = ArenaSmallOpts(arena)
        @Assert(opts.RunUnit2Void(), 1)
        @Assert(opts.RunUselessFuncElimination(), 1)
        var row = arena.typeArena.ReadFunction(id)
        row.attrBits = 1u64 << UInt64(AttributeIndex(Attribute.NO_INLINE))
        row.attrHigh = 1u64 << UInt64(AttributeIndex(Attribute.FAST_NATIVE) % 64)
        arena.typeArena.SetFunction(id, row)
        SyncArenaDeclarationsToColdPackage(arena, f.cold, f.builder)
        @Assert(f.cold.GetGlobalFuncsWithBody().isEmpty())
        @Assert(refEq(live, f.cold.TryGetGlobalFunc("@init").getOrThrow()))
        @Assert(live.GetReturnType().getOrThrow().IsVoid())
        @Assert(live.TestAttr(Attribute.NO_INLINE) && live.IsFastNative() && !live.TestAttr(Attribute.EXCLAVE))
        @Assert(!arena.HasBody(deadId) && dead.GetBody().isNone() && arena.FindFunctionId(dead).isNone())
        @Expect(ArenaThrows<IllegalStateException>({ => let _ = arena.GetBody(id).getOrThrow().CreateGroup() }))
    }

    @TestCase
    func closureClassAndLiftedFunctionMatchConvertedDirectory(): Unit {
        let f = ColdSyncFixture()
        let ctx = f.builder.context
        let intTy = ctx.GetInt64Ty()
        let hostSig = ctx.GetFuncTy(ArrayList<Type>([intTy]), f.unit)
        let callback = ctx.GetFuncTy(ArrayList<Type>(), intTy)
        let host = f.builder.CreateFunction(hostSig, "_C4host", packageName: "sync")
        let sink = f.builder.CreateGlobalVar(ctx.GetRefTy(callback), "sink", packageName: "sync")
        let types = ChirTypeArena()
        types.ImportPackageDecls(f.cold)
        let arena = ChirArenaPackage(types, name: "sync")
        let id = types.ImportFunctionDecl(host)
        var fn = types.ReadFunction(id)
        fn.defined = true
        types.SetFunction(id, fn)
        let sinkId = types.ImportGlobal(sink)
        arena.globals.add(sinkId)
        let body = ChirFuncArena(types, functionId: id)
        let root = body.CreateGroup()
        let entry = body.CreateBlock(root)
        body.SetRootGroup(root)
        body.SetGroupEntry(root, entry)
        let intId = types.ImportType(intTy)
        let param = body.CreateValue(ARENA_PARAMETER, intId, meta: 0)
        body.SetGroupParameters(root, [param])
        body.SetValueAnnotations(param, [ArenaAnnotationSlot(CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 1)])
        let child = body.CreateGroup()
        let nested = body.CreateBlock(child)
        body.SetGroupEntry(child, nested)
        let sig = types.ImportType(callback)
        let value = body.CreateValue(ARENA_LOCAL, sig)
        let name = types.strings.Intern("_CLcapture")
        let lambda = body.AppendExpr(entry, ExprKind.LAMBDA, [], result: value,
            payload: [UInt64(sig), UInt64(name), UInt64(name), 0u64, 0u64, UInt64(ARENA_INVALID_ID), UInt64(ARENA_INVALID_ID)])
        body.SetOwnedGroups(lambda, [child])
        let ret = body.CreateValue(ARENA_LOCAL, types.ImportType(ctx.GetRefTy(intTy)))
        body.SetGroupParameters(child, [], returnValue: ret)
        body.AppendExpr(nested, ExprKind.ALLOCATE, [], result: ret, payload: [UInt64(intId)])
        body.AppendExpr(nested, ExprKind.STORE, [param, ret])
        body.AppendExpr(nested, ExprKind.EXIT, [])
        let global = body.CreateValue(ARENA_GLOBAL, types.ReadGlobal(sinkId).typeId, meta: sinkId)
        body.AppendExpr(entry, ExprKind.STORE, [value, global])
        body.AppendExpr(entry, ExprKind.EXIT, [])
        arena.AddFunctionBody(id, body)
        ArenaClosureConversion.RunOnPackage(arena)
        SyncArenaDeclarationsToColdPackage(arena, f.cold, f.builder)
        @Assert(host.GetParam(0).GetNeverOverflowInfo())
        let env = f.cold.TryGetClassDef("$ClLcapture$0").getOrThrow()
        @Assert(env.GetDirectInstanceVarNum(), 1)
        @Assert(env.GetDirectInstanceVar(0).ty.GetTypeKind() == TypeKind.TYPE_INT64)
        @Assert(env.GetSuperClassDef().isSome())
        @Assert(env.GetVTableIfPresent().isNone())
        let tables = types.ReadDefinition(types.ImportDefinition(env)).vtables
        @Assert(tables.len, 2u32)
        for (i in 0..tables.len) {
            let table = types.ReadVTable(types.DeclarationIdAt(tables, i))
            let method = types.ReadVirtualMethod(types.DeclarationIdAt(table.methods, 0)).implementation
            let shell = f.cold.TryGetGlobalFunc(types.ReadString(types.ReadFunction(method).name)).getOrThrow()
            @Assert(types.ImportFunctionDecl(shell), method)
        }
        let lifted = f.cold.TryGetGlobalFunc("@_CLcapture").getOrThrow()
        @Assert(lifted.IsLambda() && lifted.GetOriginalLambdaType().isSome())
        @Assert(lifted.GetNumOfParams() > 0)
        @Assert(lifted.GetParam(0).GetType().getOrThrow().IsRef())
        @Assert((sink.GetType().getOrThrow() as RefType).getOrThrow().GetRootBaseType() is ClassType)
        @Assert(f.cold.GetGlobalFuncsWithBody().isEmpty())
    }

    @TestCase
    func newDeclarationsResolveAtTheirOriginalArenaIds(): Unit {
        let f = ColdSyncFixture()
        let types = ChirTypeArena()
        let arena = ChirArenaPackage(types, name: "sync")
        var row = FuncSlot()
        row.name = types.strings.Intern("@lifted")
        row.packageName = types.strings.Intern("sync")
        row.signature = types.ImportType(f.signature)
        row.defined = true
        let id = types.AddFunction(row)
        let body = ChirFuncArena(types, functionId: id)
        let root = body.CreateGroup()
        let entry = body.CreateBlock(root)
        body.SetRootGroup(root)
        body.SetGroupEntry(root, entry)
        body.AppendExpr(entry, ExprKind.EXIT, [])
        arena.AddFunctionBody(id, body)
        var global = GlobalSlot()
        global.name = types.strings.Intern("@added")
        global.packageName = row.packageName
        global.typeId = types.ImportType(f.unit)
        let globalId = types.AddGlobal(global)
        var def = DefSlot()
        def.kind = 2
        def.name = types.strings.Intern("$Auto_Env_added")
        def.packageName = row.packageName
        let defId = types.ReserveDefinition(def)
        SyncArenaDeclarationsToColdPackage(arena, f.cold, f.builder)
        let fn = f.cold.TryGetGlobalFunc("@lifted").getOrThrow()
        // The splitter looks up node identity. The symbol resolver independently
        // re-imports the shell, the nominal definition and the global reference.
        @Expect(arena.FindFunctionId(fn), Some(id))
        @Expect(types.ImportFunctionDecl(fn), id)
        @Expect(types.ImportGlobal(f.cold.TryGetGlobalVar("@added").getOrThrow()), globalId)
        @Expect(types.ImportDefinition(f.cold.TryGetClassDef("$Auto_Env_added").getOrThrow()), defId)
        @Expect(types.FunctionCount(), 1u32)
        @Expect(types.GlobalCount(), 1u32)
        @Expect(types.DefinitionCount(), 1u32)
    }

    @TestCase
    func importedGenericExtensionAndEntryProjectIntoEmptyContext(): Unit {
        let f = ColdSyncFixture()
        let ctx = f.builder.context
        f.cold.SetPackageAccessLevel(AccessLevel.PUBLIC)
        let reference = f.builder.CreateClassDef("dep", "OnlyInSignature")
        let referenceTy = ctx.GetClassTy(reference, ArrayList<Type>())
        reference.SetType(referenceTy)
        f.builder.CreateFunction(ctx.GetFuncTy(ArrayList<Type>([referenceTy]), f.unit), "refOnly")
        let iface = f.builder.CreateClass(INVALID_LOCATION, "I", "I", "dep", false, true)
        let owner = f.builder.CreateStruct(INVALID_LOCATION, "S", "S", "sync", false)
        let binder = GenericType("T", "T")
        let otherBinder = GenericType("T", "T")
        let ifaceTy = ctx.GetClassTy(iface, ArrayList<Type>([binder]))
        iface.SetType(ifaceTy)
        iface.AddGenericTypeParam(binder)
        binder.SetUpperBounds(ArrayList<Type>([ifaceTy]))
        let ownerTy = ctx.GetStructTy(owner, ArrayList<Type>())
        owner.SetType(ownerTy)
        let ext = f.builder.CreateExtend(INVALID_LOCATION, "Ext", "dep", true, ArrayList<GenericType>())
        ext.SetExtendedType(ownerTy)
        ext.AddImplementedInterfaceTy(ifaceTy)
        owner.AddExtend(ext)
        let signature = ctx.GetFuncTy(ArrayList<Type>([otherBinder]), f.unit)
        let method = f.builder.CreateFunction(signature, "method", packageName: "dep")
        method.EnableAttr(Attribute.IMPORTED)
        method.AddGenericTypeParam(otherBinder)
        ext.AddMethod(method)
        let param = f.builder.CreateParameter(otherBinder, INVALID_LOCATION, method)
        param.SetAnnoInfo(AnnoInfo("paramFactory", ArrayList<CustomAnnoInstance>()))
        let helper = f.builder.CreateFunction(f.signature, "default", packageName: "dep")
        helper.SetParamDftValHostParam(param)
        method.SetAnnoInfo(AnnoInfo("methodFactory", ArrayList<CustomAnnoInstance>()))
        let entryFn = f.LegacyFunction("user.main")
        entryFn.SetFuncKind(FuncKind.MAIN_ENTRY)
        let initFn = f.LegacyFunction("pkgInit")
        f.cold.SetPackageInitFunc(initFn)
        f.cold.SetPackageLiteralInitFunc(initFn)
        let arena = BuildArenaPhase5BPackage(f.cold)
        let types = arena.typeArena
        let methodId = types.PreparedFunction(method)
        let decl = ChirFuncArena(types, functionId: methodId)
        let declParam = decl.CreateValue(ARENA_PARAMETER, types.PreparedType(otherBinder), meta: 0)
        decl.SetValueAnnotations(declParam, [ArenaAnnotationSlot(CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 1)])
        arena.AddFunctionBody(methodId, decl)
        let extent = types.TypeCount()
        let fresh = ColdSyncFixture()
        SyncArenaDeclarationsToColdPackage(arena, fresh.cold, fresh.builder)
        let pkg = fresh.cold
        @Expect(pkg.TryGetClassDef(reference.GetIdentifier()).isNone())
        let refTy = (pkg.TryGetGlobalFunc("@refOnly").getOrThrow().GetParam(0).GetType().getOrThrow() as ClassType).getOrThrow()
        @Expect(types.ImportDefinition(refTy.GetClassDef()), types.ImportDefinition(reference))
        let s = pkg.GetStructs()[0]
        let extension = pkg.GetImportedExtends()[0]
        let i = pkg.GetImportedClasses()[0]
        let fn = extension.GetMethods()[0]
        let t = i.GetGenericTypeParamsRef()[0]
        let u = fn.GetGenericTypeParamsRef()[0]
        @Expect(!refEq(t, u))
        @Expect(types.ImportType(t), types.PreparedType(binder))
        @Expect(types.ImportType(u), types.PreparedType(otherBinder))
        @Expect(types.ImportType(fn.GetFuncType().getOrThrow()), types.PreparedType(signature))
        @Expect(types.TypeCount(), extent)
        @Expect(refEq(t.GetUpperBounds()[0], i.GetType().getOrThrow()))
        @Expect(refEq(extension.GetImplementedInterfaceTys()[0], t.GetUpperBounds()[0]))
        @Expect(refEq(s.GetExtends()[0], extension))
        @Expect(refEq(extension.GetExtendedCustomTypeDef().getOrThrow(), s))
        @Expect(refEq(fn.GetParentCustomTypeDef().getOrThrow(), extension))
        @Expect(refEq(fn.GetParam(0).GetType().getOrThrow(), u))
        @Expect(fn.GetAnnoInfo().GetAnnoFactoryFuncMangledName(), "methodFactory")
        @Expect(fn.GetParam(0).GetAnnoInfo().GetAnnoFactoryFuncMangledName(), "paramFactory")
        @Expect(refEq(pkg.TryGetGlobalFunc("@default").getOrThrow().GetParamDftValHostParam().getOrThrow(), fn.GetParam(0)))
        @Expect(pkg.GetPackageAccessLevel() == AccessLevel.PUBLIC)
        @Expect(pkg.TryGetGlobalFunc("@user.main").getOrThrow().GetFuncKind() == FuncKind.MAIN_ENTRY)
        @Expect(refEq(pkg.GetPackageInitFunc().getOrThrow(), pkg.TryGetGlobalFunc("@pkgInit").getOrThrow()))
        @Expect(refEq(pkg.GetPackageLiteralInitFunc().getOrThrow(), pkg.GetPackageInitFunc().getOrThrow()))
        @Expect(pkg.GetGlobalFuncsWithBody().isEmpty())
        @Expect(fresh.builder.context.GetAllocatedExpressions().isEmpty())
        for (v in fresh.builder.context.GetAllocatedValues()) {
            @Expect(v is GlobalValue || v is Parameter)
        }
        types.SetPackageInitFuncIds(ARENA_INVALID_ID, ARENA_INVALID_ID)
        SyncArenaDeclarationsToColdPackage(arena, pkg, fresh.builder)
        @Expect(!arena.HasBody(methodId) && fn.GetParam(0).GetNeverOverflowInfo())
        @Expect(s.GetExtends().size, 1)
        @Expect(pkg.GetPackageInitFunc().isNone() && pkg.GetPackageLiteralInitFunc().isNone())
        @Expect(refEq(pkg.GetImportedClasses()[0].GetGenericTypeParamsRef()[0], t))
    }

    @TestCase
    func coalescedImportedReferencesKeepBothLinkerNames(): Unit {
        let f = ColdSyncFixture()
        for (name in ["first", "second"]) {
            let fn = f.builder.CreateFunction(f.signature, name, rawMangledName: "rawFn", packageName: "dep")
            fn.EnableAttr(Attribute.IMPORTED)
            let gv = f.builder.CreateGlobalVar(f.unit, name, rawMangledName: "rawGV", packageName: "dep")
            gv.EnableAttr(Attribute.IMPORTED)
        }
        let arena = ChirArenaPackage.BuildFromLegacyPackageParallel(f.cold, 1)
        SyncArenaDeclarationsToColdPackage(arena, f.cold, f.builder)
        let types = arena.typeArena
        for (name in ["@first", "@second"]) {
            let fn = f.cold.TryGetGlobalFunc(name).getOrThrow()
            let gv = f.cold.TryGetGlobalVar(name).getOrThrow()
            @Expect(fn.TestAttr(Attribute.IMPORTED) && gv.TestAttr(Attribute.IMPORTED))
            @Expect(types.ImportFunctionDecl(fn), 0u32)
            @Expect(types.ImportGlobal(gv), 0u32)
            @Expect(arena.FindFunctionId(fn).isNone())
        }
        @Expect(types.FunctionCount(), 1u32)
        @Expect(types.GlobalCount(), 1u32)
    }

    @TestCase
    func shellBindingsRejectConflictsAndAllowAliases(): Unit {
        let f = ColdSyncFixture()
        let types = ChirTypeArena()
        let fa = types.AddFunction(FuncSlot())
        let fb = types.AddFunction(FuncSlot())
        let fn = f.builder.CreateFunction(f.signature, "fn")
        let fnAlias = f.builder.CreateFunction(f.signature, "fnAlias")
        types.BindFunctionShell(fn, fa)
        types.BindFunctionShell(fn, fa)
        types.BindFunctionShell(fnAlias, fa)
        @Expect(ArenaThrows<IllegalStateException>({ => let _ = types.BindFunctionShell(fn, fb) }))
        @Expect(types.ImportFunctionDecl(fn), fa)
        @Expect(types.ImportFunctionDecl(fnAlias), fa)

        let ga = types.AddGlobal(GlobalSlot())
        let gb = types.AddGlobal(GlobalSlot())
        let gv = f.builder.CreateGlobalVar(f.unit, "gv")
        let gvAlias = f.builder.CreateGlobalVar(f.unit, "gvAlias")
        types.BindGlobalShell(gv, ga)
        types.BindGlobalShell(gv, ga)
        types.BindGlobalShell(gvAlias, ga)
        @Expect(ArenaThrows<IllegalStateException>({ => let _ = types.BindGlobalShell(gv, gb) }))
        @Expect(types.ImportGlobal(gv), ga)
        @Expect(types.ImportGlobal(gvAlias), ga)

        let da = types.ReserveDefinition(DefSlot())
        let db = types.ReserveDefinition(DefSlot())
        let def = StructDef("sync", "S")
        let defAlias = StructDef("sync", "SAlias")
        types.BindDefShell(def, da)
        types.BindDefShell(def, da)
        types.BindDefShell(defAlias, da)
        @Expect(ArenaThrows<IllegalStateException>({ => let _ = types.BindDefShell(def, db) }))
        @Expect(types.ImportDefinition(def), da)
        @Expect(types.ImportDefinition(defAlias), da)

        let ta = types.ImportType(GenericType("A", "A"))
        let tb = types.ImportType(GenericType("B", "B"))
        let ty = GenericType("T", "T")
        let tyAlias = GenericType("T", "T")
        types.BindGenericType(ty, ta)
        types.BindGenericType(ty, ta)
        types.BindGenericType(tyAlias, ta)
        @Expect(ArenaThrows<IllegalStateException>({ => let _ = types.BindGenericType(ty, tb) }))
        @Expect(types.ImportType(ty), ta)
        @Expect(types.ImportType(tyAlias), ta)
    }

    @TestCase
    func importedOperandAliasesProjectIntoEmptyContext(): Unit {
        let f = ColdSyncFixture()
        let host = f.builder.CreateFunction(f.signature, "host")
        let group = f.builder.CreateBlockGroup(host)
        host.InitBody(group)
        let entry = f.builder.CreateBlock(group)
        for (name in ["first", "second"]) {
            let fn = f.builder.CreateFunction(f.signature, name, rawMangledName: "rawFn", packageName: "dep")
            fn.EnableAttr(Attribute.IMPORTED)
            let gv = f.builder.CreateGlobalVar(f.builder.context.GetRefTy(f.unit), name,
                rawMangledName: "rawGV", packageName: "dep")
            gv.EnableAttr(Attribute.IMPORTED)
            entry.AppendNonTerminatorExpression(f.builder.CreateApply(f.unit, fn, FuncCallContext(), entry))
            entry.AppendNonTerminatorExpression(f.builder.CreateLoad(f.unit, gv, entry))
        }
        entry.AppendTerminator(f.builder.CreateExit(None, entry))
        let arena = ChirArenaPackage.BuildFromLegacyPackageParallel(f.cold, 1)
        let fresh = ColdSyncFixture()
        let fnId = arena.typeArena.PreparedFunction(f.cold.TryGetGlobalFunc("@first").getOrThrow())
        let gvId = arena.typeArena.PreparedGlobal(f.cold.TryGetGlobalVar("@first").getOrThrow())
        var extra = WireDeclExtra()
        extra.features = arena.typeArena.StoreDeclarationIds([arena.typeArena.strings.Intern("feature")])
        extra.factory = arena.typeArena.strings.Intern("factory")
        arena.wireMetadata.funcs[fnId] = extra
        arena.wireMetadata.globals[gvId] = extra
        SyncArenaDeclarationsToColdPackage(arena, fresh.cold, fresh.builder)
        let fnAlias = fresh.cold.TryGetGlobalFunc("@second").getOrThrow()
        let gvAlias = fresh.cold.TryGetGlobalVar("@second").getOrThrow()
        for (clear in [false, true]) {
            if (clear) {
                arena.wireMetadata.funcs.remove(fnId)
                arena.wireMetadata.globals.remove(gvId)
                SyncArenaDeclarationsToColdPackage(arena, fresh.cold, fresh.builder)
            }
            for (name in ["@first", "@second"]) {
                let fn = fresh.cold.TryGetGlobalFunc(name).getOrThrow()
                let gv = fresh.cold.TryGetGlobalVar(name).getOrThrow()
                @Expect(fn.TestAttr(Attribute.IMPORTED) && gv.TestAttr(Attribute.IMPORTED))
                @Expect(arena.typeArena.ImportFunctionDecl(fn), fnId)
                @Expect(arena.typeArena.ImportGlobal(gv), gvId)
                let values: Array<GlobalValue> = [fn, gv]
                for (value in values) {
                    @Expect(value.GetFeatures().toArray(), if (clear) { Array<String>() } else { ["feature"] })
                    @Expect(value.GetAnnoInfo().GetAnnoFactoryFuncMangledName(), if (clear) { "none" } else { "factory" })
                }
            }
            @Expect(refEq(fnAlias, fresh.cold.TryGetGlobalFunc("@second").getOrThrow()))
            @Expect(refEq(gvAlias, fresh.cold.TryGetGlobalVar("@second").getOrThrow()))
            @Expect(fresh.cold.GetGlobalFunctionsRef().size, 3)
            @Expect(fresh.cold.GetGlobalVarsRef().size, 2)
        }
    }

    @TestCase
    func decodedDeclarationRetainsLaterParameterAnnotationAfterDetach(): Unit {
        let f = ColdSyncFixture()
        let ty = f.builder.context.GetInt64Ty()
        let sig = f.builder.context.GetFuncTy(ArrayList<Type>([ty, ty]), f.unit)
        let host = f.builder.CreateFunction(sig, "host", packageName: "sync")
        let first = f.builder.CreateParameter(ty, INVALID_LOCATION, host)
        let second = f.builder.CreateParameter(ty, INVALID_LOCATION, host)
        let helper = f.builder.CreateFunction(f.signature, "default", packageName: "sync")
        helper.SetParamDftValHostParam(first)
        let anno = CustomAnnoInstance("LaterParam", ArrayList<String>(), INVALID_LOCATION)
        second.SetAnnoInfo(AnnoInfo("none", ArrayList<CustomAnnoInstance>([anno])))
        try (buffer = ChirArenaSerializer.SerializeLegacyPackage(f.cold)) {
            let bytes = Array<UInt8>(buffer.size, { i => unsafe { buffer.GetBufferPointer().read(i) } })
            let arena = ChirArenaPackage.BuildFromWirePackage(CHIRDeserializer.DeserializeArena(bytes))
            let fresh = ColdSyncFixture()
            for (_ in 0..2) {
                SyncArenaDeclarationsToColdPackage(arena, fresh.cold, fresh.builder)
                let fn = fresh.cold.TryGetGlobalFunc("@host").getOrThrow()
                @Expect(!arena.HasBody(arena.typeArena.ImportFunctionDecl(fn)))
                @Expect(fn.GetParam(0).GetAnnoInfo().GetCustomAnnoInstances().isEmpty())
                let defaultFn = fresh.cold.TryGetGlobalFunc("@default").getOrThrow()
                @Expect(refEq(defaultFn.GetParamDftValHostParam().getOrThrow(), fn.GetParam(0)))
                let annotations = fn.GetParam(1).GetAnnoInfo().GetCustomAnnoInstances()
                @Assert(annotations.size, 1)
                @Expect(annotations[0].GetAnnoClassName(), "LaterParam")
            }
        }
    }

    @TestCase
    func resyncClearsMetadataAndRebuildsReferenceOnlyExtension(): Unit {
        let f = ColdSyncFixture()
        let ctx = f.builder.context
        let owner = f.builder.CreateStruct(INVALID_LOCATION, "S", "S", "sync", false)
        let ty = ctx.GetStructTy(owner, ArrayList<Type>())
        owner.SetType(ty)
        let ext = f.builder.CreateExtendDef("dep", "Ext")
        ext.EnableAttr(Attribute.IMPORTED)
        ext.SetExtendedType(ty)
        let fn = f.builder.CreateFunction(f.signature, "method")
        fn.SetOuterDeclaredOrExtendedDef(ext)
        let arena = BuildArenaPhase5BPackage(f.cold)
        let id = arena.typeArena.PreparedFunction(fn)
        var meta = arena.wireMetadata.funcs[id]
        meta.originalSig = arena.typeArena.ImportType(f.signature)
        meta.features = arena.typeArena.StoreDeclarationIds([arena.typeArena.strings.Intern("feature")])
        meta.factory = arena.typeArena.strings.Intern("factory")
        meta.annotations = arena.wireMetadata.annotations.Append([ArenaAnnotationSlot(CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 1)])
        arena.wireMetadata.funcs[id] = meta
        let fresh = ColdSyncFixture()
        SyncArenaDeclarationsToColdPackage(arena, fresh.cold, fresh.builder)
        let shell = fresh.cold.TryGetGlobalFunc("@method").getOrThrow()
        let target = fresh.cold.GetStructs()[0]
        @Assert(fresh.cold.GetAllExtendDef().isEmpty())
        @Assert(target.GetExtends().size, 1)
        @Assert(shell.originalLambdaInfo.isSome() && shell.GetNeverOverflowInfo())
        @Assert(shell.GetFeatures().toArray(), ["feature"])
        @Assert(shell.GetAnnoInfo().GetAnnoFactoryFuncMangledName(), "factory")
        for (remove in [false, true]) {
            arena.wireMetadata.funcs[id] = meta
            SyncArenaDeclarationsToColdPackage(arena, fresh.cold, fresh.builder)
            @Assert(shell.originalLambdaInfo.isSome() && shell.GetNeverOverflowInfo())
            if (remove) { arena.wireMetadata.funcs.remove(id) } else { arena.wireMetadata.funcs[id] = WireDeclExtra() }
            SyncArenaDeclarationsToColdPackage(arena, fresh.cold, fresh.builder)
            @Expect(refEq(shell, fresh.cold.TryGetGlobalFunc("@method").getOrThrow()))
            @Expect(target.GetExtends().size, 1)
            @Expect(refEq(target.GetExtends()[0], shell.GetParentCustomTypeDef().getOrThrow()))
            @Expect(shell.originalLambdaInfo.isNone() && !shell.GetNeverOverflowInfo())
            @Expect(shell.GetFeatures().isEmpty())
            @Expect(shell.GetAnnoInfo().GetAnnoFactoryFuncMangledName(), "none")
        }
    }

    @TestCase
    func wrapperLiteralBoxedFieldsAndErasuresUseSyncedShells(): Unit {
        let f = ColdSyncFixture()
        let ctx = f.builder.context
        let oldInit = f.LegacyFunction("obsolete")
        let scalar = f.builder.CreateGlobalVar(ctx.GetRefTy(ctx.GetInt64Ty()), "scalar", packageName: "sync")
        let erased = f.builder.CreateGlobalVar(f.unit, "erased", packageName: "sync")
        scalar.SetInitFunc(oldInit)
        let gone = f.builder.CreateClass(INVALID_LOCATION, "Gone", "Gone", "sync", true, false)
        let structDef = f.builder.CreateStruct(INVALID_LOCATION, "Rec", "Rec", "sync", false)
        let structTy = ctx.GetStructTy(structDef, ArrayList<Type>())
        structDef.SetType(structTy)
        structDef.AddInstanceVar(MemberVarInfo("field", structTy))
        let enumDef = f.builder.CreateEnum(INVALID_LOCATION, "E", "E", "sync", false, false)
        let enumTy = ctx.GetEnumTy(enumDef, ArrayList<Type>())
        enumDef.SetType(enumTy)
        enumDef.AddCtor(EnumCtorInfo("item", ArrayList<Type>([enumTy])))
        let arena = ChirArenaPackage.BuildFromLegacyPackageParallel(f.cold, 1)
        let types = arena.typeArena
        let deleted = types.ImportFunctionDecl(oldInit)
        var wrapper = types.ReadFunction(deleted)
        wrapper.name = types.strings.Intern("@wrapper")
        wrapper.sourceName = types.strings.Intern("wrapper")
        wrapper.linkageName = wrapper.sourceName
        wrapper.isCFFIWrapper = true
        wrapper.defined = false
        wrapper.linkage = UInt8(LinkageToInt(Linkage.INTERNAL))
        let wrapperId = types.AddFunction(wrapper)
        let scalarId = types.ImportGlobal(scalar)
        var literal = types.ReadGlobal(scalarId)
        literal.initializerKind = 1
        literal.initializer = types.ImportConstant(IntLiteral(ctx.GetInt64Ty(), 42u64))
        types.SetGlobal(scalarId, literal)
        var withInit = literal
        withInit.name = types.strings.Intern("@withInit")
        withInit.initializerKind = 2
        withInit.initializer = wrapperId
        types.AddGlobal(withInit)
        var tombstone = types.ReadFunction(deleted)
        tombstone.name = ARENA_INVALID_ID
        types.SetFunction(deleted, tombstone)
        var d = types.ReadDefinition(types.ImportDefinition(gone))
        d.name = ARENA_INVALID_ID
        types.SetDefinition(types.ImportDefinition(gone), d)
        let e = types.ImportGlobal(erased)
        var g = types.ReadGlobal(e)
        g.name = ARENA_INVALID_ID
        types.SetGlobal(e, g)
        let boxed = ctx.GetBoxTy(structTy)
        let fields = types.ReadDefinition(types.ImportDefinition(structDef)).members
        types.UpdateMemberType(types.DeclarationIdAt(fields, 0), types.ImportType(boxed))
        let enumId = types.ImportDefinition(enumDef)
        var enumRow = types.ReadDefinition(enumId)
        var ctor = types.ReadEnumConstructor(types.DeclarationIdAt(enumRow.constructors, 0))
        ctor.payloadTypes = types.StoreDeclarationIds([types.ImportType(ctx.GetBoxTy(enumTy))])
        enumRow.constructors = types.StoreDeclarationIds([types.AddEnumConstructor(ctor)])
        types.SetDefinition(enumId, enumRow)
        // An arena-only class can disappear before it ever acquired a legacy shell.
        let obsoleteClass = types.ReserveDefinition(DefSlot())
        var obsoleteType = TypeSlot()
        obsoleteType.kind = UInt8(TypeKindIndex(TypeKind.TYPE_CLASS))
        obsoleteType.defId = obsoleteClass
        let erasedTy = types.InternType(obsoleteType, [])
        var survivingSig = TypeSlot()
        survivingSig.kind = UInt8(TypeKindIndex(TypeKind.TYPE_FUNC))
        var survivor = FuncSlot()
        survivor.signature = types.InternType(survivingSig, [erasedTy])
        survivor.name = types.strings.Intern("@surviving")
        types.AddFunction(survivor)
        SyncArenaDeclarationsToColdPackage(arena, f.cold, f.builder)
        @Assert(f.cold.GetGlobalFuncsWithBody().isEmpty() && !arena.HasBody(deleted))
        @Assert(f.cold.TryGetGlobalFunc("@obsolete").isNone() && f.cold.TryGetClassDef("@Gone").isNone())
        @Assert(f.cold.TryGetGlobalVar("@erased").isNone())
        @Expect(f.cold.GetAllClassDef().isEmpty())
        @Expect(ctx.GetAllocatedClasses().toArray().any({ cls => types.BoundDefinition(cls) == Some(obsoleteClass) }))
        let fn = f.cold.TryGetGlobalFunc("@surviving").getOrThrow()
        let result = (fn.GetReturnType().getOrThrow() as ClassType).getOrThrow()
        @Expect(types.ImportDefinition(result.GetClassDef()), obsoleteClass)
        SyncArenaDeclarationsToColdPackage(arena, f.cold, f.builder)
        @Expect(refEq(fn.GetReturnType().getOrThrow(), result))
        @Assert(refEq(structDef.GetDirectInstanceVar(0).ty, boxed))
        @Assert(enumDef.GetCtor(0).payloadTypes[0] is BoxType)
        @Assert(scalar.GetInitFunc().isNone())
        @Assert((scalar.GetInitializer().getOrThrow() as IntLiteral).getOrThrow().GetUnsignedVal(), 42u64)
        let shell = f.cold.TryGetGlobalFunc("@wrapper").getOrThrow()
        @Assert(shell.IsCFFIWrapper() && shell.GetLinkage() == Linkage.INTERNAL)
        @Assert(shell.GetLinkTypeInfo() == BasicLinkage.INTERNAL)
        @Assert(refEq(f.cold.TryGetGlobalVar("@withInit").getOrThrow().GetInitFunc().getOrThrow(), shell))
    }
}
