package cjcj::option

import std.collection.*
import std.core.Option as CoreOption
@When[os != "JS"]
import std.fs.File
@When[os != "JS"]
import std.fs.Directory as FSDirectory
@When[os == "JS"]
import cjcj::basic.VfsFile as File
@When[os == "JS"]
import cjcj::basic.VfsDirectory as FSDirectory
import std.sync.AtomicUInt8
import cjcj::utils.{FileUtil, GenerateRandomHexString}

internal let DEFAULT_EXECUTABLE_NAME = "main"

@When[os != "Windows"]
foreign {
    func unlink(path: CString): Int32
    func rmdir(path: CString): Int32
}

@When[os == "Windows"]
foreign {
    func DeleteFileA(path: CString): Int32
    func RemoveDirectoryA(path: CString): Int32
}

@When[os == "Windows"]
private let TMP_DIR_ENVIRONMENT_KEY: String = "TMP"
@When[os != "Windows"]
private let TMP_DIR_ENVIRONMENT_KEY: String = "TMPDIR"
@When[os == "Windows"]
private let DEFAULT_TMP_DIR: String = "C:\\Windows\\Temp"
@When[os != "Windows"]
private let DEFAULT_TMP_DIR: String = "/tmp"
private let CANGJIE_TMP_DIR_PERFIX: String = "/cangjie-tmp-"
private let NOT_DELETED: UInt8 = 0u8
private let DELETING: UInt8 = 1u8
private let DELETED: UInt8 = 2u8
private let MULTIPLE_OF_SECOND_TO_NANOSECOND: UInt64 = 1_000_000_000u64

// C++: Driver/TempFileManager.cpp:49-73.
private func TempDirLegalityCheck(path: String, fromEnvSetting: Bool): CoreOption<String> {
    let absPath = FileUtil.GetAbsPath(path)
    if (let None <- absPath) {
        let pathKind = if (fromEnvSetting) {
            "Temporary directory path set by environment variable"
        } else {
            "Temporary directory path"
        }
        let pathName = if (fromEnvSetting) { TMP_DIR_ENVIRONMENT_KEY } else { DEFAULT_TMP_DIR }
        Errorln(pathKind + " (" + pathName + ") does not exist.")
        return None
    }
    if (fromEnvSetting && !FileUtil.IsDir(path)) {
        Errorln("Temporary directory path set by environment variable(" + TMP_DIR_ENVIRONMENT_KEY +
            ") is not a directory.")
        return None
    }
    let temp = absPath.getOrThrow()
    if (!FileUtil.CanWrite(temp)) {
        let pathKind = if (fromEnvSetting) {
            "Temporary directory path set by environment variable"
        } else {
            "Temporary directory path"
        }
        let pathName = if (fromEnvSetting) { TMP_DIR_ENVIRONMENT_KEY } else { DEFAULT_TMP_DIR }
        Errorln(pathKind + " (" + pathName + ") does not have write permission.")
        return None
    }
    return temp
}

private struct TempFileOptions {
    let output: String
    let outputDir: CoreOption<String>
    let saveTemps: Bool
    let tempFolderPath: String
    let tempDirFromEnv: CoreOption<String>
    let target: TripleInfo

    init() {
        output = "./"
        outputDir = None
        saveTemps = false
        tempFolderPath = "."
        tempDirFromEnv = None
        target = TripleInfo()
    }

    init(options: GlobalOptions) {
        output = options.output
        outputDir = options.outputDir.ToOption()
        saveTemps = options.saveTemps
        tempFolderPath = options.tempFolderPath
        tempDirFromEnv = options.environment.allVariables.get(TMP_DIR_ENVIRONMENT_KEY)
        target = TripleInfo(options.target)
    }
}

