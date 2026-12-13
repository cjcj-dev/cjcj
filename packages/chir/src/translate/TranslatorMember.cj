package cjcj::chir.translate

import cjcj::chir.*
import std.collection.*
import cjcj::utils.{CJC_ABORT, CJC_ASSERT, InternalError, OverflowStrategy}
import cjcj::sema.GenericInstantiation.{GetDeclTy, GetOuterStructDecl}
import cjcj::ast.ASTKind
import cjcj::ast.GetReceiverMode
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.CallExpr as AstCallExpr
import cjcj::ast.ClassDecl as AstClassDecl
import cjcj::ast.Decl as AstDecl
import cjcj::ast.EnumTy as AstEnumTy
import cjcj::ast.ExtendDecl as AstExtendDecl
import cjcj::ast.Expr as AstExpr
import cjcj::ast.FuncDecl as AstFuncDecl
import cjcj::ast.InterfaceDecl as AstInterfaceDecl
import cjcj::ast.MemberAccess as AstMemberAccess
import cjcj::ast.NameReferenceExpr as AstNameReferenceExpr
import cjcj::ast.PropDecl as AstPropDecl
import cjcj::ast.RefExpr as AstRefExpr
import cjcj::ast.VarDecl as AstVarDecl

extend Translator {
    public func Visit(expr: AstMemberAccess): Option<IrVal> {
        let target = ResolveMemberAccessTarget(expr, "faithful AST2CHIR MemberAccess")
        if (target.TestAttr(AstAttribute.STATIC) || TranslatorAST.IsPackageMemberAccess(expr)) {
            return TranslateStaticTargetOrPackageMemberAccess(expr, target)
        }
        if (target.TestAttr(AstAttribute.ENUM_CONSTRUCTOR)) {
            return TranslateEnumMemberAccess(expr)
        }
        if (TranslatorAST.IsInstanceMember(target)) {
            if (let Some(propDecl) <- (target as AstPropDecl)) {
                return TranslatePropertyGetter(expr, propDecl)
            }
            if ((target as AstVarDecl).isSome()) {
                return TranslateVarMemberAccess(expr)
            }
            if (let Some(funcDecl) <- (target as AstFuncDecl)) {
                return Some(TranslateFuncMemberAccess(expr, funcDecl))
            }
        }
        InternalError("translating unsupported MemberAccess")
        return None
    }

    private func TranslateVarMemberAccess(member: AstMemberAccess): Option<IrVal> {
        let loc = TranslateLocation(member)
        let leftValueInfo = TranslateMemberAccessAsLeftValue(member)
        let base = leftValueInfo.base.getOrThrow()
        CJC_ASSERT(!leftValueInfo.path.isEmpty())
        let baseType = base.ty
        let customType = (baseType.StripAllRefs() as CustomType).getOrThrow()
        if (baseType.IsReferenceTypeWithRefDims(1) || baseType.IsValueOrGenericTypeWithRefDims(1)) {
            let memberRef = CreateGetElementRefWithPath(loc, base, leftValueInfo.path, CurrentBlock(), customType)
            let memberType = RequireRefBaseType(memberRef)
            let loadMemberValue = Load(memberType, memberRef, CurrentBlock())
            SetExpressionLocation(loadMemberValue, loc)
            return Some(loadMemberValue)
        } else if (baseType.IsValueOrGenericTypeWithRefDims(0)) {
            let memberType = GetInstMemberTypeByName(customType, leftValueInfo.path, builder)
            let getMember = emit.CreateFieldByName(memberType, base, leftValueInfo.path.toArray(), CurrentBlock())
            SetExpressionLocation(getMember, loc)
            return Some(getMember)
        }
        CJC_ABORT()
        return None
    }

    private func TranslateFuncMemberAccess(member: AstMemberAccess, source: AstFuncDecl): IrVal {
        let funcDecl = ResolvedMethod(member, source)
        let instFuncType = GetInstCalleeInfoFromMemberAccess(member, funcDecl)
        let thisVal = TranslateThisObjectForFuncMemberAccess(member, funcDecl)
        return WrapMemberMethodByLambda(funcDecl, instFuncType, Some(thisVal), ref: member)
    }

    internal func GetInstCalleeInfoFromMemberAccess(member: AstMemberAccess,
        funcDecl: AstFuncDecl): FaithfulInstCalleeInfo {
        let baseExpr = TranslatorAST.RequireExpr(member.baseExpr, "member function reference base")
        var thisType = TranslateType(baseExpr)
        thisType = AddRefIfFuncIsMutOrClass(thisType, funcDecl)

        let thisDerefTy = thisType.StripAllRefs()
        var isVirtualFuncCall = false
        var isSuper = false
        if (let Some(base) <- (baseExpr as AstRefExpr)) {
            isSuper = base.isSuper
        }
        if (let Some(customType) <- (thisDerefTy as CustomType)) {
            if (!funcDecl.TestAttr(AstAttribute.STATIC)) {
                isVirtualFuncCall = TranslatorAST.IsVirtualFuncCall(customType.GetCustomTypeDef(), funcDecl, isSuper)
            }
        } else if (let Some(genericType) <- (thisDerefTy as GenericType)) {
            isVirtualFuncCall = true
            for (ty in genericType.GetUpperBounds()) {
                let classType = (ty.StripAllRefs() as ClassType).getOrThrow()
                isVirtualFuncCall = isVirtualFuncCall &&
                    TranslatorAST.IsVirtualFuncCall(classType.GetClassDef(), funcDecl, isSuper)
            }
        }

        return GetInstCalleeInfoInGeneral(member, funcDecl, thisType, isVirtualFuncCall)
    }

    private func GetInstCalleeInfoFromVarInit(expr: AstRefExpr, calleeDecl: AstFuncDecl): FaithfulInstCalleeInfo {
        let thisType = TranslateMemberOwnerType(calleeDecl)
        let funcType = TranslatorAST.RequireFuncType(TranslateType(expr))
        let paramTys = ArrayList<Type>()
        for (paramTy in funcType.GetParamTypes()) {
            paramTys.add(paramTy)
        }
        let instantiatedTypeArgs = ArrayList<Type>()
        for (instTy in expr.instTys) {
            instantiatedTypeArgs.add(TranslateType(instTy))
        }
        CJC_ASSERT(calleeDecl.TestAttr(AstAttribute.STATIC))
        return FaithfulInstCalleeInfo(thisType, thisType, paramTys, funcType.GetReturnType(),
            instantiatedTypeArgs, false, calleeDecl)
    }

    // C++ TranslateMemberAccess.cpp GetInstCalleeInfoInGeneral (09/04 b6545992 / 84b82a63).
    // Virtual call stores the top-overridden decl; non-virtual stores the resolved decl.
    private func TopOverriddenDecl(funcDecl: AstFuncDecl): AstFuncDecl {
        if (let Some(resolver) <- overrideSrcFuncResolver) {
            if (let Some(top) <- resolver(funcDecl)) {
                return top
            }
        }
        return funcDecl
    }

    private func GetInstCalleeInfoInGeneral(expr: AstNameReferenceExpr, resolvedFuncDecl: AstFuncDecl, thisType: Type,
        isVirtualFuncCall: Bool): FaithfulInstCalleeInfo {
        var virtualCall = isVirtualFuncCall
        var originalFuncDecl = if (virtualCall) {
            TopOverriddenDecl(resolvedFuncDecl)
        } else {
            resolvedFuncDecl
        }
        let translatedFuncType = TranslatorAST.RequireFuncType(TranslateType(expr))
        let paramTys = ArrayList<Type>()
        for (paramTy in translatedFuncType.GetParamTypes()) {
            paramTys.add(paramTy)
        }
        var calleeFuncTy = translatedFuncType
        if (!resolvedFuncDecl.TestAttr(AstAttribute.STATIC)) {
            paramTys.add(GetThisTypeWithModal(thisType, originalFuncDecl), at: 0)
            let retTy = if (ConstructorReturnsReceiver(resolvedFuncDecl)) {
                thisType
            } else {
                translatedFuncType.GetReturnType()
            }
            calleeFuncTy = builder.context.GetFuncTy(paramTys, retTy)
        }
        let funcInstArgs = ArrayList<Type>()
        for (instTy in expr.instTys) {
            funcInstArgs.add(TranslateType(instTy))
        }
        let thisDerefTy = thisType.StripAllRefs()
        var parentTypeOpt = GetExactParentType(thisDerefTy, originalFuncDecl, calleeFuncTy, funcInstArgs, virtualCall)
        if (parentTypeOpt.isNone()) {
            CJC_ASSERT(!virtualCall)
            originalFuncDecl = TopOverriddenDecl(originalFuncDecl)
            parentTypeOpt = GetExactParentType(thisDerefTy, originalFuncDecl, calleeFuncTy, funcInstArgs, true)
            virtualCall = true
        }
        if (parentTypeOpt.isNone()) {
            throw IllegalStateException("faithful AST2CHIR GetInstCalleeInfoInGeneral failed to find parent type: " +
                "callee=${originalFuncDecl.identifier.Val()}, this=${thisType.ToString()}, thisDeref=${thisDerefTy.ToString()}, " +
                "virtual=${virtualCall}, isStatic=${originalFuncDecl.TestAttr(AstAttribute.STATIC)}")
        }
        let parentType = parentTypeOpt.getOrThrow()
        if (!originalFuncDecl.TestAttr(AstAttribute.STATIC) &&
            !(thisDerefTy.IsStruct() && originalFuncDecl.TestAttr(AstAttribute.MUT))) {
            paramTys[0] = GetThisTypeWithModal(parentType, originalFuncDecl)
            let retTy = if (ConstructorReturnsReceiver(originalFuncDecl)) {
                paramTys[0]
            } else { calleeFuncTy.GetReturnType() }
            calleeFuncTy = builder.context.GetFuncTy(paramTys, retTy)
        }
        var instThisType = thisType
        if (virtualCall && (expr as AstRefExpr).isSome()) {
            instThisType = GetThisTypeWithModal(builder.context.GetRefTy(builder.context.GetThisTy()), resolvedFuncDecl)
        }
        return FaithfulInstCalleeInfo(parentType, instThisType, paramTys, calleeFuncTy.GetReturnType(),
            funcInstArgs, virtualCall, originalFuncDecl)
    }

    internal func GetInstCalleeInfoFromRefExpr(expr: AstRefExpr, calleeDecl: AstFuncDecl): FaithfulInstCalleeInfo {
        let currentFunc = CurrentFunction()
        if (currentFunc.IsGVInit() || currentFunc.IsStaticInit()) {
            return GetInstCalleeInfoFromVarInit(expr, calleeDecl)
        }

        let concreteOwner = subst.flatMap({ _ => currentAstFuncDecl.flatMap({ fn => GetOuterStructDecl(fn) })
            .flatMap({ owner => GetDeclTy(owner) }).map({ ty => TranslateType(ty) }) })
        let thisType = concreteOwner ?? currentFunc.GetParentCustomTypeOrExtendedType() ??
            throw IllegalStateException("faithful AST2CHIR expected parent custom/extended type when translating member call")
        let thisTypeRef = GetThisTypeWithModal(thisType, calleeDecl)
        var caller = currentFunc.GetParentCustomTypeDef() ??
            throw IllegalStateException("faithful AST2CHIR member call has no parent custom type def")
        if (let Some(customTy) <- (thisType as CustomType)) {
            caller = customTy.GetCustomTypeDef()
        }
        let isVirtualFuncCall = TranslatorAST.IsVirtualFuncCall(caller, calleeDecl, false)
        return GetInstCalleeInfoInGeneral(expr, calleeDecl, thisTypeRef, isVirtualFuncCall)
    }

    private func TranslateMemberAccessInstArgs(member: AstMemberAccess): ArrayList<Type> {
        let out = ArrayList<Type>()
        for (instTy in member.instTys) {
            out.add(TranslateType(instTy))
        }
        return out
    }

    // The receiver mode is part of a method's identity (BaseMangler.MangleReceiverMode, and the vtable
    // slot key FuncSigIsMatched compares it), so it is kept even when this package is compiled without
    // --enable-local-mode: a std built with --local-mode-api declares `!=`, `!=(this @local!)` and
    // `!=(this @local?)` side by side, and erasing the mode here made all three one signature.
    // Upstream translates the mode unconditionally (src/CHIR/IR/Type/CHIRType.cpp:280,
    // src/CHIR/AST2CHIR/TranslateASTNode/TranslateMemberAccess.cpp:54 @63bf237b). NOT is a no-op.
    private func GetThisTypeWithModal(thisType: Type, decl: AstFuncDecl): Type {
        let ty = AddRefIfFuncIsMutOrClass(thisType, decl)
        return builder.WithModal(ty, ASTModal2CHIRModal(GetReceiverMode(decl)))
    }

    private func AddRefIfFuncIsMutOrClass(thisType: Type, funcDecl: AstFuncDecl): Type {
        if (thisType.IsRef()) {
            return thisType
        }
        if (thisType.IsClassOrArray() || funcDecl.TestAnyAttr(AstAttribute.MUT, AstAttribute.CONSTRUCTOR)) {
            return builder.context.GetRefTy(thisType)
        }
        return thisType
    }

    private func TranslateThisObjectForFuncMemberAccess(member: AstMemberAccess, funcDecl: AstFuncDecl): IrVal {
        let baseExpr = TranslatorAST.RequireExpr(member.baseExpr, "member function reference receiver")
        if (TranslatorAST.IsThisOrSuperRef(baseExpr)) {
            return GetCurrentThisObject(funcDecl)
        }
        var thisObj = Translator.TranslateASTNode(baseExpr, this) ??
            throw IllegalStateException("faithful AST2CHIR member function reference receiver produced no value")
        let baseTy = RequireAstTy(baseExpr)
        if (baseTy.IsClassLike()) {
            if (let Some(refTy) <- (thisObj.ty as RefType)) {
                if (refTy.GetBaseType().IsRef()) {
                    let createdLoad3006 = Load(refTy.GetBaseType(), thisObj, CurrentBlock())
                    thisObj = createdLoad3006
                }
            }
        } else if (!baseTy.IsStruct() || !funcDecl.TestAttr(AstAttribute.MUT)) {
            if (let Some(refTy) <- (thisObj.ty as RefType)) {
                if (!refTy.GetBaseType().IsRef()) {
                    let createdLoad3014 = Load(refTy.GetBaseType(), thisObj, CurrentBlock())
                    thisObj = createdLoad3014
                }
            }
        }
        return thisObj
    }

    public func WrapMemberMethodByLambda(funcDecl: AstFuncDecl, instFuncType: FaithfulInstCalleeInfo,
        thisObj: Option<IrVal>, ref!: Option<AstNameReferenceExpr> = None): IrVal {
        let topLevelFunc = CurrentFunction()
        let lambdaMangledName = FaithfulTranslatorGenerateLambdaFuncMangleName(topLevelFunc, lambdaWrapperCounter)
        lambdaWrapperCounter++

        let lambdaParamTypes = instFuncType.instParamTys.clone()
        if (!funcDecl.TestAttr(AstAttribute.STATIC)) {
            if (lambdaParamTypes.isEmpty()) {
                throw IllegalStateException("faithful AST2CHIR member wrapper expected receiver parameter")
            }
            lambdaParamTypes.remove(at: 0)
        }
        let lambdaType = builder.context.GetFuncTy(lambdaParamTypes, instFuncType.instRetTy)
        let lambdaBlockGroup = emit.CreateBlockGroup()
        let lambda = emit.CreateLambda(lambdaType, lambdaType, lambdaBlockGroup, CurrentBlock(), isLocalFunc: false,
            identifier: lambdaMangledName, srcCodeIdentifier: funcDecl.identifier.Val())

        let entry = emit.CreateBlock(lambdaBlockGroup)
        emit.body.SetGroupEntry(lambdaBlockGroup, entry)
        for (paramTy in lambdaParamTypes) {
            Remember(emit.CreateParameter(paramTy, INVALID_LOCATION, lambda))
        }
        let retVal = emit.CreateAllocate(builder.context.GetRefTy(instFuncType.instRetTy),
            instFuncType.instRetTy, entry)
        SetGroupReturn(lambdaBlockGroup, retVal)

        let currentBlockBackup = currentBlock
        currentBlock = entry
        let args = LambdaParamValues(lambda)
        let ret = if (instFuncType.isVirtualFuncCall) {
            CreateMemberWrapperInvoke(funcDecl, instFuncType, thisObj, args)
        } else {
            CreateMemberWrapperApply(funcDecl, instFuncType, thisObj, lambda, args, ref)
        }
        emit.CreateStore(CastValueIfNeeded(ret, RequireRefBaseType(retVal)), retVal, CurrentBlock())
        emit.CreateExit(None, CurrentBlock())
        currentBlock = currentBlockBackup
        return lambda
    }

    private func LambdaParamValues(lambda: IrVal): ArrayList<IrVal> {
        let out = ArrayList<IrVal>()
        for (i in 0..Int64(emit.body.LambdaParameters(emit.DefExpr(lambda)).len)) {
            out.add(Param(lambda, i))
        }
        return out
    }

    private func CreateMemberWrapperInvoke(funcDecl: AstFuncDecl, instFuncType: FaithfulInstCalleeInfo,
        thisObj: Option<IrVal>, args: ArrayList<IrVal>): IrVal {
        if (funcDecl.TestAttr(AstAttribute.STATIC)) {
            if (thisObj.isSome()) {
                throw IllegalStateException("faithful AST2CHIR static member wrapper unexpectedly captured receiver")
            }
            let rtti = emit.CreateGetRTTIStatic(builder.context.GetUnitTy(),
                instFuncType.thisType.StripAllRefs(), CurrentBlock())
            let invokeInfo = GenerateInvokeCallContext(instFuncType, rtti, args)
            return emit.CreateInvokeStatic(instFuncType.instRetTy, invokeInfo, CurrentBlock())
        }
        let caller = thisObj ??
            throw IllegalStateException("faithful AST2CHIR virtual member wrapper has no receiver")
        let invokeInfo = GenerateInvokeCallContext(instFuncType, caller, args)
        return emit.CreateInvoke(instFuncType.instRetTy, invokeInfo, CurrentBlock())
    }

    private func CreateMemberWrapperApply(funcDecl: AstFuncDecl, instFuncType: FaithfulInstCalleeInfo,
        thisObj: Option<IrVal>, lambda: IrVal, lambdaArgs: ArrayList<IrVal>, ref: Option<AstNameReferenceExpr>): IrVal {
        let args = lambdaArgs.clone()
        if (let Some(rawThis) <- thisObj) {
            let objExpectedType = AddRefIfFuncIsMutOrClass(instFuncType.instParentCustomTy, funcDecl)
            args.add(TransformThisType(rawThis, objExpectedType, lambda), at: 0)
        }
        if (args.size != instFuncType.instParamTys.size) {
            throw IllegalStateException("faithful AST2CHIR member wrapper argument count mismatch")
        }
        let specialized = Specialization(ref, funcDecl, None)
        let instTypeArgs = if (specialized.isSome()) { ArrayList<Type>() } else { instFuncType.instantiatedTypeArgs }
        let callee = specialized ?? GetSymbolTable(instFuncType.originalFuncDecl)
        return emit.CreateApply(instFuncType.instRetTy, callee, Call(args: args,
            instTypeArgs: instTypeArgs, thisType: Some(instFuncType.thisType)), CurrentBlock())
    }

    public func GenerateInvokeCallContext(instFuncType: FaithfulInstCalleeInfo, caller: IrVal,
        args: ArrayList<IrVal>, strategy!: OverflowStrategy = OverflowStrategy.THROWING
    ): ArenaInvokeContext {
        // C++ TranslateRefExpr.cpp GenerateInvokeCallContext (09/04): callee is the symbol of originalFuncDecl,
        // not GetExpectedFunc on the receiver type.
        let originalFuncDecl = instFuncType.originalFuncDecl
        let method = GetSymbolTable(originalFuncDecl)
        let overflow = if (IsOverflowOpCall(originalFuncDecl)) { strategy } else { OverflowStrategy.NA }
        return ArenaInvokeContext(method, caller, Call(args: args,
            instTypeArgs: instFuncType.instantiatedTypeArgs, thisType: Some(instFuncType.thisType)),
            overflow: overflow)
    }

    // C++ CHIR/AST2CHIR/TranslateASTNode/TranslateCallExpr.cpp:829-835.
    private func IsOverflowOpCall(funcDecl: AstFuncDecl): Bool {
        if (let Some(outerDecl) <- funcDecl.outerDecl) {
            if ((outerDecl as AstInterfaceDecl).isNone()) {
                return false
            }
        } else {
            return false
        }
        return IsOverflowOperator(funcDecl.identifier.Val(),
            TranslatorAST.RequireFuncType(TranslateType(FunctionSignatureNode(funcDecl))))
    }

    internal func LocalDeclaredTypes(value: IrVal): ArrayList<Type> {
        let types = GetOutDefDeclaredTypes(shell)
        let outer = types.size
        var expr = emit.DefExpr(value)
        while (expr != ARENA_INVALID_ID) {
            if (let Some(list) <- state.localGenerics.get(expr)) {
                for (i in 0..list.size) { types.add(list[i], at: outer + i) }
            }
            let group = emit.body.ReadBlock(emit.body.ReadLink(expr).parent).group
            expr = emit.body.ReadGroup(group).ownerExpr
        }
        return types
    }
    private func TransformThisType(rawThis: IrVal, expectedTy: Type, curLambda: IrVal): IrVal {
        let rawThisTy = rawThis.ty
        if (rawThisTy == expectedTy) {
            return rawThis
        }
        let parentBlock = emit.body.ReadLink(emit.DefExpr(curLambda)).parent
        if (let Some(refTy) <- (rawThisTy as RefType)) {
            if (refTy.GetBaseType().IsStruct()) {
                CJC_ASSERT(refTy.GetBaseType() == expectedTy)
                let load = Load(expectedTy, rawThis, parentBlock)
                emit.InsertBefore(emit.DefExpr(curLambda), emit.DefExpr(load))
                return load
            }
        }
        return emit.CastOrBox(rawThis, expectedTy, parentBlock, INVALID_LOCATION, before: emit.DefExpr(curLambda))
    }

    private func GetExpectedFuncFromDef(def: CustomTypeDef, funcName: String, instFuncType: FuncType, isStatic: Bool,
        replaceTable: HashMap<GenericType, Type>, funcInstTypeArgs: ArrayList<Type>,
        checkAbstractMethod!: Bool = false): Option<Function> {
        if (let Some(found) <- def.GetExpectedFunc(funcName, instFuncType, isStatic, replaceTable, funcInstTypeArgs,
            builder, checkAbstractMethod)) {
            return found
        }
        return None
    }

    internal func GetExactParentType(fuzzyParentType: Type, resolvedFunction: AstFuncDecl, funcType: FuncType,
        funcInstTypeArgs: ArrayList<Type>, checkAbstractMethod: Bool): Option<Type> {
        if (fuzzyParentType.IsNothing()) {
            return fuzzyParentType
        }
        let outerDecl = resolvedFunction.outerDecl.getOrThrow()
        if (outerDecl.TestAttr(AstAttribute.GENERIC_INSTANTIATED)) {
            let parentTy = if (outerDecl.astKind == ASTKind.EXTEND_DECL) {
                let extendDecl = (outerDecl as AstExtendDecl).getOrThrow()
                let extendedType = extendDecl.extendedType.getOrThrow()
                TranslateType(extendedType)
            } else {
                TranslateType(outerDecl)
            }
            return parentTy.StripAllRefs()
        }
        let funcName = resolvedFunction.identifier.Val()
        let isStatic = resolvedFunction.TestAttr(AstAttribute.STATIC)
        if (let Some(genericTy) <- (fuzzyParentType as GenericType)) {
            for (upperBound in genericTy.GetUpperBounds()) {
                let upperClassType = ((upperBound as RefType).getOrThrow().GetBaseType() as ClassType).getOrThrow()
                if (let Some(exactParentType) <- GetExactParentType(upperClassType, resolvedFunction, funcType,
                    funcInstTypeArgs, checkAbstractMethod)) {
                    return exactParentType
                }
            }
            return None
        }
        if (let Some(customTy) <- (fuzzyParentType as CustomType)) {
            return GetExactParentType(customTy, funcName, funcType, isStatic, funcInstTypeArgs, checkAbstractMethod)
        }
        let classInstArgs = fuzzyParentType.GetTypeArgs()
        let extendDefs = fuzzyParentType.GetExtends(builder)
        CJC_ASSERT(!extendDefs.isEmpty())
        let replaceTable = HashMap<GenericType, Type>()
        for (extendDef in extendDefs) {
            let classGenericArgs = extendDef.GetExtendedType().getOrThrow().GetTypeArgs()
            CJC_ASSERT(classInstArgs.size == classGenericArgs.size)
            var typeIdx: Int64 = 0
            while (typeIdx < classInstArgs.size) {
                if (let Some(genericTy) <- (classGenericArgs[typeIdx] as GenericType)) {
                    if (!replaceTable.contains(genericTy)) {
                        replaceTable[genericTy] = classInstArgs[typeIdx]
                    }
                }
                typeIdx++
            }
            if (let Some(found) <- GetExpectedFuncFromDef(extendDef, funcName, funcType, isStatic, replaceTable,
                funcInstTypeArgs, checkAbstractMethod: checkAbstractMethod)) {
                if (found.GetWrappedRawMethod().isNone()) {
                    return ReplaceRawGenericArgType(extendDef.GetExtendedType().getOrThrow(), replaceTable, builder)
                }
            }
        }
        for (extendDef in extendDefs) {
            for (ty in extendDef.GetImplementedInterfaceTys()) {
                if (let Some(customTy) <- (ty as CustomType)) {
                    if (let Some(exactParentType) <- GetExactParentType(customTy, funcName, funcType, isStatic,
                        funcInstTypeArgs, checkAbstractMethod)) {
                        return exactParentType
                    }
                }
            }
        }
        return None
    }

    internal func GetExactParentType(customTy: CustomType, funcName: String, funcType: FuncType, isStatic: Bool,
        funcInstTypeArgs: ArrayList<Type>, checkAbstractMethod: Bool): Option<Type> {
        let replaceTable = HashMap<GenericType, Type>()
        let classInstArgs = customTy.GetTypeArgs()
        let classGenericArgs = customTy.GetCustomTypeDef().GetGenericTypeParams()
        if (!classGenericArgs.isEmpty()) {
            CJC_ASSERT(classInstArgs.size == classGenericArgs.size)
        }
        var classArgIdx: Int64 = 0
        while (classArgIdx < classGenericArgs.size) {
            replaceTable[classGenericArgs[classArgIdx]] = classInstArgs[classArgIdx]
            classArgIdx++
        }
        if (GetExpectedFuncFromDef(customTy.GetCustomTypeDef(), funcName, funcType, isStatic, replaceTable,
            funcInstTypeArgs, checkAbstractMethod: checkAbstractMethod).isSome()) {
            return customTy
        }
        for (extendDef in customTy.GetCustomTypeDef().GetExtends()) {
            let matchResult = TranslatorAST.CollectReplaceTableForExtendedType(extendDef.GetExtendedType().getOrThrow(), customTy,
                replaceTable)
            if (!matchResult) {
                continue
            }
            if (GetExpectedFuncFromDef(extendDef, funcName, funcType, isStatic, replaceTable, funcInstTypeArgs,
                checkAbstractMethod: checkAbstractMethod).isSome()) {
                return ReplaceRawGenericArgType(extendDef.GetExtendedType().getOrThrow(), replaceTable, builder)
            }
        }
        if (let Some(classTy) <- (customTy as ClassType)) {
            if (let Some(superTy) <- classTy.GetClassDef().GetSuperClassTy()) {
                let superClassTy = ReplaceRawGenericArgType(superTy, replaceTable, builder)
                if (let Some(superCustomTy) <- (superClassTy as CustomType)) {
                    if (let Some(exactParentType) <- GetExactParentType(superCustomTy, funcName, funcType, isStatic,
                        funcInstTypeArgs, checkAbstractMethod)) {
                        return exactParentType
                    }
                }
            }
        }
        for (ty in customTy.GetCustomTypeDef().GetImplementedInterfaceTys()) {
            let superInterfaceTy = ReplaceRawGenericArgType(ty, replaceTable, builder)
            if (let Some(superCustomTy) <- (superInterfaceTy as CustomType)) {
                if (let Some(exactParentType) <- GetExactParentType(superCustomTy, funcName, funcType, isStatic,
                    funcInstTypeArgs, checkAbstractMethod)) {
                    return exactParentType
                }
            }
        }
        for (extendDef in customTy.GetCustomTypeDef().GetExtends()) {
            for (ty in extendDef.GetImplementedInterfaceTys()) {
                let superInterfaceTy = ReplaceRawGenericArgType(ty, replaceTable, builder)
                if (let Some(superCustomTy) <- (superInterfaceTy as CustomType)) {
                    if (let Some(exactParentType) <- GetExactParentType(superCustomTy, funcName, funcType, isStatic,
                        funcInstTypeArgs, checkAbstractMethod)) {
                        return exactParentType
                    }
                }
            }
        }
        return None
    }

    private func TranslatePropertyGetter(expr: AstMemberAccess, propDecl: AstPropDecl): IrVal {
        if (propDecl.getters.isEmpty()) {
            throw IllegalStateException("faithful AST2CHIR property has no getter: ${propDecl.identifier.Val()}")
        }
        let getter = propDecl.getters[0]
        let resultTy = TranslateType(expr)
        let specialized = Specialization(expr, getter, None)
        let callee = specialized ?? GetSymbolTable(getter)
        if (getter.TestAttr(AstAttribute.STATIC) || propDecl.TestAttr(AstAttribute.STATIC)) {
            let instTypeArgs = if (specialized.isSome()) { ArrayList<Type>() } else { TranslateMemberAccessInstArgs(expr) }
            let parentTy = TranslateMemberOwnerType(getter)
            return CreateApplyMaybeWithException(resultTy, callee,
                Call(args: ArrayList<IrVal>(), instTypeArgs: instTypeArgs, thisType: parentTy))
        }
        let thisObj = TranslatePropertyGetterThisObject(expr, getter, callee)
        let args = ArrayList<IrVal>()
        args.add(thisObj)
        return CreateApplyMaybeWithException(resultTy, callee, Call(args: args, thisType: thisObj.ty))
    }

    private func TranslatePropertyGetterThisObject(expr: AstMemberAccess, getter: AstFuncDecl, callee: IrVal): IrVal {
        var thisObj: IrVal
        if (let Some(baseExpr) <- expr.baseExpr) {
            let baseTy = TranslateType(baseExpr)
            if (PropertyGetterNeedsAddress(callee)) {
                thisObj = AddressOfLeftValue(TranslateExprAsLeftValue(baseExpr), baseTy)
            } else {
                thisObj = Translator.TranslateASTNode(baseExpr, this) ??
                    throw IllegalStateException("faithful AST2CHIR property getter base produced no value")
            }
            return NormalizeThisObjectForNonStaticMemberFuncCall(thisObj, getter.TestAttr(AstAttribute.MUT))
        }
        if (let Some(_) <- getter.outerDecl) {
            thisObj = GetCurrentThisObject()
            return NormalizeThisObjectForNonStaticMemberFuncCall(thisObj, getter.TestAttr(AstAttribute.MUT))
        }
        throw IllegalStateException("faithful AST2CHIR property getter has no receiver")
    }

    private func PropertyGetterNeedsAddress(callee: IrVal): Bool {
        if (let Some(funcTy) <- (callee.ty as FuncType)) {
            return funcTy.GetNumOfParams() > 0 && funcTy.GetParamType(0).IsRef()
        }
        return false
    }

    internal func FuncParamTypes(expr: AstCallExpr, calleeDecl: AstFuncDecl,
        thisType!: Option<Type> = None): ArrayList<Type> {
        let out = ArrayList<Type>()
        let funcTy = TranslatorAST.CallBaseFuncTy(expr, calleeDecl)
        let genericParams = TranslateFuncGenericParams(calleeDecl)
        let replacements = TranslateFuncInstArgs(expr, calleeDecl)
        AddMemberOwnerGenericReplacements(calleeDecl, thisType, genericParams, replacements)
        for (paramTy in funcTy.paramTys) {
            out.add(SubstituteGenericType(TranslateType(paramTy), genericParams, replacements))
        }
        return out
    }

    internal func AddMemberOwnerGenericReplacements(calleeDecl: AstFuncDecl, thisType: Option<Type>,
        genericParams: ArrayList<GenericType>, replacements: ArrayList<Type>): Unit {
        let outer = match (calleeDecl.outerDecl) {
            case Some(value) => value
            case None => return
        }
        if (!outer.IsNominalDecl()) {
            return
        }
        let generic = match (outer.GetGeneric()) {
            case Some(value) => value
            case None => return
        }
        let receiverTy = match (thisType) {
            case Some(value2) => value2
            case None => return
        }
        let receiverCustom = match (receiverTy.StripAllRefs() as CustomType) {
            case Some(value3) => value3
            case None => return
        }
        let receiverArgs = receiverCustom.GetGenericArgs()
        var idx: Int64 = 0
        while (idx < generic.typeParameters.size && idx < receiverArgs.size) {
            match (generic.typeParameters[idx].GetTy()) {
                case Some(paramTy) =>
                    match (TranslateType(paramTy) as GenericType) {
                        case Some(genericTy) =>
                            genericParams.add(genericTy)
                            replacements.add(receiverArgs[idx])
                        case None => ()
                    }
                case None => ()
            }
            idx++
        }
    }

    private func TranslateEnumMemberAccess(member: AstMemberAccess): IrVal {
        let constructor = ResolveMemberAccessTarget(member, "faithful AST2CHIR enum member access")
        let baseExpr = TranslatorAST.RequireExpr(member.baseExpr, "enum member access base")
        let enumTy = (RequireAstTy(baseExpr) as AstEnumTy) ??
            throw IllegalStateException("faithful AST2CHIR enum member access base is not EnumTy")
        let enumDecl = enumTy.decl ??
            throw IllegalStateException("faithful AST2CHIR enum member access EnumTy has no declaration")
        let enumId = TranslatorAST.GetEnumCtorId(constructor)
        let enumType = TranslateType(enumTy)
        let loc = TranslateLocation(constructor)
        let selectorTy = GetSelectorType(enumTy)
        let selector = if (selectorTy.IsBoolean()) {
            let createdConstant8139 = emit.CreateConstant(selectorTy, BoolLiteral(enumId != 0), CurrentBlock())
            createdConstant8139
        } else {
            let createdConstant8141 = emit.CreateConstant(selectorTy, IntLiteral(enumId), CurrentBlock())
            createdConstant8141
        }
        SetExpressionLocation(selector, loc)
        let selectorValue = selector
        if (!enumDecl.hasArguments) {
            return TypeCastOrBoxIfNeeded(selectorValue, enumType, loc)
        }
        let args = ArrayList<IrVal>()
        args.add(selectorValue)
        let tuple = emit.CreateTuple(enumType, args.toArray(), CurrentBlock())
        SetExpressionLocation(tuple, TranslateLocation(member))
        return tuple
    }

    internal func TranslateMemberFuncCall(expr: AstCallExpr, calleeDecl: AstFuncDecl): IrVal {
        let loc = TranslateLocation(expr)
        let argValues = ArrayList<IrVal>()
        let calleeInfo = if (let Some(base) <- expr.baseFunc) {
            if (let Some(member) <- (base as AstMemberAccess)) {
                GetInstCalleeInfoFromMemberAccess(member, calleeDecl)
            } else if (let Some(refExpr) <- (base as AstRefExpr)) {
                GetInstCalleeInfoFromRefExpr(refExpr, calleeDecl)
            } else {
                throw IllegalStateException("faithful AST2CHIR unsupported member call base")
            }
        } else {
            throw IllegalStateException("faithful AST2CHIR member call has no base")
        }
        let resultTy = if (subst.isSome() && !ConstructorReturnsReceiver(calleeDecl)) { TranslateType(expr) } else { calleeInfo.instRetTy }
        var thisType: Option<Type> = Some(calleeInfo.thisType)
        var thisObj: Option<IrVal> = None
        var expectedThisObjTy: Option<Type> = None
        if (!calleeDecl.TestAttr(AstAttribute.STATIC)) {
            let rawObj = TranslateThisObjectForNonStaticMemberFuncCall(expr,
                calleeDecl.TestAttr(AstAttribute.MUT))
            expectedThisObjTy = if (calleeInfo.isVirtualFuncCall) {
                Some(AddRefIfFuncIsMutOrClass(calleeInfo.instParentCustomTy, calleeInfo.originalFuncDecl))
            } else {
                if (calleeInfo.instParamTys.isEmpty()) {
                    None
                } else {
                    Some(calleeInfo.instParamTys[0])
                }
            }
            thisType = expectedThisObjTy
            let obj = if (let Some(expectedTy) <- expectedThisObjTy) {
                TypeCastOrBoxIfNeeded(rawObj, expectedTy, INVALID_LOCATION)
            } else {
                rawObj
            }
            thisObj = obj
        }
        let expectedParamTys = FuncParamTypes(expr, calleeDecl, thisType: thisType)
        let previousDefaultArgs = ArrayList<IrVal>()
        if (let Some(obj) <- thisObj) {
            previousDefaultArgs.add(obj)
        }
        AppendTranslatedCallArgs(expr, calleeDecl, argValues, expectedParamTys, previousDefaultArgs)
        if (calleeInfo.isVirtualFuncCall) {
            if (calleeDecl.TestAttr(AstAttribute.STATIC)) {
                let parentTy = thisType ?? TranslateMemberOwnerType(calleeDecl)
                let topLevelFunc = CurrentFunction()
                let rtti = if (TranslatorAST.RequireExpr(expr.baseFunc, "member call base").astKind == ASTKind.REF_EXPR &&
                    !topLevelFunc.TestAttr(Attribute.STATIC)) {
                    let createdGetRTTI8206 = emit.CreateGetRTTI(builder.context.GetUnitTy(),
                        GetCurrentThisObject(), CurrentBlock())
                    createdGetRTTI8206
                } else {
                    let createdGetRTTIStatic8209 = emit.CreateGetRTTIStatic(builder.context.GetUnitTy(),
                        parentTy.StripAllRefs(), CurrentBlock())
                    createdGetRTTIStatic8209
                }
                // C++ TranslateCallExpr.cpp:910-911 delegates overflow-name selection to GenerateInvokeCallContext.
                let invokeCtx = GenerateInvokeCallContext(calleeInfo, rtti, argValues,
                    strategy: EffectiveOverflow(expr))
                let invoke = CreateInvokeStaticMaybeWithException(resultTy, invokeCtx, loc: loc)
                if (GetFirstNothingTypeArgIndex(argValues.toArray()).isSome()) {
                    FinalizeNothingCallArguments(invoke, loc, TranslateLocation(
                        TranslatorAST.RequireExpr(expr.baseFunc, "member call base")))
                }
                return invoke
            }
            let obj = thisObj ?? throw IllegalStateException("faithful AST2CHIR virtual member call has no this object")
            // C++ TranslateCallExpr.cpp:918-919 delegates overflow-name selection to GenerateInvokeCallContext.
            let invokeCtx = GenerateInvokeCallContext(calleeInfo, obj, argValues,
                strategy: EffectiveOverflow(expr))
            let invoke = CreateInvokeMaybeWithException(resultTy, invokeCtx, loc: loc)
            if (GetFirstNothingTypeArgIndex(argValues.toArray()).isSome()) {
                FinalizeNothingCallArguments(invoke, loc, TranslateLocation(
                    TranslatorAST.RequireExpr(expr.baseFunc, "member call base")))
            }
            return invoke
        }
        if (let Some(obj) <- thisObj) {
            argValues.add(obj, at: 0)
        }
        let specialized = Specialization(expr, calleeDecl)
        let instTypeArgs = if (specialized.isSome()) { ArrayList<Type>() } else { calleeInfo.instantiatedTypeArgs }
        let callee = specialized ?? GetSymbolTable(calleeInfo.originalFuncDecl)
        return CreateAndAppendApplyCallFromCallExpr(resultTy, callee, Call(args: argValues,
            instTypeArgs: instTypeArgs, thisType: Some(calleeInfo.thisType)), expr)
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/Translator.cpp:204-215.
    internal func CreateGetElementRefWithPath(loc: DebugLocation, lhsBase: IrVal, path: ArrayList<String>,
        block: BlockId, customType: CustomType): IrVal {
        let (memberType, isReadOnly) = GetInstMemberTypeByNameCheckingReadOnly(customType, path, builder)
        let memberRefType = builder.context.GetRefTy(memberType)
        let getMemberRef = emit.CreateGetElementByName(memberRefType, lhsBase, path.toArray(), block)
        SetExpressionLocation(getMemberRef, loc)
        let result = getMemberRef
        if (((emit.body.ValueAttributes(lhsBase.id)[0] & ArenaAttr(Attribute.READONLY)) != 0) || isReadOnly) {
            AppendAttrs(result.id, ArenaAttr(Attribute.READONLY), 0)
        }
        return result
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateCallExpr.cpp:221-294.
    internal func TranslateThisObjectForNonStaticMemberFuncCall(expr: AstCallExpr,
        needsMutableThis: Bool): IrVal {
        CJC_ASSERT(expr.resolvedFunction.isSome())
        let resolved = expr.resolvedFunction.getOrThrow()
        CJC_ASSERT(TranslatorAST.IsInstanceMember(resolved))
        CJC_ASSERT(resolved.outerDecl.isSome())
        CJC_ASSERT(!IsCallRegularInit(expr))

        var thisObj: Option<IrVal> = None
        let loc = TranslateLocation(expr)
        if (let Some(baseFunc) <- expr.baseFunc) {
            if (let Some(memberAccess) <- (baseFunc as AstMemberAccess)) {
                CJC_ASSERT(memberAccess.baseExpr.isSome())
                let baseExpr = memberAccess.baseExpr.getOrThrow()
                if (TranslatorAST.IsThisOrSuperRef(baseExpr)) {
                    thisObj = Some(GetCurrentThisObject(resolved))
                } else {
                    let thisObjValueInfo = TranslateExprAsLeftValue(baseExpr)
                    thisObj = thisObjValueInfo.base
                    if (!thisObjValueInfo.path.isEmpty()) {
                        let base = thisObj.getOrThrow()
                        let baseType = base.ty
                        let lhsCustomType = (baseType.StripAllRefs() as CustomType).getOrThrow()
                        if (baseType.IsRef()) {
                            thisObj = Some(CreateGetElementRefWithPath(loc, base, thisObjValueInfo.path,
                                CurrentBlock(), lhsCustomType))
                        } else {
                            let memberType = GetInstMemberTypeByName(lhsCustomType, thisObjValueInfo.path, builder)
                            let getMember = emit.CreateFieldByName(memberType, base, thisObjValueInfo.path.toArray(),
                                CurrentBlock())
                            SetExpressionLocation(getMember, loc)
                            thisObj = Some(getMember)
                        }
                    }
                }
                if (thisObj.isNone()) {
                    let baseAstType = RequireAstTy(baseExpr)
                    if (baseAstType.IsUnit()) {
                        let createdConstant8410 = emit.CreateConstant(builder.context.GetUnitTy(), UnitLiteral(),
                            CurrentBlock())

                        thisObj = Some(createdConstant8410)
                    } else if (baseAstType.IsNothing()) {
                        let createdConstant8413 = emit.CreateConstant(builder.context.GetNothingType(),
                            NullLiteral(), CurrentBlock())

                        thisObj = Some(createdConstant8413)
                    } else {
                        CJC_ABORT()
                    }
                }
            }
        }
        if (thisObj.isNone()) {
            thisObj = Some(GetCurrentThisObject(resolved))
        }

        var result = thisObj.getOrThrow()
        let thisObjType = result.ty
        CJC_ASSERT(thisObjType.IsReferenceTypeWithRefDims(CLASS_REF_DIM) ||
            thisObjType.IsReferenceTypeWithRefDims(1) ||
            thisObjType.IsValueOrGenericTypeWithRefDims(1) ||
            thisObjType.IsValueOrGenericTypeWithRefDims(0))
        if (!needsMutableThis) {
            if (thisObjType.IsReferenceTypeWithRefDims(CLASS_REF_DIM) ||
                thisObjType.IsValueOrGenericTypeWithRefDims(1)) {
                let pureThisObjType = thisObjType.StripAllRefs()
                var targetType = pureThisObjType
                if (pureThisObjType.IsReferenceType()) {
                    targetType = builder.context.GetRefTy(pureThisObjType)
                }
                let load = Load(targetType, result, CurrentBlock())
                SetExpressionLocation(load, loc)
                result = load
            }
        } else {
            CJC_ASSERT(!thisObjType.IsValueOrGenericTypeWithRefDims(0))
            if (thisObjType.IsReferenceTypeWithRefDims(CLASS_REF_DIM)) {
                let pureThisObjType = thisObjType.StripAllRefs()
                let targetType = builder.context.GetRefTy(pureThisObjType)
                let load = Load(targetType, result, CurrentBlock())
                SetExpressionLocation(load, loc)
                result = load
            }
        }
        return result
    }

    private func NormalizeThisObjectForNonStaticMemberFuncCall(rawThisObj: IrVal, needsMutableThis: Bool): IrVal {
        let rawThisObjTy = rawThisObj.ty
        if (!(rawThisObjTy.IsReferenceTypeWithRefDims(CLASS_REF_DIM) ||
            rawThisObjTy.IsReferenceTypeWithRefDims(1) ||
            rawThisObjTy.IsValueOrGenericTypeWithRefDims(1) ||
            rawThisObjTy.IsValueOrGenericTypeWithRefDims(0))) {
            throw IllegalStateException("faithful AST2CHIR unsupported this object type: ${rawThisObjTy.ToString()}")
        }
        var thisObj = rawThisObj
        if (!needsMutableThis) {
            if (rawThisObjTy.IsReferenceTypeWithRefDims(CLASS_REF_DIM) ||
                rawThisObjTy.IsValueOrGenericTypeWithRefDims(1)) {
                let pureThisObjTy = rawThisObjTy.StripAllRefs()
                var targetTy = pureThisObjTy
                if (pureThisObjTy.IsReferenceType()) {
                    targetTy = builder.context.GetRefTy(pureThisObjTy)
                }
                let createdLoad8474 = Load(targetTy, rawThisObj, CurrentBlock())
                thisObj = createdLoad8474
            }
        } else {
            if (rawThisObjTy.IsValueOrGenericTypeWithRefDims(0)) {
                throw IllegalStateException("faithful AST2CHIR mutable this object is not a reference: ${rawThisObjTy.ToString()}")
            }
            if (rawThisObjTy.IsReferenceTypeWithRefDims(CLASS_REF_DIM)) {
                let pureThisObjTy = rawThisObjTy.StripAllRefs()
                let targetTy = builder.context.GetRefTy(pureThisObjTy)
                let createdLoad8483 = Load(targetTy, rawThisObj, CurrentBlock())
                thisObj = createdLoad8483
            }
        }
        return thisObj
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateCallExpr.cpp:76-94.
    internal func GetCurrentThisObject(resolved: AstFuncDecl): IrVal {
        let currentFunction = CurrentFunction()
        let thisVariable = GetCurrentThisObject()
        let isThisRef = currentFunction.IsConstructor() || currentFunction.TestAttr(Attribute.MUT) ||
            currentFunction.GetFuncKind() == FuncKind.SETTER
        let needThisRef = resolved.TestAttr(AstAttribute.MUT) ||
            resolved.TestAttr(AstAttribute.CONSTRUCTOR) || resolved.isSetter
        if (IsStructOrExtendMethod(currentFunction) && isThisRef && !needThisRef) {
            let objectType = thisVariable.ty
            CJC_ASSERT(objectType.IsRef())
            let objectBaseType = (objectType as RefType).getOrThrow().GetBaseType()
            CJC_ASSERT(!objectBaseType.IsRef())
            CJC_ASSERT(objectBaseType.IsStruct())
            return Load(objectBaseType, thisVariable, CurrentBlock())
        }
        return thisVariable
    }

    internal func GetCurrentThisObject(): IrVal {
        let fn = CurrentFunction()
        if (ConstructorReturnsReceiver(fn)) {
            let receiver = Load(fn.GetReturnType().getOrThrow(),
                GroupReturn(emit.body.RootGroup()).getOrThrow(), CurrentBlock())
            return receiver
        }
        if (fn.GetNumOfParams() > 0) {
            return RootParam(0)
        }
        throw IllegalStateException("faithful AST2CHIR member access requires current this object")
    }

    private func TranslateMemberOwnerType(funcDecl: AstFuncDecl): Type {
        let outer = funcDecl.outerDecl ??
            throw IllegalStateException("faithful AST2CHIR member function has no owner decl")
        return TranslateType(outer)
    }

    internal func ResolveCalleeFromBase(expr: AstCallExpr): AstFuncDecl {
        if (let Some(base) <- expr.baseFunc) {
            if (let Some(ref) <- (base as AstRefExpr)) {
                if (let Some(target) <- ref.ref.target) {
                    if (let Some(fn) <- (target as AstFuncDecl)) {
                        return fn
                    }
                }
            }
            if (let Some(member) <- (base as AstMemberAccess)) {
                let target = ResolveMemberAccessTarget(member, "faithful AST2CHIR CallExpr member callee")
                if (let Some(fn) <- (target as AstFuncDecl)) {
                    return fn
                }
            }
        }
        throw IllegalStateException("faithful AST2CHIR CallExpr has no resolvedFunction")
    }

    internal func ResolveMemberAccessTarget(member: AstMemberAccess, context: String): AstDecl {
        if (let Some(target) <- member.target) {
            return target
        }
        if (member.targets.size == 1) {
            return member.targets[0].getOrThrow()
        }
        if (let Some(target) <- ResolveMemberAccessTargetFromBase(member)) {
            return target
        }
        if (let Some(target) <- ResolveMemberTargetFromCurrentThis(member.field.Val(), false)) {
            return target
        }
        throw IllegalStateException(
            "${context} has no single Sema target: ${member.field.Val()} (${member.targets.size} candidates)")
    }

    private func ResolveMemberAccessTargetFromBase(member: AstMemberAccess): Option<AstDecl> {
        if (let Some(baseExpr) <- member.baseExpr) {
            let baseNode = DesugaredNode(baseExpr)
            if (let Some(refExpr) <- (baseNode as AstRefExpr)) {
                if (refExpr.isThis || refExpr.isSuper) {
                    return ResolveMemberTargetFromCurrentThis(member.field.Val(), refExpr.isSuper)
                }
            }
            if (let Some(desugaredBase) <- (baseNode as AstExpr)) {
                if (let Some(baseTy) <- desugaredBase.GetTy()) {
                    return TranslatorAST.ResolveMemberTargetFromAstTy(baseTy, member.field.Val())
                }
            }
        }
        return None
    }

    private func ResolveMemberTargetFromCurrentThis(fieldName: String, isSuper: Bool): Option<AstDecl> {
        if (let Some(funcDecl) <- currentAstFuncDecl) {
            if (let Some(owner) <- funcDecl.outerDecl) {
                if (isSuper) {
                    if (let Some(classDecl) <- (owner as AstClassDecl)) {
                        if (let Some(superDecl) <- classDecl.GetSuperClassDecl()) {
                            return TranslatorAST.FindClassMemberDecl(superDecl, fieldName)
                        }
                    }
                    return None
                }
                return TranslatorAST.FindMemberTargetInDecl(owner, fieldName)
            }
        }
        return None
    }
}
