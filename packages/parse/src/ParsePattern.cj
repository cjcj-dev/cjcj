package cjcj::parse

import std.collection.*
import cjcj::ast.NameReferenceExpr

extend Parser {
    public func ParsePattern(): Pattern {
        return ParsePattern(ArrayList<Attribute>(), false, false)
    }

    func ParsePattern(attributes: ArrayList<Attribute>, isVar: Bool, inDecl: Bool): Pattern {
        if (SeeingAny([TokenKind.BOOL_LITERAL, TokenKind.INTEGER_LITERAL, TokenKind.RUNE_BYTE_LITERAL,
            TokenKind.STRING_LITERAL, TokenKind.MULTILINE_STRING, TokenKind.MULTILINE_RAW_STRING, TokenKind.SUB,
            TokenKind.RUNE_LITERAL, TokenKind.FLOAT_LITERAL]) || Seeing([TokenKind.LPAREN, TokenKind.RPAREN])) {
            return ParseConstPattern()
        }
        if (Skip(TokenKind.WILDCARD)) {
            let wildcardBegin = lastView.Begin()
            if (Skip(TokenKind.COLON)) {
                return ParseTypePattern(wildcardBegin)
            }
            return WildcardPattern(wildcardBegin)
        }
        if (Seeing(TokenKind.LPAREN)) {
            return ParseTuplePattern(false, attributes, isVar, inDecl)
        }
        if (SeeingIdentifierAndTargetOp([TokenKind.LPAREN, TokenKind.LT, TokenKind.DOT])) {
            return ParseEnumPattern(attributes, isVar, inDecl)
        }
        if (SeeingIdentifierLike()) {
            return ParseTypePatternOrVarOrEnumPattern(attributes, isVar, inDecl)
        }
        let token = Peek()
        ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_pattern, token, ConvertToken(token)).Emit()
        return InvalidPattern(token.Begin())
    }

    func ParseConstPattern(): ConstPattern {
        let constPat = ConstPattern()
        constPat.begin = PeekView().Begin()
        let literal = if (Seeing([TokenKind.LPAREN, TokenKind.RPAREN])) {
            ParseSplitUnitLiteral()
        } else if (Seeing(TokenKind.SUB)) {
            ParseNegativeLiteral()
        } else {
            ParseLitConst()
        }
        constPat.literal = literal
        constPat.end = literal.end
        return constPat
    }

    private func ParseSplitUnitLiteral(): Expr {
        let left = ExpectView(TokenKind.LPAREN, "expected '('")
        let right = ExpectView(TokenKind.RPAREN, "expected ')' after unit literal")
        return LitConstExpr(LitConstKind.UNIT, Token(TokenKind.UNIT_LITERAL, "()", left.Begin(), right.End()))
    }

    func ParseTypePattern(begin: Position): TypePattern {
        let typePat = TypePattern()
        typePat.pattern = WildcardPattern(begin)
        typePat.colonPos = lastView.Begin()
        let ty = ParseType()
        typePat.typeNode = ty
        typePat.begin = begin
        typePat.end = ty.end
        return typePat
    }

    func ParseTypePatternOrVarOrEnumPattern(
        attributes: ArrayList<Attribute>,
        isVar: Bool,
        inDecl: Bool
    ): Pattern {
        let identifierToken = PeekView()
        let identifier = ParseIdentifierFromToken(identifierToken)
        let begin = identifierToken.Begin()
        Next()
        if (Skip(TokenKind.COLON)) {
            let typedPat = TypePattern()
            typedPat.colonPos = lastView.Begin()
            typedPat.pattern = VarPattern(identifier, isVar)
            let ty = ParseType()
            typedPat.typeNode = ty
            typedPat.begin = begin
            typedPat.end = ty.end
            return typedPat
        }
        if (inDecl) {
            return ParseVarPattern(attributes, identifier, begin, isVar)
        }
        return ParseVarOrEnumPattern(identifier)
    }

    func ParseVarPattern(
        attributes: ArrayList<Attribute>,
        identifier: SrcIdentifier,
        begin: Position,
        isVar: Bool
    ): VarPattern {
        let ret = VarPattern(identifier, nodePos: begin)
        let decl = ret.varDecl ?? throw IllegalStateException("Variable pattern requires a declaration")
        decl.isVar = isVar
        for (it in attributes) {
            ret.EnableAttr(it)
            decl.EnableAttr(it)
        }
        ret.end = decl.identifier.GetRawEndPos()
        return ret
    }

    func ParseVarOrEnumPattern(identifier: SrcIdentifier): VarOrEnumPattern {
        let varOrEnum = VarOrEnumPattern(identifier)
        varOrEnum.begin = identifier.Begin()
        varOrEnum.end = identifier.End()
        return varOrEnum
    }

    func ParseEnumPattern(attributes: ArrayList<Attribute>, isVar: Bool, inDecl: Bool): EnumPattern {
        let enumPat = EnumPattern()
        var constructor = ParseAtom()
        while (Skip(TokenKind.DOT)) {
            let member = ParseMemberAccess(constructor, ExprKind.ALL)
            member.isPattern = true
            constructor = member
        }
        enumPat.constructor = Some(constructor)
        CheckTypeArgumentsInEnumPattern(constructor)
        enumPat.begin = constructor.begin
        enumPat.end = constructor.end
        if (Seeing(TokenKind.LPAREN)) {
            let tuplePattern = ParseTuplePattern(true, attributes, isVar, inDecl)
            enumPat.leftParenPos = tuplePattern.leftParenPos
            enumPat.rightParenPos = tuplePattern.rightParenPos
            enumPat.patterns.add(all: tuplePattern.patterns)
            enumPat.commaPosVector.add(all: tuplePattern.commaPosVector)
            enumPat.end = tuplePattern.end
        }
        return enumPat
    }

    private func CheckTypeArgumentsInEnumPattern(constructor: Expr): Unit {
        if (constructor.IsInvalid()) { return }
        // In pkg.Enum<T>.Case, only the immediate qualifier may have type arguments.
        var expr = constructor
        var depth: Int64 = 0
        while (let Some(name) <- (expr as NameReferenceExpr)) {
            if (depth != 1 && name.HasNonEmptyTypeArguments()) {
                let builder = ParseDiagnoseRefactor(DiagKindRefactor.parse_unexpected_declaration_in_scope,
                    name.leftAnglePos, "'<'", "enum pattern")
                builder.AddMainHintArguments("'<'")
                builder.Emit()
            }
            let member = (name as MemberAccess) ?? break
            expr = member.baseExpr ?? break
            depth++
        }
    }

    func ParseTuplePattern(isEnumPatternParams: Bool, attributes: ArrayList<Attribute>, isVar: Bool, inDecl: Bool): TuplePattern {
        let tuple = TuplePattern()
        tuple.leftParenPos = ExpectView(TokenKind.LPAREN, "expected '('").Begin()
        tuple.leftBracePos = tuple.leftParenPos
        tuple.begin = tuple.leftParenPos
        try (cs = ChainScope(this, tuple)) {
            do {
                tuple.patterns.add(ParsePattern(attributes, isVar, inDecl))
                if (Seeing(TokenKind.BITOR)) {
                    DiagOrPattern()
                    ConsumeUntilAny([TokenKind.COMMA, TokenKind.RPAREN], targetTokenConsumed: false)
                }
                if (Seeing(TokenKind.COMMA)) {
                    tuple.commaPosVector.add(PeekView().Begin())
                }
            } while (Skip(TokenKind.COMMA))
            if (!Skip(TokenKind.RPAREN)) {
                var hasBrokenChild = false
                for (tupleChild in tuple.patterns) {
                    if (tupleChild.isBroken) {
                        hasBrokenChild = true
                        break
                    }
                }
                if (!hasBrokenChild) {
                    DiagExpectedRightDelimiter("(", tuple.begin)
                }
            }
            tuple.rightParenPos = lastView.Begin()
            tuple.rightBracePos = tuple.rightParenPos
            tuple.end = lastView.End()
            if (!isEnumPatternParams && tuple.patterns.size == 1) {
                DiagExpectedMoreFieldInTuplePattern()
            }
        }
        return tuple
    }
}
