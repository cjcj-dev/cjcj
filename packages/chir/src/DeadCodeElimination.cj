package cjcj::chir

import std.collection.*
import std.core.Box as CoreBox
import std.sort.sort
import cjcj::basic.DiagKindRefactor
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.Linkage as BasicLinkage
import cjcj::basic.Position as BasicPosition
import cjcj::basic.Range as BasicRange
import cjcj::basic.WarnGroup
import cjcj::basic.WarnGroupIndex
import cjcj::basic.WarningOptionMgr
import cjcj::option.{CompileTarget, GlobalOptions, OutputMode}
import cjcj::utils.{ANNOTATION_VAR_POSTFIX, CJC_ABORT, CJC_ASSERT, InternalError, OverflowStrategy,
    REFLECT_PACKAGE_NAME, TaskQueue, TaskResult}

private let STD_CORE_FUTURE_MANGLED_NAME: String = "_CNat6Future"
private let USER_MAIN_MANGLED_NAME: String = "user.main"

private func AllUsersIsExprKind(users: ArrayList<Expression>, kind: ExprKind): Bool {
    for (user in users) {
        if (user.GetExprKind() != kind) {
            return false
        }
        var hasNothingOperand = false
        var index: Int64 = 0
        while (index < user.GetNumOfNonSuccessorOperands()) {
            if (user.GetOperand(index).GetType().getOrThrow().IsNothing()) {
                hasNothingOperand = true
                break
            }
            index++
        }
        if (!hasNothingOperand) {
            return false
        }
    }
    return true
}

private func CheckUsersOfExpr(expr: Expression): Bool {
    if (let Some(result) <- expr.GetResult()) {
        let users = result.GetUsersRef()
        if (AllUsersIsExprKind(users, ExprKind.TUPLE)) {
            return true
        }
        if (AllUsersIsExprKind(users, ExprKind.APPLY)) {
            return true
        }
        if (AllUsersIsExprKind(users, ExprKind.RAW_ARRAY_LITERAL_INIT)) {
            return true
        }
        if (users.size == 1 && users[0].GetExprKind() == ExprKind.STORE) {
            let storeNodeRange = ToRangeIfNotZero(users[0].GetDebugLocation())
            if (!storeNodeRange[0]) {
                return true
            }
        }
        return false
    }
    return true
}

public func ShouldReportUnusedCodeWarnings(): Bool {
    return !WarningOptionMgr.GetInstance().IsSuppressed(UInt64(WarnGroupIndex(WarnGroup.UNUSED)))
}

public class DeadCodeElimination {
    private let builder: CHIRBuilder
    private var diag: Option<BasicDiagnosticEngine> = None
    private var curPkg: Option<Package> = None
    private var curPkgName: String = ""
    private let crossPackageCache: HashMap<UInt64, Bool> = HashMap<UInt64, Bool>()

    public init(builder: CHIRBuilder) {
        this.builder = builder
    }

    public init(builder: CHIRBuilder, diag: BasicDiagnosticEngine, curPkg: Package) {
        this.builder = builder
        this.diag = Some(diag)
        this.curPkg = Some(curPkg)
        curPkgName = curPkg.GetName()
    }

    public func RunOnPackage(pkg: Package): Int64 {
        var removed: Int64 = 0
        for (fn in pkg.GetGlobalFuncsWithBody()) {
            removed += RunOnFunction(fn)
        }
        return removed
    }

    public func UselessFuncElimination(pkg: Package, opts: GlobalOptions): Unit {
        curPkg = Some(pkg)
        curPkgName = pkg.GetName()
        let allFuncs = pkg.GetGlobalFunctionsRef()
        let usingReflectPackage = ReflectPackageIsUsed(pkg)
        let order = HashMap<Int64, Int64>()
        let removed = HashSet<Int64>()
        var wave = ArrayList<Int64>()
        for (idx in 0..allFuncs.size) {
            let fn = allFuncs[idx]
            if (fn.TestAttr(Attribute.IMPORTED)) { continue }
            order[fn.nodeId] = idx
            if (CheckUselessFunc(fn, opts, usingReflectPackage)) {
                wave.add(idx)
                removed.add(fn.nodeId)
            }
        }
        // Preserve zero-user peeling: live users outside the package and even
        // unrooted cycles still pin functions, just as in the fixed-point scan.
        var next = ArrayList<Int64>()
        let affected = HashSet<Int64>()
        while (!wave.isEmpty()) {
            for (idx in wave) { DumpForDebug(None, Some(allFuncs[idx]), opts.chirDebugOptimizer) }
            for (idx in wave) {
                let fn = allFuncs[idx]
                if (let Some(body) <- fn.GetBody()) {
                    CollectFunctionOperands(body, order, affected)
                }
                fn.DestroySelf()
            }
            for (idx in affected) {
                let fn = allFuncs[idx]
                if (!removed.contains(fn.nodeId) && CheckUselessFunc(fn, opts, usingReflectPackage)) {
                    next.add(idx)
                    removed.add(fn.nodeId)
                }
            }
            affected.clear()
            // Trace lines used to appear in package order within each round.
            if (opts.chirDebugOptimizer) { sort(next) }
            wave.clear()
            let previous = wave
            wave = next
            next = previous
        }
        let kept = ArrayList<Function>()
        for (fn in allFuncs) {
            if (!removed.contains(fn.nodeId)) { kept.add(fn) }
        }
        pkg.SetAllGlobalFuncs(kept)
        ClearRemovedFuncParamDftValHostFunc(pkg)
    }

    // DestroyFuncBody erases ordinary operands and recursively destroys Lambda
    // bodies. Inspect the same expressions, including address uses, before erasure.
    private func CollectFunctionOperands(body: BlockGroup, order: HashMap<Int64, Int64>,
        affected: HashSet<Int64>): Unit {
        for (block in body.GetBlocksRef()) {
            for (expr in block.GetExpressionsRef()) {
                for (operand in expr.GetOperands()) {
                    if (operand.IsFunc()) {
                        if (let Some(index) <- order.get(operand.nodeId)) { affected.add(index) }
                    }
                }
                if (let Some(lambda) <- (expr as Lambda)) {
                    if (let Some(nested) <- lambda.GetBody()) {
                        CollectFunctionOperands(nested, order, affected)
                    }
                }
            }
        }
    }

