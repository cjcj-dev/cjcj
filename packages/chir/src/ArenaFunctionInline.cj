package cjcj::chir

import std.collection.*
import cjcj::option.{OptimizationLevel, enumIndex}

func ArenaOptRef(types: ChirTypeArena, base: ChirTypeId): ChirTypeId {
    var row = TypeSlot()
    row.kind = UInt8(TypeKindIndex(TypeKind.TYPE_REFTYPE))
    return types.InternType(row, [base])
}

func ArenaOptLiteral(body: ChirFuncArena, typeId: ChirTypeId, kind: LiteralKind, bits!: UInt64 = 0): ValId {
    let types = (body.Types() as ChirTypeArena).getOrThrow()
    var row = ConstSlot()
    row.typeId = typeId
    row.kind = UInt8(LiteralKindIndex(kind))
    row.bits = bits
    return body.CreateValue(ARENA_LITERAL, typeId, meta: types.InternConstant(row))
}

func ArenaOptFunctionNamed(types: ChirTypeReader, fn: FuncSlot, packageName: String,
    ownerName: String, name: String): Bool {
    if (fn.sourceName == ARENA_INVALID_ID || fn.packageName == ARENA_INVALID_ID ||
        types.ReadString(fn.sourceName) != name || types.ReadString(fn.packageName) != packageName) { return false }
    if (fn.owner == ARENA_INVALID_ID) { return ownerName.isEmpty() }
    let owner = types.ReadDefinition(fn.owner)
    return owner.sourceName != ARENA_INVALID_ID && types.ReadString(owner.sourceName) == ownerName
}

private func ArenaSetFuncAttr(types: ChirTypeArena, id: FuncId, attr: Attribute): Unit {
    var row = types.ReadFunction(id)
    let index = AttributeIndex(attr)
    let mask = 1u64 << UInt64(index % 64)
    if (index < 64) {
        if ((row.attrBits & mask) != 0) { return }
        row.attrBits |= mask
    } else {
        if ((row.attrHigh & mask) != 0) { return }
        row.attrHigh |= mask
    }
    types.SetFunction(id, row)
}

private func ArenaIsConstructorFunc(fn: FuncSlot): Bool {
    return (fn.kind == UInt8(FuncKindIndex(FuncKind.CLASS_CONSTRUCTOR)) ||
        fn.kind == UInt8(FuncKindIndex(FuncKind.STRUCT_CONSTRUCTOR)) ||
        fn.kind == UInt8(FuncKindIndex(FuncKind.PRIMAL_CLASS_CONSTRUCTOR)) ||
        fn.kind == UInt8(FuncKindIndex(FuncKind.PRIMAL_STRUCT_CONSTRUCTOR))) &&
        !ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.STATIC)
}

private func ArenaIsGenericOrThisType(types: ChirTypeReader, id: ChirTypeId): Bool {
    if (id == ARENA_INVALID_ID) { return false }
    let row = types.ReadType(id)
    if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC)) ||
        row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_THIS))) { return true }
    for (i in 0..row.argLen) {
        if (ArenaIsGenericOrThisType(types, types.TypeArgument(id, i))) { return true }
    }
    return false
}

private func ArenaIsScalarCaptureType(types: ChirTypeReader, id: ChirTypeId): Bool {
    if (id == ARENA_INVALID_ID) { return false }
    let kind = ArenaWireTypeKind(types.ReadType(id).kind)
    let idx = TypeKindIndex(kind)
    return (idx >= TypeKindIndex(TypeKind.TYPE_INT8) && idx <= TypeKindIndex(TypeKind.TYPE_FLOAT64)) ||
        kind == TypeKind.TYPE_BOOLEAN || kind == TypeKind.TYPE_RUNE
}

public struct ArenaInlinePolicy {
    public let optimizationLevel: OptimizationLevel
    // CHIR has no serialized ALWAYS_INLINE attribute. Feature wiring can
    // supply forced inline requests here without allocating declaration metadata.
    public let alwaysInline: Array<FuncId>

    public init(optimizationLevel!: OptimizationLevel = OptimizationLevel.O2, alwaysInline!: Array<FuncId> = []) {
        this.optimizationLevel = optimizationLevel
        this.alwaysInline = alwaysInline
    }
}

public class ArenaFunctionInline {
    private let pkg: ChirArenaPackage
    private let policy: ArenaInlinePolicy
    private let forced: HashSet<FuncId>
    private let effects = ArenaOptEffectMap()
    private let graph: ArenaCallGraph

    public init(pkg: ChirArenaPackage, policy!: ArenaInlinePolicy = ArenaInlinePolicy()) {
        this.pkg = pkg
        this.policy = policy
        forced = HashSet<FuncId>(policy.alwaysInline)
        graph = ArenaCallGraph(pkg)
    }

    public func GetEffectMap(): ArenaOptEffectMap { effects }

    public func RunOnPackage(): Int64 {
        var changed = 0i64
        for (component in graph.DirectBottomUpSCCs()) {
            for (id in component) {
                let body = pkg.GetBody(id) ?? continue
                let _ = PreserveThrowBoundary(id, body)
                let caller = pkg.typeArena.ReadFunction(id)
                if (caller.kind == UInt8(FuncKindIndex(FuncKind.ANNOFACTORY_FUNC)) ||
                    (caller.sourceName != ARENA_INVALID_ID && pkg.typeArena.ReadString(caller.sourceName) == "$toAny")) {
                    continue
                }
                var inlined = 0i64
                var budgetCount = 0i64
                for (expr in 0..body.ExprCount()) {
                    let (didInline, counted) = TryInlineInternal(body, expr, budgetCount, false)
                    if (didInline) {
                        inlined++
                        if (counted) { budgetCount++ }
                    }
                }
                let outlined = OutlineThrowConstructions(id, body)
                if (inlined != 0 || outlined != 0) {
                    body.Freeze(verify: ChirArenaVerifier.ShouldVerifyByDefault())
                    body.Unfreeze()
                }
                changed += inlined
            }
        }
        return changed
    }

    // This entry point also serves the ArrayList-specific inliner. Forced
    // requests still obey legality, NO_INLINE and the recursive-cycle guard.
    func TryInline(body: ChirFuncArena, expr: ExprId, count!: Int64 = 0, force!: Bool = false): Bool {
        TryInlineInternal(body, expr, count, force)[0]
    }

