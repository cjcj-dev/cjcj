package cjcj::chir.opt

import cjcj::chir.*
import cjcj::chir.bchir.{BCHIR, BCHIRDefaultFunctionMangledNames, BCHIRInterpreter, BCHIRLinker, BCHIRNamedDefinition,
    BCHIRSwitchCaseValue, CHIR2BCHIR, InterpreterValue, InterpreterValueKind}
import std.collection.*
import std.sort.sort
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::option.GlobalOptions
import cjcj::utils.{CORE_PACKAGE_NAME, ProfileRecorder}

// Keep these private CHIR2BCHIR.CONST_FUNCTIONS names in sync with const lowering.
private let arenaConstBchirFunctions = [
    "@_CNat19ArithmeticException6<init>Hv", "@_CNat19ArithmeticException6<init>HRNat6StringE",
    "@_CNat9Exception6<init>Hv", "@_CNat9Exception6<init>HRNat6StringE",
    "@_CNat5Error6<init>Hv", "@_CNat5Error6<init>HRNat6StringE",
    "@_CNat24IllegalArgumentException6<init>Hv", "@_CNat24IllegalArgumentException6<init>HRNat6StringE",
    "@_CNat25IndexOutOfBoundsException6<init>Hv", "@_CNat25IndexOutOfBoundsException6<init>HRNat6StringE",
    "@_CNat17OverflowException6<init>Hv", "@_CNat17OverflowException6<init>HRNat6StringE",
    "@_CNat5ArrayIhE5cloneHv", "@_CNat6String7toArrayHv"
]

public class ArenaConstEval {
    private let diag: BasicDiagnosticEngine
    private let opts: GlobalOptions
    private let is32BitPointer: Bool

    public init(diag: BasicDiagnosticEngine, opts!: GlobalOptions = GlobalOptions(),
        is32BitPointer!: Option<Bool> = None) {
        this.diag = diag
        this.opts = opts
        this.is32BitPointer = is32BitPointer ?? opts.target.Is32BitPointer()
    }

    public func RunOnPackage(pkg: ChirArenaPackage, dependencies: ArrayList<BCHIR>,
        initFuncs!: Option<Array<FuncId>> = None, skipWhenEmpty!: Bool = false, jobs!: Int64 = 1): Unit {
        // An explicit schedule is authoritative, even when the catalog contains const globals.
        if (skipWhenEmpty &&
            (initFuncs?.isEmpty() ?? (pkg.initFuncsForConstVar.isEmpty() && !HasConstInitializers(pkg.typeArena)))) {
            ProfileRecorder.RecordCodeInfo("ConstEval skipped before wire", { => 1 })
            return
        }
        let types = pkg.typeArena
        let (wire, initializers, excluded) = types.WithReadOnlyTypes({ =>
            let wireRecorder = ProfileRecorder("ConstEval", "Wire Package")
            let wire = try {
                // Neither safety analysis nor BCHIR translates declaration-only bodies.
                ArenaProjectLiveWirePackage(pkg, None, includeFunctionDeclarations: false)
            } finally {
                wireRecorder.close()
            }
            let analysisRecorder = ProfileRecorder("ConstEval", "Initializer Analysis")
            let (initializers, excluded) = try {
                CollectSafeConstBodiesAndFilter(pkg, wire, dependencies, initFuncs)
            } finally {
                analysisRecorder.close()
            }
            (wire, initializers, excluded)
        })
        ProfileRecorder.RecordCodeInfo("ConstEval safe initializer count", { => initializers.size })
        if (skipWhenEmpty && initializers.isEmpty()) {
            ProfileRecorder.RecordCodeInfo("ConstEval skipped before BCHIR", { => 1 })
            return
        }
        // BCHIR lowers const bodies even when their initializers are unscheduled.
        let input = if (excluded.isEmpty()) { wire } else {
            let functions = ArrayList<ChirFuncArena>()
            for (body in wire.functions) {
                if (!excluded.contains(body.FunctionId())) { functions.add(body) }
            }
            ChirArenaWirePackage(wire.name, wire.types, functions.toArray(), globals: wire.globals,
                definitions: wire.definitions, initFunc: wire.initFunc, literalInit: wire.literalInit,
                access: wire.access, phase: wire.phase, path: wire.path)
        }
        let bchir = BCHIR()
        try (recorder = ProfileRecorder("ConstEval", "BCHIR Lowering")) {
            types.WithReadOnlyTypes({ =>
                CHIR2BCHIR.CompilePackage(input, bchir, diag.GetSourceManager(),
                    initFuncsForConstVar: initializers, forConstEval: true,
                    incremental: opts.enIncrementalCompilation, is32BitPointer: is32BitPointer)
            })
        }
        // The linker silently skips initializer names with no compiled body.
        let compiled = HashSet<String>()
        for (entry in bchir.GetFunctions()) { compiled.add(entry.name) }
        let scheduled = HashSet<FuncId>()
        for (i in 0..initializers.size) {
            if (compiled.contains(bchir.initFuncsForConsts[i])) { scheduled.add(initializers[i]) }
        }
        if (scheduled.isEmpty()) {
            dependencies.add(bchir)
            return
        }
        ProfileRecorder.RecordCodeInfo("ConstEval scheduled initializer count", { => scheduled.size })
        try (recorder = ProfileRecorder("ConstEval", "Evaluate and Rewrite")) {
            EvaluateInitializers(pkg, wire, dependencies, bchir, scheduled, jobs)
        }
        dependencies.add(bchir)
    }

