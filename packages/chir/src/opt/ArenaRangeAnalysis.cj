package cjcj::chir.opt

import cjcj::chir.*
import std.collection.{ArrayList, HashMap}

// One dense scratch row per function. First arrival at a block stores only its
// non-top facts in a primitive pool. Later arrivals can only widen those facts.
// A class body cannot see its own extension members, so the constructor reaches the solver through here.
func ArenaSolveRanges(analysis: ArenaRangeAnalysis, order: ArenaBlockOrder): Unit {
    analysis.Solve(order)
}

public class ArenaRangeAnalysis {
    let body: ChirFuncArena
    let targetPtrBits: UInt64
    let refine: Bool
    let globalConsts: Option<HashMap<GlobalId, ArenaGlobalConst>>
    let initial: Array<ArenaInterval>
    let state: Array<ArenaInterval>
    let numbers: Array<ArenaNumber>
    let declaredKinds: Array<UInt8>
    let cells: Array<Bool>
    let aggregateCells: Array<Bool>
    let aggState: Array<ArenaAggFact>
    let aggWritten: Array<Bool>
    let aggTouched = ArrayList<Int64>()
    let arrayLengths: Array<Bool>
    let stringLengths: Array<Bool>
    let arrayListSizes: Array<Bool>
    let methods: Array<ArenaArrayMethod>
    let touched = ArrayList<Int64>()
    let written: Array<Bool>
    let symbolic = HashMap<UInt64, UInt8>()
    let symbolicGap = HashMap<UInt64, UInt64>()
    let symbolicValues: Array<Bool>
    let expired = ArrayList<UInt64>()
    let assumed = ArrayList<(UInt64, UInt8)>()
    let assumedGaps = ArrayList<(UInt64, UInt64)>()
    var inputs: ArenaRangeInputs
    let visits: Array<Int64>
    let work: ArenaRpoWorklist
    var ascendingBlock: BlockId = ARENA_INVALID_ID
    var widenedAny: Bool = false
    var narrowing = false

    public init(body: ChirFuncArena, refine!: Bool = true, targetPtrBits!: UInt64 = UInt64(sizeOf<IntNative>() * 8)) {
        this(body, ArenaArrayNames((body.Types() as ChirTypeArena).getOrThrow().strings), refine, targetPtrBits)
    }

    init(body: ChirFuncArena, names: ArenaArrayNames, refine: Bool, targetPtrBits: UInt64,
        globalConsts!: Option<HashMap<GlobalId, ArenaGlobalConst>> = None) {
        this.body = body
        this.refine = refine
        this.targetPtrBits = targetPtrBits
        this.globalConsts = globalConsts
        let values = Int64(body.ValueCount())
        let formats = Array<ArenaNumber>(values, repeat: ArenaNumber(0))
        let kinds = Array<UInt8>(values, repeat: 0)
        let lengths = Array<Bool>(values, repeat: false)
        let strLengths = Array<Bool>(values, repeat: false)
        let listSizes = Array<Bool>(values, repeat: false)
        let tracked = Array<Bool>(values, repeat: false)
        let aggTracked = Array<Bool>(values, repeat: false)
        let methodTable = Array<ArenaArrayMethod>(Int64(body.ExprCount()), { i =>
            let row = body.ReadExpr(UInt32(i))
            if ((row.flags & ARENA_DELETED) != 0) { ArenaArrayMethod.Other }
            else { names.ArrayMethod(body, UInt32(i), ArenaExprKind(row.kind)) }
        })
        numbers = formats
        declaredKinds = kinds
        arrayLengths = lengths
        stringLengths = strLengths
        arrayListSizes = listSizes
        cells = tracked
        aggregateCells = aggTracked
        aggState = Array<ArenaAggFact>(values, repeat: ArenaAggFact.Empty)
        aggWritten = Array<Bool>(values, repeat: false)
        methods = methodTable
        written = Array<Bool>(values, repeat: false)
        symbolicValues = Array<Bool>(if (refine) { values } else { 0 }, repeat: false)
        let types = body.Types()
        initial = Array<ArenaInterval>(values, { i =>
            let value = body.ValueIdAt(UInt32(i))
            let row = body.ReadValue(value)
            let ty = if (row.typeId == ARENA_INVALID_ID) { TypeSlot() } else { types.ReadType(row.typeId) }
            let declared = ArenaNumber(ty.kind, targetPtrBits: targetPtrBits)
            kinds[i] = declared.kind
            var num = declared
            if (names.IsArrayType(types, ty)) {
                lengths[i] = true
                num = ArenaNumber(4)
            } else if (names.IsStringType(types, ty)) {
                strLengths[i] = true
                num = ArenaNumber(4)
            } else if (names.IsArrayListType(types, row.typeId)) {
                listSizes[i] = true
                num = ArenaNumber(4)
            }
            let privateCell = PrivateCell(body, methodTable, value, row)
            if (privateCell) {
                let cellType = types.ReadType(ArenaPayloadType(body, row.defExpr))
                num = ArenaNumber(cellType.kind, targetPtrBits: targetPtrBits)
                if (names.IsArrayType(types, cellType)) { num = ArenaNumber(4); lengths[i] = true }
                tracked[i] = num.width != 0 || num.IsFloat()
                if (!tracked[i] && (cellType.kind == UInt8(TypeKindIndex(TypeKind.TYPE_TUPLE)) ||
                    cellType.kind == UInt8(TypeKindIndex(TypeKind.TYPE_ENUM)))) {
                    aggTracked[i] = true
                }
            }
            formats[i] = num
            if (!privateCell && strLengths[i]) {
                return ArenaInterval(num.sign, num.Rank(0xFFFF_FFFFu64))
            }
            if (!privateCell && !lengths[i] && !listSizes[i] && ArenaValueTag(value) == ARENA_LITERAL) {
                let literal = types.ReadConstant(row.meta)
                if (literal.kind == 3 && declared.IsFloat()) {
                    let bits = CutOffHighBits(Float64.fromBits(literal.bits), ArenaWireTypeKind(declared.kind)).toBits()
                    return ArenaInterval(bits, bits)
                }
                if ((literal.kind == 1 || literal.kind == 2) && declared.width != 0) {
                    let rank = declared.Rank(literal.bits)
                    return ArenaInterval(rank, rank)
                }
            }
            num.Top()
        })
        state = initial.clone()
        let blocks = Int64(body.BlockCount())
        inputs = ArenaRangeInputs(blocks)
        visits = Array<Int64>(blocks, repeat: 0)
        let order = ArenaBlockOrder(body)
        work = ArenaRpoWorklist(order)
        ArenaSolveRanges(this, order)
    }

