package cjcj::chir.opt

import cjcj::chir.*
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::basic.DiagCategory
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.SourceManager as BasicSourceManager
import cjcj::basic.Linkage as BasicLinkage
import cjcj::option.GlobalOptions
import cjcj::utils.CFFI_FUNC_SUFFIX

@Test
class ArenaLoweringImportsAndChecksTest {
    @TestCase
    public func importedBodiesDetachAndGlobalUsesAreRebuilt(): Unit {
        let f = LoweringFixture()
        let (fn, body) = f.Define("importedBody")
        fn.EnableAttr(Attribute.IMPORTED)
        let global = f.b.Global(f.c.GetRefTy(f.c.GetInt64Ty()), "importedStorage")
        body.Store(f.Number(body, 17), global)
        f.Exit(body)
        let (user, entry) = f.Define("useImported")
        entry.Apply(f.c.GetUnitTy(), fn)
        f.Exit(entry)
        let arena = f.Finish()
        let old = LoweringBody(arena, fn)
        let count = old.ExprCount()
        ArenaReplaceSrcCodeImportedVal().Run(arena)
        let id = fn.id
        @Expect(arena.HasBody(id), false)
        @Expect(arena.typeArena.ReadFunction(id).defined, false)
        @Expect(old.Freeze(verify: true).ExprCount(), count)
        @Expect(arena.funcUses[id].size, 1)
        @Expect(arena.globalUses.contains(global), false)
        let verified = LoweringBody(arena, user).Freeze(verify: true)
        @Expect(LoweringKinds(verified, LoweringEntry(verified)), [ExprKindIndex(ExprKind.APPLY), ExprKindIndex(ExprKind.EXIT)])
    }

