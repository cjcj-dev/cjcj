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
import cjcj::codegen.{FinalizedModuleStream, FinalizedModuleWriter, ModuleEmission}
import cjcj::option.{TempFileInfo, TempFileKind, TempFileManager}
import cjcj::utils.FileUtil

public open class GlobalOptions <: OptionBaseGlobalOptions & ModuleEmission & FinalizedModuleStream {
    public var bitcodeReady: Option<(TempFileInfo) -> Bool> = None
    var finalizedModuleWriter: Option<FinalizedModuleWriter> = None
    // Opt-in set by the driver together with bitcodeReady. CodeGen then writes and releases
    // each split module as soon as its linkage is final, and bitcodeReady is notified in split
    // order while later modules are still finalizing. Without it the emitter keeps the modules
    // and streams them after CodeGen returns.
    public var streamFinalizedModules: Bool = false
    // Driver probe consulted by every plan. The emitter never streams a multi-package build,
    // so once the probe reports one the stream stays off for the rest of the invocation.
    // A package with a single split module does not plan and so does not consult it, and the
    // driver tolerates the outputs of a build that streamed only some of its packages.
    public var finalizedStreamSinglePackage: Option<() -> Bool> = None
    private let finalizedStreamFiles = ArrayList<TempFileInfo>()
    private var finalizedStreamFailed: Bool = false

    public func GetFinalizedModuleWriter(): Option<FinalizedModuleWriter> {
        return finalizedModuleWriter
    }

    // True once a streamed bitcode write or a bitcodeReady notification failed. The modules
    // are already released by then, so the caller must fail the compilation.
    public func FinalizedStreamFailed(): Bool {
        return finalizedStreamFailed
    }

    public func PlanFinalizedBitcode(packageName: String, total: Int64): Option<ArrayList<String>> {
        if (!streamFinalizedModules || finalizedStreamFailed || bitcodeReady.isNone() || enIncrementalCompilation) {
            return None
        }
        if (let Some(singlePackage) <- finalizedStreamSinglePackage) {
            if (!singlePackage()) {
                streamFinalizedModules = false
                return None
            }
        }
        let paths = ArrayList<String>(total)
        finalizedStreamFiles.clear()
        for (index in 0..total) {
            let path = NewFinalizedBitcodeFile(packageName, index)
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
            eprintln("error: failed to write LLVM bitcode file: " + file.filePath)
            finalizedStreamFailed = true
        }
        if (finalizedStreamFailed) {
            return
        }
        if (let Some(ready) <- bitcodeReady) {
            if (!ready(file)) {
                finalizedStreamFailed = true
            }
        }
    }

    // Mirrors GenerateFileName and GenerateBCFilePathAndUpdateToInvocation in CodeGenBridge.cj,
    // so a streamed package registers the same frontend outputs in the same split order.
    private func NewFinalizedBitcodeFile(packageName: String, index: Int64): String {
        let stem = if (compilePackage || packageName != DEFAULT_PACKAGE_NAME) {
            FileUtil.ToCjoFileName(packageName)
        } else {
            FileUtil.GetFileNameWithoutExtension(srcFiles[0])
        }
        let info = TempFileManager.Instance().CreateNewFileInfo(
            TempFileInfo(fileName: "${index}-${stem}", isFrontendOutput: true), TempFileKind.T_BC)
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
