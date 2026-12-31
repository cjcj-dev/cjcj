package cjcj::chir.opt

import cjcj::chir.*
import std.collection.*
import cjcj::option.{GlobalOptions, OptimizationFlag}

// All executable state stays in the arena. The package owns the generated
// declaration rows and the original lambda signatures used by debug emission.
public class ArenaClosureConversion {
    public static func InlineEarly(pkg: ChirArenaPackage, opts: GlobalOptions, jobs: Int64): Unit {
        ArenaClosureConversionPass(pkg, opts, jobs).InlineEarly()
    }

    public static func RunOnPackage(pkg: ChirArenaPackage, opts!: GlobalOptions = GlobalOptions(),
        jobs!: Int64 = 0): ArenaClosureConversionResult {
        let workers = if (jobs > 0) {
            jobs
        } else if (opts.chirDebugOptimizer) {
            1i64
        } else {
            max(1i64, Int64(opts.GetJobs()))
        }
        return ArenaClosureConversionPass(pkg, opts, workers).Run()
    }
}

public class ArenaClosureConversionResult {
    public let uselessClasses = ArrayList<DefId>()
    public let uselessLambdas = ArrayList<FuncId>()
    public let changedRawMangles = HashSet<String>()
    var unfrozenBodies: Int64 = 0
    var refrozenBodies: Int64 = 0
}

class ArenaClosureConversionPass {
    let pkg: ChirArenaPackage
    let types: ChirTypeArena
    let opts: GlobalOptions
    private let jobs: Int64
    let result = ArenaClosureConversionResult()
    var normalizedFunctions = 0u32
    var normalizedDefinitions = 0u32
    var normalizedGenerics = 0u32
    let packageName: StrId
    let genericMethodName: StrId
    let unit: ChirTypeId
    let object: ChirTypeId
    let classes = HashMap<String, DefId>()
    let adapterFactories = HashMap<DefId, FuncId>()
    let preExistingClosureDefs = HashMap<String, ArrayList<DefId>>()
    let defFlags = ArrayList<UInt8>()
    let globalEnvs = HashMap<FuncId, DefId>()
    // Environment class type -> shared singleton global, in creation order.
    let envSingletons = HashMap<ChirTypeId, GlobalId>()
    let envSingletonOrder = ArrayList<(ChirTypeId, GlobalId)>()
    var envSingletonProbe: Option<Bool> = None
    let lambdaNames = HashMap<String, Int64>()
    let liftedDefaultHelpers = HashSet<FuncId>()
    let existingDefaultHosts = HashMap<UInt64, ArrayList<FuncId>>()
    let genericRelatedCache = ArrayList<UInt8>()
    let convertedCache = ArrayList<ChirTypeId>()
    let specializedCache = ArrayList<ChirTypeId>()
    let sigNormalCache = ArrayList<ChirTypeId>()
    let sigGenericCache = ArrayList<ChirTypeId>()
    var mutated = Array<Bool>()
    var copyableStructExtensions: Option<HashSet<DefId>> = None
    var inlineCallGraph: Option<ArenaCallGraph> = None

    init(pkg: ChirArenaPackage, opts: GlobalOptions, jobs: Int64) {
        this.pkg = pkg
        this.opts = opts
        this.jobs = max(1i64, jobs)
        types = pkg.typeArena
        packageName = types.strings.Intern(pkg.name)
        genericMethodName = types.strings.Intern(ccGenericMethod)
        var unitRow = TypeSlot()
        unitRow.kind = UInt8(TypeKindIndex(TypeKind.TYPE_UNIT))
        unit = types.InternType(unitRow, [])
        var objectType = ARENA_INVALID_ID
        let defCount = types.DefinitionCount()
        for (i in 0..defCount) {
            let def = types.ReadDefinition(i)
            var flags = 0u8
            if (def.kind == 2) {
                if (objectType == ARENA_INVALID_ID && def.packageName != ARENA_INVALID_ID && def.sourceName != ARENA_INVALID_ID &&
                    types.ReadString(def.packageName) == "std.core" && types.ReadString(def.sourceName) == "Object") {
                    objectType = def.typeId
                }
                if (pkg.IsAutoEnvClass(i)) {
                    flags |= ccDefFlagClosure
                    let isAbstract = (def.attrBits & ArenaAttr(Attribute.ABSTRACT)) != 0
                    if (isAbstract && def.superClass == ARENA_INVALID_ID) {
                        flags |= ccDefFlagGeneric
                    } else if (isAbstract && def.superClass != ARENA_INVALID_ID) {
                        flags |= ccDefFlagSpecialized
                    }
                    if (def.name != ARENA_INVALID_ID) {
                        let name = types.ReadString(def.name)
                        let existing = preExistingClosureDefs.get(name) ?? ArrayList<DefId>()
                        existing.add(i)
                        preExistingClosureDefs[name] = existing
                    }
                }
            }
            defFlags.add(flags)
        }
        object = objectType
    }

    func EnsureUnfrozen(body: ChirFuncArena): Unit {
        let id = Int64(body.FunctionId())
        if (id < mutated.size && !mutated[id]) {
            body.Unfreeze()
            mutated[id] = true
        }
    }

    func RunParallel(count: Int64, body: (Int64) -> Unit): Unit {
        ArenaRunSlotWorkers(count, max(1, jobs), { _ => body })
    }

}

