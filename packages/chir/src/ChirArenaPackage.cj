package cjcj::chir

import std.collection.*
import std.sync.Mutex

public class ChirArenaPackage {
    public let typeArena: ChirTypeArena
    public let name: String
    public let globals = ArrayList<GlobalId>()
    public let definitions = ArrayList<DefId>()
    public let srcCodeImportedFuncs = ArrayList<FuncId>()
    public let srcCodeImportedVars = ArrayList<GlobalId>()
    public let initFuncsForConstVar = ArrayList<FuncId>()
    public let maybeUnreachable = HashMap<UInt64, ExprId>()
    public let funcUses = HashMap<FuncId, ArrayList<(FuncId, ExprId)>>()
    public let globalUses = HashMap<GlobalId, ArrayList<(FuncId, ExprId)>>()
    public prop initFunc: FuncId { get() { typeArena.PackageInitFuncId() } }
    public prop literalInit: FuncId { get() { typeArena.PackageLiteralInitFuncId() } }

    // The lock protects directory changes. Pass workers own their body contents.
    private let bodyMutex = Mutex()
    private let bodies = ArrayList<Option<ChirFuncArena>>()
    private let functionIds = HashMap<Int64, FuncId>()
    private let access: UInt8
    private let phase: UInt8
    private let path: String
    var wireMetadata = WireMetadata()

    public init(typeArena: ChirTypeArena, name!: String = "", access!: UInt8 = 0,
        phase!: UInt8 = ToCHIRPhaseIndex(ToCHIRPhase.RAW), path!: String = "") {
        this.typeArena = typeArena
        this.name = name
        this.access = access
        this.phase = phase
        this.path = path
    }

    public static func BuildFromWirePackage(wire: ChirArenaWirePackage): ChirArenaPackage {
        let pkg = ChirArenaPackage(wire.types, name: wire.name, access: wire.access, phase: wire.phase, path: wire.path)
        pkg.typeArena.SetPackageInitFuncIds(wire.initFunc, wire.literalInit)
        pkg.globals.add(all: wire.globals)
        pkg.definitions.add(all: wire.definitions)
        pkg.wireMetadata = wire.metadata
        for (body in wire.functions) { pkg.AddFunctionBody(body.FunctionId(), body) }
        return pkg
    }

    public func ToWirePackage(): ChirArenaWirePackage {
        let functions = Array<ChirFuncArena>(Int64(typeArena.FunctionCount()), { i =>
            GetBody(UInt32(i)) ?? WireDeclaration(UInt32(i))
        })
        let wire = ChirArenaWirePackage(name, typeArena, functions,
            globals: Array<GlobalId>(Int64(typeArena.GlobalCount()), { i => UInt32(i) }),
            definitions: Array<DefId>(Int64(typeArena.DefinitionCount()), { i => UInt32(i) }),
            access: access, phase: phase, path: path)
        wire.metadata = wireMetadata
        return wire
    }

    private func WireDeclaration(id: FuncId): ChirFuncArena {
        let row = typeArena.ReadFunction(id)
        ArenaRequire(!row.defined, "cannot serialize a detached function body")
        let body = ChirFuncArena(typeArena, functionId: id)
        if (row.signature == ARENA_INVALID_ID) { return body }
        let sig = typeArena.ReadType(row.signature)
        for (i in 0..(max(1u32, sig.argLen) - 1)) {
            let param = body.CreateValue(ARENA_PARAMETER, typeArena.TypeArgument(row.signature, i), meta: i)
            if (i >= row.defaultHelpers.len) { continue }
            let helper = typeArena.DeclarationIdAt(row.defaultHelpers, i)
            if (helper != ARENA_INVALID_ID) {
                let value = body.CreateValue(ARENA_FUNCTION, typeArena.ReadFunction(helper).signature, meta: helper)
                body.SetParameterDefaultValue(param, value)
            }
        }
        return body
    }

    public static func BuildFromLegacyPackage(pkg: Package): ChirArenaPackage {
        let arena = BuildFromLegacyPackageParallel(pkg, 1)
        for (body in arena.bodies) {
            if (let Some(fn) <- body) {
                try {
                    fn.Freeze()
                } catch (e: IllegalArgumentException) {
                    let row = arena.typeArena.ReadFunction(fn.FunctionId())
                    throw IllegalArgumentException("cannot freeze " + arena.typeArena.ReadString(row.name) +
                        " for CodeGen: " + e.message)
                }
            }
        }
        return arena
    }

    // Pass the legacy context when it owns allocation lists for these bodies.
    public static func BuildFromLegacyPackageParallel(pkg: Package, threadNum: Int64, detachLegacy!: Bool = false,
        context!: Option<CHIRContext> = None): ChirArenaPackage {
        ArenaRequire(threadNum > 0, "arena import needs at least one worker")
        let types = ChirTypeArena()
        types.ImportPackageDecls(pkg, distinctDefinitions: true)
        let arena = ChirArenaPackage(types, name: pkg.GetName(), access: UInt8(AccessLevelIndex(pkg.GetPackageAccessLevel())))
        arena.ImportPackageMetadata(pkg)
        let work = ArrayList<Function>()
        for (fn in pkg.GetGlobalFuncsWithBody()) {
            if (arena.functionIds.contains(fn.nodeId)) { continue }
            arena.functionIds[fn.nodeId] = types.ImportFunctionDecl(fn)
            ChirArenaImporter.PrepareFunction(fn, types)
            work.add(fn)
        }

        let imported = Array<Option<ChirFuncArena>>(work.size, repeat: None)
        let workerCount = min(work.size, threadNum)
        let workers = Array<Future<Unit>>(if (workerCount > 1) { workerCount } else { 0 }, { worker =>
            spawn {
                var i = worker
                while (i < work.size) {
                    imported[i] = ImportBody(work[i], types, detachLegacy, context)
                    i += workerCount
                }
            }
        })
        if (workerCount == 1) {
            for (i in 0..work.size) { imported[i] = ImportBody(work[i], types, detachLegacy, context) }
        }
        var failure: Option<Exception> = None
        for (worker in workers) {
            try { worker.get() } catch (e: Exception) { if (failure.isNone()) { failure = Some(e) } }
        }
        if (let Some(e) <- failure) { throw e }
        for (body in imported) {
            let fn = body.getOrThrow()
            arena.AddFunctionBody(fn.FunctionId(), fn)
        }
        return arena
    }

