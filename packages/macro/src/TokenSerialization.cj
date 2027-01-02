package cjcj::macro_pkg

import cjcj::basic.Errorln
import cjcj::lex.TokenKindFromIndex
import std.collection.*

private func appendUInt16(out: ArrayList<UInt8>, value: UInt16): Unit {
    out.add(UInt8(UInt64(value) & 0xff))
    out.add(UInt8((UInt64(value) >> 8) & 0xff))
}

private func appendUInt32(out: ArrayList<UInt8>, value: UInt32): Unit {
    out.add(UInt8(UInt64(value) & 0xff))
    out.add(UInt8((UInt64(value) >> 8) & 0xff))
    out.add(UInt8((UInt64(value) >> 16) & 0xff))
    out.add(UInt8((UInt64(value) >> 24) & 0xff))
}

// AST nodes, worker messages and native token streams share this 12-byte wire layout.
@OverflowWrapping
func appendPosition(out: ArrayList<UInt8>, file: UInt64, line: Int64, column: Int64): Unit {
    if (file > UInt64(UInt32.Max) || line < Int64(Int32.Min) || line > Int64(Int32.Max) ||
        column < Int64(Int32.Min) || column > Int64(Int32.Max)) {
        throw IllegalArgumentException("macro position exceeds the wire format")
    }
    appendUInt32(out, UInt32(file))
    appendUInt32(out, UInt32(line))
    appendUInt32(out, UInt32(column))
}

private func readUInt16(bytes: ArrayList<UInt8>, cursor: Box<Int64>): UInt16 {
    let raw = UInt16(bytes[cursor.value]) | (UInt16(bytes[cursor.value + 1]) << 8)
    cursor.value += 2
    return raw
}

private func readUInt32(bytes: ArrayList<UInt8>, cursor: Box<Int64>): UInt32 {
    let b0 = UInt32(bytes[cursor.value])
    let b1 = UInt32(bytes[cursor.value + 1]) << 8
    let b2 = UInt32(bytes[cursor.value + 2]) << 16
    let b3 = UInt32(bytes[cursor.value + 3]) << 24
    cursor.value += 4
    return b0 | b1 | b2 | b3
}

private func readNativeByte(ptr: CPointer<UInt8>, cursor: Box<Int64>): UInt8 {
    let value = unsafe { (ptr + cursor.value).read() }
    cursor.value++
    return value
}

private func readNativeUInt16(ptr: CPointer<UInt8>, cursor: Box<Int64>): UInt16 {
    let b0 = UInt16(readNativeByte(ptr, cursor))
    let b1 = UInt16(readNativeByte(ptr, cursor)) << 8
    return b0 | b1
}

private func readNativeUInt32(ptr: CPointer<UInt8>, cursor: Box<Int64>): UInt32 {
    let b0 = UInt32(readNativeByte(ptr, cursor))
    let b1 = UInt32(readNativeByte(ptr, cursor)) << 8
    let b2 = UInt32(readNativeByte(ptr, cursor)) << 16
    let b3 = UInt32(readNativeByte(ptr, cursor)) << 24
    return b0 | b1 | b2 | b3
}

@OverflowWrapping
private func readNativeInt32(ptr: CPointer<UInt8>, cursor: Box<Int64>): Int64 {
    return Int64(Int32(readNativeUInt32(ptr, cursor)))
}

private func readNativeString(ptr: CPointer<UInt8>, cursor: Box<Int64>, len: Int64): String {
    let start = cursor.value
    cursor.value += len
    let value = Array<UInt8>(len, { i => unsafe { (ptr + start + i).read() } })
    return String.fromUtf8(value)
}

@OverflowWrapping
private func readInt32(bytes: ArrayList<UInt8>, cursor: Box<Int64>): Int64 {
    return Int64(Int32(readUInt32(bytes, cursor)))
}

