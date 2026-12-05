package cjcj::sema.GenericInstantiation

import std.collection.ArrayList
import cjcj::ast.*
import cjcj::sema.{BuildDisjointPackagePartitions, CompilerInstance}
import cjcj::utils.{ProfileRecorder, TaskQueue, TaskResult}

// Mirrors ASTTypeValidator's exact node checks while collecting NEED_AUTO_BOX
// nodes in a single pass with zero per-desugarExpr Walker allocations.
private func isValidatorIgnoredTargetNode(node: Node): Bool {
    if (IsTypeNode(node)) { return true }
    return match (node.astKind) {
        case ASTKind.MACRO_EXPAND_DECL | ASTKind.MACRO_EXPAND_EXPR | ASTKind.MACRO_EXPAND_PARAM => true
        case _ => false
    }
}

private func isValidatorIgnoreKind(kind: ASTKind): Bool {
    return match (kind) {
        case ASTKind.GENERIC_PARAM_DECL | ASTKind.GENERIC_CONSTRAINT |
            ASTKind.PRIMARY_CTOR_DECL | ASTKind.TYPE_ALIAS_DECL |
            ASTKind.BUILTIN_DECL | ASTKind.MODIFIER | ASTKind.ANNOTATION |
            ASTKind.PACKAGE_SPEC | ASTKind.IMPORT_SPEC | ASTKind.FEATURES_DIRECTIVE |
            ASTKind.WILDCARD_PATTERN | ASTKind.GENERIC |
            ASTKind.MACRO_EXPAND_DECL | ASTKind.MACRO_EXPAND_EXPR |
            ASTKind.MACRO_EXPAND_PARAM => true
        case _ => false
    }
}

private func isValidatorNoneTyKind(kind: ASTKind): Bool {
    return match (kind) {
        case ASTKind.PACKAGE | ASTKind.FILE | ASTKind.PRIMARY_CTOR_DECL |
            ASTKind.MACRO_DECL | ASTKind.MAIN_DECL |
            ASTKind.CLASS_BODY | ASTKind.INTERFACE_BODY |
            ASTKind.STRUCT_BODY | ASTKind.DUMMY_BODY |
            ASTKind.RETURN_EXPR | ASTKind.LET_PATTERN_DESTRUCTOR |
            ASTKind.FUNC_PARAM_LIST => true
        case _ => false
    }
}

private func hasUnresolvedValidatorTypeVars(ty: Option<Ty>): Bool {
    if (let Some(value) <- ty) {
        return value.HasIdealTy() || value.HasQuestTy()
    }
    return true
}

private func isValidatorNodeValid(node: Node): Bool {
    if (let Some(target) <- node.GetTarget()) {
        if (!isValidatorIgnoredTargetNode(node) && !isValidatorIgnoreKind(target.astKind) &&
            !Ty.IsTyCorrect(target.GetTy())) {
            return false
        }
    }
    if (!Ty.IsTyCorrect(node.GetTy()) || hasUnresolvedValidatorTypeVars(node.GetTy())) {
        return false
    }
    if (let Some(body) <- (node as FuncBody)) {
        var parent: Option<Decl> = None
        if (let Some(classLike) <- body.parentClassLike) {
            parent = classLike
        } else if (let Some(structDecl) <- body.parentStruct) {
            parent = structDecl
        } else if (let Some(enumDecl) <- body.parentEnum) {
            parent = enumDecl
        }
        if (let Some(parentDecl) <- parent) {
            if (!Ty.IsTyCorrect(parentDecl.GetTy())) {
                return false
            }
        }
    }
    return true
}