    private func TryInlineInternal(body: ChirFuncArena, expr: ExprId, count: Int64, force: Bool): (Bool, Bool) {
        if (body.IsDeleted(expr)) { return (false, false) }
        let kind = ArenaExprKind(body.ReadExpr(expr).kind)
        if (kind != ExprKind.APPLY && kind != ExprKind.TRY_APPLY) { return (false, false) }
        let value = body.Operand(expr, 0)
        if (ArenaValueTag(value) != ARENA_FUNCTION) { return (false, false) }
        let target = body.ReadValue(value).meta
        if (target == body.FunctionId() || graph.IsDirectRecursive(target)) { return (false, false) }
        let callee = pkg.GetBody(target) ?? return (false, false)
        if (PreserveThrowBoundary(target, callee)) { return (false, false) }
        let types = pkg.typeArena
        let row = types.ReadFunction(target)
        if (row.signature == ARENA_INVALID_ID || Blacklisted(types, row)) { return (false, false) }
        let parent = body.ReadBlock(body.ReadLink(expr).parent)
        if (parent.exprCount >= 10000 || (parent.lastExpr != ARENA_INVALID_ID &&
            ArenaExprKind(body.ReadExpr(parent.lastExpr).kind) == ExprKind.RAISE_EXCEPTION)) { return (false, false) }
        let unlimited = force || forced.contains(target) || Whitelisted(types, row)
        if (!unlimited) {
            if (count >= 20 || !WithinCost(callee, row)) { return (false, false) }
        }
        let root = callee.RootGroup()
        if (root == ARENA_INVALID_ID) { return (false, false) }
        let group = callee.ReadGroup(root)
        if (group.entry == ARENA_INVALID_ID) { return (false, false) }
        if (group.paramLen + 1 != body.FirstSuccessor(expr)) { return (false, false) }
        let expansion = ArenaInlineExpansion(types, body, expr, callee)
        if (!expansion.Prepare()) { return (false, false) }
        pkg.MarkGlobalUsesDirty()
        expansion.Run()
        ArenaOptClearWirePredecessors(pkg, body)
        effects.Record(target, body.FunctionId())
        return (true, !unlimited)
    }

    // Mark acyclic Nothing-returning exception-raising helpers NO_INLINE so
    // neither CHIR nor LLVM inlines cold throw frames into hot callers.
    private func PreserveThrowBoundary(id: FuncId, body: ChirFuncArena): Bool {
        let types = pkg.typeArena
        let row = types.ReadFunction(id)
        if (row.signature == ARENA_INVALID_ID) { return false }
        let sig = types.ReadType(row.signature)
        if (sig.argLen == 0 ||
            !ArenaOptKind(types, types.TypeArgument(row.signature, sig.argLen - 1), TypeKind.TYPE_NOTHING)) {
            return false
        }
        let root = body.RootGroup()
        if (root == ARENA_INVALID_ID) { return false }
        var current = body.ReadGroup(root).entry
        let visited = HashSet<BlockId>()
        while (current != ARENA_INVALID_ID) {
            if (!visited.add(current)) { return false }
            let term = body.ReadBlock(current).lastExpr
            if (term == ARENA_INVALID_ID || !body.IsTerminator(term)) { return false }
            let kind = ArenaExprKind(body.ReadExpr(term).kind)
            if (kind == ExprKind.RAISE_EXCEPTION) {
                if (body.OperandCount(term) != body.FirstSuccessor(term)) { return false }
                ArenaSetFuncAttr(types, id, Attribute.NO_INLINE)
                return true
            }
            if (kind != ExprKind.GOTO) { return false }
            let first = body.FirstSuccessor(term)
            if (body.OperandCount(term) - first != 1) { return false }
            let target = body.Operand(term, first)
            if (ArenaValueTag(target) != ARENA_BLOCK) { return false }
            current = body.ReadValue(target).meta
        }
        return false
    }

    // Outline cold exception-construction suffixes before LLVM creates
    // aggregate entry slots in the hot caller frame.
    private func OutlineThrowConstructions(callerId: FuncId, body: ChirFuncArena): Int64 {
        let types = pkg.typeArena
        let row = types.ReadFunction(callerId)
        if (row.signature == ARENA_INVALID_ID) { return 0 }
        let sig = types.ReadType(row.signature)
        if (sig.argLen == 0) { return 0 }
        let retType = types.TypeArgument(row.signature, sig.argLen - 1)
        if (ArenaOptAttr(row.attrBits, row.attrHigh, Attribute.IMPORTED) ||
            row.genericDecl != ARENA_INVALID_ID || row.genericParams.len != 0 ||
            ArenaIsGenericOrThisType(types, row.signature) ||
            ArenaOptKind(types, retType, TypeKind.TYPE_NOTHING) || (sig.flags & 2) != 0) {
            return 0
        }
        for (attr in [Attribute.NO_HEAP_ALLOC, Attribute.NO_WRITE_BARRIER, Attribute.NO_WRITE_BARRIER_REC,
            Attribute.NO_STACK_GROW, Attribute.SYSTEM_STACK, Attribute.FOREIGN]) {
            if (ArenaOptAttr(row.attrBits, row.attrHigh, attr)) { return 0 }
        }
        let root = body.RootGroup()
        if (root == ARENA_INVALID_ID) { return 0 }
        let rootSlot = body.ReadGroup(root)
        let blocks = Array<BlockId>(Int64(rootSlot.blockLen), { i =>
            body.IdAt(ArenaSpan(start: rootSlot.blockStart, len: rootSlot.blockLen), UInt32(i))
        })
        var outlined = 0i64
        for (block in blocks) {
            let bslot = body.ReadBlock(block)
            if ((bslot.flags & ARENA_LANDING_PAD) != 0 || bslot.exprCount < 4) { continue }
            let e3 = bslot.lastExpr
            if (e3 == ARENA_INVALID_ID) { continue }
            let e2 = body.ReadLink(e3).prev
            if (e2 == ARENA_INVALID_ID) { continue }
            let e1 = body.ReadLink(e2).prev
            if (e1 == ARENA_INVALID_ID) { continue }
            let e0 = body.ReadLink(e1).prev
            if (e0 == ARENA_INVALID_ID) { continue }
            let suffix = [e0, e1, e2, e3]
            if (!IsCompleteThrowConstruction(body, suffix)) { continue }
            let captures = ArrayList<ValId>()
            if (!CollectThrowCaptures(body, suffix, captures)) { continue }
            OutlineThrowConstruction(callerId, body, block, suffix, captures)
            outlined++
        }
        return outlined
    }

    private func IsCompleteThrowConstruction(body: ChirFuncArena, exprs: Array<ExprId>): Bool {
        if (ArenaExprKind(body.ReadExpr(exprs[0]).kind) != ExprKind.APPLY ||
            ArenaExprKind(body.ReadExpr(exprs[1]).kind) != ExprKind.ALLOCATE ||
            ArenaExprKind(body.ReadExpr(exprs[2]).kind) != ExprKind.APPLY ||
            ArenaExprKind(body.ReadExpr(exprs[3]).kind) != ExprKind.RAISE_EXCEPTION ||
            body.OperandCount(exprs[3]) != body.FirstSuccessor(exprs[3])) {
            return false
        }
        let types = pkg.typeArena
        let msgRes = body.ReadExpr(exprs[0]).result
        let allocRes = body.ReadExpr(exprs[1]).result
        let ctorRes = body.ReadExpr(exprs[2]).result
        if (msgRes == ARENA_INVALID_ID || allocRes == ARENA_INVALID_ID || ctorRes == ARENA_INVALID_ID) {
            return false
        }
        let aggregateTy = body.ReadValue(msgRes).typeId
        let allocTy = UInt32(body.WordAt(body.Payload(exprs[1]), 0))
        if ((!ArenaOptKind(types, aggregateTy, TypeKind.TYPE_STRUCT) &&
            !ArenaOptKind(types, aggregateTy, TypeKind.TYPE_TUPLE)) ||
            !ArenaOptKind(types, allocTy, TypeKind.TYPE_CLASS) ||
            ArenaIsGenericOrThisType(types, allocTy)) {
            return false
        }
        let ctorCallee = body.Operand(exprs[2], 0)
        if (ArenaValueTag(ctorCallee) != ARENA_FUNCTION) { return false }
        let ctorRow = types.ReadFunction(body.ReadValue(ctorCallee).meta)
        let ctorEnd = body.FirstSuccessor(exprs[2])
        if (!ArenaIsConstructorFunc(ctorRow) || ctorEnd < 2 || body.Operand(exprs[2], 1) != allocRes ||
            body.FirstSuccessor(exprs[3]) < 1 || body.Operand(exprs[3], 0) != ctorRes) {
            return false
        }
        var hasMsg = false
        for (i in 1u32..ctorEnd) {
            if (body.Operand(exprs[2], i) == msgRes) { hasMsg = true; break }
        }
        if (!hasMsg) { return false }
        for (call in [exprs[0], exprs[2]]) {
            if (ArenaValueTag(body.Operand(call, 0)) != ARENA_FUNCTION) { return false }
            let payload = body.Payload(call)
            let thisTy = UInt32(body.WordAt(payload, 1))
            if (thisTy != ARENA_INVALID_ID && ArenaIsGenericOrThisType(types, thisTy)) { return false }
            let instArgs = ArenaSpan.Unpack(body.WordAt(payload, 0))
            for (i in 0..instArgs.len) {
                if (ArenaIsGenericOrThisType(types, body.IdAt(instArgs, i))) { return false }
            }
        }
        return true
    }

