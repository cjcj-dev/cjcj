package cjcj::sema.TypeCheckExpr

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::option.GlobalOptions as OptionGlobalOptions
import cjcj::option.OutputMode as OptionOutputMode
import cjcj::sema.*
import cjcj::utils.MAIN_INVOKE

// C++ src/Sema/Desugar/AfterTypeCheck.cpp:48-59 CreateConvInt64.
private func CreateConvInt64(vd: VarDecl, ty: Ty): TypeConvExpr {
    let convType = PrimitiveType()
    convType.kind = TypeKind.TYPE_INT64
    convType.SetTy(ty)
    let numConv = TypeConvExpr()
    numConv.typeNode = convType
    let refExpr = CreateRefExpr(vd)
    refExpr.SetTy(ty)
    numConv.expr = refExpr
    numConv.SetTy(ty)
    return numConv
}

// C++ src/Sema/Desugar/AfterTypeCheck.cpp:61-80 CreateMainInvokeDecl.
private func CreateMainInvokeDecl(funcBody: FuncBody, mainFunc: FuncDecl, funcTy: Ty): FuncDecl {
    let mainInvokeFunc = FuncDecl()
    funcBody.funcDecl = mainInvokeFunc
    mainInvokeFunc.toBeCompiled = mainFunc.toBeCompiled
    mainInvokeFunc.SetTy(funcTy)
    mainInvokeFunc.identifier = SrcIdentifier(MAIN_INVOKE)
    mainInvokeFunc.isMainInvoke = true
    mainInvokeFunc.funcBody = funcBody
    mainInvokeFunc.moduleName = mainFunc.moduleName
    mainInvokeFunc.fullPackageName = mainFunc.fullPackageName
    mainInvokeFunc.EnableAttr(Attribute.GLOBAL)
    AddCurFile(mainInvokeFunc, file: mainFunc.curFile)
    if (mainFunc.TestAttr(Attribute.INCRE_COMPILE)) {
        mainInvokeFunc.EnableAttr(Attribute.INCRE_COMPILE)
    }
    return mainInvokeFunc
}

extend TypeCheckerImpl {
    internal func GenerateMainInvoke(): Unit {
        if (mainFunctionMap.size != 1) {
            return
        }
        var mainFunctions: Option<ArrayList<Decl>> = None
        for (values in mainFunctionMap.values()) {
            mainFunctions = Some(values)
            break
        }
        if (let None <- mainFunctions) {
            return
        }
        let mainFunctionList = mainFunctions.getOrThrow()
        if (mainFunctionList.size != 1) {
            return
        }
        let mainFunc = if (let Some(value) <- (mainFunctionList[0] as FuncDecl)) {
            value
        } else {
            return
        }
        let mainFile = if (let Some(value2) <- mainFunc.curFile) {
            value2
        } else {
            return
        }
        let packageHasMain = if (let Some(value3) <- mainFile.curPackage) {
            value3
        } else {
            return
        }
        let rawFuncTy = if (let Some(value4) <- mainFunc.GetTy()) {
            value4
        } else {
            return
        }
        let funcTy = if (let Some(value5) <- (rawFuncTy as FuncTy)) {
            value5
        } else {
            return
        }
        var options = OptionGlobalOptions()
        if (let Some(instance) <- ci) {
            options = instance.globalOptions
        }
        let outputCHIR = options.outputMode == OptionOutputMode.CHIR
        let incrementalCompile = if (let Some(instance) <- ci) {
            instance.compileStrategy == StrategyType.INCREMENTAL_COMPILE
        } else {
            false
        }
        let mainBody = if (let Some(value6) <- mainFunc.funcBody) {
            value6
        } else {
            return
        }
        if ((!options.CompileExecutable() && !outputCHIR) || packageHasMain.TestAttr(Attribute.IMPORTED) ||
            incrementalCompile || !Ty.IsTyCorrect(funcTy.retTy) || mainBody.paramLists.isEmpty()) {
            return
        }

        let mainTy = funcTy.retTy
        let int64Ty = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let mainInvokeTy = typeManager.GetFunctionTy(funcTy.paramTys.toArray(), int64Ty)
        let funcBody = FuncBody()
        funcBody.SetTy(mainInvokeTy)
        let block = Block()
        block.SetTy(mainInvokeTy)
        funcBody.body = block
        let funcParamList = FuncParamList()
        var argPtr: Option<VarDecl> = None
        if (!mainBody.paramLists[0].params.isEmpty()) {
            let param = mainBody.paramLists[0].params[0]
            var paramType: Option<Type> = None
            if (let Some(typeNode) <- param.typeNode) {
                paramType = ASTCloner.Clone(typeNode) as Type
            }
            let newParam = CreateFuncParam("v", paramType, None, param.GetTy())
            argPtr = newParam
            funcParamList.params.add(newParam)
        }
        funcBody.paramLists.add(funcParamList)

        let args = ArrayList<FuncArg>()
        if (let Some(argDecl) <- argPtr) {
            args.add(CreateFuncArg(CreateRefExpr(argDecl), "", argDecl.GetTy()))
        }
        let callMain = CreateCallExpr(CreateRefExpr(mainFunc), args, mainFunc, mainTy, CallKind.CALL_DECLARED_FUNCTION)
        let retVal = CreateVarDecl("retVal", callMain, None)
        let retExpr = if (mainTy.IsInteger()) {
            CreateReturnExpr(CreateConvInt64(retVal, int64Ty), funcBody)
        } else {
            CreateReturnExpr(CreateLitConstExpr(LitConstKind.INTEGER, "0", int64Ty), funcBody)
        }
        retExpr.SetTy(TypeManager.GetNothingTy())
        block.body.add(retVal)
        block.body.add(retExpr)
        mainFile.decls.add(CreateMainInvokeDecl(funcBody, mainFunc, mainInvokeTy))
    }
}