public class TempFileManager {
    private static let singleton = TempFileManager()
    private var isCjcFrontend: Bool = false
    private var opts: TempFileOptions = TempFileOptions()
    private var tempDir: String = ""
    private var outputDir: String = "."
    private var outputName: String = ""
    // C++ std::string owns a stable, terminated buffer; Cangjie String does not.
    // Allocate the native representation at registration, never in a handler.
    private let deletedFiles: ArrayList<CString> = ArrayList<CString>()
    private let deleteState: AtomicUInt8 = AtomicUInt8(NOT_DELETED)

    private init() {}

    public static func Instance(): TempFileManager {
        return singleton
    }

    public func Init(options: GlobalOptions, isFrontend: Bool): Bool {
        isCjcFrontend = isFrontend
        opts = TempFileOptions(options)
        // CString storage must remain inaccessible to signal cleanup until
        // the old list is cleared, just as during normal DeleteTempFiles.
        deleteState.store(DELETING)
        for (path in deletedFiles) {
            unsafe { LibC.free(path) }
        }
        deletedFiles.clear()
        deleteState.store(NOT_DELETED)
        if (!InitOutputDir()) {
            return false
        }
        return InitTempDir()
    }

    public func GetTempFolder(): String {
        return tempDir
    }

    public func CreateNewFileInfo(info: TempFileInfo, kind: TempFileKind): TempFileInfo {
        var created = match (kind) {
            case TempFileKind.O_CJO | TempFileKind.O_FULL_BCHIR | TempFileKind.O_BCHIR | TempFileKind.O_CJO_FLAG =>
                CreateIntermediateFileInfo(info, kind)
            case TempFileKind.O_CHIR => CreateTempFileInfo(info, kind)
            case TempFileKind.T_BC => CreateTempBcFileInfo(info, kind)
            case TempFileKind.O_BC | TempFileKind.O_EXE | TempFileKind.O_MACRO | TempFileKind.O_DYLIB |
                TempFileKind.O_STATICLIB | TempFileKind.O_OBJ => CreateOutputFileInfo(info, kind)
            case TempFileKind.T_OPT_BC | TempFileKind.T_ASM | TempFileKind.T_OBJ | TempFileKind.T_DYLIB_MAC |
                TempFileKind.T_EXE_MAC => CreateTempFileInfo(info, kind)
            case TempFileKind.O_OPT_BC => CreateLinuxLLVMOptOutputBcFileInfo(info, kind)
        }
        created.rawPath = info.rawPath
        created.isFrontendOutput = info.isFrontendOutput
        created.isForeignInput = info.isForeignInput
        created.isPartitionOutput = info.isPartitionOutput
        return created
    }

    // Backend intermediates must not share the flat codegen/package output namespace.
    // A newly created directory also makes separate allocations unique under --save-temps.
    public func CreateUniqueTempFileInfo(kind: TempFileKind, stem!: String = "partial"): TempFileInfo {
        let directory = FSDirectory.createTemp(tempDir).toString()
        let path = FileUtil.JoinPath(directory, stem) + TempFileKindSuffix(kind, opts.target)
        if (!opts.saveTemps) {
            // Reverse-order cleanup removes the file before its directory, including on signals.
            deletedFiles.add(unsafe { LibC.mallocCString(directory) })
            deletedFiles.add(unsafe { LibC.mallocCString(path) })
        }
        return TempFileInfo(fileName: stem, filePath: path)
    }

    // Places a temporary file with the exact basename of a final output inside a fresh
    // subdirectory of tempDir, so it cannot collide with outputDir even under --save-temps
    // (where tempDir may equal outputDir) while preserving the exact basename for tools
    // such as dsymutil that derive bundle member names from the input file name.
    public func CreateTempFileWithExactName(exactFileName: String, logicalName!: String = ""): TempFileInfo {
        let directory = FSDirectory.createTemp(tempDir).toString()
        let path = FileUtil.JoinPath(directory, exactFileName)
        if (!opts.saveTemps) {
            // Reverse-order cleanup removes the file before its directory, including on signals.
            deletedFiles.add(unsafe { LibC.mallocCString(directory) })
            deletedFiles.add(unsafe { LibC.mallocCString(path) })
        }
        let name = if (logicalName.isEmpty()) { exactFileName } else { logicalName }
        return TempFileInfo(fileName: name, filePath: path)
    }