    @TestCase
    public func importedCleanupExportsRetainedDeclarationsAndDropsDeadRows(): Unit {
        let f = LoweringFixture()
        let (keep, keepEntry) = f.Define("retainImportedDeclaration")
        keep.EnableAttr(Attribute.IMPORTED)
        f.Exit(keepEntry)
        let (dead, deadEntry) = f.Define("deadLambda")
        dead.SetFuncKind(FuncKind.LAMBDA)
        f.Exit(deadEntry)
        let (initializer, initEntry) = f.Define("deadInitializer")
        initializer.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        f.Exit(initEntry)
        let global = f.b.Global(f.c.GetRefTy(f.c.GetInt64Ty()), "retainImportedGlobal")
        f.InitGlobal(global, initializer, constant: false, imported: true)
        let cls = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "DeadClass")
        f.b.SetNominalType(cls, f.c.GetClassTy(cls, []))
        let (method, methodEntry) = f.Define("deadMethod")
        f.Method(cls, method)
        f.Exit(methodEntry)
        let (_, userEntry) = f.Define("keepUser")
        for (callee in [keep, dead, initializer, method]) {
            userEntry.Apply(f.c.GetUnitTy(), callee)
        }
        f.Exit(userEntry)
        let original = f.Finish()
        for (pkg in [original, ChirArenaPackage.BuildFromWirePackage(LoweringRoundTrip(original.ToWirePackage()))]) {
            let wire = pkg.ToWirePackage()
            let deadId = LoweringFunctionNamed(wire, "deadLambda").FunctionId()
            ArenaReplaceSrcCodeImportedVal().Run(pkg, uselessClasses: wire.definitions, uselessLambda: [deadId])
            let out = LoweringRoundTrip(ArenaExportWirePackage(pkg))
            let keepRow = LoweringFunctionNamed(out, "retainImportedDeclaration")
            @Expect(keepRow.RootGroup(), ARENA_INVALID_ID)
            @Expect(out.functions.size, 2)
            @Expect(out.definitions.isEmpty())
            @Expect(out.types.ReadGlobal(out.globals[0]).initializerKind, 0u8)
            let surviving = LoweringFunctionNamed(out, "keepUser")
            @Expect(LoweringKinds(surviving, LoweringEntry(surviving)),
                [ExprKindIndex(ExprKind.APPLY), ExprKindIndex(ExprKind.EXIT)])
            @Expect(pkg.funcUses.contains(deadId), false)
        }
    }

    private func ImportedDefaultHostFixture(bodyless!: Bool = false): (ChirArenaPackage, FuncId) {
        let f = LoweringFixture()
        let int = f.c.GetInt64Ty()
        let signature = f.c.GetFuncTy([int, int], f.c.GetUnitTy())
        let host = f.b.Declare(signature, "importedDefaultHost", packageName: f.pkg.name)
        host.EnableAttr(Attribute.IMPORTED)
        if (!bodyless) { host.Group().Block().Exit() }
        let helpers = Array<FuncId>(2, { i =>
            let (helper, entry) = f.Define("defaultHelper${i}", result: Some(int))
            let result = entry.Allocate(f.c.GetRefTy(int), int)
            entry.group.ReturnSlot(result)
            entry.Store(f.Number(entry, i), result)
            entry.Exit()
            if (!bodyless) { host.body.SetParameterDefaultValue(host.Param(i).id, host.Ref(helper).id) }
            helper.id
        })
        var row = f.c.ReadFunction(host.id)
        row.defaultHelpers = f.c.StoreDeclarationIds(helpers)
        f.c.SetFunction(host.id, row)
        let pkg = f.Finish()
        let decl = LoweringFunctionNamed(ArenaExportWirePackage(pkg), "importedDefaultHost")
        let params = ArrayList<ValId>()
        for (i in 0..decl.ValueCount()) {
            let value = decl.ValueIdAt(i)
            if (ArenaValueTag(value) == ARENA_PARAMETER) { params.add(value) }
        }
        @Assert(params.size, helpers.size)
        for (i in 0..helpers.size) {
            let param = params[i]
            ArenaWireFixture.SetDefaultHost(pkg, helpers[i], host.id, param)
            let key = (UInt64(host.id) << 32) | UInt64(param)
            pkg.wireMetadata.params[key] = f.Instance("ParamAnno${i}")
        }
        return (pkg, host.id)
    }

    private func ExpectDetachedDefaultHostLinks(pkg: ChirArenaPackage): Unit {
        let original = LoweringFunctionNamed(ArenaExportWirePackage(pkg), "importedDefaultHost")
        @Assert(original.RootGroup() != ARENA_INVALID_ID)
        ArenaReplaceSrcCodeImportedVal().Run(pkg)
        @Expect(pkg.HasBody(original.FunctionId()), false)
        ExpectDefaultHostLinks(LoweringRoundTrip(ArenaExportWirePackage(pkg)))
    }

    private func ExpectDefaultHostLinks(out: ChirArenaWirePackage): Unit {
        let decl = LoweringFunctionNamed(out, "importedDefaultHost")
        @Assert(decl.RootGroup(), ARENA_INVALID_ID)
        for (i in 0..2) {
            let helper = LoweringFunctionNamed(out, "defaultHelper${i}").FunctionId()
            let extra = out.metadata.funcs[helper]
            let param = extra.hostParam
            @Expect(extra.hostFunc, decl.FunctionId())
            @Expect(decl.ReadValue(param).meta, UInt32(i))
            @Expect(decl.ParameterDefault(param), helper)
            let key = (UInt64(decl.FunctionId()) << 32) | UInt64(param)
            let annotations = out.metadata.Anno(out.types, out.metadata.params[key]).GetCustomAnnoInstances()
            @Assert(annotations.size, 1)
            @Expect(annotations[0].GetAnnoClassName(), "ParamAnno${i}")
        }
    }

    @TestCase
    public func cleanupImportedFunctionWithDefaultHelperRemapsHostParamAcrossCR01(): Unit {
        let (pkg, _) = ImportedDefaultHostFixture()
        let decoded = LoweringRoundTrip(ArenaExportWirePackage(pkg))
        ExpectDetachedDefaultHostLinks(ChirArenaPackage.BuildFromWirePackage(decoded))
    }

    @TestCase
    public func cleanupDirectImportedFunctionWithDefaultHelperPreservesReverseHostLink(): Unit {
        let (pkg, _) = ImportedDefaultHostFixture()
        ExpectDetachedDefaultHostLinks(pkg)
    }

    @TestCase
    public func bodylessDeclaredImportedHostPreservesPhysicalParamAnnotationsAcrossCR01(): Unit {
        let (pkg, id) = ImportedDefaultHostFixture(bodyless: true)
        @Assert(!pkg.HasBody(id))
        let wire = ArenaExportWirePackage(pkg)
        let decl = LoweringFunctionNamed(wire, "importedDefaultHost")
        for (i in 0..2) {
            let helper = LoweringFunctionNamed(wire, "defaultHelper${i}").FunctionId()
            let param = wire.metadata.funcs[helper].hostParam
            @Expect(ArenaValueIndex(param), UInt32(2 * i))
            @Expect(decl.ParameterDefault(param), helper)
        }
        ExpectDefaultHostLinks(LoweringRoundTrip(wire))
    }

    @TestCase
    public func eraseDebugMatchesLegacyAndKeepsRuntimeParameter(): Unit {
        let f = LoweringFixture()
        let (fn, entry) = f.Define("debugValues", parameters: [f.c.GetInt64Ty()])
        let constant = f.Number(entry, 23)
        let global = f.b.Global(f.c.GetRefTy(f.c.GetInt64Ty()), "globalDebug")
        entry.Debug(f.c.GetUnitTy(), constant, "constant")
        entry.Debug(f.c.GetUnitTy(), fn.Global(global), "global")
        entry.Debug(f.c.GetUnitTy(), fn.Param(0), "parameter")
        f.Exit(entry)
        let arena = f.Finish()
        ArenaEraseDebugExpr().RunOnPackage(arena)
        let body = LoweringBody(arena, fn).Freeze(verify: true)
        @Expect(LoweringKinds(body, LoweringEntry(body)), [ExprKindIndex(ExprKind.CONSTANT),
            ExprKindIndex(ExprKind.DEBUGEXPR), ExprKindIndex(ExprKind.EXIT)])
        let param = body.IdAt(ArenaSpan(start: body.ReadGroup(body.RootGroup()).paramStart, len: 1), 0)
        @Expect(body.GetDebugExpr(param) != ARENA_INVALID_ID, true)
    }

    @TestCase
    public func cffiWrapsAddressUsesAndRetainsDirectCallee(): Unit {
        let f = LoweringFixture()
        let (raw, ret) = f.Define("cExport", cfunc: true)
        raw.SetLinkTypeInfo(BasicLinkage.EXTERNAL)
        f.Exit(ret)
        let (user, entry) = f.Define("cffiUser")
        entry.Apply(f.c.GetUnitTy(), raw)
        entry.Debug(f.c.GetUnitTy(), entry.group.fn.Ref(raw), "address")
        f.Exit(entry)
        let arena = f.Finish()
        ArenaCFFIFuncWrapper().RunOnPackage(arena)
        let body = LoweringBody(arena, user).Freeze(verify: true)
        let rawId = raw.id
        let apply = body.ReadBlock(LoweringEntry(body)).firstExpr
        @Expect(body.ReadValue(body.Operand(apply, 0)).meta, rawId)
        let debug = body.ReadLink(apply).next
        let wrapper = body.ReadValue(body.Operand(debug, 0)).meta
        @Expect(wrapper != rawId, true)
        @Expect(arena.typeArena.ReadFunction(wrapper).isCFFIWrapper, true)
        @Expect(arena.typeArena.ReadFunction(rawId).attrBits & ArenaAttr(Attribute.NO_INLINE), ArenaAttr(Attribute.NO_INLINE))
        let wrapped = arena.GetBody(wrapper).getOrThrow().Freeze(verify: true)
        @Expect(LoweringKinds(wrapped, LoweringEntry(wrapped)),
            [ExprKindIndex(ExprKind.APPLY), ExprKindIndex(ExprKind.ALLOCATE),
                ExprKindIndex(ExprKind.STORE), ExprKindIndex(ExprKind.EXIT)])
        @Expect(arena.funcUses[rawId].size, 2)
    }

    @TestCase
    public func cffiDefaultEntryKeepsInternalDirectCalleeUnwrapped(): Unit {
        let f = LoweringFixture()
        let (raw, rawEntry) = f.Define("internalC", cfunc: true)
        raw.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        f.Exit(rawEntry)
        let (_, entry) = f.Define("callInternalC")
        entry.Apply(f.c.GetUnitTy(), raw)
        f.Exit(entry)
        let pkg = f.Finish()
        let count = pkg.typeArena.FunctionCount()
        pkg.EnsureGlobalUses(jobs: 2)
        let rawId = raw.id
        let uses = pkg.funcUses[rawId]
        ArenaCFFIFuncWrapper().RunOnPackage(pkg, jobs: 2)
        @Expect(pkg.typeArena.FunctionCount(), count)
        pkg.EnsureGlobalUses(jobs: 2)
        @Expect(refEq(uses, pkg.funcUses[rawId]))
    }

    @TestCase
    public func cffiLambdaRetainsOriginalSignatureAndInternalLinkageAcrossCR01(): Unit {
        let f = LoweringFixture()
        let captured = f.c.GetInt64Ty()
        let (raw, rawEntry) = f.Define("liftedC" + CFFI_FUNC_SUFFIX, parameters: [captured], cfunc: true)
        raw.SetFuncKind(FuncKind.LAMBDA)
        raw.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        f.OriginalLambda(raw, f.c.GetFuncTy([], f.c.GetUnitTy(), isCFunc: true))
        f.Exit(rawEntry)
        let (_, entry) = f.Define("takeCAddress")
        entry.Debug(f.c.GetUnitTy(), entry.group.fn.Ref(raw), "address")
        f.Exit(entry)
        let imported = f.Finish()
        let decoded = LoweringRoundTrip(ArenaExportWirePackage(imported))
        let pkg = ChirArenaPackage.BuildFromWirePackage(decoded)
        ArenaCFFIFuncWrapper().RunOnPackage(pkg)
        let result = LoweringRoundTrip(ArenaExportWirePackage(pkg))
        let wrappers = ArrayList<FuncId>()
        for (fn in result.functions) {
            if (result.types.ReadFunction(fn.FunctionId()).isCFFIWrapper) { wrappers.add(fn.FunctionId()) }
        }
        @Assert(wrappers.size, 1)
        let wrapper = result.types.ReadFunction(wrappers[0])
        let extra = result.metadata.funcs[wrappers[0]]
        @Expect(wrapper.kind, UInt8(FuncKindIndex(FuncKind.LAMBDA)))
        @Expect(wrapper.linkage, UInt8(LinkageToInt(Linkage.INTERNAL)))
        @Assert(extra.originalSig != ARENA_INVALID_ID)
        @Expect(result.types.ReadType(extra.originalSig).argLen, 1u32)
        @Expect(result.types.ReadType(wrapper.signature).argLen, 2u32)
    }

    @TestCase
    public func rawCLambdaPreservesOriginalLambdaInfoAcross5BRoundTrip(): Unit {
        let f = LoweringFixture()
        let name = "liftedRaw" + CFFI_FUNC_SUFFIX
        let (raw, block) = f.Define(name, parameters: [f.c.GetInt64Ty()], cfunc: true)
        raw.SetFuncKind(FuncKind.LAMBDA)
        var rawRow = f.c.ReadFunction(raw.id)
        rawRow.genericParams = f.c.StoreDeclarationIds([f.c.InternGenericType("Lifted", "Lifted")])
        f.c.SetFunction(raw.id, rawRow)
        let original = f.c.InternGenericType("Original", "Original")
        let signature = f.c.GetFuncTy([original], f.c.GetUnitTy(), isCFunc: true)
        f.OriginalLambda(raw, signature, generics: [original])
        f.Exit(block)
        let before = ArenaExportWirePackage(f.Finish())
        for (wire in [before, LoweringRoundTrip(before)]) {
            let id = LoweringFunctionNamed(wire, name).FunctionId()
            let extra = wire.metadata.funcs[id]
            @Expect(wire.types.ReadString(extra.originalName), "sourceLambda")
            @Assert(extra.originalGenerics.len, 1u32)
            let generic = wire.types.DeclarationIdAt(extra.originalGenerics, 0)
            let lowered = wire.types.DeclarationIdAt(wire.types.ReadFunction(id).genericParams, 0)
            @Expect(generic != lowered)
            @Expect(wire.types.TypeArgument(extra.originalSig, 0), generic)
            @Expect(wire.types.ReadType(extra.originalSig).flags & 2u16, 2u16)
        }
    }

    @TestCase
    public func annotationTargetPresenceSurvivesRoundTrip(): Unit {
        for (specified in [false, true]) {
            CheckAnnotationTargetPresence(specified)
        }
    }

    private func CheckAnnotationTargetPresence(specified: Bool): Unit {
        let f = LoweringFixture()
        let annotation = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "Allowed", source: "Allowed")
        f.b.SetNominalType(annotation, f.c.GetClassTy(annotation, []))
        f.Targets(annotation, if (specified) { Some(Array<GlobalId>()) } else { None })
        let (fn, entry) = f.Define("annotated")
        let sources = BasicSourceManager()
        let path = "annotation_targets.cj"
        let file = UInt32(sources.AddSource(path, "@Allowed func annotated() {}"))
        let loc = DebugLocation(path, file, Position(1, 1), Position(1, 9))
        f.pkg.wireMetadata.funcs[fn.id] = f.Instance("Allowed", loc: loc)
        f.Exit(entry)
        let pkg = f.Finish()
        let decoded = ChirArenaPackage.BuildFromWirePackage(LoweringRoundTrip(ArenaExportWirePackage(pkg)))
        for (current in [pkg, decoded]) {
            let diag = BasicDiagnosticEngine()
            diag.SetSourceManager(sources)
            @Expect(ArenaAnnotationChecker(current, diag).Run(), !specified)
        }
        LoweringBody(pkg, fn).Freeze(verify: true)
    }

    private func ParameterOnlyAnnotationFixture(): LoweringFixture {
        let f = LoweringFixture()
        let kinds = f.b.Nominal(CustomDefKind.TYPE_ENUM, "std.core", "AnnotationKind", source: "AnnotationKind")
        f.DefAttr(kinds, Attribute.IMPORTED)
        let kind = f.c.GetEnumTy(kinds, [])
        f.b.SetNominalType(kinds, kind)
        f.Constructor(kinds, "Parameter", [])
        let annotation = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "ParameterOnly", source: "ParameterOnly")
        f.b.SetNominalType(annotation, f.c.GetClassTy(annotation, []))
        let (initializer, entry) = f.Define("initAnnotationTarget")
        let target = f.b.Global(f.c.GetRefTy(kind), "annotationTarget")
        f.InitGlobal(target, initializer, constant: false)
        f.Targets(annotation, [target])
        let selector = entry.Int(f.c.GetUInt32Ty(), 0)
        let cast = entry.emit.CreateClassStaticCast(kind, selector, entry.id)
        entry.Store(cast, target)
        f.Exit(entry)
        return f
    }

    @TestCase
    public func annotationCheckerReportsParameterOnlyAnnotationOnFunctionAcrossImports(): Unit {
        let f = ParameterOnlyAnnotationFixture()
        let (fn, block) = f.Define("badAnnotationTarget", parameters: [f.c.GetInt64Ty()])
        let sources = BasicSourceManager()
        let path = "lowering_annotation.cj"
        let file = UInt32(sources.AddSource(path, "@ParameterOnly func annotated() {}"))
        let loc = DebugLocation(path, file, Position(1, 1), Position(1, 15))
        let instance = f.Instance("ParameterOnly", loc: loc)
        f.pkg.wireMetadata.funcs[fn.id] = instance
        f.pkg.wireMetadata.params[(UInt64(fn.id) << 32) | UInt64(fn.Param(0).id)] = instance
        f.Exit(block)
        let imported = f.Finish()
        let decoded = ChirArenaPackage.BuildFromWirePackage(LoweringRoundTrip(ArenaExportWirePackage(imported)))
        for (pkg in [imported, decoded]) {
            let diag = BasicDiagnosticEngine()
            diag.SetSourceManager(sources)
            @Expect(ArenaAnnotationChecker(pkg, diag).Run(), false)
            @Expect(diag.GetErrorCount(), 1)
            let reports = diag.GetCategoryDiagnostic(DiagCategory.CHIR)
            @Assert(reports.size, 1)
            @Expect(reports[0].GetBegin(), ToRangeIfNotZero(loc)[1].begin)
        }
    }

    @TestCase
    public func boxRecursiveEnumCtorPreservesIllegalAnnotationDiagnosticAndExport(): Unit {
        let f = ParameterOnlyAnnotationFixture()
        let recursive = f.b.Nominal(CustomDefKind.TYPE_ENUM, f.pkg.name, "Recursive", source: "Recursive")
        let enumType = f.c.GetEnumTy(recursive, [])
        f.b.SetNominalType(recursive, enumType)
        let sources = BasicSourceManager()
        let path = "lowering_recursive_enum.cj"
        let file = UInt32(sources.AddSource(path, "@ParameterOnly Next(Recursive)"))
        let loc = DebugLocation(path, file, Position(1, 1), Position(1, 15))
        let annotation = f.Instance("ParameterOnly", loc: loc, args: ["argument"])
        f.Constructor(recursive, "Next", [enumType], annotation: annotation)
        let imported = f.Finish()
        let pkg = ChirArenaPackage.BuildFromWirePackage(LoweringRoundTrip(ArenaExportWirePackage(imported)))
        let constructor = { current: ChirArenaPackage =>
            let types = current.typeArena
            for (id in current.definitions) {
                let def = types.ReadDefinition(id)
                if (types.ReadString(def.sourceName) == "Recursive") { return types.DeclarationIdAt(def.constructors, 0) }
            }
            throw IllegalArgumentException("missing recursive enum")
        }
        let before = constructor(pkg)
        @Assert(pkg.wireMetadata.ctors[before].instances.len, 1u32)
        ArenaBoxRecursionValueType().RunOnPackage(pkg)
        @Assert(before != constructor(pkg))
        let signature = pkg.typeArena.ReadEnumConstructor(constructor(pkg)).signature
        let payloadType = pkg.typeArena.TypeArgument(signature, 0)
        @Expect(ArenaTypeIs(pkg.typeArena, ArenaStripRefs(pkg.typeArena, payloadType), TypeKind.TYPE_BOXTYPE))
        let boxed = constructor(pkg)
        ArenaBoxRecursionValueType().RunOnPackage(pkg)
        @Expect(constructor(pkg), boxed)
        for (current in [pkg, ChirArenaPackage.BuildFromWirePackage(LoweringRoundTrip(ArenaExportWirePackage(pkg)))]) {
            let diag = BasicDiagnosticEngine()
            diag.SetSourceManager(sources)
            @Expect(ArenaAnnotationChecker(current, diag).Run(), false)
            let reports = diag.GetCategoryDiagnostic(DiagCategory.CHIR)
            @Assert(reports.size, 1)
            @Expect(reports[0].GetBegin(), ToRangeIfNotZero(loc)[1].begin)
            let extra = current.wireMetadata.ctors[constructor(current)]
            let instances = current.wireMetadata.Anno(current.typeArena, extra).GetCustomAnnoInstances()
            @Assert(instances.size, 1)
            @Expect(instances[0].GetArgValues().toArray(), ["argument"])
        }
    }

    @TestCase
    public func sanitizerStringEqualityTracesOnlyCommonBytes(): Unit {
        let f = LoweringFixture()
        let def = f.b.Nominal(CustomDefKind.TYPE_STRUCT, "std.core", "String", source: "String")
        let stringTy = f.c.GetStructTy(def, [])
        f.b.SetNominalType(def, stringTy)
        let dataTy = f.c.GetRefTy(f.c.GetRawArrayTy(f.c.GetUInt8Ty(), 1))
        let sizeTy = f.c.GetUInt32Ty()
        f.b.Field(def, "data", dataTy)
        f.b.Field(def, "start", sizeTy)
        f.b.Field(def, "size", sizeTy)
        let equals = f.b.Declare(f.c.GetFuncTy([stringTy, stringTy], f.c.GetBoolTy()), "stringEquals",
            srcCodeIdentifier: "==", packageName: "std.core")
        let (fn, entry) = f.Define("compareStrings", parameters: [dataTy, dataTy])
        let slice = { index: Int64, size: Int64 =>
            entry.emit.CreateTuple(stringTy, [fn.Param(index), entry.Int(sizeTy, index + 3),
                entry.Int(sizeTy, size)], entry.id)
        }
        let cases = [(2, 1, 1), (1, 2, 1), (7, 7, 7), (0, 4, 0), (4, 0, 0), (4294967295, 1, 1)]
        let calls = ArrayList<ExprId>()
        for ((left, right, _) in cases) {
            let call = entry.Apply(f.c.GetBoolTy(), equals, args: [slice(0, left), slice(1, right)])
            calls.add(fn.emit.DefExpr(call))
        }
        f.Exit(entry)
        let pkg = f.Finish()
        let options = GlobalOptions()
        options.sancovOption.traceMemCmp = true
        @Assert(ArenaSanitizerCoverage(options).RunOnPackage(pkg, BasicDiagnosticEngine()))
        let body = LoweringBody(pkg, fn)
        body.Freeze(verify: true)
        let facts = ArenaConstAnalysis(body)
        for (i in 0..cases.size) {
            let hook = body.ReadLink(calls[i]).prev
            @Assert(ArenaKind(body, hook) == ExprKind.APPLY)
            let callee = body.ReadValue(body.Operand(hook, 0)).meta
            @Expect(ArenaSymbolName(f.c, f.c.ReadFunction(callee).name), "__cj_sanitizer_weak_hook_memcmp")
            let size = body.Operand(hook, 3)
            @Expect(body.ReadValue(size).typeId, sizeTy)
            @Assert(facts.Value(size).IsConstant())
            @Expect(facts.Value(size).value, UInt64(cases[i][2]))
        }
    }

    @TestCase
    public func sanitizerStackDepthInstrumentsFunctionEntry(): Unit {
        let f = LoweringFixture()
        let (fn, entry) = f.Define("stackProbe")
        f.Exit(entry)
        f.c.SetPackageInitFuncIds(fn.id, f.pkg.literalInit)
        let pkg = f.Finish()
        let options = GlobalOptions()
        options.sancovOption.stackDepth = true
        @Expect(ArenaSanitizerCoverage(options).RunOnPackage(pkg, BasicDiagnosticEngine()), true)
        let body = LoweringBody(pkg, fn).Freeze(verify: true)
        @Expect(LoweringKinds(body, LoweringEntry(body)), [ExprKindIndex(ExprKind.APPLY), ExprKindIndex(ExprKind.EXIT)])
        let call = body.ReadBlock(LoweringEntry(body)).firstExpr
        let callee = body.ReadValue(body.Operand(call, 0)).meta
        @Expect(ArenaSymbolName(pkg.typeArena, pkg.typeArena.ReadFunction(callee).name), "__cj_sancov_update_stack_depth")
    }

    @TestCase
    public func sanitizerCountersHaveInitializerBodies(): Unit {
        let f = LoweringFixture()
        let (fn, entry) = f.Define("instrumented")
        f.Exit(entry)
        let (packageInit, block) = f.Define("packageInit")
        packageInit.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        let flag = f.b.Global(f.c.GetRefTy(f.c.GetBoolTy()), GV_PKG_INIT_ONCE_FLAG,
            srcCodeIdentifier: GV_PKG_INIT_ONCE_FLAG)
        let yes = block.BoolConst(true)
        block.Store(yes, flag)
        f.Exit(block)
        f.c.SetPackageInitFuncIds(packageInit.id, f.pkg.literalInit)
        let arena = f.Finish()
        let options = GlobalOptions()
        options.sancovOption.inline8bitCounters = true
        options.sancovOption.inlineBoolFlag = true
        options.sancovOption.tracePCGuard = true
        @Expect(ArenaSanitizerCoverage(options).RunOnPackage(arena, BasicDiagnosticEngine()), true)
        let actual = LoweringBody(arena, fn).Freeze(verify: true)
        @Expect(actual.ReadBlock(LoweringEntry(actual)).exprCount > 1)
        let initialize = LoweringBody(arena, packageInit).Freeze(verify: true)
        @Expect(initialize.ReadBlock(LoweringEntry(initialize)).exprCount > 3)
        @Expect(arena.globals.size, 4)
        for (id in arena.globals) {
            let row = arena.typeArena.ReadGlobal(id)
            if (id == flag) { continue }
            let body = arena.GetBody(row.initializer).getOrThrow().Freeze(verify: true)
            @Expect(LoweringKinds(body, LoweringEntry(body)).contains(ExprKindIndex(ExprKind.APPLY)))
        }
    }

    @TestCase
    public func sanitizerExportsCounterAddedToCR01Package(): Unit {
        let f = LoweringFixture()
        let (_, entry) = f.Define("wireInstrumented")
        f.Exit(entry)
        let (initializer, block) = f.Define("packageInit")
        let flag = f.b.Global(f.c.GetRefTy(f.c.GetBoolTy()), GV_PKG_INIT_ONCE_FLAG,
            srcCodeIdentifier: GV_PKG_INIT_ONCE_FLAG)
        let yes = block.BoolConst(true)
        block.Store(yes, flag)
        f.Exit(block)
        f.c.SetPackageInitFuncIds(initializer.id, f.pkg.literalInit)
        let decoded = LoweringRoundTrip(f.Finish().ToWirePackage())
        let pkg = ChirArenaPackage.BuildFromWirePackage(decoded)
        let options = GlobalOptions()
        options.sancovOption.tracePCGuard = true
        @Assert(ArenaSanitizerCoverage(options).RunOnPackage(pkg, BasicDiagnosticEngine()))
        let out = LoweringRoundTrip(ArenaExportWirePackage(pkg))
        @Expect(out.globals.size, decoded.globals.size + 1)
        let body = LoweringFunctionNamed(out, "wireInstrumented").Freeze(verify: true)
        let counter = out.globals[1]
        let row = out.types.ReadGlobal(counter)
        @Expect(ArenaSymbolName(out.types, row.name), "sancov$_pc_guard")
        @Expect(row.initializerKind, 2u8)
        let exported = ChirArenaPackage.BuildFromWirePackage(out)
        exported.RebuildGlobalUses()
        @Expect(exported.globalUses[counter].any({ use => use[0] == body.FunctionId() }))
    }

    @TestCase
    public func runtimeCheckersFollowDirectCallsAndDeduplicateReports(): Unit {
        let f = LoweringFixture()
        let (root, block) = f.Define("constrained")
        let (callee, entry) = f.Define("callee")
        root.EnableAttr(Attribute.NO_HEAP_ALLOC)
        root.EnableAttr(Attribute.NO_WRITE_BARRIER_REC)
        block.Apply(f.c.GetUnitTy(), callee)
        let cycle = entry.Apply(f.c.GetUnitTy(), root)
        let sources = BasicSourceManager()
        let path = "arena_runtime_checks.cj"
        let file = UInt32(sources.AddSource(path, "constrained()"))
        let loc = DebugLocation(path, file, Position(1, 1), Position(1, 14))
        entry.Locate(cycle, loc)
        root.SetLocation(loc)
        var rootRow = f.c.ReadFunction(root.id)
        rootRow.propLoc = f.c.EncodeFunctionLocation(loc)
        f.c.SetFunction(root.id, rootRow)
        callee.SetLocation(loc)
        var calleeRow = f.c.ReadFunction(callee.id)
        calleeRow.propLoc = f.c.EncodeFunctionLocation(loc)
        f.c.SetFunction(callee.id, calleeRow)
        let (unrelated, other) = f.Define("unrelated")
        f.Exit(other)
        f.Exit(block)
        f.Exit(entry)
        let arena = f.Finish()
        let body = LoweringBody(arena, callee).Freeze(verify: true)
        let id = callee.id
        let outside = unrelated.id
        let expr = body.ReadBlock(LoweringEntry(body)).firstExpr
        let arenaDiag = BasicDiagnosticEngine()
        arenaDiag.SetSourceManager(sources)
        let arenaHeap = ArenaNoHeapAllocChecker(arenaDiag)
        arenaHeap.RunOnPackage(arena)
        let arenaBarrierDiag = BasicDiagnosticEngine()
        arenaBarrierDiag.SetSourceManager(sources)
        let arenaBarrier = ArenaNoWriteBarrierRecChecker(arenaBarrierDiag)
        arenaBarrier.RunOnPackage(arena)
        for (_ in 0..2) {
            arenaHeap.CheckFunction(id, Some(expr), "allocation")
            arenaBarrier.CheckFunction(id, Some(expr))
        }
        arenaHeap.CheckFunction(outside, None, "allocation")
        arenaBarrier.CheckFunction(outside, None)
        @Expect(arenaDiag.GetErrorCount(), 1)
        @Expect(arenaBarrierDiag.GetErrorCount(), 1)
    }

    @TestCase
    public func runtimeCheckersSkipDeclarationOnlyCalleesAndSortDeferredSitesByLocation(): Unit {
        let f = LoweringFixture()
        let (root, entry) = f.Define("runtimeRoot")
        root.EnableAttr(Attribute.NO_HEAP_ALLOC)
        root.EnableAttr(Attribute.NO_WRITE_BARRIER_REC)
        let signature = f.c.GetFuncTy([], f.c.GetUnitTy())
        let declaration = f.b.Declare(signature, "declarationOnly", packageName: f.pkg.name)
        declaration.EnableAttr(Attribute.FAST_NATIVE)
        let (leaf, block) = f.Define("runtimeLeaf")
        let sources = BasicSourceManager()
        let path = "lowering_runtime.cj"
        let file = UInt32(sources.AddSource(path, "one\ntwo\nthree\nfour\nfive\n"))
        let loc = DebugLocation(path, file, Position(1, 1), Position(1, 2))
        for (fn in [root, leaf, declaration]) {
            fn.SetLocation(loc)
            var fnRow = f.c.ReadFunction(fn.id)
            fnRow.propLoc = f.c.EncodeFunctionLocation(loc)
            f.c.SetFunction(fn.id, fnRow)
        }
        leaf.Annotate(CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING,
            f.c.EncodeFunctionLocation(DebugLocation(path, file, Position(4, 1), Position(4, 2))))
        for (callee in [declaration, leaf]) {
            entry.Apply(f.c.GetUnitTy(), callee)
        }
        let later = block.Int(f.c.GetInt64Ty(), 1)
        block.Locate(later, DebugLocation(path, file, Position(2, 1), Position(2, 2)))
        block.body.SetExprAnnotations(block.emit.DefExpr(later), [ArenaAnnotationSlot(
            CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING, block.emit.Encode(DebugLocation(path, file, Position(5, 1), Position(5, 2))))])
        let earlier = block.Int(f.c.GetInt64Ty(), 2)
        block.Locate(earlier, DebugLocation(path, file, Position(3, 1), Position(3, 2)))
        f.Exit(entry)
        f.Exit(block)
        let imported = f.Finish()
        let decoded = LoweringRoundTrip(ArenaExportWirePackage(imported))
        let rootId = LoweringFunctionNamed(decoded, "runtimeRoot").FunctionId()
        var decodedRoot = decoded.types.ReadFunction(rootId)
        // CR01 serializes only FAST_NATIVE from the high function attributes.
        decodedRoot.attrHigh |= ArenaAttr(Attribute.NO_HEAP_ALLOC) | ArenaAttr(Attribute.NO_WRITE_BARRIER_REC)
        decoded.types.SetFunction(rootId, decodedRoot)
        for (pkg in [imported, ChirArenaPackage.BuildFromWirePackage(decoded)]) {
            let wire = pkg.ToWirePackage()
            let body = LoweringFunctionNamed(wire, "runtimeLeaf")
            let id = body.FunctionId()
            let declId = LoweringFunctionNamed(wire, "declarationOnly").FunctionId()
            let first = body.ReadBlock(LoweringEntry(body)).firstExpr
            let second = body.ReadLink(first).next
            let heapDiag = BasicDiagnosticEngine()
            heapDiag.SetSourceManager(sources)
            let heap = ArenaNoHeapAllocChecker(heapDiag)
            let barrierDiag = BasicDiagnosticEngine()
            barrierDiag.SetSourceManager(sources)
            let barrier = ArenaNoWriteBarrierRecChecker(barrierDiag)
            heap.RunOnPackage(pkg)
            barrier.RunOnPackage(pkg)
            heap.BeginDeferredReports()
            barrier.BeginDeferredReports()
            heap.CheckFunction(declId, None, "allocation")
            barrier.CheckFunction(declId, None)
            heap.CheckFunction(id, None, "allocation")
            barrier.CheckFunction(id, None)
            for (site in [first, second]) {
                heap.CheckFunction(id, Some(site), "allocation")
                barrier.CheckFunction(id, Some(site))
            }
            heap.FlushDeferredReports()
            barrier.FlushDeferredReports()
            for (diag in [heapDiag, barrierDiag]) {
                @Expect(diag.GetErrorCount(), 3)
                let reports = diag.GetCategoryDiagnostic(DiagCategory.CHIR)
                @Expect(reports.map({ report => report.GetBegin().line }), [5i64, 4i64, 3i64])
            }
        }
    }
}
