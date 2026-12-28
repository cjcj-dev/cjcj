package cjcj::chir.translate

import cjcj::chir.*
import std.collection.*
import cjcj::utils.OverflowStrategyIndex
import cjcj::utils.{CJC_ASSERT, OverflowStrategy}
import cjcj::ast.ASTKind
import cjcj::ast.NameReferenceExpr as AstNameReferenceExpr
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.BinaryExpr as AstBinaryExpr
import cjcj::ast.Block as AstBlock
import cjcj::ast.Expr as AstExpr
import cjcj::ast.FuncDecl as AstFuncDecl
import cjcj::ast.LitConstExpr as AstLitConstExpr
import cjcj::ast.ParenExpr as AstParenExpr
import cjcj::ast.PointerExpr as AstPointerExpr
import cjcj::ast.RefExpr as AstRefExpr
import cjcj::ast.ReturnExpr as AstReturnExpr
import cjcj::ast.SpawnExpr as AstSpawnExpr
import cjcj::ast.SubscriptExpr as AstSubscriptExpr
import cjcj::ast.TokenKind as AstTokenKind
import cjcj::ast.TypeKind as AstTypeKind
import cjcj::ast.TypeKindInRange as AstTypeKindInRange
import cjcj::ast.UnaryExpr as AstUnaryExpr
import cjcj::ast.VarDecl as AstVarDecl