extend TypeChecker {
    internal func CollectMainFunctionsFromMainDecls(pkg: Package): Unit {
        for (file in pkg.files) {
            for (decl in file.decls) {
                if (let Some(mainDecl) <- (decl as MainDecl)) {
                    if (let Some(mainFunc) <- mainDecl.desugarDecl) {
                        AddMainFunction(file, mainFunc)
                    }
                }
            }
            for (decl2 in file.exportedInternalDecls) {
                if (let Some(mainDecl2) <- (decl2 as MainDecl)) {
                    if (let Some(mainFunc2) <- mainDecl2.desugarDecl) {
                        AddMainFunction(file, mainFunc2)
                    }
                }
            }
        }
    }

    private func AddMainFunction(file: File, decl: Decl): Unit {
        if (!impl.mainFunctionMap.contains(file)) {
            impl.mainFunctionMap[file] = ArrayList<Decl>()
        }
        for (value in impl.mainFunctionMap[file]) {
            if (value == decl) {
                return
            }
        }
        impl.mainFunctionMap[file].add(decl)
    }

    private func ContainsMainFunction(file: File, decl: Decl): Bool {
        if (let Some(values) <- impl.mainFunctionMap.get(file)) {
            for (value in values) {
                if (value == decl) {
                    return true
                }
            }
        }
        return false
    }

    internal func CheckEntryFunc(fd: FuncDecl): Unit {
        if (fd.curFile.isNone() || fd.curFile.getOrThrow().curPackage.isNone() || !fd.TestAttr(Attribute.GLOBAL)) {
            return
        }
        let file = fd.curFile.getOrThrow()
        if (let Some(diagValue) <- impl.diag) {
            if (file.isCommon) {
                DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_common_package_has_main, fd).Emit()
            }
            if (!impl.mainFunctionMap.isEmpty() &&
                (!impl.mainFunctionMap.contains(file) || !ContainsMainFunction(file, fd))) {
                DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_redefinition_entry, fd).Emit()
            }
        }
        if (let Some(body) <- fd.funcBody) {
            if (let Some(retType) <- body.retType) {
                if (let Some(retTy) <- retType.GetTy()) {
                    if (Ty.IsTyCorrect(retTy) && !(retTy.IsInteger() || retTy.IsUnit())) {
                        if (let Some(diagValue2) <- impl.diag) {
                            DiagnoseRefactor(diagValue2, BasicDiagKindRefactor.sema_unexpected_return_type_for_entry, fd).Emit()
                        }
                    }
                }
            }
        }
        let body = match (fd.funcBody) {
            case Some(value) => value
            case None => return
        }
        if (body.paramLists.isEmpty()) {
            return
        }
        let params = body.paramLists[0].params
        var invalidParamTy = params.size > 1
        if (!invalidParamTy) {
            for (param in params) {
                let paramTy = param.GetTy()
                let isArrayTy = paramTy.isSome() && paramTy.getOrThrow().IsStructArray() &&
                    !paramTy.getOrThrow().typeArgs.isEmpty()
                let isArrayStringTy = isArrayTy && paramTy.getOrThrow().typeArgs[0].IsString()
                if (!isArrayStringTy) {
                    invalidParamTy = true
                    break
                }
            }
        }
        if (invalidParamTy) {
            if (let Some(diagValue3) <- impl.diag) {
                DiagnoseRefactor(diagValue3, BasicDiagKindRefactor.sema_unexpected_param_for_entry, fd).Emit()
            }
        }
        AddMainFunction(file, fd)
    }

    internal func CheckWhetherHasProgramEntry(): Unit {
        if (let None <- impl.ci) {
            return
        }
        let instance = impl.ci.getOrThrow()
        if (!instance.globalOptions.CompileExecutable() || instance.globalOptions.enableCompileTest ||
            instance.frontendDumpActionIsTypeCheck || !impl.mainFunctionMap.isEmpty() ||
            instance.globalOptions.compileCjd) {
            return
        }
        if (instance.sourcePackages.isEmpty() || instance.sourcePackages[0].files.isEmpty()) {
            return
        }
        if (instance.globalOptions.freestanding) {
            for (pkg in instance.sourcePackages) {
                for (file in pkg.files) {
                    for (decl in file.decls) {
                        if (let Some(fd) <- (decl as FuncDecl)) {
                            let name = fd.identifier.Val()
                            if (fd.TestAttr(Attribute.C) && (name == "main" || name == "_start")) {
                                return
                            }
                        }
                    }
                }
            }
        }
        if (let Some(diagValue) <- impl.diag) {
            let file = instance.sourcePackages[0].files[0]
            let builder = diagValue.DiagnoseRefactor(BasicDiagKindRefactor.sema_missing_entry, file.begin)
            builder.Emit()
        }
    }
}
