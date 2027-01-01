package cjcj::frontend

import cjcj::ast.Package as ASTPackage
import cjcj::basic.Linkage as BasicLinkage
import cjcj::basic.LinkageToInt
import cjcj::chir.{ARENA_FUNCTION, ARENA_INVALID_ID, ARENA_PARAMETER, ArenaExtensions, ArenaPhase5BWirePackage,
    ArenaValueTag, ArenaWireFixture, AttributeIndex, ChirArenaPackage, ChirArenaVerifier, ChirArenaWirePackage,
    ChirFuncArena, ChirTypeArena, ChirTypeId, CustomDefKind, CustomDefKindIndex, DebugLocation, DefSlot, ExprKind,
    FuncId, FuncSlot, GlobalId, GlobalSlot, ToCHIRPhase, ToCHIRPhaseIndex, ValId}
import cjcj::chir.ser.{ChirArenaDeserializer, ChirArenaSerializer}
import cjcj::chir.Attribute as ChirAttribute
import cjcj::chir.Position as ChirPosition
import cjcj::meta_transformation.{ChirArenaFuncRef, MetaTransform}
import cjcj::option.{CandidateEmitCHIRPhase, TempFileManager}
import std.collection.{ArrayList}
import std.fs.{Directory, File, exists, removeIfExists}
import std.unittest.*
import std.unittest.testmacro.*

private class PluginBodyProbe <: MetaTransform<ChirArenaFuncRef> {
    let names = ArrayList<String>()

    public init() { super() }

    public func Run(fn: ChirArenaFuncRef): Unit {
        let types = fn.pkg.typeArena
        names.add(types.ReadString(types.ReadFunction(fn.funcId).name))
    }
}

private class SplitPluginEntry <: MetaTransform<ChirArenaFuncRef> {
    public init() { super() }

    public func Run(fn: ChirArenaFuncRef): Unit {
        let body = fn.pkg.GetBody(fn.funcId).getOrThrow()
        let group = body.RootGroup()
        let entry = body.ReadGroup(group).entry
        let target = body.CreateBlock(group)
        body.RemoveExpr(body.ReadBlock(entry).lastExpr)
        body.AppendExpr(entry, ExprKind.GOTO, [body.ReadBlock(target).value])
        body.AppendExpr(target, ExprKind.EXIT, [])
    }
}

private class PluginPackageProbe <: MetaTransform<ChirArenaPackage> {
    private let check: (ChirArenaPackage) -> Unit
    var ran = false

    public init(check: (ChirArenaPackage) -> Unit) {
        super()
        this.check = check
    }

    public func Run(pkg: ChirArenaPackage): Unit {
        check(pkg)
        ran = true
    }
}

private class EditPluginPackage <: MetaTransform<ChirArenaPackage> {
    let invalid: Bool
    var edited = false

    public init(invalid: Bool) {
        super()
        this.invalid = invalid
    }

    public func Run(pkg: ChirArenaPackage): Unit {
        let types = pkg.typeArena
        var fn = types.ReadFunction(pkg.initFunc)
        fn.sourceName = types.strings.Intern("editedInit")
        types.SetFunction(pkg.initFunc, fn)
        let id = pkg.globals[0]
        var global = types.ReadGlobal(id)
        // Replace the initializer through the body directory alone.
        pkg.DetachBody(global.initializer)
        var added = FuncSlot()
        added.name = types.strings.Intern("@pluginInit")
        added.signature = fn.signature
        added.packageName = fn.packageName
        let newId = types.AddFunction(added)
        let initializer = ChirFuncArena(types, functionId: newId)
        let group = initializer.CreateGroup()
        initializer.SetRootGroup(group)
        let block = initializer.CreateBlock(group)
        initializer.SetGroupEntry(group, block)
        initializer.AppendExpr(block, ExprKind.EXIT, [])
        pkg.AddFunctionBody(newId, initializer)
        global.initializer = newId
        types.SetGlobal(id, global)

        let body = pkg.GetBody(pkg.initFunc).getOrThrow()
        let entry = body.ReadGroup(body.RootGroup()).entry
        body.RemoveExpr(body.ReadBlock(entry).lastExpr)
        body.AppendExpr(entry, ExprKind.EXIT, [])
        // An unattached group is legal during editing but fails verification.
        if (invalid) { body.CreateGroup() }
        edited = true
    }
}

