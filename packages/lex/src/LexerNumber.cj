package cjcj::lex

import cjcj::basic.*
import cjcj::utils.IsAlnum as isAlnum
import cjcj::utils.IsDigit as isDigit
import cjcj::utils.IsXDigit as isHexDigit

public let BIN_BASE: Int64 = 2
public let OCT_BASE: Int64 = 8
public let DEC_BASE: Int64 = 10
public let HEX_BASE: Int64 = 16

private func lowerByte(value: UInt8): UInt8 {
    if (value >= b'A' && value <= b'Z') {
        return value + 32u8
    }
    return value
}

extend Lexer {
    private func PrefixName(prefix: UInt8): String {
        return match (prefix) {
            case b'x' => "hexadecimal"
            case b'o' => "octal"
            case b'b' => "binary"
            case _ => "decimal"
        }
    }

    private func DigitRangeText(prefix: UInt8): String {
        return match (prefix) {
            case b'b' => "0~1"
            case b'o' => "0~7"
            case b'x' => "0~9 or a~f"
            case _ => "0~9"
        }
    }

    private func DiagUnexpectedDecimalPoint(reasonPoint: Int64): Unit {
        let baseChar = lowerByte(getByte(reasonPoint))
        let prefix = PrefixName(baseChar)
        let builder = diag.DiagnoseRefactor(
            DiagKindRefactor.lex_unexpected_decimal_point, GetPos(pCurrent), arguments: [prefix]
        )
        let reasonRange = MakeRange(GetPos(reasonPoint - 1), GetPos(reasonPoint) + 1)
        builder.AddHint(reasonRange, arguments: [prefix])
        builder.AddNote("only decimal or hexadecimal number can support fractional part")
        let decimalHelp = DiagHelp("if you expect a decimal fraction, could remove the prefix")
        decimalHelp.AddSubstitution(reasonRange, " ")
        builder.AddHelp(decimalHelp)
        let hexadecimalHelp = DiagHelp("if you expect a hexadecimal fraction, could use hexadecimal prefix")
        hexadecimalHelp.AddSubstitution(reasonRange, "0x")
        builder.AddHelp(hexadecimalHelp)
        builder.Emit()
    }

    internal func DiagExpectedDigit(base: UInt8): Unit {
        let name = PrefixName(base)
        let begin = GetPos(pCurrent)
        let range = MakeRange(begin, begin + Position(0, 0, pNext - pCurrent))
        let builder = diag.DiagnoseRefactor(
            DiagKindRefactor.lex_expected_digit, range,
            arguments: [name, ConvertCurrentChar()]
        )
        builder.AddMainHintArguments([name])
        builder.Emit()
    }

    private func DiagUnexpectedDigit(base: Int64, reasonPoint: Int64): Unit {
        let baseChar = lowerByte(getByte(reasonPoint))
        let name = PrefixName(baseChar)
        let builder = diag.DiagnoseRefactor(
            DiagKindRefactor.lex_unexpected_digit, GetPos(pCurrent),
            arguments: [ConvertCurrentChar(), name]
        )
        var rangePrefix = b'd'
        if (base != DEC_BASE) {
            builder.AddHint(
                MakeRange(GetPos(reasonPoint - 1), GetPos(reasonPoint) + 1),
                arguments: ["of this " + name + " prefix"]
            )
            rangePrefix = baseChar
        } else if (baseChar == b'e' || baseChar == b'p') {
            builder.AddHint(GetPos(reasonPoint), arguments: ["the exponent part base is decimal"])
        } else {
            builder.AddHint(MakeRange(GetPos(reasonPoint), GetPos(pCurrent)), arguments: ["the default base is decimal"])
        }
        builder.AddNote(name + " may only contain digit within " + DigitRangeText(rangePrefix))
        builder.Emit()
    }

    private func DiagUnexpectedExponentPart(exp: UInt8, prefix: UInt8, reasonPoint: Int64): Unit {
        let prefixName = PrefixName(prefix)
        if (prefix != b'd' && prefix != b'x') {
            let reasonRange = MakeRange(GetPos(reasonPoint - 1), GetPos(reasonPoint) + 1)
            let builder = diag.DiagnoseRefactor(
                DiagKindRefactor.lex_unexpected_exponent_part, GetPos(pCurrent),
                arguments: [byteString(UInt8(currentChar)), prefixName]
            )
            builder.AddHint(reasonRange, arguments: ["of this " + prefixName + " prefix"])
            builder.AddNote("only decimal or hexadecimal number can support exponent part")
            builder.Emit()
            return
        }
        if (exp == b'e' && prefix == b'x') {
            let reasonRange = MakeRange(GetPos(reasonPoint - 1), GetPos(reasonPoint) + 1)
            let builder = diag.DiagnoseRefactor(
                DiagKindRefactor.lex_unexpected_exponent_part, GetPos(pCurrent),
                arguments: [byteString(UInt8(currentChar)), prefixName]
            )
            builder.AddHint(reasonRange, arguments: ["of this " + prefixName + " prefix"])
            let help = DiagHelp("could try to modify it to hexadecimal exponent type")
            help.AddSubstitution(GetPos(pCurrent), "p")
            builder.AddHelp(help)
            builder.Emit()
            return
        }
        if (exp == b'p' && prefix == b'd') {
            let reasonRange = MakeRange(GetPos(reasonPoint), GetPos(pCurrent))
            let builder = diag.DiagnoseRefactor(
                DiagKindRefactor.lex_unexpected_exponent_part, GetPos(pCurrent),
                arguments: [byteString(UInt8(currentChar)), prefixName]
            )
            builder.AddHint(reasonRange, arguments: ["the default base is decimal"])
            let help = DiagHelp("could try to modify it to " + prefixName + " exponent type")
            help.AddSubstitution(GetPos(pCurrent), "e")
            builder.AddHelp(help)
            builder.Emit()
        }
    }

    private func DiagExpectedExponentPart(reasonPoint: Int64): Unit {
        let start = reasonPoint - 1
        let reasonRange = MakeRange(GetPos(start), GetPos(pCurrent))
        let builder = diag.DiagnoseRefactor(
            DiagKindRefactor.lex_expected_exponent_part, GetPos(pCurrent), arguments: [input[start..pCurrent]]
        )
        builder.AddHint(reasonRange)
        builder.Emit()
    }

    private func DiagSmallExpectedDigit(hasDigit: Bool, base: UInt8): Unit {
        if (!hasDigit && success) {
            DiagExpectedDigit(base)
            success = false
        }
    }

    private func ProcessDigits(base: Int64, initialDigit: Bool, reasonPoint: Int64, fractional: Bool): (Bool, Bool, Bool) {
        var hasDigit = initialDigit
        let isFloat = fractional && isDigit(currentChar)
        if (isFloat) { tokenKind = TokenKind.FLOAT_LITERAL }
        while (true) {
            if (currentChar > Int64(ASCII_BASE)) {
                if (success) {
                    DiagExpectedDigit(lowerByte(getByte(reasonPoint)))
                    success = false
                }
            } else if (isDigit(currentChar)) {
                hasDigit = true
                if (base <= DEC_BASE && currentChar >= Int64(b'0') + base && success) {
                    DiagUnexpectedDigit(base, reasonPoint)
                    success = false
                }
            } else if (isHexDigit(currentChar)) {
                if (base != HEX_BASE) {
                    if (currentChar == Int64(b'e') || currentChar == Int64(b'E') || currentChar == Int64(b'f')) {
                        break
                    }
                    if (success) {
                        DiagUnexpectedDigit(base, reasonPoint)
                        success = false
                    }
                }
                hasDigit = true
            } else if (tokenKind != TokenKind.FLOAT_LITERAL && hasDigit &&
                (currentChar == Int64(b'i') || currentChar == Int64(b'u'))) {
                ProcessIntegerSuffix()
                return (hasDigit, isFloat, true)
            } else if (currentChar != Int64(b'_')) {
                break
            }
            ReadUTF8Char()
        }
        return (hasDigit, isFloat, false)
    }

    private func GetSuffix(pSuffixStart: Int64): String {
        while (isAlnum(currentChar)) {
            ReadUTF8Char()
        }
        if (pSuffixStart + 1 < pCurrent) {
            return input[pSuffixStart + 1..pCurrent]
        }
        return ""
    }

    private func ProcessIntegerSuffix(): Unit {
        let suffixType = byteString(UInt8(currentChar))
        let pSuffixStart = pCurrent
        let suffix = GetSuffix(pSuffixStart)
        if (!(suffix == "64" || suffix == "32" || suffix == "8" || suffix == "16")) {
            let builder = diag.DiagnoseRefactor(
                DiagKindRefactor.lex_illegal_integer_suffix, MakeRange(GetPos(pSuffixStart), GetPos(pCurrent)),
                arguments: [suffixType + suffix]
            )
            builder.AddNote(
                "integer literal type suffix can only be 'u8', 'u16', 'u32', 'u64', 'i8', 'i16', 'i32', 'i64'"
            )
            builder.Emit()
            success = false
            tokenKind = TokenKind.ILLEGAL
        }
        Back()
    }

    private func ProcessFloatSuffix(prefix: UInt8): Unit {
        tokenKind = TokenKind.FLOAT_LITERAL
        let pSuffixStart = pCurrent
        if (prefix != b'd') {
            lexDiagnose(diag, DiagKindRefactor.lex_illegal_non_decimal_float, GetPos(pSuffixStart))
            success = false
            tokenKind = TokenKind.ILLEGAL
        }
        let suffix = GetSuffix(pSuffixStart)
        if (!(suffix == "64" || suffix == "32" || suffix == "16")) {
            let builder = diag.DiagnoseRefactor(
                DiagKindRefactor.lex_illegal_float_suffix, MakeRange(GetPos(pSuffixStart), GetPos(pCurrent)),
                arguments: ["f" + suffix]
            )
            builder.AddNote("float literal type suffix can only be 'f16', 'f32', 'f64'")
            builder.Emit()
            success = false
            tokenKind = TokenKind.ILLEGAL
        }
    }

    private func ScanNumberIntegerPart(pStart: Int64): (Int64, UInt8, Bool, Int64, Bool) {
        tokenKind = TokenKind.INTEGER_LITERAL
        var base = DEC_BASE
        var prefix = b'd'
        var hasDigit = false
        var reasonPoint = pStart
        let nextChar = getNextChar(0)
        if (currentChar == Int64(b'0')) {
            if (nextChar == b'i' || nextChar == b'u' || nextChar == b'f') {
                let (foundDigit, _, hasSuffix) = ProcessDigits(base, true, reasonPoint, false)
                return (base, prefix, foundDigit, reasonPoint, hasSuffix)
            }
            ReadUTF8Char()
            if (currentChar == Int64(b'x') || currentChar == Int64(b'X')) {
                reasonPoint = pCurrent
                ReadUTF8Char()
                base = HEX_BASE
                prefix = b'x'
            } else if (currentChar == Int64(b'o') || currentChar == Int64(b'O')) {
                reasonPoint = pCurrent
                ReadUTF8Char()
                base = OCT_BASE
                prefix = b'o'
            } else if (currentChar == Int64(b'b') || currentChar == Int64(b'B')) {
                reasonPoint = pCurrent
                ReadUTF8Char()
                base = BIN_BASE
                prefix = b'b'
            } else {
                hasDigit = true
            }
        }
        if (prefix != b'd' && currentChar == Int64(b'_') && success) {
            DiagExpectedDigit(prefix)
            success = false
        }
        let (foundDigit, _, hasSuffix) = ProcessDigits(base, hasDigit, reasonPoint, false)
        return (base, prefix, foundDigit, reasonPoint, hasSuffix)
    }

    private func ScanNumberDecimalPart(base: Int64, prefix: UInt8, reasonPoint: Int64): (Bool, Bool) {
        if ((prefix == b'o' || prefix == b'b') && success) {
            DiagUnexpectedDecimalPoint(reasonPoint)
            success = false
        }
        ReadUTF8Char()
        let (hasDigit, isFloat, _) = ProcessDigits(base, false, reasonPoint, true)
        return (hasDigit, isFloat)
    }

    private func IsIllegalStartDecimalPart(pStart: Int64, pEnd: Int64): Bool {
        if (pStart > pEnd || getByte(pStart) != b'0') {
            return false
        }
        var start = pStart + 1
        while (start <= pEnd && getByte(start) == b'_') {
            start++
        }
        return start <= pEnd && getByte(start) >= b'0' && getByte(start) <= b'9'
    }

    private func ScanNumber(pStart: Int64): ScannedToken {
        let startsWithDot = currentChar == Int64(b'.')
        let (base, prefix, hadIntDigit, reasonPoint, hasSuffix) = if (startsWithDot) {
            (DEC_BASE, b'd', false, pStart, false)
        } else {
            ScanNumberIntegerPart(pStart)
        }
        if (hasSuffix) {
            if (IsIllegalStartDecimalPart(pStart, pCurrent)) {
                lexDiagnose2(diag, DiagKindRefactor.lex_cannot_start_with_digit, GetPos(pStart), "integer", "0")
            }
            Back()
            return ScannedToken(tokenKind, input[pStart..pNext], pos, GetPos(pNext), offset: pStart)
        }
        let dotPos = if (startsWithDot) { -1 } else { pCurrent }
        let hasDot = currentChar == Int64(b'.')
        var hasDigit = hadIntDigit
        var isFloat = false
        if (hasDot) {
            let next = Int64(getNextChar(0))
            let followedByDigit = if (prefix == b'x') { isHexDigit(next) } else { isDigit(next) }
            if (!followedByDigit) {
                DiagSmallExpectedDigit(hasDigit, prefix)
                Back()
                return ScannedToken(tokenKind, input[pStart..pNext], pos, GetPos(pNext), offset: pStart)
            }
            if (IsIllegalStartDecimalPart(pStart, pCurrent)) {
                lexDiagnose2(diag, DiagKindRefactor.lex_cannot_start_with_digit, GetPos(pStart), "float", "0")
            }
            let decimalPart = ScanNumberDecimalPart(base, prefix, reasonPoint)
            hasDigit = decimalPart[0]
            isFloat = decimalPart[1]
        } else if (IsIllegalStartDecimalPart(pStart, pCurrent)) {
            lexDiagnose2(diag, DiagKindRefactor.lex_cannot_start_with_digit, GetPos(pStart), "integer", "0")
        }
        DiagSmallExpectedDigit(hasDigit, prefix)
        isFloat = ProcessNumberExponentPart(prefix, reasonPoint, isFloat)
        ProcessNumberFloatSuffix(prefix, isFloat, hasDot)
        if (!isFloat && hasDot && success && dotPos > 0) {
            if (!hadIntDigit) {
                DiagExpectedDigit(prefix)
                success = false
            } else {
                pNext = dotPos
                pCurrent = dotPos - 1
            }
        }
        return ScannedToken(tokenKind, input[pStart..pNext], pos, GetPos(pNext), offset: pStart)
    }

    private func ProcessNumberExponentPart(prefix: UInt8, reasonPoint: Int64, isFloat: Bool): Bool {
        let exp = lowerByte(UInt8(currentChar & 0xff))
        if (exp == b'e' || exp == b'p') {
            if (success && ((prefix != b'd' && prefix != b'x') || (exp == b'e' && prefix == b'x') ||
                (exp == b'p' && prefix == b'd'))) {
                DiagUnexpectedExponentPart(exp, prefix, reasonPoint)
                success = false
            }
            ScanNumberExponentPart()
            return true
        } else if (success && prefix == b'x' && tokenKind == TokenKind.FLOAT_LITERAL && isFloat) {
            DiagExpectedExponentPart(reasonPoint)
            success = false
        }
        return isFloat
    }

    private func ScanNumberExponentPart(): Unit {
        let expReasonPoint = pCurrent
        ReadUTF8Char()
        tokenKind = TokenKind.FLOAT_LITERAL
        if (currentChar == Int64(b'-')) {
            ReadUTF8Char()
        }
        if (currentChar == Int64(b'_') && success) {
            DiagExpectedDigit(b'd')
            success = false
        }
        let (expHasDigit, _, _) = ProcessDigits(DEC_BASE, false, expReasonPoint, false)
        if (!expHasDigit && success) {
            DiagExpectedDigit(b'd')
            success = false
        }
    }

    private func ProcessNumberFloatSuffix(prefix: UInt8, isFloat: Bool, hasDot: Bool): Unit {
        let nonDigitStart = pCurrent
        let hasSuffix = currentChar == Int64(b'f')
        if (hasSuffix) { ProcessFloatSuffix(prefix) }
        let suffixBegin = pCurrent
        while (isAlnum(currentChar) || currentChar == Int64(b'.') || currentChar == Int64(b'_')) {
            if (currentChar == Int64(b'.') && getNextChar(0) == b'.' && getNextChar(1) != b'.') {
                Back()
                break
            }
            if (pNext >= bytes.size) {
                ReadUTF8Char()
                break
            }
            if (currentChar == Int64(b'.')) {
                let decoded = DecodeUTF8At(pNext)
                if (decoded[2]) {
                    if (isCJXIDStart(decoded[0])) {
                        break
                    }
                    currentChar = decoded[0]
                    pNext = decoded[1]
                    continue
                }
                currentChar = decoded[0]
                break
            }
            ReadUTF8Char()
        }
        if (((!isFloat && hasSuffix) || (pCurrent > suffixBegin && (isFloat || !hasDot))) && success) {
            let errPoint = if (isFloat) { suffixBegin } else { nonDigitStart }
            var args = input[errPoint..pCurrent]
            if (args.isEmpty()) {
                args = "."
            }
            let builder = diag.DiagnoseRefactor(
                DiagKindRefactor.lex_unknown_suffix, MakeRange(GetPos(errPoint), GetPos(pCurrent)),
                arguments: [args]
            )
            builder.AddMainHintArguments([args])
            builder.Emit()
        }
        Back()
    }

    private func ScanDotPrefixSymbol(): ScannedToken {
        if (getNextChar(0) == b'.') {
            ReadUTF8Char()
            if (getNextChar(0) == b'.') {
                ReadUTF8Char()
                return ScannedToken(TokenKind.ELLIPSIS, "...", pos, GetPos(pNext))
            } else if (getNextChar(0) == b'=') {
                ReadUTF8Char()
                return ScannedToken(TokenKind.CLOSEDRANGEOP, "..=", pos, GetPos(pNext))
            }
            return ScannedToken(TokenKind.RANGEOP, "..", pos, GetPos(pNext))
        }
        return ScannedToken(TokenKind.DOT, ".", pos, GetPos(pNext))
    }

    internal func ScanNumberOrDotPrefixSymbol(pStart: Int64): ScannedToken {
        if (currentChar == Int64(b'.') && !isDigit(Int64(getNextChar(0)))) {
            return ScanDotPrefixSymbol()
        }
        return ScanNumber(pStart)
    }
}
