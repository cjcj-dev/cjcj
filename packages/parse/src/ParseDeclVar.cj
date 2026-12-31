package cjcj::parse

import cjcj::ast.Node
import cjcj::ast.VisitAction
import cjcj::ast.Walker
import cjcj::utils.CJC_ABORT
import std.collection.*
import cjcj::lex.TokenView

extend Parser {
    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:141-164
    private func ParseIrrefutablePattern(attributes: ArrayList<Attribute>, isVar: Bool, inDecl: Bool): Pattern {
        if (Skip(TokenKind.WILDCARD)) {
            return WildcardPattern(lastView.Begin())
        }
        if (Seeing(TokenKind.LPAREN)) {
            return ParseTuplePattern(false, attributes, isVar, inDecl)
        }
        if (SeeingIdentifierAndTargetOp([TokenKind.LPAREN, TokenKind.DOT, TokenKind.LT])) {
            return ParseEnumPattern(attributes, isVar, inDecl)
        }
        if (Seeing(TokenKind.IDENTIFIER) || SeeingContextualKeyword()) {
            let begin = PeekView().Begin()
            let identifier = ParseIdentifierFromToken(PeekView())
            return ParseVarPattern(attributes, identifier, begin, isVar)
        }
        CJC_ABORT()
        return InvalidPattern(PeekView().Begin())
    }

    func ParseVarOrLet(scopeKind: ScopeKind, modifiers: ArrayList<Modifier>, annos: ArrayList<Annotation>): Decl {
        let key = PeekView()
        let isVar = key.kind == TokenKind.VAR
        let isConst = key.kind == TokenKind.CONST
        Next()
        if (SeeingVarWithPatternStart()) {
            return ParseVarWithPatternDecl(scopeKind, modifiers, annos, key, isVar, isConst)
        }
        if (SeeingIdentifierLike()) {
            return ParseVarDecl(scopeKind, modifiers, annos, key, isVar, isConst)
        }
        DiagExpectedIdentifierOrPattern(isVar, key.Begin(), isConst)
        ConsumeUntil(TokenKind.NL)
        return InvalidDecl(key.Begin())
    }

    func ParseConstVariable(
        scopeKind: ScopeKind,
        modifiers: ArrayList<Modifier>,
        annos: ArrayList<Annotation>
    ): Decl {
        let key = lastView
        let ret: Decl
        if (SeeingVarWithPatternStart()) {
            ret = ParseVarWithPatternDecl(scopeKind, modifiers, annos, key, false, true)
        } else if (SeeingIdentifierLike()) {
            ret = ParseVarDecl(scopeKind, modifiers, annos, key, false, true)
        } else {
            DiagExpectedIdentifierOrPattern(false, key.Begin(), true)
            ConsumeUntil(TokenKind.NL)
            ret = InvalidDecl(key.Begin())
        }
        // C++ ParseDecl.cpp:248-252 moves annos through ParseVarOrLetOrConst into ret.
        annos.clear()
        return ret
    }

    private func SeeingVarWithPatternStart(): Bool {
        return Seeing(TokenKind.WILDCARD) || Seeing(TokenKind.LPAREN) ||
            SeeingIdentifierAndTargetOp([TokenKind.LPAREN, TokenKind.DOT, TokenKind.LT])
    }

    func CheckDeclarationInScope(sk: ScopeKind, dk: DefKind): Unit {
        if (ScopeKindEquals(sk, ScopeKind.UNKNOWN_SCOPE)) {
            return
        }
        if (!HasScopeRules(dk, sk)) {
            let node = chainedAST[chainedAST.size - 1]
            if (!node.TestAttr(Attribute.HAS_BROKEN)) {
                DiagUnexpectedDeclInScope(sk)
                node.EnableAttr(Attribute.HAS_BROKEN)
            }
        }
    }

    private func ParseVarDecl(
        scopeKind: ScopeKind,
        modifiers: ArrayList<Modifier>,
        annos: ArrayList<Annotation>,
        key: TokenView,
        isVar: Bool,
        isConst: Bool
    ): VarDecl {
        let decl = VarDecl()
        try (cs = ChainScope(this, decl)) {
            ApplyModifiersAndAnnotations(decl, modifiers, annos)
            decl.begin = key.Begin()
            decl.isVar = isVar
            decl.isConst = isConst
            decl.keywordPos = key.Begin()
            CheckDeclarationInScope(scopeKind, DefKind.VARIABLE)
            decl.identifier = ExpectIdentifierWithPos(decl)
            ParseTypeAndExpr(decl)
            EnableModifierAttrs(decl, CheckDeclModifiers(modifiers, scopeKind, DefKind.VARIABLE,
                wasmJsImported: wasmJsInteropEnabled && decl.HasAnno(AnnotationKind.JS)))
            if (decl.HasAnno(AnnotationKind.ARKTS)) { decl.EnableAttr(Attribute.ARKTS) }
            CheckVarDeclModifiers(modifiers, decl, scopeKind, key)
            if ((ScopeKindEquals(scopeKind, ScopeKind.CLASS_BODY) || ScopeKindEquals(scopeKind, ScopeKind.STRUCT_BODY)) &&
                !HasModifier(modifiers, TokenKind.STATIC)) {
                if (let Some(ty) <- decl.typeNode) {
                    if (let Some(modal) <- ty.modal) {
                        DiagnoseUnexpectedLocalMode(modal)
                    }
                }
            }
        }
        return decl
    }

    private func ParseVarWithPatternDecl(
        scopeKind: ScopeKind,
        modifiers: ArrayList<Modifier>,
        annos: ArrayList<Annotation>,
        key: TokenView,
        isVar: Bool,
        isConst: Bool
    ): VarWithPatternDecl {
        let decl = VarWithPatternDecl()
        try (cs = ChainScope(this, decl)) {
            decl.isVar = isVar
            decl.isConst = isConst
            decl.keywordPos = key.Begin()
            decl.begin = key.Begin()
            let attrs = CheckDeclModifiers(modifiers, scopeKind, DefKind.VARIABLE)
            let pattern = ParseIrrefutablePattern(attrs, isVar, true)
            ApplyModifiersAndAnnotations(decl, modifiers, annos)
            EnableModifierAttrs(decl, attrs)
            decl.irrefutablePattern = pattern
            ParseTypeAndExpr(decl)
            if (ScopeKindEquals(scopeKind, ScopeKind.TOPLEVEL)) {
                let setGlobalAttr = { node: Node =>
                    node.EnableAttr(Attribute.GLOBAL)
                    VisitAction.WALK_CHILDREN
                }
                Walker(pattern, visitPre: setGlobalAttr).Walk()
            }
            if (decl.end.IsZero()) {
                decl.end = pattern.end
            }
            if ((pattern.astKind == ASTKind.TUPLE_PATTERN || pattern.astKind == ASTKind.ENUM_PATTERN ||
                    pattern.astKind == ASTKind.WILDCARD_PATTERN) &&
                (ScopeKindEquals(scopeKind, ScopeKind.CLASS_BODY) ||
                    ScopeKindEquals(scopeKind, ScopeKind.STRUCT_BODY))) {
                DiagParseIllegalDeclarationPattern(decl, scopeKind)
                decl.EnableAttr(Attribute.IS_BROKEN)
            }
            if (!decl.isConst && HasModifier(modifiers, TokenKind.CONST)) {
                DiagUnExpectedModifierOnDeclaration(decl)
                decl.EnableAttr(Attribute.IS_BROKEN)
            } else if (let None <- decl.initializer) {
                if (decl.isConst) {
                    DiagConstVariableExpectedInitializer(decl)
                    decl.EnableAttr(Attribute.IS_BROKEN)
                } else if (!ScopeKindEquals(scopeKind, ScopeKind.TOPLEVEL) && (let None <- decl.typeNode)) {
                    DiagExpectedTypeOrInitializerInPattern(decl)
                    decl.EnableAttr(Attribute.IS_BROKEN)
                } else if (ScopeKindEquals(scopeKind, ScopeKind.TOPLEVEL) && !diag.ignoreScopeCheck) {
                    DiagExpectedInitializerForToplevelVar(decl)
                    decl.EnableAttr(Attribute.IS_BROKEN)
                }
            }
        }
        return decl
    }

    func ParseTypeAndExpr(ret: VarDeclAbstract): Unit {
        if (Skip(TokenKind.COLON)) {
            ret.colonPos = lastView.Begin()
            ret.typeNode = ParseType(compileOptions.IsLocalModeAnalysis())
            if (let Some(typeNode) <- ret.typeNode) {
                if (typeNode.TestAttr(Attribute.IS_BROKEN) || typeNode.TestAttr(Attribute.HAS_BROKEN)) {
                    ret.EnableAttr(Attribute.HAS_BROKEN)
                }
            }
        }
        if (Skip(TokenKind.ASSIGN)) {
            ret.assignPos = lastView.Begin()
            ret.initializer = ParseExpr(ExprKind.VAR_INIT)
        }
        ret.end = if (let Some(expr) <- ret.initializer) {
            expr.end
        } else if (let Some(ty) <- ret.typeNode) {
            ty.end
        } else if (!ret.identifier.Empty()) {
            ret.identifier.End()
        } else {
            ret.end
        }
    }

    private func CheckVarDeclModifiers(
        modifiers: ArrayList<Modifier>,
        varDecl: VarDecl,
        scopeKind: ScopeKind,
        keyToken: TokenView
    ): Unit {
        if (HasModifier(modifiers, TokenKind.UNSAFE) ||
            (HasModifier(modifiers, TokenKind.FOREIGN) && !(wasmJsInteropEnabled && varDecl.HasAnno(AnnotationKind.JS)))) {
            SetUnsafe(varDecl, modifiers: modifiers)
        }
        if (!varDecl.isConst && HasModifier(modifiers, TokenKind.CONST)) {
            DiagUnExpectedModifierOnDeclaration(varDecl)
        } else if (varDecl.isConst &&
            (ScopeKindEquals(scopeKind, ScopeKind.CLASS_BODY) || ScopeKindEquals(scopeKind, ScopeKind.STRUCT_BODY)) &&
            !HasModifier(modifiers, TokenKind.STATIC)) {
            DiagConstVariableExpectedStatic(keyToken.materialize())
        } else if ((let None <- varDecl.initializer) && !varDecl.TestAttr(Attribute.HAS_BROKEN)) {
            if (varDecl.isConst) {
                DiagConstVariableExpectedInitializer(varDecl)
            } else if (!ScopeKindEquals(scopeKind, ScopeKind.TOPLEVEL) && (let None <- varDecl.typeNode)) {
                DiagExpectedOneOfTypeOrInitializer(varDecl, varDecl.identifier.Val())
            } else if (ScopeKindEquals(scopeKind, ScopeKind.TOPLEVEL) &&
                !HasModifier(modifiers, TokenKind.FOREIGN)) {
                if (let None <- varDecl.typeNode) {
                    DiagExpectedInitializerForToplevelVar(varDecl)
                } else if (!diag.ignoreScopeCheck && !HasModifier(modifiers, TokenKind.COMMON)) {
                    DiagExpectedInitializerForToplevelVar(varDecl)
                }
            }
        }
    }
}
