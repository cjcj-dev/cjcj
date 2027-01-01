package cjcj::lex

import cjcj::basic.*
import cjcj::utils.IsLegalUnicode
import cjcj::utils.IsXDigit as isHexDigit
import cjcj::utils.CJC_ASSERT
import std.collection.*
import std.convert.*

func rawDelimiterCount(length: Int64): Option<UInt32> {
    if (length < 0 || length > Int64(UInt32.Max)) { return None }
    return UInt32(length)
}

public let UNICODE_MAX_NUM: Int64 = 8

private func isLegalEscape(value: Int64): Bool {
    return value == Int64(b't') || value == Int64(b'b') || value == Int64(b'r') || value == Int64(b'n') ||
        value == Int64(b'f') || value == Int64(b'v') || value == Int64(b'0') || value == Int64(b'\'') ||
        value == Int64(b'"') || value == Int64(b'\\')
}

private func isQuote(value: Int64): Bool {
    return value == Int64(b'\'') || value == Int64(b'"')
}

extend Lexer {
    internal func ScanTokenStringParts(multiLine: Bool): ArrayList<StringPart> {
        let parts = ArrayList<StringPart>()
        var begin: Int64 = 0
        var beginPos = GetPos(begin)
        stringStarts.add((0, multiLine))
        while (pNext < bytes.size) {
            ReadUTF8Char()
            if (currentChar == Int64(b'\\')) {
                ProcessEscape(0, true, false)
            } else if (currentChar == Int64(b'$') && getNextChar(0) == b'{') {
                let (nextBegin, closed) = ProcessStringInterpolation(begin, beginPos, parts, multiLine)
                begin = nextBegin
                beginPos = GetPos(begin)
                if (!closed) {
                    break
                }
            }
        }
        parts.add(StringPart(StringPartKind.STR, input[begin..bytes.size], beginPos, GetPos(bytes.size)))
        stringStarts.remove(at: stringStarts.size - 1)
        return parts
    }

    private func DiagExpectedRightBracket(pStart: Int64): Unit {
        let builder = diag.DiagnoseRefactor(
            DiagKindRefactor.lex_expected_right_bracket, GetPos(pCurrent), arguments: [ConvertCurrentChar()]
        )
        builder.AddHint(GetPos(pStart + 2))
        builder.AddNote("unicode escape may contain 8 hexadecimal digits at most")
        builder.Emit()
    }

    private func DiagExpectedRightBracketOrHexadecimal(pStart: Int64): Unit {
        let builder = diag.DiagnoseRefactor(
            DiagKindRefactor.lex_expected_right_bracket_or_hexadecimal, GetPos(pCurrent),
            arguments: [ConvertCurrentChar()]
        )
        builder.AddHint(MakeRange(GetPos(pStart), GetPos(pStart + 2)))
        builder.AddNote("unicode escape may only contain hexadecimal digits")
        builder.Emit()
    }

    private func ProcessUnicodeEscape(): Unit {
        var hexNum: Int64 = 0
        var hexVal: UInt32 = 0u32
        let escapeStart = pCurrent - 1
        ReadUTF8Char()
        if (currentChar != Int64(b'{')) {
            if (success) {
                let builder = diag.DiagnoseRefactor(
                    DiagKindRefactor.lex_expected_left_bracket, GetPos(pCurrent), arguments: [ConvertCurrentChar()]
                )
                builder.AddHint(MakeRange(GetPos(pCurrent - 2), GetPos(pCurrent)))
                builder.Emit()
                success = false
            }
            return
        }
        while (true) {
            ReadUTF8Char()
            if (hexNum == UNICODE_MAX_NUM || !isHexDigit(currentChar)) {
                Back()
                break
            }
            hexNum++
            if (currentChar <= Int64(b'9')) {
                hexVal = (hexVal << 4) | UInt32(currentChar - Int64(b'0'))
            } else if (currentChar >= Int64(b'a')) {
                hexVal = (hexVal << 4) | (UInt32(currentChar - Int64(b'a')) + 10u32)
            } else {
                hexVal = (hexVal << 4) | (UInt32(currentChar - Int64(b'A')) + 10u32)
            }
        }
        if (hexNum == 0 && success) {
            DiagExpectedDigit(b'x')
            success = false
        }
        if (hexNum == UNICODE_MAX_NUM && isHexDigit(currentChar) && success) {
            DiagExpectedRightBracket(escapeStart)
            Back()
            success = false
        }
        ReadUTF8Char()
        if (currentChar != Int64(b'}') && success) {
            if (hexNum == UNICODE_MAX_NUM) {
                DiagExpectedRightBracket(escapeStart)
            } else {
                DiagExpectedRightBracketOrHexadecimal(escapeStart)
            }
            Back()
            success = false
        }
        if (!IsLegalUnicode(hexVal) && success) {
            lexDiagnose(
                diag, DiagKindRefactor.lex_illegal_uni_character_literal,
                MakeRange(GetPos(escapeStart), GetPos(pNext)), UInt64(hexVal).toString(radix: 16).toAsciiLower()
            )
        }
    }

    private func DiagUnrecognizedEscape(pStart: Int64, isInString: Bool, isByteLiteral: Bool): Unit {
        var target = if (isInString) { "string" } else { "rune" }
        if (isByteLiteral) {
            target += " byte"
        }
        if (isInString && isByteLiteral) {
            target = "byte array"
        }
        let current = ConvertCurrentChar()
        let escaped = "\\" + current
        let builder = diag.DiagnoseRefactor(
            DiagKindRefactor.lex_unrecognized_escape,
            MakeRange(GetPos(pCurrent - 1), GetPos(pCurrent) + current.size),
            arguments: [escaped, target]
        )
        if (getByte(pStart) == b'"' && getByte(pStart + 1) == b'"') {
            builder.AddHint(MakeRange(GetPos(pStart), GetPos(pStart + 3)), arguments: [target])
        } else {
            builder.AddHint(GetPos(pStart), arguments: [target])
        }
        var note = "found " + if (isByteLiteral) { "11" } else { "12" } + " possible escapes: "
        note += "'\\r', '\\f', '\\v', '\\n', '\\t', '\\b', "
        note += "'\\0', '\\\\', '\\'', '\\\"', '\\u{__}'"
        if (!isByteLiteral) {
            note += ", '\\$'"
        }
        note += " in " + target + " literal"
        builder.AddNote(note)
        builder.Emit()
    }

    private func ProcessEscape(pStart: Int64, isInString: Bool, isByteLiteral: Bool): Unit {
        ReadUTF8Char()
        if (isLegalEscape(currentChar) || (!isByteLiteral && currentChar == Int64(b'$'))) {
            return
        }
        if (currentChar == Int64(b'u')) {
            ProcessUnicodeEscape()
            return
        }
        if (success) {
            DiagUnrecognizedEscape(pStart, isInString, isByteLiteral)
            success = false
        }
        Back()
    }

    private func AddInterpolationHint(builder: DiagnosticBuilder, pStart: Int64, multiLine: Bool): Unit {
        if (interpolations.isEmpty() || stringStarts.isEmpty()) { return }
        let interpolation = interpolations[interpolations.size - 1]
        let (_, enclosingMultiLine) = stringStarts[stringStarts.size - 1]
        if (interpolation < pStart && enclosingMultiLine == multiLine) {
            builder.AddHint(MakeRange(GetPos(interpolation), GetPos(interpolation + 2)))
        }
    }

    private func DiagUnterminatedSingleLineString(pStart: Int64, isMatchEnd: Bool, isJString: Bool): Unit {
        let builder = diag.DiagnoseRefactor(
            DiagKindRefactor.lex_unterminated_single_line_string,
            MakeRange(GetPos(pStart), GetPos(pCurrent) + 1)
        )
        AddInterpolationHint(builder, pStart, false)
        if (!isMatchEnd && !isJString) {
            builder.AddNote("consider using multi-line string if you intended to include '\\n' in string")
        }
        builder.Emit()
    }

    private func DiagUnterminatedMultiLineString(pStart: Int64): Unit {
        let builder = diag.DiagnoseRefactor(
            DiagKindRefactor.lex_unterminated_multi_line_string,
            MakeRange(GetPos(pStart), GetPos(pCurrent))
        )
        AddInterpolationHint(builder, pStart, true)
        builder.Emit()
    }

    private func DiagUnterminatedRawString(pStart: Int64): Unit {
        let builder = diag.DiagnoseRefactor(
            DiagKindRefactor.lex_unterminated_raw_string,
            MakeRange(GetPos(pStart), GetPos(pCurrent))
        )
        AddInterpolationHint(builder, pStart, false)
        builder.Emit()
    }

    internal func DiagUnterminatedInterpolation(): Unit {
        let interpolation = interpolations[interpolations.size - 1]
        let builder = diag.DiagnoseRefactor(
            DiagKindRefactor.lex_unterminated_interpolation,
            MakeRange(GetPos(interpolation), GetPos(pCurrent) + 1)
        )
        builder.AddHint(GetPos(stringStarts[stringStarts.size - 1][0]))
        builder.Emit()
    }

    private func ProcessIllegalToken(needStringParts: Bool, multiLine: Bool, pStart: Int64, isJString!: Bool = false): ScannedToken {
        let isMatchEnd = currentChar == -1
        if (success) {
            if (multiLine) {
                DiagUnterminatedMultiLineString(pStart)
            } else {
                DiagUnterminatedSingleLineString(pStart, isMatchEnd, isJString)
            }
            success = false
        }
        let tokKind = if (multiLine) {
            TokenKind.MULTILINE_STRING
        } else if (isJString) {
            TokenKind.JSTRING_LITERAL
        } else {
            TokenKind.STRING_LITERAL
        }
        let token = ScannedToken(tokKind, input[pStart..pCurrent], pos, GetPos(pCurrent), offset: pStart)
        if (needStringParts) {
            let parts = ArrayList<StringPart>()
            parts.add(StringPart(StringPartKind.STR, token.text, token.begin, token.end))
            stringPartsMap.add(stringPartKey(token.begin), parts)
        }
        return token
    }

    // Plain ASCII is already part of the eventual source slice. Leave escapes,
    // interpolation, line tracking and Unicode diagnostics to the normal reader.
    private func ReadStringBoundary(quoteChar: UInt8): Unit {
        var cursor = pNext
        while (cursor < bytes.size) {
            let ch = bytes[cursor]
            if (ch >= BYTE_X_FLAG || ch == quoteChar || ch == b'\\' || ch == b'$' || ch == b'\r' || ch == b'\n') {
                break
            }
            cursor++
        }
        pNext = cursor
        ReadUTF8Char()
    }

    internal func ScanStringOrJString(pStart: Int64, needStringParts!: Bool = true, isJString!: Bool = false): (ScannedToken, Bool) {
        var res = true
        let stringParts = ArrayList<StringPart>()
        stringStarts.add((pStart, false))
        let stringTokenKind = if (isJString) { TokenKind.JSTRING_LITERAL } else { TokenKind.STRING_LITERAL }
        if (isJString) { ReadUTF8Char() }
        let offset: Int64 = if (isJString) { 2 } else { 1 }
        var begin = pStart + offset
        var beginPos = GetPos(begin)
        let quoteChar = currentChar
        while (true) {
            ReadStringBoundary(UInt8(quoteChar))
            if (currentChar == quoteChar) {
                if (needStringParts) {
                    stringParts.add(StringPart(StringPartKind.STR, input[begin..pCurrent], beginPos, GetPos(pCurrent)))
                }
                break
            } else if (IsCurrentCharLineTerminator() || currentChar == -1) {
                stringStarts.remove(at: stringStarts.size - 1)
                return (ProcessIllegalToken(needStringParts, false, if (isJString) { pStart + 1 } else { pStart }, isJString: isJString), false)
            } else if (currentChar == Int64(b'\\')) {
                ProcessEscape(pStart, true, false)
            } else if (currentChar == Int64(b'$') && getNextChar(0) == b'{' && !isJString) {
                let (nextBegin, closed) = ProcessStringInterpolation(begin, beginPos, stringParts, false)
                begin = nextBegin
                beginPos = GetPos(begin)
                res = closed
                if (!res) {
                    break
                }
            }
        }
        var ret = ScannedToken(stringTokenKind, input[pStart + offset..pCurrent], pos, GetPos(pNext), offset: pStart + offset)
        ret.isSingleQuote = quoteChar == Int64(b'\'')
        if (needStringParts) {
            stringPartsMap.add(stringPartKey(ret.begin), stringParts)
        }
        stringStarts.remove(at: stringStarts.size - 1)
        return (ret, res)
    }

    private func ScanInterpolationString(allowNewLine: Bool): Bool {
        interpolations.add(pCurrent)
        ReadUTF8Char()
        let balanced = ScanInterpolationStringLiteralHoleBalancedText(b'}', allowNewLine)
        interpolations.remove(at: interpolations.size - 1)
        return balanced && currentChar == Int64(b'}')
    }

    private func ScanInterpolationStringLiteralHoleComment(allowNewline: Bool): Bool {
        if (getNextChar(0) == b'/' && !allowNewline) {
            while (true) {
                ReadUTF8Char()
                if (IsCurrentCharLineTerminator() || currentChar == -1) {
                    break
                }
            }
            if (success) {
                DiagUnterminatedInterpolation()
                success = false
            }
            Back()
            return false
        }
        if (getNextChar(0) == b'*' || getNextChar(0) == b'/') {
            return ScanComment(pCurrent, allowNewLine: allowNewline)[1]
        }
        return true
    }

    private func ProcessInterpolationStringLiteralLineBreak(allowNewline: Bool): Bool {
        if (allowNewline && IsCurrentCharLineTerminator()) { return true }
        if (success) {
            let interpolation = interpolations[interpolations.size - 1]
            let builder = diag.DiagnoseRefactor(
                DiagKindRefactor.lex_unterminated_interpolation,
                MakeRange(GetPos(interpolation), GetPos(pCurrent) + 1)
            )
            if (!allowNewline && currentChar != -1) {
                builder.AddHint(GetPos(stringStarts[stringStarts.size - 1][0]))
            }
            builder.Emit()
            success = false
        }
        return false
    }

    private func ScanInterpolationStringLiteralHoleBalancedTextString(allowNewline: Bool): Bool {
        CJC_ASSERT(currentChar == Int64(b'\'') || currentChar == Int64(b'"'))
        if (getNextChar(0) == UInt8(currentChar) && getNextChar(1) == UInt8(currentChar)) {
            return ScanMultiLineString(pCurrent, needStringParts: false, allowNewline: allowNewline)[1]
        }
        return ScanStringOrJString(pCurrent, needStringParts: false)[1]
    }

    private func ScanInterpolationStringLiteralHoleBalancedText(endingChar: UInt8, allowNewline: Bool): Bool {
        while (true) {
            ReadUTF8Char()
            if (currentChar == Int64(b'J') && isQuote(Int64(getNextChar(0)))) {
                if (!ScanStringOrJString(pCurrent, needStringParts: false, isJString: true)[1]) {
                    return false
                }
            } else if (isQuote(currentChar)) {
                if (!ScanInterpolationStringLiteralHoleBalancedTextString(allowNewline)) {
                    return false
                }
            } else if (currentChar == Int64(b'#') &&
                (getNextChar(0) == b'#' || getNextChar(0) == b'"' || getNextChar(0) == b'\'')) {
                if (!ScanMultiLineRawString(pCurrent, allowNewline: allowNewline)[1]) {
                    return false
                }
            } else if (currentChar == Int64(b'{')) {
                if (!ScanInterpolationStringLiteralHoleBalancedText(b'}', allowNewline)) {
                    return false
                }
            } else if (currentChar == Int64(endingChar)) {
                return true
            } else if (currentChar == -1 || IsCurrentCharLineTerminator()) {
                if (!ProcessInterpolationStringLiteralLineBreak(allowNewline)) {
                    return false
                }
            } else if (currentChar == Int64(b'/')) {
                if (!ScanInterpolationStringLiteralHoleComment(allowNewline)) {
                    return false
                }
            }
        }
        return true
    }

    private func ProcessStringInterpolation(
        pStart: Int64,
        beginPos: Position,
        stringParts: ArrayList<StringPart>,
        allowNewLine: Bool
    ): (Int64, Bool) {
        var begin = pStart
        var localBeginPos = beginPos
        let interpolationAtBegin = allowNewLine && GetPos(pCurrent).column == 1
        if (begin != pCurrent || interpolationAtBegin) {
            stringParts.add(StringPart(StringPartKind.STR, input[begin..pCurrent], localBeginPos, GetPos(pCurrent)))
            begin = pCurrent
            localBeginPos = GetPos(begin)
        }
        let closeBrace = ScanInterpolationString(allowNewLine)
        if (closeBrace) {
            stringParts.add(StringPart(StringPartKind.EXPR, input[begin..pCurrent + 1], localBeginPos, GetPos(pCurrent + 1)))
            begin = pCurrent + 1
        }
        return (begin, closeBrace)
    }

    private func ScanMultiLineString(pStart: Int64, needStringParts!: Bool = true,
        allowNewline!: Bool = true): (ScannedToken, Bool) {
        var res = true
        let stringParts = ArrayList<StringPart>()
        stringStarts.add((pCurrent, true))
        let quoteChar = currentChar
        ReadUTF8Char()
        ReadUTF8Char()
        var beginOffset: Int64 = 3
        let terminatorLength = Int64(GetLineTerminatorLength(bytes, pNext))
        if (terminatorLength > 0) {
            // Consume the nested literal for recovery so its closer is not parsed as a new opener.
            if (!allowNewline && success) {
                DiagUnterminatedSingleLineString(pStart, false, false)
                success = false
            }
            beginOffset += terminatorLength
        } else if (success) {
            let builder = diag.DiagnoseRefactor(DiagKindRefactor.lex_multiline_string_start_from_newline, GetPos(pNext))
            builder.AddHint(MakeRange(GetPos(pStart), GetPos(pNext)))
            builder.Emit()
            success = false
        }
        var begin = pStart + beginOffset
        var beginPos = GetPos(begin)
        while (true) {
            ReadStringBoundary(UInt8(quoteChar))
            if (currentChar == Int64(b'\\')) {
                ProcessEscape(pStart, true, false)
            } else if (currentChar == quoteChar && getNextChar(0) == UInt8(quoteChar) && getNextChar(1) == UInt8(quoteChar)) {
                if (needStringParts) {
                    stringParts.add(StringPart(StringPartKind.STR, input[begin..pCurrent], beginPos, GetPos(pCurrent)))
                }
                ReadUTF8Char()
                ReadUTF8Char()
                break
            } else if (currentChar == -1) {
                stringStarts.remove(at: stringStarts.size - 1)
                return (ProcessIllegalToken(needStringParts, true, pStart), false)
            } else if (currentChar == Int64(b'$') && getNextChar(0) == b'{') {
                let (nextBegin, closed) = ProcessStringInterpolation(begin, beginPos, stringParts, true)
                begin = nextBegin
                beginPos = GetPos(begin)
                res = res && closed
            }
        }
        var ret = ScannedToken(TokenKind.MULTILINE_STRING, input[pStart + beginOffset..pCurrent - 2], pos, GetPos(pNext), offset: pStart + beginOffset)
        ret.isSingleQuote = quoteChar == Int64(b'\'')
        if (needStringParts) {
            stringPartsMap.add(stringPartKey(ret.begin), stringParts)
        }
        stringStarts.remove(at: stringStarts.size - 1)
        return (ret, res)
    }

    private func ConsumeNChar(n: UInt32): Unit {
        var count: UInt32 = 0u32
        while (count < n) {
            ReadUTF8Char()
            count++
        }
    }

    private func ScanMultiLineRawString(pStart: Int64, allowNewline!: Bool = true): (ScannedToken, Bool) {
        while (currentChar == Int64(b'#')) {
            ReadUTF8Char()
        }
        // Each opening hash occupies exactly one byte.
        let delimiterNum = match (rawDelimiterCount(pCurrent - pStart)) {
            case Some(count) => count
            case None =>
                if (success) {
                    let builder = diag.DiagnoseRefactor(DiagKindRefactor.parse_diag_error, GetPos(pStart),
                        arguments: ["raw string delimiter exceeds the 32-bit token limit"])
                    builder.diagnostic.diagCategory = DiagCategory.LEX
                    builder.AddMainHintArguments("delimiter too long")
                    builder.Emit()
                    success = false
                }
                return (ScannedToken(TokenKind.MULTILINE_RAW_STRING, "", pos, GetPos(pNext)), false)
        }
        if (currentChar != Int64(b'"') && currentChar != Int64(b'\'')) {
            if (IsQuoteContext()) {
                pCurrent = pStart
                pNext = pStart + 1
                return (ScannedToken(TokenKind.HASH, "#", GetPos(pStart), GetPos(pNext)), false)
            }
            if (success) {
                let builder = diag.DiagnoseRefactor(
                    DiagKindRefactor.lex_expected_quote_in_raw_string, GetPos(pCurrent),
                    arguments: [ConvertCurrentChar()]
                )
                builder.AddHint(MakeRange(GetPos(pStart), GetPos(pCurrent)))
                builder.Emit()
                success = false
            }
            if (currentChar != -1) {
                Back()
            }
            return (ScannedToken(TokenKind.MULTILINE_RAW_STRING, "", pos, GetPos(pNext)), false)
        }
        let quoteChar = currentChar
        while (true) {
            ReadUTF8Char()
            if (currentChar == quoteChar && getNextChar(0) == b'#') {
                var tmp = pNext
                var count = delimiterNum
                while (tmp < bytes.size && bytes[tmp] == b'#' && count > 0u32) {
                    count--
                    tmp++
                }
                if (count == 0u32) {
                    ConsumeNChar(delimiterNum)
                    break
                }
            } else if (currentChar == -1) {
                if (success) {
                    if (IsQuoteContext()) {
                        pCurrent = pStart
                        pNext = pStart + 1
                        return (ScannedToken(TokenKind.HASH, "#", GetPos(pStart), GetPos(pNext)), false)
                    }
                    DiagUnterminatedRawString(pStart)
                    success = false
                }
                return (ScannedToken(TokenKind.MULTILINE_RAW_STRING, "", pos, GetPos(pNext)), false)
            } else if (!allowNewline && IsCurrentCharLineTerminator()) {
                // The enclosing single-line string ends at the newline, whatever literal is nested in its hole.
                if (success) {
                    DiagUnterminatedSingleLineString(pStart, false, false)
                    success = false
                }
                return (ScannedToken(TokenKind.MULTILINE_RAW_STRING, "", pos, GetPos(pNext)), false)
            }
        }
        var tok = ScannedToken(
            TokenKind.MULTILINE_RAW_STRING,
            input[pStart + Int64(delimiterNum) + 1..pCurrent - Int64(delimiterNum)],
            pos,
            GetPos(pNext), offset: pStart + Int64(delimiterNum) + 1
        )
        tok.delimiterNum = delimiterNum
        tok.isSingleQuote = quoteChar == Int64(b'\'')
        return (tok, true)
    }

    private func ScanCharDiagUnterminated(pStart: Int64): Unit {
        if (success) {
            lexDiagnose(diag, DiagKindRefactor.lex_unterminated_char_literal, MakeRange(GetPos(pStart), GetPos(pCurrent) + 1))
            success = false
        }
    }

    private func DiagCharactersOverflow(pStart: Int64): Unit {
        let range = MakeRange(GetPos(pStart), GetPos(pCurrent + 1))
        let builder = diag.DiagnoseRefactor(DiagKindRefactor.lex_characters_overflow, range)
        let innerBegin = pStart + 2
        let inner = if (innerBegin <= pCurrent) { input[innerBegin..pCurrent] } else { "" }
        let help = DiagHelp("if you intended to write a string literal, use '\"'")
        help.AddSubstitution(range, "\"" + inner + "\"")
        builder.AddHelp(help)
        builder.Emit()
    }

    private func ProcessIllegalCharValue(pStart: Int64, contentStart: Int64): ScannedToken {
        if (currentChar == Int64(b'\'')) {
            if (success) {
                lexDiagnose(diag, DiagKindRefactor.lex_expected_character_in_char_literal,
                    MakeRange(GetPos(pStart), GetPos(pCurrent + 1)))
                success = false
            }
        } else {
            ScanCharDiagUnterminated(pStart)
        }
        return ScannedToken(TokenKind.RUNE_LITERAL, input[contentStart..pCurrent], pos, GetPos(pCurrent),
            offset: contentStart)
    }

    private func ProcessIllegalRightQuotation(pStart: Int64, quoteChar: Int64): Unit {
        while (currentChar != quoteChar && !IsCurrentCharLineTerminator() && currentChar != -1) {
            ReadUTF8Char()
        }
        if (currentChar != quoteChar) {
            ScanCharDiagUnterminated(pStart)
        } else if (success) {
            DiagCharactersOverflow(pStart)
            success = false
        }
    }

    private func ScanChar(pStart: Int64, isByteLiteral!: Bool = false): ScannedToken {
        ReadUTF8Char()
        let quoteChar = currentChar
        let contentStart = pStart + 2
        ReadUTF8Char()
        if (currentChar == quoteChar || IsCurrentCharLineTerminator()) {
            return ProcessIllegalCharValue(pStart, contentStart)
        }
        if (currentChar == Int64(b'\\')) {
            ProcessEscape(pStart, false, isByteLiteral)
        }
        ReadUTF8Char()
        if (currentChar != quoteChar) { ProcessIllegalRightQuotation(pStart, quoteChar) }
        var tok = ScannedToken(TokenKind.RUNE_LITERAL, input[contentStart..pCurrent], pos, GetPos(pNext),
            offset: contentStart)
        tok.isSingleQuote = quoteChar == Int64(b'\'')
        return tok
    }

    private func DiagUnrecognizedCharInByte(c: Int64, str: String, pStart: Int64, range: (Position, Position)): Unit {
        CJC_ASSERT(c > Int64(ASCII_BASE))
        let builder = diag.DiagnoseRefactor(
            DiagKindRefactor.lex_unrecognized_char_in_binary_string,
            MakeRange(range[0], range[1]), arguments: [ConvertChar(c), str]
        )
        let hintPos = GetPos(pStart)
        builder.AddHint(MakeRange(hintPos, hintPos + 2), arguments: [str])
        builder.AddNote("character in " + str + " must be ASCII")
        builder.Emit()
    }

    private func ScanByteUInt8(pStart: Int64): ScannedToken {
        let intByteGapLen: Int64 = 3
        var token = ScanChar(pStart, isByteLiteral: true)
        if (let Some(position) <- token.text.indexOf("\\u") &&
            let Some(lCurl) <- token.text.indexOf("{", position) &&
            let Some(rCurl) <- token.text.indexOf("}", position) &&
            rCurl - lCurl > intByteGapLen && success) {
            lexDiagnose(diag, DiagKindRefactor.lex_too_many_digits, GetPos(pStart + intByteGapLen), token.text)
            success = false
        }
        let codepoints = UTF8ToChar32(token.text)
        if (!codepoints.isEmpty() && codepoints[0] > UInt32(ASCII_BASE) && success) {
            DiagUnrecognizedCharInByte(
                Int64(codepoints[0]), "character byte literal", pStart, (GetPos(pStart + 2), GetPos(pCurrent))
            )
            success = false
        }
        if (token.sourceOffset == pStart + 2 && pNext == pStart + token.text.size + 3 && bytes[pNext - 1] == b'\'') {
            token.sourceOffset = pStart
            token.text = input[pStart..pNext]
        } else {
            token.sourceOffset = -1
            token.text = "b'" + token.text + "'"
        }
        token.kind = TokenKind.RUNE_BYTE_LITERAL
        return token
    }

    private func ScanSingleOrMultiLineString(pStart: Int64): ScannedToken {
        success = true
        CJC_ASSERT(currentChar == Int64(b'\'') || currentChar == Int64(b'"'))
        if (getNextChar(0) == UInt8(currentChar) && getNextChar(1) == UInt8(currentChar)) {
            return ScanMultiLineString(pStart)[0]
        }
        return ScanStringOrJString(pStart)[0]
    }

    internal func IsCharOrString(): Bool {
        return (currentChar == Int64(b'b') && getNextChar(0) == b'\'') ||
            (currentChar == Int64(b'r') && (getNextChar(0) == b'\'' || getNextChar(0) == b'"')) ||
            currentChar == Int64(b'#') || currentChar == Int64(b'\'') || currentChar == Int64(b'"')
    }

    internal func ScanCharOrString(pStart: Int64): ScannedToken {
        if (currentChar == Int64(b'b') && getNextChar(0) == b'\'') {
            return ScanByteUInt8(pStart)
        }
        if (currentChar == Int64(b'r') && (getNextChar(0) == b'\'' || getNextChar(0) == b'"')) {
            return ScanChar(pStart)
        }
        if (currentChar == Int64(b'#')) {
            return ScanMultiLineRawString(pStart)[0]
        }
        if (currentChar == Int64(b'\'') || currentChar == Int64(b'"')) {
            return ScanSingleOrMultiLineString(pStart)
        }
        return ScanSymbol(pStart)
    }
}