    private func EvaluateInitializers(pkg: ChirArenaPackage, wire: ChirArenaWirePackage,
        dependencies: ArrayList<BCHIR>, bchir: BCHIR, scheduled: HashSet<FuncId>, jobs: Int64): Unit {
        let linker = BCHIRLinker(is32BitPointer: is32BitPointer)
        let inputs = ArrayList<BCHIR>(dependencies)
        inputs.add(bchir)
        let globals = linker.RunForConstEval(inputs)
        let linked = linker.GetLinkedBCHIR()
        // A normal linker EXIT returns INotRun without a value. Require the
        // interpreter to reach the end of the entire sequence of init calls.
        let code = linked.GetLinkedByteCode()
        code.Set(code.Size() - 1, OpCodeIndex(OpCode.BOOL))
        code.PushCell(1)
        code.PushOp(OpCode.EXIT)
        linked.Resize(code.Size() + BCHIRInterpreter.INTERNAL_PLAYGROUND_SIZE +
            BCHIRInterpreter.EXTERNAL_PLAYGROUND_SIZE)
        let interpreter = BCHIRInterpreter(linked, diag, is32BitPointer: is32BitPointer)
        interpreter.SetGlobalVars(globals)
        let errors = diag.GetErrorCount()
        if ((let ISuccess(value) <- interpreter.Run(baseIndex: 0)) && value.kind == InterpreterValueKind.IBOOL &&
            value.GetBool() && diag.GetErrorCount() == errors && !interpreter.RequiresRuntimeFinalizerRegistration()) {
            let rewritten = RewriteInitializers(pkg, interpreter, linker, scheduled, jobs)
            if (!rewritten.isEmpty()) {
                let scalars = BCHIR()
                let literals = ChirArenaWirePackage(wire.name, wire.types, [], globals: rewritten.toArray())
                CHIR2BCHIR.CompilePackage(literals, scalars, diag.GetSourceManager(), forConstEval: true,
                    is32BitPointer: is32BitPointer)
                for (entry in scalars.GetGlobalVars()) { bchir.AddGlobalVar(entry.name, entry.definition) }
            }
        }
    }

    private func HasConstInitializers(types: ChirTypeArena): Bool {
        // A package wire catalog can include globals beyond pkg.globals.
        return types.WithReadOnlyTypes({ =>
            for (id in 0..types.GlobalCount()) {
                let row = types.ReadGlobal(id)
                if (row.initializerKind == 2 && (row.attrBits & ArenaAttr(Attribute.CONST)) != 0) { return true }
            }
            false
        })
    }

    private func Initializers(pkg: ChirArenaPackage, owners: HashMap<GlobalId, FuncId>,
        candidates: ArrayList<FuncId>, candidateIds: HashSet<FuncId>, nonThrowing: HashSet<FuncId>,
        reads: HashMap<FuncId, HashSet<GlobalId>>): Array<FuncId> {
        let result = ArrayList<FuncId>()
        if (FollowInitCalls(pkg, pkg.initFunc, candidateIds, nonThrowing, HashSet<FuncId>(), result)) {
            return result.toArray()
        }
        let ordered = HashSet<FuncId>()
        let seeds = if (pkg.initFuncsForConstVar.isEmpty()) { candidates } else { pkg.initFuncsForConstVar }
        for (id in seeds) { OrderByGlobalReads(id, owners, reads, ordered, result) }
        return result.toArray()
    }

