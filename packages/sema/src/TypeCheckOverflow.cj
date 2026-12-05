package cjcj::sema

import std.collection.*
import cjcj::ast.*
import cjcj::utils.TaskQueue

private func IsOverflowOp(op: TokenKind): Bool {
    return match (op) {
        case TokenKind.ADD => true
        case TokenKind.SUB => true
        case TokenKind.MUL => true
        case TokenKind.DIV => true
        case TokenKind.MOD => true
        case TokenKind.EXP => true
        case TokenKind.INCR => true
        case TokenKind.DECR => true
        case TokenKind.ADD_ASSIGN => true
        case TokenKind.SUB_ASSIGN => true
        case TokenKind.MUL_ASSIGN => true
        case TokenKind.DIV_ASSIGN => true
        case TokenKind.MOD_ASSIGN => true
        case TokenKind.EXP_ASSIGN => true
        case _ => false
    }
}

private func IsIntegerTy(ty: Option<Ty>): Bool {
    if (let Some(value) <- ty) {
        return value.kind != TypeKind.TYPE_INITIAL && value.IsInteger()
    }
    return false
}

private func IsNoOverflowStrategy(strategy: OverflowStrategy): Bool {
    return match (strategy) {
        case OverflowStrategy.NA => true
        case _ => false
    }
}

private func SetIncOrDecOverflowExpr(expr: IncOrDecExpr): Unit {
    if (!IsOverflowOp(expr.op)) {
        return
    }
    if (let None <- expr.expr) {
        return
    }
    let target = expr.expr.getOrThrow()
    if (!IsIntegerTy(target.GetTy())) {
        return
    }
    target.EnableAttr(Attribute.NUMERIC_OVERFLOW)
    target.overflowStrategy = expr.overflowStrategy
    expr.EnableAttr(Attribute.NUMERIC_OVERFLOW)
}

private func SetAssignOverflowExpr(expr: AssignExpr): Unit {
    if (!IsOverflowOp(expr.op)) {
        return
    }
    if (let Some(left) <- expr.leftValue) {
        if (IsIntegerTy(left.GetTy())) {
            expr.EnableAttr(Attribute.NUMERIC_OVERFLOW)
        }
    }
}

private func SetUnaryOverflowExpr(expr: UnaryExpr): Unit {
    if (!IsOverflowOp(expr.op)) {
        return
    }
    if (let Some(value) <- expr.expr) {
        if (IsIntegerTy(value.GetTy())) {
            expr.EnableAttr(Attribute.NUMERIC_OVERFLOW)
        }
    }
}

private func SetBinaryOverflowExpr(expr: BinaryExpr): Unit {
    if (!IsOverflowOp(expr.op)) {
        return
    }
    if (let Some(left) <- expr.leftExpr) {
        if (let Some(right) <- expr.rightExpr) {
            if (IsIntegerTy(left.GetTy()) && IsIntegerTy(right.GetTy())) {
                expr.EnableAttr(Attribute.NUMERIC_OVERFLOW)
            }
        }
    }
}

public func SetOverflowFlag(node: Node): Unit {
    match (node.astKind) {
        case ASTKind.INC_OR_DEC_EXPR =>
            if (let Some(expr) <- (node as IncOrDecExpr)) {
                SetIncOrDecOverflowExpr(expr)
            }
        case ASTKind.ASSIGN_EXPR =>
            if (let Some(expr) <- (node as AssignExpr)) {
                SetAssignOverflowExpr(expr)
            }
        case ASTKind.UNARY_EXPR =>
            if (IsIntegerTy(node.GetTy())) {
                if (let Some(expr) <- (node as UnaryExpr)) {
                    SetUnaryOverflowExpr(expr)
                }
            }
        case ASTKind.BINARY_EXPR =>
            if (IsIntegerTy(node.GetTy())) {
                if (let Some(expr) <- (node as BinaryExpr)) {
                    SetBinaryOverflowExpr(expr)
                }
            }
        case _ => ()
    }
}

public func SetOverflowStrategyForPkg(pkg: Package): Unit {
    WalkOverflowSubtree(pkg, OverflowStrategy.NA, OverflowStrategy.NA, false, true, GetNextWalkerID())
}

private func EffectiveOverflowStrategy(
    overflowStrategy: OverflowStrategy,
    optionStrategy: OverflowStrategy
): OverflowStrategy {
    if (IsNoOverflowStrategy(overflowStrategy)) {
        return optionStrategy
    }
    return overflowStrategy
}

private func applyExprOverflowStrategySelected(
    expr: Expr,
    selected: OverflowStrategy
): Unit {
    expr.overflowStrategy = selected
    if (let Some(desugared) <- expr.desugarExpr) {
        desugared.overflowStrategy = selected
    }
}

private class OverflowWalkState {
    var currentSelected: OverflowStrategy
    var curSetStrategy: Bool
    var walker: Option<Walker> = None

