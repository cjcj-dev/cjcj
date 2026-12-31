package cjcj::chir.translate

import cjcj::chir.*
import std.collection.*
import cjcj::ast.TypeKind as AstTypeKind
import cjcj::utils.{CJC_ABORT, CJC_ASSERT, OverflowStrategy}
import cjcj::sema.{GenerateTypeMapping, ImplicitToExternOperand, IsBuiltinBinaryExpr, IsBuiltinUnaryExpr,
    IsOrdinaryAssignmentCall}
import cjcj::ast.{IsInDeclWithAttribute, MonoItem}
import cjcj::ast.{ASTKind, TypeSubst}
import cjcj::ast.IsValidCFuncConstructorCall
import cjcj::ast.GetReceiverMode
import cjcj::ast.BuiltInDecl
import cjcj::ast.BuiltInType
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.CallExpr as AstCallExpr
import cjcj::ast.CallKind as AstCallKind
import cjcj::ast.ExtendDecl as AstExtendDecl
import cjcj::ast.Expr as AstExpr
import cjcj::ast.FuncArg as AstFuncArg
import cjcj::ast.FuncDecl as AstFuncDecl
import cjcj::ast.GenericsTy as AstGenericsTy
import cjcj::ast.MemberAccess as AstMemberAccess
import cjcj::ast.NameReferenceExpr as AstNameReferenceExpr
import cjcj::ast.Node as AstNode
import cjcj::ast.RefExpr as AstRefExpr
import cjcj::ast.TokenKind as AstTokenKind
import cjcj::ast.Ty as AstTy
import cjcj::ast.TryExpr as AstTryExpr

