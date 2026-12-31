package cjcj::driver

import cjcj::utils.{CJC_ASSERT, Directory, Stoi}
import std.collection.*

public struct GCCVersion {
    public var major: UInt8
    public var minor: UInt8
    public var build: UInt8

    public init(major!: UInt8 = 0u8, minor!: UInt8 = 0u8, build!: UInt8 = 0u8) {
        this.major = major
        this.minor = minor
        this.build = build
    }

    public operator func <(right: GCCVersion): Bool {
        if (major != right.major) { return major < right.major }
        if (minor != right.minor) { return minor < right.minor }
        return build < right.build
    }

    public operator func ==(right: GCCVersion): Bool {
        return major == right.major && minor == right.minor && build == right.build
    }
}

public class GCCPath {
    public let libPath: String
    public let gccVersion: GCCVersion

    public init(libPath: String, gccVersion: GCCVersion) {
        this.libPath = libPath
        this.gccVersion = gccVersion
    }
}

public class GCCPathScanner {
    private let tripleTarget: TripleInfo
    private let forFiles: ArrayList<String> = ArrayList<String>()
    private let searchPaths: ArrayList<String> = ArrayList<String>()

    public init(tripleTarget: TripleInfo, files: ArrayList<String>, searchPaths: ArrayList<String>) {
        this.tripleTarget = tripleTarget
        for (file in files) { forFiles.add(file) }
        for (path in searchPaths) { this.searchPaths.add(path) }
    }

    public func Scan(): Option<GCCPath> {
        if (searchPaths.isEmpty()) {
            return None
        }
        var selectedPath = ""
        var selectedVersion = GCCVersion()
        for (dirPrefix in searchPaths) {
            let gccDirName = FileUtil.JoinPath(dirPrefix, "gcc")
            let directories = GCCPathScanner.GetAllMatchingSubDirectories(tripleTarget, FileUtil.GetDirectories(gccDirName))
            for (directory in directories) {
                if (let Some(version) <- GCCPathScanner.StrToGCCVersion(directory.name)) {
                    if (selectedVersion < version && AllForFilesExist(directory.path)) {
                        selectedPath = directory.path
                        selectedVersion = version
                    }
                }
            }
        }
        if (selectedPath.isEmpty()) {
            return None
        }
        return GCCPath(selectedPath, selectedVersion)
    }

    private static func GetAllMatchingSubDirectories(target: TripleInfo, directories: Array<Directory>): ArrayList<Directory> {
        let possibleDirectories = ArrayList<Directory>()
        for (directory in directories) {
            if (IsCompatiableTripleName(target, directory.name) || IsPossibleMatchingTripleName(target, directory.name)) {
                for (subDirectory in FileUtil.GetDirectories(directory.path)) {
                    possibleDirectories.add(subDirectory)
                }
            }
        }
        return possibleDirectories
    }

    private static func ParseVersionPart(part: String): ?UInt8 {
        // Stoi accepts a numeric prefix, but the whole component must be decimal.
        if (part.isEmpty()) { return None }
        for (byte in part.toArray()) {
            if (byte < b'0' || byte > b'9') { return None }
        }
        let value = Stoi(part) ?? return None
        CJC_ASSERT(value >= 0 && value <= 255)
        return UInt8(value)
    }

    public static func StrToGCCVersion(versionStr: String): Option<GCCVersion> {
        let parts = versionStr.split(".", removeEmpty: false)
        if (parts.isEmpty()) { return None }
        let major = ParseVersionPart(parts[0]) ?? return None
        if (parts.size == 1) { return GCCVersion(major: major) }
        let minor = ParseVersionPart(parts[1]) ?? return None
        if (parts.size == 2) { return GCCVersion(major: major, minor: minor) }
        if (parts.size > 3) { return None }
        let build = ParseVersionPart(parts[2]) ?? return None
        return GCCVersion(major: major, minor: minor, build: build)
    }

    private func AllForFilesExist(path: String): Bool {
        for (file in forFiles) {
            if (!FileUtil.FileExist(FileUtil.JoinPath(path, file))) {
                return false
            }
        }
        return true
    }
}

private func IsCompatiableTripleName(info: TripleInfo, name: String): Bool {
    if (info.os == OSType.LINUX && info.env == EnvironmentType.GNU && info.vendor == Vendor.UNKNOWN) {
        let arch = info.ArchToString()
        return name == arch + "-linux-gnu" || name == arch + "-pc-linux-gnu" ||
            name == arch + "-suse-linux" || name == arch + "-redhat-linux" ||
            name == arch + "-openEuler-linux" || name == info.ToFullTripleString()
    }
    let tripleName = info.ToFullTripleString()
    if (tripleName == "x86_64-unknown-windows-gnu") {
        return name == tripleName || name == "x86_64-w64-mingw32"
    }
    return false
}

public func IsPossibleMatchingTripleName(info: TripleInfo, name: String): Bool {
    // Apple triples can omit the environment, and MinGW uses w64-mingw32.
    if ((info.IsMacOS() || info.IsMinGW()) && name == info.GetEffectiveTripleString()) { return true }
    let parts = SplitString(name, "-")
    if (parts.size != 3 && parts.size != 4) { return false }
    if (parts[0] != info.ArchToString()) { return false }
    if (parts[parts.size - 2] != info.OSToString()) { return false }
    if (parts[parts.size - 1] != info.EnvironmentToString()) { return false }
    return true
}