extend ArenaClosureConversionPass {
    func InlineEarly(): Unit {
        let count = types.FunctionCount()
        let bodies = pkg.SnapshotBodies()
        mutated = Array<Bool>(Int64(count), repeat: false)
        let hasLambda = Array<Bool>(Int64(count), repeat: false)
        RunParallel(bodies.size, { i =>
            if (Skip(UInt32(i))) { return }
            let body = bodies[i] ?? return;
            for (expr in 0..body.ExprCount()) {
                if (!body.IsDeleted(expr) && body.ReadExpr(expr).kind == ccLambdaKind) {
                    hasLambda[i] = true
                    break
                }
            }
        })
        InlineLambdas(count, bodies, hasLambda, Array<Option<ArrayList<ExprId>>>(Int64(count), repeat: None))
        RunParallel(bodies.size, { i =>
            if (mutated[i]) {
                let body = bodies[i].getOrThrow()
                body.Freeze(verify: ChirArenaVerifier.ShouldVerifyByDefault())
                body.Unfreeze()
            }
        })
    }

    func Run(): ArenaClosureConversionResult {
        let originalFunctions = types.FunctionCount()
        let originalDefinitions = types.DefinitionCount()
        mutated = Array<Bool>(Int64(originalFunctions), repeat: false)
        for ((helper, metadata) in pkg.wireMetadata.funcs) {
            if (metadata.hostFunc == ARENA_INVALID_ID || metadata.hostParam == ARENA_INVALID_ID) { continue }
            let key = (UInt64(metadata.hostFunc) << 32) | UInt64(metadata.hostParam)
            let helpers = existingDefaultHosts.get(key) ?? ArrayList<FuncId>()
            helpers.add(helper)
            existingDefaultHosts[key] = helpers
        }
        var bodies = pkg.SnapshotBodies()
        let skipOriginal = Array<Bool>(Int64(originalFunctions), { i => Skip(UInt32(i)) })
        let hasLambda = Array<Bool>(Int64(originalFunctions), repeat: false)
        ConvertGlobalUsesAndScanLambdas(originalFunctions, bodies, skipOriginal, hasLambda)
        let cachedLambdas = Array<Option<ArrayList<ExprId>>>(Int64(originalFunctions), repeat: None)
        if (!opts.enableCompileDebug && opts.IsOptimizationExisted(OptimizationFlag.FUNC_INLINING)) {
            InlineLambdas(originalFunctions, bodies, hasLambda, cachedLambdas)
        }
        for (id in 0..originalFunctions) {
            let idx = Int64(id)
            if (!hasLambda[idx] || idx >= bodies.size) { continue }
            let body = bodies[idx] ?? continue
            if (body.RootGroup() == ARENA_INVALID_ID) { continue }
            let lambdas = cachedLambdas[idx] ?? LambdasInBody(body)
            if (lambdas.isEmpty()) { continue }
            EnsureUnfrozen(body)
            RecordChange(types.ReadFunction(id))
            let defaults = ParameterDefaults(body)
            let imported = pkg.srcCodeImportedFuncs.contains(id)
            for (lambda in lambdas) { LiftLambda(body, lambda, defaults, imported) }
            UpdateFunctionDefaults(body, body.RootGroup())
        }
        let beforeAdapters = types.FunctionCount()
        bodies = pkg.SnapshotBodies()
        let skipBeforeAdapters = Array<Bool>(Int64(beforeAdapters), { i => Skip(UInt32(i)) })
        ConvertInstructionsParallel(beforeAdapters, bodies, skipBeforeAdapters)
        ConvertGlobals()
        ConvertDeclarations()
        ConvertBodyTypesParallel()
        ConvertDeclarations()
        let beforeAdapterDefs = types.DefinitionCount()
        RegisterVTables(originalDefinitions, beforeAdapterDefs)
        bodies = pkg.SnapshotBodies()
        ReconcileABIAll(beforeAdapters, bodies, skipBeforeAdapters)
        RegisterVTables(beforeAdapterDefs, types.DefinitionCount())
        EmitEnvSingletonInitializer()
        let finalBodies = pkg.SnapshotBodies()
        let finalCount = types.FunctionCount()
        let toFreeze = ArrayList<ChirFuncArena>()
        var unfrozenCount = 0i64
        for (id in 0..finalCount) {
            let idx = Int64(id)
            let isMutated = id < originalFunctions && mutated[idx]
            if (isMutated) { unfrozenCount++ }
            if (idx < finalBodies.size && (let Some(body) <- finalBodies[idx])) {
                if (id >= originalFunctions && (let Some(metadata) <- pkg.wireMetadata.funcs.get(id))) {
                    var extra = metadata
                    extra.localCounter = UInt64(body.ValueCount())
                    extra.blockCounter = UInt64(body.BlockCount())
                    extra.groupCounter = UInt64(body.GroupCount())
                    pkg.wireMetadata.funcs[id] = extra
                }
                if (id >= originalFunctions || isMutated) { toFreeze.add(body) }
            }
        }
        result.unfrozenBodies = unfrozenCount
        result.refrozenBodies = toFreeze.size
        if (!toFreeze.isEmpty()) {
            let freezeArr = toFreeze.toArray()
            let shouldVerify = ChirArenaVerifier.ShouldVerifyByDefault()
            types.WithReadOnlyTypes({ =>
                RunParallel(freezeArr.size, { i => freezeArr[i].Freeze(verify: shouldVerify) })
            })
        }
        return result
    }

    func RecordChange(fn: FuncSlot): Unit {
        if (opts.enIncrementalCompilation) {
            let name = Name(fn.linkageName)
            if (!name.isEmpty()) { result.changedRawMangles.add(name) }
        }
    }

    func Skip(id: FuncId): Bool {
        let row = types.ReadFunction(id)
        return ArenaHasAttr((row.attrBits, row.attrHigh), Attribute.SKIP_ANALYSIS)
    }
}
