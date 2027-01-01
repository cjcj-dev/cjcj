package cjcj::sema.NativeFFI

import std.collection.*
import std.convert.*
import cjcj::ast.*
import cjcj::sema.TypeManager
import cjcj::sema.GenerateTypeMapping
import cjcj::utils.*

private let JAVA_CONSTRUCTOR: String = "<init>"
private let markerClassDecl: ClassDecl = CreateConstructorMarkerClassDecl()

/**
 * Builders for JNI object creation, method calls, field accesses and the class/member ID lookups they need.
 * Each builder looks up every interop decl before testing any of them, so that all missing decls are diagnosed.
 */
extend InteropLibBridge {
    public func CreateCFFIArrayLengthGetCall(javarefExpr: Expr,
        curFile: Option<File>): Option<CallExpr> {
        let args = ArrayList<FuncArg>([
            CreateFuncArg(CreateGetJniEnvCall(curFile).getOrThrow()),
            CreateFuncArg(javarefExpr)
        ])
        return CreateCall(GetJavaArrayGetLengthDecl(), curFile, args: args)
    }

    public func CreateCFFINewJavaArrayCall(jniEnv: Expr, params: FuncParamList): Option<CallExpr> {
        CJC_ASSERT_WITH_MSG(params.params.size == 2, "expected 2 params: 'length', '$jniType'.")
        let curFile = jniEnv.curFile.getOrThrow()
        let args = ArrayList<FuncArg>([
            CreateFuncArg(jniEnv),
            CreateFuncArg(WithinFile<RefExpr>(CreateRefExpr(params.params[1]), curFile)),
            CreateFuncArg(WithinFile<RefExpr>(CreateRefExpr(params.params[0]), curFile))
        ])
        return CreateCall(GetNewJavaArrayDecl(), Some(curFile), args: args)
    }

    public func CreateNewJavaObjectCall(env: Expr, classTypeSignature: String,
        constructorSignature: String, callArgs: ArrayList<Expr>): Option<CallExpr> {
        let funcDeclOpt = GetNewJavaObjectDecl()
        let jclassDeclOpt = GetJClassDecl()
        let parseDeclOpt = GetParseMethodSignatureDecl()
        let callNestDeclOpt = GetCallNestDecl()
        let methodIDDeclOpt = GetMethodIdConstr()
        let funcDecl = funcDeclOpt ?? return None
        let jclassDecl = jclassDeclOpt ?? return None
        let parseDecl = parseDeclOpt ?? return None
        let callNestDecl = callNestDeclOpt ?? return None
        let methodIDDecl = methodIDDeclOpt ?? return None
        let curFile = env.curFile.getOrThrow()
        let classBody = BodyOf(jclassDecl)
        let nestBody = BodyOf(callNestDecl)
        CJC_ASSERT_WITH_MSG(!classBody.paramLists.isEmpty(), "paramLists cannot be empty")
        CJC_ASSERT_WITH_MSG(classBody.paramLists[0].params.size > 1,
            "at least 2 parameters expected for classInit function")
        CJC_ASSERT_WITH_MSG(!nestBody.paramLists.isEmpty(), "paramLists cannot be empty")
        CJC_ASSERT_WITH_MSG(!nestBody.paramLists[0].params.isEmpty(),
            "at least 1 parameter expected for callNestInit function")
        let strTy = TyOf(classBody.paramLists[0].params[1])
        let intTy = TyOf(nestBody.paramLists[0].params[0])
        let classExpr = CreateLitConstExpr(LitConstKind.STRING, classTypeSignature, strTy)
        classExpr.curFile = Some(curFile)
        let ctorSignatureExpr = CreateLitConstExpr(LitConstKind.STRING, constructorSignature, strTy)
        ctorSignatureExpr.curFile = Some(curFile)
        let methodNameExpr = CreateLitConstExpr(LitConstKind.STRING, JAVA_CONSTRUCTOR, strTy)
        methodNameExpr.curFile = Some(curFile)
        let jclass = CreateCall(jclassDecl, curFile,
            CloneExpr(env), classExpr)
        let parsedSignature = CreateCall(parseDecl, curFile, ctorSignatureExpr)
        let idArgs = ArrayList<FuncArg>([
            CreateFuncArg(CloneExpr(env)),
            CreateFuncArg(CloneExpr(jclass)),
            CreateFuncArg(methodNameExpr),
            CreateFuncArg(parsedSignature)
        ])
        let methodID = CreateCall(methodIDDecl, curFile, args: idArgs)
        let arrayDecl = importManager.GetCoreDecl(STD_LIB_ARRAY) ?? return None
        let arrayTy = typeManager.GetStructTy((arrayDecl as StructDecl).getOrThrow(),
            [GetJavaEntityTy().getOrThrow()])
        let argsSize = CreateLitConstExpr(LitConstKind.INTEGER, callArgs.size.toString(), intTy)
        let argsAsArray = WithinFile<ArrayLit>(CreateArrayLit(callArgs, arrayTy), curFile)
        let callNest = CreateCall(callNestDecl, curFile, argsSize)
        let args = ArrayList<FuncArg>([
            CreateFuncArg(CloneExpr(env)),
            CreateFuncArg(jclass),
            CreateFuncArg(methodID),
            CreateFuncArg(argsAsArray),
            CreateFuncArg(callNest)
        ])
        return Some(CreateCall(funcDecl, curFile, args: args))
    }

    public func CreateCallMethodCall(env: Expr, obj: Expr, signature: MemberJNISignature,
        callArgs: ArrayList<Expr>, curFile: File, virt!: Bool = true): Option<CallExpr> {
        let funcDeclOpt = if (virt) { GetCallMethodDecl() } else { GetNonVirtualCallMethodDecl() }
        let jclassDeclOpt = GetJClassDecl()
        let parseDeclOpt = GetParseMethodSignatureDecl()
        let callNestDeclOpt = GetCallNestDecl()
        let methodIDDeclOpt = GetMethodIdConstr()
        let funcDecl = funcDeclOpt ?? return None
        let jclassDecl = jclassDeclOpt ?? return None
        let parseDecl = parseDeclOpt ?? return None
        let callNestDecl = callNestDeclOpt ?? return None
        let methodIDDecl = methodIDDeclOpt ?? return None
        let classBody = BodyOf(jclassDecl)
        let nestBody = BodyOf(callNestDecl)
        CJC_ASSERT_WITH_MSG(!classBody.paramLists.isEmpty(), "paramLists cannot be empty")
        CJC_ASSERT_WITH_MSG(classBody.paramLists[0].params.size > 1,
            "at least 2 parameters expected for classInit function")
        CJC_ASSERT_WITH_MSG(!nestBody.paramLists.isEmpty(), "paramLists cannot be empty")
        CJC_ASSERT_WITH_MSG(!nestBody.paramLists[0].params.isEmpty(),
            "at least 1 parameter expected for callNestInit function")
        let strTy = TyOf(classBody.paramLists[0].params[1])
        let intTy = TyOf(nestBody.paramLists[0].params[0])
        let classExpr = CreateLitConstExpr(LitConstKind.STRING, signature.classTypeSignature, strTy)
        classExpr.curFile = Some(curFile)
        let nameExpr = CreateLitConstExpr(LitConstKind.STRING, signature.name, strTy)
        nameExpr.curFile = Some(curFile)
        let signatureExpr = CreateLitConstExpr(LitConstKind.STRING, signature.signature, strTy)
        signatureExpr.curFile = Some(curFile)
        let jclass = CreateCall(jclassDecl, curFile,
            CloneExpr(env), classExpr)
        let parsedSignature = CreateCall(parseDecl, curFile, signatureExpr)
        let idArgs = ArrayList<FuncArg>([
            CreateFuncArg(CloneExpr(env)),
            CreateFuncArg(jclass),
            CreateFuncArg(nameExpr),
            CreateFuncArg(parsedSignature)
        ])
        let methodID = CreateCall(methodIDDecl, curFile, args: idArgs)
        let arrayDecl = importManager.GetCoreDecl(STD_LIB_ARRAY) ?? return None
        if (GetJavaEntityTy().isNone()) {
            return None
        }
        let arrayTy = typeManager.GetStructTy((arrayDecl as StructDecl).getOrThrow(),
            [GetJavaEntityTy().getOrThrow()])
        let callNest = CreateCall(callNestDecl, curFile,
            CreateLitConstExpr(LitConstKind.INTEGER, callArgs.size.toString(), intTy))
        let args = ArrayList<FuncArg>([
            CreateFuncArg(CloneExpr(env)),
            CreateFuncArg(obj),
            CreateFuncArg(methodID),
            CreateFuncArg(CreateArrayLit(callArgs, arrayTy)),
            CreateFuncArg(callNest)
        ])
        return Some(CreateCall(funcDecl, curFile, args: args))
    }

    public func CreateCallStaticMethodCall(env: Expr, signature: MemberJNISignature,
        callArgs: ArrayList<Expr>, curFile: File): Option<CallExpr> {
        let funcDeclOpt = GetCallStaticMethodDecl()
        let jclassDeclOpt = GetJClassDecl()
        let parseDeclOpt = GetParseMethodSignatureDecl()
        let callNestDeclOpt = GetCallNestDecl()
        let methodIDDeclOpt = GetMethodIdConstrStatic()
        let funcDecl = funcDeclOpt ?? return None
        let jclassDecl = jclassDeclOpt ?? return None
        let parseDecl = parseDeclOpt ?? return None
        let callNestDecl = callNestDeclOpt ?? return None
        let methodIDDecl = methodIDDeclOpt ?? return None
        let classBody = BodyOf(jclassDecl)
        let nestBody = BodyOf(callNestDecl)
        CJC_ASSERT_WITH_MSG(!classBody.paramLists.isEmpty(), "paramLists cannot be empty")
        CJC_ASSERT_WITH_MSG(classBody.paramLists[0].params.size > 1,
            "at least 2 parameters expected for classInit function")
        CJC_ASSERT_WITH_MSG(!nestBody.paramLists.isEmpty(), "paramLists cannot be empty")
        CJC_ASSERT_WITH_MSG(!nestBody.paramLists[0].params.isEmpty(),
            "at least 1 parameter expected for callNestInit function")
        let strTy = TyOf(classBody.paramLists[0].params[1])
        let intTy = TyOf(nestBody.paramLists[0].params[0])
        let classExpr = CreateLitConstExpr(LitConstKind.STRING, signature.classTypeSignature, strTy)
        classExpr.curFile = Some(curFile)
        let nameExpr = CreateLitConstExpr(LitConstKind.STRING, signature.name, strTy)
        nameExpr.curFile = Some(curFile)
        let signatureExpr = CreateLitConstExpr(LitConstKind.STRING, signature.signature, strTy)
        signatureExpr.curFile = Some(curFile)
        let jclass = CreateCall(jclassDecl, curFile,
            CloneExpr(env), classExpr)
        let parsedSignature = CreateCall(parseDecl, curFile, signatureExpr)
        let idArgs = ArrayList<FuncArg>([
            CreateFuncArg(CloneExpr(env)),
            CreateFuncArg(CloneExpr(jclass)),
            CreateFuncArg(nameExpr),
            CreateFuncArg(parsedSignature)
        ])
        let methodID = CreateCall(methodIDDecl, curFile, args: idArgs)
        let arrayDecl = importManager.GetCoreDecl(STD_LIB_ARRAY) ?? return None
        if (GetJavaEntityTy().isNone()) {
            return None
        }
        let arrayTy = typeManager.GetStructTy((arrayDecl as StructDecl).getOrThrow(),
            [GetJavaEntityTy().getOrThrow()])
        let callNest = CreateCall(callNestDecl, curFile,
            CreateLitConstExpr(LitConstKind.INTEGER, callArgs.size.toString(), intTy))
        let args = ArrayList<FuncArg>([
            CreateFuncArg(CloneExpr(env)),
            CreateFuncArg(jclass),
            CreateFuncArg(methodID),
            CreateFuncArg(CreateArrayLit(callArgs, arrayTy)),
            CreateFuncArg(callNest)
        ])
        return Some(CreateCall(funcDecl, curFile, args: args))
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
            TyOf(javaEntityKindDecl),
            WithinFile<RefExpr>(CreateRefExpr(GetJavaEntityKindJObject()), curFile))
        if (kind == ArrayOperationKind.GET) {
            let args = ArrayList<FuncArg>([
                CreateFuncArg(jniEnv),
                CreateFuncArg(primitiveKind),
                CreateFuncArg(obj),
                CreateFuncArg(WithinFile<RefExpr>(CreateRefExpr(indexArg), curFile))
            ])
            if (let Some(call) <- CreateCall(funcDecl, Some(curFile), args: args)) { return Some(call) }
            return None
        }
        let valueArg = params.params[1]
        let paramRef = WithinFile<RefExpr>(CreateRefExpr(valueArg), curFile)
        let valueEntity: Expr = if (TyOf(valueArg).name == INTEROPLIB_CFFI_JAVA_ENTITY) {
            paramRef
        } else {
            CreateMatchByTypeArgument(genericParam,
                GenerateTypeMappingWithSelector(
                    { selectedKind: TypeKind, selectedTy: Ty =>
                        SelectEntityWrapperByTypeKind(selectedKind, selectedTy, valueArg, Some(curFile))
                    }),
                GetJavaEntityDecl().getOrThrow().GetTy().getOrThrow(),
                CreateMemberAccess(CreateMatchWithTypeCast(paramRef, TyOf(jObject)).getOrThrow(),
                    javaRef))
        }
        let args = ArrayList<FuncArg>([
            CreateFuncArg(jniEnv),
            CreateFuncArg(primitiveKind),
            CreateFuncArg(obj),
            CreateFuncArg(WithinFile<RefExpr>(CreateRefExpr(indexArg), curFile)),
            CreateFuncArg(valueEntity)
        ])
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
        let fd = GetGetClassDecl() ?? return None
        CJC_ASSERT_WITH_MSG(!BodyOf(fd).paramLists.isEmpty(), "paramLists cannot be empty")
        CJC_ASSERT_WITH_MSG(BodyOf(fd).paramLists[0].params.size == 2, "expected 2 parameters")
        let strTy = TyOf(utils.GetStringDecl())
        let classNameExpr = CreateLitConstExpr(LitConstKind.STRING, className, strTy)
        classNameExpr.curFile = Some(curFile)
        let args = ArrayList<FuncArg>([CreateFuncArg(CloneExpr(envPtr)), CreateFuncArg(classNameExpr)])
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
        let strTy = TyOf(utils.GetStringDecl())
        let methodName = CreateLitConstExpr(LitConstKind.STRING, name, strTy)
        let signatureStr = CreateLitConstExpr(LitConstKind.STRING, signature, strTy)
        methodName.curFile = env.curFile
        signatureStr.curFile = env.curFile
        let args = ArrayList<FuncArg>([
            CreateFuncArg(CloneExpr(env)),
            CreateFuncArg(clazz),
            CreateFuncArg(methodName),
            CreateFuncArg(signatureStr)
        ])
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
        let strTy = TyOf(utils.GetStringDecl())
        let fieldNameLit = CreateLitConstExpr(LitConstKind.STRING, name, strTy)
        let fieldSignatureLit = CreateLitConstExpr(LitConstKind.STRING, signature, strTy)
        fieldNameLit.curFile = env.curFile
        fieldSignatureLit.curFile = env.curFile
        let args = ArrayList<FuncArg>([
            CreateFuncArg(CloneExpr(env)),
            CreateFuncArg(clazz),
            CreateFuncArg(fieldNameLit),
            CreateFuncArg(fieldSignatureLit)
        ])
        return CreateCall(fd, env.curFile, args: args)
    }

    public func CreateNewJavaObjectLambdaNodes(curFile: File, ctor: FuncDecl,
        callArgs: ArrayList<Expr>): Option<ArrayList<Node>> {
        let env = CreateGetJniEnvCall(Some(curFile)) ?? return None
        let signature = MemberJNISignature(utils, ctor)
        signature.name = JAVA_CONSTRUCTOR
        let local = CreateNewJavaObjectCall(env, signature.classTypeSignature, signature.signature, callArgs) ??
            return None
        let nodes = ArrayList<Node>()
        let callRes = CreateTmpVarDecl(None, Some((local as Expr).getOrThrow()))
        callRes.curFile = Some(curFile)
        if (let Some(ty) <- local.GetTy()) {
            callRes.SetTy(ty)
        }
        nodes.add(callRes)
        let pendingEnv = CloneExpr(env)
        if (let Some(pending) <- CreateJNIHandlePendingExceptionCall(pendingEnv)) {
            nodes.add(pending)
        }
        let asObj = CreateAsJniJobjectCall(WithinFile<RefExpr>(CreateRefExpr(callRes), curFile)) ?? return None
        let swapEnv = CloneExpr(env)
        let swapped = CreateSwapLocalWithGlobalRefCall(swapEnv, asObj) ?? return None
        let entity = CreateJavaEntityJobjectCall(swapped)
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
        let funcDeclOpt = GetGetFieldDecl()
        let jclassInitFuncDeclOpt = GetJClassDecl()
        let parseSignatureFuncDeclOpt = GetParseComponentSignatureDecl()
        let fieldIDFuncDeclOpt = GetFieldIdConstr()
        let funcDecl = funcDeclOpt ?? return None
        let jclassInitFuncDecl = jclassInitFuncDeclOpt ?? return None
        let parseSignatureFuncDecl = parseSignatureFuncDeclOpt ?? return None
        let fieldIDFuncDecl = fieldIDFuncDeclOpt ?? return None
        let curFile = obj.curFile.getOrThrow()
        let body = BodyOf(jclassInitFuncDecl)
        CJC_ASSERT_WITH_MSG(!body.paramLists.isEmpty(), "paramLists cannot be empty")
        CJC_ASSERT_WITH_MSG(body.paramLists[0].params.size > 1,
            "at least 2 parameters expected for classInit function")
        let strTy = TyOf(body.paramLists[0].params[1])
        let jclass = CreateCall(jclassInitFuncDecl, curFile,
            CloneExpr(env),
            CreateLitConstExpr(LitConstKind.STRING, typeSignature, strTy))
        let fieldSig = CreateCall(parseSignatureFuncDecl, curFile,
            CreateLitConstExpr(LitConstKind.STRING, fieldSignature, strTy))
        let fieldIDArgs = ArrayList<FuncArg>([
            CreateFuncArg(CloneExpr(env)),
            CreateFuncArg(jclass),
            CreateFuncArg(CreateLitConstExpr(LitConstKind.STRING, fieldName, strTy)),
            CreateFuncArg(fieldSig)
        ])
        let fieldID = CreateCall(fieldIDFuncDecl, curFile, args: fieldIDArgs)
        let args = ArrayList<FuncArg>([CreateFuncArg(CloneExpr(env)), CreateFuncArg(obj), CreateFuncArg(fieldID)])
        return Some(CreateCall(funcDecl, curFile, args: args))
    }

    public func CreateGetStaticFieldCall(env: Expr, typeSignature: String,
        fieldName: String, fieldSignature: String): Option<CallExpr> {
        let funcDeclOpt = GetGetStaticFieldDecl()
        let jclassInitFuncDeclOpt = GetJClassDecl()
        let parseSignatureFuncDeclOpt = GetParseComponentSignatureDecl()
        let fieldIDFuncDeclOpt = GetFieldIdConstrStatic()
        let funcDecl = funcDeclOpt ?? return None
        let jclassInitFuncDecl = jclassInitFuncDeclOpt ?? return None
        let parseSignatureFuncDecl = parseSignatureFuncDeclOpt ?? return None
        let fieldIDFuncDecl = fieldIDFuncDeclOpt ?? return None
        if (GetJavaEntityTy().isNone()) {
            return None
        }
        let curFile = env.curFile.getOrThrow()
        let body = BodyOf(jclassInitFuncDecl)
        CJC_ASSERT_WITH_MSG(!body.paramLists.isEmpty(), "paramLists cannot be empty")
        CJC_ASSERT_WITH_MSG(body.paramLists[0].params.size > 1,
            "at least 2 parameters expected for classInit function")
        let strTy = TyOf(body.paramLists[0].params[1])
        let jclass = CreateCall(jclassInitFuncDecl, curFile,
            CloneExpr(env),
            CreateLitConstExpr(LitConstKind.STRING, typeSignature, strTy))
        let fieldSig = CreateCall(parseSignatureFuncDecl, curFile,
            CreateLitConstExpr(LitConstKind.STRING, fieldSignature, strTy))
        let fieldIDArgs = ArrayList<FuncArg>([
            CreateFuncArg(CloneExpr(env)),
            CreateFuncArg(CloneExpr(jclass)),
            CreateFuncArg(CreateLitConstExpr(LitConstKind.STRING, fieldName, strTy)),
            CreateFuncArg(fieldSig)
        ])
        let fieldID = CreateCall(fieldIDFuncDecl, curFile, args: fieldIDArgs)
        let args = ArrayList<FuncArg>([CreateFuncArg(CloneExpr(env)), CreateFuncArg(jclass), CreateFuncArg(fieldID)])
        return Some(CreateCall(funcDecl, curFile, args: args))
    }

    private func CreateFieldStoreCall(fd: FuncDecl, curFile: File, args: ArrayList<FuncArg>,
        value: Expr): CallExpr {
        if (fd.GetGeneric().isNone()) {
            return CreateCall(fd, curFile, args: args)
        }
        let valueTy = value.GetTy() ?? return CreateCall(fd, curFile, args: args)
        let fdRef = WithinFile<RefExpr>(CreateRefExpr(fd), curFile)
        fdRef.instTys.add(valueTy)
        fdRef.typeArguments.add(CreateType(valueTy))
        fdRef.SetTy(typeManager.GetInstantiatedTy(TyOf(fd), GenerateTypeMapping(fd, fdRef.instTys)))
        let funcTy = (TyOf(fdRef) as FuncTy).getOrThrow()
        return CreateCallExpr(fdRef, args, Some(fd), funcTy.retTy, CallKind.CALL_DECLARED_FUNCTION)
    }

    public func CreateSetFieldCall(env: Expr, obj: Expr, signature: MemberJNISignature,
        value: Expr): Option<CallExpr> {
        let funcDeclOpt = GetSetFieldDecl()
        let jclassInitFuncDeclOpt = GetJClassDecl()
        let parseSignatureFuncDeclOpt = GetParseComponentSignatureDecl()
        let fieldIDFuncDeclOpt = GetFieldIdConstr()
        let funcDecl = funcDeclOpt ?? return None
        let jclassInitFuncDecl = jclassInitFuncDeclOpt ?? return None
        let parseSignatureFuncDecl = parseSignatureFuncDeclOpt ?? return None
        let fieldIDFuncDecl = fieldIDFuncDeclOpt ?? return None
        let curFile = value.curFile.getOrThrow()
        let body = BodyOf(jclassInitFuncDecl)
        CJC_ASSERT_WITH_MSG(!body.paramLists.isEmpty(), "paramLists cannot be empty")
        CJC_ASSERT_WITH_MSG(body.paramLists[0].params.size > 1,
            "at least 2 parameters expected for classInit function")
        let strTy = TyOf(body.paramLists[0].params[1])
        let typeExpr = CreateLitConstExpr(LitConstKind.STRING, signature.classTypeSignature, strTy)
        typeExpr.curFile = Some(curFile)
        let nameExpr = CreateLitConstExpr(LitConstKind.STRING, signature.name, strTy)
        nameExpr.curFile = Some(curFile)
        let signatureExpr = CreateLitConstExpr(LitConstKind.STRING, signature.signature, strTy)
        signatureExpr.curFile = Some(curFile)
        let jclass = CreateCall(jclassInitFuncDecl, curFile,
            CloneExpr(env), typeExpr)
        let fieldSignature = CreateCall(parseSignatureFuncDecl, curFile, signatureExpr)
        let idArgs = ArrayList<FuncArg>([
            CreateFuncArg(CloneExpr(env)),
            CreateFuncArg(jclass),
            CreateFuncArg(nameExpr),
            CreateFuncArg(fieldSignature)
        ])
        let fieldID = CreateCall(fieldIDFuncDecl, curFile, args: idArgs)
        let args = ArrayList<FuncArg>([
            CreateFuncArg(CloneExpr(env)),
            CreateFuncArg(obj),
            CreateFuncArg(fieldID),
            CreateFuncArg(value)
        ])
        return Some(CreateFieldStoreCall(funcDecl, curFile, args, value))
    }

    public func CreateSetStaticFieldCall(env: Expr, typeSignature: String, fieldName: String,
        fieldSignature: String, value: Expr): Option<CallExpr> {
        let funcDeclOpt = GetSetStaticFieldDecl()
        let jclassInitFuncDeclOpt = GetJClassDecl()
        let parseSignatureFuncDeclOpt = GetParseComponentSignatureDecl()
        let fieldIDFuncDeclOpt = GetFieldIdConstrStatic()
        let funcDecl = funcDeclOpt ?? return None
        let jclassInitFuncDecl = jclassInitFuncDeclOpt ?? return None
        let parseSignatureFuncDecl = parseSignatureFuncDeclOpt ?? return None
        let fieldIDFuncDecl = fieldIDFuncDeclOpt ?? return None
        let curFile = value.curFile.getOrThrow()
        let body = BodyOf(jclassInitFuncDecl)
        CJC_ASSERT_WITH_MSG(!body.paramLists.isEmpty(), "paramLists cannot be empty")
        CJC_ASSERT_WITH_MSG(body.paramLists[0].params.size > 1,
            "at least 2 parameters expected for classInit function")
        let strTy = TyOf(body.paramLists[0].params[1])
        let typeExpr = CreateLitConstExpr(LitConstKind.STRING, typeSignature, strTy)
        typeExpr.curFile = Some(curFile)
        let nameExpr = CreateLitConstExpr(LitConstKind.STRING, fieldName, strTy)
        nameExpr.curFile = Some(curFile)
        let signatureExpr = CreateLitConstExpr(LitConstKind.STRING, fieldSignature, strTy)
        signatureExpr.curFile = Some(curFile)
        let jclass = CreateCall(jclassInitFuncDecl, curFile,
            CloneExpr(env), typeExpr)
        let parsedSignature = CreateCall(parseSignatureFuncDecl, curFile, signatureExpr)
        let idArgs = ArrayList<FuncArg>([
            CreateFuncArg(CloneExpr(env)),
            CreateFuncArg(CloneExpr(jclass)),
            CreateFuncArg(nameExpr),
            CreateFuncArg(parsedSignature)
        ])
        let fieldID = CreateCall(fieldIDFuncDecl, curFile, args: idArgs)
        let args = ArrayList<FuncArg>([
            CreateFuncArg(CloneExpr(env)),
            CreateFuncArg(jclass),
            CreateFuncArg(fieldID),
            CreateFuncArg(value)
        ])
        return Some(CreateFieldStoreCall(funcDecl, curFile, args, value))
    }
}
