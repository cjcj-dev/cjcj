package cjcj::chir

import std.collection.*

// Expression edits maintain the block links, reverse uses and predecessor lists together.
extend ChirFuncArena {
    private func AppendUser(value: ValId, expr: ExprId): Unit {
        let index = ArenaValueIndex(value)
        var row = vals[index]
        if (row.userLen == 0) {
            row.singleUser = expr
        } else {
            row.extraUserStart = AppendArenaEntry(userPool, row.extraUserStart, row.userLen - 1, expr)
        }
        row.userLen++
        vals[index] = row
    }

    // Compact in visit order and remove just the first matching occurrence for
    // operand edits. Disconnecting an entire expression removes all its entries.
    private func RemoveUsers(value: ValId, expr: ExprId, all: Bool): Unit {
        let index = ArenaValueIndex(value)
        var row = vals[index]
        var written: UInt32 = 0
        var removed = false
        for (i in 0..row.userLen) {
            let user = if (i == 0) { row.singleUser } else { userPool[row.extraUserStart + (i - 1)] }
            if (user == expr && (all || !removed)) {
                removed = true
            } else {
                if (written != i) {
                    if (written == 0) { row.singleUser = user }
                    else { userPool[row.extraUserStart + (written - 1)] = user }
                }
                written++
            }
        }
        ArenaRequire(removed, "missing reverse use")
        if (written == 0) { row.singleUser = ARENA_INVALID_ID }
        row.userLen = written
        vals[index] = row
    }

    private func AddPredecessor(block: BlockId, source: BlockId): Unit {
        var row = blocks[block]
        row.predStart = AppendArenaEntry(idPool, row.predStart, row.predLen, source)
        row.predLen++
        blocks[block] = row
    }

    private func RemovePredecessor(block: BlockId, source: BlockId): Unit {
        var row = blocks[block]
        var i: UInt32 = 0
        while (i < row.predLen && idPool[row.predStart + i] != source) { i++ }
        ArenaRequire(i < row.predLen, "missing predecessor")
        row.predLen--
        for (j in i..row.predLen) { idPool[row.predStart + j] = idPool[row.predStart + j + 1] }
        blocks[block] = row
    }

    private func HasSuccessor(expr: ExprId, value: ValId): Bool {
        for (i in FirstSuccessor(expr)..OperandCount(expr)) {
            if (Operand(expr, i) == value) { return true }
        }
        return false
    }

    private func UpdateEdges(id: ExprId, block: BlockId, adding: Bool): Unit {
        let first = FirstSuccessor(id)
        let count = OperandCount(id)
        if (first == count) { return }
        if (count - first <= 2) {
            let target = ReadValue(Operand(id, first)).meta
            if (adding) { AddPredecessor(target, block) } else { RemovePredecessor(target, block) }
            if (count - first == 2) {
                let other = ReadValue(Operand(id, first + 1)).meta
                if (other != target) {
                    if (adding) { AddPredecessor(other, block) } else { RemovePredecessor(other, block) }
                }
            }
            return
        }
        let seen = HashSet<BlockId>()
        for (i in first..count) {
            let target = ReadValue(Operand(id, i)).meta
            if (!seen.contains(target)) {
                if (adding) { AddPredecessor(target, block) } else { RemovePredecessor(target, block) }
                seen.add(target)
            }
        }
    }

    private func CheckPosition(block: BlockId, before: ExprId, term: Bool, moving: ExprId): Unit {
        let row = blocks[block]
        ArenaRequire(row.group != ARENA_INVALID_ID, "block is detached")
        if (before != ARENA_INVALID_ID) {
            Active(before)
            ArenaRequire(links[before].parent == block && !term, "invalid insertion before an expression")
        } else {
            let tail = if (row.lastExpr == moving && moving != ARENA_INVALID_ID) { links[moving].prev }
                else { row.lastExpr }
            ArenaRequire(tail == ARENA_INVALID_ID || !IsTerminator(tail), "expression after a terminator")
        }
    }

    private func Attach(id: ExprId, block: BlockId, before: ExprId): Unit {
        var target = blocks[block]
        let prev = if (before == ARENA_INVALID_ID) { target.lastExpr } else { links[before].prev }
        var link = ExprLink()
        link.parent = block
        link.prev = prev
        link.next = before
        links[id] = link
        if (prev == ARENA_INVALID_ID) {
            target.firstExpr = id
        } else {
            var previous = links[prev]
            previous.next = id
            links[prev] = previous
        }
        if (before == ARENA_INVALID_ID) {
            target.lastExpr = id
        } else {
            var next = links[before]
            next.prev = id
            links[before] = next
        }
        target.exprCount++
        blocks[block] = target
    }

    private func Detach(id: ExprId): Unit {
        let link = links[id]
        var row = blocks[link.parent]
        if (link.prev == ARENA_INVALID_ID) {
            row.firstExpr = link.next
        } else {
            var previous = links[link.prev]
            previous.next = link.next
            links[link.prev] = previous
        }
        if (link.next == ARENA_INVALID_ID) {
            row.lastExpr = link.prev
        } else {
            var next = links[link.next]
            next.prev = link.prev
            links[link.next] = next
        }
        row.exprCount--
        blocks[link.parent] = row
        links[id] = ExprLink()
    }

    public func AppendExpr(block: BlockId, kind: ExprKind, operands: Array<ValId>,
        result!: ValId = ARENA_INVALID_ID, payload!: Array<UInt64> = [], loc!: UInt64 = 0): ExprId {
        return Insert(block, ARENA_INVALID_ID, kind, operands, result, payload, loc)
    }

    public func InsertBefore(before: ExprId, kind: ExprKind, operands: Array<ValId>,
        result!: ValId = ARENA_INVALID_ID, payload!: Array<UInt64> = [], loc!: UInt64 = 0): ExprId {
        Active(before)
        return Insert(links[before].parent, before, kind, operands, result, payload, loc)
    }

    private func Insert(block: BlockId, before: ExprId, kind: ExprKind, operands: Array<ValId>,
        result: ValId, payload: Array<UInt64>, loc: UInt64): ExprId {
        Mutable()
        ArenaRequire(operands.size < Int64(ARENA_INVALID_ID) && payload.size < Int64(ARENA_INVALID_ID),
            "arena expression is too large")
        let ordinal = UInt8(ExprKindIndex(kind))
        ArenaRequire(ordinal != 0, "invalid arena opcode")
        CheckPosition(block, before, ArenaOpcodeIsTerminator(ordinal), ARENA_INVALID_ID)
        let group = blocks[block].group
        let count = UInt32(operands.size)
        var first = count
        for ((i, operand) in operands.enumerate()) {
            let value = ReadValue(operand)
            if (ArenaValueTag(operand) == ARENA_GROUP) { LiveGroup(value.meta) }
            if (ArenaValueTag(operand) == ARENA_BLOCK) {
                first = min(first, UInt32(i))
                ArenaRequire(blocks[value.meta].group == group && blocks[value.meta].value == operand,
                    "successor belongs to another group or is invalid")
            } else {
                ArenaRequire(first == count, "successor operands must form a suffix")
            }
        }
        ArenaRequire(ArenaOpcodeAllowsSuccessors(ordinal, count - first), "invalid successor count")
        if (result != ARENA_INVALID_ID) {
            ArenaRequire(ArenaValueTag(result) == ARENA_LOCAL && ReadValue(result).defExpr == ARENA_INVALID_ID,
                "expression result already has a definition or is not local")
        }
        var row = ExprSlot()
        if (loc != 0) { locations.Validate(loc) }
        row.kind = ordinal
        row.packedLoc = loc
        row.result = result
        row.flags = ARENA_ATTACHED | ARENA_CONNECTED
        row = EncodeOperands(row, operands, first, payload)
        let id = exprs.Add(row)
        TrackPayload(kind, Payload(id))
        if (kind == ExprKind.EXCLAVE) { mayHaveNestedExclave = true }
        links.Add(ExprLink())
        Attach(id, block, before)
        if (result != ARENA_INVALID_ID) {
            let index = ArenaValueIndex(result)
            var value = vals[index]
            value.defExpr = id
            vals[index] = value
        }
        for (operand in operands) { AppendUser(operand, id) }
        UpdateEdges(id, block, true)
        return id
    }

    private func EncodeOperands(old: ExprSlot, operands: Array<ValId>, first: UInt32,
        payload: Array<UInt64>): ExprSlot {
        var row = old
        let count = UInt32(operands.size)
        row.inlineCount = UInt8(min(count, 2u32))
        if (count >= 1) { row.op0 = operands[0] }
        if (count >= 2) { row.op1 = operands[1] }
        let overflow = count - UInt32(row.inlineCount)
        row.extraOpStart = opPool.Reserve(overflow)
        for (i in 0..Int64(overflow)) { opPool[row.extraOpStart + UInt32(i)] = operands[i + 2] }
        row.flags &= UInt16.Max ^ ARENA_WIDE
        let wide = count >= UInt32(UInt16.Max)
        row.extraOpLen = if (wide) { UInt16.Max } else { UInt16(overflow) }
        row.firstSuccessor = UInt16(min(first, UInt32(UInt16.Max)))
        if (wide) { row.flags |= ARENA_WIDE }
        row.payloadIdx = StorePayload(payload, wide, count, first)
        return row
    }

    // Preserve the expression/result IDs, exception edges, annotations and location.
    public func RewriteApply(id: ExprId, callee: ValId, args: Array<ValId>): Unit {
        Mutable()
        let row = Active(id)
        let kind = ArenaExprKind(row.kind)
        ArenaRequire(kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY, "expected direct call")
        let first = FirstSuccessor(id)
        let n = OperandCount(id)
        let next = [callee].concat(args)
        for (v in next) {
            ReadValue(v)
            ArenaRequire(ArenaValueTag(v) != ARENA_BLOCK && ArenaValueTag(v) != ARENA_GROUP, "invalid call operand")
        }
        let edges = Array<ValId>(Int64(n - first), { i => Operand(id, first + UInt32(i)) })
        let words = Payload(id)
        let payload = Array<UInt64>(Int64(words.len), { i => WordAt(words, UInt32(i)) })
        for (i in 0..first) { RemoveUsers(Operand(id, i), id, false) }
        exprs[id] = EncodeOperands(row, next.concat(edges), UInt32(next.size), payload)
        for (v in next) { AppendUser(v, id) }
        TrackPayload(kind, Payload(id))
    }

    public func SetExprPayload(id: ExprId, payload: Array<UInt64>): Unit {
        Mutable()
        var row = Active(id)
        ArenaRequire(payload.size < Int64(ARENA_INVALID_ID), "arena payload is too large")
        let wide = (row.flags & ARENA_WIDE) != 0
        let count = OperandCount(id)
        let first = FirstSuccessor(id)
        row.payloadIdx = StorePayload(payload, wide, count, first)
        exprs[id] = row
        TrackPayload(ArenaExprKind(row.kind), Payload(id))
    }

    private func StorePayload(payload: Array<UInt64>, wide: Bool, count: UInt32, first: UInt32): UInt32 {
        if (!wide && payload.isEmpty()) { return ARENA_INVALID_ID }
        let index = extraData.size
        if (wide) {
            extraData.Add(UInt64(count))
            extraData.Add(UInt64(first))
        }
        extraData.Add(UInt64(payload.size))
        extraData.Append(payload)
        return index
    }

    public func SetExprLocation(id: ExprId, loc: UInt64): Unit {
        Mutable()
        var row = Active(id)
        locations.Validate(loc)
        row.packedLoc = loc
        exprs[id] = row
    }

    func RedirectExit(expr: ExprId, target: BlockId): Unit {
        Mutable()
        var row = Active(expr)
        let parent = links[expr].parent
        let dest = blocks[target]
        ArenaRequire(row.kind == UInt8(ExprKindIndex(ExprKind.EXIT)) && OperandCount(expr) <= 1 &&
            row.result == ARENA_INVALID_ID && dest.group == blocks[parent].group, "invalid loop exit")
        if (row.inlineCount != 0) { RemoveUsers(row.op0, expr, true) }
        row.kind = UInt8(ExprKindIndex(ExprKind.GOTO))
        row.op0 = dest.value
        row.inlineCount = 1
        row.firstSuccessor = 0
        exprs[expr] = row
        AppendUser(dest.value, expr)
        AddPredecessor(target, parent)
    }

    private func CheckReplacement(expr: ExprId, old: ValId, value: ValId): Unit {
        let replacement = ReadValue(value)
        if (ArenaValueTag(value) == ARENA_GROUP) { LiveGroup(replacement.meta) }
        let successor = ArenaValueTag(old) == ARENA_BLOCK
        ArenaRequire(successor == (ArenaValueTag(value) == ARENA_BLOCK), "operand and successor domains differ")
        if (successor) {
            let target = blocks[replacement.meta]
            ArenaRequire(target.value == value && target.group == blocks[links[expr].parent].group,
                "successor belongs to another group or is invalid")
        }
    }

    public func ReplaceOperand(expr: ExprId, index: UInt32, value: ValId): Unit {
        Mutable()
        Active(expr)
        let old = Operand(expr, index)
        if (old == value) { return }
        CheckReplacement(expr, old, value)
        let successor = ArenaValueTag(old) == ARENA_BLOCK
        let addEdge = successor && !HasSuccessor(expr, value)
        RemoveUsers(old, expr, false)
        StoreOperand(expr, index, value)
        AppendUser(value, expr)
        if (successor) {
            let parent = links[expr].parent
            if (!HasSuccessor(expr, old)) { RemovePredecessor(ReadValue(old).meta, parent) }
            if (addEdge) { AddPredecessor(ReadValue(value).meta, parent) }
        }
    }

    // Successor indices are relative to the start of the successor suffix.
    public func ReplaceSuccessor(expr: ExprId, index: UInt32, block: BlockId): Unit {
        let first = FirstSuccessor(expr)
        ArenaIndex(index, OperandCount(expr) - first)
        ReplaceOperand(expr, first + index, blocks[block].value)
    }

    public func ReplaceUses(from: ValId, to: ValId): Unit {
        Mutable()
        let index = CheckedValueIndex(from)
        CheckedValueIndex(to)
        if (from == to) { return }
        var source = vals[index]
        if (ArenaValueTag(from) == ARENA_LOCAL) {
            // Local rewrites never touch successor slots. The source span stays
            // stable while destination occurrences are appended.
            if (source.userLen == 0) { return }
            ArenaRequire(ArenaValueTag(to) != ARENA_BLOCK, "operand and successor domains differ")
            if (ArenaValueTag(to) == ARENA_GROUP) { LiveGroup(vals[ArenaValueIndex(to)].meta) }
            var last = ARENA_INVALID_ID
            for (i in 0..source.userLen) {
                let expr = User(from, i)
                if (expr != last) {
                    for (j in 0..FirstSuccessor(expr)) {
                        if (Operand(expr, j) == from) { StoreOperand(expr, j, to) }
                    }
                    last = expr
                }
                AppendUser(to, expr)
            }
            source.singleUser = ARENA_INVALID_ID
            source.userLen = 0
            vals[index] = source
            return
        }
        let users = Array<ExprId>(Int64(source.userLen), { i => User(from, UInt32(i)) })
        let seen = HashSet<ExprId>()
        let unique = ArrayList<ExprId>()
        for (expr in users) {
            if (!seen.contains(expr)) {
                CheckReplacement(expr, from, to)
                seen.add(expr)
                unique.add(expr)
            }
        }
        let successor = ArenaValueTag(from) == ARENA_BLOCK
        for (expr in unique) {
            let addEdge = successor && !HasSuccessor(expr, to)
            for (i in 0..OperandCount(expr)) {
                if (Operand(expr, i) == from) { StoreOperand(expr, i, to) }
            }
            if (successor) {
                let parent = links[expr].parent
                RemovePredecessor(ReadValue(from).meta, parent)
                if (addEdge) { AddPredecessor(ReadValue(to).meta, parent) }
            }
        }
        // Reproduce the source list order, including interleaved occurrences.
        for (expr in users) { AppendUser(to, expr) }
        source.singleUser = ARENA_INVALID_ID
        source.userLen = 0
        vals[index] = source
    }

    public func MoveExpr(expr: ExprId, block: BlockId, before!: ExprId = ARENA_INVALID_ID): Unit {
        Mutable()
        Active(expr)
        let link = links[expr]
        if (block == link.parent && (before == expr || before == link.next)) { return }
        CheckPosition(block, before, IsTerminator(expr), expr)
        if (block != link.parent) {
            let group = blocks[block].group
            for (i in FirstSuccessor(expr)..OperandCount(expr)) {
                let target = ReadValue(Operand(expr, i)).meta
                ArenaRequire(blocks[target].group == group, "moving expression would cross a CFG group")
            }
            var ancestor = group
            while (ancestor != ARENA_INVALID_ID) {
                let owner = ReadGroup(ancestor).ownerExpr
                ArenaRequire(owner != expr, "moving expression would create cyclic group ownership")
                ancestor = if (owner == ARENA_INVALID_ID) { ARENA_INVALID_ID } else { blocks[links[owner].parent].group }
            }
            UpdateEdges(expr, link.parent, false)
        }
        Detach(expr)
        Attach(expr, block, before)
        if (block != link.parent) { UpdateEdges(expr, block, true) }
    }

    public func RemoveExpr(expr: ExprId): Unit {
        Mutable()
        var row = Active(expr)
        ArenaRequire(OwnedGroups(expr).len == 0, "detach or transfer child groups before removing their owner")
        if (row.result != ARENA_INVALID_ID) {
            let value = ReadValue(row.result)
            for (i in 0..value.userLen) {
                ArenaRequire(User(row.result, i) == expr, "expression result still has users")
            }
        }
        UpdateEdges(expr, links[expr].parent, false)
        let count = OperandCount(expr)
        if (count <= 2) {
            // Inline operands need no scratch storage.
            if (count > 0) { RemoveUsers(row.op0, expr, true) }
            if (count == 2 && row.op1 != row.op0) { RemoveUsers(row.op1, expr, true) }
        } else if (count <= 8) {
            for (i in 0..count) {
                let operand = Operand(expr, i)
                var j = 0u32
                while (j < i && Operand(expr, j) != operand) { j++ }
                if (j == i) { RemoveUsers(operand, expr, true) }
            }
        } else {
            // Stamp each value once even for wide calls or repeated switch
            // destinations. Each removed expression ID is used once.
            let seen = removedOperands ?? ArenaBuffer<ExprId>(ARENA_INVALID_ID)
            seen.Reserve(vals.size - seen.size)
            removedOperands = Some(seen)
            for (i in 0..count) {
                let operand = Operand(expr, i)
                let index = ArenaValueIndex(operand)
                if (seen[index] != expr) {
                    seen[index] = expr
                    RemoveUsers(operand, expr, true)
                }
            }
        }
        Detach(expr)
        if (row.result != ARENA_INVALID_ID) {
            let index = ArenaValueIndex(row.result)
            var value = vals[index]
            value.defExpr = ARENA_INVALID_ID
            vals[index] = value
        }
        row = ExprSlot()
        row.flags = ARENA_DELETED
        exprs[expr] = row
        exprAttrs?.remove(expr)
        exprAnnotationSpans?.remove(expr)
    }
}