    public func RunOnFunction(fn: Function): Int64 {
        var removed: Int64 = 0
        if (let Some(body) <- fn.GetBody()) {
            let workList = ArrayList<Expression>()
            let workListSet = HashSet<Int64>()
            for (block in body.GetBlocksRef()) {
                for (expr in block.GetExpressionsRef()) {
                    if (CheckUselessExpr(expr)) {
                        workList.add(expr)
                        workListSet.add(expr.nodeId)
                    }
                }
            }

            var workIdx: Int64 = 0
            while (workIdx < workList.size) {
                let expr = workList[workIdx]
                workIdx++
                workListSet.remove(expr.nodeId)

                let operands = expr.GetNonSuccessorOperands()
                expr.RemoveSelfFromBlock()
                removed++

                for (operand in operands) {
                    if (let Some(localVar) <- operand.AsLocalVar()) {
                        if (let Some(opExpr) <- localVar.GetExpr()) {
                            if (CheckUselessExpr(opExpr) && !workListSet.contains(opExpr.nodeId)) {
                                workList.add(opExpr)
                                workListSet.add(opExpr.nodeId)
                            }
                        }
                    }
                }
            }
        }
        return removed
    }

    public func ReportUnusedCode(pkg: Package, opts: GlobalOptions): Unit {
        let usingReflectPackage = ReflectPackageIsUsed(curPkg.getOrThrow())
        for (globalVar in pkg.GetGlobalVarsRef()) {
            if (globalVar.GetInitializerValue().isNone()) {
                continue
            }
            ReportUnusedGlobalVar(globalVar)
        }

        for (fn in pkg.GetGlobalFunctionsRef()) {
            if (fn.GetBody().isNone()) {
                continue
            }
            ReportUnusedFunc(fn, opts, usingReflectPackage)
            let isCommonFunctionWithoutBody = fn.TestAttr(Attribute.SKIP_ANALYSIS)
            if (isCommonFunctionWithoutBody) {
                continue
            }
            ReportUnusedCodeInFunc(fn.GetBody().getOrThrow(), opts)
        }
    }

    public func NothingTypeExprElimination(pkg: Package, isDebug!: Bool = false): Unit {
        for (fn in pkg.GetGlobalFunctionsRef()) {
            if (fn.GetBody().isNone() || fn.TestAttr(Attribute.SKIP_ANALYSIS)) {
                continue
            }
            NothingTypeExprEliminationForFunc(fn.GetBody().getOrThrow(), isDebug)
        }
    }

    private func TryReportUnusedOnExpr(expr: Expression, opts: GlobalOptions, blockUsed: Bool): Unit {
        let kind = expr.GetExprKind()
        ReportUnusedLocalVariable(expr, opts.enableCompileDebug)
        if (blockUsed) {
            ReportUnusedExpression(expr)
        }
        if (kind == ExprKind.LAMBDA) {
            ReportUnusedCodeInFunc((expr as Lambda).getOrThrow().GetBody().getOrThrow(), opts)
        }
    }

    private func IsCrossPackageCached(pos: BasicPosition): Bool {
        if (let Some(found) <- crossPackageCache.get(pos.fileID)) {
            return found
        }
        let result = IsCrossPackage(pos, curPkgName, diag.getOrThrow())
        crossPackageCache[pos.fileID] = result
        return result
    }

    private func ReportUnusedCodeInFunc(body: BlockGroup, opts: GlobalOptions): Unit {
        for (block in body.GetBlocksRef()) {
            let blockUsed = !CheckUselessBlock(block)
            for (expr in block.GetExpressionsRef()) {
                TryReportUnusedOnExpr(expr, opts, blockUsed)
            }
        }
    }

    private func ReportUnusedFunc(fn: Function, opts: GlobalOptions, usingReflectPackage: Bool): Unit {
        if (fn.GetSkipCheck() == SkipKind.SKIP_DCE_WARNING) {
            return
        }

        if (fn.TestAttr(Attribute.GENERIC_INSTANTIATED) || fn.TestAttr(Attribute.GENERIC)) {
            return
        }

        if (let Some(parentDef) <- fn.GetParentCustomTypeDef()) {
            if (parentDef.TestAttr(Attribute.GENERIC_INSTANTIATED) || parentDef.TestAttr(Attribute.GENERIC)) {
                return
            }
        }

        for (param in fn.GetParams()) {
            if (!param.GetType().getOrThrow().IsNothing()) {
                continue
            }
            let expr = param.GetDebugExpr()
            if (expr.isNone()) {
                continue
            }
            let nodeRange = GetDebugPos(expr.getOrThrow())
            if (nodeRange[0] && !IsCrossPackageCached(nodeRange[1].begin)) {
                diag.getOrThrow().DiagnoseRefactor(DiagKindRefactor.chir_dce_unreachable_function,
                    nodeRange[1]).Emit()
            }
            continue
        }
        let funcKind = fn.GetFuncKind()
        if (funcKind == FuncKind.DEFAULT_PARAMETER_FUNC || funcKind == FuncKind.FINALIZER) {
            return
        }
        if (!fn.TestAttr(Attribute.COMPILER_ADD) && CheckUselessFunc(fn, opts, usingReflectPackage)) {
            let ident = GetFuncIdent(fn)
            let debugPos = GetDebugPos(fn)
            if (ident == "main") {
                DiagUnusedCode(debugPos, DiagKindRefactor.chir_dce_unused_function_main)
            } else {
                DiagUnusedCode(debugPos, DiagKindRefactor.chir_dce_unused_function, ident)
            }
        }
    }

