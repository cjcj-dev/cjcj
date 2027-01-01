package cjcj::sema.NativeFFI

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::sema.TypeManager
import cjcj::sema.CreateThrowException
import cjcj::sema.GenerateTypeMapping
import cjcj::utils.*

private func IsWrappingConstructorOfJavaImpl(refWrapperMember: Decl): Bool {
    if (!refWrapperMember.TestAttr(Attribute.CONSTRUCTOR) ||
        !refWrapperMember.TestAttr(Attribute.COMPILER_ADD)) {
        return false
    }
    if (let Some(ctor) <- (refWrapperMember as FuncDecl)) {
        if (let Some(body) <- ctor.funcBody) {
            if (!body.paramLists.isEmpty() && body.paramLists[0].params.size == 2) {
                let params = body.paramLists[0].params
                return InteropLibBridge.IsJavaEntityTy(params[0].GetTy().getOrThrow()) &&
                    params[1].GetTy().getOrThrow().kind == TypeKind.TYPE_INT64
            }
        }
    }
    return false
}

private func GetJavaImplWrappingConstructor(refWrapper: ClassDecl): FuncDecl {
    CJC_ASSERT(IsImplReferenceWrapper(refWrapper))
    for (member in refWrapper.GetMemberDeclPtrs()) {
        if (IsWrappingConstructorOfJavaImpl(member)) {
            return (member as FuncDecl).getOrThrow()
        }
    }
    CJC_ABORT()
    return FuncDecl()
}

