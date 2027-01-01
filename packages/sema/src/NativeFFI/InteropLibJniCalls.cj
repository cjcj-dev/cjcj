package cjcj::sema.NativeFFI

import std.collection.*
import std.convert.*
import cjcj::ast.*
import cjcj::sema.TypeManager
import cjcj::sema.GenerateTypeMapping
import cjcj::utils.*

private let JAVA_CONSTRUCTOR: String = "<init>"
private let markerClassDecl: ClassDecl = CreateConstructorMarkerClassDecl()

/** Builders for JNI object creation, method calls, field accesses and the class/member ID lookups they need. */
extend InteropLibBridge {
    public func CreateCFFIArrayLengthGetCall(javarefExpr: Expr,
        curFile: Option<File>): Option<CallExpr> {
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(CreateGetJniEnvCall(curFile).getOrThrow()))
        args.add(CreateFuncArg(javarefExpr))
        return CreateCall(GetJavaArrayGetLengthDecl(), curFile, args: args)
    }

    public func CreateCFFINewJavaArrayCall(jniEnv: Expr, params: FuncParamList): Option<CallExpr> {
        CJC_ASSERT_WITH_MSG(params.params.size == 2, "expected 2 params: 'length', '$jniType'.")
        let curFile = jniEnv.curFile.getOrThrow()
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(jniEnv))
        args.add(CreateFuncArg(WithinFile<RefExpr>(CreateRefExpr(params.params[1]), curFile)))
        args.add(CreateFuncArg(WithinFile<RefExpr>(CreateRefExpr(params.params[0]), curFile)))
        return CreateCall(GetNewJavaArrayDecl(), Some(curFile), args: args)
    }

    public func CreateNewJavaObjectCall(env: Expr, classTypeSignature: String,
        constructorSignature: String, callArgs: ArrayList<Expr>): Option<CallExpr> {
        let funcDecl = GetNewJavaObjectDecl()
        let jclassDecl = GetJClassDecl()
        let parseDecl = GetParseMethodSignatureDecl()
        let callNestDecl = GetCallNestDecl()
        let methodIDDecl = GetMethodIdConstr()
        if (funcDecl.isNone() || jclassDecl.isNone() || parseDecl.isNone() ||
            callNestDecl.isNone() || methodIDDecl.isNone()) { return None }
        let curFile = env.curFile.getOrThrow()
        let classBody = jclassDecl.getOrThrow().funcBody.getOrThrow()
        let nestBody = callNestDecl.getOrThrow().funcBody.getOrThrow()
        CJC_ASSERT_WITH_MSG(!classBody.paramLists.isEmpty(), "paramLists cannot be empty")
        CJC_ASSERT_WITH_MSG(classBody.paramLists[0].params.size > 1,
            "at least 2 parameters expected for classInit function")
        CJC_ASSERT_WITH_MSG(!nestBody.paramLists.isEmpty(), "paramLists cannot be empty")
        CJC_ASSERT_WITH_MSG(!nestBody.paramLists[0].params.isEmpty(),
            "at least 1 parameter expected for callNestInit function")
        let strTy = classBody.paramLists[0].params[1].GetTy().getOrThrow()
        let intTy = nestBody.paramLists[0].params[0].GetTy().getOrThrow()
        let classExpr = CreateLitConstExpr(LitConstKind.STRING, classTypeSignature, strTy)
        classExpr.curFile = Some(curFile)
        let ctorSignatureExpr = CreateLitConstExpr(LitConstKind.STRING, constructorSignature, strTy)
        ctorSignatureExpr.curFile = Some(curFile)
        let methodNameExpr = CreateLitConstExpr(LitConstKind.STRING, JAVA_CONSTRUCTOR, strTy)
        methodNameExpr.curFile = Some(curFile)
        let jclass = CreateCall(jclassDecl.getOrThrow(), curFile,
            (ASTCloner.Clone(env) as Expr).getOrThrow(), classExpr)
        let parsedSignature = CreateCall(parseDecl.getOrThrow(), curFile, ctorSignatureExpr)
        let idArgs = ArrayList<FuncArg>()
        idArgs.add(CreateFuncArg((ASTCloner.Clone(env) as Expr).getOrThrow()))
        idArgs.add(CreateFuncArg((ASTCloner.Clone(jclass) as Expr).getOrThrow()))
        idArgs.add(CreateFuncArg(methodNameExpr))
        idArgs.add(CreateFuncArg(parsedSignature))
        let methodID = CreateCall(methodIDDecl.getOrThrow(), curFile, args: idArgs)
        let arrayDecl = importManager.GetCoreDecl(STD_LIB_ARRAY)
        if (let None <- arrayDecl) { return None }
        let arrayTy = typeManager.GetStructTy((arrayDecl.getOrThrow() as StructDecl).getOrThrow(),
            [GetJavaEntityTy().getOrThrow()])
        let argsSize = CreateLitConstExpr(LitConstKind.INTEGER, callArgs.size.toString(), intTy)
        let argsAsArray = WithinFile<ArrayLit>(CreateArrayLit(callArgs, arrayTy), curFile)
        let callNest = CreateCall(callNestDecl.getOrThrow(), curFile, argsSize)
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg((ASTCloner.Clone(env) as Expr).getOrThrow()))
        args.add(CreateFuncArg(jclass))
        args.add(CreateFuncArg(methodID))
        args.add(CreateFuncArg(argsAsArray))
        args.add(CreateFuncArg(callNest))
        return Some(CreateCall(funcDecl.getOrThrow(), curFile, args: args))
    }

    public func CreateCallMethodCall(env: Expr, obj: Expr, signature: MemberJNISignature,
        callArgs: ArrayList<Expr>, curFile: File, virt!: Bool = true): Option<CallExpr> {
        let funcDecl = if (virt) { GetCallMethodDecl() } else { GetNonVirtualCallMethodDecl() }
        let jclassDecl = GetJClassDecl()
        let parseDecl = GetParseMethodSignatureDecl()
        let callNestDecl = GetCallNestDecl()
        let methodIDDecl = GetMethodIdConstr()
        if (funcDecl.isNone() || jclassDecl.isNone() || parseDecl.isNone() ||
            callNestDecl.isNone() || methodIDDecl.isNone()) { return None }
        let classBody = jclassDecl.getOrThrow().funcBody.getOrThrow()
        let nestBody = callNestDecl.getOrThrow().funcBody.getOrThrow()
        CJC_ASSERT_WITH_MSG(!classBody.paramLists.isEmpty(), "paramLists cannot be empty")
        CJC_ASSERT_WITH_MSG(classBody.paramLists[0].params.size > 1,
            "at least 2 parameters expected for classInit function")
        CJC_ASSERT_WITH_MSG(!nestBody.paramLists.isEmpty(), "paramLists cannot be empty")
        CJC_ASSERT_WITH_MSG(!nestBody.paramLists[0].params.isEmpty(),
            "at least 1 parameter expected for callNestInit function")
        let strTy = classBody.paramLists[0].params[1].GetTy().getOrThrow()
        let intTy = nestBody.paramLists[0].params[0].GetTy().getOrThrow()
        let classExpr = CreateLitConstExpr(LitConstKind.STRING, signature.classTypeSignature, strTy)
        classExpr.curFile = Some(curFile)
        let nameExpr = CreateLitConstExpr(LitConstKind.STRING, signature.name, strTy)
        nameExpr.curFile = Some(curFile)
        let signatureExpr = CreateLitConstExpr(LitConstKind.STRING, signature.signature, strTy)
        signatureExpr.curFile = Some(curFile)
        let jclass = CreateCall(jclassDecl.getOrThrow(), curFile,
            (ASTCloner.Clone(env) as Expr).getOrThrow(), classExpr)
        let parsedSignature = CreateCall(parseDecl.getOrThrow(), curFile, signatureExpr)
        let idArgs = ArrayList<FuncArg>()
        idArgs.add(CreateFuncArg((ASTCloner.Clone(env) as Expr).getOrThrow()))
        idArgs.add(CreateFuncArg(jclass))
        idArgs.add(CreateFuncArg(nameExpr))
        idArgs.add(CreateFuncArg(parsedSignature))
        let methodID = CreateCall(methodIDDecl.getOrThrow(), curFile, args: idArgs)
        let arrayDecl = importManager.GetCoreDecl(STD_LIB_ARRAY)
        if (arrayDecl.isNone() || GetJavaEntityTy().isNone()) { return None }
        let arrayTy = typeManager.GetStructTy((arrayDecl.getOrThrow() as StructDecl).getOrThrow(),
            [GetJavaEntityTy().getOrThrow()])
        let callNest = CreateCall(callNestDecl.getOrThrow(), curFile,
            CreateLitConstExpr(LitConstKind.INTEGER, callArgs.size.toString(), intTy))
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg((ASTCloner.Clone(env) as Expr).getOrThrow()))
        args.add(CreateFuncArg(obj))
        args.add(CreateFuncArg(methodID))
        args.add(CreateFuncArg(CreateArrayLit(callArgs, arrayTy)))
        args.add(CreateFuncArg(callNest))
        return Some(CreateCall(funcDecl.getOrThrow(), curFile, args: args))
    }

    public func CreateCallStaticMethodCall(env: Expr, signature: MemberJNISignature,
        callArgs: ArrayList<Expr>, curFile: File): Option<CallExpr> {
        let funcDecl = GetCallStaticMethodDecl()
        let jclassDecl = GetJClassDecl()
        let parseDecl = GetParseMethodSignatureDecl()
        let callNestDecl = GetCallNestDecl()
        let methodIDDecl = GetMethodIdConstrStatic()
        if (funcDecl.isNone() || jclassDecl.isNone() || parseDecl.isNone() ||
            callNestDecl.isNone() || methodIDDecl.isNone()) { return None }
        let classBody = jclassDecl.getOrThrow().funcBody.getOrThrow()
        let nestBody = callNestDecl.getOrThrow().funcBody.getOrThrow()
        CJC_ASSERT_WITH_MSG(!classBody.paramLists.isEmpty(), "paramLists cannot be empty")
        CJC_ASSERT_WITH_MSG(classBody.paramLists[0].params.size > 1,
            "at least 2 parameters expected for classInit function")
        CJC_ASSERT_WITH_MSG(!nestBody.paramLists.isEmpty(), "paramLists cannot be empty")
        CJC_ASSERT_WITH_MSG(!nestBody.paramLists[0].params.isEmpty(),
            "at least 1 parameter expected for callNestInit function")
        let strTy = classBody.paramLists[0].params[1].GetTy().getOrThrow()
        let intTy = nestBody.paramLists[0].params[0].GetTy().getOrThrow()
        let classExpr = CreateLitConstExpr(LitConstKind.STRING, signature.classTypeSignature, strTy)
        classExpr.curFile = Some(curFile)
        let nameExpr = CreateLitConstExpr(LitConstKind.STRING, signature.name, strTy)
        nameExpr.curFile = Some(curFile)
        let signatureExpr = CreateLitConstExpr(LitConstKind.STRING, signature.signature, strTy)
        signatureExpr.curFile = Some(curFile)
        let jclass = CreateCall(jclassDecl.getOrThrow(), curFile,
            (ASTCloner.Clone(env) as Expr).getOrThrow(), classExpr)
        let parsedSignature = CreateCall(parseDecl.getOrThrow(), curFile, signatureExpr)
        let idArgs = ArrayList<FuncArg>()
        idArgs.add(CreateFuncArg((ASTCloner.Clone(env) as Expr).getOrThrow()))
        idArgs.add(CreateFuncArg((ASTCloner.Clone(jclass) as Expr).getOrThrow()))
        idArgs.add(CreateFuncArg(nameExpr))
        idArgs.add(CreateFuncArg(parsedSignature))
        let methodID = CreateCall(methodIDDecl.getOrThrow(), curFile, args: idArgs)
        let arrayDecl = importManager.GetCoreDecl(STD_LIB_ARRAY)
        if (arrayDecl.isNone() || GetJavaEntityTy().isNone()) { return None }
        let arrayTy = typeManager.GetStructTy((arrayDecl.getOrThrow() as StructDecl).getOrThrow(),
            [GetJavaEntityTy().getOrThrow()])
        let callNest = CreateCall(callNestDecl.getOrThrow(), curFile,
            CreateLitConstExpr(LitConstKind.INTEGER, callArgs.size.toString(), intTy))
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg((ASTCloner.Clone(env) as Expr).getOrThrow()))
        args.add(CreateFuncArg(jclass))
        args.add(CreateFuncArg(methodID))
        args.add(CreateFuncArg(CreateArrayLit(callArgs, arrayTy)))
        args.add(CreateFuncArg(callNest))
        return Some(CreateCall(funcDecl.getOrThrow(), curFile, args: args))
    }

    public func CreateCFFINewJavaObjectCall(jniEnv: Expr, classTypeSignature: String,
        params: FuncParamList, isMirror: Bool, curFile: File): Option<CallExpr> {
        let callArgs = ArrayList<Expr>()
        for (param in params.params) {
            callArgs.add(WrapJavaEntity(
                WithinFile<RefExpr>(CreateRefExpr(param), curFile)).getOrThrow())
        }
        let paramTys = GetParamTys(params)
        if (!isMirror) {
            callArgs.add(CreateJavaEntityNullCall(Some(curFile)).getOrThrow())
            paramTys.add(typeManager.GetClassTy(markerClassDecl, []))
        }
        return CreateNewJavaObjectCall(jniEnv, classTypeSignature,
            utils.GetJavaTypeSignature(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT), paramTys), callArgs)
    }

    public func CreateCFFICallArrayMethodCall(jniEnv: Expr, obj: Expr, params: FuncParamList,
        genericParam: GenericParamDecl, kind: ArrayOperationKind): Option<Expr> {
        CJC_ASSERT(kind == ArrayOperationKind.GET || kind == ArrayOperationKind.SET)
        let javaEntityKindDecl = GetJavaEntityKindDecl().getOrThrow()
        let jObject = utils.GetJObjectDecl().getOrThrow()
        let javaRef = GetJavaRefField(jObject)
        let curFile = genericParam.curFile.getOrThrow()
        let funcDecl = if (kind == ArrayOperationKind.GET) {
            GetJavaArrayGetDecl()
        } else {
            GetJavaArraySetDecl()
        }
        let indexArg = params.params[0]
        let primitiveKind = CreateMatchByTypeArgument(genericParam,
            GenerateTypeMappingWithSelector(
                { selectedKind: TypeKind, selectedTy: Ty =>
                    SelectJPrimitiveNameByTypeKind(selectedKind, selectedTy)
                }),
            javaEntityKindDecl.GetTy().getOrThrow(),
            WithinFile<RefExpr>(CreateRefExpr(GetJavaEntityKindJObject()), curFile))
        if (kind == ArrayOperationKind.GET) {
            let args = ArrayList<FuncArg>()
            args.add(CreateFuncArg(jniEnv))
            args.add(CreateFuncArg(primitiveKind))
            args.add(CreateFuncArg(obj))
            args.add(CreateFuncArg(WithinFile<RefExpr>(CreateRefExpr(indexArg), curFile)))
            if (let Some(call) <- CreateCall(funcDecl, Some(curFile), args: args)) { return Some(call) }
            return None
        }
        let valueArg = params.params[1]
        let paramRef = WithinFile<RefExpr>(CreateRefExpr(valueArg), curFile)
        let valueEntity: Expr = if (valueArg.GetTy().getOrThrow().name == INTEROPLIB_CFFI_JAVA_ENTITY) {
            paramRef
        } else {
            CreateMatchByTypeArgument(genericParam,
                GenerateTypeMappingWithSelector(
                    { selectedKind: TypeKind, selectedTy: Ty =>
                        SelectEntityWrapperByTypeKind(selectedKind, selectedTy, valueArg, Some(curFile))
                    }),
                GetJavaEntityDecl().getOrThrow().GetTy().getOrThrow(),
                CreateMemberAccess(CreateMatchWithTypeCast(paramRef, jObject.GetTy().getOrThrow()).getOrThrow(),
                    javaRef))
        }
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(jniEnv))
        args.add(CreateFuncArg(primitiveKind))
        args.add(CreateFuncArg(obj))
        args.add(CreateFuncArg(WithinFile<RefExpr>(CreateRefExpr(indexArg), curFile)))
        args.add(CreateFuncArg(valueEntity))
        if (let Some(call) <- CreateCall(funcDecl, Some(curFile), args: args)) { return Some(call) }
        return None
    }

    public func CreateCFFICallMethodCall(jniEnv: Expr, obj: Expr, signature: MemberJNISignature,
        params: FuncParamList, curFile: File): Option<CallExpr> {
        let callArgs = ArrayList<Expr>()
        for (param in params.params) {
            callArgs.add(WrapJavaEntity(WithinFile<RefExpr>(CreateRefExpr(param), obj.curFile)).getOrThrow())
        }
        return CreateCallMethodCall(jniEnv, obj, signature, callArgs, curFile)
    }

    public func CreateCFFICallStaticMethodCall(jniEnv: Expr, signature: MemberJNISignature,
        params: FuncParamList, curFile: File): Option<CallExpr> {
        let callArgs = ArrayList<Expr>()
        for (param in params.params) {
            callArgs.add(WrapJavaEntity(WithinFile<RefExpr>(CreateRefExpr(param), Some(curFile))).getOrThrow())
        }
        return CreateCallStaticMethodCall(jniEnv, signature, callArgs, curFile)
    }

    public func CreateGetClassCall(className: String, envPtr: Expr, curFile: File): Option<Expr> {
        let getClassDecl = GetGetClassDecl()
        if (let None <- getClassDecl) {
            return None
        }
        let fd = getClassDecl.getOrThrow()
        CJC_ASSERT_WITH_MSG(!fd.funcBody.getOrThrow().paramLists.isEmpty(), "paramLists cannot be empty")
        CJC_ASSERT_WITH_MSG(fd.funcBody.getOrThrow().paramLists[0].params.size == 2, "expected 2 parameters")
        let strTy = utils.GetStringDecl().GetTy().getOrThrow()
        let classNameExpr = CreateLitConstExpr(LitConstKind.STRING, className, strTy)
        classNameExpr.curFile = Some(curFile)
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg((ASTCloner.Clone(envPtr) as Expr).getOrThrow()))
        args.add(CreateFuncArg(classNameExpr))
        if (let Some(call) <- CreateCall(Some(fd), Some(curFile), args: args)) {
            return Some(call)
        }
        return None
    }

    public func CreateGetMethodIdCall(env: Expr, clazz: Expr, name: String, signature: String,
        isStatic: Bool): Option<CallExpr> {
        let fd = if (isStatic) {
            GetGetStaticMethodIdDecl()
        } else {
            GetGetMethodIdDecl()
        }
        if (let None <- fd) {
            return None
        }
        let strTy = utils.GetStringDecl().GetTy().getOrThrow()
        let methodName = CreateLitConstExpr(LitConstKind.STRING, name, strTy)
        let signatureStr = CreateLitConstExpr(LitConstKind.STRING, signature, strTy)
        methodName.curFile = env.curFile
        signatureStr.curFile = env.curFile
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg((ASTCloner.Clone(env) as Expr).getOrThrow()))
        args.add(CreateFuncArg(clazz))
        args.add(CreateFuncArg(methodName))
        args.add(CreateFuncArg(signatureStr))
        return CreateCall(fd, env.curFile, args: args)
    }

    public func CreateGetFieldIdCall(env: Expr, clazz: Expr, name: String, signature: String,
        isStatic: Bool): Option<CallExpr> {
        let fd = if (isStatic) {
            GetGetStaticFieldIdDecl()
        } else {
            GetGetInstanceFieldIdDecl()
        }
        if (let None <- fd) {
            return None
        }
        let strTy = utils.GetStringDecl().GetTy().getOrThrow()
        let fieldNameLit = CreateLitConstExpr(LitConstKind.STRING, name, strTy)
        let fieldSignatureLit = CreateLitConstExpr(LitConstKind.STRING, signature, strTy)
        fieldNameLit.curFile = env.curFile
        fieldSignatureLit.curFile = env.curFile
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg((ASTCloner.Clone(env) as Expr).getOrThrow()))
        args.add(CreateFuncArg(clazz))
        args.add(CreateFuncArg(fieldNameLit))
        args.add(CreateFuncArg(fieldSignatureLit))
        return CreateCall(fd, env.curFile, args: args)
    }

    public func CreateNewJavaObjectLambdaNodes(curFile: File, ctor: FuncDecl,
        callArgs: ArrayList<Expr>): Option<ArrayList<Node>> {
        let envCall = CreateGetJniEnvCall(Some(curFile))
        if (let None <- envCall) {
            return None
        }
        let env = envCall.getOrThrow()
        let signature = MemberJNISignature(utils, ctor)
        signature.name = JAVA_CONSTRUCTOR
        let local = CreateNewJavaObjectCall(env, signature.classTypeSignature, signature.signature, callArgs)
        if (let None <- local) {
            return None
        }
        let nodes = ArrayList<Node>()
        let callRes = CreateTmpVarDecl(None, Some((local.getOrThrow() as Expr).getOrThrow()))
        callRes.curFile = Some(curFile)
        if (let Some(ty) <- local.getOrThrow().GetTy()) {
            callRes.SetTy(ty)
        }
        nodes.add(callRes)
        let pendingEnv = (ASTCloner.Clone(env) as Expr).getOrThrow()
        if (let Some(pending) <- CreateJNIHandlePendingExceptionCall(pendingEnv)) {
            nodes.add(pending)
        }
        let asObj = CreateAsJniJobjectCall(WithinFile<RefExpr>(CreateRefExpr(callRes), curFile))
        if (let None <- asObj) {
            return None
        }
        let swapEnv = (ASTCloner.Clone(env) as Expr).getOrThrow()
        let swapped = CreateSwapLocalWithGlobalRefCall(swapEnv, asObj.getOrThrow())
        if (let None <- swapped) {
            return None
        }
        let entity = CreateJavaEntityJobjectCall(swapped.getOrThrow())
        if (let None <- entity) {
            return None
        }
        let gref = CreateTmpVarDecl(None, entity)
        gref.curFile = Some(curFile)
        if (let Some(ty) <- entity.getOrThrow().GetTy()) {
            gref.SetTy(ty)
        }
        nodes.add(gref)
        nodes.add(WithinFile<RefExpr>(CreateRefExpr(gref), curFile))
        return Some(nodes)
    }

    public func CreateGetFieldCall(env: Expr, obj: Expr, typeSignature: String,
        fieldName: String, fieldSignature: String): Option<CallExpr> {
        let funcDecl = GetGetFieldDecl()
        let jclassInitFuncDecl = GetJClassDecl()
        let parseSignatureFuncDecl = GetParseComponentSignatureDecl()
        let fieldIDFuncDecl = GetFieldIdConstr()
        if (funcDecl.isNone() || jclassInitFuncDecl.isNone() ||
            parseSignatureFuncDecl.isNone() || fieldIDFuncDecl.isNone()) {
            return None
        }
        let curFile = obj.curFile.getOrThrow()
        let body = jclassInitFuncDecl.getOrThrow().funcBody.getOrThrow()
        CJC_ASSERT_WITH_MSG(!body.paramLists.isEmpty(), "paramLists cannot be empty")
        CJC_ASSERT_WITH_MSG(body.paramLists[0].params.size > 1,
            "at least 2 parameters expected for classInit function")
        let strTy = body.paramLists[0].params[1].GetTy().getOrThrow()
        let jclass = CreateCall(jclassInitFuncDecl.getOrThrow(), curFile,
            (ASTCloner.Clone(env) as Expr).getOrThrow(),
            CreateLitConstExpr(LitConstKind.STRING, typeSignature, strTy))
        let fieldSig = CreateCall(parseSignatureFuncDecl.getOrThrow(), curFile,
            CreateLitConstExpr(LitConstKind.STRING, fieldSignature, strTy))
        let fieldIDArgs = ArrayList<FuncArg>()
        fieldIDArgs.add(CreateFuncArg((ASTCloner.Clone(env) as Expr).getOrThrow()))
        fieldIDArgs.add(CreateFuncArg(jclass))
        fieldIDArgs.add(CreateFuncArg(CreateLitConstExpr(LitConstKind.STRING, fieldName, strTy)))
        fieldIDArgs.add(CreateFuncArg(fieldSig))
        let fieldID = CreateCall(fieldIDFuncDecl.getOrThrow(), curFile, args: fieldIDArgs)
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg((ASTCloner.Clone(env) as Expr).getOrThrow()))
        args.add(CreateFuncArg(obj))
        args.add(CreateFuncArg(fieldID))
        return Some(CreateCall(funcDecl.getOrThrow(), curFile, args: args))
    }

    public func CreateGetStaticFieldCall(env: Expr, typeSignature: String,
        fieldName: String, fieldSignature: String): Option<CallExpr> {
        let funcDecl = GetGetStaticFieldDecl()
        let jclassInitFuncDecl = GetJClassDecl()
        let parseSignatureFuncDecl = GetParseComponentSignatureDecl()
        let fieldIDFuncDecl = GetFieldIdConstrStatic()
        if (funcDecl.isNone() || jclassInitFuncDecl.isNone() || parseSignatureFuncDecl.isNone() ||
            fieldIDFuncDecl.isNone() || GetJavaEntityTy().isNone()) {
            return None
        }
        let curFile = env.curFile.getOrThrow()
        let body = jclassInitFuncDecl.getOrThrow().funcBody.getOrThrow()
        CJC_ASSERT_WITH_MSG(!body.paramLists.isEmpty(), "paramLists cannot be empty")
        CJC_ASSERT_WITH_MSG(body.paramLists[0].params.size > 1,
            "at least 2 parameters expected for classInit function")
        let strTy = body.paramLists[0].params[1].GetTy().getOrThrow()
        let jclass = CreateCall(jclassInitFuncDecl.getOrThrow(), curFile,
            (ASTCloner.Clone(env) as Expr).getOrThrow(),
            CreateLitConstExpr(LitConstKind.STRING, typeSignature, strTy))
        let fieldSig = CreateCall(parseSignatureFuncDecl.getOrThrow(), curFile,
            CreateLitConstExpr(LitConstKind.STRING, fieldSignature, strTy))
        let fieldIDArgs = ArrayList<FuncArg>()
        fieldIDArgs.add(CreateFuncArg((ASTCloner.Clone(env) as Expr).getOrThrow()))
        fieldIDArgs.add(CreateFuncArg((ASTCloner.Clone(jclass) as Expr).getOrThrow()))
        fieldIDArgs.add(CreateFuncArg(CreateLitConstExpr(LitConstKind.STRING, fieldName, strTy)))
        fieldIDArgs.add(CreateFuncArg(fieldSig))
        let fieldID = CreateCall(fieldIDFuncDecl.getOrThrow(), curFile, args: fieldIDArgs)
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg((ASTCloner.Clone(env) as Expr).getOrThrow()))
        args.add(CreateFuncArg(jclass))
        args.add(CreateFuncArg(fieldID))
        return Some(CreateCall(funcDecl.getOrThrow(), curFile, args: args))
    }

    private func CreateFieldStoreCall(fd: FuncDecl, curFile: File, args: ArrayList<FuncArg>,
        value: Expr): CallExpr {
        if (fd.GetGeneric().isNone()) {
            return CreateCall(fd, curFile, args: args)
        }
        if (let None <- value.GetTy()) {
            return CreateCall(fd, curFile, args: args)
        }
        let valueTy = value.GetTy().getOrThrow()
        let fdRef = WithinFile<RefExpr>(CreateRefExpr(fd), curFile)
        fdRef.instTys.add(valueTy)
        fdRef.typeArguments.add(CreateType(valueTy))
        fdRef.SetTy(typeManager.GetInstantiatedTy(fd.GetTy().getOrThrow(), GenerateTypeMapping(fd, fdRef.instTys)))
        let funcTy = (fdRef.GetTy().getOrThrow() as FuncTy).getOrThrow()
        return CreateCallExpr(fdRef, args, Some(fd), funcTy.retTy, CallKind.CALL_DECLARED_FUNCTION)
    }

    public func CreateSetFieldCall(env: Expr, obj: Expr, signature: MemberJNISignature,
        value: Expr): Option<CallExpr> {
        let funcDecl = GetSetFieldDecl()
        let jclassInitFuncDecl = GetJClassDecl()
        let parseSignatureFuncDecl = GetParseComponentSignatureDecl()
        let fieldIDFuncDecl = GetFieldIdConstr()
        if (funcDecl.isNone() || jclassInitFuncDecl.isNone() ||
            parseSignatureFuncDecl.isNone() || fieldIDFuncDecl.isNone()) {
            return None
        }
        let curFile = value.curFile.getOrThrow()
        let body = jclassInitFuncDecl.getOrThrow().funcBody.getOrThrow()
        CJC_ASSERT_WITH_MSG(!body.paramLists.isEmpty(), "paramLists cannot be empty")
        CJC_ASSERT_WITH_MSG(body.paramLists[0].params.size > 1,
            "at least 2 parameters expected for classInit function")
        let strTy = body.paramLists[0].params[1].GetTy().getOrThrow()
        let typeExpr = CreateLitConstExpr(LitConstKind.STRING, signature.classTypeSignature, strTy)
        typeExpr.curFile = Some(curFile)
        let nameExpr = CreateLitConstExpr(LitConstKind.STRING, signature.name, strTy)
        nameExpr.curFile = Some(curFile)
        let signatureExpr = CreateLitConstExpr(LitConstKind.STRING, signature.signature, strTy)
        signatureExpr.curFile = Some(curFile)
        let jclass = CreateCall(jclassInitFuncDecl.getOrThrow(), curFile,
            (ASTCloner.Clone(env) as Expr).getOrThrow(), typeExpr)
        let fieldSignature = CreateCall(parseSignatureFuncDecl.getOrThrow(), curFile, signatureExpr)
        let idArgs = ArrayList<FuncArg>()
        idArgs.add(CreateFuncArg((ASTCloner.Clone(env) as Expr).getOrThrow()))
        idArgs.add(CreateFuncArg(jclass))
        idArgs.add(CreateFuncArg(nameExpr))
        idArgs.add(CreateFuncArg(fieldSignature))
        let fieldID = CreateCall(fieldIDFuncDecl.getOrThrow(), curFile, args: idArgs)
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg((ASTCloner.Clone(env) as Expr).getOrThrow()))
        args.add(CreateFuncArg(obj))
        args.add(CreateFuncArg(fieldID))
        args.add(CreateFuncArg(value))
        return Some(CreateFieldStoreCall(funcDecl.getOrThrow(), curFile, args, value))
    }

    public func CreateSetStaticFieldCall(env: Expr, typeSignature: String, fieldName: String,
        fieldSignature: String, value: Expr): Option<CallExpr> {
        let funcDecl = GetSetStaticFieldDecl()
        let jclassInitFuncDecl = GetJClassDecl()
        let parseSignatureFuncDecl = GetParseComponentSignatureDecl()
        let fieldIDFuncDecl = GetFieldIdConstrStatic()
        if (funcDecl.isNone() || jclassInitFuncDecl.isNone() ||
            parseSignatureFuncDecl.isNone() || fieldIDFuncDecl.isNone()) {
            return None
        }
        let curFile = value.curFile.getOrThrow()
        let body = jclassInitFuncDecl.getOrThrow().funcBody.getOrThrow()
        CJC_ASSERT_WITH_MSG(!body.paramLists.isEmpty(), "paramLists cannot be empty")
        CJC_ASSERT_WITH_MSG(body.paramLists[0].params.size > 1,
            "at least 2 parameters expected for classInit function")
        let strTy = body.paramLists[0].params[1].GetTy().getOrThrow()
        let typeExpr = CreateLitConstExpr(LitConstKind.STRING, typeSignature, strTy)
        typeExpr.curFile = Some(curFile)
        let nameExpr = CreateLitConstExpr(LitConstKind.STRING, fieldName, strTy)
        nameExpr.curFile = Some(curFile)
        let signatureExpr = CreateLitConstExpr(LitConstKind.STRING, fieldSignature, strTy)
        signatureExpr.curFile = Some(curFile)
        let jclass = CreateCall(jclassInitFuncDecl.getOrThrow(), curFile,
            (ASTCloner.Clone(env) as Expr).getOrThrow(), typeExpr)
        let parsedSignature = CreateCall(parseSignatureFuncDecl.getOrThrow(), curFile, signatureExpr)
        let idArgs = ArrayList<FuncArg>()
        idArgs.add(CreateFuncArg((ASTCloner.Clone(env) as Expr).getOrThrow()))
        idArgs.add(CreateFuncArg((ASTCloner.Clone(jclass) as Expr).getOrThrow()))
        idArgs.add(CreateFuncArg(nameExpr))
        idArgs.add(CreateFuncArg(parsedSignature))
        let fieldID = CreateCall(fieldIDFuncDecl.getOrThrow(), curFile, args: idArgs)
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg((ASTCloner.Clone(env) as Expr).getOrThrow()))
        args.add(CreateFuncArg(jclass))
        args.add(CreateFuncArg(fieldID))
        args.add(CreateFuncArg(value))
        return Some(CreateFieldStoreCall(funcDecl.getOrThrow(), curFile, args, value))
    }
}