    private func ReportUnusedGlobalVar(globalVar: GlobalVar): Unit {
        if (IsExternalDecl(globalVar)) {
            return
        }
        if (globalVar.GetSkipCheck() == SkipKind.SKIP_DCE_WARNING) {
            return
        }
        let gvUsers = globalVar.GetUsersRef()
        if (globalVar.TestAttr(Attribute.CONST) || globalVar.TestAttr(Attribute.READONLY)) {
            if (gvUsers.isEmpty()) {
                DiagUnusedCode(GetDebugPos(globalVar), DiagKindRefactor.chir_dce_unused_variable,
                    globalVar.GetSrcCodeIdentifier())
            }
        }
        if (gvUsers.size == 1 && gvUsers[0].GetExprKind() == ExprKind.STORE) {
            DiagUnusedCode(GetDebugPos(globalVar), DiagKindRefactor.chir_dce_unused_variable,
                globalVar.GetSrcCodeIdentifier())
            return
        }
    }

    private func DiagUnusedVariableForParam(expr: Debug, users: ArrayList<Expression>): Unit {
        let operand = expr.GetOperand(0)
        if (operand.GetSrcCodeIdentifier() == "_") {
            return
        }
        if (CheckOneUsers(users)) {
            DiagUnusedVariable(expr)
        }
    }

    private func DiagUnusedVariableForLocalVar(expr: Debug, isDebug: Bool, users: ArrayList<Expression>): Unit {
        let operand = expr.GetOperand(0)
        let localOperand = (operand as LocalVar).getOrThrow()
        if (DeadCodeElimination.IsForwardedConstructorReceiver(localOperand)) {
            return
        }
        let debugExprIsSelf = if (let Some(debugExpr) <- localOperand.GetDebugExpr()) {
            refEq(debugExpr, expr)
        } else {
            false
        }
        if (!expr.GetResult().getOrThrow().TestAttr(Attribute.READONLY)) {
            if (CheckOneUsers(users) || CheckTwoUsers(users) ||
                (debugExprIsSelf && DeadCodeElimination.CheckAllUsersIsNotUse(operand, users))) {
                DiagUnusedVariable(expr)
                return
            }
        } else {
            if (isDebug && CheckTwoUsers(users)) {
                DiagUnusedVariable(expr)
            } else {
                if (debugExprIsSelf && DeadCodeElimination.CheckAllUsersIsNotUse(operand, users)) {
                    DiagUnusedVariable(expr)
                }
            }
        }
    }

    private func DiagUnusedVariable(expr: Debug): Unit {
        let nodeRange = GetDebugPos(expr)
        if (nodeRange[0] && !IsCrossPackageCached(nodeRange[1].begin)) {
            diag.getOrThrow().DiagnoseRefactor(DiagKindRefactor.chir_dce_unused_variable, nodeRange[1],
                expr.GetSrcCodeIdentifier()).Emit()
        }
    }

    private func ReportUnusedLocalVariable(expr: Expression, isDebug: Bool): Unit {
        let kind = expr.GetExprKind()
        if (kind != ExprKind.DEBUGEXPR) {
            return
        }
        let debugExpr = (expr as Debug).getOrThrow()
        let operand = debugExpr.GetOperand(0)
        if (operand.GetSkipCheck() == SkipKind.SKIP_DCE_WARNING ||
            debugExpr.GetSkipCheck() == SkipKind.SKIP_DCE_WARNING) {
            return
        }
        if (operand.GetType().getOrThrow().IsVArray()) {
            return
        }
        let users = operand.GetUsersRef()
        if (operand.IsParameter()) {
            DiagUnusedVariableForParam(debugExpr, users)
        } else if (operand.IsLocalVar()) {
            DiagUnusedVariableForLocalVar(debugExpr, isDebug, users)
        }
    }

    // Class constructors forward their receiver (ConstructorReturnsReceiver), so `let x = C(...)`
    // binds the constructor call result instead of the Allocate. In the reference CHIR the binding
    // is the Allocate itself, whose constructor Apply is a real use, so no unused-variable warning
    // is issued for such bindings; keep the same verdict for the receiver-forwarding shape.
    private static func IsForwardedConstructorReceiver(local: LocalVar): Bool {
        let expr = local.GetExpr() ?? return false
        let callee = if (let Some(apply) <- (expr as Apply)) {
            apply.GetCallee()
        } else if (let Some(tryApply) <- (expr as TryApply)) {
            tryApply.GetCallee()
        } else {
            return false
        }
        let fn = (callee as Function) ?? return false
        return ConstructorReturnsReceiver(fn)
    }

    private func CheckOneUsers(users: ArrayList<Expression>): Bool {
        return users.size == 1 && users[0].GetExprKind() == ExprKind.DEBUGEXPR
    }

    private func CheckTwoUsers(users: ArrayList<Expression>): Bool {
        return users.size == 2 && users[0].GetExprKind() == ExprKind.DEBUGEXPR &&
            users[1].GetExprKind() == ExprKind.STORE
    }

    private static func CheckAllUsersIsNotUse(value: Value, users: ArrayList<Expression>): Bool {
        for (user in users) {
            if (user.GetExprKind() == ExprKind.LOAD) {
                if (!user.GetResult().getOrThrow().GetUsersRef().isEmpty()) {
                    return false
                }
                continue
            }
            if (let Some(store) <- (user as Store)) {
                if (let Some(varValue) <- (store.GetLocation() as LocalVar)) {
                    if (varValue.IsRetValue()) {
                        return false
                    }
                }
                if (refEq(store.GetValue(), value)) {
                    return false
                }
                continue
            }
            if (user.GetExprKind() != ExprKind.DEBUGEXPR) {
                return false
            }
        }
        return true
    }

