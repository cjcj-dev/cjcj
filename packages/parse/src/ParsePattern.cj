package cjcj::parse

import std.collection.*
import cjcj::ast.MemberAccess as AstMemberAccess
import cjcj::ast.RefExpr as AstRefExpr
import cjcj::utils.CJC_ASSERT

extend ParserImpl {
    public func ParsePattern(): Pattern {
        return ParsePattern(ArrayList<Attribute>(), false, false)
    }

    public func ParsePattern(attributes: ArrayList<Attribute>, isVar: Bool, inDecl: Bool): Pattern {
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

    public func ParseConstPattern(): ConstPattern {
        let constPat = ConstPattern()
        constPat.begin = PeekView().Begin()
        constPat.literal = if (Seeing([TokenKind.LPAREN, TokenKind.RPAREN])) {
            ParseSplitUnitLiteral()
        } else if (Seeing(TokenKind.SUB)) {
            ParseNegativeLiteral()
        } else {
            ParseLitConst()
        }
        if (let Some(expr) <- constPat.literal) {
            constPat.end = expr.end
        } else {
            constPat.end = constPat.begin
            constPat.isBroken = true
        }
        return constPat
    }

    private func ParseSplitUnitLiteral(): Expr {
        let left = ExpectView(TokenKind.LPAREN, "expected '('")
        let right = ExpectView(TokenKind.RPAREN, "expected ')' after unit literal")
        return LitConstExpr(LitConstKind.UNIT, Token(TokenKind.UNIT_LITERAL, "()", left.Begin(), right.End()))
    }

    public func ParseTypePattern(begin: Position): TypePattern {
        let typePat = TypePattern()
        typePat.pattern = WildcardPattern(begin)
        typePat.colonPos = lastView.Begin()
        typePat.typeNode = ParseType()
        typePat.begin = begin
        typePat.end = if (let Some(ty) <- typePat.typeNode) { ty.end } else { begin + 1 }
        return typePat
    }

    public func ParseTypePatternOrVarOrEnumPattern(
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
            typedPat.typeNode = ParseType()
            typedPat.begin = begin
            typedPat.end = if (let Some(ty) <- typedPat.typeNode) { ty.end } else { identifier.End() }
            return typedPat
        }
        if (inDecl) {
            return ParseVarPattern(attributes, identifier, begin, isVar)
        }
        return ParseVarOrEnumPattern(identifier)
    }

    public func ParseVarPattern(
        attributes: ArrayList<Attribute>,
        identifier: SrcIdentifier,
        begin: Position,
        isVar: Bool
    ): VarPattern {
        let ret = VarPattern(identifier, nodePos: begin)
        let decl = ret.varDecl.getOrThrow()
        decl.isVar = isVar
        for (it in attributes) {
            ret.EnableAttr(it)
            decl.EnableAttr(it)
        }
        ret.end = decl.identifier.GetRawEndPos()
        return ret
    }

    public func ParseVarOrEnumPattern(identifier: SrcIdentifier): VarOrEnumPattern {
        let varOrEnum = VarOrEnumPattern(identifier)
        varOrEnum.begin = identifier.Begin()
        varOrEnum.end = identifier.End()
        return varOrEnum
    }

    public func ParseEnumPattern(attributes: ArrayList<Attribute>, isVar: Bool, inDecl: Bool): EnumPattern {
        let enumPat = EnumPattern()
        var constructor = ParseAtom()
        while (Skip(TokenKind.DOT)) {
            let member = ParseMemberAccess(constructor, ExprKind.ALL)
            member.isPattern = true
            constructor = member
        }
        enumPat.constructor = Some(constructor)
        CheckTypeArgumentsInEnumPattern(enumPat)
        enumPat.begin = constructor.begin
        enumPat.end = constructor.end
        if (Seeing(TokenKind.LPAREN)) {
            let tuplePattern = ParseTuplePattern(true, attributes, isVar, inDecl)
            enumPat.leftParenPos = tuplePattern.leftParenPos
            enumPat.rightParenPos = tuplePattern.rightParenPos
            for (pattern in tuplePattern.patterns) {
                enumPat.patterns.add(pattern)
            }
            for (commaPos in tuplePattern.commaPosVector) {
                enumPat.commaPosVector.add(commaPos)
            }
            enumPat.end = tuplePattern.end
        }
        return enumPat
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParsePattern.cpp:152-186
    private func CheckTypeArgumentsInEnumPattern(enumPattern: EnumPattern): Unit {
        let constructor = enumPattern.constructor.getOrThrow()
        if (constructor.IsInvalid()) {
            return
        }
        if (let Some(refExpr) <- (constructor as AstRefExpr)) {
            if (!refExpr.typeArguments.isEmpty()) {
                let builder = ParseDiagnoseRefactor(DiagKindRefactor.parse_unexpected_declaration_in_scope,
                    refExpr.leftAnglePos, "'<'", "enum pattern")
                builder.AddMainHintArguments("'<'")
                builder.Emit()
            }
        } else {
            CJC_ASSERT(constructor.astKind == ASTKind.MEMBER_ACCESS)
            let constructorMember = (constructor as AstMemberAccess).getOrThrow()
            let constructorBase = constructorMember.baseExpr.getOrThrow()
            var expr = constructor
            while (expr.astKind == ASTKind.MEMBER_ACCESS) {
                let memberAccess = (expr as AstMemberAccess).getOrThrow()
                if (!memberAccess.typeArguments.isEmpty() && expr != constructorBase) {
                    let builder = ParseDiagnoseRefactor(DiagKindRefactor.parse_unexpected_declaration_in_scope,
                        memberAccess.leftAnglePos, "'<'", "enum pattern")
                    builder.AddMainHintArguments("'<'")
                    builder.Emit()
                }
                expr = memberAccess.baseExpr.getOrThrow()
            }
            CJC_ASSERT(expr.astKind == ASTKind.REF_EXPR)
            if (expr != constructorBase) {
                let refExpr = (expr as AstRefExpr).getOrThrow()
                if (!refExpr.typeArguments.isEmpty()) {
                    let builder = ParseDiagnoseRefactor(DiagKindRefactor.parse_unexpected_declaration_in_scope,
                        refExpr.leftAnglePos, "'<'", "enum pattern")
                    builder.AddMainHintArguments("'<'")
                    builder.Emit()
                }
            }
        }
    }

    public func ParseTuplePattern(isEnumPatternParams: Bool, attributes: ArrayList<Attribute>, isVar: Bool, inDecl: Bool): TuplePattern {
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
                tuple.rightParenPos = lastView.Begin()
            } else {
                tuple.rightParenPos = lastView.Begin()
            }
            tuple.rightBracePos = tuple.rightParenPos
            tuple.end = lastView.End()
            if (!isEnumPatternParams && tuple.patterns.size == 1) {
                DiagExpectedMoreFieldInTuplePattern()
            }
        }
        return tuple
    }
}