    private static func ImportBody(fn: Function, types: ChirTypeArena, detachLegacy: Bool,
        context: Option<CHIRContext>): ChirFuncArena {
        let body = ChirArenaImporter.ImportPreparedFunction(fn, types)
        if (detachLegacy) { ChirArenaImporter.ReleaseLegacyBody(fn, context) }
        return body
    }

    private func ImportPackageMetadata(pkg: Package): Unit {
        let seenGlobals = HashSet<GlobalId>()
        let seenDefs = HashSet<DefId>()
        let seenFuncs = HashSet<FuncId>()
        let seenConstInits = HashSet<FuncId>()
        for (global in pkg.GetGlobalVarsRef()) {
            let id = typeArena.ImportGlobal(global)
            if (seenGlobals.contains(id)) { continue }
            seenGlobals.add(id)
            globals.add(id)
            if (global.IsSrcCodeImported()) { srcCodeImportedVars.add(id) }
            if (global.TestAttr(Attribute.CONST) && (let Some(initializer) <- global.GetInitFunc())) {
                let initId = typeArena.ImportFunctionDecl(initializer)
                if (!seenConstInits.contains(initId)) {
                    seenConstInits.add(initId)
                    initFuncsForConstVar.add(initId)
                }
            }
        }
        for (def in pkg.GetAllCustomTypeDef()) {
            let id = typeArena.ImportDefinition(def)
            if (seenDefs.contains(id)) { continue }
            seenDefs.add(id)
            definitions.add(id)
        }
        for (fn in pkg.GetGlobalFunctionsRef()) {
            if (!fn.IsSrcCodeImported()) { continue }
            let id = typeArena.ImportFunctionDecl(fn)
            if (!seenFuncs.contains(id)) {
                seenFuncs.add(id)
                srcCodeImportedFuncs.add(id)
            }
        }
    }

    public func FindFunctionId(fn: Function): Option<FuncId> { functionIds.get(fn.nodeId) }

    public func GetBody(id: FuncId): Option<ChirFuncArena> {
        synchronized(bodyMutex) {
            if (Int64(id) >= bodies.size) { return None }
            return bodies[Int64(id)]
        }
    }

    public func HasBody(id: FuncId): Bool { GetBody(id).isSome() }

    public func SetBody(id: FuncId, body: ChirFuncArena): Unit { PublishBody(id, body, true) }

    public func AddFunctionBody(id: FuncId, body: ChirFuncArena): Unit { PublishBody(id, body, false) }

    private func PublishBody(id: FuncId, body: ChirFuncArena, replace: Bool): Unit {
        ArenaRequire(id != ARENA_INVALID_ID && id == body.FunctionId() &&
            refEq((body.Types() as ChirTypeArena).getOrThrow(), typeArena), "body belongs to another function or package")
        typeArena.ReadFunction(id)
        synchronized(bodyMutex) {
            while (bodies.size <= Int64(id)) { bodies.add(None) }
            ArenaRequire(replace || bodies[Int64(id)].isNone(), "arena function body is already present")
            bodies[Int64(id)] = Some(body)
        }
    }

    public func DetachBody(id: FuncId): Unit {
        synchronized(bodyMutex) {
            if (Int64(id) < bodies.size) { bodies[Int64(id)] = None }
        }
    }

    // Run after body editors have joined. Each operand occurrence gets an entry.
    public func RebuildGlobalUses(): Unit {
        funcUses.clear()
        globalUses.clear()
        for (i in 0..bodies.size) {
            if (let Some(body) <- bodies[i]) {
                let owner = UInt32(i)
                for (expr in 0..body.ExprCount()) {
                    if (body.IsDeleted(expr)) { continue }
                    for (operand in 0..body.FirstSuccessor(expr)) {
                        let value = body.Operand(expr, operand)
                        match (ArenaValueTag(value)) {
                            case 4 => RecordUse(funcUses, body.ReadValue(value).meta, owner, expr)
                            case 3 => RecordUse(globalUses, body.ReadValue(value).meta, owner, expr)
                            case _ => ()
                        }
                    }
                }
            }
        }
    }

    private func RecordUse(index: HashMap<UInt32, ArrayList<(FuncId, ExprId)>>, symbol: UInt32,
        owner: FuncId, expr: ExprId): Unit {
        let uses = index.get(symbol) ?? ArrayList<(FuncId, ExprId)>()
        if (uses.isEmpty()) { index[symbol] = uses }
        uses.add((owner, expr))
    }
}
