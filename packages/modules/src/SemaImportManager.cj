package cjcj::modules

import std.collection.*
import cjcj::ast.Decl as ASTDecl
import cjcj::ast.ExtendDecl as ASTExtendDecl
import cjcj::ast.File as ASTFile
import cjcj::ast.ImportSpec as ASTImportSpec
import cjcj::ast.Node as ASTNode
import cjcj::ast.Package as ASTPackage
import cjcj::ast.PackageDecl as ASTPackageDecl
import cjcj::ast.Ty as ASTTy
import cjcj::basic.{DiagnosticBuilder, DiagnosticEngine}

public interface SemaCjoManager {
    func GetPackageCjoVersion(fullPackageName: String): (UInt8, UInt8) {
        let _ = fullPackageName
        return (0u8, 0u8)
    }
    func GetPackageNameByImport(importSpec: ASTImportSpec): String
    func IsImportPackage(importSpec: ASTImportSpec): Bool {
        let _ = importSpec
        return false
    }
    func GetPackageMembers(fullPackageName: String): HashMap<String, ArrayList<ASTDecl>>
    func AddGeneratedDeclToDeclMap(decl: ASTDecl): Unit
}

public interface SemaImportManager {
    func GetDiagnosticEngine(): DiagnosticEngine
    func ExportDeclsWithContent(saveFileWithAbsPath: Bool, pkg: ASTPackage): Unit
    func GetCjoManager(): SemaCjoManager
    func GetAllImportedPackages(includeMacroPkg: Bool): ArrayList<ASTPackageDecl>
    func GetPackageDecl(fullPackageName: String): Option<ASTPackageDecl>
    func GetPackage(fullPackageName: String): Option<ASTPackage>
    func GetDepPkgCjoPaths(): HashMap<String, String>
    func GetImportedDecl<T>(fullPackageName: String, name: String): Option<T> where T <: ASTDecl
    func GetAstDecl<T>(name: String): Option<T> where T <: ASTDecl
    func GetCoreDecl<T>(name: String): Option<T> where T <: ASTDecl
    func GetSyncDecl(name: String): Option<ASTDecl>
    func GetImportedPackageDecl(node: ASTNode, packageName: String): (Option<ASTPackageDecl>, Bool)
    func GetAllImportedDecls(file: ASTFile): ArrayList<ASTDecl>
    func CollectUnseenImportedDecls(file: ASTFile, seen: HashSet<ASTDecl>, includeGlobal: Bool): ArrayList<ASTDecl> {
        let _ = includeGlobal
        let out = ArrayList<ASTDecl>()
        for (decl in GetAllImportedDecls(file)) {
            if (!seen.contains(decl)) {
                out.add(decl)
            }
        }
        return out
    }
    func GetUsedMacroDecls(file: ASTFile): HashMap<String, ArrayList<ASTDecl>>
    func GetImportedDeclsByName(file: ASTFile, name: String): ArrayList<ASTDecl>
    func GetPackageMembersByName(pkg: ASTPackage, name: String): ArrayList<ASTDecl>
    func GetImportsOfDecl(fullPackageName: String): HashMap<ASTDecl, ArrayList<ASTImportSpec>>
    func IsExtendAccessible(file: ASTFile, ed: ASTExtendDecl, builder: Option<DiagnosticBuilder>): Bool
    func IsExtendMemberAccessible(file: ASTFile, member: ASTDecl, baseTy: ASTTy,
        builder: Option<DiagnosticBuilder>): Bool
}
