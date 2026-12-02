package cjcj::chir

import std.collection.*

internal interface SuccessorSlotAnalysis<Domain> where Domain <: AbstractDomain<Domain> {
    func JoinSuccessorSlotState(successorState: Domain, state: Domain, terminator: Expression,
        successorIndex: Int64): Bool
}

public class Engine<Domain> where Domain <: AbstractDomain<Domain> {
    private let functionValue: Function
    private let analysis: Analysis<Domain>

    public init(functionValue: Function, analysis: Analysis<Domain>) {
        this.functionValue = functionValue
        this.analysis = analysis
    }

    public func IterateToFixpoint(): Option<Results<Domain>> {
        let body = functionValue.GetBody() ?? return None
        if (DoesExceedBlockLimit(body) || functionValue.TestAttr(Attribute.SKIP_ANALYSIS)) { return None }
        let entry = functionValue.GetEntryBlock() ?? return None
        return FunctionWorklist<Domain>(analysis).Run(functionValue, body, entry)
    }

    private func DoesExceedBlockLimit(body: BlockGroup): Bool {
        if (let Some(limit) <- analysis.GetBlockLimit()) {
            let blocks = body.GetBlocksRef()
            if (blocks.size > Int64(limit)) { return true }
            var count = 0
            for (block in blocks) {
                count += block.GetExpressionsRef().size
                if (count > 1024) { return true }
            }
        }
        return false
    }
}

private class FunctionWorklist<Domain> where Domain <: AbstractDomain<Domain> {
    private let analysis: Analysis<Domain>
    private let slotAnalysis: Option<SuccessorSlotAnalysis<Domain>>
    private let entrySets = BlockEntryStates<Domain>()
    private let lambdas = ArrayList<Lambda>()
    private let lambdaEnv = HashMap<Int64, Domain>()

    init(analysis: Analysis<Domain>) {
        this.analysis = analysis
        slotAnalysis = analysis as SuccessorSlotAnalysis<Domain>
    }

    func Run(functionValue: Function, body: BlockGroup, entry: Block): Results<Domain> {
        let start = entrySets.AddGroup(body, analysis)
        analysis.InitializeFuncEntryState(entrySets.Get(entry))
        IterateSingleUnitToFixpoint(body, entry, start)

        var i = 0
        while (i < lambdas.size) {
            let lambda = lambdas[i]
            analysis.UpdateCurrentLambda(lambda)
            let env = lambdaEnv[lambda.nodeId]
            analysis.HandleVarStateCapturedByLambda(env, lambda)
            let lambdaBody = lambda.GetBody().getOrThrow()
            let lambdaEntry = lambda.GetEntryBlock().getOrThrow()
            let offset = entrySets.AddGroup(lambdaBody, analysis)
            entrySets.states[entrySets.Index(lambdaEntry)] = env
            analysis.InitializeLambdaEntryState(env)
            IterateSingleUnitToFixpoint(lambdaBody, lambdaEntry, offset)
            i++
        }
        analysis.SetToStable()
        return Results<Domain>(functionValue, analysis, entrySets, lambdas)
    }

    private func IterateSingleUnitToFixpoint(body: BlockGroup, entry: Block, offset: Int64): Unit {
        let blocks = body.GetBlocksRef()
        // A queued block occurs at most once, so a ring of B slots suffices even for loops.
        let queue = Array<Int64>(blocks.size, repeat: 0)
        let queued = Array<Bool>(blocks.size, repeat: false)
        var head = 0
        var tail = SeedWorklist(blocks, entry, offset, queue, queued)
        while (head < tail) {
            let idx = queue[head % queue.size]
            head++
            queued[idx] = false
            let block = blocks[idx]
            let incoming = entrySets.states[offset + idx].getOrThrow()
            if (block.TestAttr(Attribute.UNREACHABLE) || incoming.IsBottom()) { continue }
            let exprs = block.GetExpressionsRef()
            if (exprs.isEmpty()) { continue }
            let state = incoming.Clone()
            let last = exprs.size - 1
            let terminator = exprs[last].AsTerminator().getOrThrow()
            for (exprIdx in 0..last) {
                let expr = exprs[exprIdx]
                if (expr.GetExprKind() == ExprKind.LAMBDA) {
                    let lambda = (expr as Lambda).getOrThrow()
                    analysis.PreHandleLambdaExpression(state, lambda)
                    if (let Some(env) <- lambdaEnv.get(lambda.nodeId)) {
                        env.CopyFrom(state)
                    } else {
                        lambdaEnv[lambda.nodeId] = state.Clone()
                        lambdas.add(lambda)
                    }
                } else {
                    if (let Some(lambda) <- IsApplyToLambda(expr)) {
                        analysis.HandleVarStateCapturedByLambda(state, lambda)
                    }
                    analysis.PropagateExpressionEffect(state, expr)
                }
            }
            if (let Some(lambda) <- IsApplyToLambda(terminator)) {
                analysis.HandleVarStateCapturedByLambda(state, lambda)
            }
            var target = analysis.PropagateTerminatorEffect(state, terminator)
            if (analysis.CheckInQueueTimes(block, state)) { target = None }
            let count = if (target.isSome()) { 1 } else { terminator.GetNumOfSuccessor() }
            for (i in 0..count) {
                let succ = target ?? terminator.GetSuccessor(i)
                if (succ.TestAttr(Attribute.UNREACHABLE)) { continue }
                let slot = entrySets.Index(succ)
                let successorState = entrySets.states[slot].getOrThrow()
                let changed = if (let Some(edges) <- slotAnalysis && target.isNone()) {
                    edges.JoinSuccessorSlotState(successorState, state, terminator, i)
                } else {
                    analysis.JoinSuccessorState(successorState, state, terminator, succ)
                }
                if (changed) {
                    let local = slot - offset
                    if (!queued[local]) {
                        queue[tail % queue.size] = local
                        tail++
                        queued[local] = true
                    }
                }
            }
        }
    }

    private func SuccessorCount(block: Block): Int64 {
        let term = block.GetTerminator() ?? return 0
        return term.GetNumOfSuccessor()
    }

    // Reverse postorder, exploring the last successor first as in TopologicalSort.
    // On return the visited bits are exactly the initial queue membership.
    private func SeedWorklist(blocks: ArrayList<Block>, entry: Block, offset: Int64,
        queue: Array<Int64>, queued: Array<Bool>): Int64 {
        if (entry.TestAttr(Attribute.UNREACHABLE)) { return 0 }
        let stack = Array<Int64>(blocks.size, repeat: 0)
        let remaining = Array<Int64>(blocks.size, repeat: 0)
        var depth = 0
        var count = 0
        stack[0] = entrySets.Index(entry) - offset
        queued[stack[0]] = true
        remaining[0] = SuccessorCount(entry)
        while (depth >= 0) {
            let idx = stack[depth]
            if (remaining[depth] == 0) {
                queue[count] = idx
                count++
                depth--
            } else {
                remaining[depth]--
                let succ = blocks[idx].GetTerminator().getOrThrow().GetSuccessor(remaining[depth])
                if (succ.TestAttr(Attribute.UNREACHABLE)) { continue }
                let slot = entrySets.Index(succ) - offset
                if (!queued[slot]) {
                    queued[slot] = true
                    depth++
                    stack[depth] = slot
                    remaining[depth] = SuccessorCount(succ)
                }
            }
        }
        for (i in 0..(count / 2)) {
            let last = count - i - 1
            let tmp = queue[i]
            queue[i] = queue[last]
            queue[last] = tmp
        }
        return count
    }

}