    private func CollectThrowCaptures(body: ChirFuncArena, exprs: Array<ExprId>, captures: ArrayList<ValId>): Bool {
        let types = pkg.typeArena
        let produced = HashSet<ValId>()
        let suffixSet = HashSet<ExprId>(exprs)
        let rootRet = body.ReadGroup(body.RootGroup()).returnValue
        for (expr in exprs) {
            let res = body.ReadExpr(expr).result
            if (res == ARENA_INVALID_ID) { continue }
            if (res == rootRet || ArenaIsGenericOrThisType(types, body.ReadValue(res).typeId)) { return false }
            produced.add(res)
            let row = body.ReadValue(res)
            for (i in 0..row.userLen) {
                if (!suffixSet.contains(body.User(res, i))) { return false }
            }
        }
        let available = HashSet<ValId>()
        for (expr in exprs) {
            for (i in 0..body.FirstSuccessor(expr)) {
                let operand = body.Operand(expr, i)
                if (available.contains(operand)) { continue }
                if (produced.contains(operand)) { return false }
                if (ArenaValueTag(operand) == ARENA_FUNCTION) { continue }
                let ty = body.ReadValue(operand).typeId
                if (!ArenaIsScalarCaptureType(types, ty)) { return false }
                if (!captures.contains(operand)) { captures.add(operand) }
            }
            let res = body.ReadExpr(expr).result
            if (res != ARENA_INVALID_ID) { available.add(res) }
        }
        return true
    }

    private func OutlineThrowConstruction(callerId: FuncId, body: ChirFuncArena, block: BlockId,
        exprs: Array<ExprId>, captures: ArrayList<ValId>): Unit {
        let types = pkg.typeArena
        var nothingRow = TypeSlot()
        nothingRow.kind = UInt8(TypeKindIndex(TypeKind.TYPE_NOTHING))
        let nothing = types.InternType(nothingRow, [])
        let sigArgs = Array<ChirTypeId>(captures.size + 1, { i =>
            if (i < captures.size) { body.ReadValue(captures[i]).typeId } else { nothing }
        })
        var sigRow = TypeSlot()
        sigRow.kind = UInt8(TypeKindIndex(TypeKind.TYPE_FUNC))
        let helperSig = types.InternType(sigRow, sigArgs)
        let callerRow = types.ReadFunction(callerId)
        let rawCaller = ArenaSymbolName(types, callerRow.name)
        let callerName = if (rawCaller.isEmpty()) { "fn" + callerId.toString() } else { rawCaller }
        let packageName = if (!pkg.name.isEmpty()) { pkg.name } else { ArenaSymbolName(types, callerRow.packageName) }
        let (bname, _) = body.ValueNames(body.ReadBlock(block).value)
        let blockId = if (bname != ARENA_INVALID_ID) { types.ReadString(bname) } else { "#" + block.toString() }
        let helperBase = callerName + ".throw." + packageName + "." + blockId
        var helperRow = FuncSlot()
        helperRow.signature = helperSig
        helperRow.sourceSignature = helperSig
        helperRow.name = types.strings.Intern("@" + helperBase)
        helperRow.sourceName = types.strings.Intern("")
        helperRow.linkageName = types.strings.Intern("")
        helperRow.packageName = types.strings.Intern(packageName)
        helperRow.kind = UInt8(FuncKindIndex(FuncKind.DEFAULT))
        helperRow.linkage = UInt8(LinkageToInt(Linkage.INTERNAL))
        helperRow.defined = true
        helperRow.attrBits = ArenaAttr(Attribute.COMPILER_ADD) | ArenaAttr(Attribute.NO_INLINE) |
            ArenaAttr(Attribute.NO_REFLECT_INFO) | ArenaAttr(Attribute.NO_DEBUG_INFO)
        let helperId = types.AddFunction(helperRow)
        ArenaSetFunctionLinkage(pkg, helperId, helperRow.linkage)
        let (helperBody, entry, helperParams) = ArenaCreateFunctionBody(pkg, helperId)
        let replacements = HashMap<ValId, ValId>()
        for (i in 0..captures.size) { replacements[captures[i]] = helperParams[i] }
        for (expr in exprs) {
            let kind = ArenaExprKind(body.ReadExpr(expr).kind)
            let operands = Array<ValId>(Int64(body.OperandCount(expr)), { i =>
                let op = body.Operand(expr, UInt32(i))
                if (let Some(rep) <- replacements.get(op)) { rep }
                else if (ArenaValueTag(op) == ARENA_FUNCTION) {
                    let vrow = body.ReadValue(op)
                    let clonedFn = helperBody.CreateValue(ARENA_FUNCTION, vrow.typeId, meta: vrow.meta)
                    let (vlow, vhigh) = body.ValueAttributes(op)
                    let (vname, vsrc) = body.ValueNames(op)
                    helperBody.SetValueMetadata(clonedFn, vrow.typeId, vlow, vhigh, name: vname, sourceName: vsrc, loc: 0)
                    clonedFn
                } else { op }
            })
            let span = body.Payload(expr)
            let words = Array<UInt64>(Int64(span.len), { i => body.WordAt(span, UInt32(i)) })
            if (kind == ExprKind.APPLY) {
                let instSpan = ArenaSpan.Unpack(words[0])
                let instIds = Array<UInt32>(Int64(instSpan.len), { i => body.IdAt(instSpan, UInt32(i)) })
                words[0] = helperBody.StoreIds(instIds).Pack()
            }
            let srcRes = body.ReadExpr(expr).result
            let dstRes = if (srcRes == ARENA_INVALID_ID) { ARENA_INVALID_ID } else {
                let vrow = body.ReadValue(srcRes)
                let cloned = helperBody.CreateValue(ARENA_LOCAL, vrow.typeId, meta: vrow.meta)
                let (vlow, vhigh) = body.ValueAttributes(srcRes)
                let (vname, vsrc) = body.ValueNames(srcRes)
                helperBody.SetValueMetadata(cloned, vrow.typeId, vlow, vhigh, name: vname, sourceName: vsrc, loc: 0)
                let vannos = body.ValueAnnotations(srcRes)
                if (vannos.len != 0) {
                    helperBody.SetValueAnnotations(cloned, CopyAnnotationsCrossBody(body, helperBody, vannos))
                }
                replacements[srcRes] = cloned
                cloned
            }
            let created = helperBody.AppendExpr(entry, kind, operands, result: dstRes, payload: words, loc: 0)
            let (elow, ehigh) = body.ExprAttributes(expr)
            if (elow != 0 || ehigh != 0) { helperBody.SetExprAttributes(created, elow, ehigh) }
            let eannos = body.ExprAnnotations(expr)
            if (eannos.len != 0) {
                helperBody.SetExprAnnotations(created, CopyAnnotationsCrossBody(body, helperBody, eannos))
            }
        }
        helperBody.Freeze(verify: ChirArenaVerifier.ShouldVerifyByDefault())
        helperBody.Unfreeze()
        pkg.AddFunctionBody(helperId, helperBody)
        body.Unfreeze()
        let callLoc = body.ReadExpr(exprs[0]).packedLoc
        var idx = exprs.size
        while (idx > 0) {
            idx--
            body.RemoveExpr(exprs[idx])
        }
        let _ = ArenaEmitCall(body, block, helperId, captures.toArray(), loc: callLoc, resultType: nothing)
        body.AppendExpr(block, ExprKind.EXIT, [])
        pkg.MarkGlobalUsesDirty()
        ArenaOptClearWirePredecessors(pkg, body)
        effects.Record(helperId, callerId)
    }