    public func CreateResponseFile(content: String): CoreOption<String> {
        if (tempDir.isEmpty() || IsDeleted()) { return None }
        var directory = ""
        var path = ""
        try {
            directory = FSDirectory.createTemp(tempDir).toString()
            path = FileUtil.JoinPath(directory, "link.rsp")
            File.writeTo(path, content.toArray())
            if (!opts.saveTemps) {
                // Normal driver cleanup runs after Job has joined the linker.
                deletedFiles.add(unsafe { LibC.mallocCString(directory) })
                deletedFiles.add(unsafe { LibC.mallocCString(path) })
            }
            return Some(path)
        } catch (e: Exception) {
            if (!directory.isEmpty()) { let _ = FileUtil.RemoveDirectoryRecursively(directory) }
            Errorln("Failed to write linker response file: " + path + ": " + e.message)
            return None
        }
    }

    public func DeleteTempFiles(): Unit {
        if (!deleteState.compareAndSwap(NOT_DELETED, DELETING)) {
            return
        }
        var idx = deletedFiles.size - 1
        while (idx >= 0) {
            let path = deletedFiles[idx].toString()
            if (FileUtil.IsDir(path)) {
                let _ = FileUtil.RemoveDirectoryRecursively(path)
            } else {
                let _ = FileUtil.Remove(path)
            }
            unsafe { LibC.free(deletedFiles[idx]) }
            if (idx == 0) {
                break
            }
            idx--
        }
        deletedFiles.clear()
        deleteState.store(DELETED)
    }

    // C++ fc3fb2b4 src/Driver/TempFileManager.cpp:464-480.
    public func DeleteTempFilesSignalSafe(): Unit {
        if (!deleteState.compareAndSwap(NOT_DELETED, DELETING)) {
            return
        }
        var i = deletedFiles.size
        while (i > 0) {
            let path = deletedFiles[i - 1]
            unsafe {
                @When[os == "Windows"]
                let _ = DeleteFileA(path)
                @When[os == "Windows"]
                let _ = RemoveDirectoryA(path)
                @When[os != "Windows"]
                let _ = unlink(path)
                @When[os != "Windows"]
                let _ = rmdir(path)
            }
            i--
        }
        deleteState.store(DELETED)
    }

    internal func IsDeletionComplete(): Bool {
        return deleteState.load() == DELETED
    }

    public func IsDeleted(): Bool {
        if (IsDeletionComplete()) {
            return true
        }
        if (deleteState.load() == NOT_DELETED) {
            return false
        }
        if (deleteState.load() == DELETING) {
            var count = MULTIPLE_OF_SECOND_TO_NANOSECOND
            while (count > 0u64) {
                if (deleteState.load() == DELETED) {
                    return true
                }
                count--
            }
        }
        return true
    }

    private func InitOutputDir(): Bool {
        if (FileUtil.IsDir(opts.output)) {
            outputDir = opts.output
            outputName = ""
        } else {
            outputDir = FileUtil.GetDirPath(opts.output)
            outputName = FileUtil.GetFileName(opts.output)
        }
        if (let Some(absPath) <- FileUtil.GetAbsPath(outputDir)) {
            outputDir = absPath
        } else {
            eprintln("error: output path does not exist.")
            return false
        }
        if (!FileUtil.CanWrite(outputDir)) {
            eprintln("error: output path '${outputDir}' does not have write permission.")
            return false
        }
        return true
    }

