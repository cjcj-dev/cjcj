package cjcj::sema.LegalityOfUsage

import std.collection.*
import cjcj::ast.*

class InitFlowState {
    public let reachable: Bool
    public let definite: Array<Bool>
    public let possible: HashSet<Decl>
    public let writes: HashSet<Decl>

    func IsDefinite(index: Int64): Bool {
        return index >= 0 && index < definite.size && definite[index]
    }

    public init(reachable: Bool, definite!: Array<Bool> = [],
        possible!: HashSet<Decl> = HashSet<Decl>(0), writes!: HashSet<Decl> = HashSet<Decl>(0)) {
        this.reachable = reachable
        this.definite = definite
        this.possible = possible
        this.writes = writes
    }
}

// Indices are append-only within one function. An older snapshot has no
// initialization fact for declarations first tracked on a later path.
class FlowDecls {
    let decls = ArrayList<Decl>()
    let indices = HashMap<Decl, Int64>()

    func add(decl: Decl): Unit {
        if (indices.contains(decl)) { return }
        indices[decl] = decls.size
        decls.add(decl)
    }
}

class InitFlowExit {
    public let node: Expr
    public let state: InitFlowState
    public let exceptional: Bool
    public var exceptions: Bool = true
    public var errors: Bool = true

    public init(node: Expr, state: InitFlowState, exceptional: Bool) {
        this.node = node
        this.state = state
        this.exceptional = exceptional
    }
}

class InitConditionFlow {
    public let onTrue: InitFlowState
    public let onFalse: InitFlowState
    public let valid: Bool

    public init(onTrue: InitFlowState, onFalse: InitFlowState, valid: Bool) {
        this.onTrue = onTrue
        this.onFalse = onFalse
        this.valid = valid
    }
}

func CopyFlowSet(dst: HashSet<Decl>, src: HashSet<Decl>): Unit {
    dst.clear()
    for (decl in src) { dst.add(decl) }
}

private func VisitInitReferences(node: Node, localVisits: Bool, visit: (Decl) -> Unit): Unit {
    Walker(node, localVisits: localVisits, visitPre: { current: Node =>
        if (let Some(expr) <- (current as Expr) && expr.IsReferenceExpr() && let Some(target) <- expr.GetTarget()) {
            visit(target)
        }
        VisitAction.WALK_CHILDREN
    }).Walk()
}

extend InitializationChecker {
    // Reference resolution is finished. Gather targets concurrently, but read INITIALIZED
    // at each flow point in the original traversal, including visits to other files' bases.
    func PrepareReferenceTargets(pkg: Package, jobs: Int64): Unit {
        RunLegalityChecks<(Node, ArrayList<Decl>), File>(pkg.files, jobs, { file, out =>
            Walker(file, localVisits: true, visitPre: { node =>
                if (node is FuncBody) {
                    let targets = ArrayList<Decl>(0)
                    VisitInitReferences(node, true, { target => targets.add(target) })
                    out.add((node, targets))
                    return VisitAction.SKIP_CHILDREN
                }
                VisitAction.WALK_CHILDREN
            }).Walk()
        }, { entry => referenceTargets[entry[0]] = entry[1] })
    }

    func GetUnInitsInExpr(node: Node, add: (Decl) -> Unit): Unit {
        if (let Some(targets) <- referenceTargets.get(node)) {
            for (target in targets) {
                if (!target.TestAttr(Attribute.INITIALIZED)) { add(target) }
            }
        } else {
            VisitInitReferences(node, false, { target =>
                if (!target.TestAttr(Attribute.INITIALIZED)) { add(target) }
            })
        }
    }

    func TrackFlowDecls(node: Node): Unit {
        GetUnInitsInExpr(node, { decl => flowDecls.add(decl) })
    }

    func SaveFlow(): InitFlowState {
        let decls = flowDecls.decls
        let definite = Array<Bool>(decls.size, { i => decls[i].TestAttr(Attribute.INITIALIZED) })
        assignmentsShared = true
        return InitFlowState(flowReachable, definite: definite, possible: possibleReassignments, writes: flowWrites)
    }

    func RestoreFlow(state: InitFlowState): Unit {
        flowReachable = state.reachable
        for (i in 0..flowDecls.decls.size) {
            let decl = flowDecls.decls[i]
            let initialized = state.IsDefinite(i)
            if (initialized == decl.TestAttr(Attribute.INITIALIZED)) { continue }
            if (initialized) {
                decl.EnableAttr(Attribute.INITIALIZED)
            } else {
                decl.DisableAttr(Attribute.INITIALIZED)
            }
        }
        possibleReassignments = state.possible
        flowWrites = state.writes
        assignmentsShared = true
    }

    func MergeFlow(left: InitFlowState, right: InitFlowState): InitFlowState {
        if (!left.reachable) { return right }
        if (!right.reachable || refEq(left, right)) { return left }
        let definite = Array<Bool>(min(left.definite.size, right.definite.size),
            { i => left.definite[i] && right.definite[i] })
        return InitFlowState(true, definite: definite, possible: UnionAssignments(left.possible, right.possible),
            writes: UnionAssignments(left.writes, right.writes))
    }

    // Snapshots share assignment sets until UpdateInitializationStatus writes to them.
    private func UnionAssignments(left: HashSet<Decl>, right: HashSet<Decl>): HashSet<Decl> {
        if (refEq(left, right) || right.isEmpty()) { return left }
        if (left.isEmpty()) { return right }
        let result = left.clone()
        for (decl in right) { result.add(decl) }
        return result
    }

    func RecordFlowExit(expr: Expr, exceptional!: Bool = false, terminates!: Bool = true): Unit {
        if (flowReachable && (!exceptional || flowTryDepth > 0)) {
            flowExits.add(InitFlowExit(expr, SaveFlow(), exceptional))
        }
        if (terminates) { flowReachable = false }
    }

    func TakeFlowExits(start: Int64): ArrayList<InitFlowExit> {
        let result = ArrayList<InitFlowExit>()
        while (flowExits.size > start) {
            result.add(flowExits[start])
            flowExits.remove(at: start)
        }
        return result
    }

    func UpdateInitializationStatus(decl: Decl): Unit {
        // A transfer in a conditional operand (for example `value ?? return`)
        // does not terminate the other path. The current flow, rather than a
        // scope-wide record of an earlier transfer, owns this assignment.
        if (!flowReachable) { return }
        decl.EnableAttr(Attribute.INITIALIZED)
        if (assignmentsShared) {
            possibleReassignments = possibleReassignments.clone()
            flowWrites = flowWrites.clone()
            assignmentsShared = false
        }
        possibleReassignments.add(decl)
        flowWrites.add(decl)
    }
}