    private func CopyAnnotationsCrossBody(src: ChirFuncArena, dst: ChirFuncArena,
        span: ArenaSpan): Array<ArenaAnnotationSlot> {
        Array<ArenaAnnotationSlot>(Int64(span.len), { i =>
            let row = src.ReadAnnotation(span, UInt32(i))
            let bits = if (row.kind == CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING) {
                if (row.bits == 0) { 0u64 } else { dst.EncodeLocation(src.DecodeLocation(row.bits)) }
            } else if (row.kind == ARENA_ANNOTATION_FACTORY_INFO) {
                let ids = ArenaSpan.Unpack(row.bits)
                dst.StoreIds(Array<UInt32>(Int64(ids.len), { j => src.IdAt(ids, UInt32(j)) })).Pack()
            } else { row.bits }
            ArenaAnnotationSlot(row.kind, bits, present: row.present)
        })
    }

    private func Blacklisted(types: ChirTypeReader, fn: FuncSlot): Bool {
        if (ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.NO_INLINE) ||
            ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.EXCLAVE) ||
            ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.SYSTEM_STACK) ||
            (types.ReadType(fn.signature).flags & 2) != 0 ||
            fn.kind == UInt8(FuncKindIndex(FuncKind.MACRO_FUNC)) ||
            fn.kind == UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT)) ||
            fn.kind == UInt8(FuncKindIndex(FuncKind.MAIN_ENTRY))) { return true }
        if (ArenaOptFunctionNamed(types, fn, "std.core", "Future", "init") ||
            ArenaOptFunctionNamed(types, fn, "std.core", "", "arrayInitByFunction")) { return true }
        if (fn.packageName == ARENA_INVALID_ID || fn.sourceName == ARENA_INVALID_ID) { return false }
        let name = types.ReadString(fn.sourceName)
        let pkgName = types.ReadString(fn.packageName)
        return (pkgName == "std.fs" && name == "callNativeFunc") ||
            (pkgName == "std.overflow" && (name == "wrappingShl" || name == "wrappingShr"))
    }

    private func Whitelisted(types: ChirTypeReader, fn: FuncSlot): Bool {
        if (fn.kind == UInt8(FuncKindIndex(FuncKind.INSTANCEVAR_INIT)) ||
            ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.OBJ_C_FOREIGN)) { return true }
        if (fn.owner == ARENA_INVALID_ID || fn.sourceName == ARENA_INVALID_ID || fn.packageName == ARENA_INVALID_ID) {
            return false
        }
        let def = types.ReadDefinition(fn.owner)
        if (def.sourceName == ARENA_INVALID_ID) { return false }
        let name = types.ReadString(fn.sourceName)
        match ((types.ReadString(fn.packageName), types.ReadString(def.sourceName))) {
            case ("std.core", "Array") => ["get", "set", "[]", "copyTo"].contains(name)
            case ("std.core", "Rune") => name == "utf8Size"
            case ("std.core", "String") => name == "[]"
            case ("std.collection", "ArrayList") =>
                ["init", "get", "set", "append", "[]", "checkRange", "remove"].contains(name)
            case ("std.collection", "HashSet") => name == "==" || name == "!="
            case _ => false
        }
    }

    private func WithinCost(body: ChirFuncArena, fn: FuncSlot): Bool {
        var threshold = if (graph.DirectCallCount(body.FunctionId()) == 1) { 24i64 } else { 20i64 }
        let types = body.Types()
        if (enumIndex(policy.optimizationLevel) < enumIndex(OptimizationLevel.Os)) {
            if (ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.OPERATOR)) { threshold = 24 }
            let signature = types.ReadType(fn.signature)
            for (i in 0..(max(1u32, signature.argLen) - 1)) {
                if (ArenaOptKind(types, types.TypeArgument(fn.signature, i), TypeKind.TYPE_FUNC)) {
                    threshold = 40
                    break
                }
            }
        }
        var size = 0i64
        for (id in 0..body.ExprCount()) {
            if (!body.IsDeleted(id) && ArenaExprKind(body.ReadExpr(id).kind) != ExprKind.LAMBDA) {
                size++
                if (size > threshold) { return false }
            }
        }
        return true
    }
}

func ArenaOptClearWirePredecessors(pkg: ChirArenaPackage, body: ChirFuncArena): Unit {
    let orders = pkg.wireMetadata.predecessorOrder
    if (orders.isEmpty()) { return }
    let prefix = UInt64(body.FunctionId()) << 32
    for (block in 0..body.BlockCount()) { orders.remove(prefix | UInt64(block)) }
}

func ArenaOptRetargetReturnSlots(body: ChirFuncArena, from: ValId, to: ValId): Unit {
    for (id in 0..body.GroupCount()) {
        let group = body.ReadGroup(id)
        if (group.returnValue == from) {
            body.SetGroupParameters(id, ArenaOptParameters(body, group), returnValue: to)
        }
    }
}

private class ArenaInlineExpansion {
    private let types: ChirTypeArena
    private let dst: ChirFuncArena
    private let call: ExprId
    private let src: ChirFuncArena
    private let source: GroupSlot
    private let result: ValId
    private let resultType: ChirTypeId
    private let dataEnd: UInt32
    private let throwing: Bool
    private let bindings = HashMap<ChirTypeId, ChirTypeId>()
    private let mapped = HashMap<ValId, ValId>()
    private let argCasts: Array<ExprKind>
    private var clonedSlot = ARENA_INVALID_ID
    private var explicitSlot = ARENA_INVALID_ID
    private var unitResult = false
    private var used = false
    private var loadResult = false

