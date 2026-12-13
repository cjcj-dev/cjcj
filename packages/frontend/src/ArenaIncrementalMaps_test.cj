package cjcj::frontend

import cjcj::chir.{ARENA_INVALID_ID, ArenaMemberSlot, AttributeIndex, ChirArenaPackage, ChirFuncArena,
    ChirTypeArena, DefId, DefSlot, FuncId, FuncKind, FuncKindIndex, FuncSlot, GlobalSlot}
import cjcj::chir.Attribute as ChirAttribute
import cjcj::chir.opt.ArenaOptEffectMap
import cjcj::incremental_compilation.OptEffectStrMap
import cjcj::option.{MaybeUInt64, OutputMode}
import std.env.getVariable
import std.fs.{Directory, removeIfExists}
import std.fs.File as SourceFile
import std.unittest.*
import std.unittest.testmacro.*

private class IncrementalArena {
    let pkg = ChirArenaPackage(ChirTypeArena())
    let generated = 1u64 << UInt64(AttributeIndex(ChirAttribute.COMPILER_ADD))
    let staticBit = 1u64 << UInt64(AttributeIndex(ChirAttribute.STATIC))

    func Function(name: String, kind!: FuncKind = FuncKind.DEFAULT, owner!: DefId = ARENA_INVALID_ID,
        attrs!: UInt64 = 0, withBody!: Bool = true): FuncId {
        let types = pkg.typeArena
        var row = FuncSlot()
        row.name = types.strings.Intern("@" + name)
        if (!name.isEmpty()) { row.linkageName = types.strings.Intern(name) }
        row.kind = UInt8(FuncKindIndex(kind))
        row.owner = owner
        row.attrBits = attrs
        row.defined = withBody
        let id = types.AddFunction(row)
        if (withBody) { pkg.AddFunctionBody(id, ChirFuncArena(types, functionId: id)) }
        return id
    }

    func Owner(names: Array<String>): DefId {
        let types = pkg.typeArena
        var def = DefSlot()
        def.members = types.StoreDeclarationIds(names.map({ name =>
            var field = ArenaMemberSlot()
            if (!name.isEmpty()) { field.linkageName = types.strings.Intern(name) }
            if (name == "static") { field.attrBits = staticBit }
            types.AddMember(field)
        }))
        return types.ReserveDefinition(def)
    }
}

