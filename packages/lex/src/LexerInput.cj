package cjcj::lex

import cjcj::basic.*
import std.collection.*

public let BYTE_X_FLAG: UInt8 = 0x80u8
public let BYTE_2_FLAG: UInt8 = 0xc0u8
public let BYTE_3_FLAG: UInt8 = 0xe0u8
public let BYTE_4_FLAG: UInt8 = 0xf0u8
public let BYTE_5_FLAG: UInt8 = 0xf8u8
public let BYTE_6_FLAG: UInt8 = 0xfcu8
public let LOW_6_BIT_MASK: UInt32 = 0x3fu32
public let LOW_5_BIT_MASK: UInt32 = 0x1fu32
public let LOW_4_BIT_MASK: UInt32 = 0x0fu32
public let LOW_3_BIT_MASK: UInt32 = 0x07u32
public let LOW_2_BIT_MASK: UInt32 = 0x03u32
public let LOW_1_BIT_MASK: UInt32 = 0x01u32
public let UTF8_1_MAX: UInt32 = 0x7fu32
public let UTF8_2_MAX: UInt32 = 0x07ffu32
public let UTF8_3_MAX: UInt32 = 0xffffu32
public let UTF8_4_MAX: UInt32 = 0x10ffffu32
public let UTF8_5_MAX: UInt32 = 0x3ffffffu32
public let UTF8_6_MAX: UInt32 = 0x7fffffffu32
public let LEFT_SHIFT_30: UInt8 = 30u8
public let LEFT_SHIFT_24: UInt8 = 24u8
public let LEFT_SHIFT_18: UInt8 = 18u8
public let LEFT_SHIFT_12: UInt8 = 12u8
public let LEFT_SHIFT_6: UInt8 = 6u8
public let BYTE_4_BASE: UInt32 = 65536u32
public let BYTE_3_BASE: UInt32 = 2048u32
public let BYTE_2_BASE: UInt32 = 128u32
public let BYTE_1_STEP: UInt8 = 1u8
public let BYTE_2_STEP: UInt8 = 2u8
public let BYTE_3_STEP: UInt8 = 3u8
public let BYTE_4_STEP: UInt8 = 4u8
public let BYTE_5_STEP: UInt8 = 5u8
public let BYTE_6_STEP: UInt8 = 6u8
public let ERROR_UTF8: Int64 = -2
public let BYTE_3_INDEX: UInt8 = 2u8
public let BYTE_4_INDEX: UInt8 = 3u8
public let BYTE_5_INDEX: UInt8 = 4u8
public let BYTE_6_INDEX: UInt8 = 5u8

internal func byteString(value: UInt8): String {
    return String.fromUtf8([value])
}

/**
 * Returns the line index that contains `offset`, i.e. the largest `idx` such that
 * every `lineOffsets[1..idx]` is `<= offset` (0 when `lineOffsets[1] > offset`).
 * This is exactly what the former linear scan from index 0 computed, given that
 * `lineOffsets` is non-decreasing (TryRegisterLineOffset only appends strictly
 * larger offsets; Reset restores a saved copy). `hint` is a previous result used as
 * a monotonic cursor (O(1) for in-order queries); any hint value is accepted and
 * a miss falls back to an O(log N) binary search.
 */
