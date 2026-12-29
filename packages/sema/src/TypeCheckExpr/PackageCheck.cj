package cjcj::sema.TypeCheckExpr

import std.collection.*
import std.sync.AtomicInt64
import cjcj::ast.*
import cjcj::sema.Interop.{arktsSupportRefs, IsArkTSWrapperDesugarReturn}
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DEFAULT_POSITION as BasicDefaultPosition
import cjcj::basic.DiagnosticEngine as BodyDiagnosticEngine
import cjcj::basic.Diagnostic
import cjcj::option.GlobalOptions as OptionGlobalOptions
import cjcj::sema.*
import cjcj::sema.Desugar.*
import cjcj::sema.Desugar.AfterTypeCheck.*
import cjcj::sema.FFI.*
import cjcj::sema.InheritanceChecker.*
import cjcj::sema.LegalityOfUsage.*
import cjcj::sema.NativeFFI.*
import cjcj::sema.NativeFFI.ObjC.PrepareTypeCheck as PrepareObjCInteropTypeCheck
import cjcj::sema.NativeFFI.Java.BeforeTypeCheck.PrepareTypeCheck as PrepareJavaInteropTypeCheck
import cjcj::sema.Plugin.PluginCustomAnnoChecker
import cjcj::utils.AST_PACKAGE_NAME as UTILS_AST_PACKAGE_NAME
import cjcj::utils.CFUNC_NAME
import cjcj::utils.CORE_PACKAGE_NAME as UTILS_CORE_PACKAGE_NAME
import cjcj::utils.CPOINTER_NAME
import cjcj::utils.CSTRING_NAME
import cjcj::utils.CTYPE_NAME as UtilsCTypeName
import cjcj::utils.FreeIdleMemoryToOS
import cjcj::utils.{TaskQueue, TaskResult}
import cjcj::utils.MACRO_OBJECT_NAME
import cjcj::utils.ProfileRecorder
import cjcj::utils.RAW_ARRAY_NAME
import cjcj::utils.STANDARD_LIBS
import cjcj::utils.VARRAY_NAME

private let SPECIAL_EXPORTED_FUNCS = HashMap<String, HashSet<String>>([
    (UTILS_CORE_PACKAGE_NAME, HashSet<String>([
        "arrayInitByCollection", "arrayInitByFunction", "composition", "handleException", "reportResetFailureV1",
        "createOverflowExceptionMsg", "createArithmeticExceptionMsg", "getCommandLineArgs"
    ])),
    (UTILS_AST_PACKAGE_NAME, HashSet<String>([
        MACRO_OBJECT_NAME, "refreshTokensPosition", "refreshPos", "unsafePointerCastFromUint8Array",
        "transformTokens"
    ]))
])

// C++ src/Sema/TypeChecker.cpp:1884-1905.
private func MarkImplicitUsedFunctions(pkg: Package): Unit {
    try (recorder = ProfileRecorder("Post TypeCheck", "MarkImplicitUsedFunctions")) {
        if (let None <- SPECIAL_EXPORTED_FUNCS.get(pkg.fullPackageName)) {
            return
        }
        let implicitUsedFunctions = SPECIAL_EXPORTED_FUNCS.get(pkg.fullPackageName).getOrThrow()
        IterateToplevelDecls(pkg, { decl: Decl =>
            if (implicitUsedFunctions.contains(decl.identifier.Val())) {
                decl.EnableAttr(Attribute.IMPLICIT_USED)
            }
        })
    }
}

private func replaceTypeAliasInNode(typeManager: TypeManager, node: Node): Unit {
    let walker = Walker(node, visitPre: { current: Node =>
        if (current.astKind != ASTKind.TYPE_ALIAS_DECL && Ty.IsTyCorrect(current.GetTy())) {
            let ty = current.GetTy().getOrThrow()
            if (ty.HasAliasTy()) {
                current.SetTy(typeManager.SubstituteTypeAliasInTy(ty))
            }
        }
        VisitAction.WALK_CHILDREN
    })
    let _ = walker.Walk()
}

private func substituteImportedTypeAliasTy(typeManager: TypeManager, packageDecls: ArrayList<PackageDecl>,
    checkedPackages: HashSet<String>): Unit {
    let seen = HashSet<String>()
    for (packageDecl in packageDecls) {
        let pkg = packageDecl.srcPackage
        if (seen.contains(pkg.fullPackageName)) {
            continue
        }
        seen.add(pkg.fullPackageName)
        if (pkg.importedAliasesNormalized && !checkedPackages.contains(pkg.fullPackageName)) { continue }
        for (file in pkg.files) {
            replaceTypeAliasInNode(typeManager, file)
        }
    }
}