    private func ReportUnusedExpression(expr: Expression): Unit {
        if (expr.GetSkipCheck() == SkipKind.SKIP_DCE_WARNING) {
            return
        }
        if (let Some(result) <- expr.GetResult()) {
            if (result.GetSkipCheck() == SkipKind.SKIP_DCE_WARNING) {
                return
            }
        }
        if (CheckUselessExpr(expr, isReportWarning: true)) {
            let res = GetDebugPos(expr)
            if (res[0]) {
                if (IsCrossPackageCached(res[1].begin)) {
                    return
                }
                if (expr.GetExprKind() == ExprKind.LAMBDA) {
                    DiagUnusedCode(res, DiagKindRefactor.chir_dce_unused_function,
                        (expr as Lambda).getOrThrow().GetSrcCodeIdentifier())
                } else if (expr.IsUnaryExpr() || expr.IsBinaryExpr() || expr.IsTryUnaryExpression() ||
                    expr.IsTryBinaryExpression()) {
                    let kind = if (expr.IsTryUnaryExpression() || expr.IsTryBinaryExpression()) {
                        GetLiteralFromExprKind(PlainExprKind(expr.GetExprKind()))
                    } else {
                        GetLiteralFromExprKind(expr.GetExprKind())
                    }
                    diag.getOrThrow().DiagnoseRefactor(DiagKindRefactor.chir_dce_unused_operator, res[1],
                        kind).Emit()
                } else {
                    diag.getOrThrow().DiagnoseRefactor(DiagKindRefactor.chir_dce_unused_expression, res[1]).Emit()
                }
            }
        }
    }

    private func CheckUselessFunc(fn: Function, opts: GlobalOptions, usingReflectPackage: Bool): Bool {
        if (!fn.GetUsersRef().isEmpty()) {
            return false
        }
        if (fn.GetFuncKind() == FuncKind.ANNOFACTORY_FUNC) {
            return false
        }
        let identifier = fn.GetIdentifier()
        if (IdentifierWithoutPrefixIs(identifier, USER_MAIN_MANGLED_NAME)) {
            return false
        }
        let pkg = curPkg.getOrThrow()
        if (let Some(packageInitFunc) <- pkg.GetPackageInitFunc()) {
            if (refEq(fn, packageInitFunc)) {
                return false
            }
        }
        if (let Some(packageLiteralInitFunc) <- pkg.GetPackageLiteralInitFunc()) {
            if (refEq(fn, packageLiteralInitFunc)) {
                return false
            }
        }
        if (identifier.contains(STD_CORE_FUTURE_MANGLED_NAME)) {
            return false
        }
        if (identifier.contains(ANNOTATION_VAR_POSTFIX)) {
            return false
        }
        if (fn.GetFuncKind() == FuncKind.MAIN_ENTRY && !opts.interpreter) {
            return opts.outputMode == OutputMode.STATIC_LIB ||
                opts.outputMode == OutputMode.SHARED_LIB ||
                (opts.outputMode == OutputMode.OBJ && opts.compileTarget != CompileTarget.EXECUTABLE)
        }
        if (fn.IsCFunc() && fn.TestAttr(Attribute.PUBLIC)) {
            return false
        }
        if (fn.IsVirtualFunc()) {
            return false
        }
        if (fn.GetFuncKind() == FuncKind.CLASS_CONSTRUCTOR) {
            return false
        }
        if (fn.GetFuncKind() == FuncKind.FINALIZER) {
            return false
        }
        if (usingReflectPackage && !opts.disableReflection && fn.TestAttr(Attribute.PUBLIC) &&
            !fn.TestAttr(Attribute.NO_REFLECT_INFO)) {
            return false
        }
        if (IsExternalDecl(fn) && !opts.CompileExecutable()) {
            return false
        }
        return true
    }

    private func DiagUnusedCode(nodeRange: (Bool, BasicRange), diagKind: DiagKindRefactor): Unit {
        if (nodeRange[0] && !IsCrossPackageCached(nodeRange[1].begin)) {
            diag.getOrThrow().DiagnoseRefactor(diagKind, nodeRange[1]).Emit()
        }
    }

    private func DiagUnusedCode(nodeRange: (Bool, BasicRange), diagKind: DiagKindRefactor, arg: String): Unit {
        if (nodeRange[0] && !IsCrossPackageCached(nodeRange[1].begin)) {
            diag.getOrThrow().DiagnoseRefactor(diagKind, nodeRange[1], arg).Emit()
        }
    }

    private func GetLiteralFromExprKind(kind: ExprKind): String {
        return match (kind) {
            case ExprKind.NEG => "-"
            case ExprKind.NOT => "!"
            case ExprKind.BITNOT => "~"
            case ExprKind.ADD => "+"
            case ExprKind.SUB => "-"
            case ExprKind.MUL => "*"
            case ExprKind.DIV => "/"
            case ExprKind.MOD => "%"
            case ExprKind.EXP => "**"
            case ExprKind.LSHIFT => "<<"
            case ExprKind.RSHIFT => ">>"
            case ExprKind.BITAND => "&"
            case ExprKind.BITOR => "|"
            case ExprKind.BITXOR => "^"
            case ExprKind.LT => "<"
            case ExprKind.GT => ">"
            case ExprKind.LE => "<="
            case ExprKind.GE => ">="
            case ExprKind.EQUAL => "=="
            case ExprKind.NOTEQUAL => "!="
            case ExprKind.AND => "&&"
            case ExprKind.OR => "||"
            case _ =>
                CJC_ABORT()
                ""
        }
    }

    public func UnreachableBlockEliminationForPackage(pkg: Package, isDebug!: Bool = false): Unit {
        for (fn in pkg.GetGlobalFunctionsRef()) {
            if (fn.GetBody().isNone() || fn.TestAttr(Attribute.SKIP_ANALYSIS)) {
                continue
            }
            if (let Some(body) <- fn.GetBody()) {
                UnreachableBlockEliminationForFunc(body, isDebug: isDebug)
            }
        }
    }

    public func UnreachableBlockElimination(funcsNeedRemoveBlocks: ArrayList<Function>,
        isDebug!: Bool = false): Unit {
        for (fn in funcsNeedRemoveBlocks) {
            if (fn.GetBody().isNone() || fn.TestAttr(Attribute.SKIP_ANALYSIS)) {
                continue
            }
            if (let Some(body) <- fn.GetBody()) {
                UnreachableBlockEliminationForFunc(body, isDebug: isDebug)
            }
        }
    }

    public func UnreachableBlockWarningReporter(pkg: Package, threadsNum: Int64,
        maybeUnreachableBlocks: HashMap<Block, Expression>): Unit {
        if (threadsNum == 1) {
            UnreachableBlockWarningReporterInSerial(pkg, maybeUnreachableBlocks)
        } else {
            UnreachableBlockWarningReporterInParallel(pkg, threadsNum, maybeUnreachableBlocks)
        }
    }

