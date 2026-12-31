package cjcj::sema.NativeFFI.ObjC

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagnosticEngine
import cjcj::mangle.BaseMangler
import cjcj::modules.SemaImportManager
import cjcj::option.{GlobalOptions, OSType}
import cjcj::sema.TypeManager

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/Context.h:30-71.
public class InteropContext {
    public let declarationCache = DeclarationCache()
    public let astInserter = ASTInserter()
    public let astTransformer: AfterTypeCheckASTTransformer

    public let desugarPropRef: (Node) -> Unit
    public let regCompanions = ArrayList<ClassDecl>()
    public let implToRegCompanion = HashMap<Decl, ClassDecl>()

    // Upstream a51ced71, AfterTypeCheck/Interop/Context.h:75-88.
    public func GetRegCompanion(impl: ClassDecl): Option<ClassDecl> {
        if (impl.fullPackageName != pkg.fullPackageName) {
            return importManager.GetImportedDecl<ClassDecl>(impl.fullPackageName,
                NameGenerator.GenerateRegistryCompanionName(impl))
        }
        return implToRegCompanion.get(impl)
    }

    public let pkg: Package
    public let mirrors: ArrayList<ClassLikeDecl> = ArrayList<ClassLikeDecl>()
    public let mirrorTopLevelFuncs: ArrayList<FuncDecl> = ArrayList<FuncDecl>()
    public let impls: ArrayList<ClassDecl> = ArrayList<ClassDecl>()
    public let unannotatedMirrorSubtypeInterfaces = ArrayList<InterfaceDecl>()
    public let mirrorInterfaceHandleWrappers: ArrayList<ClassDecl> = ArrayList<ClassDecl>()
    public let genDecls: ArrayList<Decl> = ArrayList<Decl>()

    public let diag: DiagnosticEngine
    public let typeManager: TypeManager
    public let importManager: SemaImportManager
    public let bridge: InteropLibBridge
    public let typeMapper: TypeMapper
    public let mangler: BaseMangler
    public let nameGenerator: NameGenerator
    public let factory: ASTFactory
    public let cjLibOutputPath: String
    public let outputObjCGenDir: String
    public let sharedLibraryExtension: String

    public init(pkg: Package, typeManager: TypeManager, importManager: SemaImportManager,
        diag: DiagnosticEngine, mangler: BaseMangler, cjLibOutputPath: String,
        outputObjCGenDir: String,
        targetOsType: OSType, desugarPropRef: (Node) -> Unit) {
        this.pkg = pkg
        this.desugarPropRef = desugarPropRef
        this.diag = diag
        this.typeManager = typeManager
        this.importManager = importManager
        bridge = InteropLibBridge(importManager, diag)
        this.typeMapper = TypeMapper(bridge, typeManager)
        this.mangler = mangler
        nameGenerator = NameGenerator(mangler, typeManager)
        factory = ASTFactory(bridge, typeManager, nameGenerator, this.typeMapper, importManager, declarationCache)
        astTransformer = AfterTypeCheckASTTransformer(importManager, typeManager, diag, astInserter)
        this.cjLibOutputPath = cjLibOutputPath
        this.outputObjCGenDir = outputObjCGenDir
        sharedLibraryExtension = GlobalOptions.GetSharedLibraryExtension(targetOsType)
    }
}