/** Conversions between Cangjie values and `JavaEntity`/`jvalue`/`jobject` expressions. */
extend InteropLibBridge {
    public func CreateJavaEntityCall(file: Option<File>): Option<CallExpr> {
        let javaEntityDecl = GetJavaEntityDecl()
        if (let None <- javaEntityDecl) {
            return None
        }
        var suitableCtor: Option<FuncDecl> = None
        for (decl in javaEntityDecl.getOrThrow().body.getOrThrow().decls) {
            if (let Some(ctor) <- (decl as FuncDecl)) {
                CJC_ASSERT_WITH_MSG(!ctor.funcBody.getOrThrow().paramLists.isEmpty(),
                    "at least one paramLists expected")
                if (ctor.funcBody.getOrThrow().paramLists[0].params.isEmpty()) {
                    suitableCtor = Some(ctor)
                    break
                }
            }
        }
        if (let None <- suitableCtor) {
            diag.DiagnoseRefactor(BasicDiagKindRefactor.sema_member_not_imported,
                DEFAULT_POSITION, INTEROPLIB_CFFI_JAVA_ENTITY)
        }
        if (let Some(call) <- CreateCall(suitableCtor, file)) {
            call.callKind = CallKind.CALL_STRUCT_CREATION
            return Some(call)
        }
        return None
    }

    public func CreateJavaEntityJobjectCall(arg: Expr): Option<Expr> {
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(arg))
        if (let Some(call) <- CreateCall(GetCreateJavaEntityJobjectDecl(), arg.curFile, args: args)) {
            return Some(call)
        }
        return None
    }

    public func CreateJavaEntityNullCall(curFile: Option<File>): Option<Expr> {
        if (let Some(call) <- CreateCall(GetCreateJavaEntityNullDecl(), curFile)) {
            return Some(call)
        }
        return None
    }

    public func CreateJavaEntityFromOptionMirror(option: Expr, mirror: ClassLikeDecl): Expr {
        let curFile = option.curFile.getOrThrow()
        let optionTy = option.GetTy().getOrThrow()
        CJC_ASSERT_WITH_MSG(!optionTy.typeArgs.isEmpty(), "Option type must be generic")
        let mirrorTy = optionTy.typeArgs[0]
        let vp = CreateVarPattern(V_COMPILER, Some(mirrorTy))
        vp.curFile = Some(curFile)
        vp.varDecl.getOrThrow().curFile = Some(curFile)
        let javarefAccess = CreateJavaRefCall(
            WithinFile<RefExpr>(CreateRefExpr(vp.varDecl.getOrThrow()), curFile), mirror)

        let somePattern = EnumPattern()
        somePattern.SetTy(utils.GetOptionTy(mirrorTy))
        somePattern.constructor = Some(utils.CreateOptionSomeRef(mirrorTy))
        somePattern.patterns.add(vp)
        somePattern.curFile = Some(curFile)
        let caseSome = CreateMatchCase(somePattern, javarefAccess)

        let nonePattern = EnumPattern()
        nonePattern.constructor = Some(utils.CreateOptionNoneRef(mirrorTy))
        nonePattern.SetTy(nonePattern.constructor.getOrThrow().GetTy().getOrThrow())
        nonePattern.curFile = Some(curFile)
        let caseNone = CreateMatchCase(nonePattern, CreateJavaEntityNullCall(Some(curFile)).getOrThrow())
        let cases = ArrayList<MatchCase>()
        cases.add(caseSome)
        cases.add(caseNone)
        return WithinFile<MatchExpr>(
            CreateMatchExpr(option, cases, GetJavaEntityTy().getOrThrow()), curFile)
    }

    public func CreateMatchWithTypeCast(exprToCast: Expr, castTy: Ty): Option<MatchExpr> {
        let exceptionDecl: Option<ClassDecl> = if (let Some(decl) <- importManager.GetCoreDecl(CLASS_EXCEPTION)) {
            decl as ClassDecl
        } else {
            None
        }
        if (let None <- exceptionDecl) {
            return None
        }
        let castType = Type()
        castType.SetTy(castTy)
        let varPattern = CreateVarPattern(V_COMPILER, castType.GetTy())
        let curFile = exprToCast.curFile.getOrThrow()
        varPattern.curFile = Some(curFile)
        varPattern.varDecl.getOrThrow().curFile = Some(curFile)
        let varPatternRef = WithinFile<RefExpr>(
            CreateRefExpr(varPattern.varDecl.getOrThrow()), curFile)

        let typePattern = CreateTypePattern(varPattern, castType, exprToCast)
        typePattern.matchBeforeRuntime = false
        let exceptionCallArgs = ArrayList<Expr>()
        let message = CreateLitConstExpr(LitConstKind.STRING,
            "internal error: CreateMatchWithTypeCast(" + Ty.KindName(exprToCast.TyKind()) + " -> " +
                Ty.KindName(castTy.kind) + ")", utils.GetStringDecl().GetTy().getOrThrow())
        message.curFile = Some(curFile)
        exceptionCallArgs.add(message)

        let cases = ArrayList<MatchCase>()
        let castCase = CreateMatchCase(typePattern, varPatternRef)
        castCase.curFile = Some(curFile)
        cases.add(castCase)
        let throwCase = CreateMatchCase(WildcardPattern(),
            CreateThrowException(exceptionDecl.getOrThrow(), exceptionCallArgs, curFile, typeManager))
        throwCase.curFile = Some(curFile)
        cases.add(throwCase)
        return Some(WithinFile<MatchExpr>(CreateMatchExpr(exprToCast, cases, castTy), curFile))
    }

    public func CreateJavaEntityCall(arg: Expr): Option<Expr> {
        let javaEntityDecl = GetJavaEntityDecl()
        if (let None <- javaEntityDecl) {
            return None
        }
        let argTy = arg.GetTy().getOrThrow()
        if (let Some(classLikeTy) <- (argTy as ClassLikeTy)) {
            if (let Some(decl) <- classLikeTy.commonDecl) {
                if (decl.TestAnyAttr(Attribute.JAVA_FOREIGN, Attribute.JAVA_EXPORT)) {
                    return Some(CreateJavaRefCall(arg))
                }
            }
        } else if (argTy.IsCoreOptionType()) {
            CJC_ASSERT_WITH_MSG(!argTy.typeArgs.isEmpty(), "Option type must be generic")
            if (let Some(classLikeTy) <- (argTy.typeArgs[0] as ClassLikeTy)) {
                if (let Some(decl) <- classLikeTy.commonDecl) {
                    if (decl.TestAnyAttr(Attribute.JAVA_FOREIGN, Attribute.JAVA_EXPORT)) {
                        return Some(CreateJavaEntityFromOptionMirror(arg, decl))
                    }
                }
            }
        }
        var suitableCtor: Option<FuncDecl> = None
        for (decl in javaEntityDecl.getOrThrow().body.getOrThrow().decls) {
            if (let Some(ctor) <- (decl as FuncDecl)) {
                if (ctor.TestAttr(Attribute.CONSTRUCTOR)) {
                    let body = ctor.funcBody.getOrThrow()
                    CJC_ASSERT_WITH_MSG(!body.paramLists.isEmpty(), "paramLists cannot be empty")
                    if (body.paramLists[0].params.size == 1 &&
                        typeManager.IsTyEqual(argTy, body.paramLists[0].params[0].GetTy().getOrThrow())) {
                        suitableCtor = Some(ctor)
                    }
                }
            }
        }
        if (let None <- suitableCtor) {
            diag.DiagnoseRefactor(BasicDiagKindRefactor.sema_java_interop_not_supported,
                arg.begin, "Type " + argTy.name).Emit()
            return None
        }
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(arg))
        if (let Some(call) <- CreateCall(suitableCtor, arg.curFile, args: args)) {
            call.callKind = CallKind.CALL_STRUCT_CREATION
            return Some(call)
        }
        return None
    }

    public func JObjectToString(jobjectExpr: Expr, curFile: Option<File>): Option<Expr> {
        let entity = CreateJavaEntityJobjectCall(WithinFile<Expr>(jobjectExpr, curFile))
        if (let None <- entity) {
            return None
        }
        if (let Some(call) <- CreateJavaStringToCangjieCall(
            CreateGetJniEnvCall(curFile).getOrThrow(), entity.getOrThrow())) {
            return Some(call)
        }
        return None
    }

    public func OptionStringToJObject(optionExpr: Expr, jniEnv: FuncParam, outerDecl: Decl): Expr {
        let curFile = optionExpr.curFile.getOrThrow()
        return utils.CreateOptionMatch(optionExpr,
            { value: VarDecl =>
                let inner = WithinFile<RefExpr>(CreateRefExpr(value), curFile)
                let env = WithinFile<RefExpr>(CreateRefExpr(jniEnv), curFile)
                let entity = CreateCangjieStringToJavaCall(env, inner).getOrThrow()
                UnwrapJavaEntity(entity, GetJniJobjectTy(), outerDecl, toRaw: true).getOrThrow()
            },
            { => CreateJobjectNull() }, GetJniJobjectTy())
    }

    public func StringToJObject(cjStringExpr: Expr, curFile: Option<File>,
        jniEnvParam: FuncParam, outerDecl: Decl): Option<Expr> {
        let env = WithinFile<RefExpr>(CreateRefExpr(jniEnvParam), curFile)
        let entity = CreateCangjieStringToJavaCall(
            env, WithinFile<Expr>(cjStringExpr, curFile))
        if (let None <- entity) {
            return None
        }
        return UnwrapJavaEntity(WithinFile<Expr>(entity.getOrThrow(), curFile),
            GetJniJobjectTy(), outerDecl, toRaw: true)
    }

    public func WrapJavaEntity(cjExpr: Expr): Option<Expr> {
        let curFile = cjExpr.curFile.getOrThrow()
        if (cjExpr.TyKind() == TypeKind.TYPE_UNIT) {
            if (let Some(call) <- CreateJavaEntityCall(Some(curFile))) {
                return Some(call)
            }
            return None
        }
        if (IsOptionOfString(cjExpr.GetTy().getOrThrow())) {
            let matchExpr = utils.CreateOptionMatch(cjExpr,
                { value: VarDecl => WrapJavaEntity(
                    WithinFile<RefExpr>(CreateRefExpr(value), curFile)).getOrThrow() },
                { => CreateJavaEntityNullCall(Some(curFile)).getOrThrow() },
                GetJavaEntityTy().getOrThrow())
            return Some(WithinFile<Expr>(matchExpr, curFile))
        }
        if (cjExpr.GetTy().getOrThrow().IsString()) {
            if (let Some(call) <- CreateCangjieStringToJavaCall(
                CreateGetJniEnvCall(Some(curFile)).getOrThrow(), cjExpr)) {
                return Some(call)
            }
            return None
        }
        return CreateJavaEntityCall(cjExpr)
    }

    public func SelectEntityWrapperByTypeKind(_: TypeKind, ty: Ty,
        param: FuncParam, file: Option<File>): Expr {
        let paramRef = CreateRefExpr(param)
        paramRef.curFile = file
        return WrapJavaEntity(CreateMatchWithTypeCast(paramRef, ty).getOrThrow()).getOrThrow()
    }

    public func FindAsJObjectDecl(): Option<FuncDecl> {
        let entityDecl = GetJavaEntityDecl()
        if (let None <- entityDecl) {
            return None
        }
        for (decl in entityDecl.getOrThrow().GetMemberDecls()) {
            if (decl.identifier.Val() == "asJObject") {
                return decl as FuncDecl
            }
        }
        return None
    }

    public func FindAsJValueDecl(): Option<FuncDecl> {
        let entityDecl = GetJavaEntityDecl()
        if (let None <- entityDecl) {
            return None
        }
        for (decl in entityDecl.getOrThrow().GetMemberDecls()) {
            if (decl.identifier.Val() == "asJValue") {
                return decl as FuncDecl
            }
        }
        return None
    }

    public func CreateAsJvalueCall(javaEntity: Expr): Option<CallExpr> {
        let asJValue = FindAsJValueDecl()
        if (let None <- asJValue) {
            return None
        }
        return Some(CreateMemberCall(javaEntity, asJValue.getOrThrow()))
    }

    public func CreateAsJniJobjectCall(javaEntity: Expr): Option<CallExpr> {
        let asJObject = FindAsJObjectDecl()
        if (let None <- asJObject) {
            return None
        }
        return Some(CreateMemberCall(javaEntity, asJObject.getOrThrow()))
    }

    public func CreateBitCastExpr(expr: Expr, resultTy: Ty, valueTy: Ty, curFile: File): Option<CallExpr> {
        let bitCastDecl = importManager.GetCoreDecl<FuncDecl>("bitCast")
        if (let None <- bitCastDecl) {
            return None
        }
        let fd = bitCastDecl.getOrThrow()
        let ref = WithinFile<RefExpr>(CreateRefExpr(fd), curFile)
        ref.instTys.add(valueTy)
        ref.instTys.add(resultTy)
        ref.typeArguments.add(CreateType(valueTy))
        ref.typeArguments.add(CreateType(resultTy))
        ref.SetTy(typeManager.GetInstantiatedTy(fd.GetTy().getOrThrow(), GenerateTypeMapping(fd, ref.instTys)))
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(expr))
        let call = CreateCallExpr(ref, args, Some(fd), Some(resultTy), CallKind.CALL_INTRINSIC_FUNCTION)
        call.curFile = Some(curFile)
        return Some(call)
    }

    public func CreateJValueExpr(expr: Expr): Option<Expr> {
        let curFile = expr.curFile
        let ty = expr.GetTy()
        if (let None <- ty) {
            return None
        }
        let valueTy = ty.getOrThrow()
        if (valueTy.IsPrimitive()) {
            match (valueTy.kind) {
                case TypeKind.TYPE_BOOLEAN =>
                    let jboolty = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UINT8)
                    let thenNodes = ArrayList<Node>()
                    let one = CreateLitConstExpr(LitConstKind.INTEGER, "1", jboolty)
                    if (let Some(file) <- curFile) {
                        one.curFile = Some(file)
                    }
                    thenNodes.add(one)
                    let elseNodes = ArrayList<Node>()
                    let zero = CreateLitConstExpr(LitConstKind.INTEGER, "0", jboolty)
                    if (let Some(file) <- curFile) {
                        zero.curFile = Some(file)
                    }
                    elseNodes.add(zero)
                    let ifExpr = CreateIfExpr(expr, CreateBlock(thenNodes, Some(jboolty)),
                        Some(CreateBlock(elseNodes, Some(jboolty))), Some(jboolty))
                    ifExpr.curFile = curFile
                    return Some(ifExpr)
                case TypeKind.TYPE_FLOAT32 =>
                    if (let Some(file) <- curFile) {
                        if (let Some(call) <- CreateBitCastExpr(expr,
                            TypeManager.GetPrimitiveTy(TypeKind.TYPE_UINT32),
                            TypeManager.GetPrimitiveTy(TypeKind.TYPE_FLOAT32), file)) {
                            return Some(call)
                        }
                    }
                    return Some(expr)
                case TypeKind.TYPE_FLOAT64 =>
                    if (let Some(file) <- curFile) {
                        if (let Some(call) <- CreateBitCastExpr(expr,
                            TypeManager.GetPrimitiveTy(TypeKind.TYPE_UINT64),
                            TypeManager.GetPrimitiveTy(TypeKind.TYPE_FLOAT64), file)) {
                            return Some(call)
                        }
                    }
                    return Some(expr)
                case _ => return Some(expr)
            }
        }
        let entityExpr = if (InteropLibBridge.IsJavaEntityTy(valueTy)) {
            Some(expr)
        } else {
            WrapJavaEntity(expr)
        }
        if (let Some(entity) <- entityExpr) {
            if (let Some(call) <- CreateAsJvalueCall(entity)) {
                return Some(call)
            }
        }
        return None
    }

    public func CreateJObjectExpr(cjExpr: Expr): Option<Expr> {
        let entityExpr = WrapJavaEntity(cjExpr)
        if (let None <- entityExpr) {
            return None
        }
        if (let Some(call) <- CreateAsJniJobjectCall(entityExpr.getOrThrow())) {
            return Some((call as Expr).getOrThrow())
        }
        return None
    }

    public func ConvertJavaResultToCJ(result: Expr, resultTy: Ty, scope: Option<Decl>): Option<Expr> {
        if (!resultTy.IsPrimitive()) {
            if (let Some(outer) <- scope) {
                return UnwrapJavaEntity(result, resultTy, outer)
            }
            if (let Some(classLike) <- (resultTy as ClassLikeTy)) {
                if (let Some(decl) <- classLike.commonDecl) {
                    return UnwrapJavaEntity(result, resultTy, decl)
                }
            }
            return Some(result)
        }
        if (resultTy.kind == TypeKind.TYPE_BOOLEAN) {
            let resultTyNow = result.GetTy()
            let zeroTy = if (let Some(ty) <- resultTyNow) { ty } else { resultTy }
            let zero = CreateLitConstExpr(LitConstKind.INTEGER, "0", zeroTy)
            zero.curFile = result.curFile
            let cmp = CreateBinaryExpr(result, zero, TokenKind.NOTEQ)
            cmp.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN))
            cmp.curFile = result.curFile
            return Some(cmp)
        }
        return Some(result)
    }

    public func CreateCangjieStringToJavaCall(env: Expr, string: Expr): Option<CallExpr> {
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(env))
        args.add(CreateFuncArg(string))
        return CreateCall(GetCangjieStringToJava(), string.curFile, args: args)
    }

    public func CreateJavaStringToCangjieCall(env: Expr, jstring: Expr): Option<CallExpr> {
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(env))
        args.add(CreateFuncArg(jstring))
        return CreateCall(GetJavaStringToCangjie(), jstring.curFile, args: args)
    }

    public func CreateEnsureNotNullCall(entity: Expr): Option<Expr> {
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(entity))
        if (let Some(call) <- CreateCall(GetEnsureNotNullDecl(), entity.curFile, args: args)) {
            return Some(call)
        }
        return None
    }

    public func CreateGetJavaEntityOrNullCall(entity: Expr): Option<Expr> {
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(entity))
        if (let Some(call) <- CreateCall(GetGetJavaEntityOrNullDecl(), entity.curFile, args: args)) {
            return Some(call)
        }
        return None
    }

    public func SelectEntityUnwrapperByTypeKind(_: TypeKind, ty: Ty,
        entity: Expr, mirror: ClassLikeDecl): Expr {
        let clonedEntity = (ASTCloner.Clone(entity) as Expr).getOrThrow()
        clonedEntity.curFile = entity.curFile
        return CreateMatchWithTypeCast(
            UnwrapJavaEntity(clonedEntity, ty, mirror).getOrThrow(), ty).getOrThrow()
    }

    public func UnwrapJavaMirrorOption(entity: Expr, ty: Ty, mirror: ClassLikeDecl,
        toRaw!: Bool = false): Expr {
        CJC_ASSERT(ty.IsCoreOptionType())
        CJC_ASSERT_WITH_MSG(!ty.typeArgs.isEmpty(), "Option type must be generic")
        let curFile = entity.curFile.getOrThrow()
        let declTy = ty.typeArgs[0]
        let decl = Ty.GetDeclOfTy(declTy)
        CJC_ASSERT((decl.isSome() && IsMirror(decl.getOrThrow())) || declTy.IsString() ||
            (toRaw && decl.isSome() && IsImpl(decl.getOrThrow())))
        let actualTy = if (toRaw) { GetJniJobjectTy() } else { ty }
        return utils.CreateOptionMatch(CreateGetJavaEntityOrNullCall(entity).getOrThrow(),
            { value: VarDecl =>
                UnwrapJavaEntity(WithinFile<RefExpr>(CreateRefExpr(value), curFile),
                    declTy, mirror, toRaw: toRaw).getOrThrow()
            },
            { => if (toRaw) { CreateJobjectNull() } else { utils.CreateOptionNoneRef(declTy) } },
            actualTy)
    }

    public func UnwrapJavaImplOption(env: Expr, entityOption: Expr, ty: Ty,
        mirror: ClassLikeDecl, toRaw!: Bool = false): Expr {
        CJC_ASSERT_WITH_MSG(!ty.typeArgs.isEmpty(), "Option type must be generic")
        let implTy = ty.typeArgs[0]
        CJC_ASSERT(implTy.IsClass())
        let actualTy = if (toRaw) { GetJniJobjectTy() } else { ty }
        let curFile = entityOption.curFile.getOrThrow()
        return utils.CreateOptionMatch(CreateGetJavaEntityOrNullCall(entityOption).getOrThrow(),
            { value: VarDecl =>
                let entityRef = WithinFile<RefExpr>(CreateRefExpr(value), curFile)
                if (toRaw) {
                    UnwrapJavaEntity(entityRef, implTy, mirror, toRaw: true).getOrThrow()
                } else {
                    UnwrapJavaImpl(env, entityRef, implTy)
                }
            },
            { => if (toRaw) { CreateJobjectNull() } else { utils.CreateOptionNoneRef(implTy) } },
            actualTy)
    }

    public func UnwrapJavaImpl(env: Expr, entity: Expr, ty: Ty): Expr {
        let classTy = (ty as ClassTy).getOrThrow()
        let classDecl = classTy.decl.getOrThrow()
        CJC_ASSERT(IsImplReferenceWrapper(classDecl))
        let ctor = GetJavaImplWrappingConstructor(classDecl)
        let entityVar = WithinFile<VarDecl>(CreateTmpVarDecl(None, Some(entity)), entity.curFile)
        entityVar.SetTy(entity.GetTy().getOrThrow())
        let receiver = WithinFile<RefExpr>(CreateRefExpr(entityVar), entity.curFile)
        let registryEntity = WithinFile<RefExpr>(CreateRefExpr(entityVar), entity.curFile)
        let args = ArrayList<FuncArg>([CreateFuncArg(receiver),
            CreateFuncArg(CreateGetRegistryIdCall(env, registryEntity).getOrThrow())])
        let wrapped = WithinFile<CallExpr>(CreateCallExpr(WithinFile<RefExpr>(CreateRefExpr(ctor), entity.curFile),
            args, Some(ctor), ty, CallKind.CALL_OBJECT_CREATION), entity.curFile)
        return WithinFile<CallExpr>(WrapReturningLambdaCall(typeManager, ArrayList<Node>([entityVar, wrapped])),
            entity.curFile)
    }

    public func UnwrapJavaArrayEntity(entity: Expr, ty: Ty, mirror: ClassLikeDecl): Expr {
        if (ty == TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)) {
            return CreateUnitExpr()
        }
        CJC_ASSERT_WITH_MSG(mirror.generic.isSome() &&
            !mirror.generic.getOrThrow().typeParameters.isEmpty(), "JArray type must be generic")
        let genericParam = mirror.generic.getOrThrow().typeParameters[0]
        let mapping = GenerateTypeMappingWithSelector(
            { kind: TypeKind, selectedTy: Ty =>
                SelectEntityUnwrapperByTypeKind(kind, selectedTy, entity, mirror)
            })
        return CreateMatchByTypeArgument(genericParam, mapping, ty,
            CreateMatchWithTypeCast(entity, ty).getOrThrow())
    }

    public func UnwrapJavaPrimitiveEntity(entity: Expr, ty: Ty): Option<Expr> {
        let funcDecl = GetUnwrapJavaEntityDecl()
        if (let None <- funcDecl) {
            return None
        }
        let actualEntityTy = if (ty.IsPrimitive()) {
            ty
        } else {
            typeManager.GetPointerTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        }
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(entity))
        let fdRef = WithinFile<RefExpr>(CreateRefExpr(funcDecl.getOrThrow()), entity.curFile)
        fdRef.instTys.add(actualEntityTy)
        fdRef.SetTy(typeManager.GetInstantiatedTy(funcDecl.getOrThrow().GetTy().getOrThrow(),
            GenerateTypeMapping(funcDecl.getOrThrow(), fdRef.instTys)))
        let callExpr = CreateCallExpr(fdRef, args, funcDecl, actualEntityTy, CallKind.CALL_DECLARED_FUNCTION)
        callExpr.curFile = entity.curFile
        return Some(callExpr)
    }

    public func UnwrapJavaEntity(entity: Expr, ty: Ty, outerDecl: Decl,
        toRaw!: Bool = false): Option<Expr> {
        let curFile = entity.curFile
        if (ty.IsPrimitive() || (toRaw && !ty.IsCoreOptionType())) {
            return UnwrapJavaPrimitiveEntity(entity, ty)
        }
        if (IsJArray(outerDecl) && ty.IsGeneric()) {
            return Some(UnwrapJavaArrayEntity(entity, ty, (outerDecl as ClassLikeDecl).getOrThrow()))
        } else if (let Some(javaEntityTy) <- GetJavaEntityTy()) {
            if (ty == javaEntityTy) {
                return Some(entity)
            }
        }
        if (ty.IsString()) {
            let notNull = CreateEnsureNotNullCall(entity).getOrThrow()
            if (let Some(call) <- CreateJavaStringToCangjieCall(
                CreateGetJniEnvCall(curFile).getOrThrow(), notNull)) {
                return Some(call)
            }
            return None
        }
        if (ty.IsCoreOptionType()) {
            let classLikeDecl = (outerDecl as ClassLikeDecl).getOrThrow()
            CJC_ASSERT_WITH_MSG(!ty.typeArgs.isEmpty(), "Option type must be generic")
            let actualTy = ty.typeArgs[0]
            let actualDecl = Ty.GetDeclOfTy(actualTy)
            if ((actualDecl.isSome() && IsMirror(actualDecl.getOrThrow())) || actualTy.IsString()) {
                return Some(UnwrapJavaMirrorOption(entity, ty, classLikeDecl, toRaw: toRaw))
            }
            return Some(UnwrapJavaImplOption(CreateGetJniEnvCall(curFile).getOrThrow(),
                entity, ty, classLikeDecl, toRaw: toRaw))
        }
        if (ty.IsTuple()) {
            if (let Some(call) <- CreateGetFromRegistryByEntityCall(
                CreateGetJniEnvCall(curFile).getOrThrow(), entity, ty, false)) {
                return Some(call)
            }
            return None
        }
        if (let None <- (ty as ClassLikeTy)) {
            diag.DiagnoseRefactor(BasicDiagKindRefactor.sema_java_interop_not_supported,
                DEFAULT_POSITION, "type " + ty.name).Emit()
            return None
        }
        let decl = (ty as ClassLikeTy).getOrThrow().commonDecl
        if (let None <- decl) {
            diag.DiagnoseRefactor(BasicDiagKindRefactor.sema_java_interop_not_supported,
                DEFAULT_POSITION, "unknown decl " + ty.name).Emit()
            return None
        }
        if (IsMirror(decl.getOrThrow())) {
            return CreateMirrorConstructorCall(importManager, entity, ty)
        }
        CJC_ASSERT(IsImpl(decl.getOrThrow()))
        return Some(UnwrapJavaImpl(CreateGetJniEnvCall(curFile).getOrThrow(), entity, ty))
    }
}
