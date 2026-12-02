package cjcj::chir

import std.collection.*
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::option.GlobalOptions

public class ArenaConstEval {
    private let diag: BasicDiagnosticEngine
    private let opts: GlobalOptions

    public init(diag: BasicDiagnosticEngine, opts!: GlobalOptions = GlobalOptions()) {
        this.diag = diag
        this.opts = opts
    }

    public func RunOnPackage(pkg: ChirArenaPackage, dependencies: ArrayList<BCHIR>,
        initFuncs!: Option<Array<FuncId>> = None): Unit {
        let wire = ArenaPhase5BWirePackage(pkg)
        let (initializers, unresolved) = CollectSafeConstBodiesAndFilter(pkg, initFuncs, wire.globals)
        // BCHIR lowers const bodies even when their initializers are unscheduled.
        let input = if (unresolved.isEmpty()) { wire } else {
            let functions = ArrayList<ChirFuncArena>()
            for (body in wire.functions) {
                if (!unresolved.contains(body.FunctionId())) { functions.add(body) }
            }
            ChirArenaWirePackage(wire.name, wire.types, functions.toArray(), globals: wire.globals,
                definitions: wire.definitions, initFunc: wire.initFunc, literalInit: wire.literalInit,
                access: wire.access, phase: wire.phase, path: wire.path)
        }
        let bchir = BCHIR()
        CHIR2BCHIR.CompilePackage(input, bchir, diag.GetSourceManager(),
            initFuncsForConstVar: initializers, forConstEval: true,
            incremental: opts.enIncrementalCompilation)
        dependencies.add(bchir)
        // The linker silently skips initializer names with no compiled body.
        let compiled = HashSet<String>()
        for (entry in bchir.GetFunctions()) { compiled.add(entry.name) }
        let scheduled = HashSet<FuncId>()
        for (i in 0..initializers.size) {
            if (compiled.contains(bchir.initFuncsForConsts[i])) { scheduled.add(initializers[i]) }
        }
        if (scheduled.isEmpty()) { return }
        let linker = BCHIRLinker()
        let globals = linker.RunForConstEval(dependencies)
        let linked = linker.GetLinkedBCHIR()
        // A normal linker EXIT returns INotRun without a value. Require the
        // interpreter to reach the end of the entire sequence of init calls.
        let code = linked.GetLinkedByteCode()
        code.Set(code.Size() - 1, OpCodeIndex(OpCode.BOOL))
        code.PushCell(1)
        code.PushOp(OpCode.EXIT)
        linked.Resize(code.Size() + BCHIRInterpreter.INTERNAL_PLAYGROUND_SIZE +
            BCHIRInterpreter.EXTERNAL_PLAYGROUND_SIZE)
        let interpreter = BCHIRInterpreter(linked, diag)
        interpreter.SetGlobalVars(globals)
        let errors = diag.GetErrorCount()
        if ((let ISuccess(value) <- interpreter.Run(baseIndex: 0)) && value.kind == InterpreterValueKind.IBOOL &&
            value.GetBool() && diag.GetErrorCount() == errors && !interpreter.RequiresRuntimeFinalizerRegistration()) {
            RewriteInitializers(pkg, interpreter, linker, scheduled)
        }
    }

