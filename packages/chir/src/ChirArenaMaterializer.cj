package cjcj::chir

import cjcj::utils.ProfileRecorder
import std.collection.*
import std.env.getVariable

enum ArenaLocalEditKind { | Replace | Remove | GoTo | CalleeType }

struct ArenaLocalEdit {
    let kind: ArenaLocalEditKind
    let first: UInt32
    let second: UInt32

    init(kind: ArenaLocalEditKind, first: UInt32, second!: UInt32 = ARENA_INVALID_ID) {
        this.kind = kind
        this.first = first
        this.second = second
    }
}

// The optimizer keeps only arena IDs. The journal preserves the order of edits
// that affect shared reverse uses and predecessor lists at the legacy boundary.
class ArenaLocalEdits {
    let arena: ChirFuncArena
    private let edits: Option<ArrayList<ArenaLocalEdit>>

    init(arena: ChirFuncArena) {
        this.arena = arena
        edits = arena.localEditJournal
    }

    func Replace(from: ValId, to: ValId): Unit {
        arena.ReplaceUses(from, to)
        edits?.add(ArenaLocalEdit(ArenaLocalEditKind.Replace, from, second: to))
    }

    func UpdateStaticReceiver(from: ValId, callee: ValId): Unit {
        if (ArenaValueTag(callee) != ARENA_FUNCTION ||
            !ArenaHasAttr(arena.ValueAttributes(callee), Attribute.STATIC)) { return }
        let types = arena.Types()
        let owner = types.ReadFunction(arena.ReadValue(callee).meta).owner
        if (owner == ARENA_INVALID_ID) { return }
        let ty = types.ReadDefinition(owner).typeId
        ArenaRequire(ty != ARENA_INVALID_ID, "static member function is missing its receiver type")
        for (i in 0..Int64(arena.ReadValue(from).userLen)) {
            let user = arena.User(from, UInt32(i))
            let kind = ArenaKind(arena, user)
            if (kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY) {
                arena.SetApplyThisType(user, ty)
                edits?.add(ArenaLocalEdit(ArenaLocalEditKind.CalleeType, user, second: callee))
            }
        }
    }

    func Remove(expr: ExprId): Unit {
        arena.RemoveExpr(expr)
        edits?.add(ArenaLocalEdit(ArenaLocalEditKind.Remove, expr))
    }

    func RemoveTry(expr: ExprId, preserveLocation: Bool): Unit {
        let block = arena.ReadLink(expr).parent
        let target = arena.Operand(expr, arena.FirstSuccessor(expr))
        let loc = if (preserveLocation) { arena.ReadExpr(expr).packedLoc } else { 0u64 }
        Remove(expr)
        let jump = arena.AppendExpr(block, ExprKind.GOTO, [target], loc: loc)
        edits?.add(ArenaLocalEdit(ArenaLocalEditKind.GoTo, jump))
    }
}

func ArenaIndexOfValue(id: ValId): Int64 { Int64(ArenaValueIndex(id)) }

func ArenaKind(arena: ChirFuncArena, expr: ExprId): ExprKind { ArenaExprKind(arena.ReadExpr(expr).kind) }

func ArenaHasAttr(bits: (UInt64, UInt64), attr: Attribute): Bool {
    let index = AttributeIndex(attr)
    let word = if (index < 64) { bits[0] } else { bits[1] }
    return (word & (1u64 << UInt64(index % 64))) != 0
}

func ArenaBlockAt(arena: ChirFuncArena, group: GroupSlot, index: UInt32): BlockId {
    arena.IdAt(ArenaSpan(start: group.blockStart, len: group.blockLen), index)
}

// Slice 4A edits operands, deletes instructions, and replaces exceptional
// terminators with GoTo. Reuse surviving legacy nodes, including their opaque
// metadata and group and declaration identities, and create only the new jumps.
public class ChirArenaMaterializer {
    private let owner: Function
    private let values: Array<Value>
    private let expressions: Array<Expression>
    private let arena: ChirFuncArena
    private let edits = ArrayList<ArenaLocalEdit>()