    private func UnreachableBlockWarningReporterInSerial(pkg: Package,
        maybeUnreachableBlocks: HashMap<Block, Expression>): Unit {
        for (fn in pkg.GetGlobalFunctionsRef()) {
            if (fn.GetBody().isNone()) {
                continue
            }
            let isPrinted = CoreBox<Bool>(false)
            Visitor.Visit(fn, { block: Block =>
                if (let Some(terminator) <- maybeUnreachableBlocks.get(block)) {
                    if (CheckUselessBlock(block)) {
                        PrintUnreachableBlockWarning(block, terminator, isPrinted)
                    }
                }
                VisitResult.CONTINUE
            })
        }
    }

    private func UnreachableBlockWarningReporterInParallel(pkg: Package, threadsNum: Int64,
        maybeUnreachableBlocks: HashMap<Block, Expression>): Unit {
        let taskQueue = TaskQueue(threadsNum)
        let results = ArrayList<TaskResult<Unit>>()
        for (fn in pkg.GetGlobalFunctionsRef()) {
            if (fn.GetBody().isNone() || fn.TestAttr(Attribute.SKIP_ANALYSIS)) {
                continue
            }
            results.add(taskQueue.AddTask<Unit>({ =>
                let isPrinted = CoreBox<Bool>(false)
                Visitor.Visit(fn, { block: Block =>
                    if (let Some(terminator) <- maybeUnreachableBlocks.get(block)) {
                        if (CheckUselessBlock(block)) {
                            PrintUnreachableBlockWarning(block, terminator, isPrinted)
                        }
                    }
                    VisitResult.CONTINUE
                })
            }))
        }
        taskQueue.RunAndWaitForAllTasksCompleted()
        var firstFailure: Option<Exception> = None
        for (result in results) {
            try {
                result.get()
            } catch (e: Exception) {
                if (firstFailure.isNone()) { firstFailure = Some(e) }
            }
        }
        if (let Some(e) <- firstFailure) { throw e }
    }

    public func UnreachableBlockEliminationForFunc(body: BlockGroup, isDebug!: Bool = false): Unit {
        let entryBlock = body.GetEntryBlock().getOrThrow()
        let unreachable = body.GetBlocks()
        let workList = ArrayList<Block>()
        workList.add(entryBlock)
        var entryIdx: Int64 = 0
        while (entryIdx < unreachable.size) {
            if (refEq(unreachable[entryIdx], entryBlock)) {
                unreachable.remove(at: entryIdx)
                break
            }
            entryIdx++
        }

        var workIdx: Int64 = 0
        while (workIdx < workList.size) {
            let block = workList[workIdx]
            workIdx++

            for (expr in block.GetExpressionsRef()) {
                if (let Some(lambdaExpr) <- (expr as Lambda)) {
                    if (let Some(lambdaBody) <- lambdaExpr.GetBody()) {
                        UnreachableBlockEliminationForFunc(lambdaBody, isDebug: isDebug)
                    }
                } else if (let Some(exclave) <- (expr as Exclave)) {
                    UnreachableBlockEliminationForFunc(exclave.GetBody(), isDebug: isDebug)
                }
            }

            let terminator = block.GetTerminator().getOrThrow()
            var targetSucc: Option<Block> = None
            if (let Some(branch) <- (terminator as Branch)) {
                targetSucc = GetBranchTargetSucc(branch)
            } else if (let Some(multiBranch) <- (terminator as MultiBranch)) {
                targetSucc = GetMultiBranchTargetSucc(multiBranch)
            }
            if (let Some(target) <- targetSucc) {
                let cond = terminator.GetOperand(0)
                terminator.RemoveSelfFromBlock()
                if (cond.IsLocalVar() && cond.GetUsersRef().isEmpty()) {
                    let expr = (cond as LocalVar).getOrThrow().GetExpr().getOrThrow()
                    expr.RemoveSelfFromBlock()
                }
                let createdGoTo635 = builder.CreateGoTo(target, block)
                block.AppendExpression(createdGoTo635)
            }

            let updatedTerminator = block.GetTerminator().getOrThrow()
            var succIdx: Int64 = 0
            while (succIdx < updatedTerminator.GetNumOfSuccessor()) {
                let successor = updatedTerminator.GetSuccessor(succIdx)
                var removed = false
                var idx: Int64 = 0
                while (idx < unreachable.size) {
                    if (refEq(unreachable[idx], successor)) {
                        unreachable.remove(at: idx)
                        removed = true
                        break
                    }
                    idx++
                }
                if (removed) {
                    workList.add(successor)
                }
                succIdx++
            }
        }

        for (block in unreachable) {
            block.RemoveSelfFromBlockGroup()
        }
    }

    public func ClearUnreachableMarkBlock(pkg: Package): Unit {
        for (fn in pkg.GetGlobalFunctionsRef()) {
            if (fn.GetBody().isNone() || fn.TestAttr(Attribute.SKIP_ANALYSIS)) {
                continue
            }
            if (let Some(body) <- fn.GetBody()) {
                ClearUnreachableMarkBlockForFunc(body)
            }
        }
    }

    public func NothingTypeExprEliminationForFunc(funcBody: BlockGroup, isDebug: Bool): Unit {
        if (HandleFuncWithNothingParamter(builder, funcBody)) {
            return
        }
        for (block in funcBody.GetBlocks()) {
            var isNothingIr = false
            for (expr in block.GetExpressions()) {
                if (let Some(lambdaExpr) <- (expr as Lambda)) {
                    if (let Some(lambdaBody) <- lambdaExpr.GetBody()) {
                        NothingTypeExprEliminationForFunc(lambdaBody, isDebug)
                    }
                }
                if (!isNothingIr) {
                    if (let Some(resultTy) <- expr.GetResultType()) {
                        if (resultTy.IsNothing() && !expr.IsConstantNull()) {
                            if (!expr.IsTerminator()) {
                                isNothingIr = true
                                continue
                            } else {
                                match (expr.GetExprKind()) {
                                    case ExprKind.TRY_APPLY =>
                                        HandleNothingTerminator(builder,
                                            (expr as TryApply).getOrThrow(), funcBody)
                                    case ExprKind.TRY_INVOKE =>
                                        HandleNothingTerminator(builder,
                                            (expr as TryInvoke).getOrThrow(), funcBody)
                                    case ExprKind.TRY_INVOKESTATIC =>
                                        HandleNothingTerminator(builder,
                                            (expr as TryInvokeStatic).getOrThrow(), funcBody)
                                    case _ =>
                                        CJC_ABORT()
                                        return
                                }
                            }
                        }
                    }
                }
                if (isNothingIr) {
                    expr.RemoveSelfFromBlock()
                    DumpForDebug(Some(expr), None, isDebug)
                }
            }
            if (isNothingIr) {
                CreateNullReturnValue(builder, block, funcBody)
                EndRegionAtNewExit(builder, block, funcBody, block)
                let createdExit719 = builder.CreateExit(None, block)
                block.AppendExpression(createdExit719)
            }
        }
    }

