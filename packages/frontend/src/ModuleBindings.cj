package cjcj::frontend

public import cjcj::modules.{DepType, EscapeJson, ImportedDeclGroup, PackageInfo, PackageManager}
public import cjcj::mangle.BaseMangler
import cjcj::ast.{Decl, File, Package, PackageDecl}
import cjcj::modules.ASTWriter as ModuleWriter
import cjcj::modules.CjoSignatureMaterializer as ModuleLoader
import cjcj::modules.ImportManager as ModuleImports
import cjcj::modules.SerializePackageToCjoFlatBuffer as SerializeCjo
import cjcj::modules.SemaCjoManager
import cjcj::option.OptimizationLevel
import cjcj::sema.TypeManager as SemaTypeManager
import std.collection.{ArrayList, HashMap}

// Preserve the frontend constructors and bind each module operation to sema.
public class ImportManager <: ModuleImports {
    public init(diag: DiagnosticEngine, typeManager: SemaTypeManager, globalOptions: GlobalOptions) {
        super(diag, TypeManager(typeManager), globalOptions)
    }
}

public class CjoSignatureMaterializer <: ModuleLoader {
    public init(packageName: String, pkg: Package, filesByIndex: HashMap<UInt32, File>,
        idToFileMap: HashMap<UInt64, File>, importedPackages: ArrayList<Package>,
        packageDecls: HashMap<String, PackageDecl>, exportIdDeclMaps: HashMap<String, HashMap<String, Decl>>,
        diag: DiagnosticEngine, typeManager: SemaTypeManager,
        importSrcCode!: Bool = true, deserializingCommon!: Bool = false, canInline!: Bool = false,
        canLoadFrozen!: Bool = true, isLoadCache!: Bool = false, data!: Option<Array<UInt8>> = None,
        recordDecodeJobs!: Int64 = 1) {
        super(packageName, pkg, filesByIndex, idToFileMap, importedPackages, packageDecls, exportIdDeclMaps,
            diag, TypeManager(typeManager), importSrcCode: importSrcCode, deserializingCommon: deserializingCommon,
            canInline: canInline, canLoadFrozen: canLoadFrozen, isLoadCache: isLoadCache, data: data,
            recordDecodeJobs: recordDecodeJobs)
    }
}

public class ASTWriter <: ModuleWriter {
    public init(
        packageDepInfo: String,
        cjoManager: SemaCjoManager,
        debug: Bool,
        optimizationLevel: OptimizationLevel,
        saveFileWithAbsPath!: Bool,
        diag!: DiagnosticEngine,
        serializingCommon!: Bool,
        exportContent!: Bool,
        exportForIncr!: Bool,
        exportForTest!: Bool = false,
        exportFuncBody!: Bool,
        compileCjd!: Bool = false,
        mangleJobs!: Int64 = 1
    ) {
        super(packageDepInfo, cjoManager, debug, optimizationLevel, typeManager: TypeManager(),
            saveFileWithAbsPath: saveFileWithAbsPath, diag: diag, serializingCommon: serializingCommon,
            exportContent: exportContent, exportForIncr: exportForIncr, exportForTest: exportForTest,
            exportFuncBody: exportFuncBody, compileCjd: compileCjd, mangleJobs: mangleJobs)
    }
}

public func SerializePackageToCjoFlatBuffer(
    pkg: Package,
    packageDepInfo: String,
    cjoManager: SemaCjoManager,
    debug: Bool,
    optimizationLevel: OptimizationLevel,
    saveFileWithAbsPath!: Bool = false,
    diag!: DiagnosticEngine,
    serializingCommon!: Bool = false,
    exportContent!: Bool = true,
    exportForIncr!: Bool = false,
    exportForTest!: Bool = false,
    exportFuncBody!: Bool = true,
    compileCjd!: Bool = false,
    mangleJobs!: Int64 = 1
): Array<UInt8> {
    return SerializeCjo(pkg, packageDepInfo, cjoManager, debug, optimizationLevel, typeManager: TypeManager(),
        saveFileWithAbsPath: saveFileWithAbsPath, diag: diag, serializingCommon: serializingCommon,
        exportContent: exportContent, exportForIncr: exportForIncr, exportForTest: exportForTest,
        exportFuncBody: exportFuncBody, compileCjd: compileCjd, mangleJobs: mangleJobs)
}
