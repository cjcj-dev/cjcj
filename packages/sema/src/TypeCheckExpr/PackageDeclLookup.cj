package cjcj::sema.TypeCheckExpr

import std.collection.*
import cjcj::ast.*
import cjcj::sema.*
import cjcj::sema.NativeFFI.*

extend TypeChecker {
    // Keep the first declaration in package/file order under either spelling.
    // This fallback must not make private names visible to normal import lookup.
    internal func IndexPackageDecls(packages: ArrayList<PackageDecl>): Unit {
        packageDeclIndex.clear()
        for (pd in packages) {
            let pkg = pd.srcPackage
            for (key in [pd.fullPackageName, pkg.fullPackageName]) {
                if (!packageDeclIndex.contains(key)) { packageDeclIndex[key] = HashMap<String, Decl>() }
                let members = packageDeclIndex[key]
                for (file in pkg.files) {
                    for (decl in file.decls) {
                        let name = decl.identifier.Val()
                        if (!members.contains(name)) { members[name] = decl }
                    }
                }
                if (pd.fullPackageName == pkg.fullPackageName) { break }
            }
        }
    }

    internal func lookupResolvedPackageDecl(ctx: ASTContext, packageName: String, name: String): Option<Decl> {
        if ((let Some(members) <- ctx.resolvedPackageMemberDeclsMap.get(packageName)) &&
            (let Some(decls) <- members.get(name))) {
            for (decl in decls) {
                if (decl.identifier.Val() == name) { return decl }
            }
        }
        return packageDeclIndex.get(packageName).flatMap({ members => members.get(name) })
    }

    internal func SeedImportedPackageDecls(ctx: ASTContext): Unit {
        ctx.packageDecls.clear()
        ctx.resolvedImportedDeclsMap.clear()
        ctx.resolvedPackageMemberDeclsMap.clear()
        ctx.resolvedImplicitPackageMemberDeclsMap.clear()
        ctx.resolvedImportPackageNameMap.clear()
        ctx.resolvedPackageDeclMap.clear()
        ctx.resolvedCjoPackageMemberDeclsMap.clear()
        ctx.resolvedUsedMacroDeclsMap.clear()
        if (let Some(instance) <- impl.ci) {
            // Inner maps and decl lists are read-only once seeded; ASTContext body overlays
            // already share them, and CompilerInstance copy-on-writes any post-seed mutations.
            instance.MarkResolvedImportsShared()
            for ((fileHash, fileMap) in instance.resolvedImportedDeclsMap) {
                ctx.resolvedImportedDeclsMap[fileHash] = fileMap
            }
            for ((packageName, packageMap) in instance.resolvedPackageMemberDeclsMap) {
                ctx.resolvedPackageMemberDeclsMap[packageName] = packageMap
            }
            for ((implicitPackageName, implicitPackageMap) in instance.resolvedImplicitPackageMemberDeclsMap) {
                ctx.resolvedImplicitPackageMemberDeclsMap[implicitPackageName] = implicitPackageMap
            }
            for ((importSpec, packageNamePair) in instance.resolvedImportPackageNameMap) {
                ctx.resolvedImportPackageNameMap[importSpec] = packageNamePair
            }
            for ((packageDeclName, packageDecl) in instance.resolvedPackageDeclMap) {
                ctx.resolvedPackageDeclMap[packageDeclName] = packageDecl
            }
            for ((cjoPackageName, packageMap) in instance.resolvedCjoPackageMemberDeclsMap) {
                ctx.resolvedCjoPackageMemberDeclsMap[cjoPackageName] = packageMap
            }
            for ((fileIndex, usedMacroDeclMap) in instance.resolvedUsedMacroDeclsMap) {
                ctx.resolvedUsedMacroDeclsMap[fileIndex] = usedMacroDeclMap
            }
        }
    }

    internal func BuildImportedExtendMap(): Unit {
        let extends = ArrayList<ExtendDecl>()
        if (let Some(manager) <- impl.importManager) {
            for (packageDecl in manager.GetAllImportedPackages(true)) {
                if (packageDecl.srcPackage.TestAttr(Attribute.IMPORTED)) {
                    IterateToplevelDecls(packageDecl.srcPackage, { decl: Decl =>
                        if (let Some(extendDecl) <- (decl as ExtendDecl)) {
                            extends.add(extendDecl)
                        }
                    })
                }
            }
        }
        TypeCheckExtendUpdateExtendMap(impl.typeManager, extends)
    }

    private func IsTypeDeclKind(kind: ASTKind): Bool {
        return kind == ASTKind.CLASS_DECL || kind == ASTKind.STRUCT_DECL || kind == ASTKind.ENUM_DECL ||
            kind == ASTKind.INTERFACE_DECL || kind == ASTKind.EXTEND_DECL || kind == ASTKind.BUILTIN_DECL
    }

    private func IsMemberDeclKind(kind: ASTKind): Bool {
        return kind == ASTKind.FUNC_DECL || kind == ASTKind.PROP_DECL || kind == ASTKind.VAR_DECL
    }

    private func GetTypeDecl(decl: Decl): Decl {
        if (let Some(extendDecl) <- (decl as ExtendDecl)) {
            if (let Some(extendedType) <- extendDecl.extendedType) {
                if (let Some(target) <- extendedType.GetTarget()) {
                    return GetRealTarget(target)
                }
                if (let Some(ty) <- extendedType.GetTy()) {
                    return impl.typeManager.GetDummyBuiltInDecl(ty)
                }
            }
        }
        return decl
    }

    private func GetTypeDeclOfMember(decl: Decl): Decl {
        if (let Some(outer) <- decl.outerDecl) {
            return GetTypeDecl(outer)
        }
        return decl
    }

    private func MemDecl2Sig(decl: Decl): MemSig {
        if (let Some(funcDecl) <- (decl as FuncDecl)) {
            let arity = if (funcDecl.TestAttr(Attribute.IMPORTED)) {
                UInt64(GetParamTys(funcDecl).size)
            } else if (let Some(body) <- funcDecl.funcBody) {
                if (!body.paramLists.isEmpty()) {
                    UInt64(body.paramLists[0].params.size)
                } else {
                    0u64
                }
            } else {
                0u64
            }
            // C++ src/Sema/PreCheck.cpp:1926-1936 MemDecl2Sig uses GetGeneric so enum constructors
            // inherit their parent enum's generic parameter list.
            let genArity = if (let Some(generic) <- funcDecl.GetGeneric()) {
                UInt64(generic.typeParameters.size)
            } else {
                0u64
            }
            return MemSig(funcDecl.identifier.Val(), false, arity, genArity)
        }
        return MemSig(decl.identifier.Val(), true, 0u64, 0u64)
    }

    internal func CollectDeclsWithMember(pkg: Package, ctx: ASTContext): Unit {
        ctx.mem2Decls.clear()
        ctx.subtypeDeclsMap.clear()
        let allTops = ArrayList<Decl>()
        let processedDecls = HashSet<Decl>()
        let collectDecl = { top: Decl =>
            if (processedDecls.add(top)) {
                if (IsTypeDeclKind(top.astKind)) {
                    allTops.add(top)
                }
                if (let Some(owner) <- (top as InheritableDecl)) { impl.typeManager.IndexLookupMembers(owner) }
                for (member in top.GetMemberDecls()) {
                    if (!IsMemberDeclKind(member.astKind)) {
                        continue
                    }
                    let sig = MemDecl2Sig(member)
                    let topDecl = GetTypeDeclOfMember(member)
                    ctx.AddMemDecl(sig, topDecl)
                    if (sig.genArity > 0u64) {
                        ctx.AddMemDecl(MemSig(sig.id, sig.isVarOrProp, sig.arity, 0u64), topDecl)
                    }
                }
            }
        }
        for (sym in impl.GetAllDecls(ctx)) {
            if (let Some(node) <- sym.node) {
                if (let Some(decl) <- (node as Decl)) {
                    collectDecl(decl)
                }
            }
        }
        if (let Some(manager) <- impl.importManager) {
            var includeGlobal = true
            for (file in pkg.files) {
                for (decl in manager.CollectUnseenImportedDecls(file, processedDecls, includeGlobal)) {
                    collectDecl(decl)
                }
                includeGlobal = false
            }
        }
        for (entry in impl.typeManager.builtinTyToExtendMap) {
            for (top in entry.extends) {
                collectDecl(top)
            }
        }
        for (top in allTops) {
            let realTop = GetTypeDecl(top)
            if (let Some(inheritable) <- (top as InheritableDecl)) {
                for (superDecl in inheritable.GetAllSuperDecls()) {
                    if (!ctx.subtypeDeclsMap.contains(superDecl)) {
                        ctx.subtypeDeclsMap[superDecl] = ArrayList<Decl>()
                    }
                    if (let Some(subtypes) <- ctx.subtypeDeclsMap.get(superDecl)) {
                        var foundSubtype = false
                        for (subtype in subtypes) {
                            if (SameDecl(subtype, realTop)) {
                                foundSubtype = true
                                break
                            }
                        }
                        if (!foundSubtype) {
                            subtypes.add(realTop)
                        }
                    }
                }
            }
        }
    }

    internal func BuildCurrentPackageExtendMap(ctx: ASTContext): Unit {
        let extends = ArrayList<ExtendDecl>()
        for (sym in impl.GetSymsByASTKind(ctx, ASTKind.EXTEND_DECL, order: SearchOrder.POS_ASC)) {
            if (let Some(node) <- sym.node) {
                if (let Some(extendDecl) <- (node as ExtendDecl)) {
                    StampCurrentExtendPackage(ctx, extendDecl)
                    extends.add(extendDecl)
                }
            }
        }
        if (let Some(diagValue) <- impl.diag) {
            let extendNodes = HashSet<Node>()
            for (extendDecl in extends) {
                PreCheckExtend(diagValue, impl.typeManager, ctx, extendDecl)
                extendNodes.add(extendDecl)
            }
            mpImpl.PrepareTypeCheck4CJMPExtension(
                impl.ci.getOrThrow(), impl.scopeManager, ctx, extendNodes)
            TypeCheckExtendUpdateExtendMap(impl.typeManager, extends)
            for (extendDecl in extends) {
                let _ = CheckDeclAttributesForDecl(extendDecl, diagValue, opts: GlobalOptions())
            }
            return
        }
        for (extendDecl in extends) {
            if (let Some(extendedType) <- extendDecl.extendedType) {
                if (let Some(extendedTy) <- extendedType.GetTy()) {
                    extendDecl.SetTy(extendedTy)
                }
            }
        }
        TypeCheckExtendUpdateExtendMap(impl.typeManager, extends)
    }

    private func StampCurrentExtendPackage(ctx: ASTContext, extendDecl: ExtendDecl): Unit {
        if (extendDecl.fullPackageName.isEmpty()) {
            extendDecl.fullPackageName = ctx.fullPackageName
        }
        for (member in extendDecl.members) {
            if (member.fullPackageName.isEmpty()) {
                member.fullPackageName = extendDecl.fullPackageName
            }
        }
    }
}
