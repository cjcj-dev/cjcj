// In-memory file system for compiler builds without a host file system.
// The wasm32-js standard library ships no std.fs; browser builds import these
// Vfs* types/functions under std.fs aliases via @When[os == "JS"], and the
// embedder populates files through VfsWriteFile before compiling.
package cjcj::basic

import std.collection.*
import std.sort.sort
import std.sync.*

public class VfsException <: Exception {
    public init(message: String) { super(message) }
    protected override func getClassName(): String { "FSException" }
}

private let vfsLock = Mutex()
private let vfsFiles = HashMap<String, Array<UInt8>>()
private let vfsDirs = HashSet<String>(["/"])
private var vfsTempCounter: Int64 = 0
private var vfsCwd: String = "/work"

public func VfsSetCwd(path: String): Unit {
    let p = VfsNormalize(path)
    synchronized(vfsLock) {
        vfsEnsureDir(p)
        vfsCwd = p
    }
}

public func VfsCwd(): String {
    synchronized(vfsLock) { vfsCwd }
}

public func VfsNormalize(path: String): String {
    let raw = if (path.startsWith("/")) { path } else { synchronized(vfsLock) { vfsCwd } + "/" + path }
    let parts = ArrayList<String>()
    for (seg in raw.split("/")) {
        if (seg.isEmpty() || seg == ".") { continue }
        if (seg == "..") {
            if (!parts.isEmpty()) { parts.remove(at: parts.size - 1) }
            continue
        }
        parts.add(seg)
    }
    if (parts.isEmpty()) { return "/" }
    let sb = StringBuilder()
    for (p in parts) {
        sb.append("/")
        sb.append(p)
    }
    return sb.toString()
}

private func vfsParentOf(p: String): String {
    if (p == "/") { return "/" }
    match (p.lastIndexOf("/")) {
        case Some(0) => "/"
        case Some(i) => p[0..i]
        case None => "/"
    }
}

private func vfsBaseName(p: String): String {
    match (p.lastIndexOf("/")) {
        case Some(i) => p[i + 1..]
        case None => p
    }
}

// Called under vfsLock. Check the entire missing suffix before creating any directories.
private func vfsEnsureDir(p: String): Unit {
    if (vfsDirs.contains(p)) { return }
    let missing = ArrayList<String>()
    var cur = p
    while (!vfsDirs.contains(cur)) {
        if (vfsFiles.contains(cur)) { throw VfsException("Not a directory: " + cur) }
        missing.add(cur)
        cur = vfsParentOf(cur)
    }
    for (dir in missing) { vfsDirs.add(dir) }
}

public func VfsWriteFile(path: String, bytes: Array<UInt8>): Unit {
    let p = VfsNormalize(path)
    synchronized(vfsLock) {
        if (vfsDirs.contains(p)) { throw VfsException("Is a directory: " + p) }
        vfsEnsureDir(vfsParentOf(p))
        vfsFiles[p] = bytes.clone()
    }
}

public func VfsReadFile(path: String): Option<Array<UInt8>> {
    let p = VfsNormalize(path)
    synchronized(vfsLock) { vfsFiles.get(p) }
}

public func VfsIsFile(path: String): Bool {
    let p = VfsNormalize(path)
    synchronized(vfsLock) { vfsFiles.contains(p) }
}

public func VfsIsDir(path: String): Bool {
    let p = VfsNormalize(path)
    synchronized(vfsLock) { vfsDirs.contains(p) }
}

public func VfsMakeDir(path: String): Unit {
    let p = VfsNormalize(path)
    synchronized(vfsLock) {
        if (vfsFiles.contains(p)) { throw VfsException("File exists: " + p) }
        vfsEnsureDir(p)
    }
}

public func VfsRemovePath(path: String): Bool {
    let p = VfsNormalize(path)
    synchronized(vfsLock) {
        if (vfsFiles.remove(p).isSome()) { return true }
        if (!vfsDirs.contains(p) || p == "/") { return false }
        let prefix = p + "/"
        let doomedFiles = ArrayList<String>()
        for ((k, _) in vfsFiles where k.startsWith(prefix)) { doomedFiles.add(k) }
        for (k in doomedFiles) { vfsFiles.remove(k) }
        let doomedDirs = ArrayList<String>()
        for (k in vfsDirs where k == p || k.startsWith(prefix)) { doomedDirs.add(k) }
        for (k in doomedDirs) { vfsDirs.remove(k) }
        return true
    }
}