    public init(fn: Function, types: ChirTypeArena) {
        owner = fn
        let (arena, originalValues, originalExpressions) = ChirArenaImporter.ImportForMaterialization(fn, types)
        values = originalValues
        expressions = originalExpressions
        this.arena = arena
        arena.localEditJournal = Some(edits)
    }

    public func RunRedundantLoadElimination(): Int64 {
        ArenaRedundantLoadElimination.Run(ArenaLocalEdits(arena))
    }

    public func RunRedundantGetOrThrowElimination(): Int64 {
        ArenaRedundantGetOrThrowElimination.Run(ArenaLocalEdits(arena))
    }

    public func RunUselessAllocateElimination(): Int64 {
        ArenaUselessAllocateElimination.Run(ArenaLocalEdits(arena))
    }

    public func Materialize(builder: CHIRBuilder): Unit {
        ChirArenaVerifier.Verify(arena)
        ApplyVerifiedEdits(builder)
    }

    private func ApplyVerifiedEdits(builder: CHIRBuilder, orderGlobalUsers!: Bool = false): Unit {
        // Each boundary instance belongs to the imported body for its entire
        // lifetime. Materialization consumes the edit journal.
        let globalUsers: Option<ArrayList<(Value, Expression)>> =
            if (orderGlobalUsers) { Some(ArrayList<(Value, Expression)>()) } else { None }
        for (edit in edits) {
            match (edit.kind) {
                case ArenaLocalEditKind.Replace =>
                    let from = values[ArenaIndexOfValue(edit.first)]
                    let to = values[ArenaIndexOfValue(edit.second)]
                    if (let Some(users) <- globalUsers && to.IsGlobal()) {
                        for (user in from.GetUsers()) {
                            users.add((to, user))
                        }
                    }
                    from.ReplaceWith(to, owner.GetBody())
                case ArenaLocalEditKind.Remove => expressions[Int64(edit.first)].RemoveSelfFromBlock()
                case ArenaLocalEditKind.GoTo =>
                    let block = arena.ReadBlock(arena.ReadLink(edit.first).parent)
                    let parent = (values[ArenaIndexOfValue(block.value)] as Block).getOrThrow()
                    let target = (values[ArenaIndexOfValue(arena.Operand(edit.first, 0))] as Block).getOrThrow()
                    let jump = builder.CreateGoTo(target, parent)
                    jump.SetDebugLocation(arena.DecodeLocation(arena.ReadExpr(edit.first).packedLoc))
                    parent.AppendExpression(jump)
                case ArenaLocalEditKind.CalleeType =>
                    let callee = values[ArenaIndexOfValue(edit.second)].AsFunction().getOrThrow()
                    let ty = callee.GetParentCustomTypeOrExtendedType().getOrThrow()
                    match (expressions[Int64(edit.first)]) {
                        case apply: Apply => apply.SetThisType(ty)
                        case apply: TryApply => apply.SetThisType(ty)
                        case _ => throw IllegalStateException("expected an apply at materialization")
                    }
            }
        }
        // Parallel legacy load elimination moves every occurrence of each affected user.
        if (let Some(users) <- globalUsers) {
            for ((value, user) in users) {
                value.MoveUserToTail(user)
            }
        }
        edits.clear()
    }