private func readString(bytes: ArrayList<UInt8>, cursor: Box<Int64>, len: Int64): String {
    let start = cursor.value
    cursor.value += len
    return String.fromUtf8(Array<UInt8>(len, { i => bytes[start + i] }))
}

// The text worker can append a versioned array of end positions. Older readers
// stop after the counted records. Native callbacks keep the compact ABI.
private let TOKEN_ENDS_V1: UInt32 = 0x31444e45u32 // END1, little endian

public class TokenSerialization {
    public static func GetTokensBytes(tokens: ArrayList<Token>): ArrayList<UInt8> {
        if (tokens.isEmpty()) {
            return ArrayList<UInt8>()
        }
        if (tokens.size > Int64(UInt32.Max)) {
            throw IllegalArgumentException("macro token count exceeds the wire format")
        }
        // Reserve the count and fixed fields; spellings and raw delimiters are variable.
        let out = ArrayList<UInt8>(4 + 20 * tokens.size)
        let escapes = GetEscapeTokenKinds()
        appendUInt32(out, UInt32(tokens.size))
        for (token in tokens) {
            appendUInt16(out, UInt16(TokenKindIndex(token.kind)))
            let value = token.Value()
            if (value.size > Int64(UInt32.Max)) {
                throw IllegalArgumentException("macro token length exceeds the wire format")
            }
            appendUInt32(out, UInt32(value.size))
            for (i in 0..value.size) {
                out.add(value[i])
            }
            let begin = token.Begin()
            var column = begin.column
            if (ContainsTokenKind(escapes, token.kind) && column <= Int64(Int32.Max) &&
                column + 1 + value.size == token.End().column) {
                column++
            }
            appendPosition(out, begin.fileID, begin.line, column)
            appendUInt16(out, if (token.isSingleQuote) { 1u16 } else { 0u16 })
            if (token.kind == TokenKind.MULTILINE_RAW_STRING) {
                if (token.delimiterNum > UInt32(UInt16.Max)) {
                    throw IllegalArgumentException("macro delimiter count exceeds the wire format")
                }
                appendUInt16(out, UInt16(token.delimiterNum))
            }
        }
        return out
    }

    static func GetMessageTokenBytes(tokens: ArrayList<Token>): ArrayList<UInt8> {
        let bytes = GetTokensBytes(tokens)
        if (tokens.isEmpty()) { return bytes }
        appendUInt32(bytes, TOKEN_ENDS_V1)
        for (token in tokens) {
            let end = token.End()
            appendPosition(bytes, end.fileID, end.line, end.column)
        }
        return bytes
    }

    public static func GetTokensFromBytes(bytes: ArrayList<UInt8>): ArrayList<Token> {
        let out = ArrayList<Token>()
        if (bytes.isEmpty()) {
            return out
        }
        let cursor = Box<Int64>(0)
        if (bytes.size < 4) { throw IllegalArgumentException("truncated macro token count") }
        let count = readUInt32(bytes, cursor)
        var idx: UInt32 = 0u32
        while (idx < count) {
            // Each record needs a kind, length, position and quote flag, even for empty text.
            if (bytes.size - cursor.value < 20) {
                throw IllegalArgumentException("truncated macro token record")
            }
            let kind = TokenKindFromIndex(readUInt16(bytes, cursor))
            let strLen = Int64(readUInt32(bytes, cursor))
            let trailer = if (kind == TokenKind.MULTILINE_RAW_STRING) { 16 } else { 14 }
            if (strLen > bytes.size - cursor.value - trailer) {
                throw IllegalArgumentException("truncated macro token payload")
            }
            let value = readString(bytes, cursor, strLen)
            let fileID = UInt64(readUInt32(bytes, cursor))
            let line = readInt32(bytes, cursor)
            let column = readInt32(bytes, cursor)
            let begin = Position(fileID, line, column)
            let isSingle = readUInt16(bytes, cursor)
            var delimiterNum: UInt32 = 1u32
            if (kind == TokenKind.MULTILINE_RAW_STRING) {
                delimiterNum = UInt32(readUInt16(bytes, cursor))
            }
            let end = if (begin == INVALID_POSITION) {
                INVALID_POSITION
            } else {
                begin + GetTokenLenth(value.size, kind, delimiterNum)
            }
            var token = Token(kind, value, begin, end)
            token.delimiterNum = delimiterNum
            token.isSingleQuote = isSingle == 1u16
            out.add(token)
            idx++
        }
        if (cursor.value != bytes.size) {
            if (bytes.size - cursor.value != 4 + 12 * out.size || readUInt32(bytes, cursor) != TOKEN_ENDS_V1) {
                throw IllegalArgumentException("invalid macro token end positions")
            }
            for (i in 0..out.size) {
                let end = Position(UInt64(readUInt32(bytes, cursor)), readInt32(bytes, cursor), readInt32(bytes, cursor))
                var token = out[i]
                token.SetValuePos(token.Value(), token.Begin(), end)
                out[i] = token
            }
        }
        return out
    }