    private func FollowInitCalls(pkg: ChirArenaPackage, id: FuncId, candidates: HashSet<FuncId>,
        nonThrowing: HashSet<FuncId>, seen: HashSet<FuncId>, result: ArrayList<FuncId>): Bool {
        if (id == ARENA_INVALID_ID || !seen.add(id)) { return false }
        if (candidates.contains(id)) {
            result.add(id)
            return true
        }
        let body = pkg.GetBody(id) ?? return false
        if (body.RootGroup() == ARENA_INVALID_ID) { return false }
        let entry = body.ReadGroup(body.RootGroup()).entry
        let edges = HashMap<BlockId, Array<BlockId>>()
        let calls = HashMap<BlockId, ArrayList<FuncId>>()
        var hasAlternatives = false
        for (block in ArenaGroupBlocks(body, body.RootGroup())) {
            let row = body.ReadBlock(block)
            let successors = InitSuccessors(body, row.lastExpr, nonThrowing)
            edges[block] = successors
            hasAlternatives = hasAlternatives || successors.size > 1
            var expr = row.firstExpr
            while (expr != ARENA_INVALID_ID) {
                let kind = ArenaExprKind(body.ReadExpr(expr).kind)
                if (kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY) {
                    let callee = DirectCallee(body, expr)
                    if (callee != ARENA_INVALID_ID) {
                        let fn = pkg.typeArena.ReadFunction(callee)
                        if (candidates.contains(callee) || fn.kind == UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT)) ||
                            (fn.attrBits & ArenaAttr(Attribute.INITIALIZER)) != 0) {
                            let inBlock = calls.get(block) ?? ArrayList<FuncId>()
                            inBlock.add(callee)
                            calls[block] = inBlock
                        }
                    }
                }
                expr = body.ReadLink(expr).next
            }
        }
        if (calls.isEmpty()) { return false }

        let blocks = ArrayList<BlockId>()
        VisitInitPaths(edges, entry, blocks)
        blocks.reverse()
        for (block in blocks) {
            let inBlock = calls.get(block) ?? continue
            if (hasAlternatives && block != entry && VisitInitPaths(edges, entry, blocks, avoid: block)) { continue }
            for (callee in inBlock) { FollowInitCalls(pkg, callee, candidates, nonThrowing, seen, result) }
        }
        // The package initializer is authoritative even if every call is conditional or dead.
        return true
    }

    private func InitSuccessors(body: ChirFuncArena, term: ExprId, nonThrowing: HashSet<FuncId>): Array<BlockId> {
        if (term == ARENA_INVALID_ID) { return [] }
        let first = body.FirstSuccessor(term)
        let kind = ArenaExprKind(body.ReadExpr(term).kind)
        if (kind == ExprKind.BRANCH) {
            if ((let Some(condition) <- ArenaConstOf(body, body.Operand(term, 0))) &&
                condition.kind == UInt8(LiteralKindIndex(LiteralKind.BOOL))) {
                let edge = if (condition.bits != 0) { first } else { first + 1 }
                return [body.ReadValue(body.Operand(term, edge)).meta]
            }
        } else if (kind == ExprKind.MULTIBRANCH) {
            let selector = body.Operand(term, 0)
            if (let Some(condition) <- ArenaConstOf(body, selector)) {
                let ty = ArenaWireTypeKind(body.Types().ReadType(body.ReadValue(selector).typeId).kind)
                let key = BCHIRSwitchCaseValue(condition.bits, ty, is32BitPointer: is32BitPointer)
                let cases = body.Payload(term)
                for (i in 1u32..cases.len) {
                    if (key == BCHIRSwitchCaseValue(body.WordAt(cases, i), ty, is32BitPointer: is32BitPointer)) {
                        return [body.ReadValue(body.Operand(term, first + i)).meta]
                    }
                }
                return [body.ReadValue(body.Operand(term, first)).meta]
            }
        } else if (kind == ExprKind.TRY_APPLY && nonThrowing.contains(DirectCallee(body, term))) {
            // The interpreter publishes values only after every scheduled initializer returns normally.
            return [body.ReadValue(body.Operand(term, first)).meta]
        }
        return Array<BlockId>(Int64(body.OperandCount(term) - first), { i =>
            body.ReadValue(body.Operand(term, first + UInt32(i))).meta
        })
    }

    // Collect postorder, or check whether an exit or cycle can bypass a particular call block.
    private func VisitInitPaths(edges: HashMap<BlockId, Array<BlockId>>, entry: BlockId, order: ArrayList<BlockId>,
        avoid!: BlockId = ARENA_INVALID_ID): Bool {
        let pending = ArrayList<(BlockId, Bool)>([(entry, false)])
        let finished = HashMap<BlockId, Bool>()
        while (!pending.isEmpty()) {
            // Read before removing: upstream cjc -O2 yields zeros for `let (a, b) = list.remove(at: i)`.
            let last = pending.size - 1
            let (block, leaving) = pending[last]
            pending.remove(at: last)
            if (block == avoid) { continue }
            if (leaving) {
                finished[block] = true
                if (avoid == ARENA_INVALID_ID) { order.add(block) }
                continue
            }
            if (let Some(done) <- finished.get(block)) {
                if (!done && avoid != ARENA_INVALID_ID) { return true }
                continue
            }
            let successors = edges[block]
            if (successors.isEmpty() && avoid != ARENA_INVALID_ID) { return true }
            finished[block] = false
            pending.add((block, true))
            for (succ in successors) { pending.add((succ, false)) }
        }
        return false
    }

    private func DirectCallee(body: ChirFuncArena, expr: ExprId): FuncId {
        let value = body.Operand(expr, 0)
        return if (ArenaValueTag(value) == ARENA_FUNCTION) { body.ReadValue(value).meta } else { ARENA_INVALID_ID }
    }

    private func CollectSafeConstBodiesAndFilter(pkg: ChirArenaPackage, wire: ChirArenaWirePackage,
        dependencies: ArrayList<BCHIR>, candidateInitFuncs: Option<Array<FuncId>>): (Array<FuncId>, HashSet<FuncId>) {
        let types = pkg.typeArena
        let owners = HashMap<GlobalId, FuncId>()
        let candidates = ArrayList<FuncId>()
        let candidateIds = HashSet<FuncId>()
        for (id in wire.globals) {
            let row = types.ReadGlobal(id)
            if (row.initializerKind != 2 || (row.attrBits & ArenaAttr(Attribute.CONST)) == 0) { continue }
            owners[id] = row.initializer
            let fn = types.ReadFunction(row.initializer)
            if (fn.defined && fn.kind == UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT)) &&
                (fn.attrBits & ArenaAttr(Attribute.CONST)) != 0 && candidateIds.add(row.initializer)) {
                candidates.add(row.initializer)
            }
        }

        let local = HashMap<FuncId, ChirFuncArena>()
        let coreFunctions = if (wire.name == CORE_PACKAGE_NAME) { BCHIRDefaultFunctionMangledNames() }
            else { ArrayList<String>() }
        for (body in wire.functions) {
            let id = body.FunctionId()
            let fn = types.ReadFunction(id)
            if (fn.defined && body.RootGroup() != ARENA_INVALID_ID &&
                ((fn.attrBits & ArenaAttr(Attribute.CONST)) != 0 ||
                fn.kind == UInt8(FuncKindIndex(FuncKind.FINALIZER)) || arenaConstBchirFunctions.contains(types.ReadString(fn.name)) ||
                coreFunctions.contains(ConstBchirName(types, fn.name)))) { local[id] = body }
        }
        let imported = HashSet<String>()
        let importedFunctions = ArrayList<BCHIRNamedDefinition>()
        let importedGlobals = HashMap<String, Bool>()
        for (dependency in dependencies) {
            for (fn in dependency.GetFunctions()) {
                imported.add(fn.name)
                importedFunctions.add(fn)
            }
            for (entry in dependency.GetGlobalVars()) {
                // The linker takes the first definition and executes only this package's initializer list.
                if (importedGlobals.contains(entry.name)) { continue }
                let code = entry.definition
                importedGlobals[entry.name] = code.Size() > 0 &&
                    (code.Get(0) != OpCodeIndex(OpCode.NULLPTR) || code.GetMangledNameAnnotation(0).isEmpty())
            }
        }
        let importedReferences = HashMap<String, HashSet<String>>()
        for (fn in importedFunctions) {
            let code = fn.definition
            let refs = importedReferences.get(fn.name) ?? HashSet<String>()
            var offset = 0i64
            while (offset < code.Size()) {
                let op = OpCodeFromIndex(code.Get(offset))
                if (op == OpCode.INVOKE || op == OpCode.INVOKE_EXC) {
                    imported.remove(fn.name)
                }
                if (op == OpCode.CAPPLY) { imported.remove(fn.name) }
                // APPLY and APPLY_EXC can only call function values from linked FUNC or GVAR references.
                if (op == OpCode.FUNC || op == OpCode.GVAR) {
                    let name = code.GetMangledNameAnnotation(offset)
                    if (op == OpCode.GVAR && importedGlobals.contains(name)) {
                        if (!importedGlobals[name]) { imported.remove(fn.name) }
                    } else {
                        // The linker resolves GVAR without a global definition as a function.
                        refs.add(name)
                    }
                }
                // Match the linker's instruction layout so operand cells are never read as opcodes.
                offset += match (op) {
                    case OpCode.SWITCH => 4 + 3 * code.Get(offset + 2)
                    case OpCode.SYSCALL => 4 + code.Get(offset + 2)
                    case OpCode.CAPPLY => 3 + code.Get(offset + 1)
                    case OpCode.GETREF | OpCode.STOREINREF | OpCode.FIELD_TPL => 2 + code.Get(offset + 1)
                    case _ => 1 + GetOpCodeArgSize(op)
                }
            }
            importedReferences[fn.name] = refs
        }
        var importsChanged = true
        while (importsChanged) {
            importsChanged = false
            for ((name, refs) in importedReferences) {
                if (refs.any({ target => !imported.contains(target) }) && imported.remove(name)) { importsChanged = true }
            }
        }
        let excluded = HashSet<FuncId>()
        let reads = HashMap<FuncId, HashSet<GlobalId>>()
        let references = HashMap<FuncId, HashSet<FuncId>>()
        let callers = HashMap<FuncId, HashSet<FuncId>>()
        for ((id, body) in local) {
            let bodyReads = HashSet<GlobalId>()
            let bodyReferences = HashSet<FuncId>()
            for (block in 0..body.BlockCount()) {
                let row = body.ReadBlock(block)
                if (row.group == ARENA_INVALID_ID) { continue }
                let written = HashSet<GlobalId>()
                var expr = row.firstExpr
                while (expr != ARENA_INVALID_ID) {
                    let kind = ArenaExprKind(body.ReadExpr(expr).kind)
                    if (kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY) {
                        if (DirectCallee(body, expr) == ARENA_INVALID_ID) { excluded.add(id) }
                    } else if (kind == ExprKind.INVOKE || kind == ExprKind.TRY_INVOKE) {
                        excluded.add(id)
                    }
                    for (index in 0..body.OperandCount(expr)) {
                        let value = body.Operand(expr, index)
                        let tag = ArenaValueTag(value)
                        if (tag == ARENA_FUNCTION) {
                            let target = body.ReadValue(value).meta
                            if (local.contains(target)) {
                                bodyReferences.add(target)
                                let incoming = callers.get(target) ?? HashSet<FuncId>()
                                incoming.add(id)
                                callers[target] = incoming
                            } else if (!IsResolvedConstImport(body, value, imported, kind == ExprKind.APPLY && index == 0)) {
                                excluded.add(id)
                            }
                        } else if (tag == ARENA_GLOBAL && kind != ExprKind.DEBUGEXPR) {
                            let global = body.ReadValue(value).meta
                            if (kind == ExprKind.STORE && index == 1) {
                                written.add(global)
                            } else if (!written.contains(global)) {
                                let decl = types.ReadGlobal(global)
                                if (owners.contains(global)) {
                                    bodyReads.add(global)
                                } else if ((decl.attrBits & ArenaAttr(Attribute.IMPORTED)) != 0) {
                                    let localLiteral = decl.initializerKind == 1 &&
                                        (decl.attrBits & ArenaAttr(Attribute.CONST)) != 0
                                    if (!(importedGlobals.get(ConstBchirName(types, decl.name)) ?? localLiteral)) {
                                        excluded.add(id)
                                    }
                                }
                            }
                        }
                    }
                    expr = body.ReadLink(expr).next
                }
            }
            reads[id] = bodyReads
            references[id] = bodyReferences
        }
        let pendingReads = ArrayList<(FuncId, GlobalId)>()
        for ((id, globals) in reads) {
            for (global in globals) { pendingReads.add((id, global)) }
        }
        while (!pendingReads.isEmpty()) {
            // Read before removing, as in VisitInitPaths.
            let last = pendingReads.size - 1
            let (id, global) = pendingReads[last]
            pendingReads.remove(at: last)
            let incoming = callers.get(id) ?? continue
            for (caller in incoming) {
                if (reads[caller].add(global)) { pendingReads.add((caller, global)) }
            }
        }

        let nonThrowing = HashSet<FuncId>()
        for (id in candidates) {
            if (!excluded.contains(id)) { nonThrowing.add(id) }
        }
        var schedule: Array<FuncId> = []
        var narrowed = true
        while (narrowed) {
            schedule = candidateInitFuncs ?? Initializers(pkg, owners, candidates, candidateIds, nonThrowing, reads)
            let positions = HashMap<FuncId, Int64>()
            for (i in 0..schedule.size) {
                let id = schedule[i]
                if (!local.contains(id)) {
                    excluded.add(id)
                } else if ((types.ReadFunction(id).attrBits & ArenaAttr(Attribute.CONST)) != 0 &&
                    !positions.contains(id)) {
                    positions[id] = i
                }
            }
            var changed = true
            while (changed) {
                changed = false
                for ((id, bodyReads) in reads) {
                    if (excluded.contains(id)) { continue }
                    if (references[id].any({ target => excluded.contains(target) }) ||
                        bodyReads.any({ global => UnavailableProducer(id, owners[global], positions, excluded) })) {
                        excluded.add(id)
                        changed = true
                    }
                }
            }
            if (candidateInitFuncs.isSome()) { break }
            // A conditional or excluded callee cannot justify discarding its exception edge.
            narrowed = false
            for (id in candidates) {
                if ((!positions.contains(id) || excluded.contains(id)) && nonThrowing.remove(id)) { narrowed = true }
            }
        }
        let safe = ArrayList<FuncId>(schedule.size)
        for (id in schedule) {
            if (!excluded.contains(id)) { safe.add(id) }
        }
        return (safe.toArray(), excluded)
    }

    private func ConstBchirName(types: ChirTypeReader, name: StrId): String {
        let symbol = ArenaSymbolName(types, name)
        return if (name != ARENA_INVALID_ID && types.ReadString(name).startsWith("$")) { symbol[1..] } else { symbol }
    }

    private func IsResolvedConstImport(body: ChirFuncArena, value: ValId, imported: HashSet<String>,
        plainCallee: Bool): Bool {
        let types = body.Types()
        let fn = types.ReadFunction(body.ReadValue(value).meta)
        if ((fn.attrBits & ArenaAttr(Attribute.IMPORTED)) == 0) { return false }
        if (imported.contains(ConstBchirName(types, fn.name))) { return true }
        if (!plainCallee) { return false }
        let source = body.ValueNames(value)[1]
        if (source == ARENA_INVALID_ID) { return false }
        let name = types.ReadString(source)
        // These APPLY operands lower to the SIMD intrinsic implemented by the const interpreter.
        return name == "std.core:CJ_CORE_CanUseSIMD" ||
            (name == "CJ_CORE_CanUseSIMD" && (fn.attrBits & ArenaAttr(Attribute.FOREIGN)) != 0)
    }

    private func OrderByGlobalReads(id: FuncId, owners: HashMap<GlobalId, FuncId>,
        reads: HashMap<FuncId, HashSet<GlobalId>>, ordered: HashSet<FuncId>, result: ArrayList<FuncId>): Unit {
        if (!ordered.add(id)) { return }
        if (let Some(globals) <- reads.get(id)) {
            for (global in globals) { OrderByGlobalReads(owners[global], owners, reads, ordered, result) }
        }
        result.add(id)
    }

    private func UnavailableProducer(id: FuncId, producer: FuncId, positions: HashMap<FuncId, Int64>,
        excluded: HashSet<FuncId>): Bool {
        if (excluded.contains(producer)) { return true }
        let before = positions.get(producer) ?? return true
        return before >= (positions.get(id) ?? Int64.Max)
    }

    private func RewriteInitializers(pkg: ChirArenaPackage, interpreter: BCHIRInterpreter, linker: BCHIRLinker,
        scheduled: HashSet<FuncId>, jobs: Int64): HashSet<GlobalId> {
        let types = pkg.typeArena
        let scalar = ArrayList<FuncId>()
        let rewritten = HashSet<GlobalId>()
        let candidates = ArrayList<FuncId>()
        for (id in scheduled) { candidates.add(id) }
        sort(candidates, by: { a: FuncId, b: FuncId =>
            if (a < b) { Ordering.LT } else if (a > b) { Ordering.GT } else { Ordering.EQ }
        })
        for (id in candidates) {
            let old = pkg.GetBody(id) ?? continue
            let row = types.ReadFunction(id)
            if (row.kind != UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT)) ||
                (row.attrBits & ArenaAttr(Attribute.CONST)) == 0) { continue }
            let (body, entry, _) = ArenaCreateFunctionBody(pkg, id)
            let converter = ArenaInitializerValue(pkg, interpreter, body, entry)
            let constants = HashMap<GlobalId, ConstId>()
            var success = true
            for (block in ArenaGroupBlocks(old, old.RootGroup())) {
                var expr = old.ReadBlock(block).firstExpr
                while (expr != ARENA_INVALID_ID) {
                    if (ArenaExprKind(old.ReadExpr(expr).kind) == ExprKind.STORE) {
                        let dst = old.Operand(expr, 1)
                        if (ArenaValueTag(dst) == ARENA_GLOBAL) {
                            let global = old.ReadValue(dst).meta
                            let decl = types.ReadGlobal(global)
                            if (decl.initializerKind != 0) {
                                let varId = linker.GetGVARId(ArenaSymbolName(types, decl.name))
                                if (varId < 0) {
                                    success = false
                                    break
                                }
                                let ty = types.TypeArgument(decl.typeId, 0)
                                let value = interpreter.PeekValueOfGlobal(varId)
                                if ((let Some(constant) <- converter.Scalar(ty, value)) &&
                                    value.kind != InterpreterValueKind.INULLPTR) {
                                    constants[global] = constant
                                } else if (let Some(replacement) <- converter.Convert(ty, value)) {
                                    let location = body.CreateValue(ARENA_GLOBAL, decl.typeId, meta: global)
                                    body.AppendExpr(entry, ExprKind.STORE, [replacement, location])
                                } else {
                                    success = false
                                    break
                                }
                            }
                        }
                    }
                    expr = old.ReadLink(expr).next
                }
                if (!success) { break }
            }
            if (!success) { continue }
            for ((id, constant) in constants) {
                var global = types.ReadGlobal(id)
                global.initializerKind = 1
                global.initializer = constant
                types.SetGlobal(id, global)
                rewritten.add(id)
            }
            if (body.ExprCount() == 0 && !opts.enIncrementalCompilation) { scalar.add(id) }
            body.AppendExpr(entry, ExprKind.EXIT, [])
            pkg.SetBody(id, body)
        }
        if (scalar.isEmpty()) { return rewritten }
        let usesByInitializer = CollectInitializerUses(pkg, HashSet<FuncId>(scalar), jobs)
        let removed = HashSet<FuncId>()
        for (id in scalar) {
            let uses = usesByInitializer.get(id) ?? ArrayList<(FuncId, ExprId, Bool)>()
            if (uses.any({ use => !use[2] })) { continue }
            removed.add(id)
            ArenaDropFunctionBody(pkg, id)
        }
        if (removed.isEmpty()) { return rewritten }
        for (id in scalar) {
            if (!removed.contains(id)) { continue }
            if (let Some(uses) <- usesByInitializer.get(id)) {
                for ((fn, expr, _) in uses) {
                    let body = pkg.GetBody(fn) ?? continue
                    if (!body.IsDeleted(expr)) {
                        body.Unfreeze()
                        let row = body.ReadExpr(expr)
                        if (ArenaExprKind(row.kind) == ExprKind.TRY_APPLY) {
                            let block = body.ReadLink(expr).parent
                            let normal = body.Operand(expr, body.FirstSuccessor(expr))
                            body.RemoveExpr(expr)
                            body.AppendExpr(block, ExprKind.GOTO, [normal], loc: row.packedLoc)
                        } else {
                            body.RemoveExpr(expr)
                        }
                    }
                }
            }
        }
        var index = pkg.initFuncsForConstVar.size
        while (index > 0) {
            index--
            if (removed.contains(pkg.initFuncsForConstVar[index])) { pkg.initFuncsForConstVar.remove(at: index) }
        }
        pkg.MarkGlobalUsesDirty()
        return rewritten
    }

    private func CollectInitializerUses(pkg: ChirArenaPackage, scalar: HashSet<FuncId>, jobs: Int64):
        HashMap<FuncId, ArrayList<(FuncId, ExprId, Bool)>> {
        let rows = Array<Option<ArrayList<(FuncId, ExprId, Bool)>>>(Int64(pkg.typeArena.FunctionCount()), repeat: None)
        ArenaForEachFunction(pkg, jobs, { id, body =>
            let uses = ArrayList<(FuncId, ExprId, Bool)>()
            let record = { target: UInt64, expr: ExprId, removable: Bool =>
                if (target < UInt64(rows.size) && scalar.contains(UInt32(target))) {
                    uses.add((UInt32(target), expr, removable))
                }
            }
            for (expr in 0..body.ExprCount()) {
                let row = body.ReadExpr(expr)
                if ((row.flags & ARENA_DELETED) != 0) { continue }
                let kind = ArenaExprKind(row.kind)
                let call = (kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY) &&
                    (row.result == ARENA_INVALID_ID || body.ReadValue(row.result).userLen == 0)
                for (i in 0..body.FirstSuccessor(expr)) {
                    let operand = body.Operand(expr, i)
                    if (ArenaValueTag(operand) == ARENA_FUNCTION) {
                        record(UInt64(body.ReadValue(operand).meta), expr, call && i == 0)
                    }
                }
                if (kind == ExprKind.SPAWN || kind == ExprKind.TRY_SPAWN) {
                    record(body.WordAt(body.Payload(expr), 0), expr, false)
                }
                let annotations = body.ExprAnnotations(expr)
                for (i in 0..annotations.len) {
                    let annotation = body.ReadAnnotation(annotations, i)
                    if (annotation.present && annotation.kind == CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD) {
                        record(annotation.bits, expr, false)
                    }
                }
            }
            if (!uses.isEmpty()) { rows[Int64(id)] = Some(uses) }
        })
        let result = HashMap<FuncId, ArrayList<(FuncId, ExprId, Bool)>>()
        for (i in 0..rows.size) {
            let uses = rows[i] ?? continue
            for ((target, expr, removable) in uses) {
                let matches = result.get(target) ?? ArrayList<(FuncId, ExprId, Bool)>()
                if (matches.isEmpty()) { result[target] = matches }
                matches.add((UInt32(i), expr, removable))
            }
        }
        return result
    }
}