    private static func PrivateCell(body: ChirFuncArena, methods: Array<ArenaArrayMethod>,
        value: ValId, row: ValSlot): Bool {
        if (row.defExpr == ARENA_INVALID_ID) { return false }
        let kind = ArenaKind(body, row.defExpr)
        if (kind != ExprKind.ALLOCATE && kind != ExprKind.TRY_ALLOCATE) { return false }
        let group = body.ReadBlock(body.ReadLink(row.defExpr).parent).group
        for (i in 0..row.userLen) {
            let e = body.User(value, i)
            if (body.ReadBlock(body.ReadLink(e).parent).group != group) { return false }
            match (ArenaKind(body, e)) {
                case ExprKind.DEBUGEXPR | ExprKind.LOAD => ()
                case ExprKind.STORE => if (body.Operand(e, 1) != value || body.Operand(e, 0) == value) { return false }
                case ExprKind.APPLY | ExprKind.TRY_APPLY =>
                    // Only the receiver may name this private array cell.
                    if (body.FirstSuccessor(e) < 2 || body.Operand(e, 1) != value) { return false }
                    for (j in 2u32..body.FirstSuccessor(e)) { if (body.Operand(e, j) == value) { return false } }
                    match (methods[Int64(e)]) {
                        case ArenaArrayMethod.Other => return false
                        case _ => ()
                    }
                case _ => return false
            }
        }
        return true
    }
}

