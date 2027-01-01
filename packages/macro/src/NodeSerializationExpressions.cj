package cjcj::macro_pkg

import cjcj::ast.{AssignExpr, SortModifierByPos, StringKindIndex}
import cjcj::basic.Errorln
import cjcj::flatbuffers.FlatBufferOffset
import std.collection.*

extend NodeWriter {
    public func SerializeExpr(expr: Option<Expr>): FlatBufferOffset {
        SerializeExpr(expr ?? return 0u32)
    }

    public func SerializeExpr(expr: Expr): FlatBufferOffset {
        match (expr.astKind) {
            case ASTKind.WILDCARD_EXPR => SerializeWildcardExpr(expr)
            case ASTKind.BINARY_EXPR => SerializeBinaryExpr(expr)
            case ASTKind.LIT_CONST_EXPR => SerializeLitConstExpr(expr)
            case ASTKind.UNARY_EXPR => SerializeUnaryExpr(expr)
            case ASTKind.PAREN_EXPR => SerializeParenExpr(expr)
            case ASTKind.CALL_EXPR => SerializeCallExpr(expr)
            case ASTKind.REF_EXPR => SerializeRefExpr(expr)
            case ASTKind.RETURN_EXPR => SerializeReturnExpr(expr)
            case ASTKind.ASSIGN_EXPR => SerializeAssignExpr(expr)
            case ASTKind.MEMBER_ACCESS => SerializeMemberAccess(expr)
            case ASTKind.IF_EXPR => SerializeIfExpr(expr)
            case ASTKind.BLOCK => SerializeBlockExpr(expr)
            case ASTKind.LAMBDA_EXPR => SerializeLambdaExpr(expr)
            case ASTKind.TYPE_CONV_EXPR => SerializeTypeConvExpr(expr)
            case ASTKind.FOR_IN_EXPR => SerializeForInExpr(expr)
            case ASTKind.ARRAY_LIT => SerializeArrayLit(expr)
            case ASTKind.TUPLE_LIT => SerializeTupleLit(expr)
            case ASTKind.SUBSCRIPT_EXPR => SerializeSubscriptExpr(expr)
            case ASTKind.RANGE_EXPR => SerializeRangeExpr(expr)
            case ASTKind.MATCH_EXPR => SerializeMatchExpr(expr)
            case ASTKind.TRY_EXPR => SerializeTryExpr(expr)
            case ASTKind.THROW_EXPR => SerializeThrowExpr(expr)
            case ASTKind.PERFORM_EXPR => SerializePerformExpr(expr)
            case ASTKind.RESUME_EXPR => SerializeResumeExpr(expr)
            case ASTKind.JUMP_EXPR => SerializeJumpExpr(expr)
            case ASTKind.WHILE_EXPR => SerializeWhileExpr(expr)
            case ASTKind.DO_WHILE_EXPR => SerializeDoWhileExpr(expr)
            case ASTKind.INC_OR_DEC_EXPR => SerializeIncOrDecExpr(expr)
            case ASTKind.TOKEN_PART => SerializeTokenPart(expr)
            case ASTKind.QUOTE_EXPR => SerializeQuoteExpr(expr)
            case ASTKind.IS_EXPR => SerializeIsExpr(expr)
            case ASTKind.AS_EXPR => SerializeAsExpr(expr)
            case ASTKind.SPAWN_EXPR => SerializeSpawnExpr(expr)
            case ASTKind.SYNCHRONIZED_EXPR => SerializeSynchronizedExpr(expr)
            case ASTKind.OPTIONAL_EXPR => SerializeOptionalExpr(expr)
            case ASTKind.OPTIONAL_CHAIN_EXPR => SerializeOptionalChainExpr(expr)
            case ASTKind.TRAIL_CLOSURE_EXPR => SerializeTrailingClosureExpr(expr)
            case ASTKind.PRIMITIVE_TYPE_EXPR => SerializePrimitiveTypeExpr(expr)
            case ASTKind.LET_PATTERN_DESTRUCTOR => SerializeLetPatternDestructor(expr)
            case ASTKind.MACRO_EXPAND_EXPR => SerializeMacroExpandExpr(expr)
            case ASTKind.ARRAY_EXPR => SerializeArrayExpr(expr)
            case _ =>
                Errorln("Expr Not Supported in Libast Yet\n")
                0u32
        }
    }

    public func SerializeWildcardExpr(expr: Expr): FlatBufferOffset {
        let wildcardExpr = (expr as WildcardExpr) ?? throw NoneValueException("Expected WildcardExpr")
        let fbNodeBase = SerializeNodeBase(wildcardExpr)
        let fbWildcardExpr = CreateWildcardExpr(builder, fbNodeBase)
        return CreateExpr(builder, fbNodeBase, AnyExpr_WILDCARD_EXPR, fbWildcardExpr)
    }

    public func SerializeBinaryExpr(expr: Expr): FlatBufferOffset {
        let binaryExpr = (expr as BinaryExpr) ?? throw NoneValueException("Expected BinaryExpr")
        let fbNodeBase = SerializeNodeBase(binaryExpr)
        let leftExpr = SerializeExpr(binaryExpr.leftExpr)
        let rightExpr = SerializeExpr(binaryExpr.rightExpr)
        let operatorPos = FlatPosCreateHelper(binaryExpr.operatorPos)
        let fbBinaryExpr = CreateBinaryExpr(builder, fbNodeBase, leftExpr, rightExpr, UInt16(TokenKindIndex(binaryExpr.op)),
            operatorPos)
        return CreateExpr(builder, fbNodeBase, AnyExpr_BINARY_EXPR, fbBinaryExpr)
    }

    public func SerializeIsExpr(expr: Expr): FlatBufferOffset {
        let isExpr = (expr as IsExpr) ?? throw NoneValueException("Expected IsExpr")
        let fbNodeBase = SerializeNodeBase(isExpr)
        let leftExpr = SerializeExpr(isExpr.leftExpr)
        let isType = SerializeType(isExpr.isType)
        let isPos = FlatPosCreateHelper(isExpr.isPos)
        let fbIsExpr = CreateIsExpr(builder, fbNodeBase, leftExpr, isType, isPos)
        return CreateExpr(builder, fbNodeBase, AnyExpr_IS_EXPR, fbIsExpr)
    }

    public func SerializeAsExpr(expr: Expr): FlatBufferOffset {
        let asExpr = (expr as AsExpr) ?? throw NoneValueException("Expected AsExpr")
        let fbNodeBase = SerializeNodeBase(asExpr)
        let leftExpr = SerializeExpr(asExpr.leftExpr)
        let asType = SerializeType(asExpr.asType)
        let asPos = FlatPosCreateHelper(asExpr.asPos)
        let fbAsExpr = CreateAsExpr(builder, fbNodeBase, leftExpr, asType, asPos)
        return CreateExpr(builder, fbNodeBase, AnyExpr_AS_EXPR, fbAsExpr)
    }

    public func SerializeLitConstExpr(expr: Expr): FlatBufferOffset {
        let litConstExpr = (expr as LitConstExpr) ?? throw NoneValueException("Expected LitConstExpr")
        let fbNodeBase = SerializeNodeBase(litConstExpr)
        let value = builder.CreateString(litConstExpr.rawString)
        let fbLitConstExpr = CreateLitConstExpr(builder, fbNodeBase, value,
            UInt16(LitConstKindIndex(litConstExpr.kind)), UInt16(litConstExpr.delimiterNum),
            UInt16(StringKindIndex(litConstExpr.stringKind)), litConstExpr.isSingleQuote)
        return CreateExpr(builder, fbNodeBase, AnyExpr_LIT_CONST_EXPR, fbLitConstExpr)
    }

    public func SerializeUnaryExpr(expr: Expr): FlatBufferOffset {
        let unaryExpr = (expr as UnaryExpr) ?? throw NoneValueException("Expected UnaryExpr")
        let fbNodeBase = SerializeNodeBase(unaryExpr)
        let onlyExpr = SerializeExpr(unaryExpr.expr)
        let op = UInt16(TokenKindIndex(unaryExpr.op))
        let operatorPos = FlatPosCreateHelper(unaryExpr.operatorPos)
        let fbUnaryExpr = CreateUnaryExpr(builder, fbNodeBase, onlyExpr, op, operatorPos)
        return CreateExpr(builder, fbNodeBase, AnyExpr_UNARY_EXPR, fbUnaryExpr)
    }

    public func SerializeParenExpr(expr: Expr): FlatBufferOffset {
        let parenExpr = (expr as ParenExpr) ?? throw NoneValueException("Expected ParenExpr")
        let fbNodeBase = SerializeNodeBase(parenExpr)
        let onlyExpr = SerializeExpr(parenExpr.expr)
        let leftParenPos = FlatPosCreateHelper(parenExpr.leftParenPos)
        let rightParenPos = FlatPosCreateHelper(parenExpr.rightParenPos)
        let fbParenExpr = CreateParenExpr(builder, fbNodeBase, leftParenPos, onlyExpr, rightParenPos)
        return CreateExpr(builder, fbNodeBase, AnyExpr_PAREN_EXPR, fbParenExpr)
    }

    public func SerializeFuncArg(funcArg: Option<FuncArg>): FlatBufferOffset {
        SerializeFuncArg(funcArg ?? return 0u32)
    }

    public func SerializeFuncArg(funcArg: FuncArg): FlatBufferOffset {
        let base = SerializeNodeBase(funcArg)
        let name = builder.CreateString(funcArg.name.GetRawText())
        let namePos = FlatPosCreateHelper(funcArg.name.GetRawPos())
        let colonPos = FlatPosCreateHelper(funcArg.colonPos)
        let fbExpr = SerializeExpr(funcArg.expr)
        let commaPos = FlatPosCreateHelper(funcArg.commaPos)
        return CreateFuncArg(builder, base, name, namePos, colonPos, fbExpr, commaPos, funcArg.withInout)
    }

    public func SerializeCallExpr(callExpr: Option<CallExpr>): FlatBufferOffset {
        SerializeCallExpr(callExpr ?? return 0u32)
    }

    public func SerializeCallExpr(callExpr: CallExpr): FlatBufferOffset {
        let fbNodeBase = SerializeNodeBase(callExpr)
        let fbBaseFunc = SerializeExpr(callExpr.baseFunc)
        let leftParenPos = FlatPosCreateHelper(callExpr.leftParenPos)
        let rightParenPos = FlatPosCreateHelper(callExpr.rightParenPos)
        let fbArgs = FlatVectorCreateHelper(callExpr.args, { arg: FuncArg => SerializeFuncArg(arg) })
        return CreateCallExpr(builder, fbNodeBase, fbBaseFunc, leftParenPos, fbArgs, rightParenPos,
            SerializeModalInfo(callExpr.modal))
    }

    public func SerializeCallExpr(expr: Expr): FlatBufferOffset {
        let callExpr = (expr as CallExpr) ?? throw NoneValueException("Expected CallExpr")
        let fbCallExpr = SerializeCallExpr(callExpr)
        return CreateExpr(builder, SerializeNodeBase(callExpr), AnyExpr_CALL_EXPR, fbCallExpr)
    }

    public func SerializeRefExpr(refExpr: Option<RefExpr>): FlatBufferOffset {
        SerializeRefExpr(refExpr ?? return 0u32)
    }

    public func SerializeRefExpr(refExpr: RefExpr): FlatBufferOffset {
        let fbNodeBase = SerializeNodeBase(refExpr)
        let refValue = refExpr.ref
        let identifier = builder.CreateString(refValue.identifier.GetRawText())
        let identifierPos = FlatPosCreateHelper(refValue.identifier.GetRawPos())
        let fbRef = CreateReference(builder, identifier, identifierPos)
        let leftAnglePos = FlatPosCreateHelper(refExpr.leftAnglePos)
        let fbTypeVec = FlatVectorCreateHelper(refExpr.typeArguments, { typeItem: Type => SerializeType(typeItem) })
        let rightAnglePos = FlatPosCreateHelper(refExpr.rightAnglePos)
        return CreateRefExpr(builder, fbNodeBase, fbRef, leftAnglePos, fbTypeVec, rightAnglePos, refExpr.isThis,
            refExpr.isSuper, refExpr.isQuoteDollar)
    }

    public func SerializeRefExpr(expr: Expr): FlatBufferOffset {
        let refExpr = (expr as RefExpr) ?? throw NoneValueException("Expected RefExpr")
        let fbRefExpr = SerializeRefExpr(refExpr)
        return CreateExpr(builder, SerializeNodeBase(refExpr), AnyExpr_REF_EXPR, fbRefExpr)
    }

    public func SerializeBlockExpr(expr: Expr): FlatBufferOffset {
        let block = (expr as Block) ?? throw NoneValueException("Expected Block")
        let fbBlock = SerializeBlock(block)
        return CreateExpr(builder, SerializeNodeBase(block), AnyExpr_BLOCK, fbBlock)
    }

    public func SerializeAssignExpr(expr: Expr): FlatBufferOffset {
        let assignExpr = (expr as AssignExpr) ?? throw NoneValueException("Expected AssignExpr")
        let fbNodeBase = SerializeNodeBase(assignExpr)
        let fbLeftValue = SerializeExpr(assignExpr.leftValue)
        let assignOp = UInt16(TokenKindIndex(assignExpr.op))
        let assignPos = FlatPosCreateHelper(assignExpr.assignPos)
        let fbRightExpr = SerializeExpr(assignExpr.rightExpr)
        let fbAssignExpr = CreateAssignExpr(builder, fbNodeBase, fbLeftValue, assignOp, assignPos, fbRightExpr)
        return CreateExpr(builder, fbNodeBase, AnyExpr_ASSIGN_EXPR, fbAssignExpr)
    }

    public func SerializeMemberAccess(expr: Expr): FlatBufferOffset {
        let memberAccess = (expr as MemberAccess) ?? throw NoneValueException("Expected MemberAccess")
        let fbNodeBase = SerializeNodeBase(memberAccess)
        let fbBaseExpr = SerializeExpr(memberAccess.baseExpr)
        let dotPos = FlatPosCreateHelper(memberAccess.dotPos)
        let field = builder.CreateString(memberAccess.field.GetRawText())
        let fieldPos = FlatPosCreateHelper(memberAccess.field.GetRawPos())
        let fbTypeArguments = FlatVectorCreateHelper(memberAccess.typeArguments, { typeItem: Type =>
            SerializeType(typeItem)
        })
        let leftAnglePos = FlatPosCreateHelper(memberAccess.leftAnglePos)
        let rightAnglePos = FlatPosCreateHelper(memberAccess.rightAnglePos)
        let fbMemberAccess = CreateMemberAccess(builder, fbNodeBase, fbBaseExpr, dotPos, field, fieldPos, leftAnglePos,
            fbTypeArguments, rightAnglePos)
        return CreateExpr(builder, fbNodeBase, AnyExpr_MEMBER_ACCESS, fbMemberAccess)
    }

    public func SerializeArrayLit(expr: Expr): FlatBufferOffset {
        let arrayLit = (expr as ArrayLit) ?? throw NoneValueException("Expected ArrayLit")
        let fbNodeBase = SerializeNodeBase(arrayLit)
        let leftCurlPos = FlatPosCreateHelper(arrayLit.leftSquarePos)
        let fbExs = FlatVectorCreateHelper(arrayLit.children, { child: Expr => SerializeExpr(child) })
        let commaPosVector = CreatePositionVector(arrayLit.commaPosVector)
        let rightCurlPos = FlatPosCreateHelper(arrayLit.rightSquarePos)
        let fbArrayLit = CreateArrayLit(builder, fbNodeBase, leftCurlPos, fbExs, commaPosVector, rightCurlPos)
        return CreateExpr(builder, fbNodeBase, AnyExpr_ARRAY_LIT, fbArrayLit)
    }

    public func SerializeTupleLit(expr: Expr): FlatBufferOffset {
        let tupleLit = (expr as TupleLit) ?? throw NoneValueException("Expected TupleLit")
        let fbNodeBase = SerializeNodeBase(tupleLit)
        let leftParenPos = FlatPosCreateHelper(tupleLit.leftParenPos)
        let fbExs = FlatVectorCreateHelper(tupleLit.children, { child: Expr => SerializeExpr(child) })
        let commaPositions = CreatePositionVector(tupleLit.commaPosVector)
        let rightParenPos = FlatPosCreateHelper(tupleLit.rightParenPos)
        let fbTupleLit = CreateTupleLit(builder, fbNodeBase, leftParenPos, fbExs, commaPositions, rightParenPos)
        return CreateExpr(builder, fbNodeBase, AnyExpr_TUPLE_LIT, fbTupleLit)
    }

    public func SerializeSubscriptExpr(expr: Expr): FlatBufferOffset {
        let subscriptExpr = (expr as SubscriptExpr) ?? throw NoneValueException("Expected SubscriptExpr")
        let fbNodeBase = SerializeNodeBase(subscriptExpr)
        let fbBaseExpr = SerializeExpr(subscriptExpr.baseExpr)
        let leftSquarePos = FlatPosCreateHelper(subscriptExpr.leftParenPos)
        let fbIndexExprs = FlatVectorCreateHelper(subscriptExpr.indexExprs, { child: Expr => SerializeExpr(child) })
        let rightSquarePos = FlatPosCreateHelper(subscriptExpr.rightParenPos)
        let fbSubscriptExpr = CreateSubscriptExpr(builder, fbNodeBase, fbBaseExpr, leftSquarePos, fbIndexExprs,
            rightSquarePos, subscriptExpr.isTupleAccess)
        return CreateExpr(builder, fbNodeBase, AnyExpr_SUBSCRIPT_EXPR, fbSubscriptExpr)
    }

    public func SerializeRangeExpr(expr: Expr): FlatBufferOffset {
        let rangeExpr = (expr as RangeExpr) ?? throw NoneValueException("Expected RangeExpr")
        let fbNodeBase = SerializeNodeBase(rangeExpr)
        let fbStartExpr = SerializeExpr(rangeExpr.startExpr)
        let rangePos = FlatPosCreateHelper(rangeExpr.rangePos)
        let fbStopExpr = SerializeExpr(rangeExpr.stopExpr)
        let colonPos = FlatPosCreateHelper(rangeExpr.colonPos)
        let fbStepExpr = SerializeExpr(rangeExpr.stepExpr)
        let fbRangeExpr = CreateRangeExpr(builder, fbNodeBase, fbStartExpr, rangePos, fbStopExpr, colonPos, fbStepExpr,
            rangeExpr.isClosed)
        return CreateExpr(builder, fbNodeBase, AnyExpr_RANGE_EXPR, fbRangeExpr)
    }

    public func SerializeLambdaExpr(lambdaExpr: Option<LambdaExpr>): FlatBufferOffset {
        SerializeLambdaExpr(lambdaExpr ?? return 0u32)
    }

    public func SerializeLambdaExpr(lambdaExpr: LambdaExpr): FlatBufferOffset {
        let fbNodeBase = SerializeNodeBase(lambdaExpr)
        let fbBody = SerializeFuncBody(lambdaExpr.funcBody)
        let mockSupported = lambdaExpr.TestAttr(Attribute.MOCK_SUPPORTED)
        return CreateLambdaExpr(builder, fbNodeBase, fbBody, mockSupported)
    }

    public func SerializeLambdaExpr(expr: Expr): FlatBufferOffset {
        let lambdaExpr = (expr as LambdaExpr) ?? throw NoneValueException("Expected LambdaExpr")
        let fbLambdaExpr = SerializeLambdaExpr(lambdaExpr)
        return CreateExpr(builder, SerializeNodeBase(lambdaExpr), AnyExpr_LAMBDA_EXPR, fbLambdaExpr)
    }

    public func SerializeSpawnExpr(expr: Expr): FlatBufferOffset {
        let spawnExpr = (expr as SpawnExpr) ?? throw NoneValueException("Expected SpawnExpr")
        let fbNodeBase = SerializeNodeBase(spawnExpr)
        let spawnPos = FlatPosCreateHelper(spawnExpr.spawnPos)
        let taskExpr = SerializeExpr(spawnExpr.task)
        let hasArg = spawnExpr.arg.isSome()
        let spawnArgExpr = SerializeExpr(spawnExpr.arg)
        let leftParenPos = FlatPosCreateHelper(spawnExpr.leftParenPos)
        let rightParenPos = FlatPosCreateHelper(spawnExpr.rightParenPos)
        let fbSpawnExpr = CreateSpawnExpr(builder, fbNodeBase, spawnPos, taskExpr, hasArg, spawnArgExpr, leftParenPos,
            rightParenPos)
        return CreateExpr(builder, fbNodeBase, AnyExpr_SPAWN_EXPR, fbSpawnExpr)
    }

    public func SerializeSynchronizedExpr(expr: Expr): FlatBufferOffset {
        let synchronizedExpr = (expr as SynchronizedExpr) ?? throw NoneValueException("Expected SynchronizedExpr")
        let fbNodeBase = SerializeNodeBase(synchronizedExpr)
        let syncPos = FlatPosCreateHelper(synchronizedExpr.syncPos)
        let leftParenPos = FlatPosCreateHelper(synchronizedExpr.leftParenPos)
        let mutexExpr = SerializeExpr(synchronizedExpr.mutex)
        let rightParenPos = FlatPosCreateHelper(synchronizedExpr.rightParenPos)
        let body = SerializeBlock(synchronizedExpr.body)
        let fbSynchronizedExpr = CreateSynchronizedExpr(builder, fbNodeBase, syncPos, leftParenPos, mutexExpr,
            rightParenPos, body)
        return CreateExpr(builder, fbNodeBase, AnyExpr_SYNCHRONIZED_EXPR, fbSynchronizedExpr)
    }

    public func SerializeTrailingClosureExpr(expr: Expr): FlatBufferOffset {
        let trailingClosureExpr = (expr as TrailingClosureExpr) ?? throw NoneValueException("Expected TrailingClosureExpr")
        let fbNodeBase = SerializeNodeBase(trailingClosureExpr)
        let leftLambdaPos = FlatPosCreateHelper(trailingClosureExpr.leftLambda)
        let fbExpr = SerializeExpr(trailingClosureExpr.expr)
        let fbLambdaExpr = SerializeLambdaExpr(trailingClosureExpr.lambda)
        let rightLambdaPos = FlatPosCreateHelper(trailingClosureExpr.rightLambda)
        let fbTrailingClosureExpr = CreateTrailingClosureExpr(builder, fbNodeBase, leftLambdaPos, fbExpr, fbLambdaExpr,
            rightLambdaPos)
        return CreateExpr(builder, fbNodeBase, AnyExpr_TRAILING_CLOSURE_EXPR, fbTrailingClosureExpr)
    }

    public func SerializeTypeConvExpr(expr: Expr): FlatBufferOffset {
        let typeConvExpr = (expr as TypeConvExpr) ?? throw NoneValueException("Expected TypeConvExpr")
        let fbNodeBase = SerializeNodeBase(typeConvExpr)
        let fbPrimitiveType = SerializeType(typeConvExpr.typeNode)
        let leftParenPos = FlatPosCreateHelper(typeConvExpr.leftParenPos)
        let fbExpr = SerializeExpr(typeConvExpr.expr)
        let rightParenPos = FlatPosCreateHelper(typeConvExpr.rightParenPos)
        let fbTypeConvExpr = CreateTypeConvExpr(builder, fbNodeBase, fbPrimitiveType, leftParenPos, fbExpr,
            rightParenPos)
        return CreateExpr(builder, fbNodeBase, AnyExpr_TYPE_CONV_EXPR, fbTypeConvExpr)
    }

    public func SerializePrimitiveTypeExpr(expr: Expr): FlatBufferOffset {
        let primitiveTypeExpr = (expr as PrimitiveTypeExpr) ?? throw NoneValueException("Expected PrimitiveTypeExpr")
        let fbTypeBase = SerializeNodeBase(primitiveTypeExpr)
        let typeKind = UInt16(TypeKindIndex(primitiveTypeExpr.typeKind))
        let fbPrimTypeExpr = CreatePrimitiveTypeExpr(builder, fbTypeBase, typeKind)
        return CreateExpr(builder, fbTypeBase, AnyExpr_PRIMITIVE_TYPE_EXPR, fbPrimTypeExpr)
    }

    public func SerializeIncOrDecExpr(expr: Expr): FlatBufferOffset {
        let incOrDecExpr = (expr as IncOrDecExpr) ?? throw NoneValueException("Expected IncOrDecExpr")
        let base = SerializeNodeBase(incOrDecExpr)
        let op = UInt16(TokenKindIndex(incOrDecExpr.op))
        let operatorPos = FlatPosCreateHelper(incOrDecExpr.operatorPos)
        let expr0 = SerializeExpr(incOrDecExpr.expr)
        let fbIncOrDecExpr = CreateIncOrDecExpr(builder, base, op, operatorPos, expr0)
        return CreateExpr(builder, base, AnyExpr_INC_OR_DEC_EXPR, fbIncOrDecExpr)
    }

    public func SerializeOptionalExpr(expr: Expr): FlatBufferOffset {
        let optionalExpr = (expr as OptionalExpr) ?? throw NoneValueException("Expected OptionalExpr")
        let fbNodeBase = SerializeNodeBase(optionalExpr)
        let baseExpr = SerializeExpr(optionalExpr.baseExpr)
        let questPos = FlatPosCreateHelper(optionalExpr.questPos)
        let fbOptionalExpr = CreateOptionalExpr(builder, fbNodeBase, baseExpr, questPos)
        return CreateExpr(builder, fbNodeBase, AnyExpr_OPTIONAL_EXPR, fbOptionalExpr)
    }

    public func SerializeOptionalChainExpr(expr: Expr): FlatBufferOffset {
        let optionalChainExpr = (expr as OptionalChainExpr) ?? throw NoneValueException("Expected OptionalChainExpr")
        let fbNodeBase = SerializeNodeBase(optionalChainExpr)
        let optexpr = SerializeExpr(optionalChainExpr.expr)
        let fbOptionalChainExpr = CreateOptionalChainExpr(builder, fbNodeBase, optexpr)
        return CreateExpr(builder, fbNodeBase, AnyExpr_OPTIONAL_CHAIN_EXPR, fbOptionalChainExpr)
    }

    public func SerializeTokenPart(expr: Expr): FlatBufferOffset {
        let tokenPart = (expr as TokenPart) ?? throw NoneValueException("Expected TokenPart")
        let vecToken = TokensVectorCreateHelper(tokenPart.tokens)
        let fbTokens = builder.CreateVectorOffsets(vecToken)
        let fbTokenPart = CreateTokenPart(builder, fbTokens)
        return CreateExpr(builder, SerializeNodeBase(tokenPart), AnyExpr_TOKEN_PART, fbTokenPart)
    }

    public func SerializeQuoteExpr(expr: Expr): FlatBufferOffset {
        let quoteExpr = (expr as QuoteExpr) ?? throw NoneValueException("Expected QuoteExpr")
        let base = SerializeNodeBase(quoteExpr)
        let leftParenPos = FlatPosCreateHelper(quoteExpr.leftParenPos)
        let rightParenPos = FlatPosCreateHelper(quoteExpr.rightParenPos)
        let vecExpr = ArrayList<FlatBufferOffset>()
        for (child in quoteExpr.exprs) {
            vecExpr.add(SerializeExpr(child))
        }
        let fbExprs = builder.CreateVectorOffsets(vecExpr)
        let fbQuoteExpr = CreateQuoteExpr(builder, base, leftParenPos, fbExprs, rightParenPos)
        return CreateExpr(builder, base, AnyExpr_QUOTE_EXPR, fbQuoteExpr)
    }

    public func SerializeMacroExpandExpr(expr: Expr): FlatBufferOffset {
        let macroExpandExpr = (expr as MacroExpandExpr) ?? throw NoneValueException("Expected MacroExpandExpr")
        let base = SerializeNodeBase(macroExpandExpr)
        let invocation = MacroInvocationCreateHelper(macroExpandExpr.invocation)
        let identifier = builder.CreateString(macroExpandExpr.identifier.Val())
        let identifierPos = FlatPosCreateHelper(macroExpandExpr.identifier.Begin())
        let annotationVec = FlatVectorCreateHelper(macroExpandExpr.annotations, { annotationItem: Annotation =>
            SerializeAnnotation(annotationItem)
        })
        let vecModifier = ArrayList<FlatBufferOffset>()
        let modifiersVec = SortModifierByPos(macroExpandExpr.modifiers)
        for (mod in modifiersVec) {
            vecModifier.add(SerializeModifier(mod))
        }
        let fbModVec = builder.CreateVectorOffsets(vecModifier)
        let fbMacroExpandExpr = CreateMacroExpandExpr(builder, base, invocation, identifier, identifierPos,
            annotationVec, fbModVec)
        return CreateExpr(builder, base, AnyExpr_MACRO_EXPAND_EXPR, fbMacroExpandExpr)
    }

    public func SerializeArrayExpr(expr: Expr): FlatBufferOffset {
        let arrayExpr = (expr as ArrayExpr) ?? throw NoneValueException("Expected ArrayExpr")
        let base = SerializeNodeBase(arrayExpr)
        let typeValue = SerializeType(arrayExpr.typeNode)
        let leftParenPos = FlatPosCreateHelper(arrayExpr.leftParenPos)
        let args = FlatVectorCreateHelper(arrayExpr.args, { arg: FuncArg => SerializeFuncArg(arg) })
        let rightParenPos = FlatPosCreateHelper(arrayExpr.rightParenPos)
        let fbArrayExpr = CreateArrayExpr(builder, base, typeValue, leftParenPos, args, rightParenPos,
            arrayExpr.isValueArray)
        return CreateExpr(builder, base, AnyExpr_ARRAY_EXPR, fbArrayExpr)
    }
}