@Test
class ExecutePluginTest {
    private let declarationLocation = DebugLocation("declarations.cj", 1u32, ChirPosition(7, 2), ChirPosition(7, 12))

    private func Attr(attr: ChirAttribute): UInt64 { 1u64 << UInt64(AttributeIndex(attr)) }

    private func Declare(pkg: ChirArenaPackage, name: String, signature: ChirTypeId,
        attrs!: UInt64 = 0, linkage!: BasicLinkage = BasicLinkage.EXTERNAL): FuncId {
        let types = pkg.typeArena
        var fn = FuncSlot()
        fn.name = types.InternString("@" + name)
        fn.sourceName = types.InternString(name)
        fn.packageName = types.InternString(pkg.name)
        fn.signature = signature
        fn.attrBits = attrs
        fn.linkage = UInt8(LinkageToInt(linkage))
        return types.AddFunction(fn)
    }

    private func Find(pkg: ChirArenaPackage, name: String): FuncId {
        let symbol = pkg.typeArena.strings.Lookup("@" + name).getOrThrow()
        for (id in 0..pkg.FunctionCount() where pkg.typeArena.ReadFunction(id).name == symbol) { return id }
        throw IllegalStateException("missing function " + name)
    }

    private func Define(pkg: ChirArenaPackage, id: FuncId): ChirFuncArena {
        let types = pkg.typeArena
        var fn = types.ReadFunction(id)
        fn.defined = true
        types.SetFunction(id, fn)
        let body = ChirFuncArena(types, functionId: id)
        let group = body.CreateGroup()
        body.SetRootGroup(group)
        let entry = body.CreateBlock(group)
        body.SetGroupEntry(group, entry)
        body.AppendExpr(entry, ExprKind.EXIT, [])
        pkg.AddFunctionBody(id, body)
        return body
    }

    private func Global(pkg: ChirArenaPackage, name: String, initializer!: FuncId = ARENA_INVALID_ID,
        attrs!: UInt64 = 0, linkage!: BasicLinkage = BasicLinkage.EXTERNAL): GlobalId {
        let types = pkg.typeArena
        var row = GlobalSlot()
        row.name = types.InternString("@" + name)
        row.packageName = types.InternString(pkg.name)
        row.typeId = types.GetRefTy(types.GetInt64Ty())
        row.attrBits = attrs
        row.linkage = UInt8(LinkageToInt(linkage))
        if (initializer != ARENA_INVALID_ID) {
            row.initializerKind = 2
            row.initializer = initializer
        }
        let id = types.AddGlobal(row)
        pkg.globals.add(id)
        return id
    }

    private func MakePackageWithInit(attrs!: UInt64 = 0, name!: String = "declarations"): ChirArenaPackage {
        let types = ChirTypeArena()
        let pkg = ChirArenaPackage(types, name: name)
        let id = Declare(pkg, "init", types.GetFuncTy([], types.GetUnitTy()), attrs: attrs)
        Define(pkg, id).Freeze(verify: true)
        types.SetPackageInitFuncIds(id, id)
        return pkg
    }

    private func RawPluginInstance(root: String): CompilerInstance {
        let invocation = CompilerInvocation()
        let opts = invocation.globalOptions
        opts.output = root + "/edited.chir"
        opts.emitCHIRPhase = CandidateEmitCHIRPhase.RAW
        opts.pluginPaths.add("edit")
        let instance = CompilerInstance(invocation, DiagnosticEngine())
        instance.metaTransformPluginBuilder.SetIsCppPlugin(true)
        return instance
    }

    private func DumpInstance(output: String): CompilerInstance {
        let invocation = CompilerInvocation()
        let opts = invocation.globalOptions
        opts.output = output
        opts.emitCHIRPhase = CandidateEmitCHIRPhase.RAW
        opts.dumpCHIR = true
        return CompilerInstance(invocation, DiagnosticEngine())
    }