private class ArenaInitializerValue {
    private let pkg: ChirArenaPackage
    private let interpreter: BCHIRInterpreter
    private let body: ChirFuncArena
    private let block: BlockId
    private let types: ChirTypeArena

    init(pkg: ChirArenaPackage, interpreter: BCHIRInterpreter, body: ChirFuncArena, block: BlockId) {
        this.pkg = pkg
        this.interpreter = interpreter
        this.body = body
        this.block = block
        types = pkg.typeArena
    }

    @OverflowWrapping
    func Scalar(ty: ChirTypeId, val: InterpreterValue): Option<ConstId> {
        let kind = ArenaWireTypeKind(types.ReadType(ty).kind)
        // Bytecode imported from a CJO must agree with the declared width and signedness.
        let numericKind = match (kind) {
            case TypeKind.TYPE_INT8 => InterpreterValueKind.IINT8
            case TypeKind.TYPE_INT16 => InterpreterValueKind.IINT16
            case TypeKind.TYPE_INT32 => InterpreterValueKind.IINT32
            case TypeKind.TYPE_INT64 => InterpreterValueKind.IINT64
            case TypeKind.TYPE_INT_NATIVE => InterpreterValueKind.IINTNAT
            case TypeKind.TYPE_UINT8 => InterpreterValueKind.IUINT8
            case TypeKind.TYPE_UINT16 => InterpreterValueKind.IUINT16
            case TypeKind.TYPE_UINT32 => InterpreterValueKind.IUINT32
            case TypeKind.TYPE_UINT64 => InterpreterValueKind.IUINT64
            case TypeKind.TYPE_UINT_NATIVE => InterpreterValueKind.IUINTNAT
            case TypeKind.TYPE_FLOAT16 => InterpreterValueKind.IFLOAT16
            case TypeKind.TYPE_FLOAT32 => InterpreterValueKind.IFLOAT32
            case TypeKind.TYPE_FLOAT64 => InterpreterValueKind.IFLOAT64
            case _ => InterpreterValueKind.IINVALID
        }
        if (numericKind != InterpreterValueKind.IINVALID) {
            if (val.kind != numericKind) { return None }
            return if (val.IsIntLike()) {
                Some(ArenaScalarConstant(types, ty, LiteralKind.INT, UInt64(val.GetInt())))
            } else {
                Some(ArenaScalarConstant(types, ty, LiteralKind.FLOAT, val.GetFloat().toBits()))
            }
        }
        return match (kind) {
            case TypeKind.TYPE_RUNE =>
                if (val.kind == InterpreterValueKind.IRUNE) {
                    Some(ArenaScalarConstant(types, ty, LiteralKind.RUNE, UInt64(val.GetInt())))
                } else { None }
            case TypeKind.TYPE_BOOLEAN =>
                if (val.kind == InterpreterValueKind.IBOOL) {
                    Some(ArenaScalarConstant(types, ty, LiteralKind.BOOL, if (val.GetBool()) { 1 } else { 0 }))
                } else { None }
            case _ =>
                if (val.kind == InterpreterValueKind.INULLPTR) {
                    Some(ArenaScalarConstant(types, ty, LiteralKind.NULL, 0))
                }
                else { None }
        }
    }

