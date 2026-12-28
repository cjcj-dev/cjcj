package cjcj::chir.translate

import cjcj::chir.*
import std.collection.*
import cjcj::utils.{CJC_ABORT, CJC_ASSERT, InternalError, OverflowStrategy}
import cjcj::sema.GenericInstantiation.{GetDeclTy, GetOuterStructDecl}
import cjcj::ast.ASTKind
import cjcj::ast.GetReceiverMode
import cjcj::ast.GetThisOrSuper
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
        let customType = StripAllRefs(pool, baseType)
        if (IsReferenceTypeWithRefDims(pool, baseType, 1) || IsValueOrGenericTypeWithRefDims(pool, baseType, 1)) {
            let memberRef = CreateGetElementRefWithPath(loc, base, leftValueInfo.path, CurrentBlock(), customType)
            let memberType = RequireRefBaseType(memberRef)
            let loadMemberValue = Load(memberType, memberRef, CurrentBlock())
            SetExpressionLocation(loadMemberValue, loc)
            return Some(loadMemberValue)
        } else if (IsValueOrGenericTypeWithRefDims(pool, baseType, 0)) {
            let memberType = ArenaGetInstMemberTypeByName(pool, customType, leftValueInfo.path)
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

        let thisDerefTy = StripAllRefs(pool, thisType)
        var isVirtualFuncCall = false
        let isSuper = GetThisOrSuper(baseExpr).map({receiver => receiver.isSuper}) ?? false
        if (IsCustom(pool, thisDerefTy)) {
            if (!funcDecl.TestAttr(AstAttribute.STATIC)) {
                isVirtualFuncCall = TranslatorAST.IsVirtualFuncCall(pool, DefOf(pool, thisDerefTy), funcDecl, isSuper)
            }
        } else if (IsGeneric(pool, thisDerefTy)) {
            isVirtualFuncCall = true
            for (ty in ArenaParents(pool, thisDerefTy)) {
                let classType = StripAllRefs(pool, ty)
                isVirtualFuncCall = isVirtualFuncCall &&
                    TranslatorAST.IsVirtualFuncCall(pool, DefOf(pool, classType), funcDecl, isSuper)
            }
        }

        return GetInstCalleeInfoInGeneral(member, funcDecl, thisType, isVirtualFuncCall)
    }

    private func GetInstCalleeInfoFromVarInit(expr: AstRefExpr, calleeDecl: AstFuncDecl): FaithfulInstCalleeInfo {
        let thisType = TranslateMemberOwnerType(calleeDecl)
        let funcType = TranslatorAST.RequireFuncType(pool, TranslateType(expr))
        let paramTys = ArrayList<ChirTypeId>()
        for (paramTy in ArrayList<ChirTypeId>(ParamTypesOf(pool, funcType))) {
            paramTys.add(paramTy)
        }
        let instantiatedTypeArgs = ArrayList<ChirTypeId>()
        for (instTy in expr.instTys) {
            instantiatedTypeArgs.add(TranslateType(instTy))
        }
        CJC_ASSERT(calleeDecl.TestAttr(AstAttribute.STATIC))
        return FaithfulInstCalleeInfo(thisType, thisType, paramTys, ReturnTypeOf(pool, funcType),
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

    private func GetInstCalleeInfoInGeneral(expr: AstNameReferenceExpr, resolvedFuncDecl: AstFuncDecl, thisType: ChirTypeId,
        isVirtualFuncCall: Bool): FaithfulInstCalleeInfo {
        var virtualCall = isVirtualFuncCall
        var originalFuncDecl = if (virtualCall) {
            TopOverriddenDecl(resolvedFuncDecl)
        } else {
            resolvedFuncDecl
        }
        let translatedFuncType = TranslatorAST.RequireFuncType(pool, TranslateType(expr))
        let paramTys = ArrayList<ChirTypeId>()
        for (paramTy in ArrayList<ChirTypeId>(ParamTypesOf(pool, translatedFuncType))) {
            paramTys.add(paramTy)
        }
        var calleeFuncTy = translatedFuncType
        if (!resolvedFuncDecl.TestAttr(AstAttribute.STATIC)) {
            paramTys.add(GetThisTypeWithModal(thisType, originalFuncDecl), at: 0)
            let retTy = if (ConstructorReturnsReceiver(resolvedFuncDecl)) {
                thisType
            } else {
                ReturnTypeOf(pool, translatedFuncType)
            }
            calleeFuncTy = pool.GetFuncTy(paramTys.toArray(), retTy)
        }
        let funcInstArgs = ArrayList<ChirTypeId>()
        for (instTy in expr.instTys) {
            funcInstArgs.add(TranslateType(instTy))
        }
        let thisDerefTy = StripAllRefs(pool, thisType)
        var parentTypeOpt = GetExactParentType(thisDerefTy, originalFuncDecl, calleeFuncTy, funcInstArgs, virtualCall)
        if (parentTypeOpt.isNone()) {
            CJC_ASSERT(!virtualCall)
            originalFuncDecl = TopOverriddenDecl(originalFuncDecl)
            parentTypeOpt = GetExactParentType(thisDerefTy, originalFuncDecl, calleeFuncTy, funcInstArgs, true)
            virtualCall = true
        }
        if (parentTypeOpt.isNone()) {
            throw IllegalStateException("faithful AST2CHIR GetInstCalleeInfoInGeneral failed to find parent type: " +
                "callee=${originalFuncDecl.identifier.Val()}, this=${ArenaTypeName(pool, thisType)}, thisDeref=${ArenaTypeName(pool, thisDerefTy)}, " +
                "virtual=${virtualCall}, isStatic=${originalFuncDecl.TestAttr(AstAttribute.STATIC)}")
        }
        let parentType = parentTypeOpt.getOrThrow()
        if (!originalFuncDecl.TestAttr(AstAttribute.STATIC) &&
            !(IsStruct(pool, thisDerefTy) && originalFuncDecl.TestAttr(AstAttribute.MUT))) {
            paramTys[0] = GetThisTypeWithModal(parentType, originalFuncDecl)
            let retTy = if (ConstructorReturnsReceiver(originalFuncDecl)) {
                paramTys[0]
            } else { ReturnTypeOf(pool, calleeFuncTy) }
            calleeFuncTy = pool.GetFuncTy(paramTys.toArray(), retTy)
        }
        var instThisType = thisType
        if (virtualCall && (expr as AstRefExpr).isSome()) {
            instThisType = GetThisTypeWithModal(pool.GetRefTy(pool.GetThisTy()), resolvedFuncDecl)
        }
        return FaithfulInstCalleeInfo(parentType, instThisType, paramTys, ReturnTypeOf(pool, calleeFuncTy),
            funcInstArgs, virtualCall, originalFuncDecl)
    }

    // A specialized body is lowered from the generic declaration. Its implicit receiver is the
    // instantiated owner, which C++ reads from the GENERIC_INSTANTIATED outer declaration.
    internal func ConcreteOwnerType(): Option<ChirTypeId> {
        if (subst.isNone()) { return None }
        let owner = currentAstFuncDecl.flatMap({ fn => GetOuterStructDecl(fn) }) ?? return None
        return GetDeclTy(owner).map({ ty => TranslateType(ty) })
    }

    internal func GetInstCalleeInfoFromRefExpr(expr: AstRefExpr, calleeDecl: AstFuncDecl): FaithfulInstCalleeInfo {
        let currentFunc = CurrentFunction()
        let current = types.ReadFunction(currentFunc)
        if (current.kind == UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT)) ||
            types.ReadString(current.sourceName) == "static.init") {
            return GetInstCalleeInfoFromVarInit(expr, calleeDecl)
        }

        var caller = types.ReadFunction(currentFunc).owner
        let owner = types.ReadDefinition(caller)
        let thisType = ConcreteOwnerType() ?? DeclReceiverType(owner)
        let thisTypeRef = GetThisTypeWithModal(thisType, calleeDecl)
        if (IsCustom(pool, thisType)) { caller = DefOf(pool, thisType) }
        let isVirtualFuncCall = TranslatorAST.IsVirtualFuncCall(pool, caller, calleeDecl, false)
        return GetInstCalleeInfoInGeneral(expr, calleeDecl, thisTypeRef, isVirtualFuncCall)
    }

    private func TranslateMemberAccessInstArgs(member: AstMemberAccess): ArrayList<ChirTypeId> {
        let out = ArrayList<ChirTypeId>()
        for (instTy in member.instTys) {
            out.add(TranslateType(instTy))
        }
        return out
    }

    // The receiver mode is part of a method's identity (BaseMangler.MangleReceiverMode, and the vtable
    // slot key FuncSigIsMatched compares it), so it is kept even when this package is compiled without
    // --enable-local-mode: a std built with --local-mode-api declares `!=`, `!=(this @local!)` and
    // `!=(this @local?)` side by side, and erasing the mode here made all three one signature.
    // Upstream translates the mode unconditionally (src/CHIR/IR/ChirTypeId/ArenaCHIRType.cpp:280,
    // src/CHIR/AST2CHIR/TranslateASTNode/TranslateMemberAccess.cpp:54 @63bf237b). NOT is a no-op.
    private func GetThisTypeWithModal(thisType: ChirTypeId, decl: AstFuncDecl): ChirTypeId {
        let ty = AddRefIfFuncIsMutOrClass(thisType, decl)
        return pool.WithModal(ty, UInt8(ASTModal2CHIRModal(GetReceiverMode(decl)).HashIndex()))
    }

    private func AddRefIfFuncIsMutOrClass(thisType: ChirTypeId, funcDecl: AstFuncDecl): ChirTypeId {
        if (IsRef(pool, thisType)) {
            return thisType
        }
        if (IsClassOrArray(pool, thisType) || funcDecl.TestAnyAttr(AstAttribute.MUT, AstAttribute.CONSTRUCTOR)) {
            return pool.GetRefTy(thisType)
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
            if (IsRef(pool, thisObj.ty)) {
                let refTy = thisObj.ty
                if (IsRef(pool, StripRef(pool, refTy))) {
                    thisObj = Load(StripRef(pool, refTy), thisObj, CurrentBlock())
                }
            }
        } else if (!baseTy.IsStruct() || !funcDecl.TestAttr(AstAttribute.MUT)) {
            if (IsRef(pool, thisObj.ty)) {
                let refTy = thisObj.ty
                if (!IsRef(pool, StripRef(pool, refTy))) {
                    thisObj = Load(StripRef(pool, refTy), thisObj, CurrentBlock())
                }
            }
        }
        return thisObj
    }

    public func WrapMemberMethodByLambda(funcDecl: AstFuncDecl, instFuncType: FaithfulInstCalleeInfo,
        thisObj: Option<IrVal>, ref!: Option<AstNameReferenceExpr> = None): IrVal {
        let topLevelFunc = CurrentFunction()
        let lambdaMangledName = FaithfulTranslatorGenerateLambdaFuncMangleName(ArenaSymbolName(types, types.ReadFunction(topLevelFunc).name), lambdaWrapperCounter)
        lambdaWrapperCounter++

        let lambdaParamTypes = instFuncType.instParamTys.clone()
        if (thisObj.isSome()) {
            if (lambdaParamTypes.isEmpty()) {
                throw IllegalStateException("faithful AST2CHIR member wrapper expected receiver parameter")
            }
            lambdaParamTypes.remove(at: 0)
        }
        let lambdaType = pool.GetFuncTy(lambdaParamTypes.toArray(), instFuncType.instRetTy)
        let lambdaBlockGroup = emit.CreateBlockGroup()
        let lambda = emit.CreateLambda(lambdaType, lambdaType, lambdaBlockGroup, CurrentBlock(), isLocalFunc: false,
            identifier: lambdaMangledName, srcCodeIdentifier: funcDecl.identifier.Val())

        let entry = emit.CreateBlock(lambdaBlockGroup)
        emit.body.SetGroupEntry(lambdaBlockGroup, entry)
        for (paramTy in lambdaParamTypes) {
            emit.CreateParameter(paramTy, INVALID_LOCATION, lambda)
        }
        let retVal = emit.CreateAllocate(pool.GetRefTy(instFuncType.instRetTy),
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
            let rtti = emit.CreateGetRTTIStatic(pool.GetUnitTy(),
                StripAllRefs(pool, instFuncType.thisType), CurrentBlock())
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
        let instTypeArgs = if (specialized.isSome()) { ArrayList<ChirTypeId>() } else { instFuncType.instantiatedTypeArgs }
        let callee = specialized ?? GetSymbolTable(instFuncType.originalFuncDecl)
        let receiver: Option<ChirTypeId> = if (instFuncType.thisType == ARENA_INVALID_ID) { None } else { Some(instFuncType.thisType) }
        return emit.CreateApply(instFuncType.instRetTy, callee, Call(args: args,
            instTypeArgs: instTypeArgs, thisType: receiver), CurrentBlock())
    }

    public func GenerateInvokeCallContext(instFuncType: FaithfulInstCalleeInfo, caller: IrVal,
        args: ArrayList<IrVal>, strategy!: OverflowStrategy = OverflowStrategy.THROWING
    ): ArenaInvokeContext {
        // C++ TranslateRefExpr.cpp GenerateInvokeCallContext (09/04): callee is the symbol of originalFuncDecl,
        // not GetExpectedFunc on the receiver type.
        let originalFuncDecl = instFuncType.originalFuncDecl
        let method = GetSymbolTable(originalFuncDecl)
        // Split interface operators have no unprefixed slot. As in GenerateInvokeCallContext
        // in TranslateRefExpr.cpp, an explicit NA selects the saturating slot.
        let overflow = if (!IsOverflowOpCall(originalFuncDecl)) {
            OverflowStrategy.NA
        } else if (strategy == OverflowStrategy.NA) {
            OverflowStrategy.SATURATING
        } else {
            strategy
        }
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
        return IsOverflowOperator(funcDecl.identifier.Val(), pool,
            TranslatorAST.RequireFuncType(pool, TranslateType(FunctionSignatureNode(funcDecl))))
    }

    internal func LocalDeclaredTypes(value: IrVal): ArrayList<ChirTypeId> {
        let types = DeclaredTypes(shell)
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
    private func TransformThisType(rawThis: IrVal, expectedTy: ChirTypeId, curLambda: IrVal): IrVal {
        let rawThisTy = rawThis.ty
        if (rawThisTy == expectedTy) {
            return rawThis
        }
        let parentBlock = emit.body.ReadLink(emit.DefExpr(curLambda)).parent
        if (IsRef(pool, rawThisTy)) {
            if (IsStruct(pool, StripRef(pool, rawThisTy))) {
                CJC_ASSERT(StripRef(pool, rawThisTy) == expectedTy)
                let load = Load(expectedTy, rawThis, parentBlock)
                emit.InsertBefore(emit.DefExpr(curLambda), emit.DefExpr(load))
                return load
            }
        }
        return emit.CastOrBox(rawThis, expectedTy, parentBlock, INVALID_LOCATION, before: emit.DefExpr(curLambda))
    }

    internal func GetExactParentType(fuzzyParentType: ChirTypeId, resolvedFunction: AstFuncDecl, funcType: ChirTypeId,
        funcInstTypeArgs: ArrayList<ChirTypeId>, checkAbstractMethod: Bool): Option<ChirTypeId> {
        if (IsNothing(pool, fuzzyParentType)) {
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
            return StripAllRefs(pool, parentTy)
        }
        let funcName = resolvedFunction.identifier.Val()
        let isStatic = resolvedFunction.TestAttr(AstAttribute.STATIC)
        return FindMethodReceiver(fuzzyParentType, funcName, funcType, isStatic, funcInstTypeArgs.toArray(),
            checkAbstractMethod, HashSet<ChirTypeId>())
    }

    private func LookupReceiverMethod(owner: DefId, name: String, signature: ChirTypeId, isStatic: Bool,
        bindings: HashMap<ChirTypeId, ChirTypeId>, args: Array<ChirTypeId>, checkAbstract: Bool): Option<FuncId> {
        // WithMethodIndex freezes declarations for the body workers. A missing key rules out
        // every overload on this owner, including wrappers and relaxed modal matches. Avoid
        // the general lookup's fallback scan over all specializations on a generic owner.
        if (let Some(index) <- arena.methodIndex) {
            let key = ArenaMethodKey(owner, name, isStatic, args.size, Int64(pool.ReadType(signature).argLen))
            if (index.Candidates(key).isNone()) { return None }
        }
        return ArenaGetExpectedFunc(pool, owner, name, signature, isStatic, bindings, args, checkAbstract, pkg: arena)
    }

    private func FindMethodReceiver(ty: ChirTypeId, name: String, signature: ChirTypeId, isStatic: Bool,
        args: Array<ChirTypeId>, checkAbstract: Bool, seen: HashSet<ChirTypeId>): Option<ChirTypeId> {
        if (!seen.add(ty)) { return None }
        if (IsCustom(pool, ty)) {
            let owner = DefOf(pool, ty)
            if (LookupReceiverMethod(owner, name, signature, isStatic, ArenaGetInstMap(pool, ty),
                args, checkAbstract).isSome()) { return ty }
        }
        // Search the superclass and declared interfaces before interfaces
        // introduced by applicable extensions.
        let parents = if (IsGeneric(pool, ty)) { ArrayList<ChirTypeId>(ArenaParents(pool, ty)) }
            else { ArenaOptParents(pool, ty) }
        let hierarchy = ArenaTypeHierarchy(pool, pkg: arena)
        for (ext in ArenaExtensions(pool, ty)) {
            let definition = pool.ReadDefinition(ext)
            // Sema has already resolved the call. Match the receiver structurally
            // so an open type argument such as CPointer<T> keeps its binder.
            let bindings = HashMap<ChirTypeId, ChirTypeId>()
            let target = StripAllRefs(pool, definition.extendedType)
            if (!ArenaOptBind(pool, target, pool.WithModal(ty, pool.ReadType(target).modal), bindings)) { continue }
            parents.add(all: hierarchy.DirectParents(definition, bindings))
            if (let Some(method) <- LookupReceiverMethod(ext, name, signature, isStatic, bindings, args, checkAbstract)) {
                if (IsCustom(pool, ty) || arena.WrappedRawMethod(method).isNone()) {
                    return ArenaOptSubstitute(pool, definition.extendedType, bindings)
                }
            }
        }
        for (parent in parents) {
            if (let Some(found) <- FindMethodReceiver(parent, name, signature, isStatic, args, checkAbstract, seen)) {
                return found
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
            let instTypeArgs = if (specialized.isSome()) { ArrayList<ChirTypeId>() } else { TranslateMemberAccessInstArgs(expr) }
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
        if (IsFunc(pool, callee.ty)) {
            let funcTy = callee.ty
            return ParamTypesOf(pool, funcTy).size > 0 && IsRef(pool, pool.TypeArgument(funcTy, 0))
        }
        return false
    }

    internal func FuncParamTypes(expr: AstCallExpr, calleeDecl: AstFuncDecl,
        thisType!: Option<ChirTypeId> = None): ArrayList<ChirTypeId> {
        let out = ArrayList<ChirTypeId>()
        let funcTy = TranslatorAST.CallBaseFuncTy(expr, calleeDecl)
        let genericParams = TranslateFuncGenericParams(calleeDecl)
        let replacements = TranslateFuncInstArgs(expr, calleeDecl)
        AddMemberOwnerGenericReplacements(calleeDecl, thisType, genericParams, replacements)
        for (paramTy in funcTy.paramTys) {
            out.add(SubstituteGenericType(TranslateType(paramTy), genericParams, replacements))
        }
        return out
    }

    internal func AddMemberOwnerGenericReplacements(calleeDecl: AstFuncDecl, thisType: Option<ChirTypeId>,
        genericParams: ArrayList<ChirTypeId>, replacements: ArrayList<ChirTypeId>): Unit {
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
        let receiverCustom = StripAllRefs(pool, receiverTy)
        if (!IsCustom(pool, receiverCustom)) { return }
        let receiverArgs = TypeArgsOf(pool, receiverCustom)
        var idx: Int64 = 0
        while (idx < generic.typeParameters.size && idx < receiverArgs.size) {
            match (generic.typeParameters[idx].GetTy()) {
                case Some(paramTy) =>
                    let genericTy = TranslateType(paramTy)
                    if (IsGeneric(pool, genericTy)) {
                        genericParams.add(genericTy)
                        replacements.add(receiverArgs[idx])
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
        let selector = if (IsBoolean(pool, selectorTy)) {
            emit.CreateBoolConstant(selectorTy, enumId != 0, CurrentBlock())
        } else {
            emit.CreateIntConstant(selectorTy, enumId, CurrentBlock())
        }
        SetExpressionLocation(selector, loc)
        if (!enumDecl.hasArguments) {
            return TypeCastOrBoxIfNeeded(selector, enumType, loc)
        }
        let args = ArrayList<IrVal>()
        args.add(selector)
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
        var thisType: Option<ChirTypeId> = Some(calleeInfo.thisType)
        var thisObj: Option<IrVal> = None
        var expectedThisObjTy: Option<ChirTypeId> = None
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
                    !HasFunctionAttr(types.ReadFunction(topLevelFunc), Attribute.STATIC)) {
                    emit.CreateGetRTTI(pool.GetUnitTy(),
                        GetCurrentThisObject(), CurrentBlock())
                } else {
                    emit.CreateGetRTTIStatic(pool.GetUnitTy(),
                        StripAllRefs(pool, parentTy), CurrentBlock())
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
        let instTypeArgs = if (specialized.isSome()) { ArrayList<ChirTypeId>() } else { calleeInfo.instantiatedTypeArgs }
        let callee = specialized ?? GetSymbolTable(calleeInfo.originalFuncDecl)
        return CreateAndAppendApplyCallFromCallExpr(resultTy, callee, Call(args: argValues,
            instTypeArgs: instTypeArgs, thisType: Some(calleeInfo.thisType)), expr)
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/Translator.cpp:204-215.
    internal func CreateGetElementRefWithPath(loc: DebugLocation, lhsBase: IrVal, path: ArrayList<String>,
        block: BlockId, customType: ChirTypeId): IrVal {
        let (memberType, isReadOnly) = ArenaGetInstMemberTypeByNameCheckingReadOnly(pool, customType, path)
        let memberRefType = pool.GetRefTy(memberType)
        let getMemberRef = emit.CreateGetElementByName(memberRefType, lhsBase, path.toArray(), block)
        SetExpressionLocation(getMemberRef, loc)
        if (((emit.body.ValueAttributes(lhsBase.id)[0] & ArenaAttr(Attribute.READONLY)) != 0) || isReadOnly) {
            AppendAttrs(getMemberRef.id, ArenaAttr(Attribute.READONLY), 0)
        }
        return getMemberRef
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
                        let lhsCustomType = StripAllRefs(pool, baseType)
                        if (IsRef(pool, baseType)) {
                            thisObj = Some(CreateGetElementRefWithPath(loc, base, thisObjValueInfo.path,
                                CurrentBlock(), lhsCustomType))
                        } else {
                            let memberType = ArenaGetInstMemberTypeByName(pool, lhsCustomType, thisObjValueInfo.path)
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
                        thisObj = Some(emit.CreateUnitConstant(pool.GetUnitTy(), CurrentBlock()))
                    } else if (baseAstType.IsNothing()) {
                        thisObj = Some(emit.CreateNullConstant(pool.GetNothingTy(), CurrentBlock()))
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
        CJC_ASSERT(IsReferenceTypeWithRefDims(pool, thisObjType, CLASS_REF_DIM) ||
            IsReferenceTypeWithRefDims(pool, thisObjType, 1) ||
            IsValueOrGenericTypeWithRefDims(pool, thisObjType, 1) ||
            IsValueOrGenericTypeWithRefDims(pool, thisObjType, 0))
        if (!needsMutableThis) {
            if (IsReferenceTypeWithRefDims(pool, thisObjType, CLASS_REF_DIM) ||
                IsValueOrGenericTypeWithRefDims(pool, thisObjType, 1)) {
                let pureThisObjType = StripAllRefs(pool, thisObjType)
                var targetType = pureThisObjType
                if (IsReferenceType(pool, pureThisObjType)) {
                    targetType = pool.GetRefTy(pureThisObjType)
                }
                let load = Load(targetType, result, CurrentBlock())
                SetExpressionLocation(load, loc)
                result = load
            }
        } else {
            CJC_ASSERT(!IsValueOrGenericTypeWithRefDims(pool, thisObjType, 0))
            if (IsReferenceTypeWithRefDims(pool, thisObjType, CLASS_REF_DIM)) {
                let pureThisObjType = StripAllRefs(pool, thisObjType)
                let targetType = pool.GetRefTy(pureThisObjType)
                let load = Load(targetType, result, CurrentBlock())
                SetExpressionLocation(load, loc)
                result = load
            }
        }
        return result
    }

    private func NormalizeThisObjectForNonStaticMemberFuncCall(rawThisObj: IrVal, needsMutableThis: Bool): IrVal {
        let rawThisObjTy = rawThisObj.ty
        if (!(IsReferenceTypeWithRefDims(pool, rawThisObjTy, CLASS_REF_DIM) ||
            IsReferenceTypeWithRefDims(pool, rawThisObjTy, 1) ||
            IsValueOrGenericTypeWithRefDims(pool, rawThisObjTy, 1) ||
            IsValueOrGenericTypeWithRefDims(pool, rawThisObjTy, 0))) {
            throw IllegalStateException("faithful AST2CHIR unsupported this object type: ${ArenaTypeName(pool, rawThisObjTy)}")
        }
        var thisObj = rawThisObj
        if (!needsMutableThis) {
            if (IsReferenceTypeWithRefDims(pool, rawThisObjTy, CLASS_REF_DIM) ||
                IsValueOrGenericTypeWithRefDims(pool, rawThisObjTy, 1)) {
                let pureThisObjTy = StripAllRefs(pool, rawThisObjTy)
                var targetTy = pureThisObjTy
                if (IsReferenceType(pool, pureThisObjTy)) {
                    targetTy = pool.GetRefTy(pureThisObjTy)
                }
                thisObj = Load(targetTy, rawThisObj, CurrentBlock())
            }
        } else {
            if (IsValueOrGenericTypeWithRefDims(pool, rawThisObjTy, 0)) {
                throw IllegalStateException("faithful AST2CHIR mutable this object is not a reference: ${ArenaTypeName(pool, rawThisObjTy)}")
            }
            if (IsReferenceTypeWithRefDims(pool, rawThisObjTy, CLASS_REF_DIM)) {
                let pureThisObjTy = StripAllRefs(pool, rawThisObjTy)
                let targetTy = pool.GetRefTy(pureThisObjTy)
                thisObj = Load(targetTy, rawThisObj, CurrentBlock())
            }
        }
        return thisObj
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateCallExpr.cpp:76-94.
    internal func GetCurrentThisObject(resolved: AstFuncDecl): IrVal {
        let currentFunction = CurrentFunction()
        let thisVariable = GetCurrentThisObject()
        let isThisRef = IsConstructorRow(types, types.ReadFunction(currentFunction)) || HasFunctionAttr(types.ReadFunction(currentFunction), Attribute.MUT) ||
            types.ReadFunction(currentFunction).kind == UInt8(FuncKindIndex(FuncKind.SETTER))
        let needThisRef = resolved.TestAttr(AstAttribute.MUT) ||
            resolved.TestAttr(AstAttribute.CONSTRUCTOR) || resolved.isSetter
        if (IsStructMethod(currentFunction) && isThisRef && !needThisRef) {
            let objectType = thisVariable.ty
            CJC_ASSERT(IsRef(pool, objectType))
            let objectBaseType = StripRef(pool, objectType)
            CJC_ASSERT(!IsRef(pool, objectBaseType))
            CJC_ASSERT(IsStruct(pool, objectBaseType))
            return Load(objectBaseType, thisVariable, CurrentBlock())
        }
        return thisVariable
    }

    internal func GetCurrentThisObject(): IrVal {
        let fn = CurrentFunction()
        if (ReturnsReceiver(types, types.ReadFunction(fn))) {
            let receiver = Load(ReturnTypeOf(pool, types.ReadFunction(fn).signature),
                GroupReturn(emit.body.RootGroup()).getOrThrow(), CurrentBlock())
            return receiver
        }
        if (Int64(types.ReadFunction(fn).defaultHelpers.len) > 0) {
            return RootParam(0)
        }
        throw IllegalStateException("faithful AST2CHIR member access requires current this object")
    }

    private func TranslateMemberOwnerType(funcDecl: AstFuncDecl): ChirTypeId {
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
