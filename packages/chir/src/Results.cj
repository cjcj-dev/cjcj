package cjcj::chir

import std.collection.*

// Blocks from a function and its discovered lambda bodies occupy disjoint contiguous ranges.
internal class BlockEntryStates<Domain> where Domain <: AbstractDomain<Domain> {
    private let index = HashMap<Int64, Int64>()
    var states: Array<Option<Domain>> = []

    func AddGroup(body: BlockGroup, analysis: Analysis<Domain>): Int64 {
        let blocks = body.GetBlocksRef()
        let offset = index.size
        let end = offset + blocks.size
        if (end > states.size) {
            let capacity = if (end > states.size * 2) { end } else { states.size * 2 }
            let next = Array<Option<Domain>>(capacity, repeat: None)
            states.copyTo(next, 0, 0, offset)
            states = next
        }
        for (i in 0..blocks.size) {
            index[blocks[i].nodeId] = offset + i
            states[offset + i] = analysis.Bottom()
        }
        return offset
    }

    func Index(block: Block): Int64 { return index[block.nodeId] }

    func Get(block: Block): Domain { return states[Index(block)].getOrThrow() }

    func Find(block: Block): Option<Domain> {
        let slot = index.get(block.nodeId) ?? return None
        return states[slot]
    }
}

public class Results<Domain> where Domain <: AbstractDomain<Domain> {
    public let functionValue: Function
    private let analysis: Analysis<Domain>
    private let entrySets: BlockEntryStates<Domain>
    private let lambdas: ArrayList<Lambda>

    internal init(functionValue: Function, analysis: Analysis<Domain>, entrySets: BlockEntryStates<Domain>,
        lambdas: ArrayList<Lambda>) {
        this.functionValue = functionValue
        this.analysis = analysis
        this.entrySets = entrySets
        this.lambdas = lambdas
    }

    public func GetEntryState(block: Block): Domain { return entrySets.Get(block) }

    public func VisitWith(
        actionBeforeVisitExpr: (Domain, Expression, Int64) -> Unit,
        actionAfterVisitExpr: (Domain, Expression, Int64) -> Unit,
        actionOnTerminator: (Domain, Expression, Option<Block>) -> Unit
    ): Unit {
        let body = functionValue.GetBody() ??
            throw IllegalStateException("Results VisitWith expected function body")
        for (block in body.GetBlocksRef()) {
            VisitBlockWith(actionBeforeVisitExpr, actionAfterVisitExpr, actionOnTerminator, block)
        }
        for (lambda in lambdas) {
            if (let Some(lambdaBody) <- lambda.GetBody()) {
                for (block in lambdaBody.GetBlocksRef()) {
                    VisitBlockWith(
                        actionBeforeVisitExpr, actionAfterVisitExpr, actionOnTerminator, block)
                }
            }
        }
    }

    private func VisitBlockNonTerminatorExpressionsWith(
        actionBeforeVisitExpr: (Domain, Expression, Int64) -> Unit,
        actionAfterVisitExpr: (Domain, Expression, Int64) -> Unit,
        block: Block,
        state: Domain
    ): Unit {
        let exprs = block.GetExpressionsRef()
        let last = exprs.size - 1
        var idx: Int64 = 0
        while (idx < last) {
            let expr = exprs[idx]
            actionBeforeVisitExpr(state, expr, idx)
            SimulatingProcessingSingleExpression(state, expr)

            if (let Some(initFunc) <- TryGetInstanceVarInitFromApply(expr)) {
                let inner = initFunc.GetBody().getOrThrow().GetBlocksRef()
                for (i in 0..inner.size) {
                    VisitBlockNonTerminatorExpressionsWith(actionBeforeVisitExpr, actionAfterVisitExpr, inner[i], state)
                }
            }

            actionAfterVisitExpr(state, expr, idx)
            idx++
        }
    }

    private func VisitBlockWith(
        actionBeforeVisitExpr: (Domain, Expression, Int64) -> Unit,
        actionAfterVisitExpr: (Domain, Expression, Int64) -> Unit,
        actionOnTerminator: (Domain, Expression, Option<Block>) -> Unit,
        block: Block
    ): Unit {
        let incoming = entrySets.Find(block) ?? return ()
        if (incoming.IsBottom()) { return }
        let state = incoming.Clone()
        VisitBlockNonTerminatorExpressionsWith(actionBeforeVisitExpr, actionAfterVisitExpr, block, state)
        let terminator = block.GetTerminator() ??
            throw IllegalStateException("Results VisitBlockWith expected terminator")
        if (let Some(lambda) <- IsApplyToLambda(terminator)) {
            analysis.HandleVarStateCapturedByLambda(state, lambda)
        }
        let targetSucc = analysis.PropagateTerminatorEffect(state, terminator)
        actionOnTerminator(state, terminator, targetSucc)
    }

    private func SimulatingProcessingSingleExpression(state: Domain, expr: Expression): Unit {
        if (expr.GetExprKind() == ExprKind.LAMBDA) {
            analysis.PreHandleLambdaExpression(state, (expr as Lambda).getOrThrow())
            return
        }
        if (let Some(lambda) <- IsApplyToLambda(expr)) {
            analysis.HandleVarStateCapturedByLambda(state, lambda)
        }
        analysis.PropagateExpressionEffect(state, expr)
    }
}