private let IMPLICIT_USED_CORE_DECL_NAMES: Array<String> = [
    "CJ_CORE_ExecAtexitCallbacks",
    "getCommandLineArgs",
    "eprintln",
    "handleException",
    "reportResetFailureV1",
    "OutOfMemoryError",
    "Error",
    "Exception",
    "IndexOutOfBoundsException",
    "NegativeArraySizeException",
    "createOverflowExceptionMsg",
    "createArithmeticExceptionMsg",
    "SpawnException",
    "Thread"
]

private func appendCoreImplicitDeclsFromMap(instance: CompilerInstance, name: String, out: ArrayList<Decl>): Bool {
    var found = false
    if (let Some(packageMap) <- instance.resolvedPackageMemberDeclsMap.get("std.core")) {
        if (let Some(decls) <- packageMap.get(name)) {
            for (decl in decls) {
                if (decl.identifier.Val() == name) {
                    out.add(decl)
                    found = true
                }
            }
        }
    }
    if (let Some(implicitMap) <- instance.resolvedImplicitPackageMemberDeclsMap.get("std.core")) {
        if (let Some(decl) <- implicitMap.get(name)) {
            if (decl.identifier.Val() == name) {
                out.add(decl)
                found = true
            }
        }
    }
    return found
}

private func appendCoreImplicitDeclsFromPackages(packageDecls: ArrayList<PackageDecl>, name: String,
    out: ArrayList<Decl>): Unit {
    for (packageDecl in packageDecls) {
        let pkg = packageDecl.srcPackage
        if (pkg.fullPackageName != "std.core") {
            continue
        }
        for (file in pkg.files) {
            for (decl in file.decls) {
                if (decl.identifier.Val() == name) {
                    out.add(decl)
                }
            }
            for (decl in file.exportedInternalDecls) {
                if (decl.identifier.Val() == name) {
                    out.add(decl)
                }
            }
        }
    }
}

extend TypeCheckerImpl {
    // C++ src/Sema/InheritanceChecker/StructInheritanceChecker.cpp:284-295.
    internal func CheckInheritance(pkg: Package): Unit {
        let checker = StructInheritanceChecker(
            diag.getOrThrow(), typeManager, pkg, importManager.getOrThrow(),
            opts: ci.getOrThrow().globalOptions)
        checker.Check()

    }
}