    private func LowerAndDump(instance: CompilerInstance, name: String): Unit {
        let input = MakePackageWithInit(name: name)
        let compiler = ToCHIR(instance, ASTPackage(name))
        instance.GetAllArenaPackages().add(compiler.RunLoweredArenaPipeline(input, 1).getOrThrow())
    }

    private func Leave(directory: String, file: String): String {
        if (!exists(directory)) { Directory.create(directory) }
        let path = directory + "/" + file
        File.writeTo(path, "old".toArray())
        return path
    }

    @TestCase
    func chirDumpCleanupBelongsToOneCompilation(): Unit {
        let root = Directory.createTemp(".").toString()
        try {
            let staleA = Leave(root + "/a_CHIR", "stale")
            let staleB = Leave(root + "/b_CHIR", "stale")
            let a = DumpInstance(root + "/a.chir")
            let b = DumpInstance(root + "/b.chir")
            LowerAndDump(a, "first")
            LowerAndDump(b, "first")
            @Expect(!exists(staleA))
            @Expect(!exists(staleB))
            @Expect(exists(root + "/a_CHIR/0_AST_CHIR.chirtxt"))

            // Both packages of one compilation dump next to the same output file.
            let kept = Leave(root + "/a_CHIR", "first-package")
            LowerAndDump(a, "second")
            @Expect(exists(kept))

            // A later compilation in this process starts from a clean directory.
            LowerAndDump(DumpInstance(root + "/a.chir"), "first")
            @Expect(!exists(kept))
            @Expect(exists(root + "/b_CHIR/0_AST_CHIR.chirtxt"))
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func everyPackageClearsItsOwnChirDumpDirectory(): Unit {
        let root = Directory.createTemp(".").toString()
        try {
            let staleFirst = Leave(root + "/first_CHIR", "stale")
            let staleSecond = Leave(root + "/second_CHIR", "stale")
            let instance = DumpInstance(root)
            LowerAndDump(instance, "first")
            LowerAndDump(instance, "second")
            @Expect(!exists(staleFirst))
            @Expect(!exists(staleSecond))
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func astDumpDirectoryBelongsToOneCompilation(): Unit {
        let root = Directory.createTemp(".").toString()
        try {
            let packages = ArrayList<ASTPackage>([ASTPackage("demo")])
            let staleA = Leave(root + "/a_AST", "stale")
            let staleB = Leave(root + "/b_AST", "stale")
            let a = DumpInstance(root + "/a.cjo")
            let b = DumpInstance(root + "/b.cjo")
            a.astDump.Write(packages, root + "/a.cjo", "parse")
            b.astDump.Write(packages, root + "/b.cjo", "parse")
            a.astDump.Write(packages, root + "/a.cjo", "sema")
            @Expect(!exists(staleA) && !exists(staleB))
            @Expect(exists(root + "/a_AST/0_parse_ast.txt") && exists(root + "/a_AST/1_sema_ast.txt"))
            @Expect(exists(root + "/b_AST/0_parse_ast.txt") && !exists(root + "/b_AST/1_sema_ast.txt"))

            // A later compilation in this process clears the directory and numbers its dumps from zero.
            DumpInstance(root + "/a.cjo").astDump.Write(packages, root + "/a.cjo", "parse")
            @Expect(exists(root + "/a_AST/0_parse_ast.txt") && !exists(root + "/a_AST/1_sema_ast.txt"))
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func functionPluginEditsPrivateBodyAndPublishesFrozenResult(): Unit {
        let root = Directory.createTemp(".").toString()
        let instance = RawPluginInstance(root)
        try {
            let input = MakePackageWithInit()
            instance.metaTransformPluginBuilder.RegisterCHIRPluginCallback({ manager =>
                manager.AddMetaTransform(SplitPluginEntry())
            })
            let compiler = ToCHIR(instance, ASTPackage(input.name))
            let updated = compiler.RunLoweredArenaPipeline(input, 1).getOrThrow()
            let body = updated.GetBody(updated.initFunc).getOrThrow()
            @Expect(input.GetBody(input.initFunc).getOrThrow().BlockCount(), 1u32)
            @Assert(body.BlockCount(), 2u32)
            ChirArenaVerifier.Verify(body)
            let term = body.ReadBlock(body.ReadGroup(body.RootGroup()).entry).lastExpr
            let frozen = try {
                body.SetExprLocation(term, 0)
                false
            } catch (_: IllegalStateException) { true }
            @Expect(frozen)
            let wire = ChirArenaDeserializer.Deserialize(instance.invocation.globalOptions.output)
            @Expect(wire.functions[0].BlockCount(), 2u32)
        } finally {
            instance.FreeCHIRData()
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func packagePluginRefreshesDeclarationsAndMetadataOrRollsBack(): Unit {
        for (invalid in [false, true]) {
            let root = Directory.createTemp(".").toString()
            let instance = RawPluginInstance(root)
            try {
                let input = MakePackageWithInit()
                let types = input.typeArena
                let oldInit = Declare(input, "oldInit", types.ReadFunction(input.initFunc).signature)
                Define(input, oldInit).Freeze(verify: true)
                let global = Global(input, "answer", initializer: oldInit, attrs: Attr(ChirAttribute.CONST))
                input.initFuncsForConstVar.add(oldInit)
                let original = input.GetBody(input.initFunc).getOrThrow()
                let entry = original.ReadGroup(original.RootGroup()).entry
                input.maybeUnreachable[(UInt64(input.initFunc) << 32) | UInt64(entry)] = original.ReadBlock(entry).lastExpr
                let transform = EditPluginPackage(invalid)
                instance.metaTransformPluginBuilder.RegisterCHIRPluginCallback({ manager =>
                    manager.AddMetaTransform(transform)
                })
                let compiler = ToCHIR(instance, ASTPackage(input.name))
                let result = compiler.RunLoweredArenaPipeline(input, 1)
                @Assert(transform.edited)
                @Expect(types.ReadGlobal(global).initializer, oldInit)
                @Expect(original.ExprCount(), 1u32)
                if (invalid) {
                    @Expect(result.isNone())
                    @Expect(instance.diag.GetErrorCount() > 0)
                    @Expect(instance.GetAllArenaPackages().isEmpty())
                    @Expect(input.HasBody(oldInit))
                    continue
                }
                let updated = result.getOrThrow()
                let current = updated.typeArena
                @Expect(current.ReadString(current.ReadFunction(updated.initFunc).sourceName), "editedInit")
                let newId = Find(updated, "pluginInit")
                @Expect(updated.HasBody(newId))
                @Expect(current.ReadFunction(newId).defined)
                @Expect(current.ReadGlobal(updated.globals[0]).initializer, newId)
                @Expect(updated.initFuncsForConstVar.toArray(), [newId])
                let oldId = Find(updated, "oldInit")
                @Expect(updated.GetBody(oldId).isNone())
                @Expect(!updated.typeArena.ReadFunction(oldId).defined)
                let body = updated.GetBody(updated.initFunc).getOrThrow()
                let block = body.ReadGroup(body.RootGroup()).entry
                let key = (UInt64(updated.initFunc) << 32) | UInt64(block)
                @Expect(updated.maybeUnreachable[key], body.ReadBlock(block).lastExpr)
                let wire = ChirArenaDeserializer.Deserialize(instance.invocation.globalOptions.output)
                @Expect(wire.types.ReadString(wire.types.ReadFunction(wire.initFunc).sourceName), "editedInit")
            } finally {
                instance.FreeCHIRData()
                let _ = removeIfExists(root, recursive: true)
            }
        }
    }

    @TestCase
    func productionPluginAndEmissionPreserveBodylessDeclarations(): Unit {
        for (phase in [CandidateEmitCHIRPhase.RAW, CandidateEmitCHIRPhase.OPT, CandidateEmitCHIRPhase.NA]) {
            let root = Directory.createTemp(".").toString()
            let invocation = CompilerInvocation()
            let opts = invocation.globalOptions
            opts.output = root + "/emitted.chir"
            opts.emitCHIRPhase = phase
            opts.pluginPaths.add("declaration-probe")
            let manager = TempFileManager.Instance()
            if (phase == CandidateEmitCHIRPhase.NA) {
                opts.saveTemps = true
                opts.tempFolderPath = root
                @Assert(manager.Init(opts, false))
            }
            let instance = CompilerInstance(invocation, DiagnosticEngine())
            try {
                let arena = MakePackageWithInit()
                AddDeclarations(arena)
                AddImportedFunction(arena)
                let state = Global(arena, "state")
                ArenaWireFixture.SetFeatures(arena, state, ["global_feature"], global: true)
                let types = arena.typeArena
                var record = DefSlot()
                record.name = types.InternString("_Record")
                record.sourceName = types.InternString("Record")
                record.packageName = types.InternString(arena.name)
                record.kind = UInt8(CustomDefKindIndex(CustomDefKind.TYPE_STRUCT))
                let id = types.ReserveDefinition(record)
                record.typeId = types.GetStructTy(id, [])
                types.SetDefinition(id, record)
                arena.definitions.add(id)
                ArenaWireFixture.SetDefinitionLocation(arena, id, declarationLocation)

                let probe = PluginBodyProbe()
                let packageProbe = PluginPackageProbe({ restored =>
                    @Expect(!refEq(restored, arena))
                    CheckProductionDeclarations(restored)
                })
                instance.metaTransformPluginBuilder.SetIsCppPlugin(true)
                instance.metaTransformPluginBuilder.RegisterCHIRPluginCallback({ transforms =>
                    transforms.AddMetaTransform(probe)
                    transforms.AddMetaTransform(packageProbe)
                })
                let compiler = ToCHIR(instance, ASTPackage(arena.name))
                @Assert(compiler.RunLoweredArenaPipeline(arena, 1).isSome())
                @Assert(packageProbe.ran)
                @Expect(probe.names.size, 2)
                @Expect(probe.names.contains("@imported"))

                let path = if (opts.saveTemps) { root + "/" + arena.name + ".chir" } else { opts.output }
                let wire = ChirArenaDeserializer.Deserialize(path)
                let expected = if (phase == CandidateEmitCHIRPhase.RAW) { ToCHIRPhase.RAW } else { ToCHIRPhase.OPT }
                @Expect(wire.phase, ToCHIRPhaseIndex(expected))
                let decoded = ChirArenaDeserializer.BuildPackage(wire)
                @Expect(decoded.typeArena.ReadFunction(Find(decoded, "imported")).defined,
                    phase == CandidateEmitCHIRPhase.RAW)
                CheckProductionDeclarations(decoded)
            } finally {
                instance.FreeCHIRData()
                let _ = removeIfExists(root, recursive: true)
            }
        }
    }

    private func AddDeclarations(pkg: ChirArenaPackage): Unit {
        let types = pkg.typeArena
        let int = types.GetInt64Ty()
        let signature = types.GetFuncTy([int, int], types.GetUnitTy())
        let named = Declare(pkg, "named", signature)
        let body = ChirFuncArena(types, functionId: named)
        let names = ["left", "right"]
        for (i in 0..names.size) {
            let param = body.CreateValue(ARENA_PARAMETER, int, meta: UInt32(i))
            body.SetValueMetadata(param, int, Attr(ChirAttribute.READONLY) | Attr(ChirAttribute.NO_DEBUG_INFO), 0,
                name: types.InternString("%" + names[i] + "_arg"), sourceName: types.InternString(names[i]),
                loc: body.EncodeLocation(declarationLocation))
        }
        pkg.AddFunctionBody(named, body)
        let signatureOnly = Declare(pkg, "signature_only", signature)
        pkg.AddFunctionBody(signatureOnly, ChirFuncArena(types, functionId: signatureOnly))
    }

    private func ImportedLocation(i: Int64): DebugLocation {
        let line = UInt32(11 + i)
        return DebugLocation("imported.cj", 2u32, ChirPosition(line, 3), ChirPosition(line, 8),
            scopeInfo: ArrayList<Int64>([0, i + 1]))
    }

    private func AddImportedFunction(pkg: ChirArenaPackage): Unit {
        let types = pkg.typeArena
        let int = types.GetInt64Ty()
        let signature = types.GetFuncTy([int, int], types.GetUnitTy())
        let id = Declare(pkg, "imported", signature, attrs: Attr(ChirAttribute.IMPORTED))
        let body = Define(pkg, id)
        let params = Array<ValId>(2, { i =>
            let param = body.CreateValue(ARENA_PARAMETER, int, meta: UInt32(i))
            let attr = if (i == 0) { ChirAttribute.NO_DEBUG_INFO } else { ChirAttribute.CONST }
            body.SetValueMetadata(param, int, Attr(ChirAttribute.READONLY) | Attr(attr), 0,
                name: types.InternString("%imported_arg" + i.toString()),
                sourceName: types.InternString("arg" + i.toString()), loc: body.EncodeLocation(ImportedLocation(i)))
            ArenaWireFixture.SetWarning(body, param, declarationLocation)
            param
        })
        body.SetGroupParameters(body.RootGroup(), params)
        let helperSig = types.GetFuncTy([], int)
        let helper = Declare(pkg, "default_arg", helperSig)
        body.SetParameterDefaultValue(params[0], body.CreateValue(ARENA_FUNCTION, helperSig, meta: helper))
        ArenaWireFixture.SetDefaultHost(pkg, helper, id, params[0])
        body.Freeze(verify: true)
    }

    private func CheckDeclarationParams(pkg: ChirArenaPackage): Unit {
        let types = pkg.typeArena
        let named = Find(pkg, "named")
        let signatureOnly = Find(pkg, "signature_only")
        let wire = pkg.ToWirePackage()
        let body = wire.functions[Int64(named)]
        @Assert(!types.ReadFunction(named).defined)
        @Assert(body.ValueCount(), 2u32)
        for ((i, name) in [(0u32, "left"), (1u32, "right")]) {
            let param = body.ValueIdAt(i)
            let (identifier, source) = body.ValueNames(param)
            @Expect(types.ReadString(identifier), "%" + name + "_arg")
            @Expect(types.ReadString(source), name)
            @Expect(body.ValueAttributes(param)[0], Attr(ChirAttribute.READONLY) | Attr(ChirAttribute.NO_DEBUG_INFO))
            @Expect(body.DecodeLocation(body.ValueLocation(param)) == declarationLocation)
        }
        @Expect(wire.functions[Int64(signatureOnly)].ValueCount(), 0u32)
        @Expect(types.ReadType(types.ReadFunction(signatureOnly).signature).argLen, 3u32)
    }

    private func CheckProductionDeclarations(pkg: ChirArenaPackage): Unit {
        CheckDeclarationParams(pkg)
        @Expect(ArenaWireFixture.Features(pkg, pkg.globals[0], global: true), ["global_feature"])
        @Expect(pkg.DefinitionLocation(pkg.definitions[0]) == declarationLocation)
        let id = Find(pkg, "imported")
        let helper = Find(pkg, "default_arg")
        let types = pkg.typeArena
        let body = pkg.ToWirePackage().functions[Int64(id)]
        var i = 0i64
        for (slot in 0..body.ValueCount()) {
            let param = body.ValueIdAt(slot)
            if (ArenaValueTag(param) != ARENA_PARAMETER) { continue }
            let (identifier, source) = body.ValueNames(param)
            @Expect(types.ReadString(identifier), "%imported_arg" + i.toString())
            @Expect(types.ReadString(source), "arg" + i.toString())
            let attr = if (i == 0) { ChirAttribute.NO_DEBUG_INFO } else { ChirAttribute.CONST }
            @Expect(body.ValueAttributes(param)[0], Attr(ChirAttribute.READONLY) | Attr(attr))
            @Expect(body.DecodeLocation(body.ValueLocation(param)) == ImportedLocation(i))
            @Expect(ArenaWireFixture.Warning(body, param) == declarationLocation)
            @Expect(body.ReadValue(param).typeId, types.GetInt64Ty())
            if (i == 0) {
                @Expect(body.ParameterDefault(param), helper)
                let (host, hostParam) = ArenaWireFixture.DefaultHost(pkg, helper)
                @Expect(host, id)
                @Expect(hostParam, param)
            } else {
                @Expect(body.ParameterDefault(param), ARENA_INVALID_ID)
            }
            i++
        }
        @Expect(i, 2)
    }

    @TestCase
    func pluginRestorationReplacesBuiltinExtendsAndSkipsGenericInstances(): Unit {
        let pkg = MakePackageWithInit()
        let types = pkg.typeArena
        for (name in ["int_extension", "instantiated_extension"]) {
            var row = DefSlot()
            row.name = types.InternString("_" + name)
            row.packageName = types.InternString(pkg.name)
            row.kind = UInt8(CustomDefKindIndex(CustomDefKind.TYPE_EXTEND))
            row.extendedType = types.GetInt64Ty()
            if (name == "instantiated_extension") { row.attrBits = Attr(ChirAttribute.GENERIC_INSTANTIATED) }
            pkg.definitions.add(types.ReserveDefinition(row))
        }
        try (plugin = ExecutePlugin()) {
            @Assert(plugin.SerializePackage(ArenaPhase5BWirePackage(pkg)))
            @Assert(plugin.Execute({ data, size => PluginResult(data: data, size: size, success: true) }))
            for (_ in 0..2) {
                let decoded = plugin.DeserializePluginResult().getOrThrow()
                let current = decoded.typeArena
                @Expect(!refEq(current, types))
                @Expect(decoded.definitions.size, 2)
                let extensions = ArenaExtensions(current, current.GetInt64Ty())
                @Assert(extensions.size, 1)
                let row = current.ReadDefinition(extensions[0])
                @Expect(current.ReadString(row.name), "_int_extension")
                @Expect(row.attrBits & Attr(ChirAttribute.GENERIC_INSTANTIATED), 0u64)
                @Expect(ArenaExtensions(current, current.GetUInt64Ty()).isEmpty())
            }
        }
    }

    @TestCase
    func pluginCanReplaceArenaPackage(): Unit {
        let input = ChirArenaWirePackage("before", ChirTypeArena(), [])
        let replacement = ChirArenaWirePackage("after", ChirTypeArena(), [])
        try (plugin = ExecutePlugin(), bytes = ChirArenaSerializer.Serialize(replacement)) {
            @Assert(plugin.SerializePackage(input))
            @Assert(plugin.Execute({ data, size =>
                @Expect(ChirArenaDeserializer.Deserialize(data, size).name, "before")
                PluginResult(data: bytes.GetBufferPointer(), size: bytes.size, success: true)
            }))
            let result = plugin.DeserializePluginResult().getOrThrow()
            bytes.close()
            @Expect(result.name, "after")
            @Expect(result.literalInit, ARENA_INVALID_ID)
            @Assert(plugin.Execute({ data, _ => PluginResult(data: data, size: 3, success: true) }))
            @Expect(plugin.DeserializePluginResult().isNone())
            @Assert(plugin.Execute({ _, _ => PluginResult(success: true) }))
            @Expect(plugin.DeserializePluginResult().isNone())
        }
    }

    @TestCase
    func packagePluginRejectsMissingLiteralInit(): Unit {
        let root = Directory.createTemp(".").toString()
        let instance = RawPluginInstance(root)
        try {
            let input = MakePackageWithInit()
            let probe = PluginPackageProbe({ pkg =>
                pkg.typeArena.SetPackageInitFuncIds(pkg.initFunc, ARENA_INVALID_ID)
            })
            instance.metaTransformPluginBuilder.RegisterCHIRPluginCallback({ manager =>
                manager.AddMetaTransform(probe)
            })
            let compiler = ToCHIR(instance, ASTPackage(input.name))
            let result = compiler.RunLoweredArenaPipeline(input, 1)
            @Assert(probe.ran)
            @Expect(result.isNone())
            @Expect(instance.diag.GetErrorCount() > 0)
            @Expect(instance.GetAllArenaPackages().isEmpty())
            @Expect(input.literalInit, input.initFunc)
        } finally {
            instance.FreeCHIRData()
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func pluginAddedDeclarationsKeepLinkageAndFeatures(): Unit {
        let pkg = MakePackageWithInit()
        try (plugin = ExecutePlugin()) {
            @Assert(plugin.SerializePackage(ArenaPhase5BWirePackage(pkg)))
            @Assert(plugin.Execute({ data, size => PluginResult(data: data, size: size, success: true) }))
            let updated = plugin.DeserializePluginResult().getOrThrow()
            let types = updated.typeArena
            for ((suffix, linkage) in [("external", BasicLinkage.EXTERNAL), ("internal", BasicLinkage.INTERNAL)]) {
                let name = "plugin_" + suffix
                let id = Declare(updated, name, types.ReadFunction(updated.initFunc).signature, linkage: linkage)
                updated.AddFunctionBody(id, ChirFuncArena(types, functionId: id))
                let state = Global(updated, name + "_state", linkage: linkage)
                ArenaWireFixture.SetFeatures(updated, id, ["function_feature"])
                ArenaWireFixture.SetFeatures(updated, state, ["global_feature"], global: true)
            }
            try (response = ChirArenaSerializer.Serialize(ArenaPhase5BWirePackage(updated))) {
                @Assert(plugin.Execute({ _, _ =>
                    PluginResult(data: response.GetBufferPointer(), size: response.size, success: true)
                }))
                let decoded = plugin.DeserializePluginResult().getOrThrow()
                for ((i, suffix) in [(0, "external"), (1, "internal")]) {
                    let fn = Find(decoded, "plugin_" + suffix)
                    let state = decoded.globals[i]
                    let expected = if (i == 0) { BasicLinkage.EXTERNAL } else { BasicLinkage.INTERNAL }
                    @Expect(decoded.FunctionLinkTypeInfo(fn), expected)
                    @Expect(decoded.GlobalLinkTypeInfo(state), expected)
                    @Expect(ArenaWireFixture.Features(decoded, fn), ["function_feature"])
                    @Expect(ArenaWireFixture.Features(decoded, state, global: true), ["global_feature"])
                }
            }
        }
    }

    @TestCase
    func responseOwnsImportedBodyAfterPluginCloses(): Unit {
        let pkg = MakePackageWithInit(attrs: Attr(ChirAttribute.IMPORTED))
        Global(pkg, "state", initializer: pkg.initFunc, attrs: Attr(ChirAttribute.IMPORTED))
        let plugin = ExecutePlugin()
        let updated = try {
            @Assert(plugin.SerializePackage(ArenaPhase5BWirePackage(pkg)))
            @Assert(plugin.Execute({ data, size => PluginResult(data: data, size: size, success: true) }))
            plugin.DeserializePluginResult().getOrThrow()
        } finally { plugin.close() }
        @Expect(updated.srcCodeImportedFuncs.toArray(), [updated.initFunc])
        @Expect(updated.srcCodeImportedVars.toArray(), updated.globals.toArray())
        @Expect(updated.typeArena.ReadGlobal(updated.globals[0]).initializer, updated.initFunc)
        @Expect(updated.GetBody(updated.initFunc).getOrThrow().ExprCount(), 1u32)
    }

    @TestCase
    func pluginRoundTripPreservesBodylessDeclarationParameters(): Unit {
        let pkg = MakePackageWithInit()
        AddDeclarations(pkg)
        try (plugin = ExecutePlugin()) {
            @Assert(plugin.SerializePackage(ArenaPhase5BWirePackage(pkg)))
            @Assert(plugin.Execute({ data, size =>
                let parsed = ChirArenaDeserializer.DeserializePackage(data, size)
                CheckDeclarationParams(parsed)
                PluginResult(data: data, size: size, success: true)
            }))
            CheckDeclarationParams(plugin.DeserializePluginResult().getOrThrow())
        }
    }
}