extend Translator {
    internal func ResolvedMethod(ref: Option<AstNameReferenceExpr>, target: AstFuncDecl): AstFuncDecl {
        if ((let Some(site) <- ref) && (let Some(registry) <- mono)) {
            return registry.catalog.FindResolvedMethod(site, subst ?? TypeSubst()) ?? target
        }
        return target
    }

    private func OutsideCollection(registry: ArenaMonoFunctions): Bool {
        let fn = currentAstFuncDecl ?? return false
        // CHIR also emits reusable templates and frozen imported bodies outside the GI worklist.
        return subst.isNone() && (IsInDeclWithAttribute(fn, AstAttribute.GENERIC) ||
            (fn.TestAttr(AstAttribute.IMPORTED) && !registry.catalog.usedSrcImportedDecls.contains(fn)))
    }

    private func ConcreteItem(ref: Option<AstNameReferenceExpr>, target: AstFuncDecl, result: Option<AstTy>): Option<MonoItem> {
        let registry = mono ?? return None
        if ((let Some(site) <- ref) && (let Some(item) <- registry.catalog.FindCallee(site, subst ?? TypeSubst())) &&
            item.genericDecl == target) {
            return if (registry.CanUseInstance(item, shell)) { item } else { None }
        }
        let mapping = registry.ConcreteBindings(ref, target, result, subst) ?? return None
        if (let Some(item) <- registry.FindItem(target, mapping)) {
            return if (registry.CanUseInstance(item, shell)) { item } else { None }
        }
        if (!registry.policy.RequireInstantiation(target) ||
            registry.policy.IsDeferredLocalFrozenMember(target)) { return None }
        if ((let Some(owner) <- target.outerDecl) && owner.IsNominalDecl() && owner.GetGeneric().isSome() &&
            !registry.policy.RequireInstantiation(owner)) { return None }
        if (OutsideCollection(registry)) { return None }
        throw IllegalStateException("missing catalog specialization of " + target.identifier.Val() +
            " from " + ArenaSymbolName(types, types.ReadFunction(shell).name))
    }

    private func MonoValue(item: MonoItem): IrVal {
        let registry = mono.getOrThrow()
        if (registry.IsNestedLambda(item)) { return state.localInstances[item.mangledName] }
        return External(registry.Shell(item))
    }

    internal func Specialization(ref: Option<AstNameReferenceExpr>, target: AstFuncDecl, result: Option<AstTy>): Option<IrVal> {
        ConcreteItem(ref, target, result).map({ item => MonoValue(item) })
    }

    internal func Specialization(call: AstCallExpr, target: AstFuncDecl): Option<IrVal> {
        Specialization(call.baseFunc.flatMap({ base => base as AstNameReferenceExpr }), target, call.GetTy())
    }

    internal func ArrayCallee(expr: AstExpr, target: AstFuncDecl): (IrVal, Bool) {
        if ((let Some(registry) <- mono) && target.TestAttr(AstAttribute.GENERIC) &&
            registry.policy.RequireInstantiation(target)) {
            let args = ArrayList<AstTy>()
            for (arg in RequireAstTy(expr).typeArgs) {
                let ty = ResolveType(arg)
                if (ty.HasGeneric()) { return (GetSymbolTable(target), false) }
                args.add(ty)
            }
            if (let Some(fn) <- registry.Find(target, GenerateTypeMapping(target, args), caller: shell,
                requireCatalogEntry: !OutsideCollection(registry))) {
                return (External(fn), true)
            }
        }
        return (GetSymbolTable(target), false)
    }

    private func ProcessCallExpr(expr: AstCallExpr): Option<IrVal> {
        if (subst.isSome() && (let Some(target) <- expr.resolvedFunction) &&
            (let Some(member) <- expr.baseFunc.flatMap({ base => base as AstMemberAccess })) &&
            (let Some(receiver) <- member.baseExpr)) {
            let op = target.op
            let ty = RequireAstTy(receiver)
            if (expr.args.isEmpty() && IsBuiltinUnaryExpr(op, ty)) {
                return EmitUnary(expr, op, receiver, TranslateLocation(expr))
            }
            if (expr.args.size == 1 && (let Some(rhs) <- expr.args[0].expr) &&
                op != AstTokenKind.LSQUARE && IsBuiltinBinaryExpr(op, ty, RequireAstTy(rhs))) {
                return EmitBinary(expr, op, receiver, rhs, TranslateLocation(expr))
            }
        }
        if (let Some(intrinsicResult) <- TranslateIntrinsicCall(expr)) {
            return Some(intrinsicResult)
        }
        if (let Some(cfuncCtor) <- TranslateCFuncConstructorCall(expr)) {
            return Some(cfuncCtor)
        }
        if (let Some(cstrCtor) <- TranslateCStringCtorCall(expr)) {
            return Some(cstrCtor)
        }
        // C++: TranslateCallExpr.cpp:1145-1148 Translator::ProcessCallExpr.
        if (expr.resolvedFunction.isNone() &&
            RequireAstTy(TranslatorAST.RequireExpr(expr.baseFunc, "Nothing call base")).IsNothing()) {
            let callee = TranslateExprArg(TranslatorAST.RequireExpr(expr.baseFunc, "Nothing call base"))
            for (argument in expr.args) {
                let _ = TranslateExprArg(TranslatorAST.RequireExpr(argument.expr, "Nothing call argument"))
            }
            let loc = TranslateLocation(expr)
            let exit = emit.CreateExit(None, CurrentBlock())
            SetExpressionLocation(exit, loc)
            currentBlock = CreateBlock()
            SetBlockLocation(CurrentBlock(), loc)
            return Some(callee)
        }
        if (let Some(funcTypeValueCall) <- TranslateFuncTypeValueCall(expr)) {
            return Some(funcTypeValueCall)
        }
        let original = expr.resolvedFunction ?? ResolveCalleeFromBase(expr)
        let calleeDecl = ResolvedMethod(expr.baseFunc.flatMap({ base => base as AstNameReferenceExpr }), original)
        if (let Some(value) <- TranslateIntegerCountableCall(expr, calleeDecl)) {
            return value
        }
        if (calleeDecl.TestAttr(AstAttribute.ENUM_CONSTRUCTOR)) {
            return TranslateEnumCtorCall(expr, calleeDecl)
        }
        if (TranslatorAST.IsStructOrClassCtorCall(expr, calleeDecl)) {
            return TranslateStructOrClassCtorCall(expr, calleeDecl)
        }
        if (calleeDecl.IsMemberDecl() && !calleeDecl.TestAttr(AstAttribute.CONSTRUCTOR)) {
            return TranslateMemberFuncCall(expr, calleeDecl)
        }
        if (let Some(fn) <- Specialization(expr, calleeDecl)) {
            let sig = TranslatorAST.RequireFuncType(pool, fn.ty)
            let args = ArrayList<IrVal>()
            AppendTranslatedCallArgs(expr, calleeDecl, args, ArrayList<ChirTypeId>(ParamTypesOf(pool, sig)), ArrayList<IrVal>())
            return CreateAndAppendApplyCallFromCallExpr(ReturnTypeOf(pool, sig), fn, Call(args: args), expr)
        }
        let callee = GetSymbolTable(calleeDecl)
        let argValues = ArrayList<IrVal>()
        let (expectedParamTys, resultTy) = GetMemberFuncParamAndRetInstTypes(expr)
        AppendTranslatedCallArgs(expr, calleeDecl, argValues, expectedParamTys, ArrayList<IrVal>())
        let instTypeArgs = TranslateFuncInstArgs(expr, calleeDecl)
        return CreateAndAppendApplyCallFromCallExpr(resultTy, callee, Call(args: argValues,
            instTypeArgs: instTypeArgs), expr)
    }

    private func TranslateIntegerCountableCall(expr: AstCallExpr, target: AstFuncDecl): Option<IrVal> {
        if (target.fullPackageName != "std.core") { return None }
        let advance = target.identifier.Val() == "next"
        if (!advance && target.identifier.Val() != "position") { return None }
        if (expr.args.size != (if (advance) { 1 } else { 0 })) { return None }
        let extension = target.outerDecl.flatMap({ decl => decl as AstExtendDecl }) ?? return None
        let extendedTy = extension.extendedType.flatMap({ node => node.GetTy() }) ?? return None
        if (!extendedTy.IsSignedInteger() && !extendedTy.IsUnsignedInteger()) { return None }
        if (!extension.GetSuperInterfaceTys().any({ ty =>
            let decl = ty.declPtr ?? return false
            decl.fullPackageName == "std.core" && decl.identifier.Val() == "Countable"
        })) { return None }
        let member = expr.baseFunc.flatMap({ base => base as AstMemberAccess }) ?? return None
        let receiver = member.baseExpr ?? return None
        let receiverKind: AstTypeKind = RequireAstTy(receiver).kind
        if (receiverKind != extendedTy.kind) { return None }
        let step: Option<AstExpr> = if (advance) {
            let arg = TranslatorAST.RequireFuncArgExpr(expr.args[0], "Countable.next step")
            if (!RequireAstTy(arg).IsInteger()) { return None }
            Some(arg)
        } else { None }
        let value = GetDerefedValue(TranslateExprArg(receiver))
        // std.core's integer Countable methods use modular casts and addition,
        // including the unsigned implementations that spell negative steps as subtraction.
        let arg = step ?? return EmitWrappingIntegerCast(pool.GetInt64Ty(), value)
        let delta = EmitWrappingIntegerCast(value.ty, GetDerefedValue(TranslateExprArg(arg)))
        let result = emit.CreateBinaryExpression(ExprKind.ADD, value.ty, value, delta, CurrentBlock(),
            overflowStrategy: OverflowStrategy.WRAPPING)
        SetExpressionLocation(result, TranslateLocation(expr))
        return result
    }

    private func ProcessMapExpr(originExpr: AstNode, isSubScript: Bool): Unit {
        if (TranslatorAST.GetMapExpr(originExpr).isSome()) {
            let expr = (originExpr as AstExpr) ??
                throw IllegalStateException("faithful AST2CHIR map expression origin is not an expression")
            if (TryGetExprValue(expr).isSome()) {
                return
            }
            let isSuper = if (let Some(refExpr) <- (expr as AstRefExpr)) { refExpr.isSuper } else { false }
            if (!(isSubScript && isSuper)) {
                let chirNode = TranslateExprArg(expr)
                SetExprValue(expr, chirNode)
            }
        } else if (let Some(expr) <- (originExpr as AstExpr) && let Some(index) <- ImplicitToExternOperand(expr) &&
            let Some(shared) <- (DesugaredNode(index) as AstExpr) && let Some(mapped) <- shared.mapExpr &&
            mapped == shared) {
            // Only the index is shared. The getter and setter each call toExtern on its value.
            SetExprValue(shared, TranslateExprArg(index))
        }
    }

    private func TranslateCompoundAssignmentElementRef(memberAccess: AstMemberAccess): Unit {
        let loc = TranslateLocation(memberAccess)
        let baseExpr = TranslatorAST.RequireExpr(memberAccess.baseExpr, "compound assignment member base")
        let baseLeftValueInfo = TranslateExprAsLeftValue(baseExpr)
        let baseLeftValuePath = baseLeftValueInfo.path
        let baseLeftValue = baseLeftValueInfo.base.getOrThrow()
        if (baseLeftValuePath.isEmpty()) {
            SetExprValue(baseExpr, baseLeftValue)
        } else {
            let baseCustomType = StripAllRefs(pool, baseLeftValue.ty)
            let baseType = baseLeftValue.ty
            if (IsReferenceTypeWithRefDims(pool, baseType, 1) || IsValueOrGenericTypeWithRefDims(pool, baseType, 1)) {
                let memberRef = CreateGetElementRefWithPath(
                    loc, baseLeftValue, baseLeftValuePath, CurrentBlock(), baseCustomType)
                SetExprValue(baseExpr, memberRef)
            } else {
                let memberType = ArenaGetInstMemberTypeByName(pool, baseCustomType, baseLeftValuePath)
                CJC_ASSERT(IsValueOrGenericTypeWithRefDims(pool, baseType, 0))
                let getMember = emit.CreateFieldByName(
                    memberType, baseLeftValue, baseLeftValuePath.toArray(), CurrentBlock())
                SetExpressionLocation(getMember, loc)
                SetExprValue(baseExpr, getMember)
            }
        }
    }

    public func Visit(expr: AstCallExpr): Option<IrVal> {
        if (!expr.TestAttr(AstAttribute.SIDE_EFFECT)) {
            return ProcessCallExpr(expr)
        }
        let resolvedFunction = expr.resolvedFunction.getOrThrow()
        let baseFunc = TranslatorAST.RequireExpr(expr.baseFunc, "side-effect call base")
        if (resolvedFunction.isSetter) {
            if (let Some(memberAccess) <- (baseFunc as AstMemberAccess)) {
                let memberBase = TranslatorAST.RequireExpr(memberAccess.baseExpr, "side-effect setter member base")
                if (memberBase.mapExpr.isSome()) {
                    TranslateCompoundAssignmentElementRef(memberAccess)
                }
            } else {
                CJC_ASSERT((baseFunc as AstRefExpr).isSome())
            }
        } else if (resolvedFunction.TestAttr(AstAttribute.OPERATOR)) {
            let memberAccess = (baseFunc as AstMemberAccess).getOrThrow()
            CJC_ASSERT(TranslatorAST.RequireExpr(memberAccess.baseExpr, "side-effect operator member base").mapExpr.isSome())
            TranslateCompoundAssignmentElementRef(memberAccess)
        } else {
            CJC_ABORT()
        }
        let isSubScript = resolvedFunction.identifier.Val() == "[]"
        if (isSubScript) {
            let args = expr.desugarArgs.getOrThrow()
            CJC_ASSERT(!args.isEmpty())
            var idx: Int64 = 0
            while (idx + 1 < args.size) {
                ProcessMapExpr(TranslatorAST.RequireFuncArgExpr(args[idx].getOrThrow(), "subscript side-effect argument"), isSubScript)
                idx++
            }
        }
        return ProcessCallExpr(expr)
    }

    internal func GetFirstNothingTypeArgIndex(args: Array<IrVal>): Option<Int64> {
        var index: Int64 = 0
        for (arg in args) {
            if (IsNothing(pool, arg.ty)) {
                return Some(index)
            }
            index++
        }
        return None
    }

    internal func FinalizeNothingCallArguments(call: IrVal, callLoc: DebugLocation, warningLoc: DebugLocation): Unit {
        SetWarning(call, warningLoc)
        let exit = emit.CreateExit(None, CurrentBlock())
        SetExpressionLocation(exit, callLoc)
        currentBlock = CreateBlock()
        SetBlockLocation(CurrentBlock(), callLoc)
    }

    internal func HasTypeOfNothing(expr: AstTryExpr): Bool {
        if (!RequireAstTy(TranslatorAST.RequireBlock(expr.tryBlock, "try block")).IsNothing()) {
            return false
        }
        for (catchBlock in expr.catchBlocks) {
            if (!RequireAstTy(catchBlock).IsNothing()) {
                return false
            }
        }
        return true
    }

    private func TranslateEnumCtorCall(expr: AstCallExpr, calleeDecl: AstFuncDecl): IrVal {
        let loc = TranslateLocation(expr)
        let args = ArrayList<IrVal>()
        let selectorTy = GetEnumSelectorType(calleeDecl)
        let enumId = TranslatorAST.GetEnumCtorId(calleeDecl)
        let selector = if (IsBoolean(pool, selectorTy)) {
            emit.CreateBoolConstant(selectorTy, enumId != 0, CurrentBlock())
        } else {
            emit.CreateIntConstant(selectorTy, enumId, CurrentBlock())
        }
        SetExpressionLocation(selector, loc)
        args.add(selector)
        let expectedParamTys = FuncParamTypes(expr, calleeDecl)
        AppendTranslatedCallArgs(expr, calleeDecl, args, expectedParamTys, ArrayList<IrVal>())
        let tuple = emit.CreateTuple(TranslateType(expr), args.toArray(), CurrentBlock())
        SetExpressionLocation(tuple, loc)
        return tuple
    }

    internal func CreateApplyMaybeWithException(resultTy: ChirTypeId, callee: IrVal, callContext: ArenaCallContext,
        loc!: DebugLocation = INVALID_LOCATION): IrVal {
        if (let Some(errorBlock) <- CurrentTryCatchBlock()) {
            let successBlock = CreateBlock()
            let term = emit.CreateTryApply(resultTy, callee, callContext, successBlock, errorBlock,
                CurrentBlock())
            SetExpressionLocation(term, loc)
            currentBlock = successBlock
            return term
        }
        let apply = emit.CreateApply(resultTy, callee, callContext, CurrentBlock())
        SetExpressionLocation(apply, loc)
        return apply
    }

    internal func CreateAndAppendApplyCallFromCallExpr(resultTy: ChirTypeId, callee: IrVal, callContext: ArenaCallContext,
        expr: AstCallExpr): IrVal {
        let loc = TranslateLocation(expr)
        let firstNothing = GetFirstNothingTypeArgIndex(callContext.args)
        if (callContext.args.size == expr.args.size && firstNothing.isSome()) {
            let argumentRootLocation = BlockLocation(CurrentBlock())
            emit.CreateExit(None, CurrentBlock())
            currentBlock = CreateBlock()
            SetBlockLocation(CurrentBlock(), argumentRootLocation)
        }
        let result = CreateApplyMaybeWithException(resultTy, callee, callContext, loc: loc)
        let call = result
        if (expr.callKind == AstCallKind.CALL_SUPER_FUNCTION) {
            if (ArenaKind(emit.body, emit.DefExpr(call)) == ExprKind.APPLY) { SetPayloadWord(call, 2, 1u64) }
        }
        let warningLoc = if (let Some(base) <- expr.baseFunc) { TranslateLocation(base) } else { loc }
        if (firstNothing.isSome()) {
            FinalizeNothingCallArguments(call, loc, warningLoc)
            return result
        }
        if (IsNothing(pool, resultTy)) {
            let exit = emit.CreateExit(None, CurrentBlock())
            SetExpressionLocation(exit, loc)
            currentBlock = CreateBlock()
            SetBlockLocation(CurrentBlock(), loc)
        }
        return result
    }

    internal func CreateAllocateMaybeWithException(resultTy: ChirTypeId, allocatedTy: ChirTypeId,
        loc!: DebugLocation = INVALID_LOCATION): IrVal {
        if (let Some(errorBlock) <- CurrentTryCatchBlock()) {
            let successBlock = CreateBlock()
            let term = emit.CreateTryAllocate(resultTy, allocatedTy, successBlock, errorBlock,
                CurrentBlock())
            SetExpressionLocation(term, loc)
            currentBlock = successBlock
            return term
        }
        let allocate = emit.CreateAllocate(resultTy, allocatedTy, CurrentBlock())
        SetExpressionLocation(allocate, loc)
        return allocate
    }

    internal func CreateSpawnMaybeWithException(resultTy: ChirTypeId, futureObj: IrVal, spawnArg: Option<IrVal>): Unit {
        if (let Some(errorBlock) <- CurrentTryCatchBlock()) {
            let successBlock = CreateBlock()
            if (let Some(arg) <- spawnArg) {
                emit.CreateTrySpawn(resultTy, futureObj, arg, successBlock, errorBlock, CurrentBlock())
            } else {
                emit.CreateTrySpawn(resultTy, futureObj, successBlock, errorBlock, CurrentBlock())
            }
            currentBlock = successBlock
            return
        }
        if (let Some(arg) <- spawnArg) {
            emit.CreateSpawn(resultTy, futureObj, arg, CurrentBlock())
        } else {
            emit.CreateSpawn(resultTy, futureObj, CurrentBlock())
        }
    }

    internal static func ActiveCallArgs(expr: AstCallExpr): ArrayList<Option<AstFuncArg>> {
        if (let Some(desugarArgs) <- expr.desugarArgs) {
            return desugarArgs
        }
        let args = ArrayList<Option<AstFuncArg>>()
        for (arg in expr.args) {
            args.add(Some(arg))
        }
        return args
    }

    // Faithful port of Translator::TranslateIntrinsicCall
    // (cangjie_compiler/src/CHIR/AST2CHIR/TranslateASTNode/TranslateCallExpr.cpp:515).
    // A CallExpr whose callKind is CALL_INTRINSIC_FUNCTION is lowered to a CHIR Intrinsic
    // expression (carrying the IntrinsicKind + args), instead of an Apply to a symbol. The
    // intrinsic func decl itself is intentionally not collected (FaithfulAST2CHIR.cj:442/606,
    // mirroring ASTPackage2CHIR.cpp:230/538), so codegen dispatches via the intrinsic kind.
    private func TranslateIntrinsicCall(expr: AstCallExpr): Option<IrVal> {
        // Conditions to check if this is a call to intrinsic
        if (expr.callKind != AstCallKind.CALL_INTRINSIC_FUNCTION) {
            return None
        }
        let base = TranslatorAST.RequireExpr(expr.baseFunc, "intrinsic call base")
        let target = base.GetTarget() ??
            throw IllegalStateException("faithful AST2CHIR intrinsic call base has no target")
        let identifier = target.identifier.Val()
        let resultTy = TranslateType(expr)

        // Get the intrinsic kind. Determine the package the intrinsic was declared in, mirroring
        // the C++ ordering: generic decl's package, else outer decl's generic package, else the
        // target's own package. Headless intrinsics are resolved first inside LookupPackageIntrinsicKind.
        let packageName = if (let Some(genericDecl) <- target.genericDecl) {
            genericDecl.fullPackageName
        } else if (let Some(outerDecl) <- target.outerDecl) {
            if (let Some(outerGenericDecl) <- outerDecl.genericDecl) {
                outerGenericDecl.fullPackageName
            } else {
                target.fullPackageName
            }
        } else {
            target.fullPackageName
        }
        // These std.core declarations are CHIR array operations, not runtime intrinsic IDs.
        if (packageName == "std.core") {
            if (identifier == "rawArrayAllocate" || identifier == "rawArrayAllocate2" ||
                identifier == "rawArrayAllocate3") {
                CJC_ASSERT(expr.args.size == 1)
                let element = ElementTypeOf(pool, StripAllRefs(pool, resultTy))
                let size = TranslateExprArg(TranslatorAST.RequireFuncArgExpr(expr.args[0], "raw array allocation size"))
                return RequireResult(TryCreate(CurrentBlock(), TranslateLocation(expr), resultTy, element, size))
            }
            if (identifier == "rawArrayInitByValue") {
                let loc = TranslateLocation(expr)
                let types = ArrayList<ChirTypeId>(ParamTypesOf(pool, TranslateType(base)))
                CJC_ASSERT(expr.args.size == 3 && types.size == 3)
                let values = ArrayList<IrVal>()
                for (i in 0..3) {
                    let arg = TranslateExprArg(TranslatorAST.RequireFuncArgExpr(expr.args[i], "raw array initialization argument"))
                    values.add(TypeCastOrBoxIfNeeded(arg, types[i], loc))
                }
                let unit = pool.GetUnitTy()
                let initArray = emit.CreateRawArrayInitByValue(unit, values[0], values[1], values[2], CurrentBlock())
                SetExpressionLocation(initArray, loc)
                let result = emit.CreateUnitConstant(unit, CurrentBlock())
                return result
            }
            if (identifier == "isNull" && (let Some(callee) <- expr.resolvedFunction) && callee.IsMemberDecl()) {
                let loc = TranslateLocation(expr)
                let thisObj = TranslateThisObjectForNonStaticMemberFuncCall(expr, false)
                let callCtx = BodyIntrinsicArgs(
                    kind: IntrinsicKind.IS_NULL,
                    args: ArrayList<IrVal>([thisObj]),
                    instTypeArgs: ArrayList<ChirTypeId>())
                let notNullVal = CreateIntrinsicMaybeWithException(resultTy, callCtx, loc: loc)
                let isNullVal = emit.CreateUnaryExpression(ExprKind.NOT, resultTy, notNullVal, CurrentBlock())
                SetExpressionLocation(isNullVal, loc)
                return isNullVal
            }
            if (identifier == "-" && (let Some(callee) <- expr.resolvedFunction) && callee.IsMemberDecl()) {
                let loc = TranslateLocation(expr)
                let thisObj = TranslateThisObjectForNonStaticMemberFuncCall(expr, false)
                let offsetArgs = ArrayList<IrVal>()
                let prevDefaults = ArrayList<IrVal>([thisObj])
                AppendTranslatedCallArgs(expr, callee, offsetArgs, ArrayList<ChirTypeId>(), prevDefaults)
                CJC_ASSERT(offsetArgs.size == 1)
                let negOffset = emit.CreateUnaryExpression(
                    ExprKind.NEG, offsetArgs[0].ty, offsetArgs[0], CurrentBlock(),
                    overflowStrategy: OverflowStrategy.WRAPPING)
                SetExpressionLocation(negOffset, loc)
                let callCtx = BodyIntrinsicArgs(
                    kind: IntrinsicKind.CPOINTER_ADD,
                    args: ArrayList<IrVal>([thisObj, negOffset]),
                    instTypeArgs: ArrayList<ChirTypeId>())
                return CreateIntrinsicMaybeWithException(resultTy, callCtx, loc: loc)
            }
        }
        let intrinsicKind = LookupPackageIntrinsicKind(packageName, identifier) ?? IntrinsicKind.NOT_INTRINSIC

        // Translate arguments (mirrors TranslateFuncArgs(expr, nullptr, nullptr)): generate the
        // `this` object first for a non-static member intrinsic, then the explicit args with no
        // expected-type coercion.
        let args = ArrayList<IrVal>()
        let previousDefaultArgs = ArrayList<IrVal>()
        if (let Some(callee) <- expr.resolvedFunction) {
            if (callee.IsMemberDecl() && !callee.TestAttr(AstAttribute.CONSTRUCTOR) &&
                !callee.TestAttr(AstAttribute.STATIC)) {
                let thisObj = TranslateThisObjectForNonStaticMemberFuncCall(expr,
                    callee.TestAttr(AstAttribute.MUT))
                args.add(thisObj)
                previousDefaultArgs.add(thisObj)
            }
        }
        if (let Some(callee) <- expr.resolvedFunction) {
            AppendTranslatedCallArgs(expr, callee, args, ArrayList<ChirTypeId>(), previousDefaultArgs)
        } else {
            for (arg in ActiveCallArgs(expr)) {
                args.add(TranslateTrivialArgWithNoSugar(arg.getOrThrow(), None))
            }
        }

        var retTy = resultTy
        if (intrinsicKind == IntrinsicKind.BLACK_BOX && !args.isEmpty()) {
            // intrinsic blackBox's signature is blackBox<T>(v: T): T;
            // args need to be converted into reference types to control variable lifetimes.
            BlackBoxModifyArgTypeToRef(args)
            retTy = args[0].ty
        }

        let instTypeArgs = ArrayList<ChirTypeId>()
        if (let Some(nameRef) <- (base as AstNameReferenceExpr)) {
            for (instTy in nameRef.instTys) {
                instTypeArgs.add(TranslateType(instTy))
            }
        }
        if (intrinsicKind == IntrinsicKind.CPOINTER_READ) {
            if (args.size == 1) {
                args.add(emit.CreateIntConstant(pool.GetInt64Ty(), 0, CurrentBlock()))
            }
            if (instTypeArgs.isEmpty()) {
                instTypeArgs.add(resultTy)
            }
        } else if (intrinsicKind == IntrinsicKind.CPOINTER_WRITE) {
            if (args.size == 2) {
                let valArg = args[1]
                let zeroIdx = emit.CreateIntConstant(pool.GetInt64Ty(), 0, CurrentBlock())
                args[1] = zeroIdx
                args.add(valArg)
            }
            if (instTypeArgs.isEmpty() && args.size >= 3) {
                instTypeArgs.add(args[2].ty)
            }
        }
        let callContext = BodyIntrinsicArgs(kind: intrinsicKind, args: args, instTypeArgs: instTypeArgs)
        let intriVar = CreateIntrinsicMaybeWithException(retTy, callContext, loc: TranslateLocation(expr))

        if (RequireAstTy(expr).IsUnit()) {
            // Codegen will not generate a valid 'unit' value for intrinsic call.
            return emit.CreateUnitConstant(pool.GetUnitTy(), CurrentBlock())
        }
        if (intrinsicKind == IntrinsicKind.BLACK_BOX && retTy != resultTy) {
            return Load(resultTy, intriVar, CurrentBlock())
        }
        return intriVar
    }

    internal func CreateIntrinsicMaybeWithException(resultTy: ChirTypeId, callContext: BodyIntrinsicArgs,
        loc!: DebugLocation = INVALID_LOCATION): IrVal {
        if (let Some(errorBlock) <- CurrentTryCatchBlock()) {
            let successBlock = CreateBlock()
            let term = emit.CreateTryIntrinsic(resultTy, callContext.kind, callContext.args, callContext.types, successBlock, errorBlock,
                CurrentBlock())
            SetExpressionLocation(term, loc)
            currentBlock = successBlock
            return term
        }
        let intrinsic = emit.CreateIntrinsic(resultTy, callContext.kind, callContext.args, callContext.types, CurrentBlock())
        SetExpressionLocation(intrinsic, loc)
        return intrinsic
    }

    internal func TranslateExprArg(expr: AstExpr): IrVal {
        if (let Some(value) <- Translator.TranslateASTNode(expr, this)) {
            return value
        }
        if (RequireAstTy(expr).IsUnit()) {
            return emit.CreateUnitConstant(pool.GetUnitTy(), CurrentBlock())
        }
        return emit.CreateNullConstant(pool.GetNothingTy(), CurrentBlock())
    }

    internal func TranslateExprArg(node: AstNode, targetTy: ChirTypeId, deref!: Bool = true): IrVal {
        var value = Translator.TranslateASTNode(node, this)
        if (IsUnit(pool, targetTy)) {
            return emit.CreateUnitConstant(pool.GetUnitTy(), CurrentBlock())
        }
        if (RequireAstTy(node).IsNothing() || IsNothing(pool, targetTy)) {
            return emit.CreateNullConstant(pool.GetNothingTy(), CurrentBlock())
        }
        if (value.isNone()) {
            if (RequireAstTy(node).IsUnit() && !IsUnit(pool, targetTy)) {
                value = Some(emit.CreateUnitConstant(pool.GetUnitTy(), CurrentBlock()))
            } else {
                return emit.CreateNullConstant(pool.GetNothingTy(), CurrentBlock())
            }
        }
        var result = value.getOrThrow()
        if (IsNothing(pool, result.ty)) {
            return result
        }
        if (deref) {
            result = GetDerefedValue(result, TranslateLocation(node))
        }
        return TypeCastOrBoxIfNeeded(result, targetTy, TranslateLocation(node))
    }

    private func TranslateTrivialArgWithNoSugar(arg: AstFuncArg, expectedTy: Option<ChirTypeId>): IrVal {
        let argExpr = TranslatorAST.RequireFuncArgExpr(arg, "call argument")
        var value = if (arg.withInout) {
            let argVal = GenerateLeftValue(TranslateExprAsLeftValue(argExpr), TranslateType(arg))
            let inoutArgs = ArrayList<IrVal>()
            inoutArgs.add(argVal)
            emit.CreateIntrinsic(TranslateType(arg), IntrinsicKind.INOUT_PARAM, inoutArgs.toArray(), [], CurrentBlock())
        } else {
            TranslateExprArg(argExpr)
        }
        if (let Some(targetTy) <- expectedTy) {
            value = TypeCastOrBoxIfNeeded(value, targetTy, INVALID_LOCATION)
        }
        return value
    }

    private func GenerateLeftValue(info: ArenaLeftValueInfo, expectedTy: ChirTypeId): IrVal {
        let base = info.base.getOrThrow()
        if (info.path.isEmpty()) {
            return base
        }
        let baseTy = base.ty
        if (IsRef(pool, baseTy)) {
            return emit.CreateGetElementByName(pool.GetRefTy(expectedTy), base,
                info.path.toArray(), CurrentBlock())
        }
        return emit.CreateFieldByName(expectedTy, base, info.path.toArray(), CurrentBlock())
    }

    private func BlackBoxModifyArgTypeToRef(args: ArrayList<IrVal>): Unit {
        for (i in 0..args.size) {
            let arg = args[i]
            let expr = emit.DefExpr(arg)
            if (IsRef(pool, arg.ty) || expr == ARENA_INVALID_ID) { continue }
            if (ArenaKind(emit.body, expr) == ExprKind.LOAD) {
                let address = emit.body.Operand(expr, 0)
                args[i] = IrVal(address, emit.body.ReadValue(address).typeId)
                RemoveDeadLoadForBlackBox(arg)
            } else {
                let address = CreateAllocateMaybeWithException(pool.GetRefTy(arg.ty), arg.ty)
                emit.CreateStore(arg, address, CurrentBlock())
                args[i] = address
            }
        }
    }

    private func RemoveDeadLoadForBlackBox(load: IrVal): Unit {
        let users = Users(load)
        if (users.any({ user => ArenaKind(emit.body, user) != ExprKind.DEBUGEXPR })) { return }
        for (user in users) { emit.RemoveExpr(user) }
        emit.RemoveExpr(emit.DefExpr(load))
    }

    internal static func DefaultValueFuncDecl(calleeDecl: AstFuncDecl, idx: Int64): AstFuncDecl {
        if (let Some(body) <- calleeDecl.funcBody) {
            if (!body.paramLists.isEmpty() && idx < body.paramLists[0].params.size) {
                if (let Some(desugarDecl) <- body.paramLists[0].params[idx].desugarDecl) {
                    return desugarDecl
                }
            }
        }
        throw IllegalStateException("faithful AST2CHIR default argument has no desugared function")
    }

    private func GetMemberFuncParamAndRetInstTypes(expr: AstCallExpr): (ArrayList<ChirTypeId>, ChirTypeId) {
        let baseTy = RequireAstTy(TranslatorAST.RequireExpr(expr.baseFunc, "call base"))
        let funcType = if (let Some(genericTy) <- (baseTy as AstGenericsTy)) {
            CJC_ASSERT(genericTy.upperBounds.size == 1)
            TranslatorAST.RequireFuncType(pool, TranslateType(genericTy.upperBounds[0]))
        } else {
            TranslatorAST.RequireFuncType(pool, TranslateType(baseTy))
        }
        let resolvedFunction = expr.resolvedFunction.getOrThrow()
        let paramInstTys = ArrayList<ChirTypeId>(ParamTypesOf(pool, funcType))
        let retInstTy = if (ConstructorReturnsReceiver(resolvedFunction)) {
            pool.GetRefTy(StripAllRefs(pool, TranslateType(expr)))
        } else if (resolvedFunction.TestAttr(AstAttribute.CONSTRUCTOR) || resolvedFunction.IsFinalizer()) {
            pool.GetUnitTy()
        } else {
            ReturnTypeOf(pool, funcType)
        }
        return (paramInstTys, retInstTy)
    }

    private func GetMemberFuncCallerInstType(expr: AstCallExpr, needExactTy!: Bool = true): Option<ChirTypeId> {
        var callerType: Option<ChirTypeId> = None
        if (let Some(base) <- expr.baseFunc) {
            // Package-qualified constructors have a package reference as their syntactic base.
            // That reference intentionally has InvalidTy; the constructed type is the receiver.
            if (TranslatorAST.IsCallingConstructor(expr)) {
                callerType = Some(TranslateType(expr))
            } else if (let Some(memAccess) <- (base as AstMemberAccess)) {
                if (!TranslatorAST.IsPackageMemberAccess(memAccess)) {
                    let baseExpr = TranslatorAST.RequireExpr(memAccess.baseExpr, "member function caller base")
                    callerType = Some(TranslateType(baseExpr))
                }
            } else if (let Some(resolvedFunction) <- expr.resolvedFunction) {
                if (let Some(outerDecl) <- resolvedFunction.outerDecl) {
                    if (outerDecl.IsNominalDecl()) {
                        let outerDef = types.ReadFunction(CurrentFunction()).owner
                        if (outerDef != ARENA_INVALID_ID) {
                            callerType = ConcreteOwnerType() ?? DeclReceiverType(types.ReadDefinition(outerDef))
                            if (let Some(curCallerType) <- callerType) {
                                if (IsClassOrArray(pool, curCallerType)) {
                                    callerType = Some(pool.GetRefTy(curCallerType))
                                }
                            }
                        } else if (TranslatorAST.IsStaticInit(resolvedFunction)) {
                            callerType = None
                        } else {
                            callerType = Some(TranslateType(outerDecl))
                        }
                    }
                }
            }
        } else if (TranslatorAST.IsCallingConstructor(expr)) {
            callerType = Some(TranslateType(expr))
        }

        if (needExactTy) {
            if (let Some(curCallerType) <- callerType) {
                if (let Some(resolvedFunction) <- expr.resolvedFunction) {
                    var (paramInstTys, retInstTy) = GetMemberFuncParamAndRetInstTypes(expr)
                    if (!resolvedFunction.TestAttr(AstAttribute.STATIC)) {
                        // The declared signature carries the receiver mode, so the call must match it.
                        paramInstTys.add(pool.WithModal(curCallerType,
                            UInt8(ASTModal2CHIRModal(GetReceiverMode(resolvedFunction)).HashIndex())), at: 0)
                    }
                    let instFuncType = pool.GetFuncTy(paramInstTys.toArray(), retInstTy)
                    let funcInstTypeArgs = ArrayList<ChirTypeId>()
                    if (let Some(base) <- expr.baseFunc) {
                        if (let Some(nameRef) <- (base as AstNameReferenceExpr)) {
                            if (!resolvedFunction.TestAttr(AstAttribute.CONSTRUCTOR)) {
                                for (instTy in nameRef.instTys) {
                                    funcInstTypeArgs.add(TranslateType(instTy))
                                }
                            }
                        }
                    }
                    let root = if (IsRef(pool, curCallerType)) {
                        StripRef(pool, curCallerType)
                    } else {
                        curCallerType
                    }
                    var exactCallerType = GetExactParentType(root, resolvedFunction, instFuncType,
                        funcInstTypeArgs, false) ??
                        throw IllegalStateException("faithful AST2CHIR member caller has no exact parent type")
                    if (IsClass(pool, exactCallerType)) {
                        exactCallerType = pool.GetRefTy(exactCallerType)
                    }
                    callerType = Some(exactCallerType)
                }
            }
        }

        if (let Some(resolvedFunction) <- expr.resolvedFunction) {
            if (TranslatorAST.IsStructMutFunction(resolvedFunction)) {
                if (let Some(curCallerType) <- callerType) {
                    callerType = Some(pool.GetRefTy(curCallerType))
                }
            }
        }
        return callerType
    }

    // 1 = constructor receiver is the call result, 2 = member (static or instance) caller type from base/outerDecl.
    // Package-qualified constructors have a package ref base with InvalidTy, so constructors must be classified first.
    // Static member functions still require their enclosing type as thisType for default-arg / generic codegen.
    internal static func DefaultArgCallerKind(expr: AstCallExpr): Int64 {
        if (TranslatorAST.IsCallingConstructor(expr)) { return 1 }
        return 2
    }

    private func TranslateOneCallArg(expr: AstCallExpr, calleeDecl: AstFuncDecl, arg: AstFuncArg, idx: Int64,
        expectedTy: Option<ChirTypeId>, previousDefaultArgs: ArrayList<IrVal>): IrVal {
        if (arg.TestAttr(AstAttribute.HAS_INITIAL)) {
            let helper = DefaultValueFuncDecl(calleeDecl, idx)
            let host = ConcreteItem(expr.baseFunc.flatMap({ base => base as AstNameReferenceExpr }), calleeDecl, expr.GetTy())
            let specialized = host.flatMap({ item => mono.getOrThrow().DefaultHelper(item, helper, shell) })
                .map({ item => MonoValue(item) })
            let defaultFunc = specialized ?? GetSymbolTable(helper)
            let retTy = TranslateType(arg)
            let instArgs = if (specialized.isSome() || calleeDecl.TestAttr(AstAttribute.CONSTRUCTOR)) {
                ArrayList<ChirTypeId>()
            } else {
                TranslateFuncInstArgs(expr, calleeDecl)
            }
            var value = CreateApplyMaybeWithException(retTy, defaultFunc,
                Call(args: previousDefaultArgs.clone(), instTypeArgs: instArgs,
                    thisType: GetMemberFuncCallerInstType(expr)), loc: TranslateLocation(expr))
            if (let Some(targetTy) <- expectedTy) {
                value = CoerceValueForExpectedType(value, targetTy)
            }
            return value
        }
        return TranslateTrivialArgWithNoSugar(arg, expectedTy)
    }

    internal func TranslateSetterValue(expr: AstCallExpr, expectedParamTys: ArrayList<ChirTypeId>): Option<IrVal> {
        if (!IsOrdinaryAssignmentCall(expr)) { return None }
        let args = ActiveCallArgs(expr)
        let idx = args.size - 1
        return TranslateTrivialArgWithNoSugar(args[idx].getOrThrow(), expectedParamTys.get(idx))
    }

    internal func AppendTranslatedCallArgs(expr: AstCallExpr, calleeDecl: AstFuncDecl, out: ArrayList<IrVal>,
        expectedParamTys: ArrayList<ChirTypeId>, previousDefaultArgs: ArrayList<IrVal>,
        assignedValue!: Option<IrVal> = None): Unit {
        let args = ActiveCallArgs(expr)
        var idx: Int64 = 0
        for (arg in args) {
            let funcArg = arg.getOrThrow()
            let value = if (idx == args.size - 1 && (let Some(rhs) <- assignedValue)) {
                rhs
            } else if (idx < expectedParamTys.size) {
                TranslateOneCallArg(expr, calleeDecl, funcArg, idx, Some(expectedParamTys[idx]), previousDefaultArgs)
            } else {
                TranslateOneCallArg(expr, calleeDecl, funcArg, idx, None, previousDefaultArgs)
            }
            out.add(value)
            previousDefaultArgs.add(value)
            idx++
        }
    }

    // C++ CHIR Translator::TranslateCFuncConstructorCall (TranslateCallExpr.cpp:756): a builtin
    // `CFunc<T>(p)` constructor reinterprets its single argument as the CFunc type. The base is the
    // CFUNC builtin decl (no resolvedFunction / not a FuncDecl), so it must be handled before the
    // function-value-call path, which would otherwise try to look the `CFunc` base up in the symbol
    // table. Translate the single argument, deref it and cast it to the call's CFunc result type --
    // exactly C++ TranslateExprArg(arg, TranslateType(ce.GetTy()), /*deref=*/true).
    private func TranslateCFuncConstructorCall(expr: AstCallExpr): Option<IrVal> {
        if (!IsValidCFuncConstructorCall(expr)) {
            return None
        }
        let arg = TranslatorAST.RequireFuncArgExpr(expr.args[0], "CFunc constructor argument")
        let targetTy = TranslateType(expr)
        let value = TranslateExprArg(arg, targetTy, deref: true)
        return Some(value)
    }

    // C++ CHIR Translator::TranslateCStringCtorCall (TranslateCallExpr.cpp:606): a builtin
    // `CString(p)` constructor lowers to a CSTRING_INIT intrinsic over its single argument. Its base
    // is the CSTRING builtin decl (no resolvedFunction / not a FuncDecl), so like the CFunc
    // constructor it must be handled before the function-value-call path.
    private func TranslateCStringCtorCall(expr: AstCallExpr): Option<IrVal> {
        if (let Some(base) <- expr.baseFunc) {
            if (let Some(target) <- base.GetTarget()) {
                if (let Some(builtinDecl) <- (target as BuiltInDecl)) {
                    if (builtinDecl.IsType(BuiltInType.CSTRING)) {
                        let ty = TranslateType(expr)
                        let arg = TranslatorAST.RequireFuncArgExpr(expr.args[0], "CString constructor argument")
                        let args = ArrayList<IrVal>()
                        args.add(TranslateExprArg(arg))
                        return Some(emit.CreateIntrinsic(ty, IntrinsicKind.CSTRING_INIT, args.toArray(), [], CurrentBlock()))
                    }
                }
            }
        }
        return None
    }

    private func TranslateFuncTypeValueCall(expr: AstCallExpr): Option<IrVal> {
        if (expr.resolvedFunction.isSome()) {
            return None
        }
        let base = TranslatorAST.RequireExpr(expr.baseFunc, "function-value call base")
        let callee = TranslateExprArg(base)
        let funcType = TranslatorAST.RequireFuncType(pool, callee.ty)
        let paramInstTys = ArrayList<ChirTypeId>(ParamTypesOf(pool, funcType))
        let argValues = ArrayList<IrVal>()
        var idx: Int64 = 0
        for (arg in ActiveCallArgs(expr)) {
            let funcArg = arg.getOrThrow()
            if (funcArg.expr.isSome()) {
                let expectedTy: Option<ChirTypeId> = if (idx < paramInstTys.size) { Some(paramInstTys[idx]) } else { None }
                argValues.add(TranslateTrivialArgWithNoSugar(funcArg, expectedTy))
            }
            idx++
        }
        return Some(CreateAndAppendApplyCallFromCallExpr(ReturnTypeOf(pool, funcType), callee,
            Call(args: argValues), expr))
    }

    internal func CreateInvokeMaybeWithException(resultTy: ChirTypeId, callContext: ArenaInvokeContext,
        loc!: DebugLocation = INVALID_LOCATION): IrVal {
        if (let Some(errorBlock) <- CurrentTryCatchBlock()) {
            let successBlock = CreateBlock()
            let term = emit.CreateTryInvoke(resultTy, callContext, successBlock, errorBlock, CurrentBlock())
            SetExpressionLocation(term, loc)
            currentBlock = successBlock
            return term
        }
        let invoke = emit.CreateInvoke(resultTy, callContext, CurrentBlock())
        SetExpressionLocation(invoke, loc)
        return invoke
    }

    internal func CreateInvokeStaticMaybeWithException(resultTy: ChirTypeId, callContext: ArenaInvokeContext,
        loc!: DebugLocation = INVALID_LOCATION): IrVal {
        if (let Some(errorBlock) <- CurrentTryCatchBlock()) {
            let successBlock = CreateBlock()
            let term = emit.CreateTryInvokeStatic(resultTy, callContext, successBlock, errorBlock,
                CurrentBlock())
            SetExpressionLocation(term, loc)
            currentBlock = successBlock
            return term
        }
        let invoke = emit.CreateInvokeStatic(resultTy, callContext, CurrentBlock())
        SetExpressionLocation(invoke, loc)
        return invoke
    }

    private func TranslateStructOrClassCtorCall(expr: AstCallExpr, calleeDecl: AstFuncDecl): Option<IrVal> {
        let loc = TranslateLocation(expr)
        let thisTy = StripAllRefs(pool, TranslateType(expr))
        let thisRefTy = pool.GetRefTy(thisTy)
        let userArgs = ArrayList<IrVal>()
        let expectedParamTys = FuncParamTypes(expr, calleeDecl, thisType: Some(thisRefTy))
        AppendTranslatedCallArgs(expr, calleeDecl, userArgs, expectedParamTys, ArrayList<IrVal>())
        let thisObj = if (TranslatorAST.IsSuperOrThisCall(expr)) {
            CastValueIfNeeded(GetCurrentConstructorThisObject(), thisRefTy)
        } else {
            let allocated = CreateAllocateMaybeWithException(thisRefTy, thisTy, loc: loc)
            SetWarning(allocated, loc)
            allocated
        }
        let args = ArrayList<IrVal>()
        args.add(thisObj)
        for (arg in userArgs) {
            args.add(arg)
        }
        let callee = Specialization(expr, calleeDecl) ?? GetSymbolTable(calleeDecl)
        let returnsReceiver = ConstructorReturnsReceiver(calleeDecl)
        let resultType = if (returnsReceiver) { thisRefTy } else { pool.GetUnitTy() }
        let result = CreateAndAppendApplyCallFromCallExpr(resultType, callee,
            Call(args: args, thisType: thisRefTy), expr)
        let updatedReceiver = if (returnsReceiver) { result } else { thisObj }
        if (returnsReceiver && TranslatorAST.IsSuperOrThisCall(expr)) {
            StoreConstructorReceiver(updatedReceiver)
        }
        if (let Some(outerDecl) <- calleeDecl.outerDecl) {
            if (outerDecl.astKind == ASTKind.STRUCT_DECL) {
                if (TranslatorAST.IsSuperOrThisCall(expr)) {
                    return None
                }
                let load = Load(thisTy, thisObj, CurrentBlock())
                SetExpressionLocation(load, loc)
                if (TranslatorAST.IsSuperOrThisCall(expr)) {
                    SetSkipCheck(load, SkipKind.SKIP_DCE_WARNING)
                }
                return Some(load)
            }
        }
        return Some(updatedReceiver)
    }

    internal func GetCurrentConstructorThisObject(): IrVal {
        return GetCurrentThisObject()
    }

    internal func StoreConstructorReceiver(value: IrVal): Unit {
        let fn = CurrentFunction()
        CJC_ASSERT(ReturnsReceiver(types, types.ReadFunction(fn)))
        let receiver = CastValueIfNeeded(value, ReturnTypeOf(pool, types.ReadFunction(fn).signature))
        emit.CreateStore(receiver, GroupReturn(emit.body.RootGroup()).getOrThrow(), CurrentBlock())
    }
}
