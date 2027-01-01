package cjcj::lex

import cjcj::basic.*

extend Lexer {
    private func ScanSymbolPlus(): Unit {
        ReadUTF8Char()
        if (currentChar == Int64(b'+')) {
            return
        }
        if (currentChar == Int64(b'&')) {
            ReadUTF8Char()
            if (currentChar == Int64(b'=')) {
                return
            }
        } else if (currentChar == Int64(b'=')) {
            return
        }
        Back()
    }

    private func ScanSymbolHyphen(): Unit {
        ReadUTF8Char()
        if (currentChar == Int64(b'-')) {
            return
        }
        if (currentChar == Int64(b'=')) {
            return
        }
        if (currentChar == Int64(b'&')) {
            ReadUTF8Char()
            if (currentChar == Int64(b'=')) {
                return
            }
        } else if (currentChar == Int64(b'>')) {
            return
        }
        Back()
    }

    private func ScanSymbolAsterisk(): Unit {
        ReadUTF8Char()
        if (currentChar == Int64(b'*')) {
            ReadUTF8Char()
            if (currentChar == Int64(b'&')) {
                ReadUTF8Char()
                if (currentChar == Int64(b'=')) {
                    return
                }
            } else if (currentChar == Int64(b'=')) {
                return
            }
        } else if (currentChar == Int64(b'=')) {
            return
        } else if (currentChar == Int64(b'&')) {
            ReadUTF8Char()
            if (currentChar == Int64(b'=')) {
                return
            }
        }
        Back()
    }

    private func ScanSymbolAmpersand(): Unit {
        ReadUTF8Char()
        if (currentChar == Int64(b'&')) {
            ReadUTF8Char()
            if (currentChar == Int64(b'=')) {
                return
            }
        } else if (currentChar == Int64(b'=')) {
            return
        }
        Back()
    }

    private func ScanSymbolExclamation(): Unit {
        if (getNextChar(0) == b'i' && getNextChar(1) == b'n' &&
            (getNextChar(2) == b' ' || getNextChar(2) == b'\r' || getNextChar(2) == b'\n')) {
            ReadUTF8Char()
            ReadUTF8Char()
            return
        }
        ReadUTF8Char()
        if (currentChar == Int64(b'=')) {
            return
        }
        Back()
    }

    private func ScanSymbolLessThan(): Unit {
        ReadUTF8Char()
        if (currentChar == Int64(b'<')) {
            ReadUTF8Char()
            if (currentChar == Int64(b'=')) {
                return
            }
        } else if (currentChar == Int64(b'=')) {
            return
        } else if (currentChar == Int64(b':')) {
            return
        } else if (currentChar == Int64(b'-')) {
            return
        }
        Back()
    }

    private func ScanSymbolGreaterThan(): Unit {
        if (splitAmbiguousToken) {
            return
        }
        ReadUTF8Char()
        if (currentChar == Int64(b'>')) {
            ReadUTF8Char()
            if (currentChar == Int64(b'=')) {
                return
            }
        } else if (currentChar == Int64(b'=')) {
            return
        }
        Back()
    }

    private func ScanSymbolAt(): Unit {
        ReadUTF8Char()
        if (currentChar == Int64(b'!')) {
            return
        }
        Back()
    }

    private func ScanSymbolEqual(): Unit {
        ReadUTF8Char()
        if (currentChar == Int64(b'=')) {
            return
        }
        if (currentChar == Int64(b'>')) {
            return
        }
        Back()
    }

    private func ScanSymbolPercentSign(): Unit {
        ReadUTF8Char()
        if (currentChar == Int64(b'=')) {
            return
        }
        Back()
    }

    private func ScanSymbolVerticalBar(): Unit {
        ReadUTF8Char()
        if (currentChar == Int64(b'|')) {
            ReadUTF8Char()
            if (currentChar == Int64(b'=')) {
                return
            }
        } else if (currentChar == Int64(b'=')) {
            return
        } else if (currentChar == Int64(b'>')) {
            return
        }
        Back()
    }

    private func ScanSymbolTilde(): Unit {
        ReadUTF8Char()
        if (currentChar != Int64(b'>')) {
            Back()
        }
    }

    private func ScanSymbolCaret(): Unit {
        if (getNextChar(0) == b'=') {
            ReadUTF8Char()
        }
    }

    private func ScanSymbolQuest(): Unit {
        if (splitAmbiguousToken) {
            return
        }
        if (getNextChar(0) == b'?') {
            ReadUTF8Char()
        }
    }

    private func ScanSymbolColon(): Unit {
        ReadUTF8Char()
        if (currentChar != Int64(b':')) {
            Back()
        }
    }

    private func scanSimpleSymbol(): Unit {
        let first = getByte(pCurrent)
        if (first == b'~') {
            ScanSymbolTilde()
        } else if (first == b'+') {
            ScanSymbolPlus()
        } else if (first == b'-') {
            ScanSymbolHyphen()
        } else if (first == b'*') {
            ScanSymbolAsterisk()
        } else if (first == b'&') {
            ScanSymbolAmpersand()
        } else if (first == b'^') {
            ScanSymbolCaret()
        } else if (first == b'!') {
            ScanSymbolExclamation()
        } else if (first == b'<') {
            ScanSymbolLessThan()
        } else if (first == b'>') {
            ScanSymbolGreaterThan()
        } else if (first == b'=') {
            ScanSymbolEqual()
        } else if (first == b'%') {
            ScanSymbolPercentSign()
        } else if (first == b'|') {
            ScanSymbolVerticalBar()
        } else if (first == b'?') {
            ScanSymbolQuest()
        } else if (first == b'@') {
            ScanSymbolAt()
        } else if (first == b':') {
            ScanSymbolColon()
        }
    }

    private func GetSymbolToken(pStart: Int64): ScannedToken {
        let literal = stream.slice(pStart, pNext)
        let kind = LookupKeyword(literal)
        if (kind == TokenKind.IDENTIFIER) {
            if (success) {
                DiagUnknownStartOfToken(GetPos(pStart))
                success = false
            }
            return ScannedToken(TokenKind.ILLEGAL, literal, pos, GetPos(pNext), offset: pStart)
        }
        return ScannedToken(kind, literal, pos, GetPos(pNext), offset: pStart)
    }

    private func DiagUnknownStartOfToken(curPos: Position): Unit {
        let arg = ConvertCurrentChar()
        let builder = diag.DiagnoseRefactor(DiagKindRefactor.lex_unknown_start_of_token, curPos, arguments: [arg])
        builder.AddMainHintArguments([arg])
        builder.Emit()
    }

    private func DiagUnexpectedDollarIdentifier(t: ScannedToken): Unit {
        let foundWildcard = t.kind == TokenKind.WILDCARD
        let foundMsg = (if (foundWildcard) { "symbol '" } else { "keyword '" }) + t.text + "'"
        let builder = diag.DiagnoseRefactor(
            DiagKindRefactor.lex_expected_identifier_after_dollar, MakeRange(t.begin, t.end),
            arguments: [foundMsg]
        )
        if (foundWildcard) {
            builder.diagnostic.mainHint.str = "expected a Unicode XID_Continue after underscore"
            builder.Emit()
            return
        }
        let help = DiagHelp("you could escape keyword as identifier using '`'")
        help.AddSubstitution(MakeRange(t.begin, t.end), "`" + t.text + "`")
        builder.AddHelp(help)
        builder.Emit()
    }

    internal func ScanSymbol(pStart: Int64): ScannedToken {
        if (currentChar != Int64(b'$')) {
            scanSimpleSymbol()
            return GetSymbolToken(pStart)
        }
        ReadUTF8Char()
        let tok = if (isCJXIDStart(currentChar)) {
            let identifier = ScanIdentifierOrKeyword(pStart + 1, GetPos(pStart + 1))
            if (identifier.kind != TokenKind.IDENTIFIER) {
                DiagUnexpectedDollarIdentifier(identifier)
            }
            identifier
        } else if (currentChar == Int64(b'`')) {
            ScanBackquotedIdentifier(pStart + 1)
        } else {
            Back()
            return GetSymbolToken(pStart)
        }
        if (tok.sourceOffset == pStart + 1) {
            return ScannedToken(TokenKind.DOLLAR_IDENTIFIER, input[pStart..tok.sourceOffset + tok.text.size],
                pos, GetPos(pNext), offset: pStart)
        }
        return ScannedToken(TokenKind.DOLLAR_IDENTIFIER, "$" + tok.text, pos, GetPos(pNext))
    }
}
