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

func ArenaInlineIsLoopBlock(body: ChirFuncArena, start: BlockId): Bool {
    if (start == ARENA_INVALID_ID || Int64(start) >= Int64(body.BlockCount())) { return false }
    let seen = HashSet<BlockId>()
    let pending = ArrayList<BlockId>([start])
    var first = true
    var index = 0i64
    while (index < pending.size) {
        let block = pending[index]
        index++
        if (!first && block == start) { return true }
        if (!seen.add(block)) { continue }
        first = false
        let row = body.ReadBlock(block)
        for (i in 0..row.predLen) { pending.add(body.Predecessor(block, i)) }
    }
    false
}