    private func InitTempDir(): Bool {
        if (opts.saveTemps) {
            tempDir = opts.tempFolderPath
            if (let Some(absPath) <- FileUtil.GetAbsPath(tempDir)) {
                tempDir = absPath
                return true
            }
            eprintln("error: temporary directory '${tempDir}' does not exist.")
            return false
        }
        var baseTemp = DEFAULT_TMP_DIR
        var fromEnvSetting = false
        if (let Some(tmpDir) <- opts.tempDirFromEnv) {
            baseTemp = tmpDir
            fromEnvSetting = true
        }
        let checkedTemp = TempDirLegalityCheck(baseTemp, fromEnvSetting)
        if (let None <- checkedTemp) {
            return false
        }
        baseTemp = checkedTemp.getOrThrow()
        var attempts: Int64 = 0
        while (attempts < 10) {
            let candidate = FileUtil.JoinPath(baseTemp, CANGJIE_TMP_DIR_PERFIX + GenerateRandomHexString() +
                "-" + attempts.toString())
            try {
                // The parent is already validated. A recursive mkdir can accept
                // EEXIST after Directory's existence check, claiming another
                // process's directory and later deleting its temporary files.
                FSDirectory.create(candidate)
                tempDir = candidate
                deletedFiles.add(unsafe { LibC.mallocCString(tempDir) })
                return true
            } catch (e: Exception) {
                attempts++
            }
        }
        eprintln("error: failed to create temporary directory under '${baseTemp}'.")
        return false
    }

    private func CreateIntermediateFileInfo(info: TempFileInfo, kind: TempFileKind): TempFileInfo {
        let dir = opts.outputDir ?? outputDir
        let path = FileUtil.JoinPath(dir, info.fileName) + TempFileKindSuffix(kind, opts.target)
        return TempFileInfo(fileName: info.fileName, filePath: path)
    }

    private func CreateTempBcFileInfo(info: TempFileInfo, kind: TempFileKind): TempFileInfo {
        if (isCjcFrontend) {
            return CreateOutputFileInfo(info, kind)
        }
        let path = FileUtil.JoinPath(tempDir, info.fileName) + TempFileKindSuffix(kind, opts.target)
        if (!opts.saveTemps) {
            deletedFiles.add(unsafe { LibC.mallocCString(path) })
        }
        return TempFileInfo(fileName: info.fileName, filePath: path)
    }

    private func CreateOutputFileInfo(info: TempFileInfo, kind: TempFileKind): TempFileInfo {
        if (outputName.isEmpty()) {
            let fileName = match (kind) {
                case TempFileKind.O_EXE => DEFAULT_EXECUTABLE_NAME
                case TempFileKind.O_DYLIB => "lib" + info.fileName
                case TempFileKind.O_STATICLIB => "lib" + info.fileName
                case TempFileKind.O_MACRO => "lib-macro_" + info.fileName
                case _ => info.fileName
            }
            let path = FileUtil.JoinPath(outputDir, fileName) + TempFileKindSuffix(kind, opts.target)
            return TempFileInfo(fileName: fileName, filePath: path)
        }
        let path = FileUtil.JoinPath(outputDir, outputName)
        return TempFileInfo(fileName: outputName, filePath: path)
    }

    private func CreateTempFileInfo(info: TempFileInfo, kind: TempFileKind): TempFileInfo {
        let path = FileUtil.JoinPath(tempDir, info.fileName) + TempFileKindSuffix(kind, opts.target)
        if (!opts.saveTemps) {
            deletedFiles.add(unsafe { LibC.mallocCString(path) })
        }
        return TempFileInfo(fileName: info.fileName, filePath: path)
    }

    private func CreateLinuxLLVMOptOutputBcFileInfo(info: TempFileInfo, kind: TempFileKind): TempFileInfo {
        let dir = opts.outputDir ?? outputDir
        if (outputName.isEmpty()) {
            let fileName = "lib" + info.fileName
            let path = FileUtil.JoinPath(dir, fileName) + TempFileKindSuffix(kind, opts.target)
            return TempFileInfo(fileName: fileName, filePath: path)
        }
        let path = FileUtil.JoinPath(dir, outputName)
        return TempFileInfo(fileName: outputName, filePath: path)
    }
}