    func Convert(ty: ChirTypeId, val: InterpreterValue): Option<ValId> {
        if (let Some(constant) <- Scalar(ty, val)) { return Some(ArenaConstant(body, block, constant)) }
        return match (ArenaWireTypeKind(types.ReadType(ty).kind)) {
            case TypeKind.TYPE_TUPLE => Sequence(ty, val, ExprKind.TUPLE)
            case TypeKind.TYPE_STRUCT =>
                let def = types.ReadDefinition(types.ReadType(ty).defId)
                if (types.ReadString(def.sourceName) == "String" && types.ReadString(def.packageName) == "std.core") {
                    StringValue(ty, val)
                } else if (val.kind == InterpreterValueKind.ITUPLE) {
                    let storage = Aggregate(ty, val.GetElementsRef())
                    storage.map({ loc => Emit(ty, ExprKind.LOAD, [loc]) })
                } else { None }
            case TypeKind.TYPE_ENUM => EnumValue(ty, val)
            case TypeKind.TYPE_REFTYPE => Reference(ty, val)
            case TypeKind.TYPE_VARRAY => Sequence(ty, val, ExprKind.VARRAY)
            case TypeKind.TYPE_UNIT => Some(ArenaConstant(body, block, ArenaScalarConstant(types, ty, LiteralKind.UNIT, 0)))
            case _ => None
        }
    }

