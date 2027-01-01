package cjcj::ast

import std.collection.*

extend ASTCloner {
    func CloneExpr(node: Option<Expr>, visitFunc: (Node, Node) -> Unit): Option<Expr> {
        if (let Some(value) <- node) {
            return CloneExpr(value, visitFunc)
        }
        return None
    }

    private func CloneBlock(node: Option<Block>, visitFunc: (Node, Node) -> Unit): Option<Block> {
        if (let Some(value) <- node) {
            return CloneBlock(value, visitFunc)
        }
        return None
    }

    private func CloneIfExpr(source: IfExpr, visitFunc: (Node, Node) -> Unit): IfExpr {
        let target = IfExpr()
        target.ifPos = source.ifPos
        target.leftParenPos = source.leftParenPos
        target.condExpr = CloneExpr(source.condExpr, visitFunc)
        target.rightParenPos = source.rightParenPos
        if (let Some(thenBody) <- source.thenBody) {
            target.thenBody = CloneExpr(thenBody, visitFunc) as Block
        }
        target.hasElse = source.hasElse
        target.isElseIf = source.isElseIf
        target.elsePos = source.elsePos
        target.elseBody = CloneExpr(source.elseBody, visitFunc)
        return target
    }

    private func CloneMacroExpandExpr(source: MacroExpandExpr, visitFunc: (Node, Node) -> Unit): MacroExpandExpr {
        let target = MacroExpandExpr()
        target.identifier = cloneIdentifier(source.identifier)
        target.invocation = CloneMacroInvocation(source.invocation)
        for (annotation in source.annotations) {
            if (let Some(cloned) <- (CloneNode(annotation, visitFunc) as Annotation)) { target.annotations.add(cloned) }
        }
        for (modifier in source.modifiers) {
            if (let Some(cloned) <- (CloneNode(modifier, visitFunc) as Modifier)) { target.modifiers.add(cloned) }
        }
        return target
    }

    private func CloneTokenPart(source: TokenPart, visitFunc: (Node, Node) -> Unit): TokenPart {
        let _ = visitFunc
        let target = TokenPart()
        for (token in source.tokens) { target.tokens.add(token) }
        return target
    }

    private func CloneQuoteExpr(source: QuoteExpr, visitFunc: (Node, Node) -> Unit): QuoteExpr {
        let target = QuoteExpr()
        for (expr in source.exprs) {
            target.exprs.add(CloneExpr(expr, visitFunc))
        }
        target.quotePos = source.quotePos
        target.leftParenPos = source.leftParenPos
        target.rightParenPos = source.rightParenPos
        return target
    }

    private func CloneTryExpr(source: TryExpr, visitFunc: (Node, Node) -> Unit): TryExpr {
        let target = TryExpr()
        target.tryPos = source.tryPos
        target.lParen = source.lParen
        for (resource in source.resourceSpec) {
            if (let Some(cloned) <- (CloneNode(resource, visitFunc) as VarDecl)) { target.resourceSpec.add(cloned) }
        }
        target.isDesugaredFromSyncBlock = source.isDesugaredFromSyncBlock
        target.isDesugaredFromTryWithResources = source.isDesugaredFromTryWithResources
        target.isIllegalResourceSpec = source.isIllegalResourceSpec
        target.tryBlock = CloneBlock(source.tryBlock, visitFunc)
        for (pos in source.catchPosVector) { target.catchPosVector.add(pos) }
        for (block in source.catchBlocks) {
            target.catchBlocks.add(CloneBlock(block, visitFunc))
        }
        for (pattern in source.catchPatterns) {
            target.catchPatterns.add(ClonePattern(pattern, visitFunc))
        }
        for (handler in source.handlers) { target.handlers.add(cloneHandler(handler, visitFunc)) }
        target.finallyPos = source.finallyPos
        target.finallyBlock = CloneBlock(source.finallyBlock, visitFunc)
        for (pos in source.resourceSpecCommaPos) { target.resourceSpecCommaPos.add(pos) }
        target.rParen = source.rParen
        for (pos in source.catchLParenPosVector) { target.catchLParenPosVector.add(pos) }
        for (pos in source.catchRParenPosVector) { target.catchRParenPosVector.add(pos) }
        if (let Some(lambda) <- source.tryLambda) {
            if (let Some(cloned) <- (CloneExpr(lambda, visitFunc) as LambdaExpr)) { target.tryLambda = cloned }
        }
        if (let Some(lambda) <- source.finallyLambda) {
            if (let Some(cloned) <- (CloneExpr(lambda, visitFunc) as LambdaExpr)) { target.finallyLambda = cloned }
        }
        return target
    }

    private func CloneExclaveExpr(source: ExclaveExpr, visitFunc: (Node, Node) -> Unit): ExclaveExpr {
        let target = ExclaveExpr()
        target.body = CloneBlock(source.body, visitFunc)
        return target
    }

    private func cloneAsmOperand(src: AsmOperand, visitFunc: (Node, Node) -> Unit): AsmOperand {
        let dst = AsmOperand()
        dst.name = src.name
        dst.namePos = src.namePos
        dst.kind = src.kind
        dst.kindPos = src.kindPos
        dst.regSpec = src.regSpec
        dst.regIsQuoted = src.regIsQuoted
        dst.regPos = src.regPos
        dst.inExpr = CloneExpr(src.inExpr, visitFunc)
        dst.outExpr = if (src.isSplitInOut || src.inExpr.isNone()) { CloneExpr(src.outExpr, visitFunc) } else { None }
        dst.isWildcardOut = src.isWildcardOut
        dst.isSplitInOut = src.isSplitInOut
        dst.constEvalValue = src.constEvalValue
        dst.symMangledName = src.symMangledName
        dst.begin = src.begin
        dst.end = src.end
        return dst
    }

    private func CloneInlineAsmExpr(source: InlineAsmExpr, visitFunc: (Node, Node) -> Unit): InlineAsmExpr {
        let target = InlineAsmExpr()
        copyInlineAsmFields(source, target, visitFunc)
        return target
    }

    private func copyInlineAsmFields(src: InlineAsmExpr, dst: InlineAsmExpr, visitFunc: (Node, Node) -> Unit): Unit {
        dst.templates.clear()
        for (t in src.templates) { dst.templates.add(t) }
        dst.templatePositions.clear()
        for (p in src.templatePositions) { dst.templatePositions.add(p) }
        dst.operands.clear()
        for (op in src.operands) { dst.operands.add(cloneAsmOperand(op, visitFunc)) }
        dst.optionEntries.clear()
        for (opt in src.optionEntries) { dst.optionEntries.add(AsmOptionEntry(opt.name, opt.pos)) }
        dst.clobberAbis.clear()
        for (abi in src.clobberAbis) { dst.clobberAbis.add(AsmClobberAbiEntry(abi.abi, abi.pos)) }
        dst.optionsMask = src.optionsMask
        dst.loweredTemplate = src.loweredTemplate
        dst.loweredConstraints = src.loweredConstraints
        dst.isIntelDialect = src.isIntelDialect
        dst.leftParenPos = src.leftParenPos
        dst.rightParenPos = src.rightParenPos
    }

    func CloneGlobalAsmDecl(source: GlobalAsmDecl, visitFunc: (Node, Node) -> Unit): GlobalAsmDecl {
        let target = GlobalAsmDecl()
        copyGlobalAsmFields(source, target, visitFunc)
        return target
    }

    private func copyGlobalAsmFields(src: GlobalAsmDecl, dst: GlobalAsmDecl, visitFunc: (Node, Node) -> Unit): Unit {
        dst.templates.clear()
        for (t in src.templates) { dst.templates.add(t) }
        dst.templatePositions.clear()
        for (p in src.templatePositions) { dst.templatePositions.add(p) }
        dst.operands.clear()
        for (op in src.operands) { dst.operands.add(cloneAsmOperand(op, visitFunc)) }
        dst.optionEntries.clear()
        for (opt in src.optionEntries) { dst.optionEntries.add(AsmOptionEntry(opt.name, opt.pos)) }
        dst.optionsMask = src.optionsMask
        dst.loweredAsm = src.loweredAsm
        dst.leftParenPos = src.leftParenPos
        dst.rightParenPos = src.rightParenPos
    }

    private func CloneThrowExpr(source: ThrowExpr, visitFunc: (Node, Node) -> Unit): ThrowExpr {
        let target = ThrowExpr()
        target.throwPos = source.throwPos
        target.expr = CloneExpr(source.expr, visitFunc)
        return target
    }

    private func ClonePerformExpr(source: PerformExpr, visitFunc: (Node, Node) -> Unit): PerformExpr {
        let target = PerformExpr()
        target.performPos = source.performPos
        target.expr = CloneExpr(source.expr, visitFunc)
        return target
    }

    private func CloneResumeExpr(source: ResumeExpr, visitFunc: (Node, Node) -> Unit): ResumeExpr {
        let target = ResumeExpr()
        target.resumePos = source.resumePos
        target.withPos = source.withPos
        target.withExpr = CloneExpr(source.withExpr, visitFunc)
        target.throwingPos = source.throwingPos
        target.throwingExpr = CloneExpr(source.throwingExpr, visitFunc)
        return target
    }

    private func CloneReturnExpr(source: ReturnExpr, visitFunc: (Node, Node) -> Unit): ReturnExpr {
        let target = ReturnExpr()
        target.returnPos = source.returnPos
        target.expr = CloneExpr(source.expr, visitFunc)
        target.refFuncBody = source.refFuncBody
        return target
    }

    private func CloneWhileExpr(source: WhileExpr, visitFunc: (Node, Node) -> Unit): WhileExpr {
        let target = WhileExpr()
        target.whilePos = source.whilePos
        target.leftParenPos = source.leftParenPos
        target.condExpr = CloneExpr(source.condExpr, visitFunc)
        target.body = CloneBlock(source.body, visitFunc)
        target.rightParenPos = source.rightParenPos
        return target
    }

    private func CloneDoWhileExpr(source: DoWhileExpr, visitFunc: (Node, Node) -> Unit): DoWhileExpr {
        let target = DoWhileExpr()
        target.doPos = source.doPos
        target.body = CloneBlock(source.body, visitFunc)
        target.whilePos = source.whilePos
        target.leftParenPos = source.leftParenPos
        target.condExpr = CloneExpr(source.condExpr, visitFunc)
        target.rightParenPos = source.rightParenPos
        return target
    }

    private func CloneAssignExpr(source: AssignExpr, visitFunc: (Node, Node) -> Unit): AssignExpr {
        let target = AssignExpr()
        target.leftValue = CloneExpr(source.leftValue, visitFunc)
        target.op = source.op
        target.rightExpr = CloneExpr(source.rightExpr, visitFunc)
        target.isCompound = source.isCompound
        target.assignPos = source.assignPos
        return target
    }

    private func CloneIncOrDecExpr(source: IncOrDecExpr, visitFunc: (Node, Node) -> Unit): IncOrDecExpr {
        let target = IncOrDecExpr()
        target.op = source.op
        target.operatorPos = source.operatorPos
        target.expr = CloneExpr(source.expr, visitFunc)
        return target
    }

    private func CloneUnaryExpr(source: UnaryExpr, visitFunc: (Node, Node) -> Unit): UnaryExpr {
        let target = UnaryExpr()
        target.op = source.op
        target.expr = CloneExpr(source.expr, visitFunc)
        target.operatorPos = source.operatorPos
        return target
    }

    private func CloneBinaryExpr(source: BinaryExpr, visitFunc: (Node, Node) -> Unit): BinaryExpr {
        let target = BinaryExpr()
        target.op = source.op
        target.leftExpr = CloneExpr(source.leftExpr, visitFunc)
        target.rightExpr = CloneExpr(source.rightExpr, visitFunc)
        target.operatorPos = source.operatorPos
        return target
    }

    private func CloneRangeExpr(source: RangeExpr, visitFunc: (Node, Node) -> Unit): RangeExpr {
        let target = RangeExpr()
        target.startExpr = CloneExpr(source.startExpr, visitFunc)
        target.rangePos = source.rangePos
        target.stopExpr = CloneExpr(source.stopExpr, visitFunc)
        target.colonPos = source.colonPos
        target.stepExpr = CloneExpr(source.stepExpr, visitFunc)
        target.isClosed = source.isClosed
        target.decl = source.decl
        return target
    }

    private func CloneSubscriptExpr(source: SubscriptExpr, visitFunc: (Node, Node) -> Unit): SubscriptExpr {
        let target = SubscriptExpr()
        target.baseExpr = CloneExpr(source.baseExpr, visitFunc)
        target.leftParenPos = source.leftParenPos
        for (expr in source.indexExprs) {
            target.indexExprs.add(CloneExpr(expr, visitFunc))
        }
        for (pos in source.commaPos) { target.commaPos.add(pos) }
        target.rightParenPos = source.rightParenPos
        target.isTupleAccess = source.isTupleAccess
        return target
    }

    private func CloneMemberAccess(source: MemberAccess, visitFunc: (Node, Node) -> Unit): MemberAccess {
        let target = MemberAccess()
        target.baseExpr = CloneExpr(source.baseExpr, visitFunc)
        target.dotPos = source.dotPos
        target.field = cloneSrcIdentifier(source.field)
        target.target = source.target
        if (let Some(targets) <- source.GetTargetsOrNone()) {
            for (decl in targets) { target.targets.add(decl) }
        }
        target.isPattern = source.isPattern
        target.isAlone = source.isAlone
        if (let Some(instTypes) <- source.GetInstantiationTypesOrNone()) {
            for (ty in instTypes) { target.instTys.add(ty) }
        }
        target.matchedParentTy = source.matchedParentTy
        target.callOrPattern = source.callOrPattern
        if (let Some(entries) <- source.GetFoundUpperBoundMapOrNone()) {
            for ((decl, upperBounds) in entries) {
                target.foundUpperBoundMap.add((decl, ArrayList<Ty>(upperBounds)))
            }
        }
        target.isExposedAccess = source.isExposedAccess
        if (let Some(typeArgs) <- source.GetTypeArgumentsOrNone()) {
            for (ty in typeArgs) {
                target.typeArguments.add(CloneType(ty, visitFunc))
            }
        }
        return target
    }

    private func CloneArgument(arg: FuncArg, visitFunc: (Node, Node) -> Unit): FuncArg {
        return (CloneNode(arg, visitFunc) as FuncArg) ?? throw IllegalStateException("Expected a cloned argument")
    }

    private func CloneCallExpr(source: CallExpr, visitFunc: (Node, Node) -> Unit): CallExpr {
        let target = CallExpr()
        target.baseFunc = CloneExpr(source.baseFunc, visitFunc)
        target.leftParenPos = source.leftParenPos
        target.modal = source.modal
        target.expectedLocalMode = source.expectedLocalMode
        target.needCheckToTokens = source.needCheckToTokens
        let cloneTable = HashMap<Node, FuncArg>(source.args.size)
        for (arg in source.args) {
            let cloned = CloneArgument(arg, visitFunc)
            target.args.add(cloned)
            cloneTable[arg] = cloned
        }
        if (let Some(sourceDesugarArgs) <- source.desugarArgs) {
            if (let Some(defaultArgs) <- source.GetDefaultArgsOrNone()) {
                for (arg in defaultArgs) {
                    let cloned = CloneArgument(arg, visitFunc)
                    target.defaultArgs.add(cloned)
                    cloneTable[arg] = cloned
                }
            }
            let clonedDesugarArgs = ArrayList<Option<FuncArg>>(sourceDesugarArgs.size)
            for (sourceArg in sourceDesugarArgs) {
                if (let Some(arg) <- sourceArg) {
                    clonedDesugarArgs.add(cloneTable.get(arg))
                } else {
                    clonedDesugarArgs.add(None)
                }
            }
            target.desugarArgs = Some(clonedDesugarArgs)
        }
        target.rightParenPos = source.rightParenPos
        target.resolvedFunction = source.resolvedFunction
        target.callKind = source.callKind
        target.sugarKind = source.sugarKind
        if (let Some(baseFunc) <- target.baseFunc) {
            if (let Some(member) <- (baseFunc as MemberAccess)) { member.callOrPattern = target }
        }
        return target
    }

    private func CloneParenExpr(source: ParenExpr, visitFunc: (Node, Node) -> Unit): ParenExpr {
        let target = ParenExpr()
        target.leftParenPos = source.leftParenPos
        target.expr = CloneExpr(source.expr, visitFunc)
        target.rightParenPos = source.rightParenPos
        return target
    }

    private func CloneLambdaExpr(source: LambdaExpr, visitFunc: (Node, Node) -> Unit): LambdaExpr {
        let target = if (let Some(body) <- source.funcBody) {
            let cloned = (CloneNode(body, visitFunc) as FuncBody) ?? throw IllegalStateException("Expected a cloned body")
            LambdaExpr(cloned)
        } else {
            LambdaExpr()
        }
        if (source.TestAttr(Attribute.MOCK_SUPPORTED)) { target.EnableAttr(Attribute.MOCK_SUPPORTED) }
        return target
    }

    private func CloneLitConstExpr(source: LitConstExpr, visitFunc: (Node, Node) -> Unit): LitConstExpr {
        let target = LitConstExpr(source.kind, source.stringValue)
        for (code in source.codepoint) { target.codepoint.add(code) }
        target.delimiterNum = source.delimiterNum
        target.stringKind = source.stringKind
        target.rawString = source.rawString
        if (let Some(refType) <- source.ref) {
            target.ref = CloneRefType(refType, visitFunc)
            if (let Some(clonedRef) <- target.ref) { visitFunc(refType, clonedRef) }
        }
        target.siExpr = if (let Some(expr) <- source.siExpr) { CloneExpr(expr, visitFunc) as StrInterpolationExpr } else { None }
        return target
    }

    private func CloneInterpolationExpr(source: InterpolationExpr, visitFunc: (Node, Node) -> Unit): InterpolationExpr {
        let target = InterpolationExpr()
        target.rawString = source.rawString
        target.dollarPos = source.dollarPos
        target.block = CloneBlock(source.block, visitFunc)
        return target
    }

    private func CloneStrInterpolationExpr(
        source: StrInterpolationExpr, visitFunc: (Node, Node) -> Unit): StrInterpolationExpr {
        let target = StrInterpolationExpr()
        target.rawString = source.rawString
        for (part in source.strParts) { target.strParts.add(part) }
        for (expr in source.strPartExprs) {
            target.strPartExprs.add(CloneExpr(expr, visitFunc))
        }
        return target
    }

    private func CloneArrayLit(source: ArrayLit, visitFunc: (Node, Node) -> Unit): ArrayLit {
        let target = ArrayLit()
        target.leftSquarePos = source.leftSquarePos
        for (expr in source.children) {
            target.children.add(CloneExpr(expr, visitFunc))
        }
        for (pos in source.commaPosVector) { target.commaPosVector.add(pos) }
        target.rightSquarePos = source.rightSquarePos
        target.initFunc = source.initFunc
        return target
    }

    private func CloneArrayExpr(source: ArrayExpr, visitFunc: (Node, Node) -> Unit): ArrayExpr {
        let target = ArrayExpr()
        target.typeNode = CloneType(source.typeNode, visitFunc)
        target.leftParenPos = source.leftParenPos
        for (arg in source.args) { target.args.add(CloneArgument(arg, visitFunc)) }
        for (pos in source.commaPosVector) { target.commaPosVector.add(pos) }
        target.rightParenPos = source.rightParenPos
        target.initFunc = source.initFunc
        target.isValueArray = source.isValueArray
        return target
    }

    private func ClonePointerExpr(source: PointerExpr, visitFunc: (Node, Node) -> Unit): PointerExpr {
        let target = PointerExpr()
        target.typeNode = CloneType(source.typeNode, visitFunc)
        target.arg = if (let Some(arg) <- source.arg) { CloneNode(arg, visitFunc) as FuncArg } else { None }
        return target
    }

    private func CloneTupleLit(source: TupleLit, visitFunc: (Node, Node) -> Unit): TupleLit {
        let target = TupleLit()
        target.leftParenPos = source.leftParenPos
        for (expr in source.children) {
            target.children.add(CloneExpr(expr, visitFunc))
        }
        for (pos in source.commaPosVector) { target.commaPosVector.add(pos) }
        target.rightParenPos = source.rightParenPos
        return target
    }

    private func CloneRefExpr(source: RefExpr, visitFunc: (Node, Node) -> Unit): RefExpr {
        let target = RefExpr(cloneSrcIdentifier(source.ref.identifier))
        target.leftAnglePos = source.leftAnglePos
        target.ref.target = source.ref.target
        if (let Some(targets) <- source.ref.GetTargetsOrNone()) {
            for (decl in targets) { target.ref.targets.add(decl) }
        }
        if (let Some(typeArgs) <- source.GetTypeArgumentsOrNone()) {
            for (ty in typeArgs) {
                target.typeArguments.add(CloneType(ty, visitFunc))
            }
        }
        target.rightAnglePos = source.rightAnglePos
        target.isSuper = source.isSuper
        target.isThis = source.isThis
        target.isAlone = source.isAlone
        if (let Some(instTypes) <- source.GetInstantiationTypesOrNone()) {
            for (ty in instTypes) { target.instTys.add(ty) }
        }
        target.matchedParentTy = source.matchedParentTy
        target.callOrPattern = source.callOrPattern
        return target
    }

    private func CloneForInExpr(source: ForInExpr, visitFunc: (Node, Node) -> Unit): ForInExpr {
        let target = ForInExpr()
        target.leftParenPos = source.leftParenPos
        target.rightParenPos = source.rightParenPos
        target.pattern = ClonePattern(source.pattern, visitFunc)
        target.inPos = source.inPos
        target.inExpression = CloneExpr(source.inExpression, visitFunc)
        target.wherePos = source.wherePos
        target.patternGuard = CloneExpr(source.patternGuard, visitFunc)
        target.patternInDesugarExpr = source.patternInDesugarExpr
        target.body = CloneBlock(source.body, visitFunc)
        target.forInKind = source.forInKind
        return target
    }

    private func CloneMatchExpr(source: MatchExpr, visitFunc: (Node, Node) -> Unit): MatchExpr {
        let target = MatchExpr()
        target.matchMode = source.matchMode
        target.sugarKind = source.sugarKind
        target.selector = CloneExpr(source.selector, visitFunc)
        for (matchCase in source.matchCases) {
            if (let Some(cloned) <- (CloneNode(matchCase, visitFunc) as MatchCase)) { target.matchCases.add(cloned) }
        }
        for (other in source.matchCaseOthers) {
            if (let Some(cloned) <- (CloneNode(other, visitFunc) as MatchCaseOther)) { target.matchCaseOthers.add(cloned) }
        }
        target.leftParenPos = source.leftParenPos
        target.rightParenPos = source.rightParenPos
        target.leftCurlPos = source.leftCurlPos
        target.rightCurlPos = source.rightCurlPos
        return target
    }

    private static func CloneJumpExpr(source: JumpExpr): JumpExpr {
        let target = JumpExpr()
        target.isBreak = source.isBreak
        target.refLoop = source.refLoop
        return target
    }

    private func CloneTypeConvExpr(source: TypeConvExpr, visitFunc: (Node, Node) -> Unit): TypeConvExpr {
        let target = TypeConvExpr()
        target.typeNode = CloneType(source.typeNode, visitFunc)
        target.expr = CloneExpr(source.expr, visitFunc)
        target.leftParenPos = source.leftParenPos
        target.rightParenPos = source.rightParenPos
        return target
    }

    private func CloneSpawnExpr(source: SpawnExpr, visitFunc: (Node, Node) -> Unit): SpawnExpr {
        let target = SpawnExpr()
        target.task = CloneExpr(source.task, visitFunc)
        target.arg = CloneExpr(source.arg, visitFunc)
        target.futureObj = if (let Some(decl) <- source.futureObj) { CloneDecl(decl, visitFunc) as VarDecl } else { None }
        target.spawnPos = source.spawnPos
        target.leftParenPos = source.leftParenPos
        target.rightParenPos = source.rightParenPos
        return target
    }

    private func CloneSynchronizedExpr(
        source: SynchronizedExpr, visitFunc: (Node, Node) -> Unit): SynchronizedExpr {
        let target = SynchronizedExpr()
        target.mutex = CloneExpr(source.mutex, visitFunc)
        target.body = CloneBlock(source.body, visitFunc)
        target.syncPos = source.syncPos
        target.leftParenPos = source.leftParenPos
        target.rightParenPos = source.rightParenPos
        return target
    }

    private static func CloneInvalidExpr(source: InvalidExpr): InvalidExpr {
        let target = InvalidExpr(source.begin)
        target.end = source.end
        target.value = source.value
        return target
    }

    private func CloneBlock(source: Block, visitFunc: (Node, Node) -> Unit): Block {
        let target = Block()
        CopyNodeField(source, target)
        target.unsafePos = source.unsafePos
        target.leftCurlPos = source.leftCurlPos
        for (node in source.body) { target.body.add(CloneNode(node, visitFunc)) }
        target.rightCurlPos = source.rightCurlPos
        target.EnableAttr(Attribute.COMPILER_ADD)
        return target
    }

    private func CloneTrailingClosureExpr(
        source: TrailingClosureExpr, visitFunc: (Node, Node) -> Unit): TrailingClosureExpr {
        let target = TrailingClosureExpr()
        target.leftLambda = source.leftLambda
        target.rightLambda = source.rightLambda
        target.expr = CloneExpr(source.expr, visitFunc)
        target.lambda = if (let Some(lambda) <- source.lambda) { CloneExpr(lambda, visitFunc) as LambdaExpr } else { None }
        return target
    }

    private func CloneIsExpr(source: IsExpr, visitFunc: (Node, Node) -> Unit): IsExpr {
        let target = IsExpr()
        target.leftExpr = CloneExpr(source.leftExpr, visitFunc)
        target.isType = CloneType(source.isType, visitFunc)
        target.isPos = source.isPos
        return target
    }

    private func CloneAsExpr(source: AsExpr, visitFunc: (Node, Node) -> Unit): AsExpr {
        let target = AsExpr()
        target.leftExpr = CloneExpr(source.leftExpr, visitFunc)
        target.asType = CloneType(source.asType, visitFunc)
        target.asPos = source.asPos
        return target
    }

    private func CloneOptionalExpr(source: OptionalExpr, visitFunc: (Node, Node) -> Unit): OptionalExpr {
        let target = OptionalExpr()
        target.baseExpr = CloneExpr(source.baseExpr, visitFunc)
        target.questPos = source.questPos
        return target
    }

    private func CloneOptionalChainExpr(
        source: OptionalChainExpr, visitFunc: (Node, Node) -> Unit): OptionalChainExpr {
        let target = OptionalChainExpr()
        target.expr = CloneExpr(source.expr, visitFunc)
        return target
    }

    private func CloneLetPatternDestructor(
        source: LetPatternDestructor, visitFunc: (Node, Node) -> Unit): LetPatternDestructor {
        let target = LetPatternDestructor()
        target.backarrowPos = source.backarrowPos
        for (pattern in source.patterns) {
            target.patterns.add(ClonePattern(pattern, visitFunc))
        }
        for (pos in source.orPos) { target.orPos.add(pos) }
        target.initializer = CloneExpr(source.initializer, visitFunc)
        return target
    }

    private func CloneIfAvailableExpr(
        source: IfAvailableExpr, visitFunc: (Node, Node) -> Unit): IfAvailableExpr {
        let target = IfAvailableExpr()
        if (let Some(arg) <- source.GetArg()) {
            target.SetArg(CloneFuncArg(arg, visitFunc))
        }
        if (let Some(first) <- source.GetLambda1() && let Some(cloned) <- (CloneExpr(first, visitFunc) as LambdaExpr)) {
            target.SetLambda1(cloned)
        }
        if (let Some(second) <- source.GetLambda2() && let Some(cloned) <- (CloneExpr(second, visitFunc) as LambdaExpr)) {
            target.SetLambda2(cloned)
        }
        return target
    }

    private func cloneHandler(source: Handler, visitFunc: (Node, Node) -> Unit): Handler {
        let target = Handler()
        target.pos = source.pos
        target.commandPattern = clonePattern(source.commandPattern, visitFunc)
        target.block = cloneBlock(source.block, visitFunc)
        target.desugaredLambda = if (let Some(lambda) <- source.desugaredLambda) { CloneNode(lambda, visitFunc) as LambdaExpr } else { None }
        target.commandResultTy = source.commandResultTy
        return target
    }

    func CloneExpr(source: Expr, visitFunc: (Node, Node) -> Unit): Expr {
        // Parsed slots and their desugaring can point to the same child.
        if (let Some(cloned) <- source2cloned.get(source)) {
            return (cloned as Expr) ?? throw IllegalStateException("Expected a cloned expression")
        }
        let clonedExpr: Expr = match (source) {
            case src: RefExpr => CloneRefExpr(src, visitFunc)
            case src: MemberAccess => CloneMemberAccess(src, visitFunc)
            case src: CallExpr => CloneCallExpr(src, visitFunc)
            case src: LitConstExpr => CloneLitConstExpr(src, visitFunc)
            case src: BinaryExpr => CloneBinaryExpr(src, visitFunc)
            case src: Block => CloneBlock(src, visitFunc)
            case src: IfExpr => CloneIfExpr(src, visitFunc)
            case src: PrimitiveTypeExpr => PrimitiveTypeExpr(src.typeKind)
            case src: MacroExpandExpr => CloneMacroExpandExpr(src, visitFunc)
            case src: TokenPart => CloneTokenPart(src, visitFunc)
            case src: QuoteExpr => CloneQuoteExpr(src, visitFunc)
            case src: TryExpr => CloneTryExpr(src, visitFunc)
            case src: ExclaveExpr => CloneExclaveExpr(src, visitFunc)
            case src: InlineAsmExpr => CloneInlineAsmExpr(src, visitFunc)
            case src: ThrowExpr => CloneThrowExpr(src, visitFunc)
            case src: PerformExpr => ClonePerformExpr(src, visitFunc)
            case src: ResumeExpr => CloneResumeExpr(src, visitFunc)
            case src: ReturnExpr => CloneReturnExpr(src, visitFunc)
            case src: WhileExpr => CloneWhileExpr(src, visitFunc)
            case src: DoWhileExpr => CloneDoWhileExpr(src, visitFunc)
            case src: AssignExpr => CloneAssignExpr(src, visitFunc)
            case src: IncOrDecExpr => CloneIncOrDecExpr(src, visitFunc)
            case src: UnaryExpr => CloneUnaryExpr(src, visitFunc)
            case src: RangeExpr => CloneRangeExpr(src, visitFunc)
            case src: SubscriptExpr => CloneSubscriptExpr(src, visitFunc)
            case src: ParenExpr => CloneParenExpr(src, visitFunc)
            case src: LambdaExpr => CloneLambdaExpr(src, visitFunc)
            case src: ArrayLit => CloneArrayLit(src, visitFunc)
            case src: ArrayExpr => CloneArrayExpr(src, visitFunc)
            case src: PointerExpr => ClonePointerExpr(src, visitFunc)
            case src: TupleLit => CloneTupleLit(src, visitFunc)
            case src: ForInExpr => CloneForInExpr(src, visitFunc)
            case src: MatchExpr => CloneMatchExpr(src, visitFunc)
            case src: JumpExpr => CloneJumpExpr(src)
            case src: TypeConvExpr => CloneTypeConvExpr(src, visitFunc)
            case src: SpawnExpr => CloneSpawnExpr(src, visitFunc)
            case src: SynchronizedExpr => CloneSynchronizedExpr(src, visitFunc)
            case src: InvalidExpr => CloneInvalidExpr(src)
            case src: InterpolationExpr => CloneInterpolationExpr(src, visitFunc)
            case src: StrInterpolationExpr => CloneStrInterpolationExpr(src, visitFunc)
            case src: TrailingClosureExpr => CloneTrailingClosureExpr(src, visitFunc)
            case src: IsExpr => CloneIsExpr(src, visitFunc)
            case src: AsExpr => CloneAsExpr(src, visitFunc)
            case src: OptionalExpr => CloneOptionalExpr(src, visitFunc)
            case src: OptionalChainExpr => CloneOptionalChainExpr(src, visitFunc)
            case _: WildcardExpr => WildcardExpr()
            case src: LetPatternDestructor => CloneLetPatternDestructor(src, visitFunc)
            case src: IfAvailableExpr => CloneIfAvailableExpr(src, visitFunc)
            case _ => InvalidExpr(source.begin)
        }
        if (clonedExpr.astKind != ASTKind.INVALID_EXPR) {
            CopyNodeField(source, clonedExpr)
            clonedExpr.isConst = source.isConst
            clonedExpr.isBaseFunc = source.isBaseFunc
            clonedExpr.isInFlowExpr = source.isInFlowExpr
            clonedExpr.CopyConstNumValueFrom(source)
            clonedExpr.hasSemi = source.hasSemi
            clonedExpr.semiPos = source.semiPos
            clonedExpr.mapExpr = if (let Some(mapExpr) <- source.mapExpr) {
                if (mapExpr == source) { clonedExpr } else { mapExpr }
            } else {
                None
            }
            clonedExpr.sourceExpr = source.sourceExpr
            clonedExpr.overflowStrategy = source.overflowStrategy
            if (let Some(desugared) <- source.desugarExpr && let None <- clonedExpr.desugarExpr) {
                clonedExpr.desugarExpr = CloneExpr(desugared, visitFunc)
            }
            clonedExpr.EnableAttr(Attribute.COMPILER_ADD)
            visitFunc(source, clonedExpr)
        }
        return clonedExpr
    }
}
