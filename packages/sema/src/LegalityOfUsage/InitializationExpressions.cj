package cjcj::sema.LegalityOfUsage

import cjcj::ast.*
import cjcj::sema.*
import cjcj::utils.OverflowStrategy

extend InitializationChecker {
    func CheckExprOption(expr: Option<Expr>): Bool {
        if (let Some(value) <- expr) {
            return CheckInitInExpr(value)
        }
        return true
    }

    func CheckBlockOption(block: Option<Block>): Bool {
        if (let Some(value) <- block) {
            CheckInitialization(value)
        }
        return true
    }

    func CheckPatternOption(pattern: Option<Pattern>): Bool {
        if (let Some(value) <- pattern) {
            return CheckInitInPattern(value)
        }
        return true
    }

    func OverloadableMayThrow(expr: OverloadableExpr): Bool {
        let noException = expr.op == TokenKind.BITAND || expr.op == TokenKind.BITAND_ASSIGN ||
            expr.op == TokenKind.BITOR || expr.op == TokenKind.BITOR_ASSIGN ||
            expr.op == TokenKind.BITXOR || expr.op == TokenKind.BITXOR_ASSIGN || expr.op == TokenKind.NOT
        if (noException) { return false }
        var operand: Option<Expr> = None
        if (let Some(binary) <- (expr as BinaryExpr)) { operand = binary.leftExpr }
        if (let Some(unary) <- (expr as UnaryExpr)) { operand = unary.expr }
        if (let Some(assign) <- (expr as AssignExpr)) { operand = assign.leftValue }
        if (let Some(inc) <- (expr as IncOrDecExpr)) { operand = inc.expr }
        var integer = false
        if (expr.astKind == ASTKind.BINARY_EXPR || expr.astKind == ASTKind.UNARY_EXPR) {
            if (let Some(ty) <- expr.GetTy()) { integer = ty.IsInteger() }
        } else if (let Some(value) <- operand) {
            if (let Some(ty) <- value.GetTy()) { integer = ty.IsInteger() }
        }
        return (integer && expr.overflowStrategy == OverflowStrategy.THROWING) ||
            (integer && (expr.op == TokenKind.DIV || expr.op == TokenKind.DIV_ASSIGN ||
                expr.op == TokenKind.MOD || expr.op == TokenKind.MOD_ASSIGN)) ||
            expr.op == TokenKind.LSHIFT || expr.op == TokenKind.LSHIFT_ASSIGN ||
            expr.op == TokenKind.RSHIFT || expr.op == TokenKind.RSHIFT_ASSIGN
    }

    private func IsNonZeroIntLiteral(expr: Expr): Bool {
        if (let Some(paren) <- (expr as ParenExpr)) {
            return if (let Some(inner) <- paren.expr) { IsNonZeroIntLiteral(inner) } else { false }
        }
        if (let Some(unary) <- (expr as UnaryExpr)) {
            if (unary.op == TokenKind.SUB) {
                return if (let Some(inner) <- unary.expr) { IsNonZeroIntLiteral(inner) } else { false }
            }
            return false
        }
        if (let Some(lit) <- (expr as LitConstExpr)) {
            if (lit.kind != LitConstKind.INTEGER) { return false }
            let raw = lit.stringValue
            var start: Int64 = 0
            if (raw.size >= 2 && raw[0] == b'0' &&
                (raw[1] == b'x' || raw[1] == b'X' || raw[1] == b'b' || raw[1] == b'B' ||
                 raw[1] == b'o' || raw[1] == b'O')) {
                start = 2
            }
            var idx = start
            while (idx < raw.size) {
                let c = raw[idx]
                if (c == b'i' || c == b'u') { break }
                if (c != b'0' && c != b'_') { return true }
                idx++
            }
        }
        return false
    }

    // The generated default-parameter function owns a clone of this expression, so
    // the source node is marked UNREACHABLE and that function is skipped as an
    // implicit member. The source node is therefore the one place to check it. It
    // runs before the body, so an exit inside it must not affect the body's flow.
    func CheckInitInDefaultValue(assignment: Expr): Unit {
        let entry = SaveFlow()
        let exitCount = flowExits.size
        try {
            CheckReachableInitInExpr(assignment)
        } finally {
            while (flowExits.size > exitCount) { flowExits.remove(at: flowExits.size - 1) }
            RestoreFlow(entry)
        }
    }

    func CheckInitInExpr(expr: Expr): Bool {
        if (expr.TestAttr(Attribute.UNREACHABLE)) {
            CheckLetFlagsInUnreachable(expr)
            return true
        }
        return CheckReachableInitInExpr(expr)
    }

    private func CheckReachableInitInExpr(expr: Expr): Bool {
        if (!flowReachable) {
            CheckLetFlagsInUnreachable(expr)
            return true
        }
        if (let Some(desugar) <- expr.desugarExpr) {
            return CheckInitInExpr(desugar)
        }
        let result = CheckInitInExprImpl(expr)
        // These operations can leave through an exception edge after their
        // operands have been evaluated. A plain local store is not such an edge.
        var mayThrow = expr.astKind == ASTKind.CALL_EXPR ||
            expr.astKind == ASTKind.ARRAY_EXPR || expr.astKind == ASTKind.ARRAY_LIT ||
            expr.astKind == ASTKind.SPAWN_EXPR || expr.astKind == ASTKind.PERFORM_EXPR ||
            expr.astKind == ASTKind.RESUME_EXPR || expr.astKind == ASTKind.SYNCHRONIZED_EXPR
        if (let Some(subscript) <- (expr as SubscriptExpr)) { mayThrow = !subscript.isTupleAccess }
        if (let Some(conv) <- (expr as TypeConvExpr)) {
            if (let Some(ty) <- conv.GetTy()) {
                mayThrow = !(ty.IsInteger() && conv.overflowStrategy != OverflowStrategy.THROWING)
            }
        }
        if (let Some(interpolation) <- (expr as InterpolationExpr)) {
            if (let Some(block) <- interpolation.block) {
                if (let Some(ty) <- block.GetTy()) {
                    // AfterTypeCheck creates the implicit conversion call only
                    // after initialization checking. Record it after this part's
                    // evaluation, before a later part can initialize a variable.
                    // Primitive and String appends do not call user ToString.
                    mayThrow = !ty.IsPrimitive() && !ty.IsString()
                }
            }
        }
        if (let Some(range) <- (expr as RangeExpr)) {
            if (let Some(step) <- range.stepExpr) {
                // DesugarRangeExpr emits Range.init after initialization checking;
                // a zero step throws IllegalArgumentException at runtime.
                mayThrow = !IsNonZeroIntLiteral(step)
            }
        }
        if (mayThrow) { RecordFlowExit(expr, exceptional: true, terminates: false) }
        if (let Some(overloadable) <- (expr as OverloadableExpr)) {
            if (expr.astKind != ASTKind.ASSIGN_EXPR && OverloadableMayThrow(overloadable)) {
                RecordFlowExit(expr, exceptional: true, terminates: false)
            }
        }
        if (expr.IsReferenceExpr() && !expr.TestAttr(Attribute.LEFT_VALUE)) {
            if (let Some(target) <- expr.GetTarget()) {
                if (target.astKind == ASTKind.PROP_DECL) {
                    RecordFlowExit(expr, exceptional: true, terminates: false)
                }
            }
        }
        return result
    }

    private func CheckCallOperands(call: CallExpr): Bool {
        let args = call.desugarArgs
        func checkArgument(i: Int64): Bool {
            if (let Some(values) <- args) {
                let argument = values[i] ?? return false
                return CheckExprOption(argument.expr)
            }
            return CheckExprOption(call.args[i].expr)
        }
        var count = args?.size ?? call.args.size
        var result = true
        if (IsOrdinaryAssignmentCall(call)) {
            if (count > 0) {
                count--
                result = checkArgument(count)
            } else {
                result = false
            }
        }
        result = CheckExprOption(call.baseFunc) && result
        for (i in 0..count) { result = checkArgument(i) && result }
        return result
    }

    private func CheckInitInExprImpl(expr: Expr): Bool {
        return match (expr.astKind) {
            case ASTKind.REF_EXPR =>
                if (let Some(refExpr) <- (expr as RefExpr)) { CheckInitInRefExpr(refExpr) } else { true }
            case ASTKind.MEMBER_ACCESS =>
                if (let Some(member) <- (expr as MemberAccess)) { CheckInitInMemberAccess(member) } else { true }
            case ASTKind.ASSIGN_EXPR =>
                if (let Some(assign) <- (expr as AssignExpr)) { CheckInitInAssignExpr(assign) } else { true }
            case ASTKind.RETURN_EXPR =>
                if (let Some(ret) <- (expr as ReturnExpr)) {
                    let returnResult = CheckExprOption(ret.expr)
                    UpdateScopeStatus(ret)
                    RecordFlowExit(ret)
                    returnResult
                } else { true }
            case ASTKind.TRY_EXPR =>
                if (let Some(tryExpr) <- (expr as TryExpr)) { CheckInitInTryExpr(tryExpr) } else { true }
            case ASTKind.MATCH_EXPR =>
                if (let Some(matchExpr) <- (expr as MatchExpr)) { CheckInitInMatchExpr(matchExpr) } else { true }
            case ASTKind.FOR_IN_EXPR =>
                if (let Some(forIn) <- (expr as ForInExpr)) { CheckInitInForInExpr(forIn) } else { true }
            case ASTKind.IF_EXPR =>
                if (let Some(ifExpr) <- (expr as IfExpr)) { CheckInitInIfExpr(ifExpr) } else { true }
            case ASTKind.WHILE_EXPR =>
                if (let Some(whileExpr) <- (expr as WhileExpr)) { CheckInitInWhileExpr(whileExpr) } else { true }
            case ASTKind.DO_WHILE_EXPR =>
                if (let Some(doWhile) <- (expr as DoWhileExpr)) {
                    CheckInitInDoWhileExpr(doWhile)
                } else { true }
            case ASTKind.INC_OR_DEC_EXPR =>
                if (let Some(incOrDec) <- (expr as IncOrDecExpr)) {
                    if (let Some(inner) <- incOrDec.expr) {
                        CheckLetFlag(incOrDec, inner)
                        CheckInitInExpr(inner)
                    }
                    true
                } else { true }
            case ASTKind.UNARY_EXPR =>
                if (let Some(unary) <- (expr as UnaryExpr)) { CheckExprOption(unary.expr) } else { true }
            case ASTKind.BINARY_EXPR =>
                if (let Some(binary) <- (expr as BinaryExpr)) { CheckInitInBinaryExpr(binary) } else { true }
            case ASTKind.RANGE_EXPR =>
                if (let Some(range) <- (expr as RangeExpr)) {
                    var result = CheckExprOption(range.startExpr)
                    result = CheckExprOption(range.stopExpr) && result
                    result = CheckExprOption(range.stepExpr) && result
                    result
                } else { true }
            case ASTKind.SUBSCRIPT_EXPR =>
                if (let Some(subscript) <- (expr as SubscriptExpr)) {
                    var result = CheckExprOption(subscript.baseExpr)
                    for (indexExpr in subscript.indexExprs) {
                        result = CheckInitInExpr(indexExpr) && result
                    }
                    result
                } else { true }
            case ASTKind.CALL_EXPR =>
                if (let Some(call) <- (expr as CallExpr)) {
                    let result = CheckCallOperands(call)
                    if (let Some(uninitDecls) <- currentDelegatingCtorUninitDecls) {
                        if (let Some(baseExpr) <- call.baseFunc &&
                            let Some(baseRef) <- (baseExpr as RefExpr) && baseRef.isThis) {
                            for (decl in uninitDecls) {
                                decl.EnableAttr(Attribute.INITIALIZED)
                            }
                        }
                    }
                    result
                } else { true }
            case ASTKind.PAREN_EXPR =>
                if (let Some(paren) <- (expr as ParenExpr)) { CheckExprOption(paren.expr) } else { true }
            case ASTKind.LAMBDA_EXPR =>
                if (let Some(lambda) <- (expr as LambdaExpr)) {
                    if (let Some(body) <- lambda.funcBody) {
                        CheckInitInFuncBody(body)
                    }
                    true
                } else { true }
            case ASTKind.ARRAY_LIT =>
                if (let Some(arrayLit) <- (expr as ArrayLit)) {
                    var result = true
                    for (child in arrayLit.children) {
                        result = CheckInitInExpr(child) && result
                    }
                    result
                } else { true }
            case ASTKind.ARRAY_EXPR =>
                if (let Some(arrayExpr) <- (expr as ArrayExpr)) {
                    var result = true
                    for (arg in arrayExpr.args) {
                        result = CheckExprOption(arg.expr) && result
                    }
                    result
                } else { true }
            case ASTKind.POINTER_EXPR =>
                if (let Some(pointer) <- (expr as PointerExpr)) {
                    if (let Some(arg) <- pointer.arg) {
                        CheckExprOption(arg.expr)
                    } else { true }
                } else { true }
            case ASTKind.TUPLE_LIT =>
                if (let Some(tuple) <- (expr as TupleLit)) {
                    var result = true
                    for (child in tuple.children) {
                        result = CheckInitInExpr(child) && result
                    }
                    result
                } else { true }
            case ASTKind.TYPE_CONV_EXPR =>
                if (let Some(conv) <- (expr as TypeConvExpr)) { CheckExprOption(conv.expr) } else { true }
            case ASTKind.IF_AVAILABLE_EXPR =>
                if (let Some(ifAvailable) <- (expr as IfAvailableExpr)) {
                    var result = true
                    if (let Some(arg) <- ifAvailable.GetArg()) {
                        result = CheckExprOption(arg.expr) && result
                    }
                    if (let Some(lambda) <- ifAvailable.GetLambda1()) {
                        result = CheckInitInExpr(lambda) && result
                    }
                    if (let Some(lambda) <- ifAvailable.GetLambda2()) {
                        result = CheckInitInExpr(lambda) && result
                    }
                    result
                } else { true }
            case ASTKind.LIT_CONST_EXPR =>
                if (let Some(lit) <- (expr as LitConstExpr)) {
                    if (let Some(strInterp) <- lit.siExpr) {
                        var result = true
                        for (partExpr in strInterp.strPartExprs) {
                            result = CheckInitInExpr(partExpr) && result
                        }
                        result
                    } else { true }
                } else { true }
            case ASTKind.THROW_EXPR =>
                if (let Some(throwExpr) <- (expr as ThrowExpr)) {
                    let throwResult = CheckExprOption(throwExpr.expr)
                    UpdateScopeStatus(throwExpr)
                    RecordFlowExit(throwExpr, exceptional: true)
                    throwResult
                } else { true }
            case ASTKind.JUMP_EXPR =>
                UpdateScopeStatus(expr)
                RecordFlowExit(expr)
                true
            case ASTKind.PERFORM_EXPR =>
                if (let Some(perform) <- (expr as PerformExpr)) { CheckExprOption(perform.expr) } else { true }
            case ASTKind.RESUME_EXPR =>
                if (let Some(resume) <- (expr as ResumeExpr)) {
                    var result = CheckExprOption(resume.withExpr)
                    result = CheckExprOption(resume.throwingExpr) && result
                    result
                } else { true }
            case ASTKind.LET_PATTERN_DESTRUCTOR =>
                if (let Some(letPattern) <- (expr as LetPatternDestructor)) {
                    var result = CheckExprOption(letPattern.initializer)
                    for (pattern in letPattern.patterns) {
                        result = CheckInitInPattern(pattern) && result
                    }
                    result
                } else { true }
            case ASTKind.INTERPOLATION_EXPR =>
                if (let Some(interpolation) <- (expr as InterpolationExpr)) { CheckBlockOption(interpolation.block) } else { true }
            case ASTKind.BLOCK =>
                CheckInitialization(expr)
                true
            case ASTKind.SPAWN_EXPR =>
                if (let Some(spawnExpr) <- (expr as SpawnExpr)) {
                    var result = CheckExprOption(spawnExpr.task)
                    result = CheckExprOption(spawnExpr.arg) && result
                    result
                } else { true }
            case ASTKind.SYNCHRONIZED_EXPR =>
                if (let Some(sync) <- (expr as SynchronizedExpr)) {
                    var result = CheckExprOption(sync.mutex)
                    CheckBlockOption(sync.body)
                    result
                } else { true }
            case ASTKind.EXCLAVE_EXPR =>
                CheckBlockOption((expr as ExclaveExpr).flatMap({ ex => ex.body }))
            case ASTKind.INLINE_ASM_EXPR =>
                if (let Some(asmExpr) <- (expr as InlineAsmExpr)) {
                    var result = true
                    for (op in asmExpr.operands) {
                        if (let Some(inE) <- op.inExpr) {
                            result = CheckExprOption(Some(inE)) && result
                        }
                    }
                    for (op in asmExpr.operands) {
                        if (let Some(outE) <- op.OutputExpr()) {
                            if (let Some(target) <- outE.GetTarget()) {
                                if (target.TestAttr(Attribute.INITIALIZATION_CHECKED) &&
                                    !IsInDifferentFunction(asmExpr, target)) {
                                    UpdateInitializationStatus(target)
                                }
                                target.EnableAttr(Attribute.INITIALIZED)
                            }
                        }
                    }
                    if (asmExpr.HasOption(ASM_OPT_NORETURN)) {
                        UpdateScopeStatus(asmExpr)
                        RecordFlowExit(asmExpr)
                    }
                    result
                } else { true }
            case ASTKind.IS_EXPR =>
                if (let Some(isExpr) <- (expr as IsExpr)) { CheckExprOption(isExpr.leftExpr) } else { true }
            case ASTKind.AS_EXPR =>
                if (let Some(asExpr) <- (expr as AsExpr)) { CheckExprOption(asExpr.leftExpr) } else { true }
            case _ => true
        }
    }

    func CheckInitInPattern(pattern: Pattern): Bool {
        return match (pattern.astKind) {
            case ASTKind.VAR_PATTERN =>
                if (let Some(varPattern) <- (pattern as VarPattern)) {
                    if (let Some(varDecl) <- varPattern.varDecl) {
                        varDecl.EnableAttr(Attribute.INITIALIZED)
                    }
                }
                true
            case ASTKind.TUPLE_PATTERN =>
                if (let Some(tuple) <- (pattern as TuplePattern)) {
                    var result = true
                    for (child in tuple.patterns) {
                        result = CheckInitInPattern(child) && result
                    }
                    result
                } else { true }
            case ASTKind.ENUM_PATTERN =>
                if (let Some(enumPattern) <- (pattern as EnumPattern)) {
                    var result = true
                    for (child in enumPattern.patterns) {
                        result = CheckInitInPattern(child) && result
                    }
                    result
                } else { true }
            case ASTKind.VAR_OR_ENUM_PATTERN =>
                if (let Some(varOrEnum) <- (pattern as VarOrEnumPattern)) { CheckPatternOption(varOrEnum.pattern) } else { true }
            case ASTKind.TYPE_PATTERN =>
                if (let Some(typePattern) <- (pattern as TypePattern)) { CheckPatternOption(typePattern.pattern) } else { true }
            case ASTKind.EXCEPT_TYPE_PATTERN =>
                if (let Some(exceptType) <- (pattern as ExceptTypePattern)) { CheckPatternOption(exceptType.pattern) } else { true }
            case ASTKind.COMMAND_TYPE_PATTERN =>
                if (let Some(commandType) <- (pattern as CommandTypePattern)) { CheckPatternOption(commandType.pattern) } else { true }
            case ASTKind.CONST_PATTERN =>
                if (let Some(constPattern) <- (pattern as ConstPattern)) { CheckExprOption(constPattern.literal) } else { true }
            case _ => true
        }
    }
}
