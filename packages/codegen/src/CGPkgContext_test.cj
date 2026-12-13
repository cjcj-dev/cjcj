package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::incremental_compilation.CachedMangleMap
import cjcj::option.GlobalOptions
import std.collection.{ArrayList, HashMap}
import std.env.{getCommand, getVariable, getVariables}
import std.process.executeWithOutput
import std.unittest.*
import std.unittest.testmacro.*

import cjcj::chir.*

@Test
class CGPkgContextTest {
    @TestCase
    func arenaEmissionsTrace(): Unit {
        let childKey = "CJCJ_TEST_CHECK_ARENA_EMISSIONS"
        if (getVariable(childKey) == Some("1")) {
            let chir = CHIRContext()
            let pkg = CHIRBuilder(chir).CreatePackage("trace_test")
            let diag = DiagnosticEngine()
            let context = TestCodeGenContext(pkg, GlobalOptions(), false, diag, arenaPackage: Some(FixturePackage(pkg, freeze: true, metadata: true)))
            context.CheckArenaEmissions()
            return
        }

        let env = HashMap<String, String>(getVariables())
        env[childKey] = "1"
        let traceKey = "CJCJ_CHIR_ARENA_CODEGEN_TRACE"
        env.remove(traceKey)
        let args = ["--filter=CGPkgContextTest.arenaEmissionsTrace", "--no-color", "--no-progress"]
        let (quietRc, _, quiet) = executeWithOutput(getCommand(), args, environment: env)
        @Assert(quietRc, 0)
        @Expect(quiet.size, 0)

        env[traceKey] = "1"
        let (traceRc, _, trace) = executeWithOutput(getCommand(), args, environment: env)
        @Assert(traceRc, 0)
        @Expect(String.fromUtf8(trace).replace("\r\n", "\n"), "CJCJ_CHIR_ARENA_CODEGEN package=trace_test emitted=0 defined=0\n")
    }
}

func TestCodeGenContext(pkg: Package, options: GlobalOptions, incremental: Bool, diag: DiagnosticEngine,
    arenaPackage!: Option<ChirArenaPackage> = None,
    localLoweringChecker!: Option<LocalLoweringTargetChecker> = None): CGPkgContext {
    let arena = arenaPackage ?? FixturePackage(pkg, freeze: true, metadata: true)
    let heap = ArenaNoHeapAllocChecker(diag)
    let barrier = ArenaNoWriteBarrierRecChecker(diag)
    heap.RunOnPackage(arena)
    barrier.RunOnPackage(arena)
    return CGPkgContext(options, incremental, arena, heap, barrier, CachedMangleMap(),
        localLoweringChecker: localLoweringChecker)
}

func TestGenPackageModules(pkg: Package, options: GlobalOptions, incremental: Bool, diag: DiagnosticEngine,
    arenaPackage!: Option<ChirArenaPackage> = None): ArrayList<LLVMModuleHandle> {
    let arena = arenaPackage ?? FixturePackage(pkg, freeze: true, metadata: true)
    let heap = ArenaNoHeapAllocChecker(diag)
    let barrier = ArenaNoWriteBarrierRecChecker(diag)
    heap.RunOnPackage(arena)
    barrier.RunOnPackage(arena)
    return GenPackageModules(options, incremental, arena, heap, barrier)
}

// Fixtures can add declarations after constructing a module. Import them at
// the test boundary, then use the same arena readers as the frontend.
extend ArenaCGDeclarations {
    func FixtureType(ty: Type): ArenaTypeRef {
        TypeAt(pkg.typeArena.BoundType(ty) ?? pkg.typeArena.ImportType(ty))
    }

    func FixtureFunction(fn: Function): ArenaFunction {
        let types = pkg.typeArena
        let id = types.BoundFunction(fn) ?? types.ImportFunctionDecl(fn)
        return FunctionReference(id, types.strings.Intern(fn.GetIdentifier()), FixtureType(fn.GetType().getOrThrow()).id)
    }
}

extend CGModule {
    func FixtureType(ty: Type): ArenaTypeRef { GetCGContext().declarations.FixtureType(ty) }
    func FixtureFunction(fn: Function): ArenaFunction { GetCGContext().declarations.FixtureFunction(fn) }
    func FixtureGlobal(gv: GlobalVar): ArenaGlobal {
        let decls = GetCGContext().declarations
        let types = decls.pkg.typeArena
        let id = types.BoundGlobal(gv) ?? types.ImportGlobal(gv)
        return decls.GlobalReference(id, types.strings.Intern(gv.GetIdentifier()), FixtureType(gv.GetType().getOrThrow()).id)
    }
    func FixtureDef(def: CustomTypeDef): ArenaDefinition {
        let decls = GetCGContext().declarations
        return ArenaDefinition(decls, decls.pkg.typeArena.ImportDefinition(def))
    }
    func GetArenaCGType(ty: Type, addrSpace!: UInt32 = 0): ArenaCGType {
        GetArenaCGType(FixtureType(ty), addrSpace: addrSpace)
    }
    func ArenaTypeId(ty: Type): ChirTypeId { FixtureType(ty).id }
    func BuildCallSignature(ty: Type): ArenaCGFunctionSignature { BuildCallSignature(FixtureType(ty)) }
    func GetOrInsertCGFunction(fn: Function): CGFunction { GetOrInsertCGFunction(FixtureFunction(fn)) }
    func GetOrInsertGlobalVariable(gv: GlobalVar): CGValue { GetOrInsertGlobalVariable(FixtureGlobal(gv)) }
}

func EmitFunctionIR(mod: CGModule, fn: Function): Option<CGFunction> {
    EmitFunctionIR(mod, mod.FixtureFunction(fn))
}

extend SubCHIRPackage {
    func OwnsFunction(fn: Function): Bool {
        chirFuncs.any({ item => item.GetIdentifier() == fn.GetIdentifier() })
    }
}

func FixtureTypeRef(ty: Type): ArenaTypeRef {
    ArenaCGDeclarations(ChirArenaPackage(ChirTypeArena())).FixtureType(ty)
}
