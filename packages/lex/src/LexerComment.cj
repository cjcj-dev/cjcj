package cjcj::lex

import cjcj::basic.*

extend Lexer {
    private func ScanMultiLineComment(pStart: Int64, allowNewLine: Bool): (ScannedToken, Bool) {
        var level: Int64 = 1
        while (currentChar != -1 && level > 0) {
            ReadUTF8Char()
            if (IsCurrentCharLineTerminator() && success && !allowNewLine) {
                DiagUnterminatedInterpolation()
                success = false
                break
            }
            if (currentChar == Int64(b'*') && getNextChar(0) == b'/') {
                level--
                ReadUTF8Char()
            } else if (currentChar == Int64(b'/') && getNextChar(0) == b'*') {
                level++
                ReadUTF8Char()
            }
        }
        if (level > 0 && success) {
            lexDiagnose(diag, DiagKindRefactor.lex_unterminated_block_comment, MakeRange(GetPos(pStart), GetPos(pCurrent)))
            success = false
        }
        return (ScannedToken(TokenKind.COMMENT, input[pStart..pNext], pos, GetPos(pNext), offset: pStart), level == 0)
    }

    internal func ScanComment(pStart: Int64, allowNewLine!: Bool = true): (ScannedToken, Bool) {
        ReadUTF8Char()
        if (currentChar == Int64(b'*')) {
            return ScanMultiLineComment(pStart, allowNewLine)
        }
        while (currentChar != -1 && !IsCurrentCharLineTerminator()) {
            ReadUTF8Char()
        }
        if (IsCurrentCharLineTerminator()) {
            Back()
        }
        return (ScannedToken(TokenKind.COMMENT, input[pStart..pNext], pos, GetPos(pNext), offset: pStart), true)
    }

    internal func ScanDivOrComment(pStart: Int64): ScannedToken {
        if (getNextChar(0) != b'/' && getNextChar(0) != b'*') {
            if (getNextChar(0) == b'=') {
                ReadUTF8Char()
                return ScannedToken(TokenKind.DIV_ASSIGN, "/=", pos, pos + 2)
            }
            return ScannedToken(TokenKind.DIV, "/", pos, pos + 1)
        }
        return ScanComment(pStart)[0]
    }
}