public func ProcessQuotaMarks(value: String, processSingle!: Bool = false): String {
    var inDollar = false
    var leftCurl: Int64 = 0
    var quoteNum: Int64 = 0
    let out = ArrayList<Byte>()
    let bytes = value.toArray()
    var index: Int64 = 0
    while (index < bytes.size) {
        let ch = bytes[index]
        if (!out.isEmpty() && out[out.size - 1] == b'$' && ch == b'{') {
            inDollar = true
        }
        if (inDollar && ch == b'{') {
            leftCurl++
        }
        if (inDollar && ch == b'}') {
            if (leftCurl > 0) {
                leftCurl--
            }
            if (leftCurl == 0) {
                inDollar = false
            }
        }
        if (inDollar) {
            out.add(ch)
            index++
            continue
        }
        if (ch == b'"' && (out.isEmpty() || out[out.size - 1] != b'\\')) {
            quoteNum++
            if (quoteNum == 3) {
                quoteNum = 0
                appendBytes(out, "\\\"\\\"\\\"")
            }
            index++
            continue
        }
        while (quoteNum > 0) {
            appendBytes(out, if (processSingle) { "\\\"" } else { "\"" })
            quoteNum--
        }
        out.add(ch)
        index++
    }
    while (quoteNum > 0) {
        appendBytes(out, if (processSingle) { "\\\"" } else { "\"" })
        quoteNum--
    }
    return String.fromUtf8(out.toArray())
}

private func appendBytes(out: ArrayList<Byte>, value: String): Unit {
    for (byte in value.toArray()) {
        out.add(byte)
    }
}
