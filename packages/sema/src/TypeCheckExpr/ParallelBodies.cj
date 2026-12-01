package cjcj::sema.TypeCheckExpr

import std.collection.*
import cjcj::ast.*
import cjcj::basic.Diagnostic
import cjcj::sema.*
import cjcj::utils.{TaskQueue, TaskResult}

// A signature being resolved does not make its body independent: name and
// overload lookup can still synthesize a target or rewrite an enum constructor.
// Admit only closed expressions, before making any change to the declaration.
private func IsClosedFunction(ctx: ASTContext, decl: Decl, owned: HashSet<Node>,
    constants: ArrayList<ConstNumValue>): Bool {
    let fd = (decl as FuncDecl) ?? return false
    let fb = fd.funcBody ?? return false
    let ret = fb.retType ?? return false
    if (fd.astKind != ASTKind.FUNC_DECL || !Ty.IsTyCorrect(fd.GetTy()) || fd.GetTy().getOrThrow().HasQuestTy() ||
        fd.symbol.isNone() || fd.ownerFunc.isSome() || fd.propDecl.isSome() || fd.IsFinalizer() ||
        fd.TestAnyAttr(Attribute.CONSTRUCTOR, Attribute.ENUM_CONSTRUCTOR, Attribute.IS_CHECK_VISITED) ||
        fd.TestAnyAttr(Attribute.MAIN_ENTRY, Attribute.OPERATOR, Attribute.IMPORTED) ||
        fd.TestAnyAttr(Attribute.IS_BROKEN, Attribute.FOREIGN, Attribute.C) ||
        (ret as PrimitiveType).isNone() || fb.body.isNone() || fb.generic.isSome() ||
        !fd.annotations.isEmpty() || fd.annotationsArray.isSome()) { return false }
    let nodes = ArrayList<Node>()
    let cells = ArrayList<ConstNumValue>()
    let outcome = Walker(fd, localVisits: true, visitPre: { node: Node =>
        if (owned.contains(node) || ctx.typeCheckCache.contains(node) || ctx.HasTargetTy(node) ||
            node.TestAttr(Attribute.IS_BROKEN)) { return VisitAction.STOP_NOW }
        nodes.add(node)
        match (node.astKind) {
            case ASTKind.FUNC_DECL | ASTKind.FUNC_BODY | ASTKind.FUNC_PARAM_LIST | ASTKind.MODIFIER => ()
            case ASTKind.FUNC_PARAM =>
                let param = (node as FuncParam).getOrThrow()
                if (param.typeNode.isNone() || param.desugarDecl.isSome() || param.assignment.isSome() || !param.annotations.isEmpty() ||
                    (param.typeNode.getOrThrow() as PrimitiveType).isNone()) { return VisitAction.STOP_NOW }
            case ASTKind.PRIMITIVE_TYPE =>
                if (node.GetTarget().isSome() || !(node.GetTy().map({ t => t.IsPrimitive() }) ?? false)) {
                    return VisitAction.STOP_NOW
                }
            case ASTKind.BLOCK | ASTKind.PAREN_EXPR => ()
            case ASTKind.RETURN_EXPR =>
                // ChkBlock unwraps only the compiler-added final return.
                let block = fb.body.getOrThrow()
                if (!node.TestAttr(Attribute.COMPILER_ADD) || block.TestAttr(Attribute.COMPILER_ADD) ||
                    block.body.isEmpty() || block.body[block.body.size - 1] != node ||
                    ret.GetTy().getOrThrow().IsUnit()) { return VisitAction.STOP_NOW }
            case ASTKind.LIT_CONST_EXPR =>
                let lit = (node as LitConstExpr).getOrThrow()
                if (lit.siExpr.isSome() || lit.ref.isSome() || lit.kind == LitConstKind.STRING ||
                    lit.kind == LitConstKind.JSTRING) { return VisitAction.STOP_NOW }
                // Constant folding can share the mutable numeric payload separately
                // from the literal node. An alias crossing this batch is a barrier.
                for (cell in constants) {
                    if (refEq(cell, lit.constNumValue) || refEq(cell.asInt, lit.constNumValue.asInt) ||
                        refEq(cell.asFloat, lit.constNumValue.asFloat)) { return VisitAction.STOP_NOW }
                }
                cells.add(lit.constNumValue)
            case _ => return VisitAction.STOP_NOW
        }
        if (let Some(expr) <- (node as Expr)) {
            if (expr.desugarExpr.isSome() || expr.sourceExpr.isSome() || expr.mapExpr.isSome() ||
                !Ty.IsInitialTy(expr.GetTy())) { return VisitAction.STOP_NOW }
        }
        VisitAction.WALK_CHILDREN
    }).Walk()
    if (outcome.isStopNow()) { return false }
    for (node in nodes) { owned.add(node) }
    for (cell in cells) { constants.add(cell) }
    return true
}

