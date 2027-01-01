package cjcj::parse

import std.collection.*
import cjcj::lex.{TokenStream, TokenView}
import cjcj::ast.MacroExpandDecl as AstMacroExpandDecl
import cjcj::ast.ExprKind as AstExprKind
import cjcj::ast.FuncBody as AstFuncBody
import cjcj::ast.FuncParamList as AstFuncParamList
import cjcj::ast.MacroInvocation as AstMacroInvocation
import cjcj::ast.VarDecl as AstVarDecl
import cjcj::ast.{ASTCloner, CopyBasicInfo, CreateBlock, CreateFuncBody, CreateFuncParam, CreateLambdaExpr,
    SetIsClonedSourceCode}
import cjcj::utils.IF_AVAILABLE

// Precedence-only operators have a zero position and empty spelling.
let INITIAL_DOT = TokenStream("", 0).synthetic(TokenKind.DOT, "", INVALID_POSITION, INVALID_POSITION)
private let INITIAL_RANGE = TokenStream("", 0).synthetic(TokenKind.RANGEOP, "", INVALID_POSITION, INVALID_POSITION)
private let MINUS_NEWLINE = [TokenKind.SUB, TokenKind.NL]
private let NOT_NEWLINE = [TokenKind.NOT, TokenKind.NL]
private let OPTIONAL_DOT = [TokenKind.QUEST, TokenKind.DOT]
private let OPTIONAL_CALL = [TokenKind.QUEST, TokenKind.LPAREN]
private let OPTIONAL_INDEX = [TokenKind.QUEST, TokenKind.LSQUARE]
private let OPTIONAL_CLOSURE = [TokenKind.QUEST, TokenKind.LCURL]

private let G_NO_NEED_SEMI_EXPR_LIST: Array<ASTKind> = [
    ASTKind.THROW_EXPR, ASTKind.RETURN_EXPR, ASTKind.ASSIGN_EXPR, ASTKind.UNARY_EXPR, ASTKind.SPAWN_EXPR,
    ASTKind.IF_EXPR, ASTKind.TRY_EXPR, ASTKind.FOR_IN_EXPR, ASTKind.WHILE_EXPR
]

private func CreateLambdaFromBlock(block: Block, expr: Expr, paramList: FuncParamList): LambdaExpr {
    let paramLists = ArrayList<FuncParamList>()
    paramList.begin = expr.begin
    paramList.end = expr.end
    paramLists.add(paramList)
    let funcBody = CreateFuncBody(paramLists, None, block, None)
    let lambda = CreateLambdaExpr(funcBody)
    lambda.begin = expr.begin
    lambda.end = expr.end
    return lambda
}

private func CloneSource<T>(node: T): T where T <: Node {
    return (ASTCloner.Clone(node, SetIsClonedSourceCode) as T) ??
        throw IllegalStateException("AST clone changed the source node type")
}

private func CreateHandlerLambda(handler: Handler): Option<LambdaExpr> {
    let rawPattern = handler.commandPattern ?? return None
    let command = (rawPattern as CommandTypePattern) ?? return None
    if (command.isBroken || command.types.isEmpty() || command.types[0].isBroken) { return None }
    let pattern = command.pattern ?? return None
    let block = handler.block ?? return None
    let name = if (let Some(variable) <- (pattern as VarPattern) && let Some(decl) <- variable.varDecl) {
        decl.identifier.Val()
    } else {
        "_"
    }
    let ty = command.types[0]
    let clonedType = (ASTCloner.Clone(ty) as Type) ?? throw IllegalStateException("Expected a cloned command type")
    let param = CreateFuncParam(name, clonedType, None, ty.GetTy())
    CopyBasicInfo(pattern, param)
    let paramList = FuncParamList()
    paramList.params.add(param)
    return Some(CreateLambdaFromBlock(CloneSource(block), block, paramList))
}

private func DesugarTry(expr: TryExpr): Unit {
    if (expr.handlers.isEmpty()) { return }
    let tryBlock = expr.tryBlock ?? throw IllegalStateException("Expected a block for a valid try expression")
    let lambdaBlock = if (expr.catchBlocks.isEmpty()) {
        CloneSource(tryBlock)
    } else {
        let tryWithoutHandle = CloneSource(expr)
        tryWithoutHandle.handlers.clear()
        tryWithoutHandle.finallyBlock = None
        if (let Some(ty) <- expr.GetTy()) {
            tryWithoutHandle.SetTy(ty)
        }
        CreateBlock(ArrayList<Node>([tryWithoutHandle]))
    }
    expr.tryLambda = CreateLambdaFromBlock(lambdaBlock, tryBlock, FuncParamList())

    for (handler in expr.handlers) {
        if (let Some(lambda) <- CreateHandlerLambda(handler)) {
            handler.desugaredLambda = lambda
        } else {
            expr.hasBroken = true
            return
        }
    }
    if (let Some(block) <- expr.finallyBlock) {
        expr.finallyLambda = CreateLambdaFromBlock(CloneSource(block), block, FuncParamList())
    }
}

