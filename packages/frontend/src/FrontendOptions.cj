package cjcj::frontend

public import cjcj::option.{
    ArgList, CreateOptionTable, GlobalOptions as OptionBaseGlobalOptions, ID as OptionID,
    OptionArgInstance, OptionInfo, OptionTable, SetupConditionalCompilationCfg
}
public import cjcj::utils.{
    CACHED_AST_EXTENSION, CACHED_LOG_EXTENSION, CJ_D_FILE_EXTENSION, DEFAULT_PACKAGE_NAME, SERIALIZED_FILE_EXTENSION,
    OverflowStrategy, OverflowStrategyName
}

import std.collection.ArrayList
import cjcj::incremental_compilation.CGUPendingEntry
import cjcj::option.{FinalizedModuleStream, InProcessBackendConfig, TempFileInfo, TempFileKind, TempFileManager}
import cjcj::utils.{CJC_ASSERT, FileUtil}

public open class GlobalOptions <: OptionBaseGlobalOptions & FinalizedModuleStream {
    public var inProcessBackendConfig: Option<InProcessBackendConfig> = None
    public var objectReady: Option<(TempFileInfo) -> Bool> = None
    public var pendingCGUReady: Option<(CGUPendingEntry) -> Unit> = None
    private let finalizedStreamFiles = ArrayList<TempFileInfo>()
    private var finalizedStreamFailed: Bool = false

    public func GetInProcessBackendConfig(): Option<InProcessBackendConfig> { return inProcessBackendConfig }

    // True once stream preparation, a streamed write or a ready notification failed.
    public func FinalizedStreamFailed(): Bool {
        return finalizedStreamFailed
    }

    protected func MarkFinalizedStreamFailed(): Unit {
        finalizedStreamFailed = true
    }

    public func PlanFinalizedBitcode(packageName: String, total: Int64): Option<ArrayList<String>> {
        if (finalizedStreamFailed || inProcessBackendConfig.isNone() || objectReady.isNone()) {
            return None
        }
        let paths = ArrayList<String>(total)
        finalizedStreamFiles.clear()
        for (index in 0..total) {
            let path = CreateFrontendOutput(packageName, if (total == 1) { "" } else { index.toString() },
                TempFileKind.T_OBJ)
            if (path.isEmpty()) {
                finalizedStreamFailed = true
                return None
            }
            paths.add(path)
            finalizedStreamFiles.add(frontendOutputFiles[frontendOutputFiles.size - 1])
        }
        return Some(paths)
    }

    public func PublishFinalizedBitcode(index: Int64, saved: Bool): Unit {
        let file = finalizedStreamFiles[index]
        if (!saved) {
            eprintln("error: failed to emit LLVM output file: " + file.filePath)
            finalizedStreamFailed = true
        }
        if (finalizedStreamFailed) {
            return
        }
        if (let Some(ready) <- objectReady) {
            if (!ready(file)) {
                finalizedStreamFailed = true
            }
        }
    }

    public func FrontendOutputStem(packageName: String): String {
        if (compilePackage || packageName != DEFAULT_PACKAGE_NAME) {
            return FileUtil.ToCjoFileName(packageName)
        }
        CJC_ASSERT(!srcFiles.isEmpty())
        return FileUtil.GetFileNameWithoutExtension(srcFiles[0])
    }

    // Streamed and retained modules register the same outputs in split order.
    public func CreateFrontendOutput(packageName: String, index: String, kind: TempFileKind): String {
        let prefix = if (index.isEmpty()) { "" } else { index + "-" }
        let stem = FrontendOutputStem(packageName)
        let info = TempFileManager.Instance().CreateNewFileInfo(
            TempFileInfo(fileName: prefix + stem, isFrontendOutput: true,
                isPartitionOutput: !index.isEmpty()), kind)
        frontendOutputFiles.add(info)
        let path = info.filePath
        if (FileUtil.FileExist(path) && !FileUtil.Remove(path)) {
            eprintln("error: The file " + path +
                " already exists, but it fails to be removed before being updated.")
            return ""
        }
        let dir = FileUtil.GetDirPath(path)
        if (!FileUtil.FileExist(dir) && FileUtil.CreateDirs(dir + "/") != 0) {
            eprintln("error: The directory " + dir + " fails to be created before creating " + path)
            return ""
        }
        if (TempFileManager.Instance().IsDeleted()) {
            return ""
        }
        return path
    }

    public init() {
        super()
    }

    public init(other: OptionBaseGlobalOptions) {
        super(other)
    }
}

public enum DumpAction {
    | NO_ACTION
    | DUMP_TOKENS
    | DUMP_SYMBOLS
    | TYPE_CHECK
    | DUMP_DEP_PKG
    | DESERIALIZE_CHIR
}

private func DumpActionIndex(action: DumpAction): Int64 {
    return match (action) {
        case DumpAction.NO_ACTION => 0
        case DumpAction.DUMP_TOKENS => 1
        case DumpAction.DUMP_SYMBOLS => 2
        case DumpAction.TYPE_CHECK => 3
        case DumpAction.DUMP_DEP_PKG => 4
        case DumpAction.DESERIALIZE_CHIR => 5
    }
}

extend DumpAction <: Equatable<DumpAction> {
    public operator func ==(rhs: DumpAction): Bool {
        return DumpActionIndex(this) == DumpActionIndex(rhs)
    }

    public operator func !=(rhs: DumpAction): Bool {
        return !(this == rhs)
    }
}

public class FrontendOptions <: GlobalOptions {
    public var dumpAction: DumpAction = DumpAction.NO_ACTION

    public init() {
        super()
    }

    protected override func ParseOption(arg: OptionArgInstance): Option<Bool> {
        let id = arg.info.GetID()
        if (id == OptionID.DUMP_TOKENS) {
            dumpAction = DumpAction.DUMP_TOKENS
            return Some(true)
        }
        if (id == OptionID.DUMP_SYMBOLS) {
            dumpAction = DumpAction.DUMP_SYMBOLS
            return Some(true)
        }
        if (id == OptionID.TYPE_CHECK) {
            dumpAction = DumpAction.TYPE_CHECK
            return Some(true)
        }
        if (id == OptionID.DUMP_DEPENDENT_PACKAGE) {
            scanDepPkg = true
            dumpAction = DumpAction.DUMP_DEP_PKG
            return Some(true)
        }
        if (id == OptionID.DESERIALIZE_CHIR_AND_DUMP) {
            chirDeserialize = true
            dumpCHIR = true
            chirDeserializePath = arg.value
            dumpAction = DumpAction.DESERIALIZE_CHIR
            return Some(true)
        }
        if (id == OptionID.COMPILE_CJD) {
            compileCjd = true
            return Some(true)
        }
        return super.ParseOption(arg)
    }

}