extend TypeChecker {
    internal func CheckBodySiblings(ctx: ASTContext, decls: ArrayList<Decl>, serial: (Decl) -> Unit): Unit {
        let jobs = impl.ci.map({ ci => Int64(ci.globalOptions.GetJobs()) }) ?? 1
        if (jobs <= 1 || decls.size <= 1 || currentFuncBody.isSome() || impl.importManager.isNone() ||
            impl.ci.getOrThrow().sourcePackages.size > 1 || !impl.typeManager.CanForkForBody() ||
            !impl.diag.getOrThrow().GetEnableDiagnose() || impl.diag.getOrThrow().IsCheckRangeErrorCodeRatherICE()) {
            for (decl in decls) { serial(decl) }
            return
        }
        var start = 0
        while (start < decls.size) {
            let owned = HashSet<Node>()
            let constants = ArrayList<ConstNumValue>()
            var end = start
            while (end < decls.size && IsClosedFunction(ctx, decls[end], owned, constants)) { end++ }
            if (end - start > 1) {
                RunClosedFunctions(ctx, decls, start, end, jobs, serial)
            } else if (end > start) {
                serial(decls[start])
            }
            // A shared node, unknown expression, incomplete signature or nominal
            // header must finish on the parent before the next snapshot.
            if (end < decls.size) { serial(decls[end]); end++ }
            start = end
        }
    }

    private func RunClosedFunctions(ctx: ASTContext, decls: ArrayList<Decl>, first: Int64, end: Int64,
        jobs: Int64, finish: (Decl) -> Unit): Unit {
        let count = end - first
        let width = if (count < jobs) { count } else { jobs }
        let queue = TaskQueue(width)
        let results = ArrayList<TaskResult<Unit>>()
        let contexts = ArrayList<ASTContext>()
        let managers = ArrayList<TypeManager>()
        let diags = Array<Array<Diagnostic>>(count, { _ => Array<Diagnostic>() })
        let parentDiag = impl.diag.getOrThrow()
        for (w in 0..width) {
            let tm = impl.typeManager.ForkForBody(UInt64(w))
            let workerCtx = ctx.ForkForClosedBody()
            let buffer = parentDiag.ForkForBody()
            let worker = TypeChecker(this, tm, buffer)
            contexts.add(workerCtx)
            managers.add(tm)
            // Contiguous slices also preserve declaration order in each usage log.
            let lo = count * w / width
            let hi = count * (w + 1) / width
            results.add(queue.AddTask<Unit>({ =>
                for (i in lo..hi) {
                    worker.TypeCheckTopLevelDecl(workerCtx, decls[first + i])
                    diags[i] = buffer.TakeBodyEmissions()
                }
            }))
        }
        queue.RunAndWaitForAllTasksCompleted()
        for (result in results) { result.get() }
        for (w in 0..width) {
            impl.typeManager.MergeBodyUsage(managers[w])
            for ((node, cache) in contexts[w].typeCheckCache) { ctx.typeCheckCache[node] = cache }
        }
        for (i in 0..count) {
            for (diag in diags[i]) { parentDiag.HandleDiagnostic(diag) }
            // Synthesis sees the completed declaration. Run the enclosing class,
            // enum or extend checks at their original position in the stream.
            finish(decls[first + i])
        }
    }
}
