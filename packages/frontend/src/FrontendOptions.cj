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
public import cjcj::codegen.{InProcessBackendConfig, InitInProcessLLVMBackend}
import cjcj::codegen.{FinalizedModuleStream, FinalizedModuleWriter, ModuleEmission}
import cjcj::option.{TempFileInfo, TempFileKind, TempFileManager}
import cjcj::utils.FileUtil

public open class GlobalOptions <: OptionBaseGlobalOptions & ModuleEmission & FinalizedModuleStream {
    public var inProcessBackendConfig: Option<InProcessBackendConfig> = None
    public var objectReady: Option<(TempFileInfo) -> Bool> = None
    public var bitcodeReady: Option<(TempFileInfo) -> Bool> = None
    var finalizedModuleWriter: Option<FinalizedModuleWriter> = None
    // Opt-in set by the driver together with bitcodeReady. CodeGen then writes and releases
    // each split module as soon as its linkage is final, and bitcodeReady is notified in split
    // order while later modules are still finalizing. Without it the emitter keeps the modules
    // and streams them after CodeGen returns.
    public var streamFinalizedModules: Bool = false
    // Legacy split bitcode streaming stops when the frontend sees multiple packages.
    public var finalizedStreamSinglePackage: Option<() -> Bool> = None
    private let finalizedStreamFiles = ArrayList<TempFileInfo>()
    private var finalizedStreamFailed: Bool = false

    public func GetInProcessBackendConfig(): Option<InProcessBackendConfig> { return inProcessBackendConfig }

    public func GetFinalizedModuleWriter(): Option<FinalizedModuleWriter> {
        return finalizedModuleWriter
    }

    // True once stream preparation, a streamed write or a ready notification failed.
    public func FinalizedStreamFailed(): Bool {
        return finalizedStreamFailed
    }

    protected func MarkFinalizedStreamFailed(): Unit {
        finalizedStreamFailed = true
    }

    public func PlanFinalizedBitcode(packageName: String, total: Int64): Option<ArrayList<String>> {
        if (finalizedStreamFailed || enIncrementalCompilation) { return None }
        let object = inProcessBackendConfig.isSome()
        if (object) {
            if (objectReady.isNone()) { return None }
        } else {
            if (!streamFinalizedModules || bitcodeReady.isNone()) { return None }
            if (let Some(singlePackage) <- finalizedStreamSinglePackage) {
                if (!singlePackage()) {
                    streamFinalizedModules = false
                    return None
                }
            }
        }
        let kind = if (object) { TempFileKind.T_OBJ } else { TempFileKind.T_BC }
        let paths = ArrayList<String>(total)
        finalizedStreamFiles.clear()
        for (index in 0..total) {
            let path = NewFinalizedFile(packageName, if (total == 1) { "" } else { "${index}-" }, kind)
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
        let callback = if (inProcessBackendConfig.isSome()) { objectReady } else { bitcodeReady }
        if (let Some(ready) <- callback) {
            if (!ready(file)) {
                finalizedStreamFailed = true
            }
        }
    }

    // Mirrors GenerateFileName and GenerateBCFilePathAndUpdateToInvocation in CodeGenBridge.cj,
    // so a streamed package registers the same frontend outputs in the same split order.
    private func NewFinalizedFile(packageName: String, prefix: String, kind: TempFileKind): String {
        let stem = if (compilePackage || packageName != DEFAULT_PACKAGE_NAME) {
            FileUtil.ToCjoFileName(packageName)
        } else {
            FileUtil.GetFileNameWithoutExtension(srcFiles[0])
        }
        let info = TempFileManager.Instance().CreateNewFileInfo(
            TempFileInfo(fileName: prefix + stem, isFrontendOutput: true), kind)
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
