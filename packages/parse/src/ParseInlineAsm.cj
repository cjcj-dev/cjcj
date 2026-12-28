package cjcj::parse

import std.collection.*
import cjcj::basic.DiagKindRefactor
import cjcj::lex.TokenView
import cjcj::ast.{
    AsmClobberAbiEntry, AsmOperand, AsmOperandKind, AsmOptionEntry,
    ASM_OPT_ATT_SYNTAX, ASM_OPT_NOMEM, ASM_OPT_NORETURN, ASM_OPT_NOSTACK,
    ASM_OPT_PRESERVES_FLAGS, ASM_OPT_PURE, ASM_OPT_READONLY,
    GlobalAsmDecl, InlineAsmExpr
}

extend Parser {
    func SeeingInlineAsmExpr(): Bool {
        if (PeekView().kind != TokenKind.IDENTIFIER || PeekView().Value() != "asm") {
            return false
        }
        // A list of strings is also a normal argument list. Only commit to
        // assembly here if a clause follows the leading templates.
        if (!lexer.Seeing([TokenKind.LPAREN])) { return false }
        var offset = 1
        func nextToken(): TokenView {
            var token = lexer.LookAheadViews(offset + 1)[offset]
            while (token.kind == TokenKind.NL) {
                offset++
                token = lexer.LookAheadViews(offset + 1)[offset]
            }
            offset++
            return token
        }

        var item = nextToken()
        if (!IsAsmStringLiteral(item.kind)) { return false }
        do {
            if (nextToken().kind != TokenKind.COMMA) { return false }
            item = nextToken()
        } while (IsAsmStringLiteral(item.kind))

        if (item.kind == TokenKind.RPAREN || item.kind == TokenKind.END) { return false }
        var after = nextToken().kind
        // An assignment alone can be an argument. Check the operand after '='.
        if (after == TokenKind.ASSIGN && IsIdentifierOrContextualKeyword(item.kind)) {
            item = nextToken()
            after = nextToken().kind
        }
        if (item.kind == TokenKind.IN || item.kind == TokenKind.CONST) { return true }
        if (item.kind == TokenKind.INOUT) { return after == TokenKind.LPAREN }
        if (item.kind != TokenKind.IDENTIFIER) { return false }
        return match (item.Value()) {
            case "sym" => IsIdentifierOrContextualKeyword(after) || SeeingPrimitiveTypeToken(after) ||
                after == TokenKind.THIS || after == TokenKind.SUPER || after == TokenKind.LPAREN || after == TokenKind.AT
            case "out" | "lateout" | "inlateout" | "clobber_abi" | "clobber" | "options" =>
                after == TokenKind.LPAREN
            case _ => false
        }
    }

    func SeeingGlobalAsmDecl(scopeKind: ScopeKind): Bool {
        return ScopeKindEquals(scopeKind, ScopeKind.TOPLEVEL) && Seeing(TokenKind.IDENTIFIER) &&
            PeekView().Value() == "globalAsm" && lexer.Seeing([TokenKind.LPAREN])
    }

    private func DiagInlineAsmSyntax(label: String, pos: Position, reason: String): Unit {
        ParseDiagnoseRefactor(DiagKindRefactor.parse_inline_asm_syntax, pos, arguments: [label, reason]).Emit()
    }

    private func IsAsmStringLiteral(kind: TokenKind): Bool {
        return kind == TokenKind.STRING_LITERAL || kind == TokenKind.MULTILINE_STRING ||
            kind == TokenKind.MULTILINE_RAW_STRING || kind == TokenKind.JSTRING_LITERAL
    }

    private func ParseAsmStringLiteral(label: String): Option<(String, Position)> {
        let pos = PeekView().Begin()
        let expr = ParseLitConst()
        if (let Some(lit) <- (expr as LitConstExpr)) {
            if ((lit.kind == LitConstKind.STRING || lit.kind == LitConstKind.JSTRING) && lit.siExpr.isNone()) {
                return Some((lit.stringValue, pos))
            }
        }
        DiagInlineAsmSyntax(label, pos, "assembly template must be a plain string literal without interpolation")
        return None
    }

    private func ParseAsmOptionBit(name: String): UInt32 {
        return match (name) {
            case "pure" => ASM_OPT_PURE
            case "nomem" => ASM_OPT_NOMEM
            case "readonly" => ASM_OPT_READONLY
            case "preserves_flags" => ASM_OPT_PRESERVES_FLAGS
            case "nostack" => ASM_OPT_NOSTACK
            case "noreturn" => ASM_OPT_NORETURN
            case "att_syntax" => ASM_OPT_ATT_SYNTAX
            case _ => 0u32
        }
    }

    private func ParseAsmOptionsClause(label: String, entries: ArrayList<AsmOptionEntry>): UInt32 {
        var mask: UInt32 = 0u32
        Next() // consume `options`
        SkipBlank(TokenKind.NL)
        if (!Skip(TokenKind.LPAREN)) {
            DiagInlineAsmSyntax(label, PeekView().Begin(), "expected '(' after 'options'")
            return mask
        }
        SkipBlank(TokenKind.NL)
        while (!Seeing(TokenKind.RPAREN) && !Seeing(TokenKind.END)) {
            let optPos = PeekView().Begin()
            if (Seeing(TokenKind.IDENTIFIER) || SeeingContextualKeyword()) {
                let optName = PeekView().Value()
                Next()
                entries.add(AsmOptionEntry(optName, optPos))
                mask |= ParseAsmOptionBit(optName)
            } else {
                DiagInlineAsmSyntax(label, optPos, "expected option identifier inside 'options(...)'")
                Next()
            }
            SkipBlank(TokenKind.NL)
            if (Skip(TokenKind.COMMA)) {
                SkipBlank(TokenKind.NL)
            } else {
                break
            }
        }
        if (!Skip(TokenKind.RPAREN)) {
            DiagInlineAsmSyntax(label, PeekView().Begin(), "expected ')' to close 'options(...)'")
        }
        return mask
    }

    private func ParseAsmClobberAbiClause(label: String, abis: ArrayList<AsmClobberAbiEntry>): Unit {
        Next() // consume `clobber_abi`
        SkipBlank(TokenKind.NL)
        if (!Skip(TokenKind.LPAREN)) {
            DiagInlineAsmSyntax(label, PeekView().Begin(), "expected '(' after 'clobber_abi'")
            return
        }
        SkipBlank(TokenKind.NL)
        if (Seeing(TokenKind.RPAREN)) {
            DiagInlineAsmSyntax(label, PeekView().Begin(), "'clobber_abi(...)' requires at least one ABI string")
        }
        while (!Seeing(TokenKind.RPAREN) && !Seeing(TokenKind.END)) {
            if (IsAsmStringLiteral(PeekView().kind)) {
                if (let Some((abi, pos)) <- ParseAsmStringLiteral(label)) {
                    abis.add(AsmClobberAbiEntry(abi, pos))
                }
            } else {
                DiagInlineAsmSyntax(label, PeekView().Begin(), "expected ABI string literal inside 'clobber_abi(...)'")
                Next()
            }
            SkipBlank(TokenKind.NL)
            if (Skip(TokenKind.COMMA)) {
                SkipBlank(TokenKind.NL)
            } else {
                break
            }
        }
        if (!Skip(TokenKind.RPAREN)) {
            DiagInlineAsmSyntax(label, PeekView().Begin(), "expected ')' to close 'clobber_abi(...)'")
        }
    }

    private func ParseAsmRegisterSpec(label: String, operand: AsmOperand): Bool {
        SkipBlank(TokenKind.NL)
        if (!Skip(TokenKind.LPAREN)) {
            DiagInlineAsmSyntax(label, PeekView().Begin(), "expected '(' for register specification")
            return false
        }
        SkipBlank(TokenKind.NL)
        operand.regPos = PeekView().Begin()
        if (IsAsmStringLiteral(PeekView().kind)) {
            if (let Some((reg, pos)) <- ParseAsmStringLiteral(label)) {
                operand.regSpec = reg
                operand.regIsQuoted = true
                operand.regPos = pos
            }
        } else if (Seeing(TokenKind.IDENTIFIER) || SeeingContextualKeyword()) {
            operand.regSpec = PeekView().Value()
            operand.regIsQuoted = false
            Next()
        } else {
            DiagInlineAsmSyntax(label, PeekView().Begin(), "expected register name or register class inside '(...)'")
            return false
        }
        SkipBlank(TokenKind.NL)
        if (!Skip(TokenKind.RPAREN)) {
            DiagInlineAsmSyntax(label, PeekView().Begin(), "expected ')' after register specification")
            return false
        }
        return true
    }

    private func ParseAsmOperand(label: String): Option<AsmOperand> {
        let op = AsmOperand()
        op.begin = PeekView().Begin()
        // Optional named operand: `ident = ...`
        if (Seeing(TokenKind.IDENTIFIER) || SeeingContextualKeyword()) {
            let next = lexer.LookAheadViewsSkipNL(1)
            if (!next.isEmpty() && next[0].kind == TokenKind.ASSIGN) {
                op.name = PeekView().Value()
                op.namePos = PeekView().Begin()
                Next()
                SkipBlank(TokenKind.NL)
                let _ = Skip(TokenKind.ASSIGN)
                SkipBlank(TokenKind.NL)
            }
        }

        op.kindPos = PeekView().Begin()
        let k = PeekView().kind
        let val = PeekView().Value()
        if (k == TokenKind.IN) {
            op.kind = AsmOperandKind.IN
            Next()
        } else if (k == TokenKind.INOUT) {
            op.kind = AsmOperandKind.INOUT
            Next()
        } else if (k == TokenKind.CONST) {
            op.kind = AsmOperandKind.CONST
            Next()
        } else if (k == TokenKind.IDENTIFIER && val == "out") {
            op.kind = AsmOperandKind.OUT
            Next()
        } else if (k == TokenKind.IDENTIFIER && val == "lateout") {
            op.kind = AsmOperandKind.LATEOUT
            Next()
        } else if (k == TokenKind.IDENTIFIER && val == "inlateout") {
            op.kind = AsmOperandKind.INLATEOUT
            Next()
        } else if (k == TokenKind.IDENTIFIER && val == "sym") {
            op.kind = AsmOperandKind.SYM
            Next()
        } else {
            DiagInlineAsmSyntax(label, PeekView().Begin(),
                "expected asm operand ('in', 'out', 'lateout', 'inout', 'inlateout', 'const', 'sym'), 'options(...)', or 'clobber_abi(...)'")
            return None
        }

        match (op.kind) {
            case AsmOperandKind.IN =>
                let _ = ParseAsmRegisterSpec(label, op)
                SkipBlank(TokenKind.NL)
                op.inExpr = Some(ParseExpr())
            case AsmOperandKind.OUT | AsmOperandKind.LATEOUT =>
                let _ = ParseAsmRegisterSpec(label, op)
                SkipBlank(TokenKind.NL)
                if (Skip(TokenKind.WILDCARD)) {
                    op.isWildcardOut = true
                    op.outExpr = None
                } else {
                    op.outExpr = Some(ParseExpr())
                }
            case AsmOperandKind.INOUT | AsmOperandKind.INLATEOUT =>
                let _ = ParseAsmRegisterSpec(label, op)
                SkipBlank(TokenKind.NL)
                op.inExpr = Some(ParseExpr())
                SkipBlank(TokenKind.NL)
                if (Skip(TokenKind.DOUBLE_ARROW)) {
                    op.isSplitInOut = true
                    SkipBlank(TokenKind.NL)
                    if (Skip(TokenKind.WILDCARD)) {
                        op.isWildcardOut = true
                        op.outExpr = None
                    } else {
                        op.outExpr = Some(ParseExpr())
                    }
                }
            case AsmOperandKind.CONST | AsmOperandKind.SYM =>
                SkipBlank(TokenKind.NL)
                op.inExpr = Some(ParseExpr())
        }
        op.end = lastView.End()
        return Some(op)
    }

    private func SkipToNextAsmItem(): Unit {
        while (!Seeing(TokenKind.COMMA) && !Seeing(TokenKind.RPAREN) && !Seeing(TokenKind.END)) {
            Next()
        }
    }

    func ParseInlineAsmExpr(): Expr {
        let expr = InlineAsmExpr()
        expr.begin = PeekView().Begin()
        Next() // consume `asm`
        expr.leftParenPos = PeekView().Begin()
        if (!Skip(TokenKind.LPAREN)) {
            DiagInlineAsmSyntax("asm", PeekView().Begin(), "expected '(' after 'asm'")
            expr.EnableAttr(Attribute.IS_BROKEN)
            expr.end = lastView.End()
            return expr
        }
        SkipBlank(TokenKind.NL)
        if (Seeing(TokenKind.RPAREN) || Seeing(TokenKind.END)) {
            DiagInlineAsmSyntax("asm", PeekView().Begin(), "'asm' requires at least one assembly template string")
            expr.EnableAttr(Attribute.IS_BROKEN)
            let _ = Skip(TokenKind.RPAREN)
            expr.end = lastView.End()
            return expr
        }

        // 1. Parse one or more leading template string literals.
        var parsedAnyTemplate = false
        while (IsAsmStringLiteral(PeekView().kind)) {
            if (let Some((tpl, pos)) <- ParseAsmStringLiteral("asm")) {
                expr.templates.add(tpl)
                expr.templatePositions.add(pos)
                parsedAnyTemplate = true
            } else {
                expr.EnableAttr(Attribute.IS_BROKEN)
            }
            SkipBlank(TokenKind.NL)
            if (Skip(TokenKind.COMMA)) {
                SkipBlank(TokenKind.NL)
            } else {
                break
            }
        }
        if (!parsedAnyTemplate) {
            DiagInlineAsmSyntax("asm", PeekView().Begin(), "first argument of 'asm' must be a template string literal")
            expr.EnableAttr(Attribute.IS_BROKEN)
        }

        // 2. Parse operands, options(...), and clobber_abi(...).
        while (!Seeing(TokenKind.RPAREN) && !Seeing(TokenKind.END)) {
            let k = PeekView().kind
            let v = PeekView().Value()
            if (k == TokenKind.IDENTIFIER && v == "options") {
                let next = lexer.LookAheadViewsSkipNL(1)
                if (!next.isEmpty() && next[0].kind == TokenKind.LPAREN) {
                    expr.optionsMask |= ParseAsmOptionsClause("asm", expr.optionEntries)
                } else if (let Some(op) <- ParseAsmOperand("asm")) {
                    expr.operands.add(op)
                } else {
                    expr.EnableAttr(Attribute.IS_BROKEN)
                    SkipToNextAsmItem()
                }
            } else if (k == TokenKind.IDENTIFIER && (v == "clobber_abi" || v == "clobber")) {
                let next = lexer.LookAheadViewsSkipNL(1)
                if (!next.isEmpty() && next[0].kind == TokenKind.LPAREN) {
                    ParseAsmClobberAbiClause("asm", expr.clobberAbis)
                } else if (let Some(op) <- ParseAsmOperand("asm")) {
                    expr.operands.add(op)
                } else {
                    expr.EnableAttr(Attribute.IS_BROKEN)
                    SkipToNextAsmItem()
                }
            } else {
                if (let Some(op) <- ParseAsmOperand("asm")) {
                    expr.operands.add(op)
                } else {
                    expr.EnableAttr(Attribute.IS_BROKEN)
                    SkipToNextAsmItem()
                }
            }
            SkipBlank(TokenKind.NL)
            if (Skip(TokenKind.COMMA)) {
                SkipBlank(TokenKind.NL)
            } else {
                break
            }
        }

        expr.rightParenPos = PeekView().Begin()
        if (!Skip(TokenKind.RPAREN)) {
            DiagInlineAsmSyntax("asm", PeekView().Begin(), "expected ')' to close 'asm(...)'")
            expr.EnableAttr(Attribute.IS_BROKEN)
        }
        expr.end = lastView.End()
        return expr
    }

    func ParseGlobalAsmDecl(modifiers: ArrayList<Modifier>, annos: ArrayList<Annotation>): GlobalAsmDecl {
        let decl = GlobalAsmDecl()
        decl.begin = PeekView().Begin()
        if (!modifiers.isEmpty()) {
            DiagInlineAsmSyntax("globalAsm", modifiers[0].begin, "modifiers are not allowed on 'globalAsm'")
            decl.EnableAttr(Attribute.IS_BROKEN)
        }
        for (anno in annos) {
            decl.annotations.add(anno)
        }
        Next() // consume `globalAsm`
        decl.leftParenPos = PeekView().Begin()
        if (!Skip(TokenKind.LPAREN)) {
            DiagInlineAsmSyntax("globalAsm", PeekView().Begin(), "expected '(' after 'globalAsm'")
            decl.EnableAttr(Attribute.IS_BROKEN)
            decl.end = lastView.End()
            return decl
        }
        SkipBlank(TokenKind.NL)
        if (Seeing(TokenKind.RPAREN) || Seeing(TokenKind.END)) {
            DiagInlineAsmSyntax("globalAsm", PeekView().Begin(), "'globalAsm' requires at least one assembly template string")
            decl.EnableAttr(Attribute.IS_BROKEN)
            let _ = Skip(TokenKind.RPAREN)
            decl.end = lastView.End()
            return decl
        }

        var parsedAnyTemplate = false
        while (IsAsmStringLiteral(PeekView().kind)) {
            if (let Some((tpl, pos)) <- ParseAsmStringLiteral("globalAsm")) {
                decl.templates.add(tpl)
                decl.templatePositions.add(pos)
                parsedAnyTemplate = true
            } else {
                decl.EnableAttr(Attribute.IS_BROKEN)
            }
            SkipBlank(TokenKind.NL)
            if (Skip(TokenKind.COMMA)) {
                SkipBlank(TokenKind.NL)
            } else {
                break
            }
        }
        if (!parsedAnyTemplate) {
            DiagInlineAsmSyntax("globalAsm", PeekView().Begin(), "first argument of 'globalAsm' must be a template string literal")
            decl.EnableAttr(Attribute.IS_BROKEN)
        }

        while (!Seeing(TokenKind.RPAREN) && !Seeing(TokenKind.END)) {
            let k = PeekView().kind
            let v = PeekView().Value()
            if (k == TokenKind.IDENTIFIER && v == "options") {
                let next = lexer.LookAheadViewsSkipNL(1)
                if (!next.isEmpty() && next[0].kind == TokenKind.LPAREN) {
                    decl.optionsMask |= ParseAsmOptionsClause("globalAsm", decl.optionEntries)
                } else if (let Some(op) <- ParseAsmOperand("globalAsm")) {
                    decl.operands.add(op)
                } else {
                    decl.EnableAttr(Attribute.IS_BROKEN)
                    SkipToNextAsmItem()
                }
            } else {
                if (let Some(op) <- ParseAsmOperand("globalAsm")) {
                    decl.operands.add(op)
                } else {
                    decl.EnableAttr(Attribute.IS_BROKEN)
                    SkipToNextAsmItem()
                }
            }
            SkipBlank(TokenKind.NL)
            if (Skip(TokenKind.COMMA)) {
                SkipBlank(TokenKind.NL)
            } else {
                break
            }
        }

        decl.rightParenPos = PeekView().Begin()
        if (!Skip(TokenKind.RPAREN)) {
            DiagInlineAsmSyntax("globalAsm", PeekView().Begin(), "expected ')' to close 'globalAsm(...)'")
            decl.EnableAttr(Attribute.IS_BROKEN)
        }
        decl.end = lastView.End()
        return decl
    }
}
