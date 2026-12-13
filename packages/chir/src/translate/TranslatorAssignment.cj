package cjcj::chir.translate

import cjcj::chir.*
import std.collection.*
import cjcj::utils.OverflowStrategyIndex
import cjcj::utils.{CJC_ABORT, CJC_ASSERT}
import cjcj::ast.ASTKind
import cjcj::ast.AssignExpr as AstAssignExpr
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.Block as AstBlock
import cjcj::ast.CallExpr as AstCallExpr
import cjcj::ast.Decl as AstDecl
import cjcj::ast.EnumTy as AstEnumTy
import cjcj::ast.Expr as AstExpr
import cjcj::ast.FuncDecl as AstFuncDecl
import cjcj::ast.MemberAccess as AstMemberAccess
import cjcj::ast.NameReferenceExpr as AstNameReferenceExpr
import cjcj::ast.ParenExpr as AstParenExpr
import cjcj::ast.PropDecl as AstPropDecl
import cjcj::ast.RefExpr as AstRefExpr
import cjcj::ast.SubscriptExpr as AstSubscriptExpr
import cjcj::ast.TokenKind as AstTokenKind
import cjcj::ast.Ty as AstTy
import cjcj::ast.VarDecl as AstVarDecl

extend Translator {
    public func Visit(expr: AstAssignExpr): Option<IrVal> {
        let leftExpr = TranslatorAST.RequireExpr(expr.leftValue, "assign left value")
        let rightExpr = TranslatorAST.RequireExpr(expr.rightExpr, "assign right expression")
        if (leftExpr.astKind == ASTKind.WILDCARD_EXPR) {
            let _ = Translator.TranslateASTNode(rightExpr, this)
            return None
        }
        if (TranslatePropertySetterAssign(expr, leftExpr, rightExpr)) {
            return None
        }
        if (let Some(subscriptExpr) <- (leftExpr as AstSubscriptExpr)) {
            if (!subscriptExpr.isTupleAccess) {
                if (subscriptExpr.IsVArrayAccess()) {
                    TranslateVArrayAssign(expr, subscriptExpr, rightExpr)
                    return None
                }
                if (TranslateSubscriptSetterAssign(expr, subscriptExpr, rightExpr)) {
                    return None
                }
            }
        }
        if (TranslatorAST.IsCompoundAssignOp(expr.op)) {
            return TranslateCompoundAssign(expr, leftExpr, rightExpr)
        }
        return TranslateTrivialAssign(expr, leftExpr, rightExpr)
    }

    private func TranslateTrivialAssign(expr: AstAssignExpr, leftExpr: AstExpr, rightExpr: AstExpr): Option<IrVal> {
        let loc = TranslateLocation(expr)
        var rhs: IrVal
        var path = ArrayList<String>()
        var lhs: Option<IrVal> = None
        if (leftExpr.mapExpr.isSome()) {
            let info = TranslateExprAsLeftValue(leftExpr)
            lhs = info.base
            path = info.path
            if (!path.isEmpty()) {
                let base = info.base.getOrThrow()
                let memberRefExpr = emit.CreateGetElementByName(
                    builder.context.GetRefTy(TranslateType(leftExpr)), base, path.toArray(), CurrentBlock())

                let memberRef = memberRefExpr
                exprValueTable[leftExpr.objectId] = memberRef
            }
            rhs = TranslateExprArg(rightExpr)
        } else {
            rhs = TranslateExprArg(rightExpr)
            let info = TranslateExprAsLeftValue(leftExpr)
            lhs = info.base
            path = info.path
        }
        if (lhs.isNone()) {
            return None
        }
        let lhsValue = lhs.getOrThrow()
        if (!path.isEmpty()) {
            CreateAndAppendWrappedStoreElementByName(loc, rhs, lhsValue, path)
        } else {
            CreateAndAppendWrappedStore(rhs, lhsValue, loc)
        }
        return None
    }

    private func TranslateCompoundAssign(expr: AstAssignExpr, leftExpr: AstExpr, rightExpr: AstExpr): Option<IrVal> {
        let loc = TranslateLocation(expr)
        let leftValueInfo = TranslateExprAsLeftValue(leftExpr)
        let lhsValue = LoadLeftValue(leftValueInfo, TranslateType(leftExpr)) ??
            throw IllegalStateException("faithful AST2CHIR compound lhs produced no value")
        var compoundValue: IrVal
        if (expr.op == AstTokenKind.AND_ASSIGN) {
            compoundValue = TransShortCircuitAnd(lhsValue, rightExpr, loc, false) ??
                throw IllegalStateException("faithful AST2CHIR compound &&= produced no value")
        } else if (expr.op == AstTokenKind.OR_ASSIGN) {
            compoundValue = TransShortCircuitOr(lhsValue, rightExpr, loc, false) ??
                throw IllegalStateException("faithful AST2CHIR compound ||= produced no value")
        } else {
            let rhsValue = Translator.TranslateASTNode(rightExpr, this) ??
                throw IllegalStateException("faithful AST2CHIR compound rhs produced no value")
            let resultTy = lhsValue.ty
            let mayHaveException = TranslatorAST.OperatorMayThrow(expr.op, EffectiveOverflow(expr), resultTy)
            if (let Some(errorBlock) <- CurrentTryCatchBlock() && mayHaveException) {
                let successBlock = CreateBlock()
                let opResult = emit.CreateTryBinaryExpression(resultTy, TranslatorAST.ToCHIRCompoundAssignOp(expr.op),
                    lhsValue, rhsValue, successBlock, errorBlock, CurrentBlock())

                emit.body.SetExprPayload(emit.DefExpr(opResult), [UInt64(OverflowStrategyIndex(EffectiveOverflow(expr)))])
                SetExpressionLocation(opResult, loc)
                compoundValue = opResult
                currentBlock = successBlock
            } else {
                let opResult = emit.CreateBinaryExpression(TranslatorAST.ToCHIRCompoundAssignOp(expr.op), resultTy, lhsValue,
                    rhsValue, CurrentBlock(), overflowStrategy: EffectiveOverflow(expr))
                SetExpressionLocation(opResult, loc)
                compoundValue = opResult
            }
        }
        StoreToLeftValue(leftValueInfo, compoundValue)
        return None
    }

    private func TranslatePropertySetterAssign(assign: AstAssignExpr, leftExpr: AstExpr, rightExpr: AstExpr): Bool {
        if (TranslatorAST.IsCompoundAssignOp(assign.op)) {
            return false
        }
        let target = leftExpr.GetTarget() ?? return false
        let propDecl = (target as AstPropDecl) ?? return false
        if (!propDecl.isVar || propDecl.setters.isEmpty()) {
            return false
        }
        let setter = propDecl.setters[0]
        let callee = Specialization(leftExpr as AstNameReferenceExpr, setter, None) ?? GetSymbolTable(setter)
        let args = ArrayList<IrVal>()
        var thisTy: Option<Type> = None
        if (let Some(memberAccess) <- (leftExpr as AstMemberAccess)) {
            let baseExpr = TranslatorAST.RequireExpr(memberAccess.baseExpr, "property setter base")
            let baseInfo = TranslateExprAsLeftValue(baseExpr)
            let baseTy = TranslateType(baseExpr)
            let thisObj = TranslatePropertySetterThisObject(setter, callee, baseInfo, baseTy)
            thisTy = thisObj.ty
            args.add(thisObj)
        }
        var rhsValue = Translator.TranslateASTNode(rightExpr, this) ??
            throw IllegalStateException("faithful AST2CHIR property setter rhs produced no value")
        let expectedParamTys = FuncDeclParamTypes(setter)
        if (!expectedParamTys.isEmpty() && !expectedParamTys[0].IsGeneric()) {
            rhsValue = CoerceValueForExpectedType(rhsValue, expectedParamTys[0])
        }
        args.add(rhsValue)
        let _ = CreateApplyMaybeWithException(builder.context.GetUnitTy(), callee,
            Call(args: args, thisType: thisTy))
        return true
    }

    private func TranslatePropertySetterThisObject(funcDecl: AstFuncDecl, callee: IrVal,
        baseInfo: ArenaLeftValueInfo, baseTy: Type): IrVal {
        return TranslateSubscriptSetterThisObject(funcDecl, callee, baseInfo, baseTy)
    }

    private func TranslateSubscriptSetterAssign(assign: AstAssignExpr, subscriptExpr: AstSubscriptExpr,
        rightExpr: AstExpr): Bool {
        if (TranslatorAST.IsCompoundAssignOp(assign.op)) {
            return false
        }
        if (let Some(setter) <- TranslatorAST.FindSubscriptSetter(subscriptExpr, rightExpr)) {
            let baseExpr = TranslatorAST.RequireExpr(subscriptExpr.baseExpr, "subscript setter base")
            let baseInfo = TranslateExprAsLeftValue(baseExpr)
            let baseTy = TranslateType(baseExpr)
            let callee = GetSymbolTable(setter)
            let thisObj = TranslateSubscriptSetterThisObject(setter, callee, baseInfo, baseTy)
            let thisTy = thisObj.ty
            let indexExprs = TranslatorAST.GetSubscriptIndexExprs(subscriptExpr)
            let args = ArrayList<IrVal>()
            args.add(thisObj)
            let expectedParamTys = FuncDeclParamTypes(setter)
            var idx: Int64 = 0
            for (indexExpr in indexExprs) {
                var indexValue = Translator.TranslateASTNode(indexExpr, this) ??
                    throw IllegalStateException("faithful AST2CHIR subscript setter index produced no value")
                if (idx < expectedParamTys.size && !expectedParamTys[idx].IsGeneric()) {
                    indexValue = CoerceValueForExpectedType(indexValue, expectedParamTys[idx])
                }
                args.add(indexValue)
                idx++
            }
            var rhsValue = Translator.TranslateASTNode(rightExpr, this) ??
                throw IllegalStateException("faithful AST2CHIR subscript setter rhs produced no value")
            if (idx < expectedParamTys.size && !expectedParamTys[idx].IsGeneric()) {
                rhsValue = CoerceValueForExpectedType(rhsValue, expectedParamTys[idx])
            }
            args.add(rhsValue)
            let _ = CreateApplyMaybeWithException(builder.context.GetUnitTy(), callee,
                Call(args: args, thisType: thisTy))
            return true
        }
        return false
    }

    private func TranslateSubscriptSetterThisObject(funcDecl: AstFuncDecl, callee: IrVal,
        baseInfo: ArenaLeftValueInfo, baseTy: Type): IrVal {
        let address = AddressOfLeftValue(baseInfo, baseTy)
        if (let Some(expectedTy) <- ExpectedThisParamType(funcDecl, callee, address.ty)) {
            if (expectedTy.IsClassRef()) {
                let loaded = LoadLeftValue(baseInfo, baseTy) ??
                    throw IllegalStateException("faithful AST2CHIR setter class receiver produced no value")
                return CoerceValueForExpectedType(loaded, expectedTy)
            }
            return CoerceValueForExpectedType(address, expectedTy)
        }
        if (let Some(funcTy) <- (callee.ty as FuncType)) {
            if (funcTy.GetNumOfParams() > 0 && !funcTy.GetParamType(0).IsRef()) {
                return LoadLeftValue(baseInfo, baseTy) ??
                    throw IllegalStateException("faithful AST2CHIR subscript setter base produced no value")
            }
        }
        return address
    }

    private func ExpectedThisParamType(funcDecl: AstFuncDecl, callee: IrVal, receiverTy: Type): Option<Type> {
        let calleeTy = callee.ty
        let funcTy = (calleeTy as FuncType) ?? return None
        if (funcTy.GetNumOfParams() == 0) {
            return None
        }
        let genericParams = TranslateFuncGenericParams(funcDecl)
        let replacements = ArrayList<Type>()
        AddMemberOwnerGenericReplacements(funcDecl, Some(receiverTy), genericParams, replacements)
        return Some(SubstituteGenericType(funcTy.GetParamType(0), genericParams, replacements))
    }

    private func FuncDeclParamTypes(funcDecl: AstFuncDecl): ArrayList<Type> {
        let out = ArrayList<Type>()
        if (let Some(funcTy) <- TranslatorAST.FuncDeclAstFuncTy(funcDecl)) {
            for (paramTy in funcTy.paramTys) {
                out.add(TranslateType(paramTy))
            }
        }
        return out
    }

    private func TranslateVArrayAssign(assign: AstAssignExpr, subscriptExpr: AstSubscriptExpr, rightExpr: AstExpr): Unit {
        let loc = TranslateLocation(assign)
        if (subscriptExpr.indexExprs.size != 1) {
            throw IllegalArgumentException("faithful AST2CHIR VArray assignment expects exactly one index")
        }
        let elementTy = TranslateType(subscriptExpr)
        let baseExpr = TranslatorAST.RequireExpr(subscriptExpr.baseExpr, "VArray assign base")
        let baseTy = TranslateType(baseExpr)
        if (!TranslatorAST.IsCompoundAssignOp(assign.op)) {
            let rhs = GetDerefedValue(TranslateExprArg(rightExpr))
            let baseLeftValueInfo = TranslateExprAsLeftValue(baseExpr)
            let lhsBase = AddressOfLeftValue(baseLeftValueInfo, baseTy)
            let index = TranslateExprArg(subscriptExpr.indexExprs[0])
            CreateAndAppendVArraySet(lhsBase, rhs, index, elementTy, loc)
            return
        }

        let baseLeftValueInfo = TranslateExprAsLeftValue(baseExpr)
        let lhsBase = AddressOfLeftValue(baseLeftValueInfo, baseTy)
        let loadedBase = Load(RequireRefBaseType(lhsBase), lhsBase, CurrentBlock())
        let indexValue = Translator.TranslateASTNode(subscriptExpr.indexExprs[0], this) ??
            throw IllegalStateException("faithful AST2CHIR VArray assignment index produced no value")
        let index = GetDerefedValue(indexValue)
        let args = ArrayList<IrVal>()
        args.add(loadedBase)
        args.add(index)
        let callContext = BodyIntrinsicArgs(kind: IntrinsicKind.VARRAY_GET, args: args)
        let lhsValue = CreateIntrinsicMaybeWithException(elementTy, callContext, loc: loc)
        var compoundValue: IrVal
        if (assign.op == AstTokenKind.AND_ASSIGN) {
            compoundValue = TransShortCircuitAnd(lhsValue, rightExpr, loc, false) ??
                throw IllegalStateException("faithful AST2CHIR VArray &&= produced no value")
        } else if (assign.op == AstTokenKind.OR_ASSIGN) {
            compoundValue = TransShortCircuitOr(lhsValue, rightExpr, loc, false) ??
                throw IllegalStateException("faithful AST2CHIR VArray ||= produced no value")
        } else {
            let rhsValue = Translator.TranslateASTNode(rightExpr, this) ??
                throw IllegalStateException("faithful AST2CHIR VArray compound rhs produced no value")
            let resultTy = lhsValue.ty
            let mayHaveException = TranslatorAST.OperatorMayThrow(assign.op, EffectiveOverflow(assign), resultTy)
            if (let Some(errorBlock) <- CurrentTryCatchBlock() && mayHaveException) {
                let successBlock = CreateBlock()
                let opResult = emit.CreateTryBinaryExpression(resultTy, TranslatorAST.ToCHIRCompoundAssignOp(assign.op),
                    lhsValue, rhsValue, successBlock, errorBlock, CurrentBlock())

                emit.body.SetExprPayload(emit.DefExpr(opResult), [UInt64(OverflowStrategyIndex(EffectiveOverflow(assign)))])
                SetExpressionLocation(opResult, loc)
                compoundValue = opResult
                currentBlock = successBlock
            } else {
                let opResult = emit.CreateBinaryExpression(TranslatorAST.ToCHIRCompoundAssignOp(assign.op), resultTy, lhsValue,
                    rhsValue, CurrentBlock(), overflowStrategy: EffectiveOverflow(assign))
                SetExpressionLocation(opResult, loc)
                compoundValue = opResult
            }
        }
        CreateAndAppendVArraySet(lhsBase, compoundValue, index, elementTy, loc)
    }

    // C++: TranslateAssignExpr.cpp:102-113 Translator::CreateAndAppendVArraySet.
    private func CreateAndAppendVArraySet(lhs: IrVal, rhs: IrVal, index: IrVal, elementTy: Type,
        loc: DebugLocation): Unit {
        let args = ArrayList<IrVal>()
        args.add(lhs)
        args.add(CastValueIfNeeded(rhs, elementTy))
        args.add(index)
        let callContext = BodyIntrinsicArgs(kind: IntrinsicKind.VARRAY_SET, args: args)
        let _ = CreateIntrinsicMaybeWithException(builder.context.GetUnitTy(), callContext, loc: loc)
    }

    internal func TranslateExprAsLeftValue(expr: AstExpr): ArenaLeftValueInfo {
        var base = expr
        let backBlock = currentBlock
        let nodePtr = DesugaredNode(expr)
        if (let Some(mapExpr) <- TranslatorAST.GetMapExpr(nodePtr)) {
            base = mapExpr
        }
        if (let Some(res) <- TryGetExprValue(base)) {
            return ArenaLeftValueInfo(res, ArrayList<String>())
        }

        if (nodePtr != expr) {
            var res = ArenaLeftValueInfo(None, ArrayList<String>())
            if (let Some(desugaredExpr) <- (nodePtr as AstExpr)) {
                res = TranslateExprAsLeftValue(desugaredExpr)
            } else {
                let value = Translator.TranslateASTNode(nodePtr, this) ??
                    throw IllegalStateException("faithful AST2CHIR left value produced no value")
                res = ArenaLeftValueInfo(value, ArrayList<String>())
            }
            if (let Some(subBlock) <- (nodePtr as AstBlock)) {
                if (nodePtr != expr || nodePtr.TestAttr(AstAttribute.UNSAFE)) {
                    emit.CreateGoTo(GetBlockByAST(subBlock), backBlock.getOrThrow())
                }
            }
            return res
        }

        if (let Some(refExpr) <- (nodePtr as AstRefExpr)) {
            return TranslateRefExprAsLeftValue(refExpr)
        }
        if (let Some(member) <- (nodePtr as AstMemberAccess)) {
            return TranslateMemberAccessAsLeftValue(member)
        }
        if (let Some(parenExpr) <- (nodePtr as AstParenExpr)) {
            return TranslateExprAsLeftValue(TranslatorAST.RequireExpr(parenExpr.expr, "parenthesized left value"))
        }
        if (let Some(callExpr) <- (nodePtr as AstCallExpr)) {
            return TranslateCallExprAsLeftValue(callExpr)
        }
        let value = Translator.TranslateASTNode(expr, this)
        return ArenaLeftValueInfo(value, ArrayList<String>())
    }

    private func TranslateCallExprAsLeftValue(expr: AstCallExpr): ArenaLeftValueInfo {
        if (let Some(calleeDecl) <- expr.resolvedFunction) {
            if (TranslatorAST.IsStructOrClassCtorCall(expr, calleeDecl)) {
                return TranslateStructOrClassCtorCallAsLeftValue(expr, calleeDecl)
            }
        }
        let value = Translator.TranslateASTNode(expr, this) ??
            throw IllegalStateException("faithful AST2CHIR call left value produced no value")
        return ArenaLeftValueInfo(value, ArrayList<String>())
    }

    private func TranslateStructOrClassCtorCallAsLeftValue(expr: AstCallExpr,
        calleeDecl: AstFuncDecl): ArenaLeftValueInfo {
        let thisTy = TranslateType(expr).StripAllRefs()
        let thisRefTy = builder.context.GetRefTy(thisTy)
        let userArgs = ArrayList<IrVal>()
        let expectedParamTys = FuncParamTypes(expr, calleeDecl, thisType: Some(thisRefTy))
        AppendTranslatedCallArgs(expr, calleeDecl, userArgs, expectedParamTys, ArrayList<IrVal>())
        let thisObj = if (TranslatorAST.IsSuperOrThisCall(expr)) {
            CastValueIfNeeded(GetCurrentConstructorThisObject(), thisRefTy)
        } else {
            let loc = TranslateLocation(expr)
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
        let resultType = if (returnsReceiver) { thisRefTy } else { builder.context.GetUnitTy() }
        let result = CreateAndAppendApplyCallFromCallExpr(resultType, callee,
            Call(args: args, thisType: thisRefTy), expr)
        let updatedReceiver = if (returnsReceiver) { result } else { thisObj }
        if (returnsReceiver && TranslatorAST.IsSuperOrThisCall(expr)) {
            StoreConstructorReceiver(updatedReceiver)
        }
        return ArenaLeftValueInfo(updatedReceiver, ArrayList<String>())
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/Translator.cpp:142-147.
    internal func GetImplicitThisParam(): IrVal {
        return GetCurrentThisObject()
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateRefExpr.cpp:18-30.
    private func TranslateThisOrSuperRefAsLeftValue(refExpr: AstRefExpr): ArenaLeftValueInfo {
        CJC_ASSERT(refExpr.isThis || refExpr.isSuper)
        var thisParam = GetImplicitThisParam()
        if (refExpr.isSuper) {
            let superType = TranslateType(refExpr)
            thisParam = TypeCastOrBoxIfNeeded(thisParam, superType, TranslateLocation(refExpr))
        }
        return ArenaLeftValueInfo(thisParam, ArrayList<String>())
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateRefExpr.cpp:132-147. A value-typed receiver
    // held by reference (struct init, mut function, setter) is read with a located Load.
    internal func TranslateThisOrSuperRef(refExpr: AstRefExpr): IrVal {
        CJC_ASSERT(refExpr.isThis || refExpr.isSuper)
        let loc = TranslateLocation(refExpr)
        let thisLeftValueInfo = TranslateThisOrSuperRefAsLeftValue(refExpr)
        CJC_ASSERT(thisLeftValueInfo.path.isEmpty())
        let thisLeftValueBase = thisLeftValueInfo.base.getOrThrow()
        let thisLeftValueBaseTy = thisLeftValueBase.ty
        if (thisLeftValueBaseTy.IsValueOrGenericTypeWithRefDims(1)) {
            let baseTy = (thisLeftValueBaseTy as RefType).getOrThrow().GetBaseType()
            let loadThis = Load(baseTy, thisLeftValueBase, CurrentBlock())
            SetExpressionLocation(loadThis, loc)
            return loadThis
        }
        return thisLeftValueBase
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateRefExpr.cpp:32-42.
    private func TranslateStructMemberVarRefAsLeftValue(refExpr: AstRefExpr): ArenaLeftValueInfo {
        let target = refExpr.ref.target.getOrThrow()
        CJC_ASSERT(target.astKind == ASTKind.VAR_DECL)
        CJC_ASSERT(target.outerDecl.getOrThrow().astKind == ASTKind.STRUCT_DECL)
        let name = (target as AstVarDecl).getOrThrow().identifier.Val()
        CJC_ASSERT(!name.isEmpty())
        let path = ArrayList<String>()
        path.add(name)
        return ArenaLeftValueInfo(GetImplicitThisParam(), path)
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateRefExpr.cpp:44-55.
    private func TranslateClassMemberVarRefAsLeftValue(refExpr: AstRefExpr): ArenaLeftValueInfo {
        let target = refExpr.ref.target.getOrThrow()
        CJC_ASSERT(target.astKind == ASTKind.VAR_DECL)
        CJC_ASSERT(target.outerDecl.getOrThrow().astKind == ASTKind.CLASS_DECL)
        let implicitThis = GetImplicitThisParam()
        CJC_ASSERT(implicitThis.ty.IsReferenceTypeWithRefDims(1))
        let name = (target as AstVarDecl).getOrThrow().identifier.Val()
        CJC_ASSERT(!name.isEmpty())
        let path = ArrayList<String>()
        path.add(name)
        return ArenaLeftValueInfo(implicitThis, path)
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateRefExpr.cpp:57-87.
    internal func TranslateEnumMemberVarRef(refExpr: AstRefExpr): ArenaLeftValueInfo {
        let target = refExpr.ref.target.getOrThrow()
        CJC_ASSERT(target.astKind == ASTKind.VAR_DECL)
        CJC_ASSERT(target.outerDecl.getOrThrow().astKind == ASTKind.ENUM_DECL)
        CJC_ASSERT(target.TestAttr(AstAttribute.ENUM_CONSTRUCTOR))
        let loc = TranslateLocation(refExpr)
        let enumType = (TranslateType(refExpr) as EnumType).getOrThrow()
        let enumId = TranslatorAST.GetEnumCtorId(target)
        let enumAstType = (RequireAstTy(refExpr) as AstEnumTy).getOrThrow()
        let selectorType = GetSelectorType(enumAstType)
        let enumDecl = enumAstType.decl.getOrThrow()
        if (enumDecl.hasArguments) {
            let args = ArrayList<IrVal>()
            if (selectorType.IsBoolean()) {
                let createdConstant9356 = emit.CreateConstant(selectorType, BoolLiteral(enumId != 0), CurrentBlock())
                args.add(createdConstant9356)
            } else {
                let createdConstant9358 = emit.CreateConstant(selectorType, IntLiteral(enumId), CurrentBlock())
                args.add(createdConstant9358)
            }
            let tupleExpr = emit.CreateTuple(enumType, args.toArray(), CurrentBlock())
            SetExpressionLocation(tupleExpr, loc)
            return ArenaLeftValueInfo(tupleExpr, ArrayList<String>())
        }
        let intExpr = emit.CreateConstant(selectorType, IntLiteral(enumId), CurrentBlock())
        SetExpressionLocation(intExpr, loc)
        let castedIntExpr = TypeCastOrBoxIfNeeded(intExpr, enumType, loc)
        return ArenaLeftValueInfo(castedIntExpr, ArrayList<String>())
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateRefExpr.cpp:89-114.
    private func TranslateVarRefAsLeftValue(refExpr: AstRefExpr): ArenaLeftValueInfo {
        let target = refExpr.ref.target.getOrThrow()
        CJC_ASSERT(target.astKind == ASTKind.VAR_DECL || target.astKind == ASTKind.FUNC_PARAM)
        if (target.outerDecl.isSome() && !target.TestAttr(AstAttribute.STATIC)) {
            let outerKind = target.outerDecl.getOrThrow().astKind
            if (outerKind == ASTKind.STRUCT_DECL) {
                return TranslateStructMemberVarRefAsLeftValue(refExpr)
            }
            if (outerKind == ASTKind.CLASS_DECL) {
                return TranslateClassMemberVarRefAsLeftValue(refExpr)
            }
            if (outerKind == ASTKind.ENUM_DECL) {
                return TranslateEnumMemberVarRef(refExpr)
            }
        }
        return ArenaLeftValueInfo(GetSymbolTable(target), ArrayList<String>())
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateRefExpr.cpp:116-130.
    private func TranslateRefExprAsLeftValue(refExpr: AstRefExpr): ArenaLeftValueInfo {
        if (refExpr.isThis || refExpr.isSuper) {
            return TranslateThisOrSuperRefAsLeftValue(refExpr)
        }
        let target = refExpr.ref.target.getOrThrow()
        if (target.astKind == ASTKind.VAR_DECL || target.astKind == ASTKind.FUNC_PARAM) {
            return TranslateVarRefAsLeftValue(refExpr)
        }
        CJC_ABORT()
        return ArenaLeftValueInfo(None, ArrayList<String>())
    }

    internal func TranslateMemberAccessAsLeftValue(member: AstMemberAccess): ArenaLeftValueInfo {
        let target = ResolveMemberAccessTarget(member, "faithful AST2CHIR MemberAccess left value")
        CJC_ASSERT(target.astKind == ASTKind.VAR_DECL)
        let loc = TranslateLocation(member)
        if (target.TestAttr(AstAttribute.ENUM_CONSTRUCTOR)) {
            let value = TranslateASTNode(member, this) ??
                throw IllegalStateException("faithful AST2CHIR enum member access produced no value")
            return ArenaLeftValueInfo(value, ArrayList<String>())
        }
        if (target.TestAttr(AstAttribute.STATIC) || TranslatorAST.IsPackageMemberAccess(member)) {
            return ArenaLeftValueInfo(GetSymbolTable(target), ArrayList<String>())
        }
        if (!target.TestAttr(AstAttribute.STATIC) && target.outerDecl.isSome()) {
            var base: Option<AstExpr> = Some(member)
            var targetBaseAstTy: Option<AstTy> = None
            var targetBaseMode = ModalInfo()
            let path = ArrayList<String>()
            var readOnly = false
            while (base.isSome()) {
                let baseExpr = base.getOrThrow()
                let desugarBaseExpr = (DesugaredNode(baseExpr) as AstExpr) ??
                    throw IllegalStateException("faithful AST2CHIR member access base is not an expression")
                if (let Some(ma) <- (desugarBaseExpr as AstMemberAccess)) {
                    let maTy = RequireAstTy(ma)
                    let isTargetClassOrClassUpper = maTy.IsClassLike() || maTy.IsGeneric()
                    let maTarget = ma.target ??
                        throw IllegalStateException("faithful AST2CHIR member access target is missing")
                    if ((!isTargetClassOrClassUpper || path.isEmpty()) && !maTarget.TestAttr(AstAttribute.STATIC) &&
                        maTarget.astKind != ASTKind.PROP_DECL && !TranslatorAST.IsPackageMemberAccess(ma)) {
                        path.add((maTarget as AstVarDecl).getOrThrow().identifier.Val(), at: 0)
                        readOnly = readOnly || !(maTarget as AstVarDecl).getOrThrow().isVar
                        targetBaseAstTy = Some(RequireAstTy((maTarget.outerDecl ??
                            throw IllegalStateException("faithful AST2CHIR member target has no outer declaration"))))
                        CJC_ASSERT(targetBaseAstTy.getOrThrow().IsStruct() || targetBaseAstTy.getOrThrow().IsClass())
                        targetBaseMode = ASTModal2CHIRModal(ma.baseExpr.getOrThrow().resolvedMode)
                        base = ma.baseExpr
                        continue
                    }
                } else if (let Some(refExpr) <- (desugarBaseExpr as AstRefExpr)) {
                    let refTy = RequireAstTy(refExpr)
                    if (!refExpr.isThis && !refExpr.isSuper && !refTy.IsClassLike() && !refTy.IsGeneric()) {
                        if (let Some(refTarget) <- refExpr.ref.target) {
                            if (let Some(refTargetOuterDecl) <- refTarget.outerDecl) {
                                if ((refTargetOuterDecl.astKind == ASTKind.STRUCT_DECL ||
                                    refTargetOuterDecl.astKind == ASTKind.CLASS_DECL) &&
                                    !refTarget.TestAttr(AstAttribute.STATIC)) {
                                    path.add((refTarget as AstVarDecl).getOrThrow().identifier.Val(), at: 0)
                                    readOnly = readOnly || !(refTarget as AstVarDecl).getOrThrow().isVar
                                    targetBaseAstTy = Some(RequireAstTy(refTargetOuterDecl))
                                    CJC_ASSERT(targetBaseAstTy.getOrThrow().IsStruct() || targetBaseAstTy.getOrThrow().IsClass())
                                    base = None
                                }
                            }
                        }
                    }
                } else {
                    break
                }
                break
            }

            var baseVal: IrVal
            if (let Some(baseExpr) <- base) {
                let baseLeftValueInfo = TranslateExprAsLeftValue(baseExpr)
                var baseLeftValue = baseLeftValueInfo.base.getOrThrow()
                var baseLeftValueTy = baseLeftValue.ty
                let baseLeftValuePath = baseLeftValueInfo.path
                if (baseLeftValueTy.IsReferenceTypeWithRefDims(CLASS_REF_DIM)) {
                    let baseRefTy = RequireRefBaseType(baseLeftValue)
                    baseLeftValueTy = baseRefTy
                    let loadBaseValue = Load(baseRefTy, baseLeftValue, CurrentBlock())
                    SetExpressionLocation(loadBaseValue, loc)
                    baseLeftValue = loadBaseValue
                }
                if (!baseLeftValuePath.isEmpty()) {
                    let baseCustomType = (baseLeftValueTy.StripAllRefs() as CustomType) ??
                        throw IllegalStateException("faithful AST2CHIR member base is not custom type: ${baseLeftValueTy.ToString()}")
                    let (pathMemberTy, isReadOnly) = GetInstMemberTypeByNameCheckingReadOnly(baseCustomType, baseLeftValuePath,
                        builder)
                    CJC_ASSERT(pathMemberTy.IsReferenceTypeWithRefDims(1) ||
                        pathMemberTy.IsValueOrGenericTypeWithRefDims(0))
                    if (baseLeftValueTy.IsReferenceTypeWithRefDims(1) ||
                        baseLeftValueTy.IsValueOrGenericTypeWithRefDims(1)) {
                        let memberRefTy = builder.context.GetRefTy(pathMemberTy)
                        let memberRefExpr = emit.CreateGetElementByName(memberRefTy, baseLeftValue,
                            baseLeftValuePath.toArray(), CurrentBlock())

                        var getMemberRef = memberRefExpr
                        SetExpressionLocation(getMemberRef, loc)
                        if (((emit.body.ValueAttributes(baseLeftValue.id)[0] & ArenaAttr(Attribute.READONLY)) != 0) || readOnly || isReadOnly) {
                            AppendAttrs(getMemberRef.id, ArenaAttr(Attribute.READONLY), 0)
                        }
                        let loadMemberValue = Load(pathMemberTy, getMemberRef, CurrentBlock())
                        SetExpressionLocation(loadMemberValue, loc)
                        baseVal = loadMemberValue
                    } else if (baseLeftValueTy.IsValueOrGenericTypeWithRefDims(0)) {
                        let fieldValue = emit.CreateFieldByName(pathMemberTy, baseLeftValue,
                            baseLeftValuePath.toArray(), CurrentBlock())
                        SetExpressionLocation(fieldValue, loc)
                        baseVal = fieldValue
                    } else {
                        throw IllegalStateException("faithful AST2CHIR unsupported member base type: ${baseLeftValueTy.ToString()}")
                    }
                } else {
                    CJC_ASSERT(baseLeftValueTy.IsReferenceTypeWithRefDims(1) ||
                        baseLeftValueTy.IsValueOrGenericTypeWithRefDims(1) ||
                        baseLeftValueTy.IsValueOrGenericTypeWithRefDims(0))
                    baseVal = baseLeftValue
                }
            } else {
                baseVal = GetCurrentThisObject()
            }

            let baseValTy = baseVal.ty
            var baseValRefDims = baseValTy.GetRefDims()
            let strippedBaseValueTy = baseValTy.StripAllRefs()
            let instMap = HashMap<Int64, (GenericType, Type)>()
            if (let Some(baseValCustomTy) <- (strippedBaseValueTy as CustomType)) {
                baseValCustomTy.GetInstMap(instMap, builder)
            } else if (let Some(baseValGenericTy) <- (strippedBaseValueTy as GenericType)) {
                baseValGenericTy.GetInstMap(instMap, builder)
            }
            var targetBaseTy = TranslateType(targetBaseAstTy.getOrThrow())
            // TranslateMemberAccess.cpp:506,528 @63bf237b: the target base keeps its mode regardless of the
            // local-mode option. An unqualified member uses the implicit receiver; an explicit projection
            // uses its base.
            let mode = if (base.isNone()) { strippedBaseValueTy.GetModalInfo() } else { targetBaseMode }
            targetBaseTy = builder.WithModal(targetBaseTy, mode)
            if (targetBaseTy.GetRefDims() > baseValRefDims) {
                baseValRefDims = targetBaseTy.GetRefDims()
            }
            targetBaseTy = ReplaceRawGenericArgType(targetBaseTy.StripAllRefs(), instMap, builder)
            var refIdx: Int64 = 0
            while (refIdx < baseValRefDims) {
                targetBaseTy = builder.context.GetRefTy(targetBaseTy)
                refIdx++
            }
            let castedBase = TypeCastOrBoxIfNeeded(baseVal, targetBaseTy, loc)
            return ArenaLeftValueInfo(castedBase, path)
        }
        throw IllegalStateException("faithful AST2CHIR member access no instance base")
    }

    internal func TranslateInstanceFieldRefAsLeftValue(varDecl: AstVarDecl): ArenaLeftValueInfo {
        let path = ArrayList<String>()
        path.add(varDecl.identifier.Val())
        return ArenaLeftValueInfo(GetCurrentThisObject(), path)
    }

    internal func AddressOfLeftValue(info: ArenaLeftValueInfo, expectedTy: Type): IrVal {
        let base = info.base.getOrThrow()
        if (info.path.isEmpty()) {
            return base
        }
        let baseTy = base.ty
        if (baseTy.IsRef()) {
            let refTy = builder.context.GetRefTy(expectedTy)
            return emit.CreateGetElementByName(refTy, base, info.path.toArray(), CurrentBlock())
        }
        return emit.CreateFieldByName(expectedTy, base, info.path.toArray(), CurrentBlock())
    }

    internal func LoadLeftValue(info: ArenaLeftValueInfo, expectedTy: Type,
        loc!: Option<DebugLocation> = None): Option<IrVal> {
        let base = info.base.getOrThrow()
        if (info.path.isEmpty()) {
            return GetDerefedValue(base)
        }
        let baseTy = base.ty
        if (baseTy.IsReferenceTypeWithRefDims(1) || baseTy.IsValueOrGenericTypeWithRefDims(1)) {
            let refTy = builder.context.GetRefTy(expectedTy)
            let createdGetElementByName9667 = emit.CreateGetElementByName(refTy, base, info.path.toArray(), CurrentBlock())
            let memberRef = createdGetElementByName9667
            let createdLoad9668 = Load(expectedTy, memberRef, CurrentBlock())
            if (let Some(at) <- loc) {
                SetExpressionLocation(createdGetElementByName9667, at)
                SetExpressionLocation(createdLoad9668, at)
            }
            return createdLoad9668
        }
        if (baseTy.IsValueOrGenericTypeWithRefDims(0)) {
            let createdFieldByName9671 = emit.CreateFieldByName(expectedTy, base, info.path.toArray(), CurrentBlock())
            if (let Some(at) <- loc) {
                SetExpressionLocation(createdFieldByName9671, at)
            }
            return createdFieldByName9671
        }
        throw IllegalStateException("faithful AST2CHIR unsupported member left value base type: ${baseTy.ToString()}")
    }

    private func StoreToLeftValue(info: ArenaLeftValueInfo, value: IrVal): Unit {
        let base = info.base.getOrThrow()
        if (info.path.isEmpty()) {
            emit.CreateStore(CastValueIfNeeded(value, RequireRefBaseType(base)), base, CurrentBlock())
            return
        }
        emit.CreateStoreElementByName(value, base, info.path.toArray(), CurrentBlock())
    }

    internal func TranslateStaticTargetOrPackageMemberAccess(expr: AstMemberAccess, target: AstDecl): Option<IrVal> {
        if (let Some(funcDecl) <- (target as AstFuncDecl)) {
            if (funcDecl.outerDecl.isSome()) {
                return Some(WrapMemberMethodByLambda(funcDecl, GetInstCalleeInfoFromMemberAccess(expr, funcDecl), None, ref: expr))
            }
        }
        let targetNode = GetSymbolTable(target)
        if (let Some(_) <- (target as AstVarDecl)) {
            let targetTy = TranslateType(target)
            let loc = TranslateLocation(expr)
            let load = Load(targetTy, targetNode, CurrentBlock())
            SetExpressionLocation(load, loc)
            return Some(TypeCastOrBoxIfNeeded(load, TranslateType(expr), loc))
        }
        if ((target as AstFuncDecl).isSome()) {
            return targetNode
        }
        CJC_ABORT()
        return None
    }
}