    // Reaching-definitions and getOrThrow replay descend into instance-variable
    // initializer functions. Those callers use the legacy path, in package order.
    public static func RunOnPackage(pkg: Package, builder: CHIRBuilder, threadNum: Int64,
        loads!: Bool = false, getOrThrow!: Bool = false, allocates!: Bool = false): Unit {
        if (allocates && (loads || getOrThrow)) {
            RunOnPackage(pkg, builder, threadNum, loads: loads, getOrThrow: getOrThrow)
            RunOnPackage(pkg, builder, threadNum, allocates: true)
            return
        }
        let stages = ArrayList<(String, (ChirArenaMaterializer) -> Int64, (Function) -> Unit)>()
        if (loads) {
            let legacy = RedundantLoadElimination()
            stages.add(("RedundantLoadElimination", { body => body.RunRedundantLoadElimination() },
                { fn =>
                    if (threadNum > 1) {
                        // Use the package pass's global-user replay for this serial fallback.
                        let fallback = Package(pkg.GetName())
                        fallback.AddGlobalFunc(fn)
                        let _ = legacy.RunOnPackage(fallback, threadNum: threadNum)
                    } else {
                        let _ = legacy.RunOnFunction(fn)
                    }
                }))
        }
        if (getOrThrow) {
            let legacy = RedundantGetOrThrowElimination(builder)
            stages.add(("RedundantGetOrThrowElimination", { body => body.RunRedundantGetOrThrowElimination() },
                { fn => let _ = legacy.RunOnFunc(fn) }))
        }
        if (allocates) {
            stages.add(("UselessAllocateElimination", { body => body.RunUselessAllocateElimination() }, { _ => () }))
        }
        if (stages.isEmpty()) { return }
        let funcs = pkg.GetGlobalFuncsWithBody()
        let independent = if (allocates) { funcs } else { RedundantLoadElimination().GetParallelFunctions(funcs) }
        let types = ChirTypeArena()
        let batchSize = max(1, threadNum) * 4
        let changed = Array<Int64>(stages.size, repeat: 0)
        var next = 0
        var independentIndex = 0
        var optimized = 0
        while (next < funcs.size) {
            let end = min(funcs.size, next + batchSize)
            let ready = ArrayList<Function>()
            let bodies = HashMap<Int64, ChirArenaMaterializer>()
            try (timer = ProfileRecorder("CHIR Opt", "ArenaImport")) {
                for (i in next..end) {
                    let fn = funcs[i]
                    if (independentIndex == independent.size || !refEq(fn, independent[independentIndex])) {
                        continue
                    }
                    independentIndex++
                    if (!allocates && fn.TestAttr(Attribute.SKIP_ANALYSIS)) { continue }
                    try {
                        bodies[fn.nodeId] = ChirArenaMaterializer(fn, types)
                    } catch (e: IllegalArgumentException) {
                        throw IllegalArgumentException("cannot import arena body for ${fn.GetIdentifier()}: ${e.message}")
                    }
                    ready.add(fn)
                }
            }
            for (i in 0..stages.size) {
                let (name, run, _) = stages[i]
                try (timer = ProfileRecorder("CHIR Opt", name)) {
                    for (count in RunFunctionLocalPass(ready, threadNum, { fn =>
                        let body = bodies[fn.nodeId]
                        let count = run(body)
                        try {
                            ChirArenaVerifier.Verify(body.arena)
                        } catch (e: IllegalArgumentException) {
                            throw IllegalArgumentException("invalid arena body for ${fn.GetIdentifier()} after ${name}: ${e.message}")
                        }
                        count
                    }, passName: name)) {
                        changed[i] += count
                    }
                }
            }
            try (timer = ProfileRecorder("CHIR Opt", "ArenaMaterialize")) {
                // Both paths replay shared users in package order.
                for (i in next..end) {
                    let fn = funcs[i]
                    if (let Some(body) <- bodies.get(fn.nodeId)) {
                        body.ApplyVerifiedEdits(builder, orderGlobalUsers: loads && threadNum > 1)
                    } else if (!fn.TestAttr(Attribute.SKIP_ANALYSIS)) {
                        for ((_, _, legacy) in stages) {
                            legacy(fn)
                        }
                    }
                }
            }
            optimized += ready.size
            next = end
        }
        let trace = getVariable("CJCJ_CHIR_ARENA_OPT_TRACE") == Some("1")
        if (trace) {
            for (i in 0..stages.size) {
                let (name, _, _) = stages[i]
                eprintln("CJCJ_CHIR_ARENA_OPT package=${pkg.GetName()} pass=${name} optimized=${optimized} changed=${changed[i]} defined=${funcs.size}")
            }
        }
    }
}
