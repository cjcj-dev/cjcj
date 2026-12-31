package cjcj::chir.opt

import cjcj::chir.*
import std.collection.*
import cjcj::utils.{OverflowStrategy, OverflowStrategyIndex}

extend ArenaClosureConversionPass {
    func LambdasInBody(body: ChirFuncArena): ArrayList<ExprId> {
        let lambdas = ArrayList<ExprId>()
        CollectLambdas(body, body.RootGroup(), lambdas, HashSet<ExprId>())
        return lambdas
    }

    private func CollectLambdas(body: ChirFuncArena, group: GroupId, out: ArrayList<ExprId>,
        seen: HashSet<ExprId>): Unit {
        let row = body.ReadGroup(group)
        let paramSpan = ArenaSpan(start: row.paramStart, len: row.paramLen)
        for (i in 0..paramSpan.len) {
            let param = body.IdAt(paramSpan, i)
            let helper = body.ParameterDefaultValue(param)
            if (ArenaValueTag(helper) == ARENA_LOCAL) {
                CollectLambda(body, body.ReadValue(helper).defExpr, out, seen)
            }
        }
        let blockSpan = ArenaSpan(start: row.blockStart, len: row.blockLen)
        for (i in 0..blockSpan.len) {
            let block = body.IdAt(blockSpan, i)
            var expr = body.ReadBlock(block).firstExpr
            while (expr != ARENA_INVALID_ID) {
                if (body.ReadExpr(expr).kind == ccLambdaKind) {
                    CollectLambda(body, expr, out, seen)
                } else {
                    let owned = body.OwnedGroups(expr)
                    for (j in 0..owned.len) { CollectLambdas(body, body.IdAt(owned, j), out, seen) }
                }
                expr = body.ReadLink(expr).next
            }
        }
    }

    private func CollectLambda(body: ChirFuncArena, expr: ExprId, out: ArrayList<ExprId>,
        seen: HashSet<ExprId>): Unit {
        if (seen.contains(expr)) { return }
        seen.add(expr)
        CollectLambdas(body, body.IdAt(body.OwnedGroups(expr), 0), out, seen)
        out.add(expr)
    }

    func InlineLambdas(count: UInt32, bodies: Array<Option<ChirFuncArena>>,
        hasLambda: Array<Bool>, cachedLambdas: Array<Option<ArrayList<ExprId>>>): Unit {
        for (id in 0..count) {
            let idx = Int64(id)
            if (!hasLambda[idx]) { continue }
            if (idx >= bodies.size) { continue }
            let body = bodies[idx] ?? continue
            let root = body.RootGroup()
            if (root == ARENA_INVALID_ID) { hasLambda[idx] = false; continue }
            let lambdas = ArrayList<ExprId>()
            CollectLambdas(body, root, lambdas, HashSet<ExprId>())
            if (lambdas.isEmpty()) { hasLambda[idx] = false; continue }
            let defaults = ParameterDefaults(body)
            var inlinedCount = 0
            for (lambda in lambdas) {
                if (TryInlineLambda(body, lambda, defaults)) { inlinedCount++ }
            }
            if (inlinedCount == 0) {
                cachedLambdas[idx] = Some(lambdas)
            } else {
                if (inlinedCount == lambdas.size) { hasLambda[idx] = false }
                RecordChange(types.ReadFunction(id))
                ArenaOptClearWirePredecessors(pkg, body)
                pkg.MarkGlobalUsesDirty()
            }
        }
    }

    // Count operand occurrences, including repeated arguments of the same call.
    // A use in a different group could run in a closure or on another thread.
    private func CallSites(body: ChirFuncArena, value: ValId, group: GroupId): Option<ArrayList<ExprId>> {
        if (IsReturnSlot(body, value)) { return None }
        let calls = ArrayList<ExprId>()
        for (i in 0..body.ReadValue(value).userLen) {
            let user = body.User(value, i)
            let kind = ArenaKind(body, user)
            if (kind == ExprKind.DEBUGEXPR) { continue }
            if (calls.size == 4 || calls.contains(user) || !DirectCall(kind) ||
                body.ReadBlock(body.ReadLink(user).parent).group != group || Word(body, user, 2) != 0) {
                return None
            }
            calls.add(user)
        }
        return Some(calls)
    }

    func IsReturnSlot(body: ChirFuncArena, value: ValId): Bool {
        for (id in 0..body.GroupCount()) {
            if (body.ReadGroup(id).returnValue == value) { return true }
        }
        return false
    }

    private func TryInlineLambda(body: ChirFuncArena, lambda: ExprId,
        defaults: HashMap<ValId, ArrayList<ValId>>): Bool {
        let value = body.ReadExpr(lambda).result
        let sig = ValueType(body, value)
        // AST lowering also sets the local-function flag on lambda literals.
        // Named local functions keep their separate linkage and defaults.
        let payload = ArenaLambdaPayload(body, body.Payload(lambda))
        let namedLocal = (payload.flags & 1) != 0 && Name(payload.sourceName) != "$lambda"
        if (!InlineSignature(sig) || defaults.contains(value) || payload.generics.len != 0 ||
            payload.defaultHost != ARENA_INVALID_ID || namedLocal) {
            return false
        }
        let lambdaGroup = body.IdAt(body.OwnedGroups(lambda), 0)
        let lambdaBlock = body.ReadLink(lambda).parent
        let outer = body.ReadBlock(lambdaBlock).group
        let calls = CallSites(body, value, outer) ?? return TryEraseUnusedLambda(body, lambda, value, lambdaGroup)
        if (calls.isEmpty()) { return TryEraseUnusedLambda(body, lambda, value, lambdaGroup) }
        if (ArenaHasAttr(body.ValueAttributes(body.ReadGroup(lambdaGroup).value), Attribute.NO_INLINE)) { return false }

        let call = calls[0]
        let callee = body.Operand(call, 0)
        let captures = HashMap<ValId, ValId>()
        for (capture in CollectCaptures(body, lambdaGroup, value, ArrayList<GroupId>())) {
            captures[capture] = capture
        }
        let lambdaReturn = CallReturn(sig)
        if (ArenaOptKind(types, StripRefs(lambdaReturn), TypeKind.TYPE_NOTHING)) { return false }
        if (callee == value) {
            if (calls.size > 1 && Expressions(body, lambdaGroup).size > 32) { return false }
            for (site in calls) {
                if (body.Operand(site, 0) != value || !InlineCompatible(body, lambdaGroup, body, site,
                    lambdaReturn, ArenaKind(body, site) == ExprKind.TRY_APPLY)) { return false }
            }
            EnsureUnfrozen(body)
            for (site in calls) { InlineGroup(body, lambdaGroup, body, site, lambdaReturn, captures) }
        } else {
            if (calls.size != 1) { return false }
            let outerHandler = ArenaKind(body, call) == ExprKind.TRY_APPLY
            let ret = types.ReadType(StripRefs(lambdaReturn))
            if (ret.kind == ccClassKind) {
                let def = types.ReadDefinition(ret.defId)
                if (Name(def.packageName) == "std.core" && Name(def.sourceName) == "Future") { return false }
            }
            if (ArenaValueTag(callee) != ARENA_FUNCTION) { return false }
            let id = body.ReadValue(callee).meta
            if (id == body.FunctionId()) { return false }
            let helper = pkg.GetBody(id) ?? return false
            let helperGroup = helper.RootGroup()
            let fn = types.ReadFunction(id)
            let attrs = (fn.attrBits, fn.attrHigh)
            // The callback preflight compares the original types and InlineGroup copies the body
            // without a substitution map. Concrete type arguments still require specialization.
            if (helperGroup == ARENA_INVALID_ID || Skip(id) || HasGenerics(fn.signature) ||
                !InlineSignature(fn.signature) ||
                fn.genericParams.len != 0 || ArenaSpan.Unpack(Word(body, call, 0)).len != 0 ||
                ArenaHasAttr(attrs, Attribute.NO_INLINE) || ArenaHasAttr(attrs, Attribute.EXCLAVE) ||
                ArenaHasAttr(attrs, Attribute.SYSTEM_STACK) || ArenaHasAttr(attrs, Attribute.FOREIGN) ||
                fn.kind == UInt8(FuncKindIndex(FuncKind.MACRO_FUNC)) ||
                fn.kind == UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT)) ||
                fn.kind == UInt8(FuncKindIndex(FuncKind.MAIN_ENTRY))) { return false }
            let method = fn.owner != ARENA_INVALID_ID
            if (method && fn.kind != UInt8(FuncKindIndex(FuncKind.DEFAULT)) &&
                fn.kind != UInt8(FuncKindIndex(FuncKind.STRUCT_CONSTRUCTOR)) &&
                fn.kind != UInt8(FuncKindIndex(FuncKind.CLASS_CONSTRUCTOR)) &&
                fn.kind != UInt8(FuncKindIndex(FuncKind.PRIMAL_STRUCT_CONSTRUCTOR)) &&
                fn.kind != UInt8(FuncKindIndex(FuncKind.PRIMAL_CLASS_CONSTRUCTOR))) { return false }
            let helperParams = ArenaOptParameters(helper, helper.ReadGroup(helperGroup))
            if (UInt32(helperParams.size) + 1 != body.FirstSuccessor(call)) { return false }
            var index = 1u32
            while (index < body.FirstSuccessor(call) && body.Operand(call, index) != value) { index++ }
            if (index == body.FirstSuccessor(call)) { return false }
            let formal = helperParams[Int64(index - 1)]
            let callbacks = CallSites(helper, formal, helperGroup) ?? return false
            if (callbacks.isEmpty() || (callbacks.size > 1 && Expressions(body, lambdaGroup).size > 32)) { return false }
            for (callback in callbacks) {
                let callbackHandler = outerHandler || ArenaKind(helper, callback) == ExprKind.TRY_APPLY
                if (helper.Operand(callback, 0) != formal ||
                    !InlineCompatible(body, lambdaGroup, helper, callback, lambdaReturn, callbackHandler)) { return false }
            }
            let helperReturn = CallReturn(fn.signature)
            if (!InlineCompatible(helper, helperGroup, body, call, helperReturn, outerHandler)) {
                return false
            }
            let graph = inlineCallGraph ?? ArenaCallGraph(pkg)
            inlineCallGraph = Some(graph)
            if (graph.IsRecursive(id)) { return false }
            if (method) {
                // Instance methods may read This from the receiver's runtime type info.
                // The callback graft requires a body independent of that hidden ABI.
                let expansion = ArenaInlineExpansion(types, body, call, helper, [])
                if (!expansion.Prepare(concreteBody: true)) { return false }
                EnsureUnfrozen(body)
                expansion.Run()
            } else {
                EnsureUnfrozen(body)
                InlineGroup(helper, helperGroup, body, call, helperReturn, HashMap<ValId, ValId>())
            }
            let expandedCalls = CallSites(body, value, outer).getOrThrow()
            ArenaRequire(expandedCalls.size == callbacks.size, "inlined helper changed its callback uses")
            for (site in expandedCalls) {
                InlineGroup(body, lambdaGroup, body, site, lambdaReturn, captures)
            }
        }
        for (user in Users(body, value)) {
            ArenaRequire(ArenaKind(body, user) == ExprKind.DEBUGEXPR, "inlined lambda still has a runtime user")
            body.RemoveExpr(user)
        }
        EraseLambdaBody(body, lambda, ArrayList<GroupId>([lambdaGroup]))
        return true
    }

    private func TryEraseUnusedLambda(body: ChirFuncArena, lambda: ExprId, value: ValId, group: GroupId): Bool {
        if (IsReturnSlot(body, value)) { return false }
        let debug = ArrayList<ExprId>()
        for (user in Users(body, value)) {
            var scope = body.ReadBlock(body.ReadLink(user).parent).group
            while (scope != group) {
                let owner = body.ReadGroup(scope).ownerExpr
                if (owner == ARENA_INVALID_ID) { break }
                scope = body.ReadBlock(body.ReadLink(owner).parent).group
            }
            if (scope == group) { continue }
            if (ArenaKind(body, user) != ExprKind.DEBUGEXPR) { return false }
            debug.add(user)
        }
        EnsureUnfrozen(body)
        for (user in debug) { body.RemoveExpr(user) }
        let groups = ArrayList<GroupId>()
        Groups(body, group, groups)
        EraseLambdaBody(body, lambda, groups)
        return true
    }

    private func CallReturn(signature: ChirTypeId): ChirTypeId {
        types.TypeArgument(signature, types.ReadType(signature).argLen - 1)
    }

    private func InlineSignature(signature: ChirTypeId): Bool {
        IsCJFunction(signature) && (types.ReadType(signature).flags & 1) == 0
    }

    private func InlineCompatible(src: ChirFuncArena, group: GroupId, dst: ChirFuncArena, call: ExprId,
        returnType: ChirTypeId, withHandler: Bool): Bool {
        let source = src.ReadGroup(group)
        let result = dst.ReadExpr(call).result
        if (source.entry == ARENA_INVALID_ID || source.paramLen + 1 != dst.FirstSuccessor(call) ||
            ArenaOptKind(types, returnType, TypeKind.TYPE_NOTHING) ||
            (result != ARENA_INVALID_ID && ValueType(dst, result) != returnType)) { return false }
        let params = ArenaOptParameters(src, source)
        for (i in 0..params.size) {
            if (ValueType(src, params[i]) != ValueType(dst, dst.Operand(call, UInt32(i + 1)))) { return false }
        }
        let slot = source.returnValue
        if (slot != ARENA_INVALID_ID) {
            let ty = ValueType(src, slot)
            let def = src.ReadValue(slot).defExpr
            if (def == ARENA_INVALID_ID || src.ReadBlock(src.ReadLink(def).parent).group != group ||
                (ty != returnType && ty != Ref(returnType))) { return false }
        }
        for (expr in Expressions(src, group)) {
            let kind = ArenaKind(src, expr)
            if (src.OwnedGroups(expr).len != 0 || kind == ExprKind.EXCLAVE ||
                kind == ExprKind.SPAWN || kind == ExprKind.TRY_SPAWN ||
                (withHandler && InlineThrowingForm(src, expr, kind) == ExprKind.INVALID)) { return false }
            if (kind == ExprKind.EXIT && slot == ARENA_INVALID_ID && returnType != unit &&
                (src.FirstSuccessor(expr) != 1 || ValueType(src, src.Operand(expr, 0)) != returnType)) { return false }
        }
        return true
    }

    private func InlineGroup(src: ChirFuncArena, group: GroupId, dst: ChirFuncArena, call: ExprId,
        returnType: ChirTypeId, mapped: HashMap<ValId, ValId>): Unit {
        let callRow = dst.ReadExpr(call)
        let callBlock = dst.ReadLink(call).parent
        let targetGroup = dst.ReadBlock(callBlock).group
        let target = dst.ReadGroup(targetGroup)
        let source = src.ReadGroup(group)
        let loc = callRow.packedLoc
        let entry = dst.CreateBlock(targetGroup)
        let continuation = dst.CreateBlock(targetGroup)
        let dataEnd = dst.FirstSuccessor(call)
        let handler = if (dst.IsTerminator(call)) { dst.Operand(call, dataEnd + 1) } else { ARENA_INVALID_ID }
        if (handler != ARENA_INVALID_ID) {
            dst.AppendExpr(continuation, ExprKind.GOTO, [dst.Operand(call, dataEnd)], loc: loc)
        } else {
            MoveInlineSuffix(dst, call, continuation)
        }
        let params = ArenaOptParameters(src, source)
        for (i in 0..params.size) { mapped[params[i]] = dst.Operand(call, UInt32(i + 1)) }
        let targetParams = ArenaOptParameters(dst, target)
        let used = callRow.result != ARENA_INVALID_ID &&
            (dst.ReadValue(callRow.result).userLen != 0 || IsReturnSlot(dst, callRow.result))
        // Let the graft allocate its return slot in the cloned entry. Restore
        // the caller's ABI before consuming the callee slot in the continuation.
        if (source.returnValue != ARENA_INVALID_ID) { dst.SetGroupParameters(targetGroup, targetParams) }
        let first = dst.ExprCount()
        ChirArenaClone.CloneGroupInto(src, group, dst, entry, mapped)
        let end = dst.ExprCount()
        var slot = dst.ReadGroup(targetGroup).returnValue
        var load = false
        if (source.returnValue != ARENA_INVALID_ID) {
            dst.SetGroupParameters(targetGroup, targetParams, returnValue: target.returnValue)
            load = ValueType(dst, slot) != returnType
        } else if (used && returnType != unit) {
            slot = Insert(dst, callBlock, call, ExprKind.ALLOCATE, [], ty: Ref(returnType),
                payload: [UInt64(returnType)], loc: loc)
            load = true
        }
        for (expr in first..end) {
            let kind = ArenaKind(dst, expr)
            let exprLoc = dst.ReadExpr(expr).packedLoc
            if (kind == ExprKind.EXIT) {
                if (source.returnValue == ARENA_INVALID_ID && used && returnType != unit) {
                    dst.InsertBefore(expr, ExprKind.STORE, [dst.Operand(expr, 0), slot], loc: exprLoc)
                }
                ArenaOptRewrite(dst, expr, ExprKind.GOTO, [dst.ReadBlock(continuation).value], [])
            } else if (handler != ARENA_INVALID_ID && kind == ExprKind.RAISE_EXCEPTION &&
                dst.OperandCount(expr) == dst.FirstSuccessor(expr)) {
                ArenaOptRewrite(dst, expr, kind, [dst.Operand(expr, 0), handler], [])
            } else if (handler != ARENA_INVALID_ID) {
                let replacement = InlineThrowingForm(dst, expr, kind)
                ArenaRequire(replacement != ExprKind.INVALID, "inline exception preflight disagrees with clone")
                if (replacement == kind) { continue }
                let success = dst.CreateBlock(targetGroup)
                MoveInlineSuffix(dst, expr, success)
                let operands = ArenaOptOperands(dst, expr).concat([dst.ReadBlock(success).value, handler])
                ArenaOptRewrite(dst, expr, replacement, operands, Words(dst, expr))
            }
        }
        if (used) {
            let before = dst.ReadBlock(continuation).firstExpr
            let result = if (returnType == unit) {
                Insert(dst, continuation, before, ExprKind.CONSTANT, [ArenaOptLiteral(dst, unit, LiteralKind.UNIT)],
                    ty: unit, loc: loc)
            } else if (load) {
                Insert(dst, continuation, before, ExprKind.LOAD, [slot], ty: returnType, loc: loc)
            } else { slot }
            dst.ReplaceUses(callRow.result, result)
            ArenaOptRetargetReturnSlots(dst, callRow.result, result)
        }
        dst.RemoveExpr(call)
        dst.AppendExpr(callBlock, ExprKind.GOTO, [dst.ReadBlock(entry).value], loc: loc)
    }

    private func MoveInlineSuffix(body: ChirFuncArena, after: ExprId, to: BlockId): Unit {
        var next = body.ReadLink(after).next
        while (next != ARENA_INVALID_ID) {
            let expr = next
            next = body.ReadLink(expr).next
            body.MoveExpr(expr, to)
        }
    }

    // Non-throwing terminators and unguarded raises can be rewired to the caller's
    // handler; existing TRY_* terminators and guarded raises need handler composition.
    private func InlineThrowingForm(body: ChirFuncArena, expr: ExprId, kind: ExprKind): ExprKind {
        return match (kind) {
            case ExprKind.GOTO | ExprKind.BRANCH | ExprKind.MULTIBRANCH | ExprKind.EXIT => kind
            case ExprKind.RAISE_EXCEPTION =>
                if (body.OperandCount(expr) == body.FirstSuccessor(expr)) { kind } else { ExprKind.INVALID }
            case ExprKind.APPLY =>
                let callee = body.Operand(expr, 0)
                if (ArenaValueTag(callee) == ARENA_FUNCTION) {
                    let fn = types.ReadFunction(body.ReadValue(callee).meta)
                    let attrs = (fn.attrBits, fn.attrHigh)
                    if (ArenaHasAttr(attrs, Attribute.DOES_NOT_THROW)) { return kind }
                    if (ArenaHasAttr(attrs, Attribute.FOREIGN)) { return ExprKind.INVALID }
                }
                if (InlineSignature(ValueType(body, callee)) && Word(body, expr, 2) == 0) { ExprKind.TRY_APPLY }
                else { ExprKind.INVALID }
            case ExprKind.INVOKE => ExprKind.TRY_INVOKE
            case ExprKind.INVOKESTATIC => ExprKind.TRY_INVOKESTATIC
            case ExprKind.RAW_ARRAY_ALLOCATE => ExprKind.TRY_RAW_ARRAY_ALLOCATE
            case ExprKind.ALLOCATE =>
                let ty = ArenaPayloadType(body, expr)
                if (ArenaOptKind(types, ty, TypeKind.TYPE_CLASS)) { ExprKind.TRY_ALLOCATE }
                else if (HasGenerics(ty)) { ExprKind.INVALID }
                else { kind }
            case ExprKind.INTRINSIC => ArenaInlineIntrinsicThrowingForm(body, expr)
            case ExprKind.NEG | ExprKind.ADD | ExprKind.SUB | ExprKind.MUL | ExprKind.EXP =>
                if (!InlineIntegerResult(body, expr) ||
                    Word(body, expr, 0) != UInt64(OverflowStrategyIndex(OverflowStrategy.THROWING))) { kind }
                else {
                    match (kind) {
                        case ExprKind.NEG => ExprKind.TRY_NEG
                        case ExprKind.ADD => ExprKind.TRY_ADD
                        case ExprKind.SUB => ExprKind.TRY_SUB
                        case ExprKind.MUL => ExprKind.TRY_MUL
                        case _ => ExprKind.TRY_EXP
                    }
                }
            case ExprKind.LSHIFT => ExprKind.TRY_LSHIFT
            case ExprKind.RSHIFT => ExprKind.TRY_RSHIFT
            case ExprKind.DIV | ExprKind.MOD =>
                if (!InlineIntegerResult(body, expr)) { kind }
                else if (Word(body, expr, 0) != UInt64(OverflowStrategyIndex(OverflowStrategy.THROWING))) { ExprKind.INVALID }
                else if (kind == ExprKind.DIV) { ExprKind.TRY_DIV } else { ExprKind.TRY_MOD }
            case ExprKind.LOAD | ExprKind.STORE | ExprKind.GET_ELEMENT_REF | ExprKind.STORE_ELEMENT_REF |
                ExprKind.GET_ELEMENT_BY_NAME | ExprKind.STORE_ELEMENT_BY_NAME | ExprKind.TUPLE | ExprKind.FIELD |
                ExprKind.FIELD_BY_NAME | ExprKind.INSTANCEOF | ExprKind.CLASS_STATIC_CAST | ExprKind.GET_EXCEPTION |
                ExprKind.CONSTANT | ExprKind.DEBUGEXPR | ExprKind.NOT | ExprKind.BITNOT | ExprKind.BITAND |
                ExprKind.BITOR | ExprKind.BITXOR | ExprKind.LT | ExprKind.GT | ExprKind.LE | ExprKind.GE |
                ExprKind.EQUAL | ExprKind.NOTEQUAL | ExprKind.AND | ExprKind.OR |
                ExprKind.UNBOX_TO_VALUE | ExprKind.UNBOX_TO_REF => kind
            case _ => ExprKind.INVALID
        }
    }

    private func InlineIntegerResult(body: ChirFuncArena, expr: ExprId): Bool {
        let result = body.ReadExpr(expr).result
        if (result == ARENA_INVALID_ID) { return false }
        let kind = Int64(types.ReadType(ValueType(body, result)).kind)
        return kind >= TypeKindIndex(TypeKind.TYPE_INT8) && kind <= TypeKindIndex(TypeKind.TYPE_UINT_NATIVE)
    }

    func CollectCaptures(body: ChirFuncArena, group: GroupId, self: ValId,
        groups: ArrayList<GroupId>): Array<ValId> {
        Groups(body, group, groups)
        let defined = HashSet<ValId>()
        for (child in groups) {
            let row = body.ReadGroup(child)
            for (param in Ids(body, ArenaSpan(start: row.paramStart, len: row.paramLen))) { defined.add(param) }
            for (expr in Expressions(body, child)) { defined.add(body.ReadExpr(expr).result) }
        }
        let seen = HashSet<ValId>()
        let captures = ArrayList<ValId>()
        for (child in groups) {
            for (expr in Expressions(body, child)) {
                for (i in 0..body.FirstSuccessor(expr)) {
                    let value = body.Operand(expr, i)
                    if (ArenaValueTag(value) > ARENA_PARAMETER || value == self ||
                        defined.contains(value) || seen.contains(value)) { continue }
                    seen.add(value)
                    captures.add(value)
                }
            }
        }
        return captures.toArray()
    }

    func EraseLambdaBody(body: ChirFuncArena, lambda: ExprId, groups: ArrayList<GroupId>): Unit {
        // Break data dependencies within the discarded tree before removing its
        // rows. Block order can differ from dominance order.
        let dead = HashSet<ExprId>()
        for (group in groups) {
            for (expr in Expressions(body, group)) { dead.add(expr) }
        }
        var unused = ARENA_INVALID_ID
        for (expr in dead) {
            let value = body.ReadExpr(expr).result
            if (value == ARENA_INVALID_ID || body.ReadValue(value).userLen == 0) { continue }
            for (user in Users(body, value)) {
                ArenaRequire(dead.contains(user), "discarded lambda local has an external user")
            }
            if (unused == ARENA_INVALID_ID) { unused = body.CreateValue(ARENA_LOCAL, unit) }
            body.ReplaceUses(value, unused)
        }
        body.DetachOwnedGroups(lambda)
        for (i in 0..groups.size) {
            let group = groups[groups.size - 1 - i]
            for (expr in Expressions(body, group)) {
                if (body.OwnedGroups(expr).len != 0) { body.DetachOwnedGroups(expr) }
                body.RemoveExpr(expr)
            }
        }
        // Discard child groups only after removing their owner expressions.
        for (group in groups) {
            for (block in Blocks(body, group)) { body.RemoveBlock(block) }
            body.RemoveGroup(group)
        }
        body.RemoveExpr(lambda)
    }
}
