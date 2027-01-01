package cjcj::parse

import cjcj::utils.CJC_ASSERT
import std.collection.*
import cjcj::lex.{TokenId, TokenView}

extend Parser {
    func ParseFuncDecl(scopeKind: ScopeKind, modifiers: ArrayList<Modifier>, annos: ArrayList<Annotation>): FuncDecl {
        let ret = FuncDecl()
        try (cs = ChainScope(this, ret)) {
            ret.keywordPos = PeekView().Begin()
            ret.begin = PeekView().Begin()
            Next()
            var funcScopeKind = scopeKind
            if (forImport && ScopeKindEquals(funcScopeKind, ScopeKind.CLASS_BODY) &&
                HasModifier(modifiers, TokenKind.MUT)) {
                funcScopeKind = ScopeKind.INTERFACE_BODY
            }
            let arktsAnnotated = HasAnnotation(annos, AnnotationKind.ARKTS)
            let wasmJsImported = wasmJsInteropEnabled && HasAnnotation(annos, AnnotationKind.JS)
            if ((arktsAnnotated || wasmJsImported) && ScopeKindEquals(funcScopeKind, ScopeKind.TOPLEVEL) &&
                HasModifier(modifiers, TokenKind.FOREIGN)) {
                // Preserve source identity even when another modifier fails validation.
                ret.EnableAttr(Attribute.FOREIGN)
            }
            EnableModifierAttrs(ret, CheckDeclModifiers(modifiers, funcScopeKind, DefKind.FUNC,
                arktsAnnotated: arktsAnnotated, wasmJsImported: wasmJsImported))
            if (ret.TestAttr(Attribute.OPERATOR)) {
                ret.identifier = ExpectOperatorIdentifier(ret)
            } else {
                ret.identifier = ExpectIdentifierWithPos(ret)
            }
            if (ret.identifier.Begin() == INVALID_POSITION) {
                ret.identifier.SetPos(PeekView().Begin(), PeekView().End())
            }
            for (modifier in modifiers) {
                ret.modifiers.add(modifier)
            }
            let body = ParseFuncBody(funcScopeKind)
            ret.funcBody = body
            if (let None <- body.body && let None <- body.retType) {
                if (ret.TestAttr(Attribute.COMMON)) {
                    ParseDiagnoseRefactor(DiagKindRefactor.parse_common_function_must_have_return_type, ret).Emit()
                }
                if (ret.TestAttr(Attribute.SPECIFIC)) {
                    ParseDiagnoseRefactor(DiagKindRefactor.parse_specific_function_must_have_return_type, ret).Emit()
                }
            }
            if (HasModifier(modifiers, TokenKind.UNSAFE) ||
                (HasModifier(modifiers, TokenKind.FOREIGN) && !wasmJsImported &&
                    !HasAnnotation(annos, AnnotationKind.OBJ_C))) {
                SetUnsafe(ret, modifiers: modifiers)
            }
            let ffiParser = FFIParserImpl(this)
            ffiParser.CheckFuncSignature(ret, annos, funcScopeKind)
            ParseFuncDeclAnnos(annos, ret)
            CheckFuncBody(funcScopeKind, ret, body)
            ret.end = body.end
            if (body.paramLists.size > 1) {
                ParseDiagnoseRefactor(
                    DiagKindRefactor.parse_expected_left_brace, body.paramLists[1].begin, "(").Emit()
            }
            if (ret.identifier == "main" && !ret.identifier.IsRaw()) {
                DiagIllegalFunc(ret)
            }
            SetDefaultFunc(funcScopeKind, ret)
            if (!ScopeKindEquals(funcScopeKind, ScopeKind.CLASS_BODY) &&
                !ScopeKindEquals(funcScopeKind, ScopeKind.INTERFACE_BODY)) {
                ffiParser.CheckForeignNameAnnotation(ret)
            }
            if (!ScopeKindEquals(funcScopeKind, ScopeKind.CLASS_BODY)) {
                ffiParser.ObjC().CheckInitAnnotation(ret)
            }
        }
        return ret
    }

    func ParseFuncDeclAnnos(annos: ArrayList<Annotation>, decl: Decl): Unit {
        decl.annotations.clear()
        for (anno in annos) {
            decl.annotations.add(anno)
            if (anno.kind == AnnotationKind.ARKTS) {
                decl.EnableAttr(Attribute.ARKTS)
            } else if (anno.kind == AnnotationKind.INTRINSIC) {
                decl.EnableAttr(Attribute.INTRINSIC)
            } else if (anno.kind == AnnotationKind.NUMERIC_OVERFLOW) {
                decl.EnableAttr(Attribute.NUMERIC_OVERFLOW)
                match (decl) {
                    case fd: FuncDecl => fd.overflowStrategy = anno.overflowStrategy
                    case ctor: PrimaryCtorDecl => ctor.overflowStrategy = anno.overflowStrategy
                    case entry: MainDecl => entry.overflowStrategy = anno.overflowStrategy
                    case _ => ()
                }
            } else if (anno.kind == AnnotationKind.FASTNATIVE) {
                match (decl) {
                    case fd: FuncDecl => fd.isFastNative = true
                    case ctor: PrimaryCtorDecl => ctor.isFastNative = true
                    case entry: MainDecl => entry.isFastNative = true
                    case _ => ()
                }
            }
            if (anno.kind == AnnotationKind.FROZEN && (let Some(fd) <- (decl as FuncDecl))) {
                fd.isFrozen = true
            }
        }
    }

    func ParseMainDecl(scopeKind: ScopeKind, modifiers: ArrayList<Modifier>, annos: ArrayList<Annotation>): MainDecl {
        let ret = MainDecl()
        try (cs = ChainScope(this, ret)) {
            CheckNoDeprecatedAnno(annos, "main")
            ApplyModifiersAndAnnotations(ret, modifiers, annos)
            let keywordToken = ExpectView(TokenKind.MAIN, "expected function keyword")
            ret.keywordPos = keywordToken.Begin()
            ret.begin = keywordToken.Begin()
            ret.identifier = SrcIdentifier("main", "main", ret.keywordPos, ret.keywordPos + 4, false)
            CheckDeclarationInScope(scopeKind, DefKind.MAIN)
            let body = ParseFuncBody(ScopeKind.MAIN_BODY)
            ret.funcBody = body
            ret.end = body.end
            if (body.paramLists.size > 1) {
                ParseDiagnoseRefactor(
                    DiagKindRefactor.parse_expected_left_brace, body.paramLists[1].begin, "(").Emit()
            }
            for (anno in annos) {
                if (IsWasmJsAnnotationKind(anno.kind)) { continue }
                if (!compileOptions.experimentalMode && IsArkTSOnlyAnnotationKind(anno.kind)) { continue }
                if (anno.kind != AnnotationKind.WHEN && anno.kind != AnnotationKind.NUMERIC_OVERFLOW &&
                    anno.kind != AnnotationKind.C) {
                    DiagUnexpectedAnnoOn(annos[0], ret.identifier.Begin(), annos[0].identifier.Val(),
                        ret.identifier.Val())
                }
            }
            if (let None <- body.body) {
                DiagMissingBody("main function", "", lastView.End())
            }
            ParseFuncDeclAnnos(annos, ret)
            EnableModifierAttrs(ret, CheckDeclModifiers(modifiers, scopeKind, DefKind.MAIN))
            if (ret.TestAttr(Attribute.UNSAFE)) {
                SetUnsafe(ret, modifiers: modifiers)
            }
        }
        return ret
    }

    private func CheckFuncBody(scopeKind: ScopeKind, decl: FuncDecl, funcBody: FuncBody): Unit {
        if (let Some(_) <- funcBody.generic) {
            decl.EnableAttr(Attribute.GENERIC)
        }
        if (decl.TestAttr(Attribute.INTRINSIC)) {
            if (!ScopeKindEquals(scopeKind, ScopeKind.TOPLEVEL) && !ScopeKindEquals(scopeKind, ScopeKind.UNKNOWN_SCOPE)) {
                ParseDiagnoseRefactor(
                    DiagKindRefactor.parse_intrinsic_function_must_be_toplevel,
                    MakeRange(decl.begin, lastView.End())).Emit()
            }
            if (let Some(block) <- funcBody.body) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_intrinsic_function_cannot_have_body, block).Emit()
            }
        }

        let inClassLikeScope = ScopeKindEquals(scopeKind, ScopeKind.CLASS_BODY) ||
            ScopeKindEquals(scopeKind, ScopeKind.INTERFACE_BODY)
        if (let None <- funcBody.body && !parseDeclFile &&
            !ScopeKindEquals(scopeKind, ScopeKind.UNKNOWN_SCOPE) &&
            !decl.TestAnyAttr(Attribute.FOREIGN, Attribute.INTRINSIC, Attribute.OBJ_C_FOREIGN)) {
            if (CanBeAbstract(decl, scopeKind)) {
                decl.EnableAttr(Attribute.ABSTRACT)
            } else if (!funcBody.TestAttr(Attribute.HAS_BROKEN) && !inClassLikeScope &&
                !decl.TestAttr(Attribute.COMMON)) {
                DiagMissingBody(
                    "function",
                    if (!decl.identifier.Valid()) { "" } else { " '${decl.identifier.Val()}'" },
                    lastView.End())
            }
        }

        if (decl.TestAttr(Attribute.FOREIGN)) {
            if (decl.TestAttr(Attribute.GENERIC)) {
                if (let Some(generic) <- funcBody.generic) {
                    ParseDiagnoseRefactor(DiagKindRefactor.parse_foreign_func_should_not_be_generic, generic).Emit()
                } else {
                    ParseDiagnoseRefactor(DiagKindRefactor.parse_foreign_func_should_not_be_generic, decl).Emit()
                }
                decl.EnableAttr(Attribute.IS_BROKEN)
            }
            if (let None <- funcBody.retType) {
                var foreignPos = decl.keywordPos
                for (modifier in decl.modifiers) {
                    if (modifier.modifier == TokenKind.FOREIGN) {
                        foreignPos = modifier.begin
                        break
                    }
                }
                ParseDiagnoseRefactor(
                    DiagKindRefactor.parse_foreign_func_must_declare_return_type,
                    MakeRange(foreignPos, decl.keywordPos + 4)).Emit()
                decl.EnableAttr(Attribute.IS_BROKEN)
            }
            if (let Some(block) <- funcBody.body) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_foreign_function_with_body, block).Emit()
                decl.EnableAttr(Attribute.IS_BROKEN)
            }
        }
        CheckVariableParams(decl)
    }

    func CheckInitCtorDeclBody(ctor: FuncDecl): Unit {
        if (let Some(owner) <- ctor.outerDecl && owner.IsClassLikeDecl() &&
            owner.TestAttr(Attribute.FOREIGN) &&
            (owner.HasAnno(AnnotationKind.ARKTS) || (wasmJsInteropEnabled && owner.HasAnno(AnnotationKind.JS)))) {
            return
        }
        if (let None <- ctor.funcBody.flatMap({ fb => fb.body }) &&
            !ctor.TestAnyAttr(Attribute.COMMON, Attribute.JAVA_FOREIGN, Attribute.OBJ_C_FOREIGN)) {
            DiagMissingBody("constructor", "", ctor.end)
            if (!parseDeclFile) {
                ctor.EnableAttr(Attribute.HAS_BROKEN)
            }
        }
    }

    func CheckConstructorBody(ctor: FuncDecl, scopeKind: ScopeKind, inMacro!: Bool = false): Unit {
        CJC_ASSERT(ctor.TestAttr(Attribute.CONSTRUCTOR))
        if (let Some(funcBody) <- ctor.funcBody) {
            if (let Some(retType) <- funcBody.retType) {
                ParseDiagnoseRefactor(
                    DiagKindRefactor.parse_invalid_return_type, retType, "constructor").Emit()
                ctor.EnableAttr(Attribute.HAS_BROKEN)
            }
        }
        let isInClassLike = ScopeKindEquals(scopeKind, ScopeKind.CLASS_BODY) ||
            ScopeKindEquals(scopeKind, ScopeKind.STRUCT_BODY)
        if ((!isInClassLike || inMacro) && (let None <- ctor.funcBody.flatMap({ fb => fb.body })) &&
            !ctor.TestAttr(Attribute.COMMON)) {
            DiagMissingBody("constructor", "", ctor.end)
            ctor.EnableAttr(Attribute.HAS_BROKEN)
        }
    }

    func CanBeAbstract(decl: Decl, scopeKind: ScopeKind): Bool {
        match (decl) {
            case fd: FuncDecl =>
                if (let Some(body) <- fd.funcBody && let Some(_) <- body.body) { return false }
            case property: PropDecl =>
                if (!property.getters.isEmpty() || !property.setters.isEmpty()) { return false }
            case ctor: PrimaryCtorDecl =>
                if (let Some(body) <- ctor.funcBody && let Some(_) <- body.body) { return false }
            case _ => ()
        }
        return ScopeKindEquals(scopeKind, ScopeKind.INTERFACE_BODY) ||
            (ScopeKindEquals(scopeKind, ScopeKind.CLASS_BODY) && !decl.TestAttr(Attribute.COMMON))
    }

    func SetDefaultFunc(scopeKind: ScopeKind, decl: Decl): Unit {
        if (!ScopeKindEquals(scopeKind, ScopeKind.INTERFACE_BODY)) {
            return
        }
        if (decl.astKind == ASTKind.FUNC_DECL) {
            let defaultFunc = !decl.TestAttr(Attribute.FOREIGN) && !decl.TestAttr(Attribute.ABSTRACT)
            if (defaultFunc) {
                decl.EnableAttr(Attribute.DEFAULT)
            }
        } else if (decl.astKind == ASTKind.PROP_DECL) {
            if (decl.TestAttr(Attribute.ABSTRACT)) {
                return
            }
            decl.EnableAttr(Attribute.DEFAULT)
            if (let Some(propDecl) <- (decl as PropDecl)) {
                for (setter in propDecl.setters) {
                    setter.EnableAttr(Attribute.DEFAULT)
                }
                for (getter in propDecl.getters) {
                    getter.EnableAttr(Attribute.DEFAULT)
                }
            }
        }
    }

    func ExpectOperatorIdentifier(ret: FuncDecl): SrcIdentifier {
        let operatorToken = SkipOverloadingOperatorView()
        if (operatorToken.kind == TokenKind.ILLEGAL) {
            DiagInvalidOverloadedOperator()
            Next()
            return SrcIdentifier("", "", PeekView().Begin(), PeekView().Begin(), false)
        }
        if (!Seeing(TokenKind.LPAREN) && !Seeing(TokenKind.LT)) {
            DiagExpectCharacter("'('")
            Next()
        }
        ret.op = operatorToken.kind
        return SrcIdentifier(operatorToken.Value(), operatorToken.Value(), operatorToken.Begin(), operatorToken.End(), false)
    }

    private func SkipOverloadingOperatorView(): TokenView {
        if (Skip(TokenKind.RSHIFT)) {
            return lastView
        }
        if (Skip(TokenKind.GE)) {
            return lastView
        }
        if (SeeingCombinator([TokenKind.GT, TokenKind.GT])) {
            let start = PeekView().Begin()
            SkipCombinator([TokenKind.GT, TokenKind.GT])
            return lexer.stream.synthetic(TokenKind.RSHIFT, ">>", start, lastView.End())
        }
        if (SeeingCombinator([TokenKind.GT, TokenKind.ASSIGN])) {
            let start = PeekView().Begin()
            SkipCombinator([TokenKind.GT, TokenKind.ASSIGN])
            return lexer.stream.synthetic(TokenKind.GE, ">=", start, lastView.End())
        }
        if (Seeing([TokenKind.LSQUARE, TokenKind.RSQUARE])) {
            let start = PeekView().Begin()
            Skip(TokenKind.LSQUARE)
            Skip(TokenKind.RSQUARE)
            return lexer.stream.synthetic(TokenKind.LSQUARE, "[]", start, lastView.End())
        }
        if (Seeing([TokenKind.LPAREN, TokenKind.RPAREN])) {
            let start = PeekView().Begin()
            Skip(TokenKind.LPAREN)
            Skip(TokenKind.RPAREN)
            return lexer.stream.synthetic(TokenKind.LPAREN, "()", start, lastView.End())
        }
        if (SkipOperator()) {
            return lastView
        }
        var invalid = lexer.stream.view(TokenId())
        invalid.kind = TokenKind.ILLEGAL
        return invalid
    }

    func SkipOperator(): Bool {
        return Skip(TokenKind.NOT) || Skip(TokenKind.ADD) || Skip(TokenKind.SUB) || Skip(TokenKind.EXP) ||
            Skip(TokenKind.MUL) || Skip(TokenKind.DIV) || Skip(TokenKind.MOD) || Skip(TokenKind.LSHIFT) ||
            Skip(TokenKind.LT) || Skip(TokenKind.LE) || Skip(TokenKind.GT) || Skip(TokenKind.EQUAL) ||
            Skip(TokenKind.NOTEQ) || Skip(TokenKind.BITAND) || Skip(TokenKind.BITXOR) || Skip(TokenKind.BITOR)
    }

    func ParseFuncBody(scopeKind: ScopeKind): FuncBody {
        let body = FuncBody()
        body.begin = lastView.Begin()
        try (cs = ChainScope(this, body)) {
            // C++: Parse/ParseDecl.cpp:2304-2307 ParserImpl::ParseFuncBody.
            if (!ScopeKindEquals(scopeKind, ScopeKind.MAIN_BODY) && Skip(TokenKind.LT)) {
                body.generic = ParseGeneric()
            }
            ParseFuncParameters(scopeKind, body)
            let paramsEnd = lastView.End()
            if (ScopeKindEquals(scopeKind, ScopeKind.PROP_MEMBER_SETTER_BODY) ||
                ScopeKindEquals(scopeKind, ScopeKind.PROP_MEMBER_GETTER_BODY)) {
                ParsePropMemberBody(scopeKind, body)
                return body
            }
            if (Skip(TokenKind.COLON)) {
                body.colonPos = lastView.Begin()
                // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:2327-2341
                if (ScopeKindEquals(scopeKind, ScopeKind.CLASS_BODY) && Seeing(TokenKind.THISTYPE)) {
                    enableThis = true
                }
                if (SeeingAny(GetTypeFirst()) || SeeingContextualKeyword()) {
                    body.retType = ParseType(compileOptions.IsLocalModeAnalysis())
                } else {
                    body.EnableAttr(Attribute.IS_BROKEN)
                    DiagExpectedIdentifierFuncBody(body)
                    TryConsumeUntilAny([TokenKind.LCURL, TokenKind.WHERE])
                }
                if (ScopeKindEquals(scopeKind, ScopeKind.CLASS_BODY)) {
                    enableThis = false
                }
            }
            ParseFuncGenericConstraints(body)
            if (Seeing(TokenKind.LCURL)) {
                body.body = ParseBlock(ScopeKind.FUNC_BODY)
                if (let Some(block) <- body.body) { body.end = block.end }
            } else if (let Some(generic) <- body.generic && !generic.genericConstraints.isEmpty()) {
                body.end = generic.genericConstraints[generic.genericConstraints.size - 1].end
            } else if (let Some(retType) <- body.retType) {
                body.end = retType.end
            } else {
                body.end = paramsEnd
            }
        }
        return body
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:2368-2379
    func ParseFuncGenericConstraints(fb: FuncBody): Unit {
        if (Skip(TokenKind.WHERE)) {
            if (let Some(generic) <- fb.generic) {
                for (constraint in ParseGenericConstraints()) {
                    generic.genericConstraints.add(constraint)
                }
            } else {
                DiagUnexpectedWhere(MakeRange(lastView.Begin(), lastView.End()))
            }
        } else if (let Some(_) <- fb.generic && Seeing(TokenKind.IDENTIFIER)) {
            ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_where_brace, lookView,
                ConvertToken(lookView)).Emit()
        }
    }
}
