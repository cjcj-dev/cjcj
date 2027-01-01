package cjcj::basic

import std.collection.*
@When[os != "JS"]
import std.fs.exists

@When[os == "Windows"]
func basicIsPathSlashByte(byte: UInt8): Bool {
    return byte == b'/' || byte == b'\\'
}

@When[os != "Windows"]
func basicIsPathSlashByte(byte: UInt8): Bool {
    return byte == b'/'
}

@When[os == "Windows"]
func basicPreferredDirSeparator(toUnix: Bool): String {
    return if (toUnix) { "/" } else { "\\" }
}

@When[os != "Windows"]
func basicPreferredDirSeparator(toUnix: Bool): String {
    let _ = toUnix
    return "/"
}

func basicLastDirSplit(str: String): Option<Int64> {
    var idx = str.size - 1
    while (idx >= 0) {
        if (basicIsPathSlashByte(str[idx])) {
            return idx
        }
        idx--
    }
    return None
}

func BasicNormalizePath(input: String, toUnix!: Bool = false): String {
    if (!input.contains("//") && !input.contains("\0") && !input.contains("\\") &&
        (basicPreferredDirSeparator(toUnix) == "/" || !input.contains("/"))) {
        return input
    }
    let result = ArrayList<UInt8>(input.size)
    var previousIsSlash = false
    let slash = basicPreferredDirSeparator(toUnix)[0]
    for (i in 0..input.size) {
        let byte = input[i]
        if (byte == 0u8) {
            break
        }
        let isSlashByte = basicIsPathSlashByte(byte)
        if (previousIsSlash && isSlashByte) {
            continue
        }
        if (isSlashByte) {
            result.add(slash)
            previousIsSlash = true
        } else {
            result.add(byte)
            previousIsSlash = false
        }
    }
    return unsafe { String.fromUtf8Unchecked(result.toArray()) }
}

func BasicGetFileName(filePath: String): String {
    let path = BasicNormalizePath(filePath)
    if (let Some(pos) <- basicLastDirSplit(path)) {
        return path[pos + 1..]
    }
    return path
}

func BasicGetFileExtension(filePath: String): String {
    let dotOpt = filePath.lastIndexOf(".")
    if (let None <- dotOpt) {
        return ""
    }
    let dotPos = dotOpt.getOrThrow()
    if (dotPos == 0) {
        return ""
    }
    if (let Some(dirPos) <- basicLastDirSplit(filePath)) {
        if (dotPos == dirPos + 1 || dirPos > dotPos) {
            return ""
        }
    }
    return filePath[dotPos + 1..]
}

@When[os != "JS"]
func BasicFileExist(path: String): Bool {
    try {
        return exists(path)
    } catch (e: Exception) {
        return false
    }
}

@When[os == "JS"]
func BasicFileExist(path: String): Bool {
    return VfsExists(path)
}

public class Token {
    private var beginPos: Position
    private var endPos: Position
    public var kind: String
    public var value: String

    public init(begin: Position, end: Position, kind!: String = "", value!: String = "") {
        beginPos = begin
        endPos = end
        this.kind = kind
        this.value = value
    }

    public func Begin(): Position {
        return beginPos
    }

    public func End(): Position {
        return endPos
    }
}

public class Source {
    public var fileID: UInt64
    public var path: String
    private var text: String
    public mut prop buffer: String {
        get() { text }
        set(value) {
            text = value
            lineOffsets.clear()
            buildLineOffsets()
        }
    }
    public var fileHash: UInt64
    public let lineOffsets: ArrayList<Int64> = ArrayList<Int64>()
    public var packageName: Option<String>
    public let offsetCommentsMap: HashMap<Int64, Token> = HashMap<Int64, Token>()

    public init(
        fileID: UInt64,
        path: String,
        buffer: String,
        fileHash!: UInt64 = 0,
        packageName!: Option<String> = None
    ) {
        this.fileID = fileID
        this.path = path
        this.text = buffer
        this.fileHash = fileHash
        this.packageName = packageName
        buildLineOffsets()
    }

    private func buildLineOffsets(): Unit {
        lineOffsets.add(0)
        // Both supported terminators (LF and CRLF) end in exactly one LF.
        for (i in 0..text.size) {
            if (text[i] == b'\n') { lineOffsets.add(i + 1) }
        }
    }

    // Exclusive byte end before the terminator, for a zero-based line index.
    internal func lineContentEnd(index: Int64): Int64 {
        if (index == lineOffsets.size - 1) { return text.size }
        let end = lineOffsets[index + 1] - 1
        return if (end > lineOffsets[index] && text[end - 1] == b'\r') { end - 1 } else { end }
    }

    public func PosToOffset(pos: Position): Int64 {
        if (pos.line > lineOffsets.size) {
            return buffer.size
        }
        if (pos.line < 1 || pos.column < 1) {
            return 0
        }
        let index = pos.line - 1
        let lineStart = lineOffsets[index]
        let displacement = pos.column - 1
        // Compare before adding (Int64.Max is a valid request). Out-of-line
        // columns consume the entire terminator, never just the CR of CRLF.
        if (displacement <= lineContentEnd(index) - lineStart) { return lineStart + displacement }
        return if (pos.line < lineOffsets.size) { lineOffsets[pos.line] } else { text.size }
    }

    public func GetEndPos(): Position {
        let line = lineOffsets.size
        return Position(fileID, line, text.size - lineOffsets[line - 1] + 1)
    }
}

public class SourceManager {
    private let filePathToFileIDMap: HashMap<String, UInt64> = HashMap<String, UInt64>()
    private let sources: HashMap<UInt64, Source> = HashMap<UInt64, Source>()

    public static let testPkgSuffix: String = "$test"