    private func Initializers(pkg: ChirArenaPackage, globals: Array<GlobalId>,
        unresolved: HashSet<FuncId>): Array<FuncId> {
        let types = pkg.typeArena
        let candidates = ArrayList<FuncId>()
        let owners = HashMap<GlobalId, FuncId>()
        let candidateIds = HashSet<FuncId>()
        for (id in globals) {
            let row = types.ReadGlobal(id)
            if (row.initializerKind != 2 || (row.attrBits & ArenaAttr(Attribute.CONST)) == 0) { continue }
            let fn = types.ReadFunction(row.initializer)
            if (fn.defined && fn.kind == UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT)) &&
                (fn.attrBits & ArenaAttr(Attribute.CONST)) != 0) {
                owners[id] = row.initializer
                if (candidateIds.add(row.initializer)) { candidates.add(row.initializer) }
            }
        }
        let result = ArrayList<FuncId>()
        if ((let Some(body) <- pkg.GetBody(pkg.initFunc)) && body.RootGroup() != ARENA_INVALID_ID) {
            FollowInitCalls(pkg, pkg.initFunc, candidateIds, HashSet<FuncId>(), result)
        }
        if (result.isEmpty()) {
            let ordered = HashMap<FuncId, Bool>()
            let seeds = if (pkg.initFuncsForConstVar.isEmpty()) { candidates } else { pkg.initFuncsForConstVar }
            for (id in seeds) { OrderByGlobalReads(pkg, id, owners, ordered, result, unresolved) }
        }
        return result.toArray()
    }

    private func FollowInitCalls(pkg: ChirArenaPackage, id: FuncId, candidates: HashSet<FuncId>,
        seen: HashSet<FuncId>, result: ArrayList<FuncId>): Unit {
        if (!seen.add(id)) { return }
        if (candidates.contains(id)) {
            result.add(id)
            return
        }
        let body = pkg.GetBody(id) ?? return ()
        if (body.RootGroup() == ARENA_INVALID_ID) { return }
        let blocks = ArrayList<BlockId>()
        let pending = ArrayList<(BlockId, Bool)>([(body.ReadGroup(body.RootGroup()).entry, false)])
        let visited = HashSet<BlockId>()
        while (!pending.isEmpty()) {
            let (block, finished) = pending.remove(at: pending.size - 1)
            if (finished) {
                blocks.add(block)
                continue
            }
            if (!visited.add(block)) { continue }
            pending.add((block, true))
            let term = body.ReadBlock(block).lastExpr
            if (term != ARENA_INVALID_ID) {
                var i = body.OperandCount(term)
                while (i > body.FirstSuccessor(term)) {
                    i--
                    pending.add((body.ReadValue(body.Operand(term, i)).meta, false))
                }
            }
        }
        blocks.reverse()
        for (block in blocks) {
            // The terminator is the last expression in the arena block.
            var expr = body.ReadBlock(block).firstExpr
            while (expr != ARENA_INVALID_ID) {
                let kind = ArenaExprKind(body.ReadExpr(expr).kind)
                if (kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY) {
                    let callee = DirectCallee(body, expr)
                    if (callee != ARENA_INVALID_ID) {
                        let fn = pkg.typeArena.ReadFunction(callee)
                        if (candidates.contains(callee) || fn.kind == UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT)) ||
                            (fn.attrBits & ArenaAttr(Attribute.INITIALIZER)) != 0) {
                            FollowInitCalls(pkg, callee, candidates, seen, result)
                        }
                    }
                }
                expr = body.ReadLink(expr).next
            }
        }
    }

    private func DirectCallee(body: ChirFuncArena, expr: ExprId): FuncId {
        let value = body.Operand(expr, 0)
        return if (ArenaValueTag(value) == ARENA_FUNCTION) { body.ReadValue(value).meta } else { ARENA_INVALID_ID }
    }

    private func CollectSafeConstBodiesAndFilter(pkg: ChirArenaPackage, candidateInitFuncs: Option<Array<FuncId>>,
        globals: Array<GlobalId>): (Array<FuncId>, HashSet<FuncId>) {
        let callers = HashMap<FuncId, ArrayList<FuncId>>()
        let unresolved = HashSet<FuncId>()
        let pending = ArrayList<FuncId>()
        for (body in ArenaBodies(pkg)) {
            let id = body.FunctionId()
            for (expr in 0..body.ExprCount()) {
                if (body.IsDeleted(expr)) { continue }
                let kind = ArenaExprKind(body.ReadExpr(expr).kind)
                if (kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY) {
                    let callee = DirectCallee(body, expr)
                    if ((let Some(target) <- pkg.GetBody(callee)) && target.RootGroup() != ARENA_INVALID_ID) {
                        let incoming = callers.get(callee) ?? ArrayList<FuncId>()
                        incoming.add(id)
                        callers[callee] = incoming
                    } else if (unresolved.add(id)) { pending.add(id) }
                } else if ((kind == ExprKind.INVOKE || kind == ExprKind.TRY_INVOKE) && unresolved.add(id)) {
                    pending.add(id)
                }
            }
        }
        // Propagate to all callers, including callers in recursive cycles.
        while (!pending.isEmpty()) {
            let id = pending.remove(at: pending.size - 1)
            if (let Some(incoming) <- callers.get(id)) {
                for (caller in incoming) {
                    if (unresolved.add(caller)) { pending.add(caller) }
                }
            }
        }
        let initializers = ArrayList<FuncId>()
        for (id in candidateInitFuncs ?? Initializers(pkg, globals, unresolved)) {
            if (!unresolved.contains(id)) { initializers.add(id) }
        }
        return (initializers.toArray(), unresolved)
    }

    private func OrderByGlobalReads(pkg: ChirArenaPackage, id: FuncId, owners: HashMap<GlobalId, FuncId>,
        ordered: HashMap<FuncId, Bool>, result: ArrayList<FuncId>, unresolved: HashSet<FuncId>): Bool {
        if (let Some(done) <- ordered.get(id)) { return done }
        ordered[id] = false
        if (!FollowGlobalReads(pkg, id, owners, ordered, result, unresolved, HashSet<FuncId>())) { return false }
        ordered[id] = true
        result.add(id)
        return true
    }

    private func FollowGlobalReads(pkg: ChirArenaPackage, id: FuncId, owners: HashMap<GlobalId, FuncId>,
        ordered: HashMap<FuncId, Bool>, result: ArrayList<FuncId>, unresolved: HashSet<FuncId>,
        seen: HashSet<FuncId>): Bool {
        if (unresolved.contains(id)) { return false }
        if (!seen.add(id)) { return true }
        let body = pkg.GetBody(id) ?? return false
        if (body.RootGroup() == ARENA_INVALID_ID) { return false }
        var safe = true
        for (block in ArenaGroupBlocks(body, body.RootGroup())) {
            let written = HashSet<GlobalId>()
            var expr = body.ReadBlock(block).firstExpr
            while (expr != ARENA_INVALID_ID) {
                let kind = ArenaExprKind(body.ReadExpr(expr).kind)
                if (kind == ExprKind.LOAD || kind == ExprKind.STORE) {
                    let value = body.Operand(expr, if (kind == ExprKind.STORE) { 1u32 } else { 0u32 })
                    if (ArenaValueTag(value) == ARENA_GLOBAL) {
                        let global = body.ReadValue(value).meta
                        if (kind == ExprKind.STORE) {
                            written.add(global)
                        } else if ((let Some(dep) <- owners.get(global)) && !written.contains(global) &&
                            !OrderByGlobalReads(pkg, dep, owners, ordered, result, unresolved)) { safe = false }
                    }
                } else if (kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY) {
                    if (!FollowGlobalReads(pkg, DirectCallee(body, expr), owners, ordered, result, unresolved, seen)) {
                        safe = false
                    }
                }
                expr = body.ReadLink(expr).next
            }
        }
        return safe
    }

    private func RewriteInitializers(pkg: ChirArenaPackage, interpreter: BCHIRInterpreter, linker: BCHIRLinker,
        scheduled: HashSet<FuncId>): Unit {
        let types = pkg.typeArena
        let removed = HashSet<FuncId>()
        let candidates = ArenaBodies(pkg)
        for (old in candidates) {
            let id = old.FunctionId()
            let row = types.ReadFunction(id)
            if (!scheduled.contains(id) || row.kind != UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT)) ||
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
            }
            if (body.ExprCount() == 0 && !opts.enIncrementalCompilation) {
                removed.add(id)
                ArenaDropFunctionBody(pkg, id)
            } else {
                body.AppendExpr(entry, ExprKind.EXIT, [])
                pkg.SetBody(id, body)
            }
        }
        pkg.RebuildGlobalUses()
        if (removed.isEmpty()) { return }
        for (id in removed) {
            if (let Some(uses) <- pkg.funcUses.get(id)) {
                for ((fn, expr) in uses) {
                    let body = pkg.GetBody(fn).getOrThrow()
                    if (!body.IsDeleted(expr)) {
                        body.Unfreeze()
                        body.RemoveExpr(expr)
                    }
                }
            }
        }
        var index = pkg.initFuncsForConstVar.size
        while (index > 0) {
            index--
            if (removed.contains(pkg.initFuncsForConstVar[index])) { pkg.initFuncsForConstVar.remove(at: index) }
        }
        pkg.RebuildGlobalUses()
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

    func Scalar(ty: ChirTypeId, val: InterpreterValue): Option<ConstId> {
        let kind = ArenaWireTypeKind(types.ReadType(ty).kind)
        return match (kind) {
            case TypeKind.TYPE_INT8 | TypeKind.TYPE_INT16 | TypeKind.TYPE_INT32 | TypeKind.TYPE_INT64 |
                TypeKind.TYPE_INT_NATIVE | TypeKind.TYPE_UINT8 | TypeKind.TYPE_UINT16 | TypeKind.TYPE_UINT32 |
                TypeKind.TYPE_UINT64 | TypeKind.TYPE_UINT_NATIVE =>
                if (val.IsIntLike()) { Some(ArenaScalarConstant(types, ty, LiteralKind.INT, UInt64(val.GetInt()))) }
                else { None }
            case TypeKind.TYPE_FLOAT16 | TypeKind.TYPE_FLOAT32 | TypeKind.TYPE_FLOAT64 =>
                if (val.IsFloatLike()) { Some(ArenaScalarConstant(types, ty, LiteralKind.FLOAT, val.GetFloat().toBits())) }
                else { None }
            case TypeKind.TYPE_RUNE =>
                if (val.kind == InterpreterValueKind.IRUNE) {
                    Some(ArenaScalarConstant(types, ty, LiteralKind.RUNE, UInt64(val.GetInt())))
                } else { None }
            case TypeKind.TYPE_BOOLEAN =>
                if (val.kind == InterpreterValueKind.IBOOL) {
                    Some(ArenaScalarConstant(types, ty, LiteralKind.BOOL, if (val.GetBool()) { 1 } else { 0 }))
                } else { None }
            case _ =>
                if (val.kind == InterpreterValueKind.INULLPTR) { Some(ArenaScalarConstant(types, ty, LiteralKind.NULL, 0)) }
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
        if (fields.size < 3 || !fields[1].IsIntLike() || !fields[2].IsIntLike() || fields[1].GetInt() != 0) {
            return None
        }
        let array = interpreter.DereferenceValue(fields[0]) ?? return None
        if (array.kind != InterpreterValueKind.IARRAY) { return None }
        let data = array.GetElementsRef()
        let size = fields[2].GetInt()
        if (size < 0 || size >= data.size) { return None }
        let bytes = Array<UInt8>(size, repeat: 0)
        for (i in 0..size) {
            if (!data[i + 1].IsIntLike()) { return None }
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
        let index = if (tag.kind == InterpreterValueKind.IBOOL) { if (tag.GetBool()) { 1i64 } else { 0i64 } }
            else if (tag.IsIntLike()) { tag.GetInt() } else { return None }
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