public func VfsList(prefix: String): Array<String> {
    let p = VfsNormalize(prefix)
    let lead = if (p == "/") { "/" } else { p + "/" }
    let out = ArrayList<String>()
    synchronized(vfsLock) {
        for ((k, _) in vfsFiles where k == p || k.startsWith(lead)) { out.add(k) }
    }
    let arr = out.toArray()
    sort(arr, stable: true)
    return arr
}

public func VfsClear(): Unit {
    synchronized(vfsLock) {
        vfsFiles.clear()
        vfsDirs.clear()
        vfsDirs.add("/")
        vfsEnsureDir(vfsCwd)
    }
}

private func vfsChildren(dir: String): ArrayList<(String, Bool)> {
    let p = VfsNormalize(dir)
    let lead = if (p == "/") { "/" } else { p + "/" }
    let out = ArrayList<(String, Bool)>()
    synchronized(vfsLock) {
        if (!vfsDirs.contains(p)) { throw VfsException("No such directory: " + p) }
        for (d in vfsDirs where d != p && d.startsWith(lead) && !d[lead.size..].contains("/")) {
            out.add((d[lead.size..], true))
        }
        for ((f, _) in vfsFiles where f.startsWith(lead) && !f[lead.size..].contains("/")) {
            out.add((f[lead.size..], false))
        }
    }
    return out
}

// ---- std.fs-shaped surface -------------------------------------------------

public struct VfsPath <: ToString {
    public let rawPath: String
    public init(rawPath: String) { this.rawPath = rawPath }
    public func toString(): String { rawPath }
    public func isAbsolute(): Bool { rawPath.startsWith("/") }
    public prop fileName: String { get() { vfsBaseName(rawPath) } }
    public prop parent: VfsPath { get() { VfsPath(vfsParentOf(VfsNormalize(rawPath))) } }
    public func join(other: String): VfsPath { VfsPath(rawPath + "/" + other) }
}

public enum VfsOpenMode {
    | Read
    | Write
    | Append
    | ReadWrite
}

public func VfsExists(path: String): Bool {
    let p = VfsNormalize(path)
    synchronized(vfsLock) { vfsFiles.contains(p) || vfsDirs.contains(p) }
}

public func VfsExists(path: VfsPath): Bool { VfsExists(path.rawPath) }

public func VfsRemove(path: String, recursive!: Bool = false): Unit {
    let p = VfsNormalize(path)
    if (!VfsExists(p)) { throw VfsException("No such file or directory: " + p) }
    if (VfsIsDir(p) && !recursive && !vfsChildren(p).isEmpty()) {
        throw VfsException("Directory not empty: " + p)
    }
    VfsRemovePath(p)
}

public func VfsRemove(path: VfsPath, recursive!: Bool = false): Unit { VfsRemove(path.rawPath, recursive: recursive) }

public func VfsRemoveIfExists(path: String, recursive!: Bool = false): Bool {
    if (!VfsExists(path)) { return false }
    VfsRemove(path, recursive: recursive)
    return true
}

public func VfsCanonicalize(path: String): VfsPath {
    let p = VfsNormalize(path)
    if (!VfsExists(p)) { throw VfsException("No such file or directory: " + p) }
    return VfsPath(p)
}

public func VfsCanonicalize(path: VfsPath): VfsPath { VfsCanonicalize(path.rawPath) }

public struct VfsFileInfo {
    private let p: String
    public init(path: String) {
        p = VfsNormalize(path)
        if (!VfsExists(p)) { throw VfsException("No such file or directory: " + p) }
    }
    public init(path: VfsPath) { this(path.rawPath) }
    public prop path: VfsPath { get() { VfsPath(p) } }
    public prop name: String { get() { vfsBaseName(p) } }
    public prop size: Int64 {
        get() {
            match (VfsReadFile(p)) {
                case Some(b) => b.size
                case None => 0
            }
        }
    }
    public func isDirectory(): Bool { VfsIsDir(p) }
    public func isRegular(): Bool { VfsIsFile(p) }
    public func isSymbolicLink(): Bool { false }
    public func isHidden(): Bool { name.startsWith(".") }
    public func isReadable(): Bool { true }
    public func isWritable(): Bool { true }
    public func isExecutable(): Bool { false }
}

public class VfsFile <: Resource {
    private let p: String
    private let mode: VfsOpenMode
    private var data: ArrayList<UInt8>
    private var pos: Int64 = 0
    private var closed = false