    private func Emit(ty: ChirTypeId, kind: ExprKind, operands: Array<ValId>,
        payload!: Array<UInt64> = []): ValId {
        let result = body.CreateValue(ARENA_LOCAL, ty)
        body.AppendExpr(block, kind, operands, result: result, payload: payload)
        return result
    }

    private func Sequence(ty: ChirTypeId, val: InterpreterValue, kind: ExprKind): Option<ValId> {
        let tuple = kind == ExprKind.TUPLE
        if ((tuple && val.kind != InterpreterValueKind.ITUPLE) ||
            (!tuple && val.kind != InterpreterValueKind.IARRAY)) { return None }
        let content = val.GetElementsRef()
        if (tuple && content.size != Int64(types.ReadType(ty).argLen)) { return None }
        let elements = ArrayList<ValId>(content.size)
        for (i in 0..content.size) {
            let itemType = types.TypeArgument(ty, if (tuple) { UInt32(i) } else { 0u32 })
            elements.add(Convert(itemType, content[i]) ?? return None)
        }
        return Some(Emit(ty, kind, elements.toArray()))
    }

    private func StringValue(ty: ChirTypeId, val: InterpreterValue): Option<ValId> {
        if (val.kind != InterpreterValueKind.ITUPLE) { return None }
        let fields = val.GetElementsRef()
        if (fields.size < 3 || fields[1].kind != InterpreterValueKind.IUINT32 ||
            fields[2].kind != InterpreterValueKind.IUINT32 || fields[1].GetInt() != 0) {
            return None
        }
        let array = interpreter.DereferenceValue(fields[0]) ?? return None
        if (array.kind != InterpreterValueKind.IARRAY) { return None }
        let data = array.GetElementsRef()
        let size = fields[2].GetInt()
        if (size < 0 || size >= data.size) { return None }
        let bytes = Array<UInt8>(size, repeat: 0)
        for (i in 0..size) {
            if (data[i + 1].kind != InterpreterValueKind.IUINT8) { return None }
            bytes[i] = UInt8(data[i + 1].GetInt())
        }
        let text = unsafe { String.fromUtf8Unchecked(bytes) }
        let constant = ArenaScalarConstant(types, ty, LiteralKind.STRING, UInt64(types.strings.Intern(text)))
        return Some(ArenaConstant(body, block, constant))
    }

