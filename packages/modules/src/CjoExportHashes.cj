package cjcj::modules

import cjcj::ast.*
import cjcj::parse.ASTHasher
import cjcj::utils.SipHash
import std.collection.ArrayList
import std.sort.sort

// Sort whole records, including the declaration identity. File discovery order,
// FlatBuffer indices and the order in which bodies reserve slots are incidental.
private func FoldExports(seed: UInt64, records: ArrayList<UInt64>): UInt64 {
    sort(records)
    var result = seed
    for (record in records) { result = ASTHasher.CombineHash(result, record) }
    return result
}

private func ExportIdentity(decl: Decl): UInt64 {
    var id = SipHash.GetHashValue(decl.exportId)
    id = ASTHasher.CombineHash(id, SipHash.GetHashValue(decl.identifier.Val()))
    return ASTHasher.CombineHash(id, UInt64(ASTKindIndex(decl.astKind)))
}

// Ty.String omits package names, including those inside tuple and function types.
public func HashTypePackages(seed: UInt64, ty: Ty): UInt64 {
    var hash = seed
    if (let Some(owner) <- Ty.GetDeclPtrOfTy(ty)) {
        hash = ASTHasher.CombineHash(hash, SipHash.GetHashValue(owner.fullPackageName))
    }
    for (i in 0..ty.TypeArgCount()) { hash = HashTypePackages(hash, ty.TypeArgAt(i)) }
    return hash
}

private func TypedIdentity(decl: Decl): UInt64 {
    let id = ExportIdentity(decl)
    let ty = decl.GetTy() ?? return ASTHasher.CombineHash(id, SipHash.GetHashValue(""))
    return HashTypePackages(ASTHasher.CombineHash(id, SipHash.GetHashValue(ty.String())), ty)
}

// Keep ABI order within a type, including private storage. The local instVar
// hash can include positions and initializers for fields with inferred types.
private func LayoutHash(decl: InheritableDecl, seed: UInt64): UInt64 {
    var hash = seed
    for (parent in decl.inheritedTypes) {
        if (let Some(ty) <- parent.GetTy()) {
            hash = HashTypePackages(ASTHasher.CombineHash(hash, SipHash.GetHashValue(ty.String())), ty)
        }
    }
    if (let Some(en) <- (decl as EnumDecl)) {
        hash = ASTHasher.CombineHash(hash, SipHash.GetHashValue(en.hasEllipsis))
        for (ctor in en.constructors) { hash = ASTHasher.CombineHash(hash, TypedIdentity(ctor)) }
    }
    for (member in decl.GetMemberDeclPtrs()) {
        if (member.astKind == ASTKind.VAR_DECL && !member.TestAttr(Attribute.STATIC)) {
            hash = ASTHasher.CombineHash(hash, TypedIdentity(member))
        }
    }
    return hash
}

extend ASTWriter {
    func RecordExport(decl: Decl, isTopLevel: Bool, sig: UInt64, virt: UInt64, savesBody: Bool): Unit {
        let member = decl.outerDecl.map({ owner => owner is InheritableDecl || owner is PropDecl }) ?? false
        let visible = (isTopLevel || member) && decl.IsExportedDecl() && !decl.doNotExport &&
            !IsInDeclWithAttribute(decl, Attribute.PRIVATE)
        if (visible) {
            var signature = ASTHasher.CombineHash(TypedIdentity(decl), sig)
            signature = ASTHasher.CombineHash(signature, decl.GetHashOrNone()?.srcUse ?? ASTHasher.SrcUseHash(decl))
            signature = ASTHasher.CombineHash(signature, SipHash.GetHashValue(decl.IsConst()))
            if (let Some(nominal) <- (decl as InheritableDecl)) {
                signature = LayoutHash(nominal, ASTHasher.CombineHash(signature, virt))
            }
            exportSignatures.add(signature)
        }

        // A generic implementation can be instantiated downstream even when
        // the writer suppresses the expression payload in this output mode.
        if (let Some(fd) <- (decl as FuncDecl)) {
            let generic = fd.GetGeneric().isSome() || IsInDeclWithAttribute(fd, Attribute.GENERIC)
            if (!savesBody && !(visible && (generic || CanBeSrcExported(fd)))) { return }
            if (fd.funcBody.flatMap({ body => body.body }).isNone()) { return }
        } else if (let Some(vd) <- (decl as VarDecl)) {
            if (!(isTopLevel || member) || !ShouldExportSource(vd)) { return }
        } else {
            return
        }
        let hash = decl.GetHashOrNone()
        let body = hash.flatMap({ value => value.exportBodyHash }) ?? hash?.bodyHash ?? ASTHasher.BodyHash(decl)
        exportBodies.add(ASTHasher.CombineHash(ExportIdentity(decl), body))
    }

    func ExportHashes(pkg: Package, packageKind: UInt8): CjoExportHashes {
        var seed = SipHash.GetHashValue(pkg.fullPackageName)
        seed = ASTHasher.CombineHash(seed, UInt64(packageKind))
        seed = ASTHasher.CombineHash(seed, UInt64(PackageAccess(pkg.accessible)))
        for (file in pkg.files) {
            for (spec in file.imports) {
                if (!spec.IsImportMulti() && spec.IsReExport(noSubPkg: pkg.noSubPkg)) {
                    var record = SipHash.GetHashValue(spec.content.GetImportedPackageName())
                    record = ASTHasher.CombineHash(record, SipHash.GetHashValue(spec.content.aliasName.Val()))
                    exportSignatures.add(ASTHasher.CombineHash(record, UInt64(ImportAccessModifier(spec))))
                }
            }
        }
        return CjoExportHashes(FoldExports(seed, exportSignatures),
            FoldExports(SipHash.GetHashValue("export-bodies-v1"), exportBodies))
    }
}