    // The native ABI supplies only a pointer. Its caller must provide complete counted records.
    public static func GetTokensFromNativeBuffer(ptr: CPointer<UInt8>): ArrayList<Token> {
        let out = ArrayList<Token>()
        if (ptr.isNull()) {
            return out
        }
        let cursor = Box<Int64>(0)
        let count = readNativeUInt32(ptr, cursor)
        var idx: UInt32 = 0u32
        while (idx < count) {
            let kind = TokenKindFromIndex(readNativeUInt16(ptr, cursor))
            let strLen = Int64(readNativeUInt32(ptr, cursor))
            let value = readNativeString(ptr, cursor, strLen)
            let fileID = UInt64(readNativeUInt32(ptr, cursor))
            let line = readNativeInt32(ptr, cursor)
            let column = readNativeInt32(ptr, cursor)
            let isSingleQuote = readNativeUInt16(ptr, cursor) == 1u16
            var delimiterNum: UInt32 = 1u32
            if (kind == TokenKind.MULTILINE_RAW_STRING) {
                delimiterNum = UInt32(readNativeUInt16(ptr, cursor))
            }
            let begin = Position(fileID, line, column)
            let end = if (begin == INVALID_POSITION) {
                INVALID_POSITION
            } else {
                begin + GetTokenLenth(value.size, kind, delimiterNum)
            }
            var token = Token(kind, value, begin, end)
            token.delimiterNum = delimiterNum
            token.isSingleQuote = isSingleQuote
            out.add(token)
            idx++
        }
        return out
    }

    public static func GetTokensBytesWithHead(tokens: ArrayList<Token>, useCrtAllocator!: Bool = true): CPointer<UInt8> {
        if (tokens.isEmpty()) {
            return CPointer<UInt8>()
        }
        let tokensBytes = GetTokensBytes(tokens)
        let bufferSize = tokensBytes.size + 4
        if (bufferSize == 0 || bufferSize > 4294967295) {
            Errorln("Memory Allocated Size is Not Valid.")
            return CPointer<UInt8>()
        }
        let rawPtr = if (useCrtAllocator) {
            AllocCrtBytes(bufferSize)
        } else {
            unsafe { LibC.malloc<UInt8>(count: bufferSize) }
        }
        if (rawPtr.isNull()) {
            Errorln("Memory Allocation Failed.")
            return rawPtr
        }
        let head = UInt32(bufferSize)
        unsafe {
            (rawPtr + 0).write(UInt8(UInt64(head) & 0xff))
            (rawPtr + 1).write(UInt8((UInt64(head) >> 8) & 0xff))
            (rawPtr + 2).write(UInt8((UInt64(head) >> 16) & 0xff))
            (rawPtr + 3).write(UInt8((UInt64(head) >> 24) & 0xff))
            var idx: Int64 = 0
            while (idx < tokensBytes.size) {
                (rawPtr + 4 + idx).write(tokensBytes[idx])
                idx++
            }
        }
        return rawPtr
    }
}