    private func CheckUselessBlock(block: Block): Bool {
        return !block.IsEntry() && block.GetPredecessorsRef().isEmpty() && !block.TestAttr(Attribute.UNREACHABLE)
    }

    private func GetUnreachableExpression(block: Block): (Option<Expression>, Bool) {
        let expressions = block.GetExpressionsRef()
        var isNormal = true
        for (expression in expressions) {
            let posForWarning = expression.GetDebugLocationInfoForWarning()
            let warningRange = ToRangeIfNotZero(posForWarning)
            if (warningRange[0]) {
                if (expression.IsBinaryExpr() || expression.IsTryBinaryExpression()) {
                    var hasNothingOperand = false
                    var index: Int64 = 0
                    while (index < expression.GetNumOfNonSuccessorOperands()) {
                        if (expression.GetOperand(index).GetType().getOrThrow().IsNothing()) {
                            hasNothingOperand = true
                            break
                        }
                        index++
                    }
                    if (!hasNothingOperand) {
                        return (Some(expression), true)
                    }
                }
                if (expression.GetExprKind() != ExprKind.DEBUGEXPR) {
                    return (Some(expression), false)
                }
            }
            if (!CheckUsersOfExpr(expression)) {
                continue
            }
            let debugRange = ToRangeIfNotZero(expression.GetDebugLocation())
            if (debugRange[0] && !IsCrossPackage(debugRange[1].begin, curPkgName, diag.getOrThrow())) {
                return (Some(expression), true)
            }
        }
        return (None, isNormal)
    }

    private func PrintUnreachableBlockWarning(block: Block, terminator: Expression,
        isPrinted: CoreBox<Bool>): Unit {
        let terminalNodeRange = ToRangeIfNotZero(terminator.GetDebugLocation())
        if (terminalNodeRange[0] && !isPrinted.value) {
            let unreachableResult = GetUnreachableExpression(block)
            if (let Some(unreachableExpr) <- unreachableResult[0]) {
                let isNormal = unreachableResult[1]
                let range = if (isNormal) {
                    ToRange(unreachableExpr.GetDebugLocation())
                } else {
                    ToRange(unreachableExpr.GetDebugLocationInfoForWarning())
                }
                if (terminalNodeRange[1].begin == range.begin) {
                    return
                }
                if (IsCrossPackage(terminalNodeRange[1].begin, curPkgName, diag.getOrThrow())) {
                    return
                }
                if (unreachableExpr.GetSkipCheck() == SkipKind.SKIP_DCE_WARNING) {
                    return
                }
                if (unreachableExpr.GetExprKind() == ExprKind.CONSTANT &&
                    (unreachableExpr as Constant).getOrThrow().IsUnitLit()) {
                    if (unreachableExpr.GetResult().getOrThrow().TestAttr(Attribute.COMPILER_ADD)) {
                        return
                    }
                }
                if (!isNormal && (unreachableExpr.IsBinaryExpr() || unreachableExpr.IsUnaryExpr())) {
                    let diagBuilder = diag.getOrThrow().DiagnoseRefactor(
                        DiagKindRefactor.chir_dce_unreachable, range, "operator")
                    diagBuilder.AddMainHintArguments("operator")
                    diagBuilder.AddHint(terminalNodeRange[1])
                    diagBuilder.Emit()
                } else if (!isNormal && unreachableExpr.GetExprKind() == ExprKind.APPLY) {
                    let diagBuilder = diag.getOrThrow().DiagnoseRefactor(
                        DiagKindRefactor.chir_dce_unreachable, range, "call")
                    diagBuilder.AddMainHintArguments("call")
                    diagBuilder.AddHint(terminalNodeRange[1])
                    diagBuilder.Emit()
                } else {
                    let diagBuilder = diag.getOrThrow().DiagnoseRefactor(
                        DiagKindRefactor.chir_dce_unreachable_expression_hint, range)
                    diagBuilder.AddHint(terminalNodeRange[1])
                    diagBuilder.Emit()
                }
                isPrinted.value = true
            }
        }
    }

    private func CheckUselessExpr(expr: Expression, isReportWarning!: Bool = false): Bool {
        if (let Some(result) <- expr.GetResult()) {
            if (!result.GetUsersRef().isEmpty()) {
                return false
            }
        }
        if ((expr.IsTryUnaryExpression() || expr.IsTryBinaryExpression()) &&
            expr.GetNeverOverflowInfo() && isReportWarning) {
            return true
        }
        if (expr.IsTerminator()) {
            return false
        }
        if (expr.GetNeverOverflowInfo()) {
            return true
        }
        let kind = expr.GetExprKind()
        match (expr.GetExprMajorKind()) {
            case ExprMajorKind.UNARY_EXPR =>
                let unary = (expr as UnaryExpression).getOrThrow()
                return kind != ExprKind.NEG || unary.GetOverflowStrategy() != OverflowStrategy.THROWING
            case ExprMajorKind.BINARY_EXPR =>
                if (kind == ExprKind.MOD || kind == ExprKind.DIV || kind == ExprKind.LSHIFT ||
                    kind == ExprKind.RSHIFT) {
                    return false
                }
                let kindIndex = ExprKindIndex(kind)
                if (kindIndex >= ExprKindIndex(ExprKind.ADD) && kindIndex <= ExprKindIndex(ExprKind.EXP)) {
                    let binary = (expr as BinaryExpression).getOrThrow()
                    return binary.GetOverflowStrategy() != OverflowStrategy.THROWING
                }
                return true
            case ExprMajorKind.MEMORY_EXPR => return kind == ExprKind.LOAD || kind == ExprKind.GET_ELEMENT_REF
            case ExprMajorKind.STRUCTURED_CTRL_FLOW_EXPR => return kind == ExprKind.LAMBDA
            case ExprMajorKind.OTHERS => return kind == ExprKind.CONSTANT || kind == ExprKind.TUPLE ||
                kind == ExprKind.FIELD || kind == ExprKind.VARRAY
            case _ =>
                CJC_ABORT()
                return false
        }
    }

