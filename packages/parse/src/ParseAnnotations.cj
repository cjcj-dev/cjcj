package cjcj::parse

import cjcj::utils.{StringToOverflowStrategy, StrToLower}
import std.collection.*

private func IsHasThisTypeReference(expr: Option<Expr>): Bool {
    if (let Some(node) <- expr) {
        if (let Some(access) <- (node as MemberAccess)) { return IsHasThisTypeReference(access.baseExpr) }
        return node.astKind == ASTKind.REF_EXPR
    }
    return false
}

extend ParserImpl {
    public func SeeingBuiltinAnnotation(): Bool {
        if (!Seeing(TokenKind.AT)) {
            return false
        }
        let ahead = lexer.LookAheadViewsSkipNL(1)
        if (ahead.isEmpty()) {
            return false
        }
        return ahead[0].kind == TokenKind.IDENTIFIER && IsBuiltinAnnotationName(ahead[0].Value())
    }

    public func SeeingAtWhen(): Bool {
        return SeeingCombinator([TokenKind.AT, TokenKind.IDENTIFIER])
    }

    public func SeeingAnnotationLambdaExpr(): Bool {
        return Seeing([TokenKind.AT, TokenKind.IDENTIFIER, TokenKind.LCURL]) && SeeingBuiltinAnnotation()
    }

    public func ParseAnnotations(annos: ArrayList<Annotation>): Unit {
        while (SeeingBuiltinAnnotation() || (enableCustomAnno && SeeingMacroCallDecl())) {
            let annotation = ParseAnnotation()
            for (anno in annos) {
                if (anno.kind != AnnotationKind.CUSTOM && anno.identifier.Val() == annotation.identifier.Val()) {
                    DiagDuplicatedAnno(annotation, anno)
                    annotation.isBroken = true
                    break
                }
            }
            annos.add(annotation)
            SkipNLOrSemi()
        }
    }

    public func ParseAnnotation(): Annotation {
        if (enableCustomAnno && SeeingMacroCallDecl()) {
            return ParseCustomAnnotation()
        }
        let anno = Annotation()
        let atToken = PeekView()
        if (!Skip(TokenKind.AT)) {
            DiagExpectCharacter("'@'")
            anno.isBroken = true
            return anno
        }
        anno.begin = atToken.Begin()
        anno.identifier = ExpectIdentifierWithPos(anno)
        anno.kind = NameToAnnotationKind(anno.identifier.Val())
        anno.end = anno.identifier.End()
        try (cs = ChainScope(this, anno)) {
            if (anno.kind == AnnotationKind.ATTRIBUTE) {
                ParseAttributeAnnotation(anno)
            } else if (anno.kind == AnnotationKind.NUMERIC_OVERFLOW) {
                ParseOverflowAnnotation(anno)
            } else if (anno.kind == AnnotationKind.WHEN) {
                ParseWhenAnnotation(anno)
            } else if (IsWasmJsAnnotationKind(anno.kind)) {
                ParseWasmJsAnnotation(anno)
            } else {
                ParseAnnotationArguments(anno)
                if (anno.kind == AnnotationKind.DEPRECATED) {
                    CheckDeprecatedAnnotation(anno)
                } else if (anno.kind == AnnotationKind.ARKTS_RAW_VALUE || anno.kind == AnnotationKind.ARKTS_HAS_THIS) {
                    CheckArkTSLiteralOrType(anno)
                }
            }
            anno.end = if (!anno.rsquarePos.IsZero()) { anno.rsquarePos + 1 } else { anno.identifier.End() }
        }
        return anno
    }

    private func CheckArkTSLiteralOrType(anno: Annotation): Unit {
        if (!compileOptions.experimentalMode) { return }
        if (anno.args.size != 1) {
            DiagAnnotationExpectsOneArgument(anno, "@" + anno.identifier.Val())
            return
        }
        let arg = anno.args[0]
        if (anno.kind == AnnotationKind.ARKTS_HAS_THIS) {
            if (!arg.name.Empty() || !IsHasThisTypeReference(arg.expr)) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_has_this_invalid_argument, arg).Emit()
            }
            return
        }
        if (arg.name.Empty() && (let Some(expr) <- arg.expr) && (let Some(literal) <- (expr as LitConstExpr))) {
            if (literal.kind == LitConstKind.INTEGER || literal.kind == LitConstKind.FLOAT ||
                literal.kind == LitConstKind.STRING || literal.kind == LitConstKind.BOOL) { return }
        }
        ParseDiagnoseRefactor(DiagKindRefactor.parse_raw_value_not_literal, arg).Emit()
    }

    public func ParseCustomAnnotation(): Annotation {
        let anno = Annotation()
        let atToken = PeekView()
        if (!Skip(TokenKind.AT)) {
            if (Skip(TokenKind.AT_EXCL)) {
                anno.isCompileTimeVisible = true
            } else {
                DiagExpectCharacter("'@'")
                anno.isBroken = true
                return anno
            }
        }
        anno.begin = atToken.Begin()
        var baseExpr: Expr = ParseRefExpr()
        while (Skip(TokenKind.DOT)) {
            baseExpr = ParseMemberAccess(baseExpr, ExprKind.ALL)
        }
        anno.baseExpr = baseExpr
        let annotationName = baseExpr.ToString()
        anno.identifier = SrcIdentifier(annotationName, annotationName, baseExpr.begin, baseExpr.end, false)
        anno.kind = AnnotationKind.CUSTOM
        ParseAnnotationArguments(anno)
        anno.end = if (!anno.rsquarePos.IsZero()) { anno.rsquarePos + 1 } else { anno.identifier.End() }
        return anno
    }

    public func ParseAnnotationArguments(anno: Annotation): Unit {
        if (!Skip(TokenKind.LSQUARE)) {
            return
        }
        let pos = lastView.Begin()
        anno.lsquarePos = pos
        var backArgsIsInvalid = false
        while (true) {
            if (DetectPrematureEnd()) {
                DiagExpectedRightDelimiter("[", pos)
                anno.isBroken = true
                break
            }
            if (Skip(TokenKind.RSQUARE)) {
                anno.rsquarePos = lastView.Begin()
                break
            }
            let arg = ParseAnnotationArgument()
            backArgsIsInvalid = false
            if (let Some(expr) <- arg.expr) {
                backArgsIsInvalid = expr.astKind == ASTKind.INVALID_EXPR
            }
            if (Skip(TokenKind.COMMA)) {
                arg.commaPos = lastView.Begin()
                if (Seeing(TokenKind.RSQUARE)) {
                    DiagExpectCharacter("identifier")
                }
            } else if (!Seeing(TokenKind.RSQUARE)) {
                if (backArgsIsInvalid) {
                    break
                }
                let builder = if (lookView.kind == TokenKind.NL) {
                    ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_right_delimiter, lastView, "[")
                } else {
                    ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_right_delimiter, lastView.End(), "[")
                }
                builder.AddMainHintArguments("]")
                builder.AddHint(pos, arguments: ["["])
                if (anno.kind == AnnotationKind.CUSTOM) {
                    builder.AddNote("Argument syntax error. May be caused by missing macro definitions. If not, verify the annotation arguments are valid.")
                }
                builder.Emit()
                anno.isBroken = true
            }
            anno.args.add(arg)
        }
    }

    public func ParseAnnotationArgument(): FuncArg {
        let arg = FuncArg()
        let start = PeekView()
        if (SeeingNamedFuncArgs()) {
            arg.name = ParseIdentifierFromToken(start)
            Next()
            arg.colonPos = ExpectView(TokenKind.COLON, "expected ':' after annotation argument name").Begin()
        }
        arg.expr = ParseExpr(ExprKind.EXPR_IN_ANNOTATION)
        arg.begin = start.Begin()
        MarkEndFromLast(arg)
        return arg
    }

    public func ParseAttributeAnnotation(anno: Annotation): Unit {
        if (!Skip(TokenKind.LSQUARE)) {
            return
        }
        let pos = lastView.Begin()
        anno.lsquarePos = pos
        while (true) {
            if (Seeing(TokenKind.IDENTIFIER) || Seeing(TokenKind.STRING_LITERAL) || IsContextualKeyword(PeekView().Value())) {
                anno.attrs.add(Peek())
                Next()
            }
            if (Skip(TokenKind.COMMA)) {
                anno.attrCommas.add(lastView.Begin())
                continue
            }
            break
        }
        if (!Skip(TokenKind.RSQUARE)) {
            DiagExpectedRightDelimiter("[", pos)
            ConsumeUntil(TokenKind.NL)
            anno.isBroken = true
        } else {
            anno.rsquarePos = lastView.Begin()
        }
    }

    public func ParseOverflowAnnotation(anno: Annotation): Unit {
        if (Skip(TokenKind.LSQUARE)) {
            let pos = lastView.Begin()
            anno.lsquarePos = pos
            if (Seeing(TokenKind.IDENTIFIER)) {
                anno.overflowStrategy = StringToOverflowStrategy(StrToLower(PeekView().Value()))
                Next()
            }
            if (!Skip(TokenKind.RSQUARE)) {
                DiagExpectedRightDelimiter("[", pos)
                ConsumeUntil(TokenKind.NL)
                anno.isBroken = true
            } else {
                anno.rsquarePos = lastView.Begin()
            }
            return
        }
        let name = anno.identifier.Val()
        let prefix = "Overflow"
        if (name.size > prefix.size) {
            anno.overflowStrategy = StringToOverflowStrategy(StrToLower(name[prefix.size..]))
        }
    }

    public func ParseWhenAnnotation(anno: Annotation): Unit {
        if (!Skip(TokenKind.LSQUARE)) {
            anno.isBroken = true
            DiagExpectedLsquareAfter(anno, "@When", "when annotation must have condition")
            return
        }
        let pos = lastView.Begin()
        anno.lsquarePos = pos
        anno.condExpr = ParseExpr()
        if (let Some(expr) <- anno.condExpr) {
            if (expr.astKind != ASTKind.UNARY_EXPR && expr.astKind != ASTKind.BINARY_EXPR &&
                expr.astKind != ASTKind.REF_EXPR && !expr.isBroken) {
                DiagUnrecognizedExprInWhen(expr, anno)
                anno.isBroken = true
            }
        }
        if (!Skip(TokenKind.RSQUARE)) {
            DiagExpectedRightDelimiter("[", pos)
            ConsumeUntil(TokenKind.NL)
            anno.isBroken = true
        } else {
            anno.rsquarePos = lastView.Begin()
        }
    }

    public func CheckDeprecatedAnnotation(anno: Annotation): Unit {
        var messageFound = false
        var sinceFound = false
        var strictFound = false
        for (arg in anno.args) {
            if (let Some(expr) <- arg.expr) {
                if (let Some(lit) <- (expr as LitConstExpr)) {
                    let name = arg.name.Val()
                    if (name.isEmpty() || name == "message") {
                        ValidateDeprecatedAnnotationArgument(anno, lit, "message", LitConstKind.STRING, messageFound)
                        messageFound = true
                    } else if (name == "since") {
                        ValidateDeprecatedAnnotationArgument(anno, lit, "since", LitConstKind.STRING, sinceFound)
                        sinceFound = true
                    } else if (name == "strict") {
                        ValidateDeprecatedAnnotationArgument(anno, lit, "strict", LitConstKind.BOOL, strictFound)
                        strictFound = true
                    } else {
                        DiagDeprecatedUnknownArgument(arg, name)
                        anno.isBroken = true
                    }
                } else {
                    DiagDeprecatedArgumentNotLitConst(arg)
                    anno.isBroken = true
                    return
                }
            } else {
                DiagDeprecatedArgumentNotLitConst(arg)
                anno.isBroken = true
                return
            }
        }
    }

    private func ValidateDeprecatedAnnotationArgument(
        anno: Annotation,
        lit: LitConstExpr,
        name: String,
        expectedKind: LitConstKind,
        alreadyFound: Bool
    ): Unit {
        if (alreadyFound) {
            DiagDeprecatedArgumentDuplicated(lit, name)
            anno.isBroken = true
        }
        if (lit.stringValue.isEmpty()) {
            DiagDeprecatedEmptyStringArgument(lit, name)
            anno.isBroken = true
        } else if (lit.kind != expectedKind) {
            let expected = if (expectedKind == LitConstKind.STRING) { "String" } else { "Bool" }
            DiagDeprecatedWrongArgumentType(lit, name, expected)
            anno.isBroken = true
        }
    }
}
