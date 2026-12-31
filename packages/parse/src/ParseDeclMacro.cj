package cjcj::parse

import cjcj::ast.ASTMode
import std.collection.*

extend Parser {
    func ParseMacroDecl(scopeKind: ScopeKind, modifiers: ArrayList<Modifier>, annos: ArrayList<Annotation>): MacroDecl {
        let ret = MacroDecl()
        try (cs = ChainScope(this, ret)) {
            ApplyModifiersAndAnnotations(ret, modifiers, annos)
            let keywordToken = ExpectView(TokenKind.MACRO, "expected 'macro'")
            ret.keywordPos = keywordToken.Begin()
            ret.begin = keywordToken.Begin()
            CheckDeclarationInScope(scopeKind, DefKind.MACRO)
            EnableModifierAttrs(ret, CheckDeclModifiers(modifiers, scopeKind, DefKind.MACRO))
            ret.EnableAttr(Attribute.MACRO_FUNC)
            ret.identifier = ExpectIdentifierWithPos(ret)
            if (IsBuiltinAnnotationName(ret.identifier.Val()) || IsBuiltinMacroDeclName(ret.identifier.Val())) {
                let builtinKind = if (IsBuiltinMacroDeclName(ret.identifier.Val())) { "macro" } else { "annotation" }
                ParseDiagnoseRefactor(
                    DiagKindRefactor.parse_macro_define_conflicted_with_builtin,
                    MakeRange(ret.identifier.Begin(), ret.identifier.End()),
                    ret.identifier.Val(),
                    builtinKind).Emit()
                ret.EnableAttr(Attribute.HAS_BROKEN)
            }
            let body = ParseMacroBody(ret)
            ret.funcBody = body
            ret.end = body.end
            if (!ret.TestAttr(Attribute.PUBLIC) && !ret.TestAttr(Attribute.IS_BROKEN)) {
                DiagExpectPublicBeforeMacroCall(ret)
                ret.EnableAttr(Attribute.IS_BROKEN)
            }
            if (let Some(file) <- currentFile) {
                if (!(file.packageSpec.map({ spec => spec.hasMacro }) ?? false)) {
                    if (ret.identifier.Begin().IsZero()) {
                        ParseDiagnoseRefactor(
                            DiagKindRefactor.parse_expected_macro_decl_define_in_macro_package,
                            MakeRange(ret.begin, lastView.End())).Emit()
                    } else {
                        ParseDiagnoseRefactor(
                            DiagKindRefactor.parse_expected_macro_decl_define_in_macro_package,
                            MakeRange(ret.identifier.Begin(), ret.identifier.End())).Emit()
                    }
                }
            }
        }
        return ret
    }

    private func ParseMacroBody(macroDecl: MacroDecl): FuncBody {
        let body = FuncBody()
        body.begin = PeekView().Begin()
        body.paramLists.add(ParseMacroParameterList(macroDecl))
        if (Skip(TokenKind.COLON)) {
            body.colonPos = lastView.Begin()
            body.retType = ParseType()
            if (let Some(retType) <- body.retType) {
                CheckMacroParamType(macroDecl, retType, true)
                body.end = retType.end
            }
        }
        if (let None <- body.retType) {
            let retPos = if (lastView.Begin() == INVALID_POSITION) { PeekView().Begin() } else { lastView.Begin() }
            body.retType = MakeTokensRefType(retPos)
        }
        if (Seeing(TokenKind.LCURL)) {
            body.body = ParseBlock(ScopeKind.MACRO_BODY)
            if (let Some(block) <- body.body) {
                body.end = block.end
            }
        } else {
            let invalidBlock = Block()
            invalidBlock.begin = lastView.End()
            invalidBlock.end = lastView.End()
            invalidBlock.isBroken = true
            body.body = invalidBlock
            body.end = invalidBlock.end
            DiagMissingBody("macro", if (!macroDecl.identifier.Valid()) { "" } else { " '" + macroDecl.identifier.Val() + "'" },
                PeekView().End())
        }
        return body
    }

    private func ParseMacroParameterList(macroDecl: MacroDecl): FuncParamList {
        let paramList = ParseParameterList(ScopeKind.MACRO_BODY)
        if ((paramList.params.isEmpty() || paramList.params.size > 2) &&
            !paramList.TestAttr(Attribute.IS_BROKEN)) {
            let pos = if (paramList.params.isEmpty()) { paramList.begin } else { paramList.params[0].begin }
            let diagKind = if (paramList.params.isEmpty()) {
                DiagKindRefactor.parse_macro_unexpected_empty_parameter
            } else {
                DiagKindRefactor.parse_macro_expected_right_parameter_nums
            }
            ParseDiagnoseRefactor(diagKind, pos).Emit()
        } else {
            for (param in paramList.params) {
                if (let Some(paramType) <- param.typeNode) {
                    CheckMacroParamType(macroDecl, paramType, false)
                } else {
                    ParseDiagnoseRefactor(DiagKindRefactor.parse_macro_illegal_param_type, lookView).Emit()
                    macroDecl.EnableAttr(Attribute.HAS_BROKEN)
                }
                if (param.isNamedParam) {
                    DiagMacroUnexpectNamedParam(param)
                    macroDecl.EnableAttr(Attribute.HAS_BROKEN)
                }
            }
        }
        return paramList
    }

    private func CheckMacroParamType(macroDecl: MacroDecl, typeNode: Type, isReturnTy: Bool): Unit {
        if (let Some(modal) <- typeNode.modal) {
            if (modal.local != ASTMode.NOT) {
                DiagnoseUnexpectedLocalMode(modal)
                macroDecl.EnableAttr(Attribute.HAS_BROKEN)
                return
            }
        }
        if (IsTokensRefType(typeNode)) {
            return
        }
        if (isReturnTy) {
            DiagExpectMacroParamType(typeNode)
        } else {
            ParseDiagnoseRefactor(DiagKindRefactor.parse_macro_illegal_param_type, typeNode).Emit()
        }
        macroDecl.EnableAttr(Attribute.HAS_BROKEN)
    }

    private func IsTokensRefType(typeNode: Type): Bool {
        if (let Some(refType) <- (typeNode as RefType)) {
            return refType.ref.identifier.Val() == "Tokens"
        }
        return false
    }

    private func MakeTokensRefType(pos: Position): RefType {
        let typeNode = RefType()
        typeNode.begin = pos
        typeNode.end = pos
        typeNode.ref.identifier = SrcIdentifier("Tokens", "Tokens", pos, pos, false)
        return typeNode
    }

    private func IsBuiltinMacroDeclName(identifier: String): Bool {
        return identifier == "sourcePackage" || identifier == "sourceFile" || identifier == "sourceLine"
    }
}