    init(selected: OverflowStrategy, setStrategy: Bool) {
        this.currentSelected = selected
        this.curSetStrategy = setStrategy
    }
}

private func WalkOverflowSubtree(
    root: Node,
    overflowStrategy: OverflowStrategy,
    optionStrategy: OverflowStrategy,
    setStrategy: Bool,
    setFlags: Bool,
    walkerID: UInt32
): Unit {
    let state = OverflowWalkState(EffectiveOverflowStrategy(overflowStrategy, optionStrategy), setStrategy)
    let walker = Walker(root, walkerID, visitPre: { curNode: Node =>
        match (curNode.astKind) {
            case ASTKind.FUNC_DECL =>
                if (state.curSetStrategy) {
                    if (let Some(funcDecl) <- (curNode as FuncDecl)) {
                        if (funcDecl.TestAttr(Attribute.NUMERIC_OVERFLOW)) {
                            let w = state.walker.getOrThrow()
                            if (setFlags) {
                                let savedSetStrategy = state.curSetStrategy
                                state.curSetStrategy = false
                                try {
                                    if (let Some(annos) <- funcDecl.GetAnnotationsOrNone()) {
                                        for (anno in annos) {
                                            let _ = w.WalkNode(anno)
                                        }
                                    }
                                    if (let Some(annoArr) <- funcDecl.annotationsArray) {
                                        let _ = w.WalkNode(annoArr)
                                    }
                                } finally {
                                    state.curSetStrategy = savedSetStrategy
                                }
                            }
                            if (let Some(funcBody) <- funcDecl.funcBody) {
                                let savedSelected = state.currentSelected
                                state.currentSelected = EffectiveOverflowStrategy(funcDecl.overflowStrategy, optionStrategy)
                                try {
                                    let _ = w.WalkNode(funcBody)
                                } finally {
                                    state.currentSelected = savedSelected
                                }
                            }
                            return VisitAction.SKIP_CHILDREN
                        }
                    }
                }
            case ASTKind.LAMBDA_EXPR =>
                if (state.curSetStrategy) {
                    if (let Some(lambdaExpr) <- (curNode as LambdaExpr)) {
                        if (lambdaExpr.TestAttr(Attribute.NUMERIC_OVERFLOW)) {
                            let w = state.walker.getOrThrow()
                            if (setFlags) {
                                if (let Some(desugar) <- lambdaExpr.desugarExpr) {
                                    let savedSetStrategy = state.curSetStrategy
                                    state.curSetStrategy = false
                                    try {
                                        let _ = w.WalkNode(desugar)
                                    } finally {
                                        state.curSetStrategy = savedSetStrategy
                                    }
                                }
                            }
                            if (let Some(funcBody) <- lambdaExpr.funcBody) {
                                let savedSelected = state.currentSelected
                                state.currentSelected = EffectiveOverflowStrategy(lambdaExpr.overflowStrategy, optionStrategy)
                                try {
                                    let _ = w.WalkNode(funcBody)
                                } finally {
                                    state.currentSelected = savedSelected
                                }
                            }
                            return VisitAction.SKIP_CHILDREN
                        }
                    }
                }
            case ASTKind.INC_OR_DEC_EXPR =>
                if (let Some(expr) <- (curNode as IncOrDecExpr)) {
                    if (state.curSetStrategy) {
                        applyExprOverflowStrategySelected(expr, state.currentSelected)
                    }
                    if (setFlags) {
                        SetIncOrDecOverflowExpr(expr)
                    }
                }
            case ASTKind.ASSIGN_EXPR =>
                if (let Some(expr) <- (curNode as AssignExpr)) {
                    if (state.curSetStrategy) {
                        applyExprOverflowStrategySelected(expr, state.currentSelected)
                    }
                    if (setFlags) {
                        SetAssignOverflowExpr(expr)
                    }
                }
            case ASTKind.UNARY_EXPR =>
                if (let Some(expr) <- (curNode as UnaryExpr)) {
                    if (state.curSetStrategy) {
                        applyExprOverflowStrategySelected(expr, state.currentSelected)
                    }
                    if (setFlags && IsIntegerTy(expr.GetTy())) {
                        SetUnaryOverflowExpr(expr)
                    }
                }
            case ASTKind.BINARY_EXPR =>
                if (let Some(expr) <- (curNode as BinaryExpr)) {
                    if (state.curSetStrategy) {
                        applyExprOverflowStrategySelected(expr, state.currentSelected)
                    }
                    if (setFlags && IsIntegerTy(expr.GetTy())) {
                        SetBinaryOverflowExpr(expr)
                    }
                }
            case ASTKind.TYPE_CONV_EXPR =>
                if (state.curSetStrategy) {
                    if (let Some(expr) <- (curNode as Expr)) {
                        applyExprOverflowStrategySelected(expr, state.currentSelected)
                    }
                }
            case _ => ()
        }
        VisitAction.WALK_CHILDREN
    })
    state.walker = Some(walker)
    let _ = walker.Walk()
}