extend Parser {
    func TypeArgsMaybeConfusedWithExprWithComma(typeArgs: ArrayList<Type>): Bool {
        return typeArgs.size > 1 && TypesMaybeConfusedWithExprWithComma(typeArgs)
    }

    func TypesMaybeConfusedWithExprWithComma(types: ArrayList<Type>): Bool {
        for (ty in types) {
            if (!TypeMaybeConfusedWithExprWithComma(ty)) { return false }
        }
        return true
    }

    private func TypeMaybeConfusedWithExprWithComma(ty: Type): Bool {
        match (ty) {
            case tuple: TupleType => TypesMaybeConfusedWithExprWithComma(tuple.fieldTypes)
            case paren: ParenType =>
                let inner = paren.innerType ?? return false
                TypeMaybeConfusedWithExprWithComma(inner)
            case _: RefType | _: QualifiedType => TypesMaybeConfusedWithExprWithComma(ty.GetTypeArgs())
            case _ => false
        }
    }

    func IsLegFollowForGenArgInExprWithComma(ek: ExprKind): Bool {
        let (_, closing) = LookupExprsFollowedCommas(ek) ?? return false
        if (Seeing(closing)) { return true }
        if (newlineSkipped && SeeingAny(
            [TokenKind.LCURL, TokenKind.QUEST, TokenKind.LPAREN, TokenKind.LSQUARE, TokenKind.SUB])) {
            return false
        }
        return SeeingAny([TokenKind.LPAREN, TokenKind.LSQUARE, TokenKind.COMMA, TokenKind.DOT, TokenKind.LCURL]) ||
            CombinedKind().isSome() || Precedence(PeekView().kind) != INVALID_PRECEDENCE
    }

    public func ParseExprLibast(): Expr { return ParseExpr(ExprKind.UNKNOWN_EXPR) }

    public func ParseExpr(): Expr {
        return ParseExpr(ExprKind.ALL)
    }

    func ParseExpr(ek: ExprKind): Expr {
        if (ExprKindEquals(ek, ExprKind.UNKNOWN_EXPR) && Seeing(TokenKind.LET)) {
            return ParseLetPattern(ek)
        }
        let ret = if (ExprKindEquals(ek, ExprKind.INDEX_EXPR)) {
            ParseIndexAccess()
        } else if (enableCustomAnno && SeeingIfAvailable()) {
            ParseIfAvailable()
        } else if (ExprKindEquals(ek, ExprKind.VAR_INIT)) {
            let expr = ParseExpr(INITIAL_DOT)
            if (expr.astKind == ASTKind.ASSIGN_EXPR) {
                DiagCannotHaveAssignmentInInit(expr)
            }
            expr
        } else {
            ParseExpr(INITIAL_DOT, ek: ek)
        }
        if (!SeeingExprOperator() && !ExprKindEquals(ek, ExprKind.EXPR_IN_TUPLE) &&
            !ExprKindEquals(ek, ExprKind.EXPR_IN_IF_COND_TUPLE) &&
            !ExprKindEquals(ek, ExprKind.EXPR_IN_WHILE_COND_TUPLE)) {
            CheckWildcardInExpr(ret)
        }
        if (Seeing(TokenKind.SEMI) && !G_NO_NEED_SEMI_EXPR_LIST.contains(ret.astKind)) {
            ret.hasSemi = true
            ret.semiPos = PeekView().Begin()
        }
        if (let Some(macroExpr) <- (ret as MacroExpandExpr)) {
            macroExpr.invocation.scopeKind = None
            macroExpr.invocation.exprKind = Some(match (ek) {
                case ExprKind.ALL => AstExprKind.ALL
                case ExprKind.VAR_INIT => AstExprKind.VAR_INIT
                case ExprKind.INDEX_EXPR => AstExprKind.INDEX_EXPR
                case ExprKind.IF_COND_EXPR => AstExprKind.IF_COND_EXPR
                case ExprKind.WHILE_COND_EXPR => AstExprKind.WHILE_COND_EXPR
                case ExprKind.LET_PATTERN => AstExprKind.LET_PATTERN
                case ExprKind.LEFT_EXPR => AstExprKind.LEFT_EXPR
                case ExprKind.EXPR_IN_TUPLE => AstExprKind.EXPR_IN_TUPLE
                case ExprKind.EXPR_IN_IF_COND_TUPLE => AstExprKind.EXPR_IN_IF_COND_TUPLE
                case ExprKind.EXPR_IN_WHILE_COND_TUPLE => AstExprKind.EXPR_IN_WHILE_COND_TUPLE
                case ExprKind.EXPR_IN_ARRAY => AstExprKind.EXPR_IN_ARRAY
                case ExprKind.EXPR_IN_CALLSUFFIX => AstExprKind.EXPR_IN_CALLSUFFIX
                case ExprKind.EXPR_IN_ANNOTATION => AstExprKind.EXPR_IN_ANNOTATION
                case ExprKind.UNKNOWN_EXPR => AstExprKind.UNKNOWN_EXPR
            })
        }
        if (SeeingFakeOperator()) {
            DiagExpecetedOpeOrEnd()
            ConsumeUntilAny([TokenKind.NL])
        }
        return ret
    }

    func ParseUnaryExpr(ek: ExprKind): Expr {
        if (Seeing(MINUS_NEWLINE, skipNewline: false) || Seeing(NOT_NEWLINE, skipNewline: false)) {
            DiagExpectedNoNewLine()
            return InvalidExpr(PeekView().Begin())
        }
        if (Seeing(TokenKind.NOT) || Seeing(TokenKind.SUB)) {
            let op = PeekView()
            Next()
            let unary = UnaryExpr()
            try (cs = ChainScope(this, unary)) {
                unary.op = op.kind
                unary.operatorPos = op.Begin()
                unary.begin = op.Begin()
                let child = ParseUnaryExpr(RemoveParsingIfCondExpr(ek))
                if (op.kind == TokenKind.SUB && let Some(lit) <- (child as LitConstExpr) &&
                    (lit.kind == LitConstKind.INTEGER || lit.kind == LitConstKind.FLOAT) &&
                    !lit.stringValue.isEmpty() && lit.stringValue[0] != b'-') {
                    lit.stringValue = "-" + lit.stringValue
                    lit.rawString = lit.stringValue
                    lit.begin = op.Begin()
                    return lit
                }
                unary.expr = child
                unary.end = child.end
            }
            return unary
        }
        return ParseBaseExpr(ParseAtom(ek), ek)
    }

    func RemoveParsingIfCondExpr(ek: ExprKind): ExprKind {
        return if (IsConditionExpr(ek)) { ExprKind.ALL } else { ek }
    }

    private func IsNeedToCreateOptionalChain(token: TokenKind, expr: Expr): Bool {
        if (!IsAssignment(token) && expr.hasQuestSuffix) { return true }
        if (let Some(incDec) <- (expr as IncOrDecExpr) && let Some(inner) <- incDec.expr) {
            return inner.hasQuestSuffix
        }
        return false
    }

    private func GetExprOperator(): TokenView {
        let token = PeekView()
        if (let Some(kind) <- CombinedKind()) { return CombinedView(kind) }
        return token
    }

    private func SkipExprOperator(): Unit {
        PeekView()
        if (let Some(combined) <- CombinedKind()) {
            var skipCount = Len(combined)
            var skippedToken = PeekView()
            while (skipCount > 0) {
                Next()
                skipCount--
                if (skipCount > 0) {
                    skippedToken = lastView
                }
            }
            lastView = skippedToken
            lastView.kind = TokenKind.SENTINEL
            return
        }
        Next()
    }

    private func MakeOperatorExpr(leftExpr: Expr, operatorToken: TokenView): Expr {
        if (operatorToken.kind == TokenKind.IS) {
            let isExpr = IsExpr()
            SpreadAttrAndConsume(leftExpr, isExpr, [])
            if (leftExpr.astKind == ASTKind.IS_EXPR || leftExpr.astKind == ASTKind.AS_EXPR) {
                DiagChainedAsExpr(leftExpr, operatorToken.materialize())
            }
            isExpr.begin = leftExpr.begin
            isExpr.isPos = operatorToken.Begin()
            isExpr.leftExpr = leftExpr
            return isExpr
        } else if (operatorToken.kind == TokenKind.AS) {
            let asExpr = AsExpr()
            SpreadAttrAndConsume(leftExpr, asExpr, [])
            if (leftExpr.astKind == ASTKind.IS_EXPR || leftExpr.astKind == ASTKind.AS_EXPR) {
                DiagChainedAsExpr(leftExpr, operatorToken.materialize())
            }
            asExpr.begin = leftExpr.begin
            asExpr.asPos = operatorToken.Begin()
            asExpr.leftExpr = leftExpr
            return asExpr
        } else if (operatorToken.kind == TokenKind.RANGEOP || operatorToken.kind == TokenKind.CLOSEDRANGEOP) {
            let rangeExpr = RangeExpr()
            SpreadAttrAndConsume(leftExpr, rangeExpr, [])
            rangeExpr.begin = leftExpr.begin
            rangeExpr.isClosed = operatorToken.kind == TokenKind.CLOSEDRANGEOP
            rangeExpr.rangePos = operatorToken.Begin()
            rangeExpr.startExpr = leftExpr
            return rangeExpr
        } else if (IsAssignment(operatorToken.kind)) {
            let assignExpr = AssignExpr()
            SpreadAttrAndConsume(leftExpr, assignExpr, [])
            assignExpr.begin = leftExpr.begin
            assignExpr.hasQuestSuffix = leftExpr.hasQuestSuffix
            assignExpr.leftValue = leftExpr
            assignExpr.assignPos = operatorToken.Begin()
            assignExpr.op = operatorToken.kind
            assignExpr.isCompound = operatorToken.kind != TokenKind.ASSIGN
            return assignExpr
        }
        let binaryExpr = BinaryExpr()
        SpreadAttrAndConsume(leftExpr, binaryExpr, [])
        binaryExpr.begin = leftExpr.begin
        binaryExpr.op = operatorToken.kind
        binaryExpr.operatorPos = operatorToken.Begin()
        binaryExpr.leftExpr = leftExpr
        return binaryExpr
    }

    func ParseBaseExpr(expr: Expr, ek: ExprKind): Expr {
        return ParseBaseExpr(Some(expr), ek)
    }

    func ParseBaseExpr(expr: Option<Expr>, ek: ExprKind): Expr {
        var base = match (expr) {
            case Some(initial) => initial
            case None where Seeing(TokenKind.SUB) || Seeing(TokenKind.NOT) => return ParseUnaryExpr(ek)
            case None => ParseAtom(ek)
        }
        if (base.astKind == ASTKind.JUMP_EXPR) {
            return base
        }
        var hasQuestSuffix = false
        while (true) {
            if (newlineSkipped && !Seeing(TokenKind.DOT)) {
                break
            }
            if (!newlineSkipped && SeeingOptionalSuffix()) {
                base = ParseQuestSuffixExpr(base)
                hasQuestSuffix = true
            } else if (Seeing(TokenKind.QUEST) && !SeeingCombinator([TokenKind.QUEST, TokenKind.QUEST])) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_character_after, PeekView().Begin(),
                    "'.', '(', '[', '{' or '?'", PeekView().Value()).Emit()
                break
            }
            if (!newlineSkipped && Skip(TokenKind.LPAREN)) {
                base = ParseCallExpr(base)
                continue
            }
            if (Skip(TokenKind.DOT)) {
                base = ParseMemberAccess(base, ek)
                continue
            }
            if (!newlineSkipped && Skip(TokenKind.LSQUARE)) {
                base = ParseSubscriptExpr(base)
                continue
            }
            if (!newlineSkipped && SeeingTrailingClosure(base)) {
                base = ParseTrailingClosureExpr(base)
                continue
            }
            break
        }
        if (hasQuestSuffix) {
            base.hasQuestSuffix = true
        }
        base = ParseIncOrDec(base)
        if (IsNeedToCreateOptionalChain(GetExprOperator().kind, base)) {
            let chain = OptionalChainExpr()
            chain.expr = base
            chain.begin = base.begin
            chain.end = base.end
            base = chain
        }
        return base
    }

    func ParseCallExpr(baseExpr: Expr): Expr {
        let callExpr = CallExpr()
        try (cs = ChainScope(this, callExpr)) {
            callExpr.begin = baseExpr.begin
            callExpr.leftParenPos = lastView.Begin()
            baseExpr.isBaseFunc = true
            callExpr.baseFunc = baseExpr
            ParseZeroOrMoreSepTrailing(
                { pos: Position => callExpr.args[callExpr.args.size - 1].commaPos = pos },
                { => callExpr.args.add(ParseFuncArg()) },
                TokenKind.RPAREN)
            let closed = Skip(TokenKind.RPAREN)
            if (!closed && !callExpr.TestAttr(Attribute.HAS_BROKEN)) {
                callExpr.EnableAttr(Attribute.HAS_BROKEN)
                DiagExpectedRightDelimiter("(", callExpr.leftParenPos)
            }
            callExpr.rightParenPos = lastView.Begin()
            callExpr.end = lastView.End()
            if (closed && !newlineSkipped) {
                callExpr.modal = ParseLocalModeSuffix(receiverOrCall: true)
                if (let Some(modal) <- callExpr.modal) {
                    callExpr.end = modal.end
                }
            }
        }
        return callExpr
    }

    func ParseSubscriptExpr(baseExpr: Expr): Expr {
        let ret = SubscriptExpr()
        try (cs = ChainScope(this, ret)) {
            ret.begin = baseExpr.begin
            ret.leftParenPos = lastView.Begin()
            ret.baseExpr = baseExpr
            do {
                if (lastView.kind == TokenKind.COMMA) {
                    ret.commaPos.add(lastView.Begin())
                }
                ret.indexExprs.add(ParseExpr(ExprKind.INDEX_EXPR))
            } while (Skip(TokenKind.COMMA))
            if (!Skip(TokenKind.RSQUARE)) {
                DiagExpectedRightDelimiter("[", ret.leftParenPos)
                ret.hasBroken = true
            }
            ret.rightParenPos = lastView.Begin()
            ret.end = lastView.End()
        }
        return ret
    }

    func ParseMemberAccess(baseExpr: Expr, ek: ExprKind): MemberAccess {
        let ret = MemberAccess()
        try (cs = ChainScope(this, ret)) {
            ret.begin = baseExpr.begin
            ret.baseExpr = baseExpr
            ret.dotPos = lastView.Begin()
            ret.field = ExpectIdentifierWithPos(ret)
            if (Seeing(TokenKind.LT)) {
                let leftAnglePos = PeekView().Begin()
                let scope = ParserScope(this)
                Next()
                diag.Prepare()
                let parsed = ParseTypeArguments(ek)
                if (parsed[0]) {
                    for (ty in parsed[1]) { ret.typeArguments.add(ty) }
                    diag.Commit()
                } else {
                    diag.ClearTransaction()
                    scope.ResetParserScope()
                    ret.leftAnglePos = INVALID_POSITION
                    ret.rightAnglePos = INVALID_POSITION
                    GetMemberAccessEndPos(ret)
                    return ret
                }
                ret.leftAnglePos = leftAnglePos
                ret.rightAnglePos = lastView.Begin()
            }
            GetMemberAccessEndPos(ret)
        }
        return ret
    }

    private func ParseIncOrDec(baseExpr: Expr): Expr {
        var base = baseExpr
        while ((Seeing(TokenKind.INCR) || Seeing(TokenKind.DECR)) && !newlineSkipped) {
            let validSuffix = [ASTKind.REF_EXPR, ASTKind.MEMBER_ACCESS, ASTKind.SUBSCRIPT_EXPR]
            if (!validSuffix.contains(base.astKind) && !base.TestAttr(Attribute.HAS_BROKEN) &&
                !base.TestAttr(Attribute.IS_BROKEN)) {
                base.EnableAttr(Attribute.HAS_BROKEN)
                DiagInvalidIncreExpr(base)
            }
            let op = PeekView()
            let incOrDec = IncOrDecExpr()
            SpreadAttrAndConsume(base, incOrDec, [])
            incOrDec.begin = base.begin
            incOrDec.expr = base
            incOrDec.op = op.kind
            Next()
            incOrDec.begin = base.begin
            incOrDec.operatorPos = op.Begin()
            incOrDec.end = op.End()
            base = incOrDec
        }
        return base
    }

    private func CheckBaseOfTrailingClosureExpr(baseExpr: Expr): Unit {
        if (baseExpr.TestAttr(Attribute.IS_BROKEN)) {
            return
        }
        if (![ASTKind.MACRO_EXPAND_EXPR, ASTKind.ARRAY_EXPR, ASTKind.OPTIONAL_EXPR, ASTKind.CALL_EXPR,
            ASTKind.REF_EXPR, ASTKind.MEMBER_ACCESS].contains(baseExpr.astKind)) {
            ParseDiagnoseRefactor(DiagKindRefactor.parse_trailing_closure_only_follow_name, baseExpr).Emit()
        }
        if (let Some(call) <- (baseExpr as CallExpr) && let Some(baseFunc) <- call.baseFunc) {
            if (baseFunc.TestAttr(Attribute.IS_BROKEN)) {
                return
            }
            if (![ASTKind.MEMBER_ACCESS, ASTKind.REF_EXPR, ASTKind.OPTIONAL_EXPR].contains(baseFunc.astKind)) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_trailing_closure_only_follow_name, baseExpr).Emit()
            }
        }
    }

    func SeeingTrailingClosure(baseExpr: Expr): Bool {
        if (Seeing(TokenKind.LCURL)) {
            return true
        }
        if (baseExpr.astKind != ASTKind.CALL_EXPR && baseExpr.astKind != ASTKind.REF_EXPR &&
            baseExpr.astKind != ASTKind.ARRAY_EXPR) {
            return false
        }
        if (lookView.kind != TokenKind.AT && lookView.kind != TokenKind.AT_EXCL) { return false }
        return SeeingAnnotationLambdaExpr() || SeeingAnnotationTrailingClosure()
    }

    func ParseTrailingClosureExpr(baseExpr: Expr): TrailingClosureExpr {
        let ret = TrailingClosureExpr()
        let annos = ArrayList<Annotation>()
        ParseAnnotations(annos)
        SetBeginToAnnotationsBegin(ret, annos)
        ret.leftLambda = lastView.Begin()
        Next()
        let lambda = ParseLambdaExprWithTrailingClosure()
        ret.lambda = Some(lambda)
        ret.rightLambda = lastView.Begin()
        for (anno in annos) {
            if (anno.kind == AnnotationKind.NUMERIC_OVERFLOW) {
                lambda.EnableAttr(Attribute.NUMERIC_OVERFLOW)
                lambda.overflowStrategy = anno.overflowStrategy
            } else if (anno.kind == AnnotationKind.ENSURE_PREPARED_TO_MOCK) {
                lambda.EnableAttr(Attribute.MOCK_SUPPORTED)
            } else if (IsWasmJsAnnotationKind(anno.kind)) {
                DiagnoseWasmJsPlacement(anno, "a JavaScript import or export declaration")
            } else {
                DiagExpectedDeclaration(lambda.begin, "lambda expression")
            }
        }
        CheckBaseOfTrailingClosureExpr(baseExpr)
        ret.expr = Some(baseExpr)
        ret.begin = baseExpr.begin
        ret.end = lambda.end
        return ret
    }

    func SeeingOptionalSuffix(): Bool {
        // When the lexer still owns lookahead, the dot probe can skip a newline.
        if (lookView.kind != TokenKind.SENTINEL && lookView.kind != TokenKind.QUEST) { return false }
        return Seeing(OPTIONAL_DOT) || Seeing(OPTIONAL_CALL, skipNewline: false) ||
            Seeing(OPTIONAL_INDEX, skipNewline: false) || Seeing(OPTIONAL_CLOSURE, skipNewline: false)
    }

    func ParseQuestSuffixExpr(expr: Expr): OptionalExpr {
        let token = ExpectView(TokenKind.QUEST, "expected '?'")
        let ret = OptionalExpr()
        ret.baseExpr = expr
        ret.questPos = token.Begin()
        ret.begin = expr.begin
        ret.end = expr.end
        return ret
    }

    func IsConditionExpr(ek: ExprKind): Bool {
        return ExprKindEquals(ek, ExprKind.IF_COND_EXPR) || ExprKindEquals(ek, ExprKind.WHILE_COND_EXPR) ||
            ExprKindEquals(ek, ExprKind.EXPR_IN_IF_COND_TUPLE) ||
            ExprKindEquals(ek, ExprKind.EXPR_IN_WHILE_COND_TUPLE)
    }

    private func ParseExpr(preT: TokenView, expr!: Option<Expr> = None, ek!: ExprKind = ExprKind.ALL): Expr {
        var base = if (IsConditionExpr(ek) && Seeing(TokenKind.LET)) {
            ParseLetPattern(ek)
        } else {
            ParseBaseExpr(expr, ek)
        }
        let preP = Precedence(preT.kind)
        while (SeeingExprOperator()) {
            let tok = GetExprOperator()
            if (newlineSkipped) {
                let builder = ParseDiagnoseRefactor(DiagKindRefactor.parse_nl_warning, firstNLPosition)
                builder.AddHint(MakeRange(lastNonNLView.Begin(), PeekView().Begin() + 1),
                    arguments: [lastNonNLView.Value(), tok.Value()])
                builder.Emit()
            }
            let curP = Precedence(tok.kind)
            if (IsConditionExpr(ek) && base.astKind == ASTKind.LET_PATTERN_DESTRUCTOR &&
                curP < Precedence(TokenKind.RANGEOP) && tok.kind != TokenKind.AND && tok.kind != TokenKind.OR) {
                return base
            }
            if (ExprKindEquals(ek, ExprKind.LET_PATTERN) && curP < Precedence(TokenKind.RANGEOP)) {
                return base
            }
            if (preP > curP) {
                return base
            } else if (preP == curP) {
                CheckLeftExpression(preT, base, tok)
                if (tok.kind != TokenKind.COALESCING && tok.kind != TokenKind.EXP &&
                    !(preT.Begin().IsZero() && Precedence(tok.kind) == INVALID_PRECEDENCE)) {
                    return base
                }
            }
            let res = CheckMacroExprRules(preT, tok, base)
            base = MakeOperatorExpr(base, tok)
            if (!res && !base.hasBroken) {
                base.hasBroken = true
            }
            base = ParseExprWithRightExprOrType(base, tok, ek)
        }
        return base
    }

    private func CheckLeftExpression(preT: TokenView, base: Expr, tok: TokenView): Unit {
        if (preT.Begin().IsZero()) {
            if (!IsLeftValueExpression(base, tok) && !base.hasBroken &&
                Precedence(tok.kind) == INVALID_PRECEDENCE) {
                DiagInvalidLeftHandExpr(base, tok.materialize())
                base.hasBroken = true
                base.isBroken = true
            }
            if (base.astKind == ASTKind.TUPLE_LIT && tok.kind != TokenKind.ASSIGN) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_cannot_operator_a_tuple, tok.materialize(), tok.Value()).Emit()
            }
        } else if (IsNoneAssociative(tok.kind) && !base.hasBroken) {
            DiagNoneAssociativeOp(preT.materialize(), tok.materialize())
            base.hasBroken = true
        }
    }

    private func ParseExprWithRightExprOrType(baseExpr: Expr, tok: TokenView, ek: ExprKind): Expr {
        var base = baseExpr
        try (cs = ChainScope(this, base)) {
            SkipExprOperator()
            if (base.astKind == ASTKind.IS_EXPR || base.astKind == ASTKind.AS_EXPR) {
                let typeNode = if (!SeeingAny(GetTypeFirst()) && !SeeingContextualKeyword()) {
                    DiagExpectedTypeNameAfterAs(tok.materialize())
                    let invalid = InvalidType(lastView.End())
                    base.hasBroken = true
                    invalid
                } else {
                    ParseType()
                }
                if (let Some(modal) <- typeNode.modal) {
                    DiagnoseUnexpectedLocalMode(modal)
                }
                base.end = typeNode.end
                if (let Some(isExpr) <- (base as IsExpr)) {
                    isExpr.isType = typeNode
                } else if (let Some(asExpr) <- (base as AsExpr)) {
                    asExpr.asType = typeNode
                }
            } else {
                let rightExpr = ParseExpr(tok, ek: ek)
                let res = CheckMacroExprRules(tok, INITIAL_DOT, rightExpr)
                if (!res || rightExpr.hasBroken || rightExpr.isBroken) {
                    base.hasBroken = true
                }
                RegisterRightExpr(base, rightExpr)
                if (IsAssignment(tok.kind) && base.hasQuestSuffix) {
                    let optExpr = OptionalChainExpr()
                    optExpr.begin = base.begin
                    optExpr.end = base.end
                    optExpr.expr = base
                    base = optExpr
                }
            }
        }
        return base
    }

    private func RegisterRightExpr(expr: Expr, rightExpr: Expr): Unit {
        expr.end = rightExpr.end
        match (expr) {
            case binary: BinaryExpr => binary.rightExpr = rightExpr
            case assign: AssignExpr =>
                if (assign.op == TokenKind.ASSIGN) { CheckWildcardInExpr(rightExpr) }
                assign.rightExpr = rightExpr
            case range: RangeExpr =>
                range.stopExpr = rightExpr
                if (Skip(TokenKind.COLON)) {
                    range.colonPos = lastView.Begin()
                    let kind = if (range.isClosed) { TokenKind.CLOSEDRANGEOP } else { TokenKind.RANGEOP }
                    let op = TokenKindLiteral(kind)
                    let step = ParseExpr(lexer.stream.synthetic(kind, op, range.rangePos, range.rangePos + op.size))
                    range.stepExpr = step
                    range.end = step.end
                }
            case _ => ()
        }
    }

    private func ParseIndexAccess(): Expr {
        if (IsAssignment(PeekView().kind)) {
            ParseDiagnoseRefactor(
                DiagKindRefactor.parse_expected_expression, lastView.End(), lastView.Value(), PeekView().Value()).Emit()
            ConsumeUntilAny([TokenKind.NL, TokenKind.SEMI, TokenKind.RSQUARE], targetTokenConsumed: false)
            return InvalidExpr(PeekView().Begin())
        }
        let ret = RangeExpr()
        ret.begin = PeekView().Begin()
        if (!Seeing(TokenKind.RANGEOP) && !Seeing(TokenKind.CLOSEDRANGEOP)) {
            let first = ParseExpr(INITIAL_RANGE, ek: ExprKind.INDEX_EXPR)
            if (!Seeing(TokenKind.RANGEOP) && !Seeing(TokenKind.CLOSEDRANGEOP)) {
                return ParseExpr(INITIAL_DOT, expr: Some(first), ek: ExprKind.INDEX_EXPR)
            }
            ret.startExpr = first
        }
        ret.isClosed = PeekView().kind == TokenKind.CLOSEDRANGEOP
        ret.rangePos = PeekView().Begin()
        Next()
        ret.end = lastView.End()
        if (!Seeing(TokenKind.RSQUARE) && !Seeing(TokenKind.COLON)) {
            let stop = ParseExpr(INITIAL_RANGE, ek: ExprKind.INDEX_EXPR)
            ret.stopExpr = stop
            ret.end = stop.end
        } else if (ret.isClosed) {
            ParseDiagnoseRefactor(
                DiagKindRefactor.parse_expected_expression, lastView.End(), lastView.Value(), PeekView().Value()).Emit()
            ret.isBroken = true
        }
        if (Seeing(TokenKind.COLON)) {
            if (ret.startExpr.isNone() || ret.stopExpr.isNone()) {
                DiagUnexpectedColonInRange(ret)
                ConsumeUntilAny([TokenKind.NL, TokenKind.SEMI, TokenKind.RSQUARE], targetTokenConsumed: false)
                return ret
            }
            Next()
            ret.colonPos = lastView.Begin()
            let step = ParseExpr(INITIAL_RANGE, ek: ExprKind.INDEX_EXPR)
            ret.stepExpr = step
            ret.end = step.end
        }
        return ParseExpr(INITIAL_DOT, expr: Some(ret), ek: ExprKind.INDEX_EXPR)
    }

    func Precedence(kind: TokenKind): UInt8 {
        return TokenPrecedence(kind)
    }

    func SeeingExprOperator(): Bool {
        let token = PeekView()
        if (newlineSkipped && (token.kind == TokenKind.SUB || token.kind == TokenKind.QUEST)) {
            return false
        }
        return CombinedKind().isSome() || Precedence(token.kind) != INVALID_PRECEDENCE || IsAssignment(token.kind)
    }

    private func SeeingFakeOperator(): Bool {
        return Seeing(TokenKind.COLON)
    }

    func CheckMacroExprRules(preT: TokenView, tok: TokenView, expr: Expr): Bool {
        let macroExpr = (expr as MacroExpandExpr) ?? return true
        if (!MacroInvocationHasExpandedDecl(macroExpr.invocation)) { return true }
        if (!expr.isBroken) {
            if (preT.Begin().IsZero()) {
                DiagUnrecognizedNodeAfterMacro(tok.materialize(), macroExpr)
            } else {
                DiagInvalidMacroExpandExpr(preT.materialize(), macroExpr)
            }
        }
        return false
    }

    private func MacroInvocationHasExpandedDecl(invocation: AstMacroInvocation): Bool {
        let decl = invocation.decl ?? return false
        if (let Some(macroDecl) <- (decl as AstMacroExpandDecl)) {
            return MacroInvocationHasExpandedDecl(macroDecl.invocation)
        }
        return true
    }

    func IsAssignment(kind: TokenKind): Bool {
        return match (kind) {
            case TokenKind.ASSIGN | TokenKind.ADD_ASSIGN | TokenKind.SUB_ASSIGN | TokenKind.MUL_ASSIGN |
                TokenKind.EXP_ASSIGN | TokenKind.DIV_ASSIGN | TokenKind.MOD_ASSIGN | TokenKind.AND_ASSIGN |
                TokenKind.OR_ASSIGN | TokenKind.BITAND_ASSIGN | TokenKind.BITOR_ASSIGN | TokenKind.BITXOR_ASSIGN |
                TokenKind.LSHIFT_ASSIGN | TokenKind.RSHIFT_ASSIGN => true
            case _ => false
        }
    }

    private func CheckWildcardInExpr(node: Node): Unit {
        if (node.astKind == ASTKind.MATCH_CASE_OTHER) { return }
        if (let Some(assign) <- (node as AssignExpr) && assign.op == TokenKind.ASSIGN) { return }
        if (node.astKind == ASTKind.WILDCARD_EXPR) {
            if (node.begin.line == PeekView().Begin().line && PeekView().Begin().line == lastView.Begin().line &&
                PeekView().kind != TokenKind.SENTINEL) {
                ConsumeUntilAny(
                    [TokenKind.NL, TokenKind.RPAREN, TokenKind.COMMA, TokenKind.RCURL],
                    targetTokenConsumed: false)
            }
            let builder = ParseDiagnoseRefactor(DiagKindRefactor.parse_unexpected_expected_found, node, "_ wildcard")
            builder.AddMainHintArguments("expression", "wildcard")
            builder.Emit()
            node.isBroken = true
            return
        }
        for (child in node.Children()) {
            CheckWildcardInExpr(child)
        }
    }

    private func IsLeftValueExpression(expr: Expr, tok: TokenView): Bool {
        if (expr.astKind == ASTKind.REF_EXPR || expr.astKind == ASTKind.WILDCARD_EXPR ||
            expr.astKind == ASTKind.OPTIONAL_CHAIN_EXPR) {
            return true
        }
        match (expr) {
            case tuple: TupleLit =>
                for (child in tuple.children) {
                    if (!IsLeftValueExpression(child, tok) && !child.isBroken) {
                        DiagInvalidLeftHandExpr(child, tok.materialize())
                    }
                }
                true
            case member: MemberAccess => IsLeftAuxExpression(member.baseExpr)
            case subscript: SubscriptExpr => IsLeftAuxExpression(subscript.baseExpr)
            case _ => false
        }
    }

    private func IsLeftAuxExpression(expr: Option<Expr>): Bool {
        var current = expr
        while (let Some(base) <- current) {
            current = match (base) {
                case optional: OptionalExpr => optional.baseExpr
                case member: MemberAccess => member.baseExpr
                case call: CallExpr => call.baseFunc
                case subscript: SubscriptExpr => subscript.baseExpr
                case _ => return base.astKind == ASTKind.REF_EXPR || base.astKind == ASTKind.PRIMITIVE_TYPE_EXPR
            }
        }
        return false
    }

    func ParseLetPattern(ek: ExprKind): LetPatternDestructor {
        let ret = LetPatternDestructor()
        let letToken = ExpectView(TokenKind.LET, "expected 'let'")
        let conditionName = if (ExprKindEquals(ek, ExprKind.WHILE_COND_EXPR)) { "while-let" } else { "if-let" }
        ret.begin = letToken.Begin()
        ret.patterns.add(ParsePattern())
        while (Skip(TokenKind.BITOR)) {
            ret.orPos.add(lastView.Begin())
            ret.patterns.add(ParsePattern())
        }
        if (!SkipBackarrow()) {
            ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_backarrow_in_let_cond, Peek(), conditionName,
                ConvertToken(Peek())).Emit()
            ConsumeUntilAny([TokenKind.AND, TokenKind.OR, TokenKind.RPAREN, TokenKind.LET, TokenKind.BACKARROW], targetTokenConsumed: false)
            let invalid = InvalidExpr(PeekView().Begin())
            ret.backarrowPos = PeekView().Begin()
            ret.initializer = invalid
            ret.end = invalid.end
            ret.isBroken = true
            return ret
        }
        ret.backarrowPos = lastView.Begin()
        if (AtTerminator()) {
            ParseDiagnoseRefactor(
                DiagKindRefactor.parse_expected_expression, lastView.End(), ConvertToken(lastView),
                ConvertToken(Peek())).Emit()
            let invalid = InvalidExpr(PeekView().Begin())
            ret.initializer = invalid
            ret.end = invalid.end
            ret.isBroken = true
            return ret
        }
        let expr = ParseExpr(ExprKind.LET_PATTERN)
        ret.initializer = expr
        ret.end = expr.end
        return ret
    }

    func ParseFuncArg(): FuncArg {
        let arg = FuncArg()
        arg.begin = PeekView().Begin()
        if (SeeingNamedFuncArgs()) {
            arg.name = ExpectIdentifierWithPos(arg)
            arg.colonPos = ExpectView(TokenKind.COLON, "expected ':' after argument name").Begin()
            lastView.kind = TokenKind.SENTINEL
            lastNonNLView.kind = TokenKind.SENTINEL
        } else if (Skip(TokenKind.INOUT)) {
            arg.withInout = true
            arg.inoutPos = lastView.Begin()
        }
        let expr = ParseExpr(ExprKind.EXPR_IN_CALLSUFFIX)
        arg.expr = expr
        arg.end = expr.end
        return arg
    }

    private func SkipIfAvailableComma(expr: IfAvailableExpr): Bool {
        if (Skip(TokenKind.COMMA)) { return true }
        Next()
        let builder = ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_character,
            lastView.Begin(), "','", "'" + lastView.Value() + "'")
        builder.AddMainHintArguments("','")
        builder.Emit()
        expr.EnableAttr(Attribute.IS_BROKEN)
        expr.end = lastView.End()
        ConsumeUntil(TokenKind.RPAREN)
        return false
    }

    func ParseIfAvailable(): IfAvailableExpr {
        Skip(TokenKind.AT)
        let expr = IfAvailableExpr()
        expr.begin = lastView.Begin()
        Skip(TokenKind.IDENTIFIER)

        let lparenPos: Option<Position> = if (Skip(TokenKind.LPAREN)) {
            Some(lastView.Begin())
        } else {
            ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_character, lookView.Begin(), "(", lookView.Value()).Emit()
            expr.EnableAttr(Attribute.IS_BROKEN)
            None
        }
        let arg = ParseFuncArg()
        expr.SetArg(arg)
        if (arg.name.Empty()) {
            ParseDiagnoseRefactor(DiagKindRefactor.parse_ifavailable_arg_no_name, lookView).Emit()
            expr.EnableAttr(Attribute.IS_BROKEN)
        }
        for (index in 0..2) {
            if (!SkipIfAvailableComma(expr)) { return expr }
            let branch = ParseExpr()
            if (let Some(lambda) <- (branch as LambdaExpr)) {
                if (index == 0) { expr.SetLambda1(lambda) } else { expr.SetLambda2(lambda) }
            } else {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_ifavailable_not_lambda, branch).Emit()
                expr.EnableAttr(Attribute.IS_BROKEN)
            }
        }
        if (!Skip(TokenKind.RPAREN)) {
            if (let Some(pos) <- lparenPos) {
                let builder = ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_right_delimiter,
                    lookView.Begin(), "(")
                builder.AddMainHintArguments(")")
                builder.AddHint(pos, arguments: ["("])
                builder.Emit()
            }
            expr.EnableAttr(Attribute.IS_BROKEN)
        }
        expr.end = lastView.End()
        return expr
    }

    func ParseUnsafeBlock(): Expr {
        let unsafeToken = ExpectView(TokenKind.UNSAFE, "expected 'unsafe'")
        if (!Seeing(TokenKind.LCURL)) {
            return GetInvalidExprInAtom(PeekView().Begin())
        }
        let block = ParseBlock(ScopeKind.FUNC_BODY)
        block.EnableAttr(Attribute.UNSAFE)
        SetUnsafe(block)
        block.unsafePos = unsafeToken.Begin()
        block.begin = unsafeToken.Begin()
        return block
    }

    func ParseExpressionOrDeclarations(scopeKind: ScopeKind): Block {
        let result = Block()
        result.begin = lastView.Begin()
        result.leftCurlPos = lastView.Begin()
        try (cs = ChainScope(this, result)) {
            SkipBlank(TokenKind.SEMI)
            while (true) {
                let hasNLorSEMI = SkipNLOrSemi()
                if (Skip(TokenKind.RCURL)) {
                    result.rightCurlPos = lastView.Begin()
                    break
                }
                if (DetectPrematureEnd()) {
                    var resPos = result.begin
                    let toLambdaLen: Int64 = 3
                    if (chainedAST.size >= toLambdaLen &&
                        chainedAST[chainedAST.size - toLambdaLen].astKind == ASTKind.LAMBDA_EXPR) {
                        resPos = chainedAST[chainedAST.size - toLambdaLen].begin
                    }
                    DiagExpectedRightDelimiter("{", resPos)
                    break
                }
                if (!result.body.isEmpty() && !hasNLorSEMI) {
                    if (DiagForBlock(result)) {
                        result.end = lookView.End()
                        return result
                    }
                    ConsumeUntilDeclOrNL(TokenKind.RCURL)
                    SkipBlank(TokenKind.NL)
                }
                if (SeeingMacroCallDecl() || SeeingDecl() || SeeingExpr()) {
                    let node = ParseExprOrDecl(scopeKind)
                    result.body.add(node)
                } else {
                    ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_expr_or_decl_in, lookView,
                        ConvertToken(lookView)).Emit()
                    ConsumeUntilAny([TokenKind.RCURL, TokenKind.NL], targetTokenConsumed: false)
                }
            }
            if (Seeing(TokenKind.SEMI)) {
                result.hasSemi = true
                result.semiPos = lookView.Begin()
            }
            result.end = lastView.End()
        }
        return result
    }

    func DiagForBlock(block: Block): Bool {
        if (SeeingAny([TokenKind.RPAREN, TokenKind.RSQUARE, TokenKind.GT])) {
            if (CanMatchBracketInStack()) {
                DiagExpectedRightDelimiter("{", block.begin)
                return true
            } else {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_unmatched_right_delimiter, lookView,
                    lookView.Value()).Emit()
            }
        } else {
            DiagExpectSemiOrNewline()
        }
        return false
    }

    func ParseBlock(scopeKind: ScopeKind): Block {
        if (!Skip(TokenKind.LCURL)) {
            ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_left_brace, lookView,
                ConvertToken(lookView)).Emit()
            let block = Block()
            block.begin = lookView.Begin()
            block.end = lookView.Begin()
            block.isBroken = true
            return block
        }
        return ParseExpressionOrDeclarations(scopeKind)
    }

    func ParseExprOrDecl(scopeKind: ScopeKind): Node {
        if (SeeingKeywordAndOperater()) {
            return ParseExpr()
        }
        if (SeeingMacroCall()) {
            if (curMacroCall.isSome() || enableCustomAnno) {
                if (SeeingIfAvailable()) {
                    return ParseIfAvailable()
                }
                return ParseDeclWithModifiers(scopeKind)
            }
            let expr = MacroExpandExpr()
            try (cs = ChainScope(this, expr)) {
                if (let Some(file) <- currentFile) {
                    expr.curFile = file
                    file.hasMacro = true
                }
                expr.begin = PeekView().Begin()
                if (!ParseMacroCallIdentifier(expr.invocation, expr)) {
                    expr.EnableAttr(Attribute.IS_BROKEN)
                    expr.end = lastView.End()
                    return expr
                }
                expr.identifier = Identifier(
                    expr.invocation.macroCallDiagInfo.identifier,
                    expr.invocation.macroCallDiagInfo.identifierPos,
                    expr.invocation.macroCallDiagInfo.identifierPos + expr.invocation.macroCallDiagInfo.identifier.size)
                ParseMacroInvocation(scopeKind, ArrayList<Modifier>(), expr.invocation)
                expr.end = if (let Some(inputDecl) <- expr.invocation.decl) { inputDecl.end } else { lastView.End() }
            }
            return ParseExpr(INITIAL_DOT, expr: Some(ParseBaseExpr(expr, ExprKind.ALL)))
        } else if (SeeingMacroCallDecl() || CheckIfSeeingDecl(scopeKind)) {
            return ParseDeclWithModifiers(scopeKind)
        } else if (SeeingExpr()) {
            return ParseExpr()
        }
        return InvalidExpr(PeekView().Begin())
    }

    func CheckIfSeeingDecl(scopeKind: ScopeKind): Bool {
        if (SeeingIfAvailable()) {
            return false
        }
        return SeeingDecl() || SeeingGlobalAsmDecl(scopeKind) || SeeingMacroCallDecl() || SeeingIllegalDeclInBlock() ||
            SeeingPrimaryCtorDecl(scopeKind) || SeeingEnumConstructor(scopeKind)
    }

    func SeeingIfAvailable(): Bool {
        if (!Seeing(TokenKind.AT)) {
            return false
        }
        let tokens = lexer.LookAheadViewsSkipNL(1)
        return !tokens.isEmpty() && tokens[0].kind == TokenKind.IDENTIFIER && tokens[0].Value() == IF_AVAILABLE
    }

    func SeeingPrimaryCtorDecl(scopeKind: ScopeKind): Bool {
        if (!ScopeKindEquals(scopeKind, ScopeKind.STRUCT_BODY) && !ScopeKindEquals(scopeKind, ScopeKind.CLASS_BODY)) {
            return false
        }
        return Seeing(TokenKind.INIT) || SeeingPrimaryIdentifer()
    }

    func SeeingEnumConstructor(scopeKind: ScopeKind): Bool {
        return (Seeing(TokenKind.IDENTIFIER) || SeeingContextualKeyword()) &&
            (ScopeKindEquals(scopeKind, ScopeKind.ENUM_BODY) || ScopeKindEquals(scopeKind, ScopeKind.ENUM_CONSTRUCTOR))
    }

    func SeeingIllegalDeclInBlock(): Bool {
        return SeeingAny([TokenKind.CLASS, TokenKind.INIT, TokenKind.INTERFACE, TokenKind.EXTEND, TokenKind.STRUCT,
            TokenKind.PROP]) || SeeingImport()
    }

    func ConsumeUntilIfExprEnd(): Unit {
        ConsumeUntil(TokenKind.LCURL)
        ConsumeUntil(TokenKind.RCURL)
        SkipBlank(TokenKind.NL, blank1: TokenKind.SEMI)
    }

    func ParseIfExpr(): Expr {
        let ret = IfExpr()
        let token = ExpectView(TokenKind.IF, "expected 'if'")
        ret.ifPos = token.Begin()
        ret.begin = token.Begin()
        if (!Skip(TokenKind.LPAREN)) {
            DiagExpectedLeftParenAfter(ret.begin, "if")
            ConsumeUntilIfExprEnd()
            ret.EnableAttr(Attribute.IS_BROKEN)
            return Parser.MakeInvalid(InvalidExpr(), ret.begin)
        }
        ret.leftParenPos = lastView.Begin()
        let cond = ParseExpr(ExprKind.IF_COND_EXPR)
        ret.condExpr = cond
        if (!cond.TestAttr(Attribute.IS_BROKEN)) {
            CheckCondition(cond)
        }

        if (!Skip(TokenKind.RPAREN)) {
            if ((let Some(_) <- (cond as LetPatternDestructor)) && Skip(TokenKind.WHERE)) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_if_let_andand, lastView).Emit()
            } else {
                DiagExpectedRightDelimiter("(", ret.leftParenPos)
            }
            ret.EnableAttr(Attribute.IS_BROKEN)
            ret.thenBody = Parser.MakeInvalid(Block(), lookView.Begin())
            ret.end = lookView.Begin()
            ConsumeUntilIfExprEnd()
            if (lastView.kind == TokenKind.RCURL && Skip(TokenKind.ELSE)) {
                ParseElse(ret)
            }
            return ret
        }
        ret.rightParenPos = lastView.Begin()
        let thenBody = ParseBlock(ScopeKind.FUNC_BODY)
        ret.thenBody = thenBody
        ret.end = thenBody.end
        SkipBlank(TokenKind.NL)
        if (Skip(TokenKind.ELSE)) {
            ParseElse(ret)
        }
        return ret
    }

    func ParseElse(ret: IfExpr): Unit {
        ret.hasElse = true
        ret.elsePos = lastView.Begin()
        if (Seeing(TokenKind.IF)) {
            ret.isElseIf = true
            ret.elseBody = ParseIfExpr()
        } else {
            ret.elseBody = ParseBlock(ScopeKind.FUNC_BODY)
        }
        ret.end = lastView.End()
    }

    func ParseMatchExpr(): MatchExpr {
        let ret = MatchExpr()
        let token = ExpectView(TokenKind.MATCH, "expected 'match'")
        ret.begin = token.Begin()
        try (cs = ChainScope(this, ret)) {
            skipNL = true
            if (Seeing([TokenKind.LCURL, TokenKind.CASE])) {
                ParseMatchNoSelector(ret)
                if (ret.matchCaseOthers.isEmpty()) {
                    ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_case, lookView,
                        ConvertToken(lookView)).Emit()
                }
            } else {
                ret.matchMode = true
                if (!Skip(TokenKind.LPAREN)) {
                    DiagExpectedSelectorOrMatchExprBody(ret.begin)
                    ret.selector = InvalidExpr(lookView.Begin())
                    ret.EnableAttr(Attribute.HAS_BROKEN)
                    ConsumeUntilAny([TokenKind.LCURL, TokenKind.NL], targetTokenConsumed: false)
                } else {
                    ret.leftParenPos = lastView.Begin()
                    ret.selector = ParseExpr()
                    if (!Skip(TokenKind.RPAREN)) {
                        DiagExpectedRightDelimiter("(", ret.leftParenPos)
                    }
                    ret.rightParenPos = lastView.Begin()
                }
                if (!Skip(TokenKind.LCURL)) {
                    if (!ret.TestAttr(Attribute.HAS_BROKEN)) {
                        ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_left_brace, lookView,
                            ConvertToken(lookView)).Emit()
                        ret.EnableAttr(Attribute.HAS_BROKEN)
                    }
                } else {
                    ret.leftCurlPos = lastView.Begin()
                }
                SkipSemi()
                if (!Seeing(TokenKind.CASE)) {
                    ConsumeUntil(TokenKind.RCURL, targetTokenConsumed: false)
                }
                ParseMatchCases(ret)
                if (ret.matchCases.isEmpty()) {
                    let builder = ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_case, lookView,
                        ConvertToken(lookView))
                    builder.AddHint(MakeRange(ret.begin, "match"))
                    builder.Emit()
                }
            }
            if (!Skip(TokenKind.RCURL) && !ret.leftCurlPos.IsZero()) {
                DiagExpectedRightDelimiter("{", ret.leftCurlPos)
            }
            ret.rightCurlPos = lastView.Begin()
            ret.end = lastView.End()
        }
        return ret
    }

    func ParsePatternsInCase(matchCase: MatchCase, matchExpr: MatchExpr): Unit {
        let first = ParsePattern()
        first.ctxExpr = matchExpr.selector
        matchCase.patterns.add(first)
        while (Skip(TokenKind.BITOR)) {
            matchCase.bitOrPosVector.add(lastView.Begin())
            let pattern = ParsePattern()
            pattern.ctxExpr = matchExpr.selector
            matchCase.patterns.add(pattern)
        }
    }

    func ParseMatchCases(matchExpr: MatchExpr): Unit {
        let consumeTarget = { =>
            SeeingAny([TokenKind.CASE, TokenKind.RCURL, TokenKind.DOUBLE_ARROW]) ||
                SeeingCombinator([TokenKind.ASSIGN, TokenKind.GT])
        }
        while (Skip(TokenKind.CASE)) {
            let matchCase = MatchCase()
            try (cs = ChainScope(this, matchCase)) {
                matchCase.begin = lastView.Begin()
                ParsePatternsInCase(matchCase, matchExpr)
                if (Skip(TokenKind.WHERE)) {
                    matchCase.wherePos = lastView.Begin()
                    matchCase.patternGuard = ParseExpr()
                } else {
                    matchCase.patternGuard = None
                }
                if (!Skip(TokenKind.DOUBLE_ARROW) && !SkipCombinedDoubleArrow()) {
                    let builder = ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_double_arrow_in_case,
                        lookView, ConvertToken(lookView))
                    builder.AddHint(MakeRange(matchCase.begin, "case"))
                    builder.Emit()
                    ConsumeUntilAny(consumeTarget, targetTokenConsumed: false)
                    let invalidBlock = Block()
                    invalidBlock.EnableAttr(Attribute.IS_BROKEN)
                    invalidBlock.begin = lookView.Begin()
                    invalidBlock.end = lookView.Begin()
                    matchCase.exprOrDecls = invalidBlock
                    matchCase.end = invalidBlock.end
                    matchCase.EnableAttr(Attribute.HAS_BROKEN)
                    if (!Skip(TokenKind.DOUBLE_ARROW) && !SkipCombinedDoubleArrow()) {
                        matchExpr.matchCases.add(matchCase)
                        continue
                    }
                }
                matchCase.arrowPos = lastView.Begin()
                let block = ParseExprOrDeclsInMatchCase()
                matchCase.exprOrDecls = block
                matchCase.end = block.end
                if (block.body.isEmpty() && !block.TestAttr(Attribute.HAS_BROKEN)) {
                    DiagMatchCaseBodyCannotBeEmpty(matchCase.arrowPos + "=>".size)
                    matchCase.EnableAttr(Attribute.HAS_BROKEN)
                }
                matchExpr.matchCases.add(matchCase)
                SkipBlank(TokenKind.SEMI)
            }
        }
    }

    func ParseMatchNoSelector(ret: MatchExpr): Unit {
        ret.matchMode = false
        ret.leftCurlPos = PeekView().Begin()
        Next()
        let consumeTarget = { =>
            SeeingAny([TokenKind.CASE, TokenKind.RCURL, TokenKind.DOUBLE_ARROW]) ||
                SeeingCombinator([TokenKind.ASSIGN, TokenKind.GT])
        }
        while (Skip(TokenKind.CASE)) {
            let matchCase = MatchCaseOther()
            matchCase.begin = lastView.Begin()
            if (Skip(TokenKind.WILDCARD)) {
                matchCase.matchExpr = WildcardExpr(lastView.Begin())
            } else {
                matchCase.matchExpr = ParseExpr()
            }
            if (!Skip(TokenKind.DOUBLE_ARROW) && !SkipCombinedDoubleArrow()) {
                let builder = ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_double_arrow_in_case,
                    lookView, ConvertToken(lookView))
                builder.AddHint(MakeRange(matchCase.begin, "case"))
                builder.Emit()
                ConsumeUntilAny(consumeTarget, targetTokenConsumed: false)
                let invalidBlock = Block()
                invalidBlock.EnableAttr(Attribute.IS_BROKEN)
                invalidBlock.begin = lookView.Begin()
                invalidBlock.end = lookView.Begin()
                matchCase.exprOrDecls = invalidBlock
                matchCase.EnableAttr(Attribute.HAS_BROKEN)
                if (!Skip(TokenKind.DOUBLE_ARROW) && !SkipCombinedDoubleArrow()) {
                    matchCase.end = lastView.End()
                    ret.matchCaseOthers.add(matchCase)
                    continue
                }
            }
            matchCase.arrowPos = lastView.Begin()
            let block = ParseExprOrDeclsInMatchCase()
            matchCase.exprOrDecls = block
            matchCase.end = lastView.End()
            if (block.body.isEmpty() && !matchCase.TestAttr(Attribute.HAS_BROKEN)) {
                DiagMatchCaseBodyCannotBeEmpty(matchCase.arrowPos + "=>".size)
                matchCase.EnableAttr(Attribute.HAS_BROKEN)
            }
            ret.matchCaseOthers.add(matchCase)
        }
    }

    func ParseExprOrDeclsInMatchCase(): Block {
        let exprOrDecls = Block()
        exprOrDecls.begin = lookView.Begin()
        var hasSemi = false
        while (!SeeingAny([TokenKind.CASE, TokenKind.RCURL])) {
            if (!exprOrDecls.body.isEmpty() && !newlineSkipped && !hasSemi && !exprOrDecls.TestAttr(Attribute.HAS_BROKEN)) {
                DiagExpectSemiOrNewline()
            }
            SkipBlank(TokenKind.SEMI)
            if (DetectPrematureEnd()) {
                break
            }
            if (SeeingMacroCallDecl() || SeeingDecl() || SeeingExpr()) {
                let node = ParseExprOrDecl(ScopeKind.FUNC_BODY)
                if (exprOrDecls.body.isEmpty()) {
                    exprOrDecls.begin = node.begin
                }
                exprOrDecls.body.add(node)
            } else {
                DiagMatchCaseExpectedExprOrDecl()
                exprOrDecls.EnableAttr(Attribute.HAS_BROKEN)
                ConsumeUntilAny([TokenKind.CASE, TokenKind.RCURL, TokenKind.NL], targetTokenConsumed: false)
            }
            hasSemi = Seeing(TokenKind.SEMI)
            SkipBlank(TokenKind.SEMI)
        }
        exprOrDecls.end = lastView.End()
        return exprOrDecls
    }

    func ParseTryExpr(): TryExpr {
        let ret = TryExpr()
        let token = ExpectView(TokenKind.TRY, "expected 'try'")
        ret.tryPos = token.Begin()
        ret.begin = token.Begin()
        if (Seeing(TokenKind.LCURL)) {
            ret.tryBlock = ParseBlock(ScopeKind.FUNC_BODY)
        } else if (Seeing(TokenKind.LPAREN)) {
            ParseTryWithResource(ret, ScopeKind.FUNC_BODY)
        } else {
            DiagExpectCharacter("'{' or '('", noteStr: "try expression must have block or resources")
            ret.hasBroken = true
            ret.isBroken = true
        }
        while (Seeing(TokenKind.HANDLE) || Seeing(TokenKind.CATCH)) {
            if (Skip(TokenKind.HANDLE)) {
                ParseHandleBlock(ret)
            } else if (Skip(TokenKind.CATCH)) {
                ParseCatchBlock(ret)
            }
        }
        if (Skip(TokenKind.FINALLY)) {
            ret.finallyPos = lastView.Begin()
            ret.finallyBlock = ParseBlock(ScopeKind.FUNC_BODY)
        } else if (ret.catchBlocks.isEmpty() && ret.handlers.isEmpty() && ret.resourceSpec.isEmpty() && !ret.hasBroken) {
            DiagExpectedCatchOrHandleOrFinallyAfterTry(ret)
            ret.hasBroken = true
        }
        if (let Some(finallyBlock) <- ret.finallyBlock) {
            ret.end = finallyBlock.end
        } else if (!ret.handlers.isEmpty()) {
            if (let Some(block) <- ret.handlers[ret.handlers.size - 1].block) {
                ret.end = block.end
            }
        } else if (!ret.catchBlocks.isEmpty()) {
            ret.end = ret.catchBlocks[ret.catchBlocks.size - 1].end
        } else if (let Some(tryBlock) <- ret.tryBlock) {
            ret.end = tryBlock.end
        } else {
            ret.end = token.End()
        }
        if (!ret.hasBroken) {
            DesugarTry(ret)
        }
        return ret
    }

    func ParseTryWithResource(ret: TryExpr, scopeKind: ScopeKind): Unit {
        ret.lParen = ExpectView(TokenKind.LPAREN, "expected '(' after try").Begin()
        let resourceNames = HashMap<String, Position>()
        do {
            if (lastView.kind == TokenKind.COMMA) {
                ret.resourceSpecCommaPos.add(lastView.Begin())
            }
            let decl = AstVarDecl()
            try (cs = ChainScope(this, decl)) {
                decl.isVar = false
                decl.isResourceVar = true
                decl.identifier = ExpectIdentifierWithPos(decl)
                decl.begin = lookView.Begin()
                let name = decl.identifier.Val()
                let pos = decl.identifier.Begin()
                if (let Some(previous) <- resourceNames.get(name)) {
                    DiagRedefinedResourceName((name, pos), (name, previous))
                } else {
                    resourceNames.add(name, pos)
                }
                if (Skip(TokenKind.COLON)) {
                    decl.colonPos = lastView.Begin()
                    decl.typeNode = ParseRefType(false)
                }
                if (!Skip(TokenKind.ASSIGN)) {
                    ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_assignment, Peek(),
                        ConvertToken(Peek())).Emit()
                } else {
                    decl.assignPos = lastView.Begin()
                }
                decl.initializer = ParseExpr(ExprKind.VAR_INIT)
                decl.end = lastView.End()
                ret.resourceSpec.add(decl)
            }
        } while (Skip(TokenKind.COMMA))
        if (!Skip(TokenKind.RPAREN)) {
            DiagExpectedRightDelimiter("(", ret.lParen)
        } else {
            ret.rParen = lastView.Begin()
        }
        ret.isDesugaredFromTryWithResources = true
        ret.tryBlock = ParseBlock(scopeKind)
    }

    func ParseCatchBlock(ret: TryExpr): Unit {
        ret.catchPosVector.add(lastView.Begin())
        var leftParenPos = INVALID_POSITION
        if (Skip(TokenKind.LPAREN)) {
            leftParenPos = lastView.Begin()
            ret.catchLParenPosVector.add(leftParenPos)
        } else if (!ret.hasBroken) {
            DiagExpectedLeftParenAfter(ret.catchPosVector[ret.catchPosVector.size - 1], "catch")
            ret.hasBroken = true
        }
        ret.catchPatterns.add(ParseExceptTypePattern())
        if (Skip(TokenKind.RPAREN)) {
            ret.catchRParenPosVector.add(lastView.Begin())
        } else if (!leftParenPos.IsZero()) {
            DiagExpectedRightDelimiter("(", leftParenPos)
            ret.isBroken = true
        }
        ret.catchBlocks.add(ParseBlock(ScopeKind.FUNC_BODY))
    }

    func ParseHandleBlock(ret: TryExpr): Unit {
        let handler = Handler()
        handler.pos = lastView.Begin()
        var leftParenPos = INVALID_POSITION
        if (!Skip(TokenKind.LPAREN)) {
            DiagExpectedLeftParenAfter(handler.pos, "handle")
            ret.isBroken = true
        } else {
            leftParenPos = lastView.Begin()
        }
        handler.commandPattern = ParseCommandTypePattern()
        if (!Skip(TokenKind.RPAREN) && !leftParenPos.IsZero()) {
            DiagExpectedRightDelimiter("(", leftParenPos)
            ret.isBroken = true
        }
        handler.block = ParseBlock(ScopeKind.FUNC_BODY)
        ret.handlers.add(handler)
    }

    private func ParseExceptTypes(pattern: ExceptTypePattern): Unit {
        do {
            if (lastView.kind == TokenKind.BITOR) {
                pattern.bitOrPosVector.add(lastView.Begin())
            }
            let ty = ParseType()
            if (let Some(modal) <- ty.modal) {
                DiagnoseUnexpectedLocalMode(modal)
            }
            pattern.types.add(ty)
            pattern.end = ty.end
        } while (Skip(TokenKind.BITOR))
    }

    func ParseExceptTypePattern(): Pattern {
        if (Skip(TokenKind.WILDCARD)) {
            let wildcard = WildcardPattern(lastView.Begin())
            if (!Skip(TokenKind.COLON)) {
                return wildcard
            }
            let pattern = ExceptTypePattern()
            pattern.pattern = wildcard
            pattern.patternPos = wildcard.begin
            pattern.colonPos = lastView.Begin()
            pattern.begin = wildcard.begin
            ParseExceptTypes(pattern)
            return pattern
        }
        if (SeeingIdentifierLike()) {
            let token = PeekView()
            let identifier = ParseIdentifierFromToken(token)
            Next()
            let varPattern = VarPattern(identifier, false)
            let pattern = ExceptTypePattern()
            pattern.pattern = varPattern
            pattern.patternPos = token.Begin()
            pattern.begin = token.Begin()
            if (Skip(TokenKind.COLON)) {
                pattern.colonPos = lastView.Begin()
            } else {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_colon_in_catch_pattern, Peek(),
                    ConvertToken(Peek())).Emit()
                pattern.isBroken = true
            }
            ParseExceptTypes(pattern)
            return pattern
        }
        let token = Peek()
        ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_wildcard_or_exception_pattern, token,
            ConvertToken(token)).Emit()
        return InvalidPattern(token.Begin())
    }

    func ParseCommandTypePattern(): Pattern {
        let pattern = CommandTypePattern()
        if (Skip(TokenKind.WILDCARD)) {
            let wildcard = WildcardPattern(lastView.Begin())
            if (!Skip(TokenKind.COLON)) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_colon_in_effect_pattern, Peek(),
                    ConvertToken(Peek())).Emit()
                return InvalidPattern(wildcard.begin)
            }
            pattern.pattern = wildcard
            pattern.begin = wildcard.begin
            pattern.colonPos = lastView.Begin()
        } else if (SeeingIdentifierLike()) {
            let token = PeekView()
            let identifier = ParseIdentifierFromToken(token)
            Next()
            pattern.pattern = VarPattern(identifier, false)
            pattern.begin = token.Begin()
            if (Skip(TokenKind.COLON)) {
                pattern.colonPos = lastView.Begin()
            } else {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_colon_in_effect_pattern, Peek(),
                    ConvertToken(Peek())).Emit()
                pattern.isBroken = true
            }
        } else {
            let token = Peek()
            ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_wildcard_or_effect_pattern, token, ConvertToken(token)).Emit()
            Next()
            return InvalidPattern(token.Begin())
        }
        pattern.patternPos = pattern.begin
        do {
            if (lastView.kind == TokenKind.BITOR) {
                pattern.bitOrPosVector.add(lastView.Begin())
            }
            let ty = ParseType()
            pattern.types.add(ty)
            pattern.end = ty.end
        } while (Skip(TokenKind.BITOR))
        return pattern
    }

    func ParseWhileExpr(): WhileExpr {
        let ret = WhileExpr()
        let token = ExpectView(TokenKind.WHILE, "expected 'while'")
        ret.whilePos = token.Begin()
        ret.begin = token.Begin()
        if (!Skip(TokenKind.LPAREN)) {
            ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_left_paren, lookView,
                ConvertToken(lookView)).Emit()
        } else {
            ret.leftParenPos = lastView.Begin()
        }
        let cond = ParseExpr(ExprKind.WHILE_COND_EXPR)
        ret.condExpr = cond
        if (!cond.TestAttr(Attribute.HAS_BROKEN)) {
            CheckCondition(cond)
        }

        if (!Skip(TokenKind.RPAREN) && !ret.leftParenPos.IsZero()) {
            if ((let Some(_) <- (cond as LetPatternDestructor)) && Skip(TokenKind.WHERE)) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_if_let_andand, lastView).Emit()
            } else {
                DiagExpectedRightDelimiter("(", ret.leftParenPos)
            }
            ret.body = Parser.MakeInvalid(Block(), lookView.Begin())
            ret.end = lookView.Begin()
            ConsumeUntilIfExprEnd()
            return ret
        }
        ret.rightParenPos = lastView.Begin()
        let body = ParseBlock(ScopeKind.FUNC_BODY)
        ret.body = body
        if (body.TestAttr(Attribute.IS_BROKEN)) {
            ret.EnableAttr(Attribute.IS_BROKEN)
        }
        ret.end = body.end
        return ret
    }

    func ParseDoWhileExpr(): DoWhileExpr {
        let ret = DoWhileExpr()
        let token = ExpectView(TokenKind.DO, "expected 'do'")
        ret.doPos = token.Begin()
        ret.begin = token.Begin()
        ret.body = ParseBlock(ScopeKind.FUNC_BODY)
        if (!Skip(TokenKind.WHILE)) {
            ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_while_in_do_while, lookView,
                ConvertToken(lookView)).Emit()
            ConsumeUntilAny([TokenKind.NL, TokenKind.WHILE])
            if (!Skip(TokenKind.WHILE)) {
                ret.EnableAttr(Attribute.IS_BROKEN)
                ret.end = lastView.End()
                return ret
            }
        }
        ret.whilePos = lookView.Begin()
        if (!Skip(TokenKind.LPAREN)) {
            ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_left_paren, lookView,
                ConvertToken(lookView)).Emit()
        } else {
            ret.leftParenPos = lastView.Begin()
        }
        ret.condExpr = ParseExpr()
        if (!Skip(TokenKind.RPAREN)) {
            if (!ret.leftParenPos.IsZero()) {
                DiagExpectedRightDelimiter("(", ret.leftParenPos)
            }
            ConsumeUntil(TokenKind.NL)
        }
        ret.rightParenPos = lastView.Begin()
        ret.end = lastView.End()
        return ret
    }

    func ParseForInExpr(): ForInExpr {
        let ret = ForInExpr()
        let token = ExpectView(TokenKind.FOR, "expected 'for'")
        ret.begin = token.Begin()
        if (!Skip(TokenKind.LPAREN)) {
            ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_left_paren, lookView,
                ConvertToken(lookView)).Emit()
            ConsumeUntilIfExprEnd()
            ret.EnableAttr(Attribute.IS_BROKEN)
            ret.end = lastView.End()
            return ret
        }
        ret.leftParenPos = lastView.Begin()
        ret.pattern = ParsePattern(ArrayList<Attribute>(), false, true)
        if (!Skip(TokenKind.IN)) {
            ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_in_forin_expression, lookView,
                ConvertToken(lookView)).Emit()
            ConsumeUntilIfExprEnd()
            ret.EnableAttr(Attribute.IS_BROKEN)
            ret.end = lastView.End()
            return ret
        }
        ret.inPos = lookView.Begin()
        ret.inExpression = ParseExpr()
        if (Skip(TokenKind.WHERE)) {
            ret.wherePos = lastView.Begin()
            ret.patternGuard = ParseExpr()
        }
        if (!Skip(TokenKind.RPAREN)) {
            DiagExpectedRightDelimiter("(", ret.leftParenPos)
            ConsumeUntilIfExprEnd()
            ret.EnableAttr(Attribute.IS_BROKEN)
            ret.end = lastView.End()
            return ret
        }
        ret.rightParenPos = lastView.Begin()
        SkipBlank(TokenKind.NL)
        let body = ParseBlock(ScopeKind.FUNC_BODY)
        ret.body = body
        ret.end = body.end
        return ret
    }

    func ParseReturnExpr(): ReturnExpr {
        let ret = ReturnExpr()
        let token = ExpectView(TokenKind.RETURN, "expected 'return'")
        ret.returnPos = token.Begin()
        ret.begin = token.Begin()
        let value: Expr = if ((SeeingDecl() && !SeeingContextualKeyword()) || AtTerminator() || Seeing(TokenKind.CASE) ||
            SeeingDoubleArrow()) {
            let unitLit = LitConstExpr(LitConstKind.UNIT, "()")
            unitLit.begin = lastView.End()
            unitLit.end = unitLit.begin
            unitLit.EnableAttr(Attribute.COMPILER_ADD)
            if (Seeing(TokenKind.SEMI)) {
                ret.hasSemi = true
                ret.semiPos = PeekView().Begin()
            }
            unitLit
        } else {
            if (newlineSkipped) {
                let builder = ParseDiagnoseRefactor(DiagKindRefactor.parse_nl_warning, firstNLPosition)
                let tokenValue = if (let Some(combined) <- CombinedKind()) {
                    TokenKindLiteral(combined)
                } else {
                    PeekView().Value()
                }
                builder.AddHint(MakeRange(lastNonNLView.Begin(), PeekView().Begin() + 1),
                    arguments: [lastNonNLView.Value(), tokenValue])
                builder.Emit()
            }
            let expr = ParseExpr()
            if (expr.TestAttr(Attribute.IS_BROKEN)) {
                ConsumeUntilAny([TokenKind.NL, TokenKind.SEMI])
            }
            expr
        }
        ret.expr = value
        ret.end = value.end
        return ret
    }

    func ParseThrowExpr(): ThrowExpr {
        let ret = ThrowExpr()
        let token = ExpectView(TokenKind.THROW, "expected 'throw'")
        ret.throwPos = token.Begin()
        ret.begin = token.Begin()
        let expr = ParseExpr()
        ret.expr = expr
        ret.end = expr.end
        return ret
    }

    func ParsePerformExpr(): PerformExpr {
        let ret = PerformExpr()
        let token = ExpectView(TokenKind.PERFORM, "expected 'perform'")
        ret.performPos = token.Begin()
        ret.begin = token.Begin()
        let expr = ParseExpr()
        ret.expr = expr
        ret.end = expr.end
        return ret
    }

    func ParseResumeExpr(): ResumeExpr {
        let ret = ResumeExpr()
        let token = ExpectView(TokenKind.RESUME, "expected 'resume'")
        ret.resumePos = token.Begin()
        ret.begin = token.Begin()
        ret.end = token.End()
        if (Skip(TokenKind.WITH)) {
            ret.withPos = lastView.Begin()
            let expr = ParseExpr()
            ret.withExpr = expr
            ret.end = expr.end
        } else if (Skip(TokenKind.THROWING)) {
            ret.throwingPos = lastView.Begin()
            let expr = ParseExpr()
            ret.throwingExpr = expr
            ret.end = expr.end
        }
        return ret
    }

    func ParseSpawnExpr(): SpawnExpr {
        let ret = SpawnExpr()
        let token = ExpectView(TokenKind.SPAWN, "expected 'spawn'")
        ret.spawnPos = token.Begin()
        ret.begin = token.Begin()
        let firstTaskToken = lookView
        if (Seeing(TokenKind.LPAREN)) {
            if (newlineSkipped) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_newline_not_allowed_between_spawn_and_argument,
                    firstNLPosition).Emit()
            }
            if (Skip(TokenKind.LPAREN)) {
                ret.leftParenPos = lastView.Begin()
                ret.arg = ParseExpr()
            }
            if (!Skip(TokenKind.RPAREN) && !ret.TestAttr(Attribute.HAS_BROKEN)) {
                ret.EnableAttr(Attribute.HAS_BROKEN)
                DiagExpectedRightDelimiter("(", ret.leftParenPos)
            }
            ret.rightParenPos = lastView.Begin()
        }
        let task: Expr = if (SeeingAnnotationLambdaExpr()) {
            ParseAnnotationLambdaExpr(true)
        } else if (Skip(TokenKind.LCURL)) {
            ParseLambdaExprWithTrailingClosure()
        } else {
            DiagExpectedExpression()
            ret.isBroken = true
            InvalidExpr(PeekView().Begin())
        }
        ret.task = task
        ret.end = task.end
        if (let Some(lambda) <- (task as LambdaExpr)) {
            if (let Some(body) <- lambda.funcBody && !body.paramLists.isEmpty() && !body.paramLists[0].params.isEmpty()) {
                DiagExpectedNoArgumentsInSpawn(body.paramLists[0].params, ret.begin)
                ret.isBroken = true
            }
        } else {
            ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_left_brace, firstTaskToken,
                ConvertToken(lookView)).Emit()
            ret.isBroken = true
        }
        return ret
    }

    func ParseSynchronizedExpr(): SynchronizedExpr {
        let ret = SynchronizedExpr()
        let token = ExpectView(TokenKind.SYNCHRONIZED, "expected 'synchronized'")
        ret.syncPos = token.Begin()
        ret.begin = token.Begin()
        if (!Skip(TokenKind.LPAREN)) {
            ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_left_paren, lookView,
                ConvertToken(lookView)).Emit()
            ret.EnableAttr(Attribute.HAS_BROKEN)
        }
        ret.leftParenPos = lastView.Begin()
        ret.mutex = ParseExpr()
        if (!Skip(TokenKind.RPAREN) && !ret.TestAttr(Attribute.HAS_BROKEN)) {
            DiagExpectedRightDelimiter("(", ret.leftParenPos)
            ret.EnableAttr(Attribute.HAS_BROKEN)
        }
        ret.rightParenPos = lastView.Begin()
        let body = ParseBlock(ScopeKind.FUNC_BODY)
        ret.body = body
        ret.end = body.end
        return ret
    }

    func ParseLambdaExprWithTrailingClosure(): LambdaExpr { return ParseLambdaExpr(true) }

    func ParseLambdaExpr(): LambdaExpr { return ParseLambdaExpr(false) }

    private func ParseLambdaExpr(isTailClosure: Bool): LambdaExpr {
        let ret = ParseBaseLambdaExpr()
        try (cs = ChainScope(this, ret)) {
            let funcBody = ParseFuncBodyInLambdaExpr(isTailClosure)
            ret.funcBody = funcBody
            ret.end = funcBody.end
            if (let Some(body) <- funcBody.body) { body.leftCurlPos = ret.begin }
        }
        return ret
    }

    private func ParseFuncParamListInLambdaExpr(): AstFuncParamList {
        let paramList = AstFuncParamList()
        try (cs = ChainScope(this, paramList)) {
            if (SeeingInvaildParamListInLambdaExpr()) {
                paramList.begin = PeekView().Begin()
                paramList.end = PeekView().Begin()
                return paramList
            }
            ParseZeroOrMoreSepTrailing(
                { pos: Position => paramList.params[paramList.params.size - 1].commaPos = pos },
                { =>
                    let param = ParseFuncParam()
                    if (param.TestAttr(Attribute.IS_BROKEN)) {
                        paramList.EnableAttr(Attribute.IS_BROKEN)
                    }
                    paramList.params.add(param)
                },
                TokenKind.DOUBLE_ARROW)
            if (!paramList.params.isEmpty()) {
                paramList.begin = paramList.params[0].begin
                paramList.end = paramList.params[paramList.params.size - 1].end
            }
        }
        return paramList
    }

    func ParseFuncBodyInLambdaExpr(isTailClosure: Bool): AstFuncBody {
        let funcBody = AstFuncBody()
        try (cs = ChainScope(this, funcBody)) {
            let paramList = ParseFuncParamListInLambdaExpr()
            if (paramList.TestAttr(Attribute.IS_BROKEN)) {
                chainedAST[chainedAST.size - 1].EnableAttr(Attribute.HAS_BROKEN)
            }
            if (!paramList.params.isEmpty() && !Skip(TokenKind.DOUBLE_ARROW) && !SkipCombinedDoubleArrow()) {
                if (!chainedAST[chainedAST.size - 1].TestAttr(Attribute.HAS_BROKEN)) {
                    ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_double_arrow_in_lambda, Peek(),
                        ConvertToken(Peek())).Emit()
                }
                ConsumeUntilAny({ =>
                    return SeeingAny([TokenKind.NL, TokenKind.SEMI, TokenKind.DOUBLE_ARROW, TokenKind.RCURL]) ||
                        SeeingCombinator(combinedDoubleArrow)
                }, targetTokenConsumed: false)
                if (!Skip(TokenKind.DOUBLE_ARROW)) {
                    SkipCombinedDoubleArrow()
                }
            } else {
                if (paramList.params.isEmpty() && !isTailClosure) {
                    let hasDoubleArrow = lastView.kind == TokenKind.DOUBLE_ARROW ||
                        Skip(TokenKind.DOUBLE_ARROW) || SkipCombinedDoubleArrow()
                    let hasWildcard = Seeing([TokenKind.WILDCARD, TokenKind.DOUBLE_ARROW]) ||
                        Seeing([TokenKind.WILDCARD, TokenKind.COMMA]) ||
                        SeeingTokenAndCombinator(TokenKind.WILDCARD, combinedDoubleArrow)
                    if (!hasDoubleArrow && !hasWildcard) {
                        ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_double_arrow_in_lambda, Peek(),
                            ConvertToken(Peek())).Emit()
                    }
                }
                if (lastView.kind == TokenKind.DOUBLE_ARROW || Skip(TokenKind.DOUBLE_ARROW) ||
                    SkipCombinedDoubleArrow()) {
                    funcBody.doubleArrowPos = lastView.Begin()
                }
            }
            funcBody.begin = lastView.Begin()
            funcBody.paramLists.add(paramList)
            let block = ParseExpressionOrDeclarations(ScopeKind.FUNC_BODY)
            funcBody.body = Some(block)
            funcBody.end = block.end
        }
        return funcBody
    }

    func ParseBaseLambdaExpr(): LambdaExpr {
        let ret = LambdaExpr()
        ret.begin = lastView.Begin()
        if (SeeingInvaildOperaterInLambdaExpr()) {
            Skip(TokenKind.IDENTIFIER)
            SkipKeyWordIdentifier()
            PeekView()
            ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_ccd_in_lambda, Peek(), ConvertToken(Peek())).Emit()
            ConsumeUntilAny({ =>
                return SeeingAny([TokenKind.NL, TokenKind.SEMI, TokenKind.DOUBLE_ARROW, TokenKind.RCURL]) ||
                    SeeingCombinator(combinedDoubleArrow)
            }, targetTokenConsumed: false)
        }
        return ret
    }

    func CheckCondition(expr: Expr): Bool {
        if (let Some(paren) <- (expr as ParenExpr)) {
            let child = paren.expr ?? return false
            return CheckCondition(child)
        }
        if (expr.astKind == ASTKind.LET_PATTERN_DESTRUCTOR) {
            return true
        }
        if (let Some(binary) <- (expr as BinaryExpr)) {
            var hasSubCondition = false
            if (let Some(left) <- binary.leftExpr) {
                hasSubCondition = CheckCondition(left)
            }
            if (let Some(right) <- binary.rightExpr) {
                hasSubCondition = CheckCondition(right) || hasSubCondition
            }
            if (hasSubCondition && binary.op != TokenKind.AND && binary.op != TokenKind.OR) {
                diag.DiagnoseRefactor(DiagKindRefactor.parse_expected_if_let_andand, binary.operatorPos).Emit()
                binary.isBroken = true
            }
            return hasSubCondition
        }
        return false
    }
}