    private func BreakBranchConnection(block: Block): Unit {
        for (pred in block.GetPredecessors()) {
            let predTerminator = pred.GetTerminator().getOrThrow()
            if (predTerminator.GetExprKind() == ExprKind.BRANCH) {
                let oprand = predTerminator.GetOperand(0)
                let branch = (predTerminator as Branch).getOrThrow()
                if (block.nodeId != branch.GetFalseBlock().nodeId) {
                    InternalError("Unexpected branch connection")
                }
                let target = branch.GetTrueBlock()
                branch.RemoveSelfFromBlock()
                if (oprand.GetUsersRef().isEmpty()) {
                    let expr = (oprand as LocalVar).getOrThrow().GetExpr().getOrThrow()
                    expr.RemoveSelfFromBlock()
                }
                let createdGoTo870 = builder.CreateGoTo(target, pred)
                pred.AppendExpression(createdGoTo870)
            } else {
                let multi = (predTerminator as MultiBranch).getOrThrow()
                if (block.nodeId != multi.GetDefaultBlock().nodeId) {
                    InternalError("Unexpected multibranch connection")
                }
                multi.ReplaceSuccessor(0, multi.GetSuccessor(1))
            }
        }
    }

    private func ClearUnreachableMarkBlockForFunc(body: BlockGroup): Unit {
        for (block in body.GetBlocks()) {
            if (!block.TestAttr(Attribute.UNREACHABLE)) {
                for (expr in block.GetExpressionsRef()) {
                    if (let Some(lambdaExpr) <- (expr as Lambda)) {
                        if (let Some(lambdaBody) <- lambdaExpr.GetBody()) {
                            ClearUnreachableMarkBlockForFunc(lambdaBody)
                        }
                    }
                }
                continue
            }
            BreakBranchConnection(block)
            block.RemoveSelfFromBlockGroup()
        }
    }
}

private func DumpForDebug(expr: Option<Expression>, fn: Option<Function>, isDebug: Bool): Unit {
    if (!isDebug) {
        return
    }
    if (let Some(expression) <- expr) {
        println("[DCE] The " + expression.GetExprKindName() + " expression" +
            ToPosInfo(expression.GetDebugLocation()) + " has been deleted")
    }
    if (let Some(functionValue) <- fn) {
        println("[DCE] The " + functionValue.GetIdentifier() + " function of " + functionValue.GetPackageName() +
            " package" + ToPosInfo(functionValue.GetDebugLocation()) + " has been deleted")
    }
}

private func CreateNullReturnValue(builder: CHIRBuilder, parent: Block, funcBody: BlockGroup): Unit {
    if (let Some(retVal) <- GetReturnValue(funcBody)) {
        let retValTy = GetFuncType(funcBody).getOrThrow().GetReturnType()
        let nullExpr = builder.CreateConstant(retValTy, NullLiteral(), parent)
        parent.AppendExpression(nullExpr)
        let createdStore917 = builder.CreateStore(nullExpr.GetResult().getOrThrow(), retVal, parent)
        parent.AppendExpression(createdStore917)
    }
}

private func HandleFuncWithNothingParamter(builder: CHIRBuilder, funcBody: BlockGroup): Bool {
    let params = GetFuncParams(funcBody)
    for (param in params) {
        if (!param.GetType().getOrThrow().IsNothing()) {
            continue
        }
        let entry = funcBody.GetEntryBlock().getOrThrow()
        for (block in funcBody.GetBlocks()) {
            if (!refEq(block, entry)) {
                block.RemoveSelfFromBlockGroup()
            }
        }
        for (expr in entry.GetExpressions()) {
            if (let Some(debugExpr) <- (expr as Debug)) {
                if (debugExpr.GetValue().IsParameter()) {
                    continue
                }
            }
            if (let Some(result) <- expr.GetResult()) {
                if (let Some(retVal) <- GetReturnValue(funcBody)) {
                    if (refEq(result, retVal)) {
                        continue
                    }
                }
            }
            expr.RemoveSelfFromBlock()
        }
        CreateNullReturnValue(builder, entry, funcBody)
        let createdExit949 = builder.CreateExit(None, entry)
        entry.AppendExpression(createdExit949)
        if (let Some(fn) <- param.GetTopLevelFunc()) {
            fn.SetSkipCheck(SkipKind.SKIP_VIC)
        }
        return true
    }
    return false
}

// A synthesized return inherits the region depth of the path it truncates.
private func EndRegionAtNewExit(builder: CHIRBuilder, dest: Block, body: BlockGroup, source: Block): Unit {
    let entry = body.GetEntryBlock() ?? return
    let pending = ArrayList<(Block, Int64)>()
    let seen = HashSet<Int64>()
    pending.add((entry, 0))
    while (!pending.isEmpty()) {
        // Read the tuple before remove clears its slot when inlined by the host SDK at -O2.
        let lastIdx = pending.size - 1
        let (block, incoming) = pending[lastIdx]
        pending.remove(at: lastIdx)
        if (seen.contains(block.nodeId) || !refEq(block.GetParentBlockGroup().getOrThrow(), body)) { continue }
        seen.add(block.nodeId)
        var depth = incoming
        for (expr in block.GetExpressions()) {
            if (expr.GetExprKind() == ExprKind.START_REGION) { depth++ }
            if (expr.GetExprKind() == ExprKind.END_REGION && depth > 0) { depth-- }
        }
        if (refEq(block, source)) {
            if (depth > 0) { dest.AppendExpression(builder.CreateRegionBoundary(ExprKind.END_REGION, dest)) }
            return
        }
        for (succ in block.GetSuccessors()) { pending.add((succ, depth)) }
    }
}