    public init() {
        sources.add(0, Source(0, "", ""))
    }

    private func putSource(fileID: UInt64, source: Source): Unit {
        if (sources.contains(fileID)) {
            sources.remove(fileID)
        }
        sources.add(fileID, source)
    }

    private func putPath(path: String, fileID: UInt64): Unit {
        if (filePathToFileIDMap.contains(path)) {
            filePathToFileIDMap.remove(path)
        }
        filePathToFileIDMap.add(path, fileID)
    }

    public func GetSource(id: UInt64): Source {
        return sources.get(id) ?? sources.get(0) ?? Source(0, "", "")
    }

    public func GetSources(): HashMap<UInt64, Source> {
        return sources
    }

    public func GetFileID(path: String): Int64 {
        if (let Some(fileID) <- filePathToFileIDMap.get(path)) {
            return Int64(fileID)
        }
        return -1
    }

    public func TryGetFileID(path: String): Option<UInt64> {
        return filePathToFileIDMap.get(path)
    }

    public func GetNumberOfFiles(): UInt64 {
        return UInt64(sources.size)
    }

    public func HasSource(): Bool {
        return GetNumberOfFiles() != 1
    }

    public func Clear(): Unit {
        sources.clear()
        filePathToFileIDMap.clear()
        sources.add(0, Source(0, "", ""))
    }

    public func GetFileId(
        normalizedPath: String,
        buffer: String,
        fileHash: UInt64,
        packageName: Option<String>,
        isCjmpFile: Bool,
        updateBuffer: Bool
    ): UInt64 {
        if (let Some(existingID) <- filePathToFileIDMap.get(normalizedPath)) {
            let oldBuffer = GetSource(existingID).buffer
            let newBuffer = if (updateBuffer) { oldBuffer + buffer } else { buffer }
            putSource(existingID, Source(existingID, normalizedPath, newBuffer, fileHash: fileHash, packageName: packageName))
            return existingID
        }
        var fileID = UInt64(sources.size)
        if (isCjmpFile) {
            let hash64 = GetHash(normalizedPath)
            fileID = UInt64(UInt32(hash64 >> 32) ^ UInt32(hash64 & 0xffffffffu64))
        }
        // CJMP IDs are sparse and their folded hashes can collide with any existing source.
        while (fileID == 0 || sources.contains(fileID)) {
            fileID = if (fileID == UInt64(UInt32.Max)) { 1u64 } else { fileID + 1 }
        }
        putSource(fileID, Source(fileID, normalizedPath, buffer, fileHash: fileHash, packageName: packageName))
        putPath(normalizedPath, fileID)
        return fileID
    }

    public func AddSource(
        path: String,
        buffer: String,
        packageName!: Option<String> = None,
        isCjmpFile!: Bool = false
    ): UInt64 {
        let normalizedPath = BasicNormalizePath(path)
        let fileHash = GetHash(normalizedPath)
        return GetFileId(normalizedPath, buffer, fileHash, packageName, isCjmpFile, false)
    }

    public func AppendSource(path: String, buffer: String, isCjmpFile!: Bool = false): UInt64 {
        let normalizedPath = BasicNormalizePath(path)
        let fileHash = GetHash(normalizedPath)
        return GetFileId(normalizedPath, buffer, fileHash, None, isCjmpFile, true)
    }

    public func IsInMacroCallSourceFile(pos: Position): Bool {
        if (pos.fileID == 0 || !sources.contains(pos.fileID)) {
            return false
        }
        return BasicGetFileExtension(GetSource(pos.fileID).path) == "macrocall"
    }

    public func IsSourceFileExist(id: UInt64): Bool {
        if (id == 0) { return false }
        let source = sources.get(id) ?? return false
        let path = source.path
        return path.isEmpty() || BasicGetFileExtension(path) == "cj" || BasicFileExist(path)
    }

    public func GetLineEnd(pos: Position): Int64 {
        let source = sources.get(pos.fileID) ?? return 0
        if (pos.line <= 0 || pos.line > source.lineOffsets.size) { return 0 }
        let index = pos.line - 1
        return source.lineContentEnd(index) - source.lineOffsets[index]
    }

    public func GetContentBetween(begin: Position, end: Position, importGenericContent!: String = ""): String {
        if (begin.fileID != end.fileID) { return "" }
        return GetContentBetween(begin.fileID, begin, end, importGenericContent: importGenericContent)
    }

    public func GetContentBetween(
        fileID: UInt64,
        begin: Position,
        end: Position,
        importGenericContent!: String = ""
    ): String {
        if (fileID == 0 || begin <= INVALID_POSITION || end <= INVALID_POSITION || end < begin) {
            return ""
        }
        let sourceWithFileID = GetSource(fileID)
        var sourcePtr = sourceWithFileID
        if (sourceWithFileID.buffer.isEmpty() && !importGenericContent.isEmpty()) {
            sourcePtr = Source(sourceWithFileID.fileID, sourceWithFileID.path, importGenericContent)
        }
        if (sourcePtr.buffer.isEmpty()) {
            return ""
        }
        let startOffset = sourcePtr.PosToOffset(begin)
        let endOffset = sourcePtr.PosToOffset(end)
        if (endOffset <= startOffset) {
            return ""
        }
        return sourcePtr.buffer[startOffset..endOffset]
    }

    public func AddComments(commentsMap: HashMap<UInt64, Array<Token>>): Unit {
        for ((fileID, tokens) in commentsMap) {
            let source = GetSource(fileID)
            for (tok in tokens) {
                let offset = source.PosToOffset(tok.Begin())
                if (source.offsetCommentsMap.contains(offset)) {
                    source.offsetCommentsMap.remove(offset)
                }
                source.offsetCommentsMap.add(offset, tok)
            }
        }
    }
}