    init(types: ChirTypeArena, dst: ChirFuncArena, call: ExprId, src: ChirFuncArena) {
        this.types = types
        this.dst = dst
        this.call = call
        this.src = src
        source = src.ReadGroup(src.RootGroup())
        result = dst.ReadExpr(call).result
        resultType = if (result == ARENA_INVALID_ID) { ARENA_INVALID_ID } else { dst.ReadValue(result).typeId }
        dataEnd = dst.FirstSuccessor(call)
        throwing = dst.IsTerminator(call)
        argCasts = Array<ExprKind>(Int64(source.paramLen), repeat: ExprKind.INVALID)
    }

    func Prepare(): Bool {
        let fn = types.ReadFunction(src.FunctionId())
        let payload = dst.Payload(call)
        let signature = types.ReadType(fn.signature)
        if (signature.argLen == 0 || (signature.flags & 1) != 0 ||
            ArenaOptKind(types, types.TypeArgument(fn.signature, signature.argLen - 1), TypeKind.TYPE_NOTHING)) {
            return false
        }
        let args = ArenaSpan.Unpack(dst.WordAt(payload, 0))
        if (args.len != fn.genericParams.len) { return false }
        for (i in 0..args.len) {
            bindings[types.DeclarationIdAt(fn.genericParams, i)] = dst.IdAt(args, i)
        }
        var thisType = UInt32(dst.WordAt(payload, 1))
        if (thisType == ARENA_INVALID_ID && fn.owner != ARENA_INVALID_ID &&
            !ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.STATIC) &&
            source.paramLen > 0 && dataEnd > 1) {
            thisType = dst.ReadValue(dst.Operand(call, 1)).typeId
        }
        let strippedThis = ArenaOptStripRefs(types, thisType)
        if (fn.owner != ARENA_INVALID_ID) {
            let owner = types.ReadDefinition(fn.owner)
            let pattern = if (owner.extendedType == ARENA_INVALID_ID) { owner.typeId } else { owner.extendedType }
            if (owner.genericParams.len != 0 &&
                (strippedThis == ARENA_INVALID_ID ||
                    !BindOwnerType(pattern, ArenaOptWithModal(types, strippedThis, 0)))) { return false }
        }
        if (!bindings.isEmpty() || strippedThis != ARENA_INVALID_ID) {
            PrepareCloneTypes(strippedThis)
        }
        for (i in 0..source.paramLen) {
            let formal = src.ReadValue(src.IdAt(ArenaSpan(start: source.paramStart, len: source.paramLen), i)).typeId
            let actual = dst.ReadValue(dst.Operand(call, i + 1)).typeId
            let expected = ArenaOptSubstitute(types, formal, bindings)
            if (expected == actual || ArenaOptSameTypeIgnoringModal(types, actual, expected)) { continue }
            let cast = CastKind(actual, expected)
            if (throwing || cast == ExprKind.INVALID) { return false }
            argCasts[Int64(i)] = cast
        }
        return CheckExits()
    }

    private func PrepareCloneTypes(thisType: ChirTypeId): Unit {
        // CloneGroupInto consumes a flat map. Record only types reachable
        // from this body, including exception and annotation payloads.
        for (i in 0..src.ValueCount()) {
            let value = src.ValueIdAt(i)
            let row = src.ReadValue(value)
            RegisterType(row.typeId, thisType)
            if (ArenaValueTag(value) == ARENA_LITERAL) { RegisterType(types.ReadConstant(row.meta).typeId, thisType) }
            RegisterAnnotationTypes(src.ValueAnnotations(value), thisType)
        }
        for (block in 0..src.BlockCount()) {
            let span = src.CatchTypes(block)
            for (i in 0..span.len) { RegisterType(src.IdAt(span, i), thisType) }
        }
        for (expr in 0..src.ExprCount()) {
            if (src.IsDeleted(expr)) { continue }
            RegisterAnnotationTypes(src.ExprAnnotations(expr), thisType)
            let span = src.Payload(expr)
            match (ArenaOpcodePayload(ArenaExprKind(src.ReadExpr(expr).kind))) {
                case ArenaPayloadFormat.Type => RegisterType(UInt32(src.WordAt(span, 0)), thisType)
                case ArenaPayloadFormat.Apply | ArenaPayloadFormat.Dispatch =>
                    RegisterType(UInt32(src.WordAt(span, 1)), thisType)
                    RegisterTypeList(src.WordAt(span, 0), thisType)
                case ArenaPayloadFormat.Intrinsic | ArenaPayloadFormat.Instantiation =>
                    RegisterTypeList(src.WordAt(span, 0), thisType)
                case ArenaPayloadFormat.Lambda =>
                    RegisterType(UInt32(src.WordAt(span, 0)), thisType)
                    RegisterTypeList(src.WordAt(span, 4), thisType)
                case _ => ()
            }
        }
    }

    private func RegisterType(id: ChirTypeId, thisType: ChirTypeId): Unit {
        if (id == ARENA_INVALID_ID || bindings.contains(id)) { return }
        let row = types.ReadType(id)
        if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_THIS)) && thisType != ARENA_INVALID_ID) {
            bindings[id] = if (row.modal != 0) { ArenaOptWithModal(types, thisType, row.modal) } else { thisType }
            return
        }
        for (i in 0..row.argLen) { RegisterType(types.TypeArgument(id, i), thisType) }
        let next = ArenaOptSubstitute(types, id, bindings)
        if (next != id) { bindings[id] = next }
    }

    private func RegisterTypeList(word: UInt64, thisType: ChirTypeId): Unit {
        let span = ArenaSpan.Unpack(word)
        for (i in 0..span.len) { RegisterType(src.IdAt(span, i), thisType) }
    }

    private func RegisterAnnotationTypes(span: ArenaSpan, thisType: ChirTypeId): Unit {
        for (i in 0..span.len) {
            let annotation = src.ReadAnnotation(span, i)
            if (annotation.kind == CHIRFB_ANNOTATION_OVERRIDE_SRC_FUNC_TYPE) {
                RegisterType(UInt32(annotation.bits), thisType)
            }
        }
    }

    private func BindOwnerType(pattern: ChirTypeId, actual: ChirTypeId): Bool {
        if (ArenaOptBind(types, pattern, actual, bindings)) { return true }
        let seen = HashSet<ChirTypeId>([actual])
        let work = ArrayList<ChirTypeId>([actual])
        while (!work.isEmpty()) {
            let current = work.remove(at: work.size - 1)
            let defId = types.ReadType(current).defId
            if (defId == ARENA_INVALID_ID) { continue }
            let def = types.ReadDefinition(defId)
            let localBindings = HashMap<ChirTypeId, ChirTypeId>()
            let defPattern = if (def.extendedType == ARENA_INVALID_ID) { def.typeId } else { def.extendedType }
            if (defPattern != ARENA_INVALID_ID && !ArenaOptBind(types, defPattern, current, localBindings)) {
                continue
            }
            let parents = ArrayList<ChirTypeId>()
            if (def.superClass != ARENA_INVALID_ID) { parents.add(def.superClass) }
            for (i in 0..def.parents.len) { parents.add(types.DeclarationIdAt(def.parents, i)) }
            for (i in 0..def.extendInterfaces.len) { parents.add(types.DeclarationIdAt(def.extendInterfaces, i)) }
            for (raw in parents) {
                if (raw == ARENA_INVALID_ID) { continue }
                let instantiated = ArenaOptStripRefs(types, ArenaOptSubstitute(types, raw, localBindings))
                let trial = HashMap<ChirTypeId, ChirTypeId>(bindings)
                if (ArenaOptBind(types, pattern, instantiated, trial)) {
                    for ((k, v) in trial) { bindings[k] = v }
                    return true
                }
                if (seen.add(instantiated)) { work.add(instantiated) }
            }
        }
        return false
    }

    private func RefDepth(id: ChirTypeId): Int64 {
        var depth = 0i64
        var current = id
        while (ArenaOptKind(types, current, TypeKind.TYPE_REFTYPE)) {
            depth++
            current = types.TypeArgument(current, 0)
        }
        return depth
    }

    private func CastKind(from: ChirTypeId, to: ChirTypeId): ExprKind {
        let fromBase = ArenaOptStripRefs(types, from)
        let toBase = ArenaOptStripRefs(types, to)
        let fromDepth = RefDepth(from)
        let toDepth = RefDepth(to)
        if (fromDepth == toDepth &&
            ArenaOptKind(types, fromBase, TypeKind.TYPE_CLASS) &&
            ArenaOptKind(types, toBase, TypeKind.TYPE_CLASS)) {
            return ExprKind.CLASS_STATIC_CAST
        }
        let fromGeneric = ArenaOptKind(types, fromBase, TypeKind.TYPE_GENERIC)
        let toGeneric = ArenaOptKind(types, toBase, TypeKind.TYPE_GENERIC)
        if (fromGeneric && toGeneric) { return ExprKind.INVALID }
        if (fromGeneric && (fromDepth == 0 || fromDepth == toDepth)) {
            return ExprKind.CAST_TO_CONCRETE
        }
        if (toGeneric && (toDepth == 0 || fromDepth == toDepth)) {
            return ExprKind.CAST_TO_GENERIC
        }
        return ExprKind.INVALID
    }

    private func CheckExits(): Bool {
        if (result != ARENA_INVALID_ID) {
            used = dst.ReadValue(result).userLen != 0
            for (group in 0..dst.GroupCount()) { used = used || dst.ReadGroup(group).returnValue == result }
        }
        unitResult = used && ArenaOptKind(types, resultType, TypeKind.TYPE_UNIT)
        if (used && !unitResult && source.returnValue != ARENA_INVALID_ID) {
            let ty = ArenaOptSubstitute(types, src.ReadValue(source.returnValue).typeId, bindings)
            loadResult = ArenaOptKind(types, ty, TypeKind.TYPE_REFTYPE)
            let valueType = if (loadResult) { types.TypeArgument(ty, 0) } else { ty }
            if (valueType != resultType && !ArenaOptSameTypeIgnoringModal(types, valueType, resultType) &&
                (throwing || CastKind(valueType, resultType) == ExprKind.INVALID)) {
                return false
            }
        }
        if (throwing && used && source.returnValue == ARENA_INVALID_ID &&
            ArenaOptKind(types, resultType, TypeKind.TYPE_CLASS)) {
            return false
        }
        // An ordinary call already unwinds out of this function. For TRY_APPLY
        // every escaping throw in the callee must acquire the caller's handler.
        for (expr in 0..src.ExprCount()) {
            if (src.IsDeleted(expr)) { continue }
            let kind = ArenaExprKind(src.ReadExpr(expr).kind)
            if (throwing && ThrowingForm(src, expr, kind, substitute: true) == ExprKind.INVALID) { return false }
            let block = src.ReadBlock(src.ReadLink(expr).parent)
            if (block.group != src.RootGroup()) { continue }
            if (kind == ExprKind.EXIT && used && !unitResult && source.returnValue == ARENA_INVALID_ID) {
                let exitTy = ArenaOptSubstitute(types, src.ReadValue(src.Operand(expr, 0)).typeId, bindings)
                if (src.FirstSuccessor(expr) != 1 ||
                    (exitTy != resultType && !ArenaOptSameTypeIgnoringModal(types, exitTy, resultType))) {
                    return false
                }
            }
        }
        return true
    }

    func Run(): Unit {
        dst.Unfreeze()
        let callRow = dst.ReadExpr(call)
        let callerBlock = dst.ReadLink(call).parent
        let targetGroup = dst.ReadBlock(callerBlock).group
        let continuation = dst.CreateBlock(targetGroup)
        let entry = dst.CreateBlock(targetGroup)
        let handler = if (throwing) { dst.Operand(call, dataEnd + 1) } else { ARENA_INVALID_ID }
        if (throwing) {
            dst.AppendExpr(continuation, ExprKind.GOTO, [dst.Operand(call, dataEnd)], loc: callRow.packedLoc)
        } else {
            MoveSuffix(dst.ReadLink(call).next, continuation)
        }
        for (i in 0..source.paramLen) {
            let param = src.IdAt(ArenaSpan(start: source.paramStart, len: source.paramLen), i)
            let actual = dst.Operand(call, i + 1)
            let expected = ArenaOptSubstitute(types, src.ReadValue(param).typeId, bindings)
            let kind = argCasts[Int64(i)]
            if (kind == ExprKind.INVALID) { mapped[param] = actual }
            else {
                let adapted = dst.CreateValue(ARENA_LOCAL, expected)
                dst.InsertBefore(call, kind, [actual], result: adapted, loc: callRow.packedLoc)
                mapped[param] = adapted
            }
        }
        if (source.returnValue != ARENA_INVALID_ID) {
            let slot = src.ReadValue(source.returnValue)
            let ty = ArenaOptSubstitute(types, slot.typeId, bindings)
            clonedSlot = dst.CreateValue(ARENA_LOCAL, ty, meta: slot.meta)
            let (low, high) = src.ValueAttributes(source.returnValue)
            let (name, sourceName) = src.ValueNames(source.returnValue)
            let srcLoc = src.ValueLocation(source.returnValue)
            let loc = if (srcLoc == 0) { 0u64 } else { dst.EncodeLocation(src.DecodeLocation(srcLoc)) }
            dst.SetValueMetadata(clonedSlot, ty, low, high, name: name, sourceName: sourceName, loc: loc)
            mapped[source.returnValue] = clonedSlot
        } else if (used && !unitResult) {
            explicitSlot = dst.CreateValue(ARENA_LOCAL, ArenaOptRef(types, resultType))
            dst.InsertBefore(call, ExprKind.ALLOCATE, [], result: explicitSlot, payload: [UInt64(resultType)])
            loadResult = true
        }
        let first = dst.ExprCount()
        ChirArenaClone.CloneGroupInto(src, src.RootGroup(), dst, entry, mapped, typeMap: Some(bindings))
        // A graft into a group with no return slot may install the cloned slot.
        // The slot belongs to the inline expansion, so restore the caller ABI.
        if (clonedSlot != ARENA_INVALID_ID && dst.ReadGroup(targetGroup).returnValue == clonedSlot) {
            let g = dst.ReadGroup(targetGroup)
            dst.SetGroupParameters(targetGroup, ArenaOptParameters(dst, g))
        }
        let end = dst.ExprCount()
        for (expr in first..end) {
            let kind = ArenaExprKind(dst.ReadExpr(expr).kind)
            if (kind == ExprKind.DEBUGEXPR) {
                dst.RemoveExpr(expr)
                continue
            }
            if (kind == ExprKind.INTRINSIC || kind == ExprKind.TRY_INTRINSIC) {
                PreserveBoundsLocation(expr)
            }
            dst.SetExprLocation(expr, callRow.packedLoc)
            if (!bindings.isEmpty() && (kind == ExprKind.CAST_TO_CONCRETE || kind == ExprKind.CAST_TO_GENERIC)) {
                FixInstantiatedCast(expr, kind)
                continue
            }
            let block = dst.ReadLink(expr).parent
            if (dst.ReadBlock(block).group != targetGroup) { continue }
            let row = dst.ReadExpr(expr)
            if (kind == ExprKind.EXIT) {
                if (explicitSlot != ARENA_INVALID_ID) {
                    dst.InsertBefore(expr, ExprKind.STORE, [dst.Operand(expr, 0), explicitSlot], loc: row.packedLoc)
                }
                ArenaOptRewrite(dst, expr, ExprKind.GOTO, [dst.ReadBlock(continuation).value], [])
            } else if (throwing) {
                RedirectThrow(expr, kind, handler, targetGroup)
            }
        }
        if (used) {
            let replacement = ResultAt(continuation, callRow.packedLoc)
            dst.ReplaceUses(result, replacement)
            ArenaOptRetargetReturnSlots(dst, result, replacement)
        }
        dst.RemoveExpr(call)
        dst.AppendExpr(callerBlock, ExprKind.GOTO, [dst.ReadBlock(entry).value], loc: callRow.packedLoc)
    }

    private func PreserveBoundsLocation(expr: ExprId): Unit {
        let intrinsic = ArenaIntrinsicKind(UInt16(dst.WordAt(dst.Payload(expr), 1)))
        let loc = dst.ReadExpr(expr).packedLoc
        let warning = CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING
        if ((intrinsic == IntrinsicKind.VARRAY_GET || intrinsic == IntrinsicKind.VARRAY_SET) && loc != 0 &&
            ArenaAnnotationBits(dst, dst.ExprAnnotations(expr), warning, 0) == 0) {
            ArenaSetExprAnnotation(dst, expr, warning, loc)
        }
    }

    private func MoveSuffix(first: ExprId, to: BlockId): Unit {
        var expr = first
        while (expr != ARENA_INVALID_ID) {
            let next = dst.ReadLink(expr).next
            dst.MoveExpr(expr, to)
            expr = next
        }
    }

    private func ResultAt(block: BlockId, loc: UInt64): ValId {
        if (unitResult) {
            let value = dst.CreateValue(ARENA_LOCAL, resultType)
            let literal = ArenaOptLiteral(dst, resultType, LiteralKind.UNIT)
            Place(block, ExprKind.CONSTANT, [literal], value, loc)
            return value
        }
        let slot = if (clonedSlot != ARENA_INVALID_ID) { clonedSlot } else { explicitSlot }
        var value = slot
        var currentType = dst.ReadValue(slot).typeId
        if (loadResult) {
            currentType = types.TypeArgument(currentType, 0)
            value = dst.CreateValue(ARENA_LOCAL, currentType)
            Place(block, ExprKind.LOAD, [slot], value, loc)
        }
        if (currentType == resultType || ArenaOptSameTypeIgnoringModal(types, currentType, resultType)) { return value }
        let adapted = dst.CreateValue(ARENA_LOCAL, resultType)
        // Put the conversion after the load, before the continuation body.
        if (loadResult) {
            let next = dst.ReadLink(dst.ReadValue(value).defExpr).next
            if (next != ARENA_INVALID_ID) {
                dst.InsertBefore(next, CastKind(currentType, resultType), [value], result: adapted, loc: loc)
                return adapted
            }
        }
        if (loadResult) { dst.AppendExpr(block, CastKind(currentType, resultType), [value], result: adapted, loc: loc) }
        else { Place(block, CastKind(currentType, resultType), [value], adapted, loc) }
        return adapted
    }

    private func Place(block: BlockId, kind: ExprKind, operands: Array<ValId>, value: ValId, loc: UInt64): Unit {
        let first = dst.ReadBlock(block).firstExpr
        if (first == ARENA_INVALID_ID) { dst.AppendExpr(block, kind, operands, result: value, loc: loc) }
        else { dst.InsertBefore(first, kind, operands, result: value, loc: loc) }
    }

    private func RedirectThrow(expr: ExprId, kind: ExprKind, handler: ValId, group: GroupId): Unit {
        let replacement = ThrowingForm(dst, expr, kind)
        ArenaRequire(replacement != ExprKind.INVALID, "inline exception preflight disagrees with clone")
        if (replacement == kind) { return }
        let success = dst.CreateBlock(group)
        MoveSuffix(dst.ReadLink(expr).next, success)
        let operands = ArenaOptOperands(dst, expr).concat([dst.ReadBlock(success).value, handler])
        let words = ArenaOptWords(dst, expr)
        if (replacement == ExprKind.TRY_APPLY) { words[2] = 0 }
        ArenaOptRewrite(dst, expr, replacement, operands, words)
    }

    // INVALID rejects the call before changing its CFG. Existing exception
    // terminators need handler composition to preserve the caller's catches.
    private func ThrowingForm(body: ChirBodyReader, expr: ExprId, kind: ExprKind,
        substitute!: Bool = false): ExprKind {
        return match (kind) {
            case ExprKind.APPLY =>
                let value = body.Operand(expr, 0)
                let raw = body.ReadValue(value).typeId
                let signature = if (substitute) { ArenaOptSubstitute(types, raw, bindings) } else { raw }
                if (ArenaValueTag(value) == ARENA_FUNCTION) {
                    let row = types.ReadFunction(body.ReadValue(value).meta)
                    if (ArenaOptAttr(row.attrBits, row.attrHigh, Attribute.DOES_NOT_THROW)) { return kind }
                    if (ArenaOptAttr(row.attrBits, row.attrHigh, Attribute.FOREIGN)) { return ExprKind.INVALID }
                }
                if (signature == ARENA_INVALID_ID || (types.ReadType(signature).flags & 2) != 0 ||
                    body.WordAt(body.Payload(expr), 2) != 0) {
                    ExprKind.INVALID
                }
                else { ExprKind.TRY_APPLY }
            case ExprKind.INVOKE => ExprKind.TRY_INVOKE
            case ExprKind.ALLOCATE =>
                let raw = UInt32(body.WordAt(body.Payload(expr), 0))
                let allocated = if (substitute) { ArenaOptSubstitute(types, raw, bindings) } else { raw }
                if (ArenaOptKind(types, allocated, TypeKind.TYPE_CLASS)) { ExprKind.TRY_ALLOCATE }
                else if (ArenaOptKind(types, allocated, TypeKind.TYPE_THIS) || IsGenericRelated(allocated)) {
                    ExprKind.INVALID
                }
                else { kind }
            case ExprKind.LSHIFT => ExprKind.TRY_LSHIFT
            case ExprKind.RSHIFT => ExprKind.TRY_RSHIFT
            case ExprKind.DIV | ExprKind.MOD =>
                // BCHIR's exception form forces THROWING. Keep the call if
                // changing strategy could also change signed overflow behavior.
                if (body.WordAt(body.Payload(expr), 0) != 3u64) { return ExprKind.INVALID }
                if (kind == ExprKind.DIV) { ExprKind.TRY_DIV } else { ExprKind.TRY_MOD }
            case ExprKind.NEG | ExprKind.ADD | ExprKind.SUB | ExprKind.MUL | ExprKind.EXP =>
                if (body.WordAt(body.Payload(expr), 0) != 3u64) { return kind }
                match (kind) {
                    case ExprKind.NEG => ExprKind.TRY_NEG
                    case ExprKind.ADD => ExprKind.TRY_ADD
                    case ExprKind.SUB => ExprKind.TRY_SUB
                    case ExprKind.MUL => ExprKind.TRY_MUL
                    case _ => ExprKind.TRY_EXP
                }
            case ExprKind.NUMERIC_CAST =>
                let raw = body.ReadValue(body.ReadExpr(expr).result).typeId
                let target = if (substitute) { ArenaOptSubstitute(types, raw, bindings) } else { raw }
                if (ArenaOptKind(types, target, TypeKind.TYPE_RUNE)) { return ExprKind.INVALID }
                if (body.WordAt(body.Payload(expr), 0) == 3u64) { ExprKind.INVALID } else { kind }
            case ExprKind.GOTO | ExprKind.BRANCH | ExprKind.MULTIBRANCH | ExprKind.EXIT |
                ExprKind.NOT | ExprKind.BITNOT | ExprKind.BITAND | ExprKind.BITOR | ExprKind.BITXOR |
                ExprKind.LT | ExprKind.GT | ExprKind.LE | ExprKind.GE | ExprKind.EQUAL | ExprKind.NOTEQUAL |
                ExprKind.AND | ExprKind.OR | ExprKind.LOAD | ExprKind.STORE | ExprKind.GET_ELEMENT_REF |
                ExprKind.STORE_ELEMENT_REF | ExprKind.CONSTANT | ExprKind.DEBUGEXPR |
                ExprKind.TUPLE | ExprKind.FIELD | ExprKind.INSTANCEOF | ExprKind.CLASS_STATIC_CAST |
                ExprKind.GET_EXCEPTION | ExprKind.START_REGION | ExprKind.END_REGION => kind
            case _ => ExprKind.INVALID
        }
    }

    private func IsGenericRelated(id: ChirTypeId): Bool {
        if (id == ARENA_INVALID_ID) { return false }
        let row = types.ReadType(id)
        if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))) { return true }
        for (i in 0..row.argLen) {
            if (IsGenericRelated(types.TypeArgument(id, i))) { return true }
        }
        return false
    }

    private func FixInstantiatedCast(expr: ExprId, kind: ExprKind): Unit {
        var operand = dst.Operand(expr, 0)
        let result = dst.ReadExpr(expr).result
        let from = dst.ReadValue(operand).typeId
        let to = dst.ReadValue(result).typeId
        if (IsGenericRelated(if (kind == ExprKind.CAST_TO_CONCRETE) { from } else { to })) { return }
        if (from == to) {
            if (ArenaValueTag(operand) != ARENA_LOCAL) {
                for (group in 0..dst.GroupCount()) {
                    if (dst.ReadGroup(group).returnValue == result) {
                        // Return slots must remain local values.
                        ArenaOptRewrite(dst, expr, ExprKind.CLASS_STATIC_CAST, [operand], [])
                        return
                    }
                }
            }
            dst.ReplaceUses(result, operand)
            ArenaOptRetargetReturnSlots(dst, result, operand)
            if (clonedSlot == result) { clonedSlot = operand }
            dst.RemoveExpr(expr)
            return
        }
        let srcBase = ArenaOptStripRefs(types, from)
        let dstBase = ArenaOptStripRefs(types, to)
        let srcKind = ArenaWireTypeKind(types.ReadType(srcBase).kind)
        let dstKind = ArenaWireTypeKind(types.ReadType(dstBase).kind)
        let srcValue = IsValueKind(srcKind)
        let dstValue = IsValueKind(dstKind)
        let srcBox = from != srcBase && srcKind == TypeKind.TYPE_BOXTYPE && types.TypeArgument(srcBase, 0) == to
        let dstBox = to != dstBase && dstKind == TypeKind.TYPE_BOXTYPE && types.TypeArgument(dstBase, 0) == from
        let replacement = if (IsGenericRelated(to)) { ExprKind.CAST_TO_GENERIC }
            else if (IsGenericRelated(from)) { ExprKind.CAST_TO_CONCRETE }
            else if (dstBox || (srcValue && to != dstBase && IsReferenceKind(dstKind))) {
                if (from != srcBase) {
                    let loaded = dst.CreateValue(ARENA_LOCAL, srcBase)
                    dst.InsertBefore(expr, ExprKind.LOAD, [operand], result: loaded, loc: dst.ReadExpr(expr).packedLoc)
                    operand = loaded
                }
                ExprKind.BOX
            } else if (srcBox || (dstValue && from != srcBase && IsReferenceKind(srcKind))) {
                if (to == dstBase) { ExprKind.UNBOX_TO_VALUE } else { ExprKind.UNBOX_TO_REF }
            } else if (from == srcBase && to == dstBase && IsNumericKind(srcKind) && IsNumericKind(dstKind)) {
                ExprKind.NUMERIC_CAST
            } else { ExprKind.CLASS_STATIC_CAST }
        let payload: Array<UInt64> = if (replacement == ExprKind.NUMERIC_CAST) { [0u64] } else { [] }
        ArenaOptRewrite(dst, expr, replacement, [operand], payload)
    }

    private func IsNumericKind(kind: TypeKind): Bool {
        let index = TypeKindIndex(kind)
        index >= TypeKindIndex(TypeKind.TYPE_INT8) && index <= TypeKindIndex(TypeKind.TYPE_FLOAT64)
    }

    private func IsValueKind(kind: TypeKind): Bool {
        if (IsNumericKind(kind)) { return true }
        return match (kind) {
            case TypeKind.TYPE_BOOLEAN | TypeKind.TYPE_RUNE | TypeKind.TYPE_UNIT | TypeKind.TYPE_ENUM |
                TypeKind.TYPE_TUPLE | TypeKind.TYPE_STRUCT | TypeKind.TYPE_VARRAY | TypeKind.TYPE_CPOINTER |
                TypeKind.TYPE_CSTRING | TypeKind.TYPE_FUNC => true
            case _ => false
        }
    }

    private func IsReferenceKind(kind: TypeKind): Bool {
        kind == TypeKind.TYPE_CLASS || kind == TypeKind.TYPE_RAWARRAY || kind == TypeKind.TYPE_BOXTYPE ||
            kind == TypeKind.TYPE_THIS
    }
}