@Test
class ArenaIncrementalMapsTest {
    @TestCase
    func DefaultLineInfoRetainsFunctionLocation(): Unit {
        let invocation = CompilerInvocation()
        let options = invocation.globalOptions
        @Assert(options.displayLineInfo)
        @Assert(!options.enableCompileDebug && !options.enableCoverage)
        options.cangjieHome = getVariable("CANGJIE_HOME").getOrThrow()
        options.executablePath = options.cangjieHome + "/bin/cjc"
        let root = Directory.createTemp(".").toString()
        options.srcFiles.add(root + "/input.cj")
        options.output = root + "/result.a"
        options.outputMode = OutputMode.STATIC_LIB
        options.jobs = MaybeUInt64(1u64)
        options.SetCompilationCachedPath()
        options.UpdateCachedDirName("line_info")
        let instance = CompilerInstance(invocation, DiagnosticEngine())
        instance.buildTrie = false
        try {
            let source = "package line_info\npublic func lineProbe(): Int64 { 1 }\n"
            SourceFile.writeTo(options.srcFiles[0], source.toArray())
            @Assert(instance.Compile(stage: CompileStage.CHIR))
            let arena = instance.chirData.getOrThrow().GetArenaPackage().getOrThrow()
            let types = arena.typeArena
            let name = types.strings.Lookup("lineProbe").getOrThrow()
            var line = 0u32
            for (id in 0..arena.FunctionCount() where types.ReadFunction(id).sourceName == name) {
                line = arena.FunctionLocation(id).GetBeginPos().line
            }
            @Expect(line, 2u32)
        } finally {
            instance.FreeCHIRData()
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func ConstructorEffectsExpandBothEndsAndPreserveTransitiveEdges(): Unit {
        let f = IncrementalArena()
        let source = f.Function("source")
        let first = f.Function("A.init", kind: FuncKind.CLASS_CONSTRUCTOR,
            owner: f.Owner(["a", "b", "static", "", "$BOX"]), attrs: f.generated)
        let second = f.Function("B.init", kind: FuncKind.STRUCT_CONSTRUCTOR,
            owner: f.Owner(["c"]), attrs: f.generated)
        let effects = ArenaOptEffectMap()
        effects.Record(source, first)
        effects.Record(first, second)
        effects.Record(second, f.Function("caller"))

        let result = OptEffectStrMap()
        UpdateEffectMapToString(f.pkg, effects, result)
        @Assert(result.size, 5)
        @Expect(result["source"].size, 4)
        for (name in ["a", "b", "c", "caller"]) { @Expect(result["source"].contains(name)) }
        for (name in ["a", "b"]) {
            @Expect(result[name].size, 2)
            @Expect(result[name].contains("c"))
            @Expect(result[name].contains("caller"))
        }
        @Expect(result["A.init"].toArray(), ["c"])
        @Expect(result["c"].toArray(), ["caller"])
    }

    @TestCase
    func OrdinaryEffectsMergeNamesAndFilterIllegalStrings(): Unit {
        let f = IncrementalArena()
        let source = f.Function("source")
        let effects = ArenaOptEffectMap()
        let kind = FuncKind.CLASS_CONSTRUCTOR
        let owner = f.Owner(["field"])
        effects.Record(source, f.Function("staticCtor", kind: kind, owner: owner, attrs: f.generated | f.staticBit))
        effects.Record(source, f.Function("explicit", kind: kind, owner: owner))
        effects.Record(source, f.Function("decl", kind: kind, owner: owner, attrs: f.generated, withBody: false))
        effects.Record(f.Function("source"), f.Function("caller"))
        effects.Record(source, f.Function("source"))
        effects.Record(source, f.Function(""))
        effects.Record(source, f.Function("$BOX"))
        effects.Record(f.Function("empty"), f.Function("$BOX"))
        effects.Record(f.Function("$BOX"), source)
        effects.Record(f.Function(""), source)
        let result = OptEffectStrMap()
        UpdateEffectMapToString(f.pkg, effects, result)
        @Assert(result.size, 1)
        @Expect(result["source"].size, 4)
        for (name in ["caller", "staticCtor", "explicit", "decl"]) { @Expect(result["source"].contains(name)) }
    }

    @TestCase
    func InvalidFunctionInitializerIsIgnored(): Unit {
        let types = ChirTypeArena()
        let pkg = ChirArenaPackage(types)
        var row = GlobalSlot()
        row.linkageName = types.strings.Intern("missingInit")
        row.initializerKind = 2
        row.initializer = ARENA_INVALID_ID
        pkg.globals.add(types.AddGlobal(row))
        @Expect(GetVarInitDepMap(pkg).isEmpty())
    }

    @TestCase
    func InitializersUseOnlyNamedGlobalsWithFunctionsAndStripOneByte(): Unit {
        let types = ChirTypeArena()
        let pkg = ChirArenaPackage(types)
        for ((name, identifier) in [("global", "@init"), ("single", "@"), ("empty", ""), ("other", "xinit"),
            ("", "@ignored")]) {
            var fn = FuncSlot()
            fn.name = types.strings.Intern(identifier)
            var row = GlobalSlot()
            row.initializerKind = 2
            row.initializer = types.AddFunction(fn)
            row.linkageName = types.strings.Intern(name)
            pkg.globals.add(types.AddGlobal(row))
        }
        for (kind in 0u8..3u8) {
            var row = GlobalSlot()
            row.initializerKind = kind
            if (kind != 2) { row.linkageName = types.strings.Intern("ignored") }
            pkg.globals.add(types.AddGlobal(row))
        }
        let instance = CompilerInstance(CompilerInvocation(), DiagnosticEngine())
        instance.PublishArenaPackage("first", pkg)
        let dep = instance.chirInfo.varInitDepMap
        @Assert(dep.size, 4)
        @Expect(dep["global"], "init")
        @Expect(dep["single"], "")
        @Expect(dep["empty"], "")
        @Expect(dep["other"], "init")
        instance.PublishArenaPackage("second", ChirArenaPackage(ChirTypeArena()))
        @Expect(dep.isEmpty())
    }
}