internal func BuildDisjointPackagePartitions(pkg: Package, jobs: Int64): Option<ArrayList<Package>> {
    if (jobs <= 1) { return None }
    let byFile = HashMap<Int64, Int64>()
    let partitions = ArrayList<Package>()
    let getOrCreatePartition = { idx: Int64 =>
        while (partitions.size <= idx) {
            let part = Package()
            part.begin = pkg.begin
            part.end = pkg.end
            part.CloneAttrs(pkg)
            partitions.add(part)
        }
        partitions[idx]
    }
    let partitionIndexForFile = { file: File =>
        if (let Some(idx) <- byFile.get(file.objectId)) { return idx }
        let idx = byFile.size % jobs
        let _ = getOrCreatePartition(idx)
        byFile[file.objectId] = idx
        idx
    }
    let sharedRootPartition = HashMap<Int64, Int64>()
    for (file in pkg.files) {
        let idx = partitionIndexForFile(file)
        partitions[idx].files.add(file)
        for (decl in file.decls) {
            sharedRootPartition[decl.objectId] = idx
        }
    }
    for (decl in pkg.srcImportedNonGenericDecls) {
        let file = decl.curFile ?? return None
        let idx = partitionIndexForFile(file)
        partitions[idx].srcImportedNonGenericDecls.add(decl)
        sharedRootPartition[decl.objectId] = idx
    }
    // Instantiated clones all carry curFile = pkg.files[0] (PerformUpdateAttrDuringClone),
    // yet each clone owns a disjoint AST. Spread them evenly across all jobs partitions
    // instead of routing 100% of them to Partition 0.
    let seenInst = HashSet<Int64>()
    var nextInstIdx = byFile.size
    for (decl in pkg.genericInstantiatedDecls) {
        if (!seenInst.add(decl.objectId)) { continue }
        if (let Some(sharedIdx) <- sharedRootPartition.get(decl.objectId)) {
            partitions[sharedIdx].genericInstantiatedDecls.add(decl)
        } else {
            let idx = nextInstIdx % jobs
            getOrCreatePartition(idx).genericInstantiatedDecls.add(decl)
            nextInstIdx++
        }
    }
    if (partitions.size <= 1) { return None }
    return Some(partitions)
}

public func SetOverflowStrategyForNode(
    root: Node,
    overflowStrategy: OverflowStrategy,
    optionStrategy: OverflowStrategy
): Unit {
    WalkOverflowSubtree(root, overflowStrategy, optionStrategy, true, false, GetNextWalkerID())
}

public func SetIntegerOverflowStrategy(pkgs: ArrayList<Package>, optionStrategy: OverflowStrategy): Unit {
    if (IsNoOverflowStrategy(optionStrategy)) {
        return
    }
    for (pkg in pkgs) {
        SetOverflowStrategyForNode(pkg, OverflowStrategy.NA, optionStrategy)
    }
}

public func SetOverflowStrategyAfterTypeCheck(pkgs: ArrayList<Package>): Unit {
    for (pkg in pkgs) {
        SetOverflowStrategyForPkg(pkg)
    }
}

public func SetOverflowStrategyForPackages(
    pkgs: ArrayList<Package>,
    optionStrategy: OverflowStrategy,
    jobs!: Int64 = 1
): Unit {
    for (pkg in pkgs) {
        SetPackageOverflow(pkg, optionStrategy, jobs, !IsNoOverflowStrategy(optionStrategy), true)
    }
}

public func SetInitOverflowStrategyForPackage(pkg: Package, optionStrategy: OverflowStrategy, jobs: Int64): Unit {
    SetPackageOverflow(pkg, optionStrategy, jobs, true, false)
}

private func SetPackageOverflow(pkg: Package, optionStrategy: OverflowStrategy, jobs: Int64,
    setStrategy: Bool, setFlags: Bool): Unit {
    if (jobs > 1) {
        if (let Some(partitions) <- BuildDisjointPackagePartitions(pkg, jobs)) {
            let width = if (partitions.size < jobs) { partitions.size } else { jobs }
            let queue = TaskQueue(width)
            for (part in partitions) {
                let targetPart = part
                var weight = part.genericInstantiatedDecls.size + part.srcImportedNonGenericDecls.size
                for (file in part.files) { weight += file.decls.size }
                let _ = queue.AddTask<Unit>({ =>
                    WalkOverflowSubtree(targetPart, OverflowStrategy.NA, optionStrategy, setStrategy, setFlags,
                        GetNextWalkerID())
                }, priority: UInt64(weight))
            }
            queue.RunAndWaitForAllTasksCompleted()
            return
        }
    }
    WalkOverflowSubtree(pkg, OverflowStrategy.NA, optionStrategy, setStrategy, setFlags, GetNextWalkerID())
}