    private func Reference(ty: ChirTypeId, val: InterpreterValue): Option<ValId> {
        let declared = types.TypeArgument(ty, 0)
        if (!ArenaTypeIs(types, declared, TypeKind.TYPE_CLASS)) { return None }
        let value = interpreter.DereferenceValue(val) ?? return None
        if (value.kind != InterpreterValueKind.IOBJECT) { return None }
        let info = interpreter.GetBCHIR().GetClass(value.GetClassId()) ?? return None
        var actual = declared
        let def = types.ReadDefinition(types.ReadType(declared).defId)
        if (info.mangledName != types.ReadString(def.name)[1..]) {
            actual = ARENA_INVALID_ID
            for (id in 0..types.DefinitionCount()) {
                let candidate = types.ReadDefinition(id)
                if (candidate.kind == 2 && candidate.genericParams.len == 0 &&
                    types.ReadString(candidate.name)[1..] == info.mangledName) {
                    actual = candidate.typeId
                    break
                }
            }
            if (actual == ARENA_INVALID_ID) { return None }
        }
        let fields = Aggregate(actual, value.GetElementsRef()) ?? return None
        return Some(if (actual == declared) { fields } else { Emit(ty, ExprKind.CLASS_STATIC_CAST, [fields]) })
    }

    private func Aggregate(ty: ChirTypeId, content: ArrayList<InterpreterValue>): Option<ValId> {
        let fields = ArenaLayoutTypes(types, ty)
        if (fields.size != content.size) { return None }
        let storage = Emit(ArenaRefType(types, ty), ExprKind.ALLOCATE, [], payload: [UInt64(ty)])
        for (i in 0..fields.size) {
            let member = Convert(fields[i], content[i]) ?? return None
            body.AppendExpr(block, ExprKind.STORE_ELEMENT_REF, [member, storage], payload: [UInt64(i)])
        }
        return Some(storage)
    }