extend ArenaRangeAnalysis {
    func Solve(order: ArenaBlockOrder): Unit {
        if (body.RootGroup() != ARENA_INVALID_ID) { Seed(body.RootGroup()) }
        while (!work.IsEmpty()) {
            ascendingBlock = work.Pop()
            visits[Int64(ascendingBlock)]++
            Restore(ascendingBlock, inputs)
            Walk(ascendingBlock, None)
        }
        if (widenedAny) { Narrow(order) }
    }

    private func Narrow(order: ArenaBlockOrder): Unit {
        narrowing = true
        for (_ in 0..4) {
            // Compute F(previous) into fresh rows. Every reachable predecessor
            // transfers from the same post-fixpoint, including late backedges.
            let previous = inputs
            inputs = ArenaRangeInputs(visits.size)
            Seed(body.RootGroup())
            for (rank in 0..order.OrderCount()) {
                let block = order.BlockAt(rank)
                if (previous.reached[Int64(block)]) {
                    visits[Int64(block)]++
                    Restore(block, previous)
                    Walk(block, None)
                }
            }
            if (SameInputs(previous)) { break }
        }
        narrowing = false
    }

    private func SameInputs(previous: ArenaRangeInputs): Bool {
        for (b in 0..visits.size) {
            if (inputs.reached[b] != previous.reached[b]) { return false }
            if (!inputs.reached[b]) { continue }
            Restore(UInt32(b), previous)
            var count = 0i64
            var link = inputs.heads[b]
            while (link != ARENA_INVALID_ID) {
                let fact = inputs.facts[link]
                let old = state[fact.index]
                if (!old.Same(fact.bounds)) { return false }
                if (written[fact.index]) { count++ }
                link = fact.next
            }
            if (count != touched.size) { return false }
            count = 0
            link = inputs.aggHeads[b]
            while (link != ARENA_INVALID_ID) {
                let fact = inputs.aggFacts[link]
                if (!SameAgg(aggState[fact.index], fact.fact)) { return false }
                if (aggWritten[fact.index]) { count++ }
                link = fact.next
            }
            if (count != aggTouched.size) { return false }
            count = 0
            link = inputs.symbolicHeads[b]
            while (link != ARENA_INVALID_ID) {
                let fact = inputs.symbolicFacts[link]
                if ((symbolic.get(fact.pair) ?? ARENA_ORDER_UNKNOWN) != fact.order) { return false }
                if (fact.order != ARENA_ORDER_UNKNOWN) { count++ }
                link = fact.next
            }
            if (count != symbolic.size) { return false }
            count = 0
            link = inputs.gapHeads[b]
            while (link != ARENA_INVALID_ID) {
                let fact = inputs.gapFacts[link]
                if ((symbolicGap.get(fact.pair) ?? 0u64) != fact.gap) { return false }
                if (fact.gap != 0) { count++ }
                link = fact.next
            }
            if (count != symbolicGap.size) { return false }
        }
        return true
    }

    private func Seed(group: GroupId): Unit {
        let entry = ArenaCallableEntry(body, group)
        // A callable entry always receives the initial state, even if a
        // backedge reached it before its owning expression was replayed.
        if (entry != ARENA_INVALID_ID && (!IsReachable(entry) || inputs.heads[Int64(entry)] != ARENA_INVALID_ID ||
            inputs.aggHeads[Int64(entry)] != ARENA_INVALID_ID ||
            inputs.symbolicHeads[Int64(entry)] != ARENA_INVALID_ID ||
            inputs.gapHeads[Int64(entry)] != ARENA_INVALID_ID)) {
            inputs.heads[Int64(entry)] = ARENA_INVALID_ID
            inputs.aggHeads[Int64(entry)] = ARENA_INVALID_ID
            inputs.symbolicHeads[Int64(entry)] = ARENA_INVALID_ID
            inputs.gapHeads[Int64(entry)] = ARENA_INVALID_ID
            Queue(entry)
        }
    }

    private func MergeLambda(group: GroupId): Unit {
        let entry = ArenaCallableEntry(body, group)
        if (entry == ARENA_INVALID_ID) { return }
        let b = Int64(entry)
        if (!IsReachable(entry)) {
            for (i in touched) {
                if (!cells[i] && !state[i].Same(initial[i])) {
                    inputs.heads[b] = inputs.facts.Add(ArenaIncomingRange(i, state[i], inputs.heads[b]))
                }
            }
            for (i in aggTouched) {
                if (!aggregateCells[i] && !IsAggEmpty(aggState[i])) {
                    inputs.aggHeads[b] = inputs.aggFacts.Add(ArenaIncomingAgg(i, aggState[i], inputs.aggHeads[b]))
                }
            }
            Queue(entry)
            return
        }
        let widen = !narrowing && visits[b] >= 4
        var link = inputs.heads[b]
        while (link != ARENA_INVALID_ID) {
            var fact = inputs.facts[link]
            let incoming = if (cells[fact.index]) { initial[fact.index] } else { state[fact.index] }
            let (bounds, widened) = ArenaJoinFact(numbers[fact.index], fact.bounds, incoming, refine, widen)
            if (widened) { widenedAny = true }
            if (!bounds.Same(fact.bounds)) {
                fact.bounds = bounds
                inputs.facts[link] = fact
                Queue(entry)
            }
            link = fact.next
        }
        link = inputs.aggHeads[b]
        while (link != ARENA_INVALID_ID) {
            var fact = inputs.aggFacts[link]
            let incoming = if (aggregateCells[fact.index]) { ArenaAggFact.Unknown } else { aggState[fact.index] }
            let joined = JoinAgg(fact.fact, incoming)
            if (!SameAgg(joined, fact.fact)) {
                fact.fact = joined
                inputs.aggFacts[link] = fact
                Queue(entry)
            }
            link = fact.next
        }
    }

    private func Queue(block: BlockId): Unit {
        inputs.reached[Int64(block)] = true
        if (!narrowing) { work.Schedule(block) }
    }

    public func IsReachable(block: BlockId): Bool { inputs.reached[Int64(block)] }

    func StructuralOrder(): ArenaBlockOrder { work.order }

    @When[test]
    func VisitCount(block: BlockId): Int64 { visits[Int64(block)] }

    public func Range(value: ValId): ArenaInterval { state[ArenaIndexOfValue(value)] }

    func Write(i: Int64, raw: ArenaInterval): Unit {
        let bounds = numbers[i].Normalize(raw)
        if (!written[i] && !initial[i].Same(bounds)) {
            written[i] = true
            touched.add(i)
        }
        state[i] = bounds
    }

    private func WriteAgg(i: Int64, fact: ArenaAggFact): Unit {
        if (!aggWritten[i] && !IsAggEmpty(fact)) {
            aggWritten[i] = true
            aggTouched.add(i)
        }
        aggState[i] = fact
    }

    func ExportConst(value: ValId, depth!: Int64 = 0): Option<ArenaGlobalConst> {
        if (value == ARENA_INVALID_ID || depth > 1) { return None }
        let idx = ArenaIndexOfValue(value)
        let num = Number(value)
        if (!arrayLengths[idx] && !stringLengths[idx] && !arrayListSizes[idx] && (num.width != 0 || num.IsFloat())) {
            let r = state[idx]
            if (r.Single()) { return Some(ArenaGlobalConst.Scalar(num.kind, r)) }
            return None
        }
        if (depth > 0) { return None }
        match (aggState[idx]) {
            case ArenaAggFact.TupleExpr(te) =>
                let count = Int64(body.FirstSuccessor(te))
                let elems = Array<Option<ArenaGlobalConst>>(count, { k => ExportConst(body.Operand(te, UInt32(k)), depth: depth + 1) })
                for (elem in elems) {
                    if (elem.isSome()) { return Some(ArenaGlobalConst.Aggregate(elems)) }
                }
                return None
            case ArenaAggFact.Global(_, _, gc) => return Some(gc)
            case _ => return None
        }
    }

    func Number(value: ValId): ArenaNumber {
        if (value == ARENA_INVALID_ID) { return ArenaNumber(0) }
        let i = ArenaIndexOfValue(value)
        let kind = declaredKinds[i]
        let format = numbers[i]
        return if (kind == format.kind) { format } else { ArenaNumber(kind, targetPtrBits: targetPtrBits) }
    }

    private func Restore(block: BlockId, from: ArenaRangeInputs): Unit {
        for (i in touched) { state[i] = initial[i]; written[i] = false }
        touched.clear()
        var link = from.heads[Int64(block)]
        while (link != ARENA_INVALID_ID) {
            let fact = from.facts[link]
            Write(fact.index, fact.bounds)
            link = fact.next
        }
        for (i in aggTouched) { aggState[i] = ArenaAggFact.Empty; aggWritten[i] = false }
        aggTouched.clear()
        link = from.aggHeads[Int64(block)]
        while (link != ARENA_INVALID_ID) {
            let fact = from.aggFacts[link]
            WriteAgg(fact.index, fact.fact)
            link = fact.next
        }
        symbolic.clear()
        link = from.symbolicHeads[Int64(block)]
        while (link != ARENA_INVALID_ID) {
            let fact = from.symbolicFacts[link]
            if (fact.order != ARENA_ORDER_UNKNOWN) { symbolic[fact.pair] = fact.order }
            link = fact.next
        }
        symbolicGap.clear()
        link = from.gapHeads[Int64(block)]
        while (link != ARENA_INVALID_ID) {
            let fact = from.gapFacts[link]
            if (fact.gap != 0) { symbolicGap[fact.pair] = fact.gap }
            link = fact.next
        }
    }

    func Merge(block: BlockId): Unit {
        let b = Int64(block)
        if (!IsReachable(block)) {
            for (i in touched) {
                if (!state[i].Same(initial[i])) {
                    inputs.heads[b] = inputs.facts.Add(ArenaIncomingRange(i, state[i], inputs.heads[b]))
                }
            }
            for (i in aggTouched) {
                if (!IsAggEmpty(aggState[i])) {
                    inputs.aggHeads[b] = inputs.aggFacts.Add(ArenaIncomingAgg(i, aggState[i], inputs.aggHeads[b]))
                }
            }
            for ((pair, order) in symbolic) {
                inputs.symbolicHeads[b] = inputs.symbolicFacts.Add(ArenaSymbolicBound(pair, order, inputs.symbolicHeads[b]))
            }
            for ((pair, gap) in symbolicGap) {
                inputs.gapHeads[b] = inputs.gapFacts.Add(ArenaSymbolicGap(pair, gap, inputs.gapHeads[b]))
            }
            Queue(block)
            return
        }
        // Every cycle crosses a backward RPO edge. Forward edges can keep the
        // guard's exact bounds, even after repeated visits.
        let widen = !narrowing && visits[b] >= 4 && work.IsBackedge(ascendingBlock, block)
        var link = inputs.heads[b]
        while (link != ARENA_INVALID_ID) {
            var fact = inputs.facts[link]
            let (bounds, widened) = ArenaJoinFact(numbers[fact.index], fact.bounds, state[fact.index], refine, widen)
            if (widened) { widenedAny = true }
            if (!bounds.Same(fact.bounds)) {
                fact.bounds = bounds
                inputs.facts[link] = fact
                Queue(block)
            }
            link = fact.next
        }
        link = inputs.aggHeads[b]
        while (link != ARENA_INVALID_ID) {
            var fact = inputs.aggFacts[link]
            let joined = JoinAgg(fact.fact, aggState[fact.index])
            if (!SameAgg(joined, fact.fact)) {
                fact.fact = joined
                inputs.aggFacts[link] = fact
                Queue(block)
            }
            link = fact.next
        }
        link = inputs.symbolicHeads[b]
        while (link != ARENA_INVALID_ID) {
            var fact = inputs.symbolicFacts[link]
            if (fact.order != ARENA_ORDER_UNKNOWN) {
                let joined = fact.order | (symbolic.get(fact.pair) ?? ARENA_ORDER_UNKNOWN)
                if (joined != fact.order) {
                    fact.order = joined
                    inputs.symbolicFacts[link] = fact
                    Queue(block)
                }
            }
            link = fact.next
        }
        link = inputs.gapHeads[b]
        while (link != ARENA_INVALID_ID) {
            var fact = inputs.gapFacts[link]
            if (fact.gap != 0) {
                let incoming = symbolicGap.get(fact.pair) ?? 0u64
                var joined = min(fact.gap, incoming)
                if (widen && joined < fact.gap) { joined = if (incoming > 0) { 1u64 } else { 0u64 } }
                if (joined != fact.gap) {
                    fact.gap = joined
                    inputs.gapFacts[link] = fact
                    Queue(block)
                }
            }
            link = fact.next
        }
    }

    // The visitor sees the stable operand and result intervals. Edits must be
    // deferred until traversal completes.
    public func Visit(visit: (ExprId) -> Unit): Unit {
        VisitExpressions({ e, _, _ => visit(e) })
    }

    func VisitExpressions(visit: (ExprId, ExprKind, ExprSlot) -> Unit): Unit {
        for (b in 0..body.BlockCount()) {
            if (IsReachable(b)) { Restore(b, inputs); Walk(b, Some(visit)) }
        }
    }

    // Visits every structurally reachable block, for bodies no caller can enter.
    func VisitUncallable(visit: (ExprId) -> Unit): Unit {
        for (rank in 0..work.order.OrderCount()) {
            let block = work.order.BlockAt(rank)
            Restore(block, inputs)
            Walk(block, Some({ e, _, _ => visit(e) }))
        }
    }

    private func Walk(block: BlockId, visit: Option<(ExprId, ExprKind, ExprSlot) -> Unit>): Unit {
        var e = body.ReadBlock(block).firstExpr
        while (e != ARENA_INVALID_ID) {
            let row = body.ReadExpr(e)
            let kind = ArenaExprKind(row.kind)
            let result = row.result
            match (methods[Int64(e)]) {
                case ArenaArrayMethod.Init =>
                    let n = body.FirstSuccessor(e)
                    if (n >= 2) {
                        let i = ArenaIndexOfValue(body.Operand(e, 1))
                        if (cells[i] && arrayLengths[i]) {
                            let length = if (n == 2) { ArenaInterval(numbers[i].sign, numbers[i].sign) }
                                else if (n == 4 || n == 5) {
                                    let arg = body.Operand(e, if (n == 4) { 2u32 } else { 4u32 })
                                    if (Number(arg).kind == 4) { Range(arg) } else { numbers[i].Top() }
                                } else { numbers[i].Top() }
                            Write(i, length)
                        }
                    }
                case _ => ()
            }
            if (kind == ExprKind.STORE) {
                let cell = ArenaIndexOfValue(body.Operand(e, 1))
                if (cells[cell]) {
                    ForgetSymbolic(cell)
                    let src = body.Operand(e, 0)
                    Write(cell, if (arrayLengths[cell] && !arrayLengths[ArenaIndexOfValue(src)]) { numbers[cell].Top() } else { Range(src) })
                } else if (aggregateCells[cell]) {
                    let src = ArenaIndexOfValue(body.Operand(e, 0))
                    WriteAgg(cell, if (IsAggEmpty(aggState[src])) { ArenaAggFact.Unknown } else { aggState[src] })
                }
            } else if (result != ARENA_INVALID_ID) {
                let i = ArenaIndexOfValue(result)
                let bounds = if (cells[i]) { numbers[i].Top() }
                    else if (stringLengths[i]) { ArenaInterval(numbers[i].sign, numbers[i].Rank(0xFFFF_FFFFu64)) }
                    else { Evaluate(e, kind, numbers[i]) }
                // The same SSA definition may execute again on a loop.
                ForgetSymbolic(i)
                Write(i, bounds)
                // Unsigned `x % n` (with `n > 0`) and nonnegative signed `x % n` (with `n > 0`)
                // strictly satisfy `0 <= result < n`, feeding downstream bounds-check elision
                // such as `arr[hash % arr.size]`.
                let plainKind = PlainExprKind(kind)
                if (refine && plainKind == ExprKind.MOD && !cells[i] && body.FirstSuccessor(e) >= 2 &&
                    numbers[i].width > 1) {
                    let lhsOp = body.Operand(e, 0)
                    let rhsOp = body.Operand(e, 1)
                    let num = numbers[i]
                    if (Number(lhsOp).kind == num.kind && Number(rhsOp).kind == num.kind) {
                        let lhsRange = Range(lhsOp)
                        let rhsRange = Range(rhsOp)
                        let strictPositiveDivisor = if (num.sign == 0) { rhsRange.lo > 0 }
                            else { lhsRange.lo >= num.sign && rhsRange.lo > num.sign }
                        if (strictPositiveDivisor) {
                            let rhsIdx = SymbolicIndex(rhsOp, block, e)
                            if (rhsIdx != i && numbers[rhsIdx].width == num.width && numbers[rhsIdx].sign == num.sign) {
                                symbolicValues[i] = true
                                symbolicValues[rhsIdx] = true
                                let pair = SymbolicPair(i, rhsIdx)
                                let edge = if (i < rhsIdx) { ARENA_ORDER_LT } else { ARENA_ORDER_GT }
                                symbolic[pair] = (symbolic.get(pair) ?? ARENA_ORDER_UNKNOWN) & edge
                                let dir = DirectedPair(i, rhsIdx)
                                if ((symbolicGap.get(dir) ?? 0u64) < 1u64) { symbolicGap[dir] = 1u64 }
                            }
                        }
                    }
                }
                let agg = EvaluateAgg(e, kind)
                if (!IsAggEmpty(agg) || aggWritten[i]) { WriteAgg(i, agg) }
            }
            if (MayMutateHeap(e, kind)) { ForgetArrayListSymbolic() }
            let terminator = ArenaOpcodeIsTerminator(row.kind)
            if (let Some(action) <- visit) { action(e, kind, row) }
            else {
                let groups = body.OwnedGroups(e)
                for (j in 0..groups.len) { MergeLambda(body.IdAt(groups, j)) }
                if (terminator) { Edges(e, kind, block) }
            }
            // Nothing-valued non-null instructions cannot complete normally. An allocation of
            // a Nothing cell yields a reference and does complete, so use the declared kind.
            if (!terminator && result != ARENA_INVALID_ID &&
                declaredKinds[ArenaIndexOfValue(result)] == UInt8(TypeKindIndex(TypeKind.TYPE_NOTHING)) &&
                kind != ExprKind.CONSTANT) { break }
            e = body.ReadLink(e).next
        }
    }
}