func lineIndexForOffset(lineOffsets: ArrayList<Int64>, offset: Int64, hint: Int64): Int64 {
    let size = lineOffsets.size
    // Bounds are compared against `size - 1` / `size - 2` (cannot overflow: size >= 0)
    // instead of computing `hint + 1` first, so any Int64 hint (e.g. Int64.Max) is safe.
    // Inside the branch 0 <= hint <= size - 2, hence `hint + 1` and `hint + 2` are <= size.
    if (hint >= 0 && hint < size - 1 && lineOffsets[hint] <= offset) {
        if (lineOffsets[hint + 1] > offset) {
            return hint
        }
        if (hint >= size - 2 || lineOffsets[hint + 2] > offset) {
            return hint + 1
        }
    }
    // First index in [1, size) whose line offset is > offset; the answer is one before it.
    var lo: Int64 = 1
    var hi: Int64 = size
    while (lo < hi) {
        // 1 <= lo < hi <= size: overflow-safe midpoint (no `lo + hi` intermediate)
        let mid = lo + (hi - lo) / 2
        if (lineOffsets[mid] <= offset) {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    return lo - 1
}

extend Lexer {
    internal func getNextChar(index: Int64): UInt8 {
        return getByte(pNext + index)
    }

    internal func getByte(index: Int64): UInt8 {
        if (index < 0 || index >= bytes.size) {
            return 0u8
        }
        return bytes[index]
    }

    internal func IsCurrentCharLineTerminator(): Bool {
        return GetLineTerminatorLength(bytes, pCurrent) > 0u8
    }

    private func TryRegisterLineOffset(): Unit {
        if (pNext > lineOffsetsFromBase[lineOffsetsFromBase.size - 1]) {
            lineOffsetsFromBase.add(pNext)
        }
    }

    private func CheckIllegalUTF8InStringLiteral(byte: UInt32): Bool {
        if (byte >= UInt32(BYTE_2_FLAG) || byte < UInt32(BYTE_X_FLAG)) {
            if (success) {
                lexDiagnose(
                    diag, DiagKindRefactor.lex_illegal_UTF8_encoding_byte, GetPos(pCurrent),
                    ToBinaryString(UInt8(byte))
                )
                success = false
            }
            return true
        }
        return false
    }

    private func CheckUnicodeSecurity(ch: Int64): Bool {
        let isControlPictures = ch >= 0x2400 && ch <= 0x243f
        let isPrivateUseAreas = (ch >= 0xe000 && ch <= 0xf8ff) || (ch >= 0xf0000 && ch <= 0xffffd) ||
            (ch >= 0x100000 && ch <= 0x10fffd)
        let isSpecials = ch >= 0xfff0 && ch <= 0xfffb
        let isTags = ch >= 0xe0000 && ch <= 0xe007f
        let isBidirectionalNeutralFormatting = ch == 0x061c || ch == 0x200e || ch == 0x200f
        let isBidirectionalGeneralFormatting = (ch >= 0x202a && ch <= 0x202e) || (ch >= 0x2066 && ch <= 0x2069)
        let isInterlinearAnnotationChar = ch == 0xfff9 || ch == 0xfffa || ch == 0xfffb
        let isPrefixedFormatControl = (ch >= 0x0600 && ch <= 0x0605) || ch == 0x06dd || ch == 0x070f ||
            ch == 0x0890 || ch == 0x0891 || ch == 0x110bd || ch == 0x110cd
        let isEgyptianHieroglyphs = ch >= 0x13430 && ch <= 0x13438
        let isBrahmi = ch == 0x1107f || ch == 0x094d || ch == 0x09cd || ch == 0x0a4d || ch == 0x0acd ||
            ch == 0x0b4d || ch == 0x0bcd || ch == 0x0c4d || ch == 0x0ccd || ch == 0x0d3b || ch == 0x0d3c ||
            ch == 0x0d4d || ch == 0x0dca || ch == 0x0e3a || ch == 0x0e4e || ch == 0x0eba || ch == 0x1039 ||
            ch == 0x1714 || ch == 0x1715 || ch == 0x1734 || ch == 0x17d1 || ch == 0x17d2 || ch == 0x1a60 ||
            ch == 0x1a7a || ch == 0x1b44 || ch == 0x1baa || ch == 0x1bab || ch == 0x1bf2 || ch == 0x1bf3 ||
            ch == 0xa806 || ch == 0xa82c || ch == 0xa8c4 || ch == 0xa953 || ch == 0xa9c0 || ch == 0xaaf6 ||
            ch == 0x10a3f || ch == 0x11046 || ch == 0x11070 || ch == 0x110b9 || ch == 0x11133 || ch == 0x111c0 ||
            ch == 0x11235 || ch == 0x112ea || ch == 0x1134d || ch == 0x11442 || ch == 0x114c2 || ch == 0x115bf ||
            ch == 0x1163f || ch == 0x116b6 || ch == 0x1172b || ch == 0x11839 || ch == 0x1193d || ch == 0x1193e ||
            ch == 0x119e0 || ch == 0x11a34 || ch == 0x11a47 || ch == 0x11a99 || ch == 0x11c3f || ch == 0x11d44 ||
            ch == 0x11d45 || ch == 0x11d97
        let isHistoricalViramas = ch == 0x0f84 || ch == 0x103a || ch == 0x193b || ch == 0xabed || ch == 0x11134
        let isMongolianVariation = ch >= 0x180b && ch <= 0x180e
        let isGenericVariation = (ch >= 0xfe00 && ch <= 0xfe0f) || (ch >= 0xe0100 && ch <= 0xe01ef)
        let isTagCharacters = (ch >= 0xe0020 && ch <= 0xe007f) || ch == 0xe0001 || ch == 0x2d7f || ch == 0x1680
        let isIdeographic = (ch >= 0x2ff0 && ch <= 0x2ffb) || ch == 0x303e
        let isMusicalFormatControl = ch >= 0x1d173 && ch <= 0x1d17a
        let isShorthandFormat = ch >= 0x1bca0 && ch <= 0x1bca3
        let isDeprecatedAlternate = ch >= 0x206a && ch <= 0x206f
        let isOther = ch == 0xfffc || ch == 0xfffd
        let isSpecialPurposeCharacters = isBidirectionalNeutralFormatting || isBidirectionalGeneralFormatting ||
            isInterlinearAnnotationChar || isPrefixedFormatControl || isEgyptianHieroglyphs || isBrahmi ||
            isHistoricalViramas || isMongolianVariation || isGenericVariation || isTagCharacters || isIdeographic ||
            isMusicalFormatControl || isShorthandFormat || isDeprecatedAlternate || isOther
        let isSecurity = isControlPictures || isPrivateUseAreas || isSpecials || isTags || isSpecialPurposeCharacters
        return !isSecurity
    }

    private func CheckUnsecureUnicodeValue(ch: Int64): Unit {
        if (!CheckUnicodeSecurity(ch)) {
            let args = ConvertUnicode(ch)
            let builder = diag.DiagnoseRefactor(DiagKindRefactor.lex_unsecure_unicode, GetPos(pCurrent), arguments: [args])
            builder.AddMainHintArguments([args])
            builder.Emit()
            success = false
        }
    }

    private func ReadUTF8CharFromMultiBytes(first: UInt8): Int64 {
        if (first >= BYTE_5_FLAG) {
            if (success) {
                lexDiagnose(diag, DiagKindRefactor.lex_illegal_UTF8_encoding_byte, GetPos(pCurrent), ToBinaryString(first))
                success = false
            }
            pNext += 1
            return ERROR_UTF8
        }
        if (pNext + 1 >= bytes.size) {
            if (success) {
                lexDiagnose(diag, DiagKindRefactor.lex_illegal_UTF8_encoding_byte, GetPos(pNext), ToBinaryString(first))
                success = false
            }
            pNext += 1
            return ERROR_UTF8
        }
        let byte1 = UInt32(first)
        let byte2 = UInt32(getByte(pNext + 1))
        if (CheckIllegalUTF8InStringLiteral(byte2)) {
            pNext += 1
            return ERROR_UTF8
        } else if (first >= BYTE_4_FLAG) {
            if (pNext + 2 >= bytes.size) {
                if (success) {
                    lexDiagnose(diag, DiagKindRefactor.lex_illegal_UTF8_encoding_byte, GetPos(pNext), ToBinaryString(first))
                    success = false
                }
                pNext += 2
                return ERROR_UTF8
            }
            let byte3 = UInt32(getByte(pNext + 2))
            if (CheckIllegalUTF8InStringLiteral(byte3)) {
                pNext += 2
                return ERROR_UTF8
            }
            if (pNext + 3 >= bytes.size) {
                if (success) {
                    lexDiagnose(diag, DiagKindRefactor.lex_illegal_UTF8_encoding_byte, GetPos(pNext), ToBinaryString(first))
                    success = false
                }
                pNext += 3
                return ERROR_UTF8
            }
            let byte4 = UInt32(getByte(pNext + 3))
            if (CheckIllegalUTF8InStringLiteral(byte4)) {
                pNext += 3
                return ERROR_UTF8
            }
            let ch = ((byte1 & LOW_3_BIT_MASK) << 18) | ((byte2 & LOW_6_BIT_MASK) << 12) |
                ((byte3 & LOW_6_BIT_MASK) << 6) | (byte4 & LOW_6_BIT_MASK)
            pNext += 4
            if (ch < BYTE_4_BASE || ch > UTF8_4_MAX) {
                if (success) {
                    lexDiagnose(diag, DiagKindRefactor.lex_illegal_UTF8_encoding_byte, GetPos(pCurrent), ToBinaryString(first))
                    success = false
                }
                return ERROR_UTF8
            }
            CheckUnsecureUnicodeValue(Int64(ch))
            return Int64(ch)
        } else if (first >= BYTE_3_FLAG) {
            if (pNext + 2 >= bytes.size) {
                if (success) {
                    lexDiagnose(diag, DiagKindRefactor.lex_illegal_UTF8_encoding_byte, GetPos(pNext), ToBinaryString(first))
                    success = false
                }
                pNext += 2
                return ERROR_UTF8
            }
            let byte3 = UInt32(getByte(pNext + 2))
            if (CheckIllegalUTF8InStringLiteral(byte3)) {
                pNext += 2
                return ERROR_UTF8
            }
            let ch = ((byte1 & LOW_4_BIT_MASK) << 12) | ((byte2 & LOW_6_BIT_MASK) << 6) |
                (byte3 & LOW_6_BIT_MASK)
            pNext += 3
            if (ch < BYTE_3_BASE || (ch >= 0xd800u32 && ch <= 0xdfffu32)) {
                if (success) {
                    lexDiagnose(diag, DiagKindRefactor.lex_illegal_UTF8_encoding_byte, GetPos(pCurrent), ToBinaryString(first))
                    success = false
                }
                return ERROR_UTF8
            }
            CheckUnsecureUnicodeValue(Int64(ch))
            return Int64(ch)
        } else {
            let ch = ((byte1 & LOW_5_BIT_MASK) << 6) | (byte2 & LOW_6_BIT_MASK)
            pNext += 2
            if (ch < BYTE_2_BASE) {
                if (success) {
                    lexDiagnose(diag, DiagKindRefactor.lex_illegal_UTF8_encoding_byte, GetPos(pCurrent), ToBinaryString(first))
                    success = false
                }
                return ERROR_UTF8
            }
            CheckUnsecureUnicodeValue(Int64(ch))
            return Int64(ch)
        }
    }

    internal func DecodeUTF8At(index: Int64): (Int64, Int64, Bool) {
        if (index < 0 || index >= bytes.size) {
            return (-1, index, false)
        }
        let first = bytes[index]
        if (first < BYTE_X_FLAG) {
            return (Int64(first), index + 1, true)
        }
        if (first < BYTE_2_FLAG) {
            return (Int64(first), index, false)
        }
        if (first >= BYTE_5_FLAG) {
            return (Int64(first), index, false)
        }
        if (index + 1 >= bytes.size) {
            return (Int64(first), index, false)
        }
        let byte1 = UInt32(first)
        let byte2 = UInt32(getByte(index + 1))
        if (byte2 >= UInt32(BYTE_2_FLAG) || byte2 < UInt32(BYTE_X_FLAG)) {
            return (Int64(byte1), index, false)
        }
        if (first >= BYTE_4_FLAG) {
            if (index + 3 >= bytes.size) {
                return (Int64(byte1), index, false)
            }
            let byte3 = UInt32(getByte(index + 2))
            let byte4 = UInt32(getByte(index + 3))
            if (byte3 >= UInt32(BYTE_2_FLAG) || byte3 < UInt32(BYTE_X_FLAG) ||
                byte4 >= UInt32(BYTE_2_FLAG) || byte4 < UInt32(BYTE_X_FLAG)) {
                return (Int64(byte1), index, false)
            }
            let ch = ((byte1 & LOW_3_BIT_MASK) << 18) | ((byte2 & LOW_6_BIT_MASK) << 12) |
                ((byte3 & LOW_6_BIT_MASK) << 6) | (byte4 & LOW_6_BIT_MASK)
            return (Int64(ch), index + 4, ch >= BYTE_4_BASE && ch <= UTF8_4_MAX)
        }
        if (first >= BYTE_3_FLAG) {
            if (index + 2 >= bytes.size) {
                return (Int64(byte1), index, false)
            }
            let byte3 = UInt32(getByte(index + 2))
            if (byte3 >= UInt32(BYTE_2_FLAG) || byte3 < UInt32(BYTE_X_FLAG)) {
                return (Int64(byte1), index, false)
            }
            let ch = ((byte1 & LOW_4_BIT_MASK) << 12) | ((byte2 & LOW_6_BIT_MASK) << 6) |
                (byte3 & LOW_6_BIT_MASK)
            let legalScalar = ch <= 0xd7ffu32 || (ch >= 0xe000u32 && ch <= UTF8_4_MAX)
            return (Int64(ch), index + 3, ch >= BYTE_3_BASE && legalScalar)
        }
        let ch = ((byte1 & LOW_5_BIT_MASK) << 6) | (byte2 & LOW_6_BIT_MASK)
        return (Int64(ch), index + 2, ch >= BYTE_2_BASE)
    }

    internal func ReadUTF8Char(): Unit {
        pCurrent = pNext
        if (pNext >= bytes.size) {
            currentChar = -1
            return
        }
        let first = bytes[pNext]
        if (first < BYTE_2_FLAG) {
            currentChar = Int64(first)
            if (first == b'\r' && getNextChar(1) == b'\n') {
                pNext += 2
                TryRegisterLineOffset()
            } else {
                pNext++
                if (first == b'\n') { TryRegisterLineOffset() }
            }
            if (first >= BYTE_X_FLAG && success) {
                lexDiagnose(diag, DiagKindRefactor.lex_illegal_UTF8_encoding_byte, GetPos(pCurrent), ToBinaryString(first))
                success = false
            }
            return
        }
        currentChar = ReadUTF8CharFromMultiBytes(first)
    }

    internal func Back(): Unit {
        pNext = pCurrent
    }

    internal func IsAdjacent(first: Int64, second: Int64): Bool {
        if (getByte(first) == b'\r' && first + 1 < bytes.size && getByte(first + 1) == b'\n') {
            return second - first == 2
        }
        return second - first == 1
    }

    internal func MoveCurrentToNextByte(): Unit {
        if (pNext < bytes.size) {
            pCurrent = pNext
            currentChar = Int64(bytes[pCurrent])
            pNext++
            return
        }
        pCurrent = pNext
        currentChar = 0
    }

    internal func GetPos(current: Int64): Position {
        var offset = if (current > bytes.size) { bytes.size } else { current }
        if (offset < 0) {
            offset = 0
        }
        var loc = lineOffsetsFromBase.size - 1
        if (offset < lineOffsetsFromBase[lineOffsetsFromBase.size - 1]) {
            loc = lineIndexForOffset(lineOffsetsFromBase, offset, lastLineIdx)
            lastLineIdx = loc
        }
        if (bytes.size > 0 && current == bytes.size && loc != 0) {
            if (bytes[current - 1] == b'\n') {
                loc--
            }
            if (current - 2 >= 0 && bytes[current - 2] == b'\r' && bytes[current - 1] == b'\n') {
                offset--
            }
        }
        let columnBase = if (loc == 0) { posBase.column } else { 1 }
        let displacement = offset - lineOffsetsFromBase[loc]
        if (columnBase > Int64.Max - displacement || posBase.line > Int64.Max - loc) {
            return INVALID_POSITION
        }
        return Position(posBase.fileID, posBase.line + loc, columnBase + displacement)
    }

    internal func ConvertCurrentChar(): String {
        if (IsCurrentCharLineTerminator()) {
            return "new line character"
        }
        return ConvertChar(currentChar)
    }
}