    public init(path: String, mode: VfsOpenMode) {
        p = VfsNormalize(path)
        this.mode = mode
        match (mode) {
            case VfsOpenMode.Read | VfsOpenMode.ReadWrite =>
                match (VfsReadFile(p)) {
                    case Some(b) => data = ArrayList<UInt8>(b)
                    case None => throw VfsException("No such file: " + p)
                }
            case VfsOpenMode.Append =>
                data = ArrayList<UInt8>(VfsReadFile(p) ?? Array<UInt8>())
                pos = data.size
            case VfsOpenMode.Write => data = ArrayList<UInt8>()
        }
    }
    public init(path: VfsPath, mode: VfsOpenMode) { this(path.rawPath, mode) }

    public static func readFrom(path: String): Array<UInt8> {
        match (VfsReadFile(path)) {
            case Some(b) => b
            case None => throw VfsException("No such file: " + VfsNormalize(path))
        }
    }
    public static func readFrom(path: VfsPath): Array<UInt8> { readFrom(path.rawPath) }
    public static func writeTo(path: String, buffer: Array<UInt8>): Unit { VfsWriteFile(path, buffer) }
    public static func writeTo(path: VfsPath, buffer: Array<UInt8>): Unit { VfsWriteFile(path.rawPath, buffer) }
    public static func appendTo(path: String, buffer: Array<UInt8>): Unit {
        let old = VfsReadFile(path) ?? Array<UInt8>()
        VfsWriteFile(path, old.concat(buffer))
    }
    public static func createTemp(directoryPath: String): VfsFile {
        let n = synchronized(vfsLock) {
            vfsTempCounter++
            vfsTempCounter
        }
        let path = VfsNormalize(directoryPath) + "/tmp" + n.toString()
        VfsWriteFile(path, Array<UInt8>())
        return VfsFile(path, VfsOpenMode.ReadWrite)
    }

    public prop info: VfsFileInfo { get() { VfsFileInfo(p) } }
    public prop length: Int64 { get() { data.size } }

    public func read(buffer: Array<UInt8>): Int64 {
        if (closed) { throw VfsException("File closed: " + p) }
        var n: Int64 = 0
        while (n < buffer.size && pos < data.size) {
            buffer[n] = data[pos]
            n++
            pos++
        }
        return n
    }
    public func readToEnd(): Array<UInt8> {
        let rest = data.toArray()[pos..].clone()
        pos = data.size
        return rest
    }
    public func write(buffer: Array<UInt8>): Unit {
        if (closed) { throw VfsException("File closed: " + p) }
        if (let VfsOpenMode.Read <- mode) { throw VfsException("File not writable: " + p) }
        for (b in buffer) {
            if (pos < data.size) { data[pos] = b } else { data.add(b) }
            pos++
        }
    }
    public func flush(): Unit {
        if (let VfsOpenMode.Read <- mode) { return }
        VfsWriteFile(p, data.toArray())
    }
    public func isClosed(): Bool { closed }
    public func close(): Unit {
        if (closed) { return }
        flush()
        closed = true
    }
}

public class VfsDirectory {
    public static func create(path: String, recursive!: Bool = false): Unit {
        let p = VfsNormalize(path)
        if (VfsExists(p)) { throw VfsException("File exists: " + p) }
        if (!recursive && !VfsIsDir(vfsParentOf(p))) { throw VfsException("No such directory: " + vfsParentOf(p)) }
        VfsMakeDir(p)
    }
    public static func create(path: VfsPath, recursive!: Bool = false): Unit { create(path.rawPath, recursive: recursive) }
    public static func createTemp(directoryPath: String): VfsPath {
        let n = synchronized(vfsLock) {
            vfsTempCounter++
            vfsTempCounter
        }
        let p = VfsNormalize(directoryPath) + "/tmpdir" + n.toString()
        VfsMakeDir(p)
        return VfsPath(p)
    }
    public static func readFrom(path: String): Array<VfsFileInfo> {
        let p = VfsNormalize(path)
        let out = ArrayList<VfsFileInfo>()
        for ((name, _) in vfsChildren(p)) {
            out.add(VfsFileInfo(if (p == "/") { "/" + name } else { p + "/" + name }))
        }
        return out.toArray()
    }
    public static func readFrom(path: VfsPath): Array<VfsFileInfo> { readFrom(path.rawPath) }
    public static func isEmpty(path: String): Bool { vfsChildren(path).isEmpty() }
}
