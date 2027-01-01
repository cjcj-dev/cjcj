package cjcj::macro_pkg

import cjcj::basic.Errorln
import cjcj::flatbuffers.FlatBufferOffset

extend NodeWriter {
    public func SerializeMatchCase(matchcase: Option<MatchCase>): FlatBufferOffset {
        SerializeMatchCase(matchcase ?? return 0u32)
    }

    public func SerializeMatchCase(matchcase: MatchCase): FlatBufferOffset {
        let mcNodeBase = SerializeNodeBase(matchcase)
        let fbPatterns = FlatVectorCreateHelper(matchcase.patterns, { patternItem: Pattern =>
            SerializePattern(patternItem)
        })
        let bitOrPosVector = CreatePositionVector(matchcase.bitOrPosVector)
        let fbPatternGuard = SerializeExpr(matchcase.patternGuard)
        let ifPos = FlatPosCreateHelper(matchcase.wherePos)
        let arrowPos = FlatPosCreateHelper(matchcase.arrowPos)
        let fbExprOrDecls = SerializeBlock(matchcase.exprOrDecls)
        return CreateMatchCase(builder, mcNodeBase, fbPatterns, fbPatternGuard, ifPos, arrowPos, fbExprOrDecls,
            bitOrPosVector)
    }

    public func SerializeMatchCaseOther(matchcaseother: Option<MatchCaseOther>): FlatBufferOffset {
        SerializeMatchCaseOther(matchcaseother ?? return 0u32)
    }

    public func SerializeMatchCaseOther(matchcaseother: MatchCaseOther): FlatBufferOffset {
        let mcNodeBase = SerializeNodeBase(matchcaseother)
        let fbExpr = SerializeExpr(matchcaseother.matchExpr)
        let arrowPos = FlatPosCreateHelper(matchcaseother.arrowPos)
        let fbExprOrDecls = SerializeBlock(matchcaseother.exprOrDecls)
        return CreateMatchCaseOther(builder, mcNodeBase, fbExpr, arrowPos, fbExprOrDecls)
    }

    public func SerializePattern(pattern: Option<Pattern>): FlatBufferOffset {
        SerializePattern(pattern ?? return 0u32)
    }

    public func SerializePattern(pattern: Pattern): FlatBufferOffset {
        match (pattern.astKind) {
            case ASTKind.CONST_PATTERN => SerializeConstPattern(pattern)
            case ASTKind.VAR_PATTERN => SerializeVarPattern(pattern)
            case ASTKind.TUPLE_PATTERN => SerializeTuplePattern(pattern)
            case ASTKind.TYPE_PATTERN => SerializeTypePattern(pattern)
            case ASTKind.ENUM_PATTERN => SerializeEnumPattern(pattern)
            case ASTKind.VAR_OR_ENUM_PATTERN => SerializeVarOrEnumPattern(pattern)
            case ASTKind.EXCEPT_TYPE_PATTERN => SerializeExceptTypePattern(pattern)
            case ASTKind.COMMAND_TYPE_PATTERN => SerializeCommandTypePattern(pattern)
            case ASTKind.WILDCARD_PATTERN => SerializeWildcardPattern(pattern)
            case _ =>
                Errorln("Unkown Pattern in libast Serialization.")
                0u32
        }
    }

    public func SerializeConstPattern(pattern: Pattern): FlatBufferOffset {
        let constPattern = (pattern as ConstPattern) ?? throw NoneValueException("Expected ConstPattern")
        let fbNodeBase = SerializeNodeBase(constPattern)
        let fbLiteral = SerializeExpr(constPattern.literal)
        let fbCallExpr = SerializeCallExpr(constPattern.operatorCallExpr)
        let fbConstPattern = CreateConstPattern(builder, fbNodeBase, fbLiteral, fbCallExpr)
        return CreatePattern(builder, fbNodeBase, AnyPattern_CONST_PATTERN, fbConstPattern)
    }

    public func SerializeWildcardPattern(pattern: Pattern): FlatBufferOffset {
        let wildcardPattern = (pattern as WildcardPattern) ?? throw NoneValueException("Expected WildcardPattern")
        let fbNodeBase = SerializeNodeBase(wildcardPattern)
        let fbWildcardPattern = CreateWildcardPattern(builder, fbNodeBase)
        return CreatePattern(builder, fbNodeBase, AnyPattern_WILDCARD_PATTERN, fbWildcardPattern)
    }

    public func SerializeVarPattern(pattern: Pattern): FlatBufferOffset {
        let varPattern = (pattern as VarPattern) ?? throw NoneValueException("Expected VarPattern")
        let fbNodeBase = SerializeNodeBase(varPattern)
        let fbVarDecl = SerializeVarDecl(varPattern.varDecl)
        let fbVarPattern = CreateVarPattern(builder, fbNodeBase, fbVarDecl)
        return CreatePattern(builder, fbNodeBase, AnyPattern_VAR_PATTERN, fbVarPattern)
    }

    public func SerializeTypePattern(pattern: Pattern): FlatBufferOffset {
        let typePattern = (pattern as TypePattern) ?? throw NoneValueException("Expected TypePattern")
        let fbNodeBase = SerializeNodeBase(typePattern)
        let fbPattern = SerializePattern(typePattern.pattern)
        let colonPos = FlatPosCreateHelper(typePattern.colonPos)
        let fbType = SerializeType(typePattern.typeNode)
        let fbTypePattern = CreateTypePattern(builder, fbNodeBase, fbPattern, colonPos, fbType)
        return CreatePattern(builder, fbNodeBase, AnyPattern_TYPE_PATTERN, fbTypePattern)
    }

    public func SerializeEnumPattern(enumPattern: Option<EnumPattern>): FlatBufferOffset {
        SerializeEnumPattern(enumPattern ?? return 0u32)
    }

    public func SerializeEnumPattern(enumPattern: EnumPattern): FlatBufferOffset {
        let fbNodeBase = SerializeNodeBase(enumPattern)
        let fbConstructor = SerializeExpr(enumPattern.constructor)
        let leftParenPos = FlatPosCreateHelper(enumPattern.leftParenPos)
        let fbPatterns = FlatVectorCreateHelper(enumPattern.patterns, { patternItem: Pattern =>
            SerializePattern(patternItem)
        })
        let commaPosVector = CreatePositionVector(enumPattern.commaPosVector)
        let rightParenPos = FlatPosCreateHelper(enumPattern.rightParenPos)
        return CreateEnumPattern(builder, fbNodeBase, fbConstructor, leftParenPos, fbPatterns, rightParenPos,
            commaPosVector)
    }

    public func SerializeEnumPattern(pattern: Pattern): FlatBufferOffset {
        let enumPattern = (pattern as EnumPattern) ?? throw NoneValueException("Expected EnumPattern")
        let fbEnumPattern = SerializeEnumPattern(enumPattern)
        return CreatePattern(builder, SerializeNodeBase(enumPattern), AnyPattern_ENUM_PATTERN, fbEnumPattern)
    }

    public func SerializeVarOrEnumPattern(pattern: Pattern): FlatBufferOffset {
        let varOrEnumPattern = (pattern as VarOrEnumPattern) ?? throw NoneValueException("Expected VarOrEnumPattern")
        let fbNodeBase = SerializeNodeBase(varOrEnumPattern)
        let fbIdentifier = builder.CreateString(varOrEnumPattern.identifier.GetRawText())
        let fbPattern = SerializePattern(varOrEnumPattern.pattern)
        let fbVarOrEnumPattern = CreateVarOrEnumPattern(builder, fbNodeBase, fbIdentifier, fbPattern)
        return CreatePattern(builder, fbNodeBase, AnyPattern_VAR_OR_ENUM_PATTERN, fbVarOrEnumPattern)
    }

    public func SerializeTuplePattern(pattern: Pattern): FlatBufferOffset {
        let tuplePattern = (pattern as TuplePattern) ?? throw NoneValueException("Expected TuplePattern")
        let fbNodeBase = SerializeNodeBase(tuplePattern)
        let leftParenPos = FlatPosCreateHelper(tuplePattern.leftBracePos)
        let fbPatterns = FlatVectorCreateHelper(tuplePattern.patterns, { patternItem: Pattern =>
            SerializePattern(patternItem)
        })
        let commaPosVector = CreatePositionVector(tuplePattern.commaPosVector)
        let rightParenPos = FlatPosCreateHelper(tuplePattern.rightBracePos)
        let fbTuplePattern = CreateTuplePattern(builder, fbNodeBase, leftParenPos, fbPatterns, rightParenPos,
            commaPosVector)
        return CreatePattern(builder, fbNodeBase, AnyPattern_TUPLE_PATTERN, fbTuplePattern)
    }

    public func SerializeExceptTypePattern(pattern: Pattern): FlatBufferOffset {
        let exceptTypePattern = (pattern as ExceptTypePattern) ?? throw NoneValueException("Expected ExceptTypePattern")
        let fbNodeBase = SerializeNodeBase(exceptTypePattern)
        let fbPattern = SerializePattern(exceptTypePattern.pattern)
        let patternPos = FlatPosCreateHelper(exceptTypePattern.patternPos)
        let colonPos = FlatPosCreateHelper(exceptTypePattern.colonPos)
        let fbTypes = FlatVectorCreateHelper(exceptTypePattern.types, { typeItem: Type => SerializeType(typeItem) })
        let bitOrPosVector = CreatePositionVector(exceptTypePattern.bitOrPosVector)
        let fbExceptTypePattern = CreateExceptTypePattern(builder, fbNodeBase, fbPattern, patternPos, colonPos,
            fbTypes, bitOrPosVector)
        return CreatePattern(builder, fbNodeBase, AnyPattern_EXCEPT_TYPE_PATTERN, fbExceptTypePattern)
    }

    public func SerializeCommandTypePattern(pattern: Pattern): FlatBufferOffset {
        let effectTypePattern = (pattern as CommandTypePattern) ?? throw NoneValueException("Expected CommandTypePattern")
        let fbNodeBase = SerializeNodeBase(effectTypePattern)
        let fbPattern = SerializePattern(effectTypePattern.pattern)
        let patternPos = FlatPosCreateHelper(effectTypePattern.patternPos)
        let colonPos = FlatPosCreateHelper(effectTypePattern.colonPos)
        let fbTypes = FlatVectorCreateHelper(effectTypePattern.types, { typeItem: Type => SerializeType(typeItem) })
        let bitOrPosVector = CreatePositionVector(effectTypePattern.bitOrPosVector)
        let fbCommandTypePattern = CreateCommandTypePattern(builder, fbNodeBase, fbPattern, patternPos, colonPos,
            fbTypes, bitOrPosVector)
        return CreatePattern(builder, fbNodeBase, AnyPattern_COMMAND_TYPE_PATTERN, fbCommandTypePattern)
    }
}
