package cjcj::parse

import cjcj::ast.INVALID_IDENTIFIER
import std.collection.*

extend Parser {
    func CheckVariableParams(decl: FuncDecl): Unit {
        let body = decl.funcBody ?? return ()
        if (body.paramLists.size != 1) {
            return
        }
        let paramList = body.paramLists[0]
        let params = paramList.params
        let ellipsis = TokenKindLiteral(TokenKind.ELLIPSIS)
        var varargIdx: Option<Int64> = None
        var index = 0
        while (index < params.size) {
            if (params[index].identifier.Val() == ellipsis) {
                decl.hasVariableLenArg = true
                decl.variadicArgIndex = UInt64(index)
                paramList.hasVariableLenArg = true
                paramList.variadicArgIndex = UInt64(index)

                if (!decl.TestAttr(Attribute.FOREIGN)) {
                    ParseDiagnoseRefactor(
                        DiagKindRefactor.parse_variable_length_parameter_only_in_the_foreign_function,
                        MakeRange(decl.keywordPos, decl.identifier.End())).Emit()
                    decl.EnableAttr(Attribute.IS_BROKEN)
                    break
                }

                if (index == 0) {
                    ParseDiagnoseRefactor(DiagKindRefactor.parse_variable_length_parameter_can_not_be_first, params[index]).Emit()
                    decl.EnableAttr(Attribute.IS_BROKEN)
                } else if (index != params.size - 1) {
                    ParseDiagnoseRefactor(DiagKindRefactor.parse_variable_length_parameter_must_in_the_end, params[index]).Emit()
                    decl.EnableAttr(Attribute.IS_BROKEN)
                } else {
                    varargIdx = Some(index)
                }
            }
            index++
        }
        if (let Some(idx) <- varargIdx) {
            params.remove(at: idx)
        }
    }

    // C++: Parse/ParseDecl.cpp:2264-2284 ParserImpl::CheckVariableParams(AST::PrimaryCtorDecl&).
    func CheckVariableParams(decl: PrimaryCtorDecl): Unit {
        let body = decl.funcBody ?? return ()
        if (body.paramLists.size != 1) {
            return
        }
        let paramList = body.paramLists[0]
        let params = paramList.params
        let ellipsis = TokenKindLiteral(TokenKind.ELLIPSIS)
        var index = 0
        while (index < params.size) {
            if (params[index].identifier.Val() == ellipsis) {
                decl.hasVariableLenArg = true
                paramList.hasVariableLenArg = true
                paramList.variadicArgIndex = UInt64(index)
                ParseDiagnoseRefactor(
                    DiagKindRefactor.parse_variable_length_parameter_only_in_the_foreign_function,
                    MakeRange(decl.keywordPos, decl.identifier.End())).Emit()
                decl.EnableAttr(Attribute.IS_BROKEN)
                break
            }
            index++
        }
    }

    func ParseFuncParameters(scopeKind: ScopeKind, body: FuncBody): Unit {
        if (Seeing(TokenKind.LPAREN)) {
            do {
                if (ScopeKindEquals(scopeKind, ScopeKind.PRIMARY_CONSTRUCTOR_BODY_FOR_CLASS) ||
                    ScopeKindEquals(scopeKind, ScopeKind.PRIMARY_CONSTRUCTOR_BODY_FOR_STRUCT) ||
                    ScopeKindEquals(scopeKind, ScopeKind.PROP_MEMBER_SETTER_BODY) ||
                    ScopeKindEquals(scopeKind, ScopeKind.PROP_MEMBER_GETTER_BODY)) {
                    body.paramLists.add(ParseParameterList(scopeKind))
                } else {
                    body.paramLists.add(ParseParameterList(ScopeKind.UNKNOWN_SCOPE))
                }
            } while (Seeing(TokenKind.LPAREN))
        } else {
            let invalid = FuncParamList()
            invalid.EnableAttr(Attribute.IS_BROKEN)
            invalid.begin = PeekView().Begin()
            invalid.end = PeekView().Begin()
            body.paramLists.add(invalid)
            let kind = if (ScopeKindEquals(scopeKind, ScopeKind.MAIN_BODY)) {
                DiagKindRefactor.parse_expected_left_paren
            } else {
                DiagKindRefactor.parse_expected_lt_paren
            }
            ParseDiagnoseRefactor(kind, Peek(), ConvertToken(Peek())).Emit()
            body.EnableAttr(Attribute.HAS_BROKEN)
        }
    }

    func ParseParameterList(scopeKind: ScopeKind): FuncParamList {
        if (!Skip(TokenKind.LPAREN)) {
            ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_left_paren, lookView,
                ConvertToken(lookView)).Emit()
            let invalid = FuncParamList()
            invalid.EnableAttr(Attribute.IS_BROKEN)
            invalid.begin = lookView.Begin()
            invalid.end = lookView.Begin()
            return invalid
        }
        let list = FuncParamList()
        try (cs = ChainScope(this, list)) {
            list.begin = lastView.Begin()
            list.leftParenPos = lastView.Begin()
            if (!ScopeKindEquals(scopeKind, ScopeKind.PROP_MEMBER_GETTER_BODY) &&
                !ScopeKindEquals(scopeKind, ScopeKind.PROP_MEMBER_SETTER_BODY) &&
                Seeing(TokenKind.THIS)) {
                Next()
                list.receiverPos = lastView.Begin()
                list.receiverModal = ParseLocalModeSuffix(receiverOrCall: true)
                if (list.receiverModal.isNone() && !compileOptions.enableLocalMode) {
                    ParseDiagnoseRefactor(DiagKindRefactor.parse_local_mode_disabled,
                        MakeRange(list.receiverPos, lastView.End())).Emit()
                }
                if (Skip(TokenKind.COMMA)) {
                    list.receiverCommaPos = lastView.Begin()
                } else if (!Seeing(TokenKind.RPAREN)) {
                    DiagExpectedRightDelimiter("(", list.leftParenPos)
                    list.end = lastView.End()
                    list.EnableAttr(Attribute.IS_BROKEN)
                    return list
                }
            }
            let namedParameter = Box<Option<FuncParam>>(None)
            let memberParameter = Box<Option<FuncParam>>(None)
            ParseZeroOrMoreSepTrailing(
                { pos: Position => list.params[list.params.size - 1].commaPos = pos },
                { =>
                    let parsed = ParseParamInParamList(scopeKind, namedParameter.value, memberParameter.value)
                    let param = parsed[0]
                    namedParameter.value = parsed[1]
                    memberParameter.value = parsed[2]
                    if (param.identifier.Val() == "...") {
                        list.hasVariableLenArg = true
                        list.variadicArgIndex = UInt64(list.params.size)
                        // An ellipsis is a complete parameter. Recover a stray
                        // name and type here so the return type stays attached.
                        if (Seeing(TokenKind.IDENTIFIER)) {
                            let token = Peek()
                            let builder = ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_character,
                                token, "')'", ConvertToken(token))
                            builder.AddMainHintArguments("')'")
                            builder.Emit()
                            param.EnableAttr(Attribute.IS_BROKEN)
                        }
                    }
                    list.params.add(param)
                    if (param.TestAttr(Attribute.IS_BROKEN)) {
                        // Preserve the next parameter or the function body when
                        // a broken parameter leaves unconsumed tokens.
                        while (!SeeingAny([TokenKind.COMMA, TokenKind.RPAREN, TokenKind.LCURL, TokenKind.END])) {
                            SkipPairedBrackets()
                            Next()
                        }
                    }
                },
                TokenKind.RPAREN)
            if (!Skip(TokenKind.RPAREN)) {
                DiagExpectedRightDelimiter("(", list.leftParenPos)
                list.end = lookView.End()
                list.EnableAttr(Attribute.IS_BROKEN)
                return list
            }
            if (ScopeKindEquals(scopeKind, ScopeKind.PROP_MEMBER_SETTER_BODY)) {
                if (list.params.isEmpty()) {
                    ParseDiagnoseRefactor(DiagKindRefactor.parse_setter_must_contain_one_parameter, list.begin).Emit()
                } else if (list.params.size > 1) {
                    ParseDiagnoseRefactor(DiagKindRefactor.parse_setter_can_only_accept_one_parameter,
                        list.params[1].begin).Emit()
                }
            }
            list.rightParenPos = lastView.Begin()
            list.end = lastView.End()
        }
        return list
    }

    func ParseFuncParam(): FuncParam {
        // C++: Parse/ParseAtom.cpp:1459-1490 ParserImpl::ParseFuncParam.
        let consumeTarget = { =>
            SeeingAny([TokenKind.DOUBLE_ARROW, TokenKind.COLON, TokenKind.COMMA, TokenKind.NL, TokenKind.SEMI,
                TokenKind.RCURL]) || SeeingCombinator(combinedDoubleArrow)
        }
        let param = FuncParam()
        try (cs = ChainScope(this, param)) {
            if (Skip(TokenKind.WILDCARD)) {
                param.identifier = SrcIdentifier("_", lookView.Begin(), lookView.End(), false)
            } else {
                param.identifier = ExpectIdentifierWithPos(param)
            }
            if (param.identifier.Empty()) {
                chainedAST[chainedAST.size - 1].EnableAttr(Attribute.IS_BROKEN)
                ConsumeUntilAny(consumeTarget, targetTokenConsumed: false)
            }
            param.isVar = false
            param.begin = lookView.Begin()
            if (Skip(TokenKind.COLON)) {
                param.colonPos = lastView.Begin()
                // A lambda parameter is a parameter slot: Sema checks its mode like a function parameter's.
                param.typeNode = ParseType(compileOptions.IsLocalModeAnalysis())
                if (let Some(typeNode) <- param.typeNode) {
                    param.end = typeNode.end
                }
            } else {
                param.end = param.identifier.GetRawEndPos()
            }
        }
        return param
    }

    private func ParseLetOrVarInParamList(scopeKind: ScopeKind, fp: FuncParam): Position {
        let isPrimaryConstructor = ScopeKindEquals(scopeKind, ScopeKind.PRIMARY_CONSTRUCTOR_BODY_FOR_CLASS) ||
            ScopeKindEquals(scopeKind, ScopeKind.PRIMARY_CONSTRUCTOR_BODY_FOR_STRUCT)
        var memberStartPos = INVALID_POSITION
        if (Skip(TokenKind.LET) || Skip(TokenKind.VAR)) {
            fp.hasLetOrVar = true
            fp.keywordPos = lastView.Begin()
            if (!isPrimaryConstructor) {
                ParseDiagnoseRefactor(
                    DiagKindRefactor.parse_expected_parameter_rp,
                    lastView,
                    ConvertToken(lastView)).Emit()
            } else {
                fp.isMemberParam = true
                fp.isVar = lastView.kind == TokenKind.VAR
                memberStartPos = lastView.Begin()
                fp.begin = memberStartPos
            }
        } else if (HasModifier(fp.modifiers, TokenKind.CONST) && lastView.kind == TokenKind.CONST) {
            let scope = if (isPrimaryConstructor) { "primary constructor paramlist" } else { "paramlist" }
            let decl = if (isPrimaryConstructor) {
                "const member variable declaration"
            } else {
                "const variable declaration"
            }
            let builder = ParseDiagnoseRefactor(DiagKindRefactor.parse_unexpected_declaration_in_scope,
                MakeRange(lastView.Begin(), lastView.Begin() + "const".size), decl, scope)
            builder.AddMainHintArguments(decl)
            builder.Emit()
        }
        return memberStartPos
    }

    func ParseParameter(scopeKind: ScopeKind): FuncParam {
        let param = FuncParam()
        try (cs = ChainScope(this, param)) {
            ParseAnnotations(param.annotations)
            for (anno in param.annotations) {
                if (IsWasmJsAnnotationKind(anno.kind)) {
                    DiagnoseWasmJsPlacement(anno, "a JavaScript import or export declaration")
                }
            }
            let mods = ArrayList<Modifier>()
            ParseModifiers(mods)
            for (modifier in mods) { param.modifiers.add(modifier) }
        let memberStart = ParseLetOrVarInParamList(scopeKind, param)
        if (Skip(TokenKind.ELLIPSIS)) {
            param.identifier = SrcIdentifier("...", "...", lastView.Begin(), lastView.End(), false)
            param.begin = if (!param.modifiers.isEmpty()) { param.modifiers[0].begin } else { param.identifier.Begin() }
            param.end = param.identifier.End()
            return param
        }
        if (Skip(TokenKind.WILDCARD)) {
            if (param.hasLetOrVar) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_wildcard_can_not_be_used_as_member_name, lastView).Emit()
                param.EnableAttr(Attribute.IS_BROKEN)
            }
            param.identifier = SrcIdentifier("_", "_", lastView.Begin(), lastView.End(), false)
        } else {
            param.identifier = ExpectIdentifierWithPos(param)
        }
        param.begin = lookView.Begin()
        if (param.identifier.Val() == INVALID_IDENTIFIER) {
            param.begin = PeekView().Begin()
            param.typeNode = InvalidType(PeekView().Begin())
            param.assignment = InvalidExpr(PeekView().Begin())
            param.end = PeekView().End()
            param.EnableAttr(Attribute.HAS_BROKEN)
            param.EnableAttr(Attribute.IS_BROKEN)
            return param
        }
        if (!ScopeKindEquals(scopeKind, ScopeKind.PROP_MEMBER_SETTER_BODY) &&
            !ScopeKindEquals(scopeKind, ScopeKind.PROP_MEMBER_GETTER_BODY) && Skip(TokenKind.NOT)) {
            if (param.identifier.Val() == "_") {
                let builder = ParseDiagnoseRefactor(
                    DiagKindRefactor.parse_expected_character,
                    lastView,
                    "':'",
                    lastView.Value())
                builder.AddMainHintArguments("':'")
                param.EnableAttr(Attribute.IS_BROKEN)
                builder.Emit()
            }
            param.notMarkPos = lastView.Begin()
            param.isNamedParam = true
        }
        if (ScopeKindEquals(scopeKind, ScopeKind.PROP_MEMBER_SETTER_BODY) ||
            ScopeKindEquals(scopeKind, ScopeKind.PROP_MEMBER_GETTER_BODY)) {
            param.end = param.identifier.End()
            return param
        }
        if (!Skip(TokenKind.COLON)) {
            DiagExpectCharacter("':'")
            let invalidType = InvalidType(PeekView().Begin())
            invalidType.isBroken = true
            param.typeNode = invalidType
            param.end = invalidType.end
            param.EnableAttr(Attribute.HAS_BROKEN)
            param.EnableAttr(Attribute.IS_BROKEN)
            return param
        } else {
            param.colonPos = lastView.Begin()
            param.typeNode = ParseType(ScopeKindEquals(scopeKind, ScopeKind.UNKNOWN_SCOPE))
        }
        if (Skip(TokenKind.ASSIGN)) {
            if (!param.isNamedParam) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_dot_lparen, lastView, ConvertToken(lastView)).Emit()
                param.EnableAttr(Attribute.IS_BROKEN)
            }
            param.assignPos = lastView.Begin()
            param.assignment = ParseExpr()
        }
        if (Skip(TokenKind.ELLIPSIS)) {
            param.identifier = SrcIdentifier("...", "...", lastView.Begin(), lastView.End(), false)
        }
        param.end = if (let Some(expr) <- param.assignment) {
            expr.end
        } else if (let Some(ty) <- param.typeNode) {
            ty.end
        } else {
            param.identifier.End()
        }
        if (param.isMemberParam) {
            param.begin = memberStart
        }
        }
        return param
    }

    func ParseParamInParamList(
        scopeKind: ScopeKind,
        meetNamedParameter: Option<FuncParam>,
        meetMemberParams: Option<FuncParam>
    ): (FuncParam, Option<FuncParam>, Option<FuncParam>) {
        if (SeeingMacroCallDecl() && !enableCustomAnno) {
            return (ParseMacroCall(scopeKind), meetNamedParameter, meetMemberParams)
        }
        let param = ParseParameter(scopeKind)
        var namedParameter = meetNamedParameter
        var memberParameter = meetMemberParams
        try (cs = ChainScope(this, param)) {
            if (let Some(firstNamed) <- meetNamedParameter) {
                if (!param.isNamedParam) {
                    DiagNamedParameterAfterUnnamed(param, firstNamed)
                }
            } else if (param.isNamedParam) {
                namedParameter = param
            }
            if (let Some(firstMember) <- meetMemberParams) {
                if (!param.isMemberParam) {
                    DiagMemberParameterAfterRegular(param, firstMember)
                }
            } else if (param.isMemberParam) {
                memberParameter = param
            }
            CheckModifierInParamList(scopeKind, param.modifiers, param.isMemberParam, param)
            if (Seeing(TokenKind.COMMA)) {
                param.commaPos = PeekView().Begin()
            }
            SetDeclBeginPos(param)
            CheckDeprecationOfFuncParam(param)
        }
        return (param, namedParameter, memberParameter)
    }

    private func CheckModifierInParamList(
        scopeKind: ScopeKind,
        modifiers: ArrayList<Modifier>,
        isMember: Bool,
        fp: FuncParam
    ): Unit {
        if (modifiers.isEmpty()) {
            return
        }
        if (!isMember) {
            if (!fp.TestAttr(Attribute.HAS_BROKEN)) {
                DiagExpectNoModifier(modifiers[0])
            }
        } else {
            if (HasModifier(modifiers, TokenKind.CONST)) {
                DiagUnExpectedModifierOnDeclaration(fp)
            }
            EnableModifierAttrs(fp, CheckDeclModifiers(modifiers, scopeKind, DefKind.VARIABLE))
        }
    }

    private func CheckDeprecationOfFuncParam(param: FuncParam): Unit {
        for (anno in param.annotations) {
            if (anno.kind != AnnotationKind.DEPRECATED) {
                continue
            }
            if (!param.isNamedParam) {
                DiagDeprecatedInvalidTarget(anno, "Not named parameter")
            }
            if (let None <- param.assignment) {
                DiagDeprecatedInvalidTarget(anno, "Parameter without default value")
            }
        }
    }
}