extend TypeChecker {
    public func PerformDesugarAfterSema(pkgs: ArrayList<Package>): Unit {
        let tyVarScope = BeginTyVarScope(impl.typeManager)
        try {
            let instance = impl.ci.getOrThrow()
            let options = instance.globalOptions
            let manager = impl.importManager.getOrThrow()
            let jobs = if (options.codegenDebugMode) { 1 } else { Int64(options.GetJobs()) }
            for (pkg in pkgs) {
                let ctx = instance.GetASTContextByPackage(Some(pkg)).getOrThrow()
                PerformDesugarAfterTypeCheck(impl.typeManager, manager, instance.mangler,
                    pkg, context: Some(ctx), options: options,
                    synthesizer: Some({ synCtx: ASTContext, pos: SynPos, node: Node =>
                        SynthesizeWithoutRecover(synCtx, pos, node)
                    }), callChecker: Some({ checkCtx: ASTContext, target: Ty, call: CallExpr =>
                        ChkCallExpr(checkCtx, Some(target), call)
                    }), diag: impl.diag)
                ExternDesugaring(impl, ctx).Run(pkg)
                AddOptionBox(impl.typeManager, pkg, jobs: jobs)
            }
            if (options.enIncrementalCompilation) {
                instance.CacheSemaUsage(GetSemanticUsage(impl.typeManager, pkgs))
            }
            impl.GenerateMainInvoke()
            CheckInlineFunctions(instance.GetPackages())
            for (pkg in pkgs) {
                AnalyzeFunctionLinkage(pkg, options, impl.diag.getOrThrow())
            }
            if ((let Some(diagValue) <- impl.diag) && diagValue.GetErrorCount() == 0u64 && !options.compileCjd) {
                for (pkg in pkgs) {
                    CheckDesugarInvariants(pkg, diagValue, impl.typeManager, jobs, { part, diag, tm =>
                        CheckPostTypeCheckInvariants(part, diag, tm, phase: "post-desugar")
                    })
                }
            }
            let saveFileWithAbsPath = options.enableCompileDebug || options.enableCoverage
            for (pkg in pkgs) {
                let saveAbsPath = if (STANDARD_LIBS.contains(pkg.fullPackageName)) {
                    options.enableCoverage
                } else {
                    saveFileWithAbsPath
                }
                manager.ExportDeclsWithContent(saveAbsPath, pkg)
            }
            if (options.enableCompileDebug || options.displayLineInfo) {
                UpdatePosForMacroExpandedNodes(pkgs)
            }
        } finally {
            EndTyVarScope(tyVarScope)
            impl.typeManager.ReleasePairQueryCaches()
            FreeIdleMemoryToOS(phase: "post-desugar")
        }
    }

    public func SetOverflowStrategy(pkgs: ArrayList<Package>): Unit {
        var optionStrategy = OverflowStrategy.THROWING
        var jobs: Int64 = 1
        if (let Some(instance) <- impl.ci) {
            optionStrategy = instance.globalOptions.overflowStrategy
            jobs = if (instance.globalOptions.codegenDebugMode) { 1 } else { Int64(instance.globalOptions.GetJobs()) }
        }
        SetOverflowStrategyForPackages(pkgs, optionStrategy, jobs: jobs)
    }

    public func CheckInlineFunctions(pkgs: ArrayList<Package>): Unit {
        var options = OptionGlobalOptions()
        if (let Some(instance) <- impl.ci) {
            options = instance.globalOptions
        }
        CheckInlineFunctionsForPackages(pkgs, options)
    }

    public func CheckUnusedImportSpec(pkg: Package): ArrayList<UnusedImportFinding> {
        return CollectUnusedImports(pkg, impl.importManager.getOrThrow())
    }

    public func CheckAllDeclAttributes(pkg: Package): ArrayList<DeclAttributeIssue> {
        return CheckDeclAttributesForPackage(pkg, impl.diag.getOrThrow(), opts: GlobalOptions())
    }

    internal func PreTypeCheck(pkgs: ArrayList<Package>): ArrayList<ASTContext> {
        contexts.clear()
        if (let Some(instance) <- impl.ci) {
            instance.pkgCtxMap.clear()
            IndexPackageDecls(instance.packageDecls)
        }
        for (pkg in pkgs) {
            let ctx = ASTContext(pkg)
            contexts.add(ctx)
            if (let Some(instance) <- impl.ci) {
                instance.pkgCtxMap[pkg] = ctx
            }
        }
        BeginInteropTypeCheck(impl.ci?.globalOptions ?? OptionGlobalOptions())
        for (ctx in contexts) {
            if (let Some(pkg) <- contextPackage(ctx)) {
                PrepareTypeCheck(ctx, pkg)
            }
        }
        PreCheck(contexts)
        BuildImportedExtendMap()
        for (ctx in contexts) {
            BuildCurrentPackageExtendMap(ctx)
        }
        impl.typeManager.PrepareExtendLookupOrder()
        for (ctx in contexts) {
            mpImpl.UpdateSpecificMemberGenericTy(ctx,
                { currentCtx: ASTContext, kind: ASTKind => impl.GetSymsByASTKind(currentCtx, kind) })
        }
        for (ctx in contexts) {
            if (let Some(pkg) <- contextPackage(ctx)) {
                // C++ src/Sema/PreCheck.cpp:1281-1321,1842-1854 checks nominal declarations after
                // BuildExtendMap and UpdateSpecificMemberGenericTy, before assumptions are collected.
                for (sym in impl.GetAllStructDecls(ctx)) {
                    if (let Some(node) <- sym.node) {
                        if ((node.astKind == ASTKind.CLASS_DECL || node.astKind == ASTKind.INTERFACE_DECL) &&
                            (let Some(inheritableDecl) <- (node as InheritableDecl))) {
                            impl.CheckDupInterfaceInStructDecl(inheritableDecl)
                            impl.CheckInheritanceCycleDFS(ctx, inheritableDecl, ArrayList<Decl>())
                        } else if ((node.astKind == ASTKind.STRUCT_DECL || node.astKind == ASTKind.ENUM_DECL) &&
                            (let Some(inheritableDecl) <- (node as InheritableDecl))) {
                            impl.CheckDupInterfaceInStructDecl(inheritableDecl)
                            MarkInvalidInheritanceForNonClassLike(inheritableDecl)
                        }
                    }
                }
                AddSuperClassObjectForClassDecl(ctx, pkg, impl.diag.getOrThrow(), impl.importManager)
                impl.AddSuperInterfaceForClassLikeDecl(ctx)
                impl.CollectAndCheckAssumption(ctx)
            }
        }
        for (ctx in contexts) {
            impl.CheckExtendRules(ctx)
        }
        // C++ src/Sema/PreCheck.cpp:1839-1857 checks function redefinition only after the complete
        // BuildExtendMap -> UpdateSpecificMemberGenericTy -> inheritance/assumption -> CheckExtendRules sequence.
        for (ctx in contexts) {
            if (let Some(pkg) <- contextPackage(ctx)) {
                if (let Some(diagValue) <- impl.diag) {
                    PreCheckFuncRedefinition(pkg, impl.GetSymsByASTKind(ctx, ASTKind.FUNC_DECL), diagValue,
                        impl.typeManager)
                }
            }
        }
        // C++ src/Sema/PreCheck.cpp:2028-2035 runs this only after every PreCheckUsage phase.
        impl.PreCheckAllExtendInterface()
        CheckCHIRClassDependencies()
        UpdateAnyTy()
        UpdateCTypeTy()
        for (ctx in contexts) {
            if (let Some(pkg) <- contextPackage(ctx)) {
                CollectDeclsWithMember(pkg, ctx)
            }
        }
        for (pkg in pkgs) {
            mpImpl.MatchSpecificWithCommon(pkg)
            mpImpl.CheckNotAllowedAnnotations(pkg)
        }
        return contexts
    }

    private func PrepareTypeCheck(ctx: ASTContext, pkg: Package): Unit {
        PrepareInteropDeclarations(pkg, impl.diag.getOrThrow())
        ctx.Reset()
        ctx.curPackage = pkg
        ctx.fullPackageName = pkg.fullPackageName
        CheckPrimaryCtorBeforeMerge(pkg)
        mpImpl.PrepareTypeCheck4CJMP(pkg)
        // C++ src/Sema/TypeChecker.cpp:2087-2092.
        try (recorder = ProfileRecorder("PrepareTypeCheck", "InteropPrepare")) {
            PrepareJavaInteropTypeCheck(pkg, impl.importManager.getOrThrow(), impl.typeManager)
            PrepareObjCInteropTypeCheck(pkg, impl.importManager.getOrThrow(), impl.typeManager)
            PrepareInteropTypes(impl, pkg)
        }
        SeedImportedPackageDecls(ctx)
        AddDefaultFunction(pkg)
        if (pkg.fullPackageName == UTILS_CORE_PACKAGE_NAME && !pkg.files.isEmpty() &&
            !pkg.TestAttr(Attribute.IMPORTED)) {
            if (!HasSourceBuiltInDecl(pkg, BuiltInType.ARRAY)) {
                AddBuiltInArrayDecl(pkg)
            }
            if (!HasSourceBuiltInDecl(pkg, BuiltInType.VARRAY)) {
                AddBuiltInVArrayDecl(pkg)
            }
            if (!HasSourceBuiltInDecl(pkg, BuiltInType.POINTER)) {
                AddBuiltInPointerDecl(pkg)
            }
            if (!HasSourceBuiltInDecl(pkg, BuiltInType.CFUNC)) {
                AddBuiltinCFuncDecl(pkg)
            }
            if (!HasSourceBuiltInDecl(pkg, BuiltInType.CSTRING)) {
                AddBuiltInCStringDecl(pkg)
            }
        }
        AddDefaultParamFunctions(pkg)
        let enableMacroInLSP = if (let Some(instance) <- impl.ci) { instance.globalOptions.enableMacroInLSP } else { false }
        Collector(scopeManager: impl.scopeManager, enableMacroInLsp: enableMacroInLSP).
            BuildSymbolTable(ctx, pkg, impl.diag, buildTrie: false)
        MarkOutermostBinaryExpressions(pkg)
        AddCurFile(pkg)
        MarkParamWithInitialValue(pkg)
        impl.WarmupCache(ctx)
    }

    private func HasSourceBuiltInDecl(pkg: Package, builtinType: BuiltInType): Bool {
        for (file in pkg.files) {
            for (decl in file.decls) {
                if (let Some(builtin) <- (decl as BuiltInDecl)) {
                    if (!builtin.TestAttr(Attribute.IMPORTED) && builtin.IsType(builtinType)) {
                        return true
                    }
                }
            }
        }
        return false
    }

    private func AddBuiltInArrayDecl(pkg: Package): Unit {
        let builtInDecl = BuiltInDecl(BuiltInType.ARRAY)
        builtInDecl.identifier = SrcIdentifier(RAW_ARRAY_NAME)
        let generic = Generic()
        let typeParameter = GenericParamDecl()
        typeParameter.identifier = SrcIdentifier("T")
        typeParameter.outerDecl = builtInDecl
        generic.typeParameters.add(typeParameter)
        builtInDecl.generic = generic
        builtInDecl.EnableAttr(Attribute.GLOBAL)
        builtInDecl.EnableAttr(Attribute.GENERIC)
        CopyFileID(builtInDecl, pkg.files[0])
        pkg.files[0].decls.add(builtInDecl)
    }

    private func AddBuiltInPointerDecl(pkg: Package): Unit {
        let builtInDecl = BuiltInDecl(BuiltInType.POINTER)
        builtInDecl.identifier = SrcIdentifier(CPOINTER_NAME)
        let generic = Generic()
        let typeParameter = GenericParamDecl()
        typeParameter.identifier = SrcIdentifier("T")
        typeParameter.outerDecl = builtInDecl
        generic.typeParameters.add(typeParameter)
        generic.genericConstraints.add(CreateConstraintForFFI(UtilsCTypeName))
        builtInDecl.generic = generic
        builtInDecl.EnableAttr(Attribute.PUBLIC)
        builtInDecl.EnableAttr(Attribute.GLOBAL)
        builtInDecl.EnableAttr(Attribute.GENERIC)
        CopyFileID(builtInDecl, pkg.files[0])
        pkg.files[0].decls.add(builtInDecl)
    }

    private func AddBuiltInCStringDecl(pkg: Package): Unit {
        let builtInDecl = BuiltInDecl(BuiltInType.CSTRING)
        builtInDecl.identifier = SrcIdentifier(CSTRING_NAME)
        builtInDecl.generic = None
        builtInDecl.EnableAttr(Attribute.PUBLIC)
        builtInDecl.EnableAttr(Attribute.GLOBAL)
        CopyFileID(builtInDecl, pkg.files[0])
        pkg.files[0].decls.add(builtInDecl)
    }

    private func AddBuiltInVArrayDecl(pkg: Package): Unit {
        let builtInDecl = BuiltInDecl(BuiltInType.VARRAY)
        builtInDecl.identifier = SrcIdentifier(VARRAY_NAME)
        let generic = Generic()
        let typeParameter = GenericParamDecl()
        typeParameter.identifier = SrcIdentifier("T")
        typeParameter.outerDecl = builtInDecl
        generic.typeParameters.add(typeParameter)
        builtInDecl.generic = generic
        builtInDecl.EnableAttr(Attribute.GLOBAL)
        builtInDecl.EnableAttr(Attribute.PUBLIC)
        builtInDecl.EnableAttr(Attribute.GENERIC)
        CopyFileID(builtInDecl, pkg.files[0])
        pkg.files[0].decls.add(builtInDecl)
    }

    private func AddBuiltinCFuncDecl(pkg: Package): Unit {
        let builtInDecl = BuiltInDecl(BuiltInType.CFUNC)
        builtInDecl.identifier = SrcIdentifier(CFUNC_NAME)
        let generic = Generic()
        let typeParameter = GenericParamDecl()
        typeParameter.identifier = SrcIdentifier("T")
        typeParameter.outerDecl = builtInDecl
        generic.typeParameters.add(typeParameter)
        builtInDecl.generic = generic
        builtInDecl.EnableAttr(Attribute.GLOBAL)
        builtInDecl.EnableAttr(Attribute.PUBLIC)
        builtInDecl.EnableAttr(Attribute.GENERIC)
        CopyFileID(builtInDecl, pkg.files[0])
        pkg.files[0].decls.add(builtInDecl)
    }

    private func PreCheck(activeContexts: ArrayList<ASTContext>): Unit {
        arktsSupportRefs.clear()
        let enableMacroInLSP = if (let Some(instance) <- impl.ci) { instance.globalOptions.enableMacroInLSP } else { false }
        for (ctx in activeContexts) {
            if (let Some(pkg) <- contextPackage(ctx)) {
                if (let Some(diagValue) <- impl.diag) {
                    CheckRedefinition(ctx, pkg, diagValue, enableMacroInLSP: enableMacroInLSP)
                }
            }
        }
        // C++ src/Sema/PreCheck.cpp:2014-2019 resolves declarations for every context before FFI annotations.
        for (ctx in activeContexts) {
            impl.ResolveDecls(ctx)
        }
        let aliasesResolved = LowerInteropDeclarations(impl, activeContexts, { fd => GetSingleParamFunc(fd) })
        for (ctx in activeContexts) {
            if (let Some(pkg) <- contextPackage(ctx)) {
                if (let Some(diagValue) <- impl.diag) {
                    PreCheckAnnoForFFI(pkg, diagValue)
                } else {
                    PreCheckAnnoForFFI(pkg)
                }
                let _ = PreCheckPackage(ctx, pkg, typeManager: impl.typeManager,
                    importManager: impl.importManager, diag: impl.diag, backendType: GlobalOptions().backend,
                    aliasesResolved: aliasesResolved)
                let _ = CheckDeclAttributesForPackage(pkg, impl.diag.getOrThrow(), opts: GlobalOptions())
                CheckReturnAndJump(ctx)
                impl.PreCheckInvalidInherit(ctx, pkg)
                // C++ src/Sema/PreCheck.cpp:1865-1866 TypeCheckerImpl::PreCheck.
                mpImpl.PreCheck4CJMP(pkg)
            }
        }
        impl.typeManager.ClearMapCache()
    }

    // C++ src/Sema/PreCheck.cpp:1692-1707 GetDanglingReturn.
    private func GetDanglingReturn(fp: FuncParam): Option<ReturnExpr> {
        let assignment = fp.assignment ?? return None
        let result = Box<Option<ReturnExpr>>(None)
        let walker = Walker(assignment, visitPre: { node: Node =>
            if (node.astKind == ASTKind.FUNC_BODY) {
                return VisitAction.SKIP_CHILDREN
            } else if (let Some(returnExpr) <- (node as ReturnExpr)) {
                result.value = Some(returnExpr)
                return VisitAction.STOP_NOW
            }
            return VisitAction.WALK_CHILDREN
        })
        let _ = walker.Walk()
        return result.value
    }

    // C++ src/Sema/PreCheck.cpp:1710-1749 TypeChecker::TypeCheckerImpl::CheckReturnAndJump.
    private func CheckReturnAndJump(ctx: ASTContext): Unit {
        let diag = impl.diag.getOrThrow()
        for (sym in impl.GetSymsByASTKind(ctx, ASTKind.RETURN_EXPR)) {
            let node = sym.node.getOrThrow()
            let returnExpr = (node as ReturnExpr).getOrThrow()
            if (let Some(refFuncBody) <- GetCurFuncBody(ctx, sym.scopeName)) {
                if (let Some(funcDecl) <- refFuncBody.funcDecl) {
                    if (IsStaticInitializer(funcDecl)) {
                        returnExpr.SetTy(TypeManager.GetInvalidTy())
                        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_invalid_return_in_static_init,
                            node).Emit()
                        continue
                    }
                }
                if (!IsArkTSWrapperDesugarReturn(returnExpr)) {
                    returnExpr.refFuncBody = Some(refFuncBody)
                }
            } else {
                returnExpr.SetTy(TypeManager.GetInvalidTy())
                DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_invalid_return, node).Emit()
            }
        }
        for (sym in impl.GetSymsByASTKind(ctx, ASTKind.FUNC_PARAM)) {
            let param = (sym.node.getOrThrow() as FuncParam).getOrThrow()
            if (let Some(returnExpr2) <- GetDanglingReturn(param)) {
                returnExpr2.refFuncBody = None
                returnExpr2.SetTy(TypeManager.GetInvalidTy())
                DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_invalid_return, returnExpr2).Emit()
            }
        }
        for (sym in impl.GetSymsByASTKind(ctx, ASTKind.JUMP_EXPR)) {
            let node2 = sym.node.getOrThrow()
            if (let None <- GetRefLoopSymbol(ctx, node2)) {
                DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_invalid_loop_control, node2).Emit()
                node2.SetTy(TypeManager.GetInvalidTy())
            }
        }
    }

    private func CheckCHIRClassDependencies(): Unit {
        if (let None <- impl.ci) {
            return
        }
        let instance = impl.ci.getOrThrow()
        if (!instance.globalOptions.chirCC || instance.globalOptions.implicitPrelude ||
            instance.globalOptions.freestanding) {
            return
        }
        let objectDecl: Option<Decl> = if (let Some(manager) <- impl.importManager) {
            manager.GetImportedDecl<Decl>(UTILS_CORE_PACKAGE_NAME, "Object")
        } else {
            None
        }
        if (let None <- objectDecl) {
            if (let Some(diagValue) <- impl.diag) {
                diagValue.DiagnoseRefactor(
                    BasicDiagKindRefactor.sema_core_object_not_found_when_no_prelude,
                    BasicDefaultPosition).Emit()
            }
        }
    }

    private func UpdateAnyTy(): Unit {
        if (let Some(manager) <- impl.importManager) {
            if (let Some(interfaceDecl) <- manager.GetCoreDecl<InterfaceDecl>("Any")) {
                if (Ty.IsTyCorrect(interfaceDecl.GetTy())) {
                    impl.typeManager.SetSemaAnyTy(interfaceDecl.GetTy().getOrThrow())
                }
            }
        }
    }

    private func UpdateCTypeTy(): Unit {
        if (let Some(instance) <- impl.ci) {
            if (!instance.globalOptions.implicitPrelude && !instance.globalOptions.freestanding) {
                return
            }
        }
        if (let Some(manager) <- impl.importManager) {
            if (let Some(interfaceDecl) <- manager.GetCoreDecl<InterfaceDecl>(UtilsCTypeName)) {
                if (Ty.IsTyCorrect(interfaceDecl.GetTy())) {
                    impl.typeManager.SetSemaCTypeTy(interfaceDecl.GetTy().getOrThrow())
                    return
                }
            }
        }
        if (let Some(instance) <- impl.ci) {
            for (pkg in instance.sourcePackages where pkg.fullPackageName == UTILS_CORE_PACKAGE_NAME) {
                for (file in pkg.files) {
                    for (decl in file.decls) {
                        if (decl.identifier.Val() == UtilsCTypeName) {
                            if (let Some(interfaceDecl) <- (decl as InterfaceDecl)) {
                                if (Ty.IsTyCorrect(interfaceDecl.GetTy())) {
                                    impl.typeManager.SetSemaCTypeTy(interfaceDecl.GetTy().getOrThrow())
                                    return
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    internal func PostTypeCheck(activeContexts: ArrayList<ASTContext>): Unit {
        let recursivePkgs = BuildRecursiveEliminationPackages(activeContexts)
        let _ = GetImplicitUsedCoreDecls()
        let checkedPackages = HashSet<String>()
        for (ctx in activeContexts) {
            if (let Some(pkg) <- contextPackage(ctx)) {
                checkedPackages.add(pkg.fullPackageName)
                // Literal range checking initializes values and may replace the literal type.
                CheckOverflow(pkg)
                let manager = impl.importManager.getOrThrow()
                if (let Some(diagValue) <- impl.diag) {
                    let _ = ReportUnusedImports(pkg, diagValue, manager, jobs: PostTypeCheckDiagJobs())
                } else {
                    let _ = CollectUnusedImports(pkg, manager)
                }
                SetConstructorCalls(pkg)
                // C++ src/Sema/TypeChecker.cpp:2050-2051 checks instantiated duplicate super interfaces.
                CheckDupInterfacesByFile(impl, pkg, PostTypeCheckDiagJobs())
                // Check legality of usage after sema type completed.
                // Mirrors C++ TypeChecker.cpp:2053 (CheckLegalityOfUsage).
                CheckLegalityOfUsage(ctx, pkg)
                CheckInteropExports(impl, ctx, pkg)
                mpImpl.CheckReturnAndVariableTypes(pkg)
                mpImpl.ValidateMatchedAnnotationsAndModifiers(pkg)
                // C++ TypeChecker.cpp:2060-2062 desugars property access in sema before const checking.
                DesugarCheckedProperties(impl.typeManager, pkg, impl.diag.getOrThrow())
                CheckConstEvaluation(pkg, impl.diag.getOrThrow())
                MarkImplicitUsedFunctions(pkg)
                CollectMainFunctionsFromMainDecls(pkg)
                let instance = impl.ci.getOrThrow()
                PluginCustomAnnoChecker(
                    instance, impl.diag.getOrThrow(), impl.importManager.getOrThrow()).Check(pkg)
            }
        }
        substituteImportedTypeAliasTy(impl.typeManager, recursivePkgs, checkedPackages)
        CheckWhetherHasProgramEntry()
        if ((let Some(diagValue) <- impl.diag) && diagValue.GetErrorCount() == 0u64 &&
            !(impl.ci?.globalOptions.compileCjd ?? false)) {
            for (ctx in activeContexts) {
                if (let Some(pkg) <- contextPackage(ctx)) {
                    let _ = CheckPostTypeCheckInvariants(pkg, diagValue, impl.typeManager, phase: "post-typecheck")
                }
            }
        }
    }

    private func CheckOverflowSingleRoot(node: Node, diag: Option<BodyDiagnosticEngine>): Unit {
        let walker = Walker(node, visitPost: { current: Node =>
            if (let Some(lce) <- (current as LitConstExpr)) {
                if (lce.desugarExpr.isNone() && Ty.IsTyCorrect(lce.GetTy())) {
                    let _ = ChkLitConstExprRange(lce, diag: diag)
                }
            }
            VisitAction.WALK_CHILDREN
        })
        let _ = walker.Walk()
    }

    // C++ src/Sema/TypeChecker.cpp:2725-2743 TypeCheckerImpl::CheckOverflow.
    private func CheckOverflow(node: Node): Unit {
        let jobs = PostTypeCheckDiagJobs()
        if (jobs > 1 && (let Some(pkg) <- (node as Package)) && pkg.files.size > 1 && (let Some(diag) <- impl.diag)) {
            let capped = if (jobs > 16) { 16 } else { jobs }
            let width = if (pkg.files.size < capped) { pkg.files.size } else { capped }
            let nextFile = AtomicInt64(0)
            let outputs = Array<Option<(Array<Diagnostic>, Option<Exception>)>>(pkg.files.size, repeat: None)
            let queue = TaskQueue(width)
            let results = ArrayList<TaskResult<Unit>>(width)
            for (_ in 0..width) {
                results.add(queue.AddTask<Unit>({ =>
                    while (true) {
                        let idx = nextFile.fetchAdd(1)
                        if (idx >= pkg.files.size) { break }
                        let workerDiag = diag.ForkForBody()
                        var failure: Option<Exception> = None
                        try {
                            CheckOverflowSingleRoot(pkg.files[idx], Some(workerDiag))
                        } catch (e: Exception) {
                            failure = Some(e)
                        }
                        outputs[idx] = Some((workerDiag.TakeBodyEmissions(), failure))
                    }
                }))
            }
            queue.RunAndWaitForAllTasksCompleted()
            for (result in results) { result.get() }
            for (entry in outputs) {
                if (let Some((batch, failure)) <- entry) {
                    for (d in batch) { diag.HandleDiagnostic(d) }
                    if (let Some(e) <- failure) { throw e }
                }
            }
            return
        }
        CheckOverflowSingleRoot(node, impl.diag)
    }

    public func PerformDesugarAfterInstantiation(ctx: ASTContext, pkg: Package): Unit {
        let activeContexts = ArrayList<ASTContext>()
        if (let Some(instance) <- impl.ci) {
            for (sourcePackage in instance.sourcePackages) {
                if (let Some(sourceContext) <- instance.GetASTContextByPackage(Some(sourcePackage))) {
                    activeContexts.add(sourceContext)
                }
            }
        } else {
            activeContexts.add(ctx)
        }
        let recursivePkgs = BuildRecursiveEliminationPackages(activeContexts)
        let options = impl.ci.map({ ci => ci.globalOptions }) ?? GlobalOptions()
        DesugarAfterInstantiation(impl.typeManager, recursivePkgs, pkg,
            exportForTest: options.exportForTest, enableCoverage: options.enableCoverage,
            implicitUsedDecls: Some(GetImplicitUsedCoreDecls()), jobs: Int64(options.GetJobs()))
    }

    private func GetImplicitUsedCoreDecls(): ArrayList<Decl> {
        let out = ArrayList<Decl>()
        if (let Some(instance) <- impl.ci) {
            if (instance.globalOptions.freestanding) {
                return out
            }
            for (name in IMPLICIT_USED_CORE_DECL_NAMES) {
                if (!appendCoreImplicitDeclsFromMap(instance, name, out)) {
                    appendCoreImplicitDeclsFromPackages(instance.packageDecls, name, out)
                }
            }
        }
        return out
    }

    private func CheckLegalityOfUsage(ctx: ASTContext, pkg: Package): Unit {
        if (let Some(diagValue) <- impl.diag) {
            impl.CheckValueTypeRecursive(pkg)
            // L240: formal sema diagnostic for array element types whose proven
            // layout lower-bound exceeds INT32_MAX (was CodeGen InternalError only).
            impl.CheckArrayElementSizeLimit(pkg)
            let result = CheckLegalityOfUsage(
                ctx, pkg, diagValue, impl.typeManager, impl,
                { inheritancePkg: Package => impl.CheckInheritance(inheritancePkg) },
                { closureCtx: ASTContext, node: Node => CheckClosures(closureCtx, node) },
                opts: GlobalOptions())
            EmitLegalityOfUsage(diagValue, result)
        }
    }

    private func BuildRecursiveEliminationPackages(activeContexts: ArrayList<ASTContext>): ArrayList<PackageDecl> {
        let out = ArrayList<PackageDecl>()
        let seen = HashSet<String>()
        for (ctx in activeContexts) {
            if ((let Some(pkg) <- contextPackage(ctx)) && seen.add(pkg.fullPackageName)) {
                out.add(PackageDecl(pkg))
            }
            for (packageDecl in ctx.packageDecls) {
                if (seen.add(packageDecl.fullPackageName)) { out.add(packageDecl) }
            }
        }
        return out
    }
}
