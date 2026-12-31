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
    let value = ArrayList<UInt8>()
    var idx: Int64 = 0
    while (idx < len) {
        let byte = readNativeByte(ptr, cursor)
        if (byte == 0u8) {
            value.add(b'\\')
            value.add(b'0')
        } else {
            value.add(byte)
        }
        idx++
    }
    return String.fromUtf8(value.toArray())
}

@OverflowWrapping
private func readInt32(bytes: ArrayList<UInt8>, cursor: Box<Int64>): Int64 {
    return Int64(Int32(readUInt32(bytes, cursor)))
}

private func readString(bytes: ArrayList<UInt8>, cursor: Box<Int64>, len: Int64): String {
    let value = ArrayList<UInt8>()
    var idx: Int64 = 0
    while (idx < len) {
        let byte = bytes[cursor.value]
        if (byte == 0u8) {
            value.add(b'\\')
            value.add(b'0')
        } else {
            value.add(byte)
        }
        cursor.value++
        idx++
    }
    return String.fromUtf8(value.toArray())
}

public class TokenSerialization {
    public static func GetTokensBytes(tokens: ArrayList<Token>): ArrayList<UInt8> {
        let out = ArrayList<UInt8>()
        if (tokens.isEmpty()) {
            return out
        }
        if (tokens.size > Int64(UInt32.Max)) {
            throw IllegalArgumentException("macro token count exceeds the wire format")
        }
        appendUInt32(out, UInt32(tokens.size))
        for (token in tokens) {
            appendUInt16(out, UInt16(TokenKindIndex(token.kind)))
            if (token.Value().size > Int64(UInt32.Max)) {
                throw IllegalArgumentException("macro token length exceeds the wire format")
            }
            let valueBytes = token.Value().toArray()
            appendUInt32(out, UInt32(valueBytes.size))
            for (byte in valueBytes) {
                out.add(byte)
            }
            let begin = token.Begin()
            var column = begin.column
            let escapes = GetEscapeTokenKinds()
            if (ContainsTokenKind(escapes, token.kind) && column <= Int64(Int32.Max) &&
                column + 1 + token.Value().size == token.End().column) {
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

    public static func GetTokensFromBytes(bytes: ArrayList<UInt8>): ArrayList<Token> {
        let out = ArrayList<Token>()
        if (bytes.isEmpty()) {
            return out
        }
        let cursor = Box<Int64>(0)
        let count = readUInt32(bytes, cursor)
        var idx: UInt32 = 0u32
        while (idx < count) {
            let kind = TokenKindFromIndex(readUInt16(bytes, cursor))
            let strLen = Int64(readUInt32(bytes, cursor))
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
        return out
    }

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
