package cjcj::lex

import cjcj::basic.*
import cjcj::utils.IsASCIIIdContinue
import cjcj::utils.IsASCIIIdStart
import cjcj::utils.IsCJXIDStart
import cjcj::utils.IsXIDContinue
import cjcj::utils.NFC
import cjcj::utils.CJC_ASSERT

private func isAsciiIdentifierStart(value: Int64): Bool {
    return value >= 0 && value <= 127 && IsASCIIIdStart(UInt32(value))
}

private func isAsciiIdentifierContinue(value: Int64): Bool {
    return value >= 0 && value <= 127 && IsASCIIIdContinue(UInt32(value))
}

internal func isCJXIDStart(value: Int64): Bool {
    return value >= 0 && value <= 0x10ffff && IsCJXIDStart(UInt32(value))
}

private func isXIDContinue(value: Int64): Bool {
    return value >= 0 && value <= 0x10ffff && IsXIDContinue(UInt32(value))
}

extend Lexer {
    private func DiagIllegalUnicode(): Unit {
        let args = ConvertUnicode(currentChar)
        let builder = diag.DiagnoseRefactor(DiagKindRefactor.lex_illegal_unicode, GetPos(pCurrent), arguments: [args])
        builder.AddMainHintArguments([args])
        builder.Emit()
    }

    private func TryConsumeIdentifierUTF8Char(): Bool {
        CJC_ASSERT(pNext != pCurrent)
        pCurrent = pNext
        let decoded = DecodeUTF8At(pNext)
        if (!decoded[2]) {
            currentChar = Int64(bytes[pCurrent])
            pNext = pCurrent + 1
            DiagIllegalUnicode()
            success = false
            return false
        }
        currentChar = decoded[0]
        pNext = decoded[1]
        if (!isXIDContinue(currentChar)) {
            DiagIllegalUnicode()
            success = false
            return false
        }
        return true
    }

    private func ScanIdentifierContinue(pStart: Int64): ScannedToken {
        CJC_ASSERT(pCurrent == pStart)
        var kind = TokenKind.IDENTIFIER
        var nonAscii = bytes[pStart] >= 128
        while (pNext < bytes.size) {
            let nextValue = Int64(getNextChar(0))
            if (isAsciiIdentifierContinue(nextValue)) {
                pCurrent = pNext
                pNext++
                continue
            }
            if (nextValue <= 127) {
                break
            }
            nonAscii = true
            if (!TryConsumeIdentifierUTF8Char()) {
                kind = TokenKind.ILLEGAL
                break
            }
        }
        let original = stream.slice(pStart, pNext)
        let value = if (nonAscii && kind == TokenKind.IDENTIFIER) { NFC(original) } else { original }
        let offset = if (!nonAscii || value == original) { pStart } else { -1 }
        return ScannedToken(kind, value, GetPos(pStart), GetPos(pNext), offset: offset)
    }

    // Both ordinary and dollar-prefixed names have already passed the XID start check.
    internal func ScanIdentifierOrKeyword(pStart: Int64): ScannedToken {
        let checkKeyword = isAsciiIdentifierStart(currentChar)
        var token = ScanIdentifierContinue(pStart)
        if (checkKeyword && token.kind == TokenKind.IDENTIFIER) {
            token.kind = LookupKeyword(token.text)
        }
        return token
    }

    private func ScanBackquotedIdentifierPart(): Option<ScannedToken> {
        ReadUTF8Char()
        if (!isCJXIDStart(currentChar)) { return None }
        var res = ScanIdentifierContinue(pCurrent)
        if (res.text == "_") {
            res.kind = TokenKind.WILDCARD
            lexDiagnose(diag, DiagKindRefactor.lex_expected_letter_after_underscore,
                MakeRange(GetPos(pCurrent), GetPos(pCurrent + 1)))
        }
        MoveCurrentToNextByte()
        return Some(res)
    }

    internal func ScanBackquotedIdentifier(pStart: Int64): ScannedToken {
        var res = ScannedToken(TokenKind.ILLEGAL)
        var isPackageIdent = false
        if (let Some(first) <- ScanBackquotedIdentifierPart()) {
            res = first
            while (currentChar == Int64(b'.') || currentChar == Int64(b'-') || currentChar == Int64(b' ')) {
                isPackageIdent = true
                let pLast = pCurrent
                let prefix = res
                let separator = UInt8(currentChar)
                if (let Some(part) <- ScanBackquotedIdentifierPart()) {
                    res = part
                    if (prefix.sourceOffset >= 0 && res.sourceOffset >= 0) {
                        res.sourceOffset = prefix.sourceOffset
                        res.text = input[res.sourceOffset..pCurrent]
                    } else {
                        res.text = prefix.text + byteString(separator) + res.text
                        res.sourceOffset = -1
                    }
                    continue
                }
                if (IsAdjacent(pLast, pCurrent) && success) {
                    lexDiagnose(diag, DiagKindRefactor.lex_expected_identifier, GetPos(pCurrent), ConvertCurrentChar())
                    success = false
                }
                break
            }
        }

        res.begin = GetPos(pStart)
        res.end = GetPos(pNext)
        if (res.sourceOffset == pStart + 1) {
            res.sourceOffset = pStart
            res.text = input[pStart..pStart + 1 + res.text.size]
        } else {
            res.sourceOffset = -1
            res.text = "`" + res.text
        }
        res.kind = if (isPackageIdent) { TokenKind.PACKAGE_IDENTIFIER } else { TokenKind.IDENTIFIER }

        if (currentChar == Int64(b'`')) {
            if (IsAdjacent(pStart, pCurrent) && success) {
                lexDiagnose(diag, DiagKindRefactor.lex_expected_identifier, GetPos(pCurrent), ConvertCurrentChar())
                success = false
            }
            if (res.sourceOffset == pStart && pStart + res.text.size == pCurrent) {
                res.text = input[pStart..pNext]
            } else {
                res.sourceOffset = -1
                res.text += "`"
            }
        } else {
            Back()
            if (!IsAdjacent(pStart, pCurrent) && success) {
                let builder = diag.DiagnoseRefactor(
                    DiagKindRefactor.lex_expected_back_quote, GetPos(pCurrent), arguments: [ConvertCurrentChar()]
                )
                builder.AddHint(GetPos(pStart))
                builder.Emit()
                success = false
            } else if (success) {
                lexDiagnose(diag, DiagKindRefactor.lex_expected_identifier, GetPos(pCurrent), ConvertCurrentChar())
                success = false
            }
            while (currentChar != Int64(b'`') && currentChar != Int64(b' ') && !IsCurrentCharLineTerminator() &&
                currentChar != -1) {
                ReadUTF8Char()
            }
        }
        return res
    }
}
