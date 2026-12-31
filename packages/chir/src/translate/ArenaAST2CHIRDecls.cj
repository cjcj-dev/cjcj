package cjcj::chir.translate

import cjcj::chir.*
import cjcj::ast.IsExternalForeign
import cjcj::ast.MonoItem
import cjcj::sema.GenericInstantiation.InstantiationPolicy
import std.collection.*
import std.sort.*
import cjcj::ast.ASTKind
import cjcj::ast.AsmOperandKind as AstAsmOperandKind
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.ClassLikeDecl as AstClassLikeDecl
import cjcj::ast.Decl as AstDecl
import cjcj::ast.EnumDecl as AstEnumDecl
import cjcj::ast.ExtendDecl as AstExtendDecl
import cjcj::ast.GlobalAsmDecl as AstGlobalAsmDecl
import cjcj::ast.FuncDecl as AstFuncDecl
import cjcj::ast.Package as AstPackage
import cjcj::ast.PropDecl as AstPropDecl
import cjcj::ast.StructDecl as AstStructDecl
import cjcj::ast.VarDecl as AstVarDecl
import cjcj::utils.CJC_ASSERT

extend ArenaAST2CHIR {
    func CollectImportedDecls(node: AstPackage, instances: ArrayList<AstDecl>,
        genericImports: ArrayList<MonoItem>): Unit {
        currentPackageName = node.fullPackageName
        let mangledNameSet = HashSet<String>()
        let keptByMangledName = HashMap<String, AstDecl>()
        for (decl in instances) {
            if (let Some(genericDecl) <- decl.genericDecl) {
                if (let Some(curFile) <- genericDecl.curFile) {
                    if (let Some(curPackage) <- curFile.curPackage) {
                        if (curPackage.fullPackageName == node.fullPackageName) {
                            continue
                        }
                    }
                }
                if (let Some(genericFunc) <- (genericDecl as AstFuncDecl) &&
                    let Some(outer) <- genericFunc.outerDecl && outer is AstFuncDecl) {
                    continue
                }
            }
            if (decl.astKind != ASTKind.EXTEND_DECL) {
                if (mangledNameSet.contains(decl.mangledName)) {
                    // Instantiations of distinct generic overloads that share one mangled name (e.g. the plain and
                    // the exclave `@local?` acquireArrayRawData<Byte>) are one symbol; the call sites still refer to
                    // their own instantiated decl, so it must resolve to the kept decl's CHIR value.
                    if (let Some(kept) <- keptByMangledName.get(decl.mangledName)) {
                        if (kept != decl) { duplicateInstantiatedDecls.add((decl, kept)) }
                    }
                    continue
                }
                mangledNameSet.add(decl.mangledName)
                keptByMangledName[decl.mangledName] = decl
            }
            CollectDecls(decl, instantiated: true)
        }
        if (let Some(registry) <- mono) {
            // Keep instances required even at O0 (e.g. const evaluation). Optional
            // specializations must obey the same link boundary as ordinary inlining.
            let required = InstantiationPolicy()
            for (item in registry.catalog.funcItems) {
                let decl = RequireFuncDecl(item.genericDecl)
                if (decl.TestAttr(AstAttribute.IMPORTED) && !registry.IsNestedLambda(item) &&
                    !decl.TestAttr(AstAttribute.ENUM_CONSTRUCTOR)) {
                    if ((item.isConst || !required.RequireInstantiation(decl)) && !CanImportMonoItem(item, decl)) {
                        genericImports.add(item)
                    }
                    CollectImportedFuncDeclAndDesugarParams(decl)
                }
            }
        }
        for (importedPackage in importedPackages) {
            if (importedPackage.fullPackageName == node.fullPackageName) {
                continue
            }
            for (file in importedPackage.files) {
                for (decl in file.decls) {
                    CollectImportedDeclUsedInCurPkg(decl)
                }
                for (decl in file.exportedInternalDecls) {
                    CollectImportedDeclUsedInCurPkg(decl)
                }
            }
        }
    }

    func CollectDeclsInCurPkg(node: AstPackage): Unit {
        for (file in node.files) {
            pkgFiles.add(file)
            for (decl in file.decls) {
                CollectDecls(decl, instantiated: false)
            }
        }
    }

    func CollectDeclToList(decl: AstDecl, astNodes: ArrayList<AstDecl>,
        astNodeSet: HashSet<AstDecl>): Unit {
        if (allTopLevelNodeSet.add(decl)) {
            allTopLevelNodes.add(decl)
        }
        if (astNodeSet.add(decl)) {
            astNodes.add(decl)
        }
    }

    private func CollectImportedDeclUsedInCurPkg(decl: AstDecl): Unit {
        if (decl.TestAttr(AstAttribute.INTRINSIC)) {
            return
        }
        if (decl.TestAttr(AstAttribute.IMPORTED) && !decl.isUsedImports) {
            return
        }
        if (decl.TestAttr(AstAttribute.GENERIC) ||
            (decl.outerDecl?.TestAttr(AstAttribute.GENERIC) ?? false)) {
            CollectImportedGenericDecl(decl)
            return
        }
        if (decl.IsNominalDecl()) {
            CollectDeclToList(decl, importedNominalDecls, importedNominalDeclSet)
            for (member in decl.GetMemberDecls()) {
                CollectImportedDeclUsedInCurPkg(member)
            }
            return
        }
        if (let Some(funcDecl) <- (decl as AstFuncDecl)) {
            CollectImportedFuncDeclAndDesugarParams(funcDecl)
            return
        }
        if (let Some(propDecl) <- (decl as AstPropDecl)) {
            CollectImportedPropDecl(propDecl)
            return
        }
        if (let Some(varDecl) <- (decl as AstVarDecl)) {
            if (varDecl.TestAnyAttr(AstAttribute.GLOBAL, AstAttribute.STATIC)) {
                CollectImportedGlobalOrStaticVarDecl(varDecl)
            }
        }
    }

    private func CollectImportedGenericDecl(decl: AstDecl): Unit {
        if (let Some(funcDecl) <- (decl as AstFuncDecl)) {
            CollectImportedFuncDeclAndDesugarParams(funcDecl)
            return
        }
        if (decl.IsNominalDecl()) {
            CollectDeclToList(decl, importedNominalDecls, importedNominalDeclSet)
            for (member in decl.GetMemberDecls()) {
                CollectImportedGenericDecl(member)
            }
            return
        }
        if (let Some(propDecl) <- (decl as AstPropDecl)) {
            CollectImportedPropDecl(propDecl)
            return
        }
        if (let Some(varDecl) <- (decl as AstVarDecl)) {
            if (varDecl.TestAttr(AstAttribute.STATIC)) {
                CollectImportedGlobalOrStaticVarDecl(varDecl)
            }
        }
    }

    private func CollectImportedFuncDeclAndDesugarParams(funcDecl: AstFuncDecl): Unit {
        if (let Some(outer) <- funcDecl.outerDecl) {
            if (outer.IsNominalDecl()) {
                CollectDeclToList(outer, importedNominalDecls, importedNominalDeclSet)
            }
        }
        CollectImportedFuncDecl(funcDecl)
        // A default parameter function is also reached as a member of its own, so it must be classified by itself:
        // following the owner's choice would put it in both lists and declare it twice.
        if (let Some(body) <- funcDecl.funcBody) {
            if (!body.paramLists.isEmpty()) {
                for (param in body.paramLists[0].params) {
                    if (let Some(desugarDecl) <- param.desugarDecl) { CollectImportedFuncDecl(desugarDecl) }
                }
            }
        }
    }

    private func CollectImportedFuncDecl(funcDecl: AstFuncDecl): Unit {
        if (NeedsImportedFunctionBody(funcDecl)) {
            CollectDeclToList(funcDecl, globalAndMemberFuncs, globalAndMemberFuncSet)
        } else {
            CollectDeclToList(funcDecl, importedGlobalAndMemberFuncs, importedGlobalAndMemberFuncSet)
        }
    }

    private func CollectImportedPropDecl(propDecl: AstPropDecl): Unit {
        for (getter in propDecl.getters) {
            CollectImportedFuncDeclAndDesugarParams(getter)
        }
        for (setter in propDecl.setters) {
            CollectImportedFuncDeclAndDesugarParams(setter)
        }
    }

    private func CollectImportedGlobalOrStaticVarDecl(varDecl: AstVarDecl): Unit {
        if (IsSrcCodeImportedGlobalDecl(varDecl)) {
            CollectDeclToList(varDecl, globalAndStaticVars, globalAndStaticVarSet)
            return
        }
        CollectDeclToList(varDecl, importedGlobalAndStaticVars, importedGlobalAndStaticVarSet)
    }

    func CollectDecls(decl: AstDecl, instantiated!: Bool): Unit {
        match (decl.astKind) {
            case ASTKind.STRUCT_DECL =>
                if (decl.TestAttr(AstAttribute.GENERIC)) {
                    CollectInstantiatedDecls(decl)
                }
                CollectDeclsFromStructDecl(RequireStructDecl(decl))
                CollectNominalDecl(decl, instantiated)
            case ASTKind.CLASS_DECL =>
                if (decl.TestAttr(AstAttribute.GENERIC)) {
                    CollectInstantiatedDecls(decl)
                }
                CollectDeclsFromClassLikeDecl(RequireClassLikeDecl(decl))
                CollectNominalDecl(decl, instantiated)
            case ASTKind.INTERFACE_DECL =>
                if (decl.TestAttr(AstAttribute.GENERIC)) {
                    CollectInstantiatedDecls(decl)
                }
                CollectDeclsFromClassLikeDecl(RequireClassLikeDecl(decl))
                CollectNominalDecl(decl, instantiated)
            case ASTKind.ENUM_DECL =>
                if (decl.TestAttr(AstAttribute.GENERIC)) {
                    CollectInstantiatedDecls(decl)
                }
                CollectDeclsFromEnumDecl(RequireEnumDecl(decl))
                CollectNominalDecl(decl, instantiated)
            case ASTKind.EXTEND_DECL =>
                if (decl.TestAttr(AstAttribute.GENERIC)) {
                    CollectInstantiatedDecls(decl)
                }
                CollectDeclsFromExtendDecl(RequireExtendDecl(decl))
                CollectNominalDecl(decl, instantiated)
            case ASTKind.FUNC_DECL =>
                CollectFuncDecl(RequireFuncDecl(decl))
            case ASTKind.MAIN_DECL =>
                CollectDesugarDecl(decl)
            case ASTKind.MACRO_DECL =>
                CollectDesugarDecl(decl)
            case ASTKind.PROP_DECL =>
                CollectMemberDecl(decl)
            case ASTKind.VAR_DECL =>
                CollectVarandVarwithpatternDecl(decl)
            case ASTKind.VAR_WITH_PATTERN_DECL =>
                CollectVarandVarwithpatternDecl(decl)
            case ASTKind.GLOBAL_ASM_DECL =>
                if (let Some(gasm) <- (decl as AstGlobalAsmDecl)) {
                    if (!gasm.loweredAsm.isEmpty()) {
                        arena.moduleInlineAsms.add(gasm.loweredAsm)
                    }
                    for (op in gasm.operands) {
                        if (op.kind == AstAsmOperandKind.SYM && let Some(symName) <- op.symMangledName) {
                            if (!symName.isEmpty()) {
                                arena.moduleInlineAsmSymbols.add(symName)
                            }
                        }
                    }
                }
            case _ => ()
        }
    }

    private func CollectNominalDecl(decl: AstDecl, instantiated: Bool): Unit {
        if (instantiated) {
            CollectDeclToList(decl, importedGenericInstantiatedNominalDecls,
                importedGenericInstantiatedNominalDeclSet)
            return
        }
        if (decl.TestAttr(AstAttribute.GENERIC)) {
            CollectDeclToList(decl, genericNominalDecls, genericNominalDeclSet)
            return
        }
        CollectDeclToList(decl, nominalDecls, nominalDeclSet)
    }

    private func CollectDeclsFromEnumDecl(enumDecl: AstEnumDecl): Unit {
        for (member in enumDecl.members) {
            CollectMemberDecl(member)
        }
    }

    private func CollectDeclsFromClassLikeDecl(classLikeDecl: AstClassLikeDecl): Unit {
        for (member in classLikeDecl.GetMemberDecls()) {
            if (member.astKind == ASTKind.VAR_DECL && !member.TestAttr(AstAttribute.STATIC)) {
                continue
            }
            CollectMemberDecl(member)
        }
    }

    private func CollectDeclsFromStructDecl(structDecl: AstStructDecl): Unit {
        for (member in structDecl.GetMemberDecls()) {
            if (member.astKind == ASTKind.VAR_DECL && !member.TestAttr(AstAttribute.STATIC)) {
                continue
            }
            CollectMemberDecl(member)
        }
    }

    private func CollectDeclsFromExtendDecl(extendDecl: AstExtendDecl): Unit {
        for (member in extendDecl.members) {
            CollectMemberDecl(member)
        }
    }

    private func CollectMemberDecl(decl: AstDecl): Unit {
        if (let Some(funcDecl) <- (decl as AstFuncDecl)) {
            CollectFuncDecl(funcDecl)
            return
        }
        if (let Some(propDecl) <- (decl as AstPropDecl)) {
            for (getter in propDecl.getters) {
                CollectFuncDecl(getter)
            }
            for (setter in propDecl.setters) {
                CollectFuncDecl(setter)
            }
            return
        }
        if (let Some(varDecl) <- (decl as AstVarDecl)) {
            if (varDecl.TestAttr(AstAttribute.STATIC)) {
                CollectDeclToList(varDecl, globalAndStaticVars, globalAndStaticVarSet)
            }
        }
    }

    private func CollectInstantiatedDecls(decl: AstDecl): Unit {
        if (usesMono) { return }
        CJC_ASSERT(decl.TestAttr(AstAttribute.GENERIC))
        let curFile = RequireFile(decl)
        let curPackage = curFile.curPackage ?? throw IllegalStateException("instantiated declaration has no package")
        if (curPackage.fullPackageName != arena.name) {
            return
        }
        let lookup = clonesOf ?? return
        let instantiatedDecls = ArrayList<AstDecl>()
        let instantiatedDeclIds = HashSet<Int64>()
        for (instantiatedDecl in lookup(decl)) {
            if (!instantiatedDeclIds.contains(instantiatedDecl.objectId)) {
                instantiatedDeclIds.add(instantiatedDecl.objectId)
                instantiatedDecls.add(instantiatedDecl)
            }
        }

        sort(instantiatedDecls, by: { left: AstDecl, right: AstDecl =>
            CJC_ASSERT(left.mangledName != right.mangledName)
            if (left.mangledName < right.mangledName) {
                Ordering.LT
            } else if (left.mangledName > right.mangledName) {
                Ordering.GT
            } else {
                Ordering.EQ
            }
        })
        for (instance in instantiatedDecls) {
            CollectDecls(instance, instantiated: false)
        }
    }

    private func CollectFuncDecl(funcDecl: AstFuncDecl): Unit {
        if (funcDecl.TestAttr(AstAttribute.INTRINSIC)) {
            return
        }
        if (IsExternalForeign(funcDecl)) {
            CollectDeclToList(funcDecl, foreignFuncs, foreignFuncSet)
            return
        }
        if (funcDecl.TestAttr(AstAttribute.GENERIC)) {
            CollectInstantiatedDecls(funcDecl)
        }
        CollectDeclToList(funcDecl, globalAndMemberFuncs, globalAndMemberFuncSet)
        CollectDesugaredDefaultParams(funcDecl, globalAndMemberFuncs, globalAndMemberFuncSet)
    }

    private func CollectDesugarDecl(decl: AstDecl): Unit {
        if (decl.astKind == ASTKind.MAIN_DECL) {
            // The desugarDecl has the attribute MAIN_ENTRY.
            if (let Some(desugared) <- decl.GetDesugarDecl()) {
                CollectFuncDecl(desugared)
            }
            return
        }
        if (decl.astKind == ASTKind.MACRO_DECL) {
            // The desugarDecl has the attribute MACRO_FUNC.
            if (let Some(desugared) <- decl.GetDesugarDecl()) {
                CollectFuncDecl(desugared)
            }
        }
    }

    private func CollectDesugaredDefaultParams(funcDecl: AstFuncDecl, list: ArrayList<AstDecl>,
        listSet: HashSet<AstDecl>): Unit {
        if (let Some(body) <- funcDecl.funcBody) {
            if (!body.paramLists.isEmpty()) {
                for (param in body.paramLists[0].params) {
                    if (let Some(desugarDecl) <- param.desugarDecl) {
                        CollectDeclToList(desugarDecl, list, listSet)
                    }
                }
            }
        }
    }

    private func CollectVarandVarwithpatternDecl(decl: AstDecl): Unit {
        CollectDeclToList(decl, globalAndStaticVars, globalAndStaticVarSet)
    }

    func AliasDuplicateInstantiatedDecls(): Unit {
        for ((dup, kept) in duplicateInstantiatedDecls) {
            if (let Some(_) <- globalCache.TryGet(dup)) {
                continue
            }
            if (let Some(value) <- globalCache.TryGet(kept)) {
                globalCache.Set(dup, value)
            }
        }
    }
}