extend Translator {
    public func Visit(block: AstBlock): Option<IrVal> {
        let chirBlock = CreateBlock()
        astNodeSymbolTable.Set(block, chirBlock)
        currentBlock = chirBlock
        let nodes = CollectBlockBodyNodes(block)
        if (nodes.isEmpty()) {
            return None
        }
        var idx: Int64 = 0
        while (idx + 1 < nodes.size) {
            TranslateSubExprToDiscarded(nodes[idx])
            idx++
        }
        return TranslateSubExprAsValue(nodes[idx])
    }

    public func Visit(expr: AstLitConstExpr): Option<IrVal> {
        let resultTy = TranslateType(expr)
        if (IsUnit(pool, resultTy)) {
            return None
        }
        let constant = TranslateLitConstant(expr, resultTy)
        SetExpressionLocation(constant, TranslateLocation(expr))
        return constant
    }

    public func Visit(expr: AstRefExpr): Option<IrVal> {
        if (let Some(value) <- TryGetExprValue(expr)) {
            return value
        }
        if (expr.isThis || expr.isSuper) {
            return TranslateThisOrSuperRef(expr)
        }
        if (let Some(target) <- expr.ref.target) {
            if (target.TestAttr(AstAttribute.ENUM_CONSTRUCTOR)) {
                return TranslateEnumMemberVarRef(expr).base
            }
            if (target.astKind == ASTKind.FUNC_DECL) {
                return TranslateFuncRef(expr)
            }
            if (let Some(varDecl) <- (target as AstVarDecl)) {
                if (TranslatorAST.IsInstanceMember(varDecl)) {
                    let leftValueInfo = TranslateInstanceFieldRefAsLeftValue(varDecl)
                    // C++ TranslateVarRef creates the member read at the RefExpr location.
                    return LoadLeftValue(leftValueInfo, TranslateType(expr),
                        loc: TranslateLocation(expr))
                }
            }
            let value = GetSymbolTable(target)
            return GetDerefedValue(value, TranslateLocation(expr))
        }
        throw IllegalStateException("faithful AST2CHIR RefExpr has no Sema target: ${expr.ref.identifier.Val()}")
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateRefExpr.cpp:332-348.
    private func TranslateMemberFuncRef(refExpr: AstRefExpr): IrVal {
        let target = refExpr.ref.target.getOrThrow()
        CJC_ASSERT(target.astKind == ASTKind.FUNC_DECL)
        var thisObj: Option<IrVal> = None
        if (!target.TestAttr(AstAttribute.STATIC)) {
            thisObj = Some(GetImplicitThisParam())
        }
        let targetFuncDecl = ResolvedMethod(refExpr, (target as AstFuncDecl).getOrThrow())
        let instFuncType = GetInstCalleeInfoFromRefExpr(refExpr, targetFuncDecl)
        if (!instFuncType.isVirtualFuncCall && target.TestAttr(AstAttribute.STATIC)) {
            if (let Some(fn) <- Specialization(refExpr, targetFuncDecl, None)) { return fn }
            let targetFunc = GetSymbolTable(targetFuncDecl)
            return TranslateGlobalOrLocalFuncRef(refExpr, targetFunc)
        } else {
            return WrapMemberMethodByLambda(targetFuncDecl, instFuncType, thisObj, ref: refExpr)
        }
    }

    internal func IsStructMethod(id: FuncId): Bool {
        let owner = types.ReadFunction(id).owner
        return owner != ARENA_INVALID_ID && IsStruct(pool, DeclReceiverType(types.ReadDefinition(owner)))
    }

    internal func DeclaredTypes(id: FuncId): ArrayList<ChirTypeId> {
        let outerDeclaredTypes = ArrayList<ChirTypeId>()
        let fn = types.ReadFunction(id)
        if (fn.owner != ARENA_INVALID_ID) {
            let owner = types.ReadDefinition(fn.owner)
            let params = if (owner.extendedType != ARENA_INVALID_ID) {
                TypeArgsOf(pool, owner.extendedType)
            } else { DeclarationIds(types, owner.genericParams) }
            outerDeclaredTypes.add(all: params)
            if (let Some(current) <- currentFunc) {
                let parent = types.ReadFunction(current).owner
                if (parent != ARENA_INVALID_ID && parent != fn.owner) {
                    let bindings = ArenaGetDefInstMap(pool, types.ReadDefinition(parent))
                    for (i in 0..params.size) {
                        outerDeclaredTypes[i] = bindings.get(params[i]) ?? params[i]
                    }
                }
            }
        }
        outerDeclaredTypes.add(all: DeclarationIds(types, fn.genericParams))
        return outerDeclaredTypes
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateRefExpr.cpp:350-421.
    internal func TranslateGlobalOrLocalFuncRef(refExpr: AstNameReferenceExpr, originalFunc: IrVal): IrVal {
        if (ArenaValueTag(originalFunc.id) == ARENA_LOCAL && !refExpr.instTys.isEmpty()) {
            let signature = TranslatorAST.RequireFuncType(pool, TranslateType(refExpr))
            let args = ArrayList<ChirTypeId>()
            for (ty in refExpr.instTys) { args.add(TranslateType(ty)) }
            let fd = (refExpr.GetTarget().getOrThrow() as AstFuncDecl).getOrThrow()
            let info = FaithfulInstCalleeInfo(ARENA_INVALID_ID, ARENA_INVALID_ID,
                ArrayList<ChirTypeId>(ParamTypesOf(pool, signature)), ReturnTypeOf(pool, signature), args, false, fd)
            return WrapMemberMethodByLambda(fd, info, None, ref: refExpr)
        }
        let decl = refExpr.GetTarget().flatMap({ target => globalSymbolTable.TryGet(target) })
            .flatMap({ value => value.FunctionId() })
        let outerDeclaredTypes = if (let Some(fn) <- decl) { DeclaredTypes(fn) } else { LocalDeclaredTypes(originalFunc) }
        let instArgs = ArrayList<ChirTypeId>()
        CJC_ASSERT(outerDeclaredTypes.size >= refExpr.instTys.size)
        var idx: Int64 = 0
        while (idx < outerDeclaredTypes.size - refExpr.instTys.size) {
            instArgs.add(outerDeclaredTypes[idx])
            idx++
        }
        for (ty in refExpr.instTys) {
            instArgs.add(TranslateType(ty))
        }
        if (instArgs.isEmpty()) {
            return originalFunc
        }
        let getInstantiateValue = emit.CreateGetInstantiateValue(
            TranslateType(refExpr), originalFunc, instArgs.toArray(), CurrentBlock())
        SetExpressionLocation(getInstantiateValue, TranslateLocation(refExpr))
        return getInstantiateValue
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateRefExpr.cpp:423-438.
    private func TranslateFuncRef(refExpr: AstRefExpr): IrVal {
        let target = refExpr.ref.target.getOrThrow()
        CJC_ASSERT(target.astKind == ASTKind.FUNC_DECL)
        let _ = TranslateLocation(refExpr)
        if (let Some(outerDecl) <- target.outerDecl) {
            if (outerDecl.IsNominalDecl()) {
                return TranslateMemberFuncRef(refExpr)
            }
        }
        if (let Some(fn) <- Specialization(refExpr, (target as AstFuncDecl).getOrThrow(), None)) { return fn }
        let targetFunc = GetSymbolTable(target)
        return TranslateGlobalOrLocalFuncRef(refExpr, targetFunc)
    }

    public func Visit(expr: AstReturnExpr): Option<IrVal> {
        let loc = TranslateLocation(expr)
        let retExpr = TranslatorAST.RequireExpr(expr.expr, "return expression")
        let value = TranslateExprArg(retExpr)
        StoreReturnExprValueIfNeeded(expr, value)
        if (!finallyContext.isEmpty()) {
            let resume = CreateBlock()
            RouteControlExit(CurrentBlock(), resume, 0)
            currentBlock = resume
        }
        // A finally clause can replace this return, including by entering another loop.
        // Set its unwind signal only on the path that actually resumes the return.
        UpdateDelayExitSignalForReturnIfNeeded()
        let terminator = emit.CreateExit(None, CurrentBlock())
        SetExpressionLocation(terminator, loc)
        if (expr.TestAttr(AstAttribute.COMPILER_ADD)) { SetSkipCheck(terminator, SkipKind.SKIP_DCE_WARNING) }
        currentBlock = CreateBlock()
        SetBlockLocation(CurrentBlock(), loc)
        emit.maybeUnreachable.add((CurrentBlock(), terminator))
        return None
    }

    public func Visit(expr: AstBinaryExpr): Option<IrVal> {
        if (!expr.TestAttr(AstAttribute.SIDE_EFFECT)) {
            return ProcessBinaryExpr(expr)
        }
        if (let Some(binaryRightExpr) <- expr.rightExpr) {
            let rightBinaryExpr = (binaryRightExpr as AstBinaryExpr) ?? return ProcessBinaryExpr(expr)
            var subscriptExpr: Option<AstSubscriptExpr> = None
            if (let Some(rightBinaryLeftExpr) <- rightBinaryExpr.leftExpr) {
                if (let Some(leftSubscriptExpr) <- (rightBinaryLeftExpr as AstSubscriptExpr)) {
                    subscriptExpr = Some(leftSubscriptExpr)
                }
            }
            if (subscriptExpr.isNone()) {
                if (let Some(rightBinaryRightExpr) <- rightBinaryExpr.rightExpr) {
                    if (let Some(rightSubscriptExpr) <- (rightBinaryRightExpr as AstSubscriptExpr)) {
                        subscriptExpr = Some(rightSubscriptExpr)
                    }
                }
            }
            if (let Some(subscript) <- subscriptExpr) {
                let baseExpr = TranslatorAST.RequireExpr(subscript.baseExpr, "side-effect subscript base")
                if (let Some(mapExpr) <- TranslatorAST.GetMapExpr(baseExpr)) {
                    if (TryGetExprValue(mapExpr).isNone()) {
                        let chirNode = TranslateExprArg(baseExpr)
                        SetExprValue(mapExpr, chirNode)
                    }
                }
            }
        }
        return ProcessBinaryExpr(expr)
    }

    private func ProcessBinaryExpr(expr: AstBinaryExpr): Option<IrVal> {
        EmitBinary(expr, expr.op, TranslatorAST.RequireExpr(expr.leftExpr, "binary lhs"),
            TranslatorAST.RequireExpr(expr.rightExpr, "binary rhs"), GetOperatorLoc(expr))
    }

    internal func EffectiveOverflow(expr: AstExpr): OverflowStrategy {
        if (subst.isNone() || expr.overflowStrategy != OverflowStrategy.NA) { return expr.overflowStrategy }
        return if (scopeOverflow != OverflowStrategy.NA) { scopeOverflow } else { opts.overflowStrategy }
    }

    internal func EmitBinary(expr: AstExpr, op: AstTokenKind, leftExpr: AstExpr, rightExpr: AstExpr,
        operatorLoc: DebugLocation): Option<IrVal> {
        let resultTy = TranslateType(expr)
        let loc = TranslateLocation(expr)
        let binaryKind = TranslatorAST.ToCHIRBinaryOp(op)
        let lhs = TranslateExprArg(leftExpr)
        if (binaryKind == ExprKind.AND) {
            return TransShortCircuitAnd(lhs, rightExpr, loc, expr.TestAttr(AstAttribute.COMPILER_ADD))
        }
        if (binaryKind == ExprKind.OR) {
            return TransShortCircuitOr(lhs, rightExpr, loc, expr.TestAttr(AstAttribute.COMPILER_ADD))
        }
        let rhs = TranslateExprArg(rightExpr)
        let mayHaveException = TranslatorAST.OperatorMayThrow(pool, op, EffectiveOverflow(expr), resultTy)
        let locForWarning = if (RequireAstTy(leftExpr).IsNothing()) {
            TranslateLocation(rightExpr)
        } else {
            operatorLoc
        }
        if (let Some(errorBlock) <- CurrentTryCatchBlock() && mayHaveException) {
            let successBlock = CreateBlock()
            let binary = emit.CreateTryBinaryExpression(resultTy, binaryKind, lhs, rhs, successBlock,
                errorBlock, CurrentBlock())

            emit.body.SetExprPayload(emit.DefExpr(binary), [UInt64(OverflowStrategyIndex(EffectiveOverflow(expr)))])
            SetExpressionLocation(binary, loc)
            SetWarning(binary, locForWarning)
            currentBlock = successBlock
            return binary
        }
        let binary = emit.CreateBinaryExpression(binaryKind, resultTy, lhs, rhs, CurrentBlock(),
            overflowStrategy: EffectiveOverflow(expr))
        SetExpressionLocation(binary, loc)
        SetWarning(binary, locForWarning)
        return binary
    }

    public func Visit(expr: AstUnaryExpr): Option<IrVal> {
        EmitUnary(expr, expr.op, TranslatorAST.RequireExpr(expr.expr, "unary operand"), GetOperatorLoc(expr))
    }

    internal func EmitUnary(expr: AstExpr, op: AstTokenKind, operandExpr: AstExpr,
        operatorLoc: DebugLocation): Option<IrVal> {
        let astTy = RequireAstTy(expr)
        let resultTy = TranslateType(expr)
        let kind = if (op == AstTokenKind.NOT) {
            if (astTy.IsBoolean()) { ExprKind.NOT } else { ExprKind.BITNOT }
        } else if (op == AstTokenKind.SUB) {
            ExprKind.NEG
        } else {
            CJC_ASSERT(false)
            ExprKind.INVALID
        }
        let operand = TranslateExprArg(operandExpr)
        let loc = TranslateLocation(expr)
        let overflowStrategy = EffectiveOverflow(expr)
        let mayHaveException = TranslatorAST.OperatorMayThrow(pool, op, EffectiveOverflow(expr), resultTy)
        let locForWarning = operatorLoc
        if (let Some(errorBlock) <- CurrentTryCatchBlock() && mayHaveException) {
            let successBlock = CreateBlock()
            let unary = emit.CreateTryUnaryExpression(resultTy, kind, operand, successBlock,
                errorBlock, CurrentBlock())

            emit.body.SetExprPayload(emit.DefExpr(unary), [UInt64(OverflowStrategyIndex(overflowStrategy))])
            SetExpressionLocation(unary, loc)
            SetWarning(unary, locForWarning)
            currentBlock = successBlock
            return unary
        }
        let unary = emit.CreateUnaryExpression(kind, resultTy, operand, CurrentBlock(),
            overflowStrategy: overflowStrategy)
        SetExpressionLocation(unary, loc)
        SetWarning(unary, locForWarning)
        return unary
    }

    public func Visit(expr: AstParenExpr): Option<IrVal> {
        return Some(TranslateExprArg(TranslatorAST.RequireExpr(expr.expr, "parenthesized expression")))
    }

    public func Visit(expr: AstPointerExpr): Option<IrVal> {
        let resultTy = TranslateType(expr)
        var intrinsicKind = IntrinsicKind.CPOINTER_INIT0
        let args = ArrayList<IrVal>()
        if (let Some(arg) <- expr.arg) {
            intrinsicKind = IntrinsicKind.CPOINTER_INIT1
            var argValue: IrVal
            if (arg.withInout) {
                let argExpr = TranslatorAST.RequireFuncArgExpr(arg, "pointer argument")
                let argLeftValInfo = TranslateExprAsLeftValue(argExpr)
                argValue = argLeftValInfo.base.getOrThrow()
                if (!argLeftValInfo.path.isEmpty()) {
                    let argValueTy = argValue.ty
                    let lhsCustomType = StripAllRefs(pool, argValueTy)
                    if (IsRef(pool, argValueTy)) {
                        argValue = CreateGetElementRefWithPath(TranslateLocation(expr), argValue,
                            argLeftValInfo.path, CurrentBlock(), lhsCustomType)
                    } else {
                        let memberType = ArenaGetInstMemberTypeByName(pool, lhsCustomType, argLeftValInfo.path)
                        let getMember = emit.CreateFieldByName(memberType, argValue, argLeftValInfo.path.toArray(),
                            CurrentBlock())
                        SetExpressionLocation(getMember, TranslateLocation(expr))
                        argValue = getMember
                    }
                }
                let inoutArgs = ArrayList<IrVal>()
                inoutArgs.add(argValue)
                argValue = emit.CreateIntrinsic(TranslateType(arg), IntrinsicKind.INOUT_PARAM, inoutArgs.toArray(), [], CurrentBlock())
            } else {
                argValue = TranslateExprArg(TranslatorAST.RequireFuncArgExpr(arg, "pointer argument"))
            }
            args.add(GenerateLoadIfNeccessary(argValue, arg.withInout))
        }
        return emit.CreateIntrinsic(resultTy,intrinsicKind, args.toArray(), [],
            CurrentBlock())
    }

    public func Visit(expr: AstSpawnExpr): Option<IrVal> {
        let futureDecl = expr.futureObj ??
            throw IllegalStateException("faithful AST2CHIR SpawnExpr has no desugared future object")
        let futureInit = TranslatorAST.RequireExpr(futureDecl.initializer, "spawn future initializer")
        let futureObj = Translator.TranslateASTNode(futureInit, this) ??
            throw IllegalStateException("faithful AST2CHIR spawn future initializer produced no value")
        var spawnArg: Option<IrVal> = None
        if (let Some(arg) <- expr.arg) {
            if (let Some(desugar) <- arg.desugarExpr) {
                spawnArg = Translator.TranslateASTNode(desugar, this)
            }
        }
        CreateSpawnMaybeWithException(TranslateType(expr), futureObj, spawnArg)
        return futureObj
    }

    private func TranslateLitConstant(expr: AstLitConstExpr, ty: ChirTypeId): IrVal {
        let kind = RequireAstTy(expr).kind
        return match (kind) {
            case AstTypeKind.TYPE_FLOAT16 | AstTypeKind.TYPE_FLOAT64 | AstTypeKind.TYPE_IDEAL_FLOAT =>
                emit.CreateFloatConstant(ty, expr.constNumValue.asFloat.value, CurrentBlock())
            case AstTypeKind.TYPE_FLOAT32 =>
                let stringVal = expr.stringValue.replace("_", "")
                var value = 0.0
                try (cStringVal = unsafe { LibC.mallocCString(stringVal) }.asResource()) {
                    value = unsafe { CJSelfhostStrtoldToFloat32(cStringVal.value) }
                }
                emit.CreateFloatConstant(ty, value, CurrentBlock())
            case AstTypeKind.TYPE_UINT8 | AstTypeKind.TYPE_UINT16 | AstTypeKind.TYPE_UINT32 |
                AstTypeKind.TYPE_UINT64 | AstTypeKind.TYPE_UINT_NATIVE | AstTypeKind.TYPE_INT8 |
                AstTypeKind.TYPE_INT16 | AstTypeKind.TYPE_INT32 | AstTypeKind.TYPE_INT64 |
                AstTypeKind.TYPE_INT_NATIVE | AstTypeKind.TYPE_IDEAL_INT => emit.CreateIntConstant(ty, TranslateIntegerLiteral(expr), CurrentBlock())
            case AstTypeKind.TYPE_RUNE => emit.CreateRuneConstant(ty, Rune(expr.codepoint[0]), CurrentBlock())
            case AstTypeKind.TYPE_BOOLEAN => emit.CreateBoolConstant(ty, expr.stringValue == "true", CurrentBlock())
            case AstTypeKind.TYPE_STRUCT => emit.CreateStringConstant(ty, expr.stringValue, CurrentBlock())
            case _ => CJC_ASSERT(false); emit.CreateFloatConstant(ty, 0.0, CurrentBlock())
        }
    }

    private func TranslateIntegerLiteral(expr: AstLitConstExpr): Int64 {
        let astTy = RequireAstTy(expr)
        let kind = astTy.kind
        if (AstTypeKindInRange(kind, AstTypeKind.TYPE_UINT8, AstTypeKind.TYPE_UINT64) ||
            kind == AstTypeKind.TYPE_UINT_NATIVE) {
            return TranslatorAST.UInt64LiteralBitsToInt64(expr.constNumValue.asInt.Uint64())
        }
        return expr.constNumValue.asInt.`Int64`()
    }
}
