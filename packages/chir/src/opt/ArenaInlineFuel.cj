package cjcj::chir.opt

import cjcj::chir.*
import cjcj::option.OptimizationLevel
import std.collection.*

// The reason is deliberately closed so diagnostic consumers do not have to
// parse prose emitted by the optimizer.
public enum ArenaInlineFallbackReason {
    | FUEL_EXHAUSTED | TOO_LARGE | CYCLE
}

extend ArenaInlineFallbackReason <: Equatable<ArenaInlineFallbackReason> {
    public operator func ==(right: ArenaInlineFallbackReason): Bool {
        ArenaInlineFallbackReasonIndex(this) == ArenaInlineFallbackReasonIndex(right)
    }

    public operator func !=(right: ArenaInlineFallbackReason): Bool { !(this == right) }
}

public struct ArenaInlineFallback {
    public let functionName: String
    public let callerName: String
    public let caller: FuncId
    public let callee: FuncId
    public let site: ExprId
    public let pass: String
    public let stage: String
    public let reason: ArenaInlineFallbackReason

    public init(functionName: String, callerName: String, caller: FuncId, callee: FuncId,
        site: ExprId, pass: String, stage: String, reason: ArenaInlineFallbackReason) {
        this.functionName = functionName
        this.callerName = callerName
        this.caller = caller
        this.callee = callee
        this.site = site
        this.pass = pass
        this.stage = stage
        this.reason = reason
    }

    public func ReasonName(): String {
        match (reason) {
            case ArenaInlineFallbackReason.FUEL_EXHAUSTED => "fuel exhausted"
            case ArenaInlineFallbackReason.TOO_LARGE => "too large"
            case ArenaInlineFallbackReason.CYCLE => "cycle"
        }
    }
}

// A per-caller controller makes the budget independent of worker scheduling.
// The inliner stores diagnostics by caller and sorts them before exposing them.
public class ArenaInlineFuelController {
    public let budget: Int64
    public var spent: Int64 = 0
    private let costs = HashMap<FuncId, Int64>()

    public init(budget: Int64) {
        this.budget = max(0i64, budget)
    }

    public func Remaining(): Int64 { max(0i64, budget - spent) }

    public func Cost(body: ChirFuncArena): Int64 {
        let functionId = body.FunctionId()
        if (let Some(cost) <- costs.get(functionId)) { return cost }
        var size = 0i64
        for (expr in 0..body.ExprCount()) {
            if (!body.IsDeleted(expr) && ArenaKind(body, expr) != ExprKind.DEBUGEXPR) { size++ }
        }
        let cost = max(1i64, size)
        costs[functionId] = cost
        cost
    }

    public func Invalidate(id: FuncId): Unit { costs.remove(id) }

    public func CanAfford(cost: Int64): Bool { cost <= Remaining() }

    public func Spend(cost: Int64): Unit {
        ArenaRequire(cost >= 0, "negative inline fuel cost")
        spent += cost
        ArenaRequire(spent <= budget, "inline fuel budget exceeded")
    }
}

public func ArenaInlineFuelFor(level: OptimizationLevel): Int64 {
    match (level) {
        case OptimizationLevel.O0 => 32
        case OptimizationLevel.O1 => 96
        case OptimizationLevel.O2 => 4096
        case OptimizationLevel.O3 => 8192
        case OptimizationLevel.Os => 128
        case OptimizationLevel.Oz => 64
    }
}

func ArenaInlineFallbackReasonIndex(reason: ArenaInlineFallbackReason): Int64 {
    match (reason) {
        case ArenaInlineFallbackReason.FUEL_EXHAUSTED => 0
        case ArenaInlineFallbackReason.TOO_LARGE => 1
        case ArenaInlineFallbackReason.CYCLE => 2
    }
}

func ArenaInlineFunctionName(types: ChirTypeReader, id: FuncId): String {
    let row = types.ReadFunction(id)
    if (row.name != ARENA_INVALID_ID) { return types.ReadString(row.name) }
    "function#" + id.toString()
}

// A site is in a loop exactly when its block can reach itself through
// predecessors. Compute all such blocks once per candidate batch, before
// inlining changes the CFG. Iterative Tarjan also handles disconnected groups.
func ArenaInlineLoopBlocks(body: ChirFuncArena): Array<Bool> {
    let count = Int64(body.BlockCount())
    let loops = Array<Bool>(count, repeat: false)
    let index = Array<Int64>(count, repeat: -1)
    let low = Array<Int64>(count, repeat: -1)
    let active = ArrayList<BlockId>()
    let dfs = ArrayList<ArenaBlockWorkItem>()
    var serial = 0i64
    for (root in 0..count) {
        if (index[root] != -1) { continue }
        dfs.add(ArenaBlockWorkItem(UInt32(root), 0))
        while (!dfs.isEmpty()) {
            let top = dfs.size - 1
            var frame = dfs[top]
            let i = Int64(frame.block)
            if (index[i] == -1) {
                index[i] = serial
                low[i] = serial
                serial++
                active.add(frame.block)
            }
            if (frame.operand < body.ReadBlock(frame.block).predLen) {
                let pred = body.Predecessor(frame.block, frame.operand)
                frame.operand++
                dfs[top] = frame
                let j = Int64(pred)
                if (i == j) { loops[i] = true }
                if (index[j] == -1) { dfs.add(ArenaBlockWorkItem(pred, 0)) }
                else if (low[j] != -1) { low[i] = min(low[i], index[j]) }
                continue
            }
            dfs.remove(at: top)
            if (top > 0) {
                let parent = Int64(dfs[top - 1].block)
                low[parent] = min(low[parent], low[i])
            }
            if (low[i] != index[i]) { continue }
            let cycle = loops[i] || active[active.size - 1] != frame.block
            while (true) {
                let member = active.remove(at: active.size - 1)
                loops[Int64(member)] = cycle
                low[Int64(member)] = -1 // Assigned to a completed component.
                if (member == frame.block) { break }
            }
        }
    }
    loops
}