    private func EnumValue(ty: ChirTypeId, val: InterpreterValue): Option<ValId> {
        let def = types.ReadDefinition(types.ReadType(ty).defId)
        let option = ArenaOptionLike(types, def)
        let tagType = ArenaPrimitive(types, if (option) { TypeKind.TYPE_BOOLEAN } else { TypeKind.TYPE_UINT32 })
        let trivial = ArenaEnumTrivial(types, def)
        let items = if (trivial) { ArrayList<InterpreterValue>([val]) }
            else if (val.kind == InterpreterValueKind.ITUPLE) { val.GetElementsRef() }
            else { return None }
        if (items.isEmpty()) { return None }
        let tag = items[0]
        let index = if (option && !trivial && tag.kind == InterpreterValueKind.IBOOL) { if (tag.GetBool()) { 1i64 } else { 0i64 } }
            else if ((!option || trivial) && tag.kind == InterpreterValueKind.IUINT32) { tag.GetInt() } else { return None }
        if (index < 0 || index >= Int64(def.constructors.len)) { return None }
        let selector = ArenaConstant(body, block, ArenaScalarConstant(types, tagType,
            if (option) { LiteralKind.BOOL } else { LiteralKind.INT }, UInt64(index)))
        if (trivial) { return Some(Emit(ty, ExprKind.CLASS_STATIC_CAST, [selector])) }
        let payload = ArenaEnumPayloadTypes(types, ty, UInt32(index))
        if (items.size != payload.size + 1) { return None }
        let operands = ArrayList<ValId>([selector])
        for (i in 0..payload.size) { operands.add(Convert(payload[i], items[i + 1]) ?? return None) }
        return Some(Emit(ty, ExprKind.TUPLE, operands.toArray()))
    }
}