private func HandleNothingTerminator(builder: CHIRBuilder, expr: ExpressionWithException,
    funcBody: BlockGroup): Unit {
    CJC_ASSERT(expr.GetExprKind() == ExprKind.TRY_APPLY ||
        expr.GetExprKind() == ExprKind.TRY_INVOKE ||
        expr.GetExprKind() == ExprKind.TRY_INVOKESTATIC)
    let newSuccessBlock = builder.CreateBlock(funcBody)
    CreateNullReturnValue(builder, newSuccessBlock, funcBody)
    EndRegionAtNewExit(builder, newSuccessBlock, funcBody, expr.GetParentBlock().getOrThrow())
    let createdExit965 = builder.CreateExit(None, newSuccessBlock)
    newSuccessBlock.AppendExpression(createdExit965)

    let oldSuccessBlock = expr.GetSuccessBlock()
    expr.ReplaceSuccessor(oldSuccessBlock, newSuccessBlock)
}

private func GetFuncIdent(fn: Function): String {
    if (fn.GetFuncKind() == FuncKind.GETTER) {
        return "get"
    } else if (fn.GetFuncKind() == FuncKind.SETTER) {
        return "set"
    }
    return fn.GetSrcCodeIdentifier()
}

private func ClearRemovedFuncParamDftValHostFunc(pkg: Package): Unit {
    for (fn in pkg.GetGlobalFunctionsRef()) {
        if (fn.GetBody().isNone() || fn.TestAttr(Attribute.IMPORTED)) {
            continue
        }
        if (let Some(hostFunc) <- fn.GetParamDftValHostFunc()) {
            if (hostFunc.IsFuncWithBody() && hostFunc.GetBody().isNone()) {
                fn.ClearParamDftValHostFunc()
            }
        }
    }
}

private func ReflectPackageIsUsed(pkg: Package): Bool {
    for (def in pkg.GetImportedStructsRef()) {
        if (def.GetPackageName() == REFLECT_PACKAGE_NAME) {
            return true
        }
    }
    for (def in pkg.GetImportedClassesRef()) {
        if (def.GetPackageName() == REFLECT_PACKAGE_NAME) {
            return true
        }
    }
    for (def in pkg.GetImportedEnumsRef()) {
        if (def.GetPackageName() == REFLECT_PACKAGE_NAME) {
            return true
        }
    }
    for (def in pkg.GetImportedExtendsRef()) {
        if (def.GetPackageName() == REFLECT_PACKAGE_NAME) {
            return true
        }
    }
    for (fn in pkg.GetGlobalFunctionsRef()) {
        if (fn.GetBody().isSome() && fn.IsImportedFunc() && fn.GetPackageName() == REFLECT_PACKAGE_NAME) {
            return true
        }
    }
    for (globalVar in pkg.GetGlobalVarsRef()) {
        if (globalVar.GetInitializerValue().isSome() && globalVar.IsImportedVar() &&
            globalVar.GetPackageName() == REFLECT_PACKAGE_NAME) {
            return true
        }
    }
    return false
}

private func IdentifierWithoutPrefixIs(identifier: String, expected: String): Bool {
    return identifier.size == expected.size + 1 && identifier[1..identifier.size] == expected
}

private func IsExternalDecl(value: GlobalValue): Bool {
    if (value.GetLinkTypeInfo() == BasicLinkage.EXTERNAL) {
        return true
    }
    if (!value.TestAttr(Attribute.PRIVATE) && value.TestAttr(Attribute.CONST)) {
        if (value.IsGlobalVarWithInitializer()) {
            let globalVar = value.AsGlobalVar().getOrThrow()
            return !globalVar.IsLocalConst()
        }
        return true
    }
    return false
}

private func GetBranchTargetSucc(branch: Branch): Option<Block> {
    if (!branch.GetCondition().IsLocalVar()) {
        return None
    }
    let condExpr = (branch.GetCondition() as LocalVar).getOrThrow().GetExpr().getOrThrow()
    if (condExpr.GetExprKind() != ExprKind.CONSTANT) {
        return None
    }
    let constant = (condExpr as Constant).getOrThrow()
    return if (constant.GetBoolLitVal()) { branch.GetTrueBlock() } else { branch.GetFalseBlock() }
}

private func GetMultiBranchTargetSucc(branch: MultiBranch): Option<Block> {
    if (!branch.GetCondition().IsLocalVar()) {
        return None
    }
    var condExpr = (branch.GetCondition() as LocalVar).getOrThrow().GetExpr().getOrThrow()
    if (condExpr.GetExprKind() == ExprKind.NUMERIC_CAST || condExpr.GetExprKind() == ExprKind.CLASS_STATIC_CAST) {
        if (!condExpr.GetOperand(0).IsLocalVar()) {
            return None
        }
        condExpr = (condExpr.GetOperand(0) as LocalVar).getOrThrow().GetExpr().getOrThrow()
    }
    if (condExpr.GetExprKind() != ExprKind.CONSTANT) {
        return None
    }
    let constant = (condExpr as Constant).getOrThrow()
    let condVal = if (constant.IsBoolLit()) {
        if (constant.GetBoolLitVal()) { 1u64 } else { 0u64 }
    } else if (constant.IsIntLit()) {
        constant.GetUnsignedIntLitVal()
    } else if (constant.IsRuneLit()) {
        UInt64(UInt32(constant.GetRuneLitVal()))
    } else {
        InternalError("Unexpected const val kind")
        0u64
    }
    let cases = branch.GetCaseVals()
    var idx: Int64 = 0
    while (idx < cases.size) {
        if (condVal == cases[idx]) {
            return branch.GetSuccessor(idx + 1)
        }
        idx++
    }
    return branch.GetDefaultBlock()
}