internal func ValidateAndCollectBoxNodes(pkg: Package): (Bool, ArrayList<Node>) {
    let marked = ArrayList<Node>()
    let failed = [false]
    let pruneDepth = [0]
    // Bit 0: run isValidatorNodeValid in post; Bit 1: reset pruneDepth to 0 in post.
    let checkStack = ArrayList<UInt8>()
    let walkerID = GetNextWalkerID()
    let walkerBox = Box<Option<Walker>>(None)
    let walker = Walker(pkg, walkerID, visitPre: { node: Node =>
        if (node.TestAttr(Attribute.NEED_AUTO_BOX)) { marked.add(node) }
        if (failed[0]) { return VisitAction.WALK_CHILDREN }
        if (pruneDepth[0] > 0) {
            pruneDepth[0]++
            return VisitAction.WALK_CHILDREN
        }
        var skipChildren = false
        var needCheck = true
        if (node.TestAttr(Attribute.GENERIC) || isValidatorIgnoreKind(node.astKind) ||
            (node.astKind != ASTKind.PACKAGE && node.TestAttr(Attribute.INCRE_COMPILE)) ||
            node.TestAttr(Attribute.FROM_COMMON_PART) ||
            (node.TestAttr(Attribute.COMMON) && node.TestAttr(Attribute.IMPORTED)) ||
            (node.astKind == ASTKind.FUNC_ARG && node.TestAttr(Attribute.HAS_INITIAL))) {
            skipChildren = true
        } else if (isValidatorNoneTyKind(node.astKind)) {
            needCheck = false
        } else if (IsTypeNode(node)) {
            if ((let Some(ty) <- node.GetTy()) && ty.IsGeneric()) {
                skipChildren = true
            }
        } else if ((let Some(target) <- node.GetTarget()) && target.astKind == ASTKind.PACKAGE_DECL) {
            skipChildren = true
        }
        if ((let Some(expr) <- (node as Expr)) && (let Some(desugar) <- expr.desugarExpr)) {
            let _ = walkerBox.value.getOrThrow().WalkNode(desugar)
            if (failed[0]) { return VisitAction.WALK_CHILDREN }
            skipChildren = true
        }
        if (skipChildren) {
            needCheck = false
        }
        let pruneThisSubtree = skipChildren || IsTypeNode(node)
        let state: UInt8 = (if (needCheck) { 1u8 } else { 0u8 }) | (if (pruneThisSubtree) { 2u8 } else { 0u8 })
        checkStack.add(state)
        if (pruneThisSubtree) { pruneDepth[0] = 1 }
        VisitAction.WALK_CHILDREN
    }, visitPost: { node: Node =>
        if (failed[0]) { return VisitAction.WALK_CHILDREN }
        if (pruneDepth[0] > 1) {
            pruneDepth[0]--
            return VisitAction.WALK_CHILDREN
        }
        let state = checkStack[checkStack.size - 1]
        checkStack.remove(at: checkStack.size - 1)
        if (state >= 2u8) { pruneDepth[0] = 0 }
        if ((state & 1u8) != 0u8 && !isValidatorNodeValid(node)) {
            failed[0] = true
        }
        VisitAction.WALK_CHILDREN
    })
    walkerBox.value = walker
    let _ = walker.Walk()
    return (!failed[0], marked)
}

// C++ src/Sema/GenericInstantiation/GenericInstantiationManagerImpl.cpp:91-97.
public func ValidateAndUnsetBoxStatus(pkg: Package, ci: CompilerInstance): Unit {
    ValidateAndUnsetBoxStatus(pkg, Int64(ci.globalOptions.GetJobs()),
        { => ValidateUsedNodes(ci.diag.getOrThrow(), pkg) }, validatePartitionFused: ValidateAndCollectBoxNodes)
}

internal func ValidateAndUnsetBoxStatus(pkg: Package, jobs: Int64, validate: () -> Unit,
    validatePartitionFused!: Option<(Package) -> (Bool, ArrayList<Node>)> = None): Unit {
    try (recorder = ProfileRecorder("GenericInstantiatePackage", "ValidateUsedNodesAndUnsetBoxStatus")) {
        if (let Some(fusedCheck) <- validatePartitionFused) {
            if (jobs > 1 && ValidateBoxPartitionsFused(pkg, jobs, fusedCheck, validate)) {
                return
            }
            let (valid, marked) = fusedCheck(pkg)
            if (!valid) { validate() }
            pkg.DisableAttr(Attribute.NEED_AUTO_BOX)
            for (node in marked) { node.DisableAttr(Attribute.NEED_AUTO_BOX) }
            return
        }
        validate()
        Walker(pkg, visitPre: { node: Node =>
            if (node.TestAttr(Attribute.NEED_AUTO_BOX)) { node.DisableAttr(Attribute.NEED_AUTO_BOX) }
            VisitAction.WALK_CHILDREN
        }).Walk()
    }
}

private func ValidateBoxPartitionsFused(pkg: Package, jobs: Int64, check: (Package) -> (Bool, ArrayList<Node>),
    replayDiagnostics: () -> Unit): Bool {
    let partitions = BuildDisjointPackagePartitions(pkg, jobs) ?? return false
    let queue = TaskQueue(partitions.size)
    let results = ArrayList<TaskResult<(Bool, ArrayList<Node>)>>(partitions.size)
    for (part in partitions) {
        results.add(queue.AddTask<(Bool, ArrayList<Node>)>({ => check(part) }))
    }
    queue.RunAndWaitForAllTasksCompleted()
    var valid = true
    let markedByPartition = ArrayList<ArrayList<Node>>(partitions.size)
    for (result in results) {
        let (ok, marked) = result.get()
        valid = valid && ok
        markedByPartition.add(marked)
    }
    // Replay with the original package root, visit order, and diagnostic
    // ranges. Successful partitions never publish speculative diagnostics.
    if (!valid) { replayDiagnostics() }
    pkg.DisableAttr(Attribute.NEED_AUTO_BOX)
    for (marked in markedByPartition) {
        for (node in marked) { node.DisableAttr(Attribute.NEED_AUTO_BOX) }
    }
    return true
}
