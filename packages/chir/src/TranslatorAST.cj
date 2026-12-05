package cjcj::chir

import std.collection.*
import cjcj::utils.{CJC_ASSERT, OverflowStrategy, STATIC_INIT_FUNC}
import cjcj::sema.GenericInstantiation.GenericInstantiationManager
import cjcj::ast.ASTKind
import cjcj::ast.ArrayExpr as AstArrayExpr
import cjcj::ast.ArrayLit as AstArrayLit
import cjcj::ast.AssignExpr as AstAssignExpr
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.BinaryExpr as AstBinaryExpr
import cjcj::ast.Block as AstBlock
import cjcj::ast.CallExpr as AstCallExpr
import cjcj::ast.CallKind as AstCallKind
import cjcj::ast.ClassDecl as AstClassDecl
import cjcj::ast.ClassTy as AstClassTy
import cjcj::ast.Decl as AstDecl
import cjcj::ast.DoWhileExpr as AstDoWhileExpr
import cjcj::ast.EnumDecl as AstEnumDecl
import cjcj::ast.EnumPattern as AstEnumPattern
import cjcj::ast.EnumTy as AstEnumTy
import cjcj::ast.ExtendDecl as AstExtendDecl
import cjcj::ast.Expr as AstExpr
import cjcj::ast.ForInExpr as AstForInExpr
import cjcj::ast.FuncArg as AstFuncArg
import cjcj::ast.FuncBody as AstFuncBody
import cjcj::ast.FuncDecl as AstFuncDecl
import cjcj::ast.FuncTy as AstFuncTy
import cjcj::ast.IfExpr as AstIfExpr
import cjcj::ast.InterfaceTy as AstInterfaceTy
import cjcj::ast.InterfaceDecl as AstInterfaceDecl
import cjcj::ast.JumpExpr as AstJumpExpr
import cjcj::ast.LambdaExpr as AstLambdaExpr
import cjcj::ast.LetPatternDestructor as AstLetPatternDestructor
import cjcj::ast.LitConstExpr as AstLitConstExpr
import cjcj::ast.MainDecl as AstMainDecl
import cjcj::ast.MatchExpr as AstMatchExpr
import cjcj::ast.MemberAccess as AstMemberAccess
import cjcj::ast.Node as AstNode
import cjcj::ast.OverloadableExpr as AstOverloadableExpr
import cjcj::ast.ParenExpr as AstParenExpr
import cjcj::ast.Pattern as AstPattern
import cjcj::ast.PointerExpr as AstPointerExpr
import cjcj::ast.RangeExpr as AstRangeExpr
import cjcj::ast.RefExpr as AstRefExpr
import cjcj::ast.ReturnExpr as AstReturnExpr
import cjcj::ast.SpawnExpr as AstSpawnExpr
import cjcj::ast.StructDecl as AstStructDecl
import cjcj::ast.StructTy as AstStructTy
import cjcj::ast.SubscriptExpr as AstSubscriptExpr
import cjcj::ast.SugarKind as AstSugarKind
import cjcj::ast.TokenKind as AstTokenKind
import cjcj::ast.Ty as AstTy
import cjcj::ast.TupleLit as AstTupleLit
import cjcj::ast.TryExpr as AstTryExpr
import cjcj::ast.TypeConvExpr as AstTypeConvExpr
import cjcj::ast.ThrowExpr as AstThrowExpr
import cjcj::ast.UnaryExpr as AstUnaryExpr
import cjcj::ast.VarDecl as AstVarDecl
import cjcj::ast.VarWithPatternDecl as AstVarWithPatternDecl
import cjcj::ast.VarOrEnumPattern as AstVarOrEnumPattern
import cjcj::ast.VarPattern as AstVarPattern
import cjcj::ast.WhileExpr as AstWhileExpr

// AST queries shared by function lowering and synthesized initializers.
class TranslatorAST {
    static func GetMapExpr(node: AstNode): Option<AstExpr> {
        if (let Some(nodeExpr) <- (node as AstExpr)) {
            var expr: Option<AstExpr> = Some(nodeExpr)
            while (let Some(currentExpr) <- expr) {
                if (let Some(desugarExpr) <- currentExpr.desugarExpr) {
                    expr = Some(desugarExpr)
                } else {
                    break
                }
            }
            if (let Some(currentExpr) <- expr) {
                if (let Some(mapExpr) <- currentExpr.mapExpr) {
                    return Some(mapExpr)
                }
            }
        }
        return None
    }

    static func HasDelegatedThisCall(funcBody: AstFuncBody): Bool {
        let body = funcBody.body ?? return false
        if (body.body.isEmpty()) {
            return false
        }
        let first = body.body[0]
        if (let Some(callExpr) <- (first as AstCallExpr)) {
            if (callExpr.callKind == AstCallKind.CALL_FUNCTION_PTR) {
                return false
            }
            if (let Some(resolved) <- callExpr.resolvedFunction) {
                if (resolved.TestAttr(AstAttribute.CONSTRUCTOR)) {
                    if (let Some(base) <- callExpr.baseFunc) {
                        if (let Some(refExpr) <- (base as AstRefExpr)) {
                            return refExpr.isThis
                        }
                    }
                }
            }
        }
        return false
    }

    static func GetSuperInstanceVarSize(thisType: Type): UInt64 {
        CJC_ASSERT(thisType.IsRef())
        let realType = (thisType as RefType).getOrThrow().GetBaseType()
        if (!realType.IsClass()) {
            return 0u64
        }
        if (let Some(superClassDef) <- (realType as ClassType).getOrThrow().GetClassDef().GetSuperClassDef()) {
            return UInt64(superClassDef.GetAllInstanceVarNum())
        }
        return 0u64
    }

    // C++: TranslateBlock.cpp:12-23 CollectInstantiatedFuncNodes.
    static func CollectInstantiatedFuncNodes(nodes: ArrayList<AstNode>, genericFunc: AstFuncDecl,
        manager: GenericInstantiationManager): Unit {
        var decls = manager.GetInstantiatedDecls(genericFunc)
        if (decls.isEmpty()) {
            if (let Some(genericDecl) <- genericFunc.genericDecl) {
                // 'genericFunc' may be partially instantiated decl which cannot be found in map.
                decls = manager.GetInstantiatedDecls(genericDecl)
            }
        }
        for (instantiatedDecl in decls) {
            nodes.add(instantiatedDecl)
        }
    }

    static func IfConditionHasLetPattern(expr: AstExpr): Bool {
        if (let Some(_) <- (expr as AstLetPatternDestructor)) {
            return true
        }
        if (let Some(parenExpr) <- (expr as AstParenExpr)) {
            if (let Some(inner) <- parenExpr.expr) {
                return IfConditionHasLetPattern(inner)
            }
            return false
        }
        if (let Some(binaryExpr) <- (expr as AstBinaryExpr)) {
            if (binaryExpr.op == AstTokenKind.AND || binaryExpr.op == AstTokenKind.OR) {
                if (let Some(left) <- binaryExpr.leftExpr) {
                    if (IfConditionHasLetPattern(left)) {
                        return true
                    }
                }
                if (let Some(right) <- binaryExpr.rightExpr) {
                    return IfConditionHasLetPattern(right)
                }
            }
        }
        return false
    }

    static func CollectReplaceTableForExtendedType(extendedType: Type, instCustomType: Type,
        replaceTable: HashMap<GenericType, Type>): Bool {
        let instTypeArgs = instCustomType.GetTypeArgs()
        let genericTypeArgs = extendedType.GetTypeArgs()
        if (instTypeArgs.size != genericTypeArgs.size) {
            return false
        }
        var idx: Int64 = 0
        while (idx < genericTypeArgs.size) {
            if (let Some(genericTy) <- (genericTypeArgs[idx] as GenericType)) {
                if (let Some(storedTy) <- replaceTable.get(genericTy)) {
                    if (storedTy != instTypeArgs[idx]) {
                        return false
                    }
                } else {
                    replaceTable[genericTy] = instTypeArgs[idx]
                }
            } else {
                let genericArgTy = genericTypeArgs[idx] as CustomType
                let instArgTy = instTypeArgs[idx] as CustomType
                if (genericArgTy.isSome() && instArgTy.isNone()) {
                    return false
                }
                if (genericArgTy.isNone() && instArgTy.isSome()) {
                    return false
                }
                if (let Some(genericCustomTy) <- genericArgTy) {
                    if (let Some(instCustomTy) <- instArgTy) {
                        if (genericCustomTy.GetCustomTypeDef() != instCustomTy.GetCustomTypeDef()) {
                            return false
                        }
                    }
                }
                let matchResult = CollectReplaceTableForExtendedType(genericTypeArgs[idx], instTypeArgs[idx],
                    replaceTable)
                if (!matchResult) {
                    return false
                }
            }
            idx++
        }
        return true
    }

    static func NeedCreateDebugForFirstParam(fn: Function): Bool {
        if (fn.TestAttr(Attribute.STATIC)) {
            return false
        }
        let parentDef = fn.GetParentCustomTypeDef() ?? return false
        if (let Some(extendDef) <- (parentDef as ExtendDef)) {
            return extendDef.GetExtendedType().getOrThrow().IsNominal()
        }
        return true
    }

    static func ForInPatternVarDecl(pattern: AstPattern): Option<AstVarDecl> {
        if (let Some(varPattern) <- (pattern as AstVarPattern)) {
            return varPattern.varDecl
        }
        if (let Some(varOrEnum) <- (pattern as AstVarOrEnumPattern)) {
            if (let Some(realPattern) <- varOrEnum.pattern) {
                return ForInPatternVarDecl(realPattern)
            }
        }
        return None
    }

    static func RequireBodyVarDecl(block: AstBlock, index: Int64, context: String): AstVarDecl {
        if (index < 0 || index >= block.body.size) {
            throw IllegalStateException("faithful AST2CHIR ${context} missing from desugared block")
        }
        return (block.body[index] as AstVarDecl) ??
            throw IllegalStateException("faithful AST2CHIR ${context} is not a VarDecl")
    }

    static func IsClosedRangeOne(expr: AstForInExpr): Bool {
        let inExpr = expr.inExpression ?? return false
        if (let Some(rangeExpr) <- (inExpr as AstRangeExpr)) {
            if (let Some(desugar) <- rangeExpr.desugarExpr) {
                if (let Some(callExpr) <- (desugar as AstCallExpr)) {
                    return IsCallRangeConstructor(callExpr)
                }
                return false
            }
            return rangeExpr.isClosed && IsRangeStepOne(rangeExpr)
        }
        if (let Some(callExpr) <- (inExpr as AstCallExpr)) {
            return IsCallRangeConstructor(callExpr)
        }
        return false
    }

    static func ClosedRangeCallExpr(expr: AstExpr): Option<AstCallExpr> {
        if (let Some(callExpr) <- (expr as AstCallExpr)) {
            return Some(callExpr)
        }
        if (let Some(rangeExpr) <- (expr as AstRangeExpr)) {
            if (let Some(desugar) <- rangeExpr.desugarExpr) {
                if (let Some(callExpr) <- (desugar as AstCallExpr)) {
                    return Some(callExpr)
                }
            }
        }
        return None
    }

    static func IsCallRangeConstructor(callExpr: AstCallExpr): Bool {
        let rangeConstructorParamSize: Int64 = 6
        let rangeConstructorIntLength: Int64 = 3
        if (callExpr.callKind != AstCallKind.CALL_OBJECT_CREATION) {
            return false
        }
        let callee = (callExpr.baseFunc ?? return false) as AstRefExpr
        let calledFunc = ((callee ?? return false).ref.target ?? return false) as AstFuncDecl
        let funcBody = (calledFunc ?? return false).funcBody ?? return false
        if (funcBody.paramLists.isEmpty() || funcBody.paramLists[0].params.size != rangeConstructorParamSize) {
            return false
        }
        if (callExpr.args.size != rangeConstructorParamSize) {
            return false
        }
        var idx: Int64 = 0
        while (idx < rangeConstructorIntLength) {
            let argTy = callExpr.args[idx].GetTy() ?? return false
            if (!argTy.IsInteger()) {
                return false
            }
            idx++
        }
        let stepExpr = callExpr.args[rangeConstructorIntLength - 1].expr ?? return false
        let stepLit = (stepExpr as AstLitConstExpr) ?? return false
        let stepValue = stepLit.constNumValue.asInt.`Int64`()
        if (stepValue != 1 && stepValue != -1) {
            return false
        }
        idx = rangeConstructorIntLength
        while (idx < rangeConstructorParamSize) {
            let argTy = callExpr.args[idx].GetTy() ?? return false
            if (!argTy.IsBoolean()) {
                return false
            }
            idx++
        }
        let isClosedExpr = callExpr.args[rangeConstructorParamSize - 1].expr ?? return false
        let isClosedLit = (isClosedExpr as AstLitConstExpr) ?? return false
        return isClosedLit.constNumValue.asBoolean
    }

    static func IsRangeStepOne(rangeExpr: AstRangeExpr): Bool {
        if (let Some(startExpr) <- rangeExpr.startExpr) {
            let startTy = startExpr.GetTy() ?? return false
            if (startTy.IsInvalid() || !startTy.IsInteger()) {
                return false
            }
        } else {
            return false
        }
        if (let Some(stopExpr) <- rangeExpr.stopExpr) {
            let stopTy = stopExpr.GetTy() ?? return false
            if (stopTy.IsInvalid() || !stopTy.IsInteger()) {
                return false
            }
        } else {
            return false
        }
        if (let Some(stepExpr) <- rangeExpr.stepExpr) {
            if (!stepExpr.isConst) {
                return false
            }
            let stepValue = stepExpr.constNumValue.asInt.`Int64`()
            return stepValue == 1 || stepValue == -1
        }
        return true
    }

    static func ClosedRangeBoundExpr(inExpr: AstExpr, argIndex: Int64): AstExpr {
        if (let Some(callExpr) <- ClosedRangeCallExpr(inExpr)) {
            if (argIndex < 0 || argIndex >= callExpr.args.size) {
                throw IllegalStateException("faithful AST2CHIR closed range constructor bound missing")
            }
            return RequireFuncArgExpr(callExpr.args[argIndex], "closed range constructor bound")
        }
        let rangeExpr = (inExpr as AstRangeExpr) ??
            throw IllegalStateException("faithful AST2CHIR closed range inExpression is not a RangeExpr")
        if (argIndex == 0) {
            return RequireExpr(rangeExpr.startExpr, "closed range start")
        }
        if (argIndex == 1) {
            return RequireExpr(rangeExpr.stopExpr, "closed range stop")
        }
        throw IllegalStateException("faithful AST2CHIR closed range bound index out of range")
    }

    static func IsClosedRangeIncrement(expr: AstForInExpr): Bool {
        return ClosedRangeStepValue(expr) == 1
    }

    static func ClosedRangeStepValue(expr: AstForInExpr): Int64 {
        let inExpr = RequireExpr(expr.inExpression, "for-in closed range inExpression")
        if (let Some(callExpr) <- ClosedRangeCallExpr(inExpr)) {
            let stepExpr = RequireFuncArgExpr(callExpr.args[2], "closed range constructor step")
            let stepLit = (stepExpr as AstLitConstExpr) ??
                throw IllegalStateException("faithful AST2CHIR closed range constructor step is not a literal")
            return stepLit.constNumValue.asInt.`Int64`()
        }
        let rangeExpr = (inExpr as AstRangeExpr) ??
            throw IllegalStateException("faithful AST2CHIR closed range inExpression is not a RangeExpr")
        if (let Some(stepExpr) <- rangeExpr.stepExpr) {
            return stepExpr.constNumValue.asInt.`Int64`()
        }
        return 1
    }

    static func OverloadableExprMayThrowException(expr: AstOverloadableExpr, leftValTy: Type): Bool {
        let mayOverflow = leftValTy.IsInteger() && expr.overflowStrategy == OverflowStrategy.THROWING
        let mayDivZero = (expr.op == AstTokenKind.DIV || expr.op == AstTokenKind.DIV_ASSIGN ||
            expr.op == AstTokenKind.MOD || expr.op == AstTokenKind.MOD_ASSIGN) && leftValTy.IsInteger()
        let mayOverShift = expr.op == AstTokenKind.LSHIFT || expr.op == AstTokenKind.LSHIFT_ASSIGN ||
            expr.op == AstTokenKind.RSHIFT || expr.op == AstTokenKind.RSHIFT_ASSIGN
        let noException = expr.op == AstTokenKind.BITAND || expr.op == AstTokenKind.BITAND_ASSIGN ||
            expr.op == AstTokenKind.BITOR || expr.op == AstTokenKind.BITOR_ASSIGN ||
            expr.op == AstTokenKind.BITXOR || expr.op == AstTokenKind.BITXOR_ASSIGN || expr.op == AstTokenKind.NOT
        return (mayOverflow || mayDivZero || mayOverShift) && !noException
    }

    static func SortExceptionClassTypes(exceptions: ArrayList<ClassType>): Unit {
        var idx: Int64 = 1
        while (idx < exceptions.size) {
            let value = exceptions[idx]
            var insertIdx = idx - 1
            while (insertIdx >= 0 && exceptions[insertIdx].ToString() > value.ToString()) {
                exceptions[insertIdx + 1] = exceptions[insertIdx]
                insertIdx--
            }
            exceptions[insertIdx + 1] = value
            idx++
        }
    }

    static func PrintDebugMessage(isDebug: Bool, node: AstNode): Unit {
        if (!isDebug) {
            return
        }
        let fileStr = " file: " + (if (let Some(file) <- node.curFile) {
            file.fileName
        } else {
            node.begin.fileID.toString()
        })
        let message = "The matchExpr in the" + fileStr + " line:" + node.begin.line.toString() +
            " and the column:" + node.begin.column.toString() + " was optimized by The opt: switchOpt"
        println(message)
    }

    static func GetSourceExprByMatchExpr(matchExpr: AstMatchExpr): SourceExpr {
        return match (matchExpr.sugarKind) {
            case AstSugarKind.QUEST => SourceExpr.QUEST
            case _ => SourceExpr.MATCH_EXPR
        }
    }

    static func IsMatchSource(sourceExpr: SourceExpr): Bool {
        return sourceExpr == SourceExpr.MATCH_EXPR || sourceExpr == SourceExpr.MATCH_CASE
    }

    static func GetRealEnumPattern(pattern: AstPattern): AstEnumPattern {
        CJC_ASSERT(pattern.astKind == ASTKind.VAR_OR_ENUM_PATTERN || pattern.astKind == ASTKind.ENUM_PATTERN)
        if (let Some(varOrEnumPattern) <- (pattern as AstVarOrEnumPattern)) {
            return (RequirePattern(varOrEnumPattern.pattern, "var-or-enum enum pattern") as AstEnumPattern) ??
                throw IllegalStateException("faithful AST2CHIR var-or-enum does not contain enum pattern")
        }
        return (pattern as AstEnumPattern) ??
            throw IllegalStateException("faithful AST2CHIR expected enum pattern")
    }

    static func IsOptimizableEnumPatterns(patterns: ArrayList<AstPattern>): Bool {
        for (pattern in patterns) {
            CJC_ASSERT(pattern.astKind == ASTKind.VAR_OR_ENUM_PATTERN || pattern.astKind == ASTKind.ENUM_PATTERN)
            if (let Some(enumPattern) <- (pattern as AstEnumPattern)) {
                for (subPattern in enumPattern.patterns) {
                    if (subPattern.astKind != ASTKind.WILDCARD_PATTERN) {
                        return false
                    }
                }
            }
        }
        return true
    }

    static func GetEnumPatternID(enumPattern: AstEnumPattern): UInt64 {
        return UInt64(GetEnumCtorId(RequireEnumPatternConstructor(enumPattern)))
    }

    static func WithoutEnumSubPattern(matchExpr: AstMatchExpr): Bool {
        for (curCase in matchExpr.matchCases) {
            for (subPattern in curCase.patterns) {
                if (subPattern.astKind != ASTKind.ENUM_PATTERN) {
                    continue
                }
                let enumPattern = (subPattern as AstEnumPattern) ??
                    throw IllegalStateException("faithful AST2CHIR expected enum pattern")
                if (!enumPattern.patterns.isEmpty()) {
                    return false
                }
            }
        }
        return true
    }

    static func DoesNotHaveEnumSubpattern(letPattern: AstLetPatternDestructor): Bool {
        for (pattern in letPattern.patterns) {
            if (let Some(enumPattern) <- (pattern as AstEnumPattern)) {
                if (!enumPattern.patterns.isEmpty()) {
                    return false
                }
            }
        }
        return true
    }

    static func IsOptimizableTy(ty: AstTy): Bool {
        return ty.IsInteger() || ty.IsRune()
    }

    static func ConstPatternOperatorBase(callExpr: AstCallExpr): AstExpr {
        let member = (RequireExpr(callExpr.baseFunc, "const pattern operator callee") as AstMemberAccess) ??
            throw IllegalStateException("faithful AST2CHIR const pattern operator callee is not MemberAccess")
        return RequireExpr(member.baseExpr, "const pattern operator base")
    }

    static func RequireEnumPatternConstructor(pattern: AstEnumPattern): AstDecl {
        let constructorExpr = RequireExpr(pattern.constructor, "enum pattern constructor")
        if (let Some(target) <- constructorExpr.GetTarget()) {
            return target
        }
        throw IllegalArgumentException("faithful AST2CHIR enum pattern constructor expression has no target")
    }

    static func IsArrayElementPrimitiveForLiteral(ty: Type): Bool {
        if (ty.IsPrimitive() || ty.IsVArray()) {
            return true
        }
        if (ty.IsStructArray()) {
            let args = RequireStructType(ty).GetGenericArgs()
            return !args.isEmpty() && IsArrayElementPrimitiveForLiteral(args[0])
        }
        if (let Some(tupleTy) <- (ty as TupleType)) {
            let elementTys = tupleTy.GetTypeArgs()
            if (elementTys.isEmpty()) {
                return false
            }
            for (elementTy in elementTys) {
                if (!IsArrayElementPrimitiveForLiteral(elementTy)) {
                    return false
                }
            }
            return true
        }
        return false
    }

    static func CallBaseFuncTy(expr: AstCallExpr, calleeDecl: AstFuncDecl): AstFuncTy {
        if (let Some(base) <- expr.baseFunc) {
            if (let Some(baseTy) <- base.GetTy()) {
                if (let Some(funcTy) <- (baseTy as AstFuncTy)) {
                    return funcTy
                }
            }
        }
        if (let Some(declTy) <- calleeDecl.GetTy()) {
            if (let Some(funcTy) <- (declTy as AstFuncTy)) {
                return funcTy
            }
        }
        throw IllegalStateException("faithful AST2CHIR expected function type for call")
    }

    static func IsStaticInit(funcDecl: AstFuncDecl): Bool {
        return funcDecl.TestAttr(AstAttribute.STATIC) && funcDecl.TestAttr(AstAttribute.CONSTRUCTOR) &&
            funcDecl.identifier.Val() == STATIC_INIT_FUNC
    }

    static func IsStructMutFunction(funcDecl: AstFuncDecl): Bool {
        let outerDecl = match (funcDecl.outerDecl) {
            case Some(value) => value
            case None => return false
        }
        if (outerDecl.astKind == ASTKind.STRUCT_DECL) {
            return funcDecl.TestAnyAttr(AstAttribute.CONSTRUCTOR, AstAttribute.MUT)
        }
        if (outerDecl.astKind == ASTKind.EXTEND_DECL) {
            let extendDecl = (outerDecl as AstExtendDecl).getOrThrow()
            if (let Some(extendedType) <- extendDecl.extendedType) {
                if (let Some(astTy) <- extendedType.GetTy()) {
                    if (astTy.IsStruct()) {
                        return funcDecl.TestAnyAttr(AstAttribute.CONSTRUCTOR, AstAttribute.MUT)
                    }
                }
            }
        }
        return false
    }

    static func IsCallingConstructor(expr: AstCallExpr): Bool {
        let resolvedFunction = match (expr.resolvedFunction) {
            case Some(value) => value
            case None => return false
        }
        if (expr.callKind == AstCallKind.CALL_SUPER_FUNCTION) {
            return true
        }
        return resolvedFunction.TestAttr(AstAttribute.CONSTRUCTOR) &&
            !resolvedFunction.TestAttr(AstAttribute.STATIC)
    }

    static func FindGenericReplacement(genericTy: GenericType, genericParams: ArrayList<GenericType>,
        replacements: ArrayList<Type>): Option<Type> {
        var idx: Int64 = 0
        while (idx < genericParams.size && idx < replacements.size) {
            if (genericTy.IsEqual(genericParams[idx])) {
                return Some(replacements[idx])
            }
            idx++
        }
        return None
    }

    static func InheritedChainHasCommon(def: CustomTypeDef): Bool {
        if (def.TestAttr(Attribute.COMMON)) {
            return true
        }
        for (parent in def.GetSuperTypesInCurDef()) {
            if (InheritedChainHasCommon(parent.GetClassDef())) {
                return true
            }
        }
        return false
    }

    static func FuncDeclIsOpen(funcDecl: AstFuncDecl): Bool {
        if (funcDecl.TestAnyAttr(AstAttribute.GENERIC_INSTANTIATED, AstAttribute.PRIMARY_CONSTRUCTOR) ||
            funcDecl.TestAttr(AstAttribute.CONSTRUCTOR) ||
            funcDecl.TestAttr(AstAttribute.FINALIZER)) {
            return false
        }
        let funcHasOpenFlag = funcDecl.TestAnyAttr(AstAttribute.OPEN, AstAttribute.ABSTRACT) ||
            if (let Some(outerDecl) <- funcDecl.outerDecl) {
                outerDecl.astKind == ASTKind.INTERFACE_DECL
            } else {
                false
            }
        let instanceMethodIsOpen = funcHasOpenFlag &&
            (funcDecl.TestAnyAttr(AstAttribute.PUBLIC, AstAttribute.PROTECTED))
        let staticMethodIsOpen = if (let Some(outerDecl) <- funcDecl.outerDecl) {
            outerDecl.IsClassLikeDecl() && funcDecl.TestAttr(AstAttribute.STATIC) && !funcDecl.TestAttr(AstAttribute.PRIVATE)
        } else {
            false
        }
        return instanceMethodIsOpen || staticMethodIsOpen
    }

    static func IsVirtualFuncCall(owner: CustomTypeDef, funcDecl: AstFuncDecl, baseExprIsSuper: Bool): Bool {
        if (baseExprIsSuper) {
            return false
        }
        if (owner.CanBeInherited() && FuncDeclIsOpen(funcDecl)) {
            return true
        }
        let outerOpen = if (let Some(outerDecl) <- funcDecl.outerDecl) {
            outerDecl.IsOpen()
        } else {
            false
        }
        return FuncDeclIsOpen(funcDecl) && outerOpen && InheritedChainHasCommon(owner)
    }

    static func IsThisOrSuperRef(expr: AstExpr): Bool {
        if (let Some(refExpr) <- (expr as AstRefExpr)) {
            return refExpr.isThis || refExpr.isSuper
        }
        return false
    }

    static func IsStructOrClassCtorCall(expr: AstCallExpr, calleeDecl: AstFuncDecl): Bool {
        let _ = expr
        if (!calleeDecl.TestAttr(AstAttribute.CONSTRUCTOR) || calleeDecl.TestAttr(AstAttribute.STATIC)) {
            return false
        }
        if (let Some(outerDecl) <- calleeDecl.outerDecl) {
            return outerDecl.astKind == ASTKind.STRUCT_DECL || outerDecl.astKind == ASTKind.CLASS_DECL
        }
        return false
    }

    static func IsSuperOrThisCall(expr: AstCallExpr): Bool {
        if (expr.callKind == AstCallKind.CALL_SUPER_FUNCTION) {
            return true
        }
        if (let Some(base) <- expr.baseFunc) {
            if (let Some(refExpr) <- (base as AstRefExpr)) {
                return refExpr.isThis
            }
        }
        return false
    }

    static func IsOptionLikeEnumDecl(enumDecl: AstEnumDecl): Bool {
        if (enumDecl.hasEllipsis || enumDecl.constructors.size != 2) {
            return false
        }
        let firstPayloads = EnumCtorPayloadCount(enumDecl.constructors[0])
        let secondPayloads = EnumCtorPayloadCount(enumDecl.constructors[1])
        return (firstPayloads == 0 && secondPayloads == 1) ||
            (firstPayloads == 1 && secondPayloads == 0)
    }

    static func EnumCtorPayloadCount(constructor: AstDecl): Int64 {
        if (let Some(funcDecl) <- (constructor as AstFuncDecl)) {
            if (let Some(ctorTy) <- funcDecl.GetTy()) {
                if (let Some(funcTy) <- (ctorTy as AstFuncTy)) {
                    return funcTy.paramTys.size
                }
            }
        }
        return 0
    }

    static func GetEnumCtorIdByName(enumTy: Type, ctorName: String): Int64 {
        if (let Some(chirEnumTy) <- (enumTy.StripAllRefs() as EnumType)) {
            let ctors = chirEnumTy.GetEnumDef().GetCtors()
            var idx: Int64 = 0
            for (ctor in ctors) {
                if (ctor.name == ctorName) {
                    return idx
                }
                idx++
            }
        }
        return 0
    }

    static func GetEnumCtorId(constructor: AstDecl): Int64 {
        let outer = constructor.outerDecl ??
            throw IllegalStateException("faithful AST2CHIR enum constructor has no outer enum")
        let enumDecl = (outer as AstEnumDecl) ??
            throw IllegalStateException("faithful AST2CHIR enum constructor outer is not enum")
        var idx: Int64 = 0
        for (ctor in enumDecl.constructors) {
            if (refEq(ctor, constructor)) {
                return idx
            }
            idx++
        }
        throw IllegalStateException("faithful AST2CHIR enum constructor not found: ${constructor.identifier.Val()}")
    }

    static func GetSubscriptIndexExprs(subscriptExpr: AstSubscriptExpr): ArrayList<AstExpr> {
        let out = ArrayList<AstExpr>()
        for (indexExpr in subscriptExpr.indexExprs) {
            out.add(indexExpr)
        }
        if (!out.isEmpty()) {
            return out
        }
        if (let Some(desugar) <- subscriptExpr.desugarExpr) {
            if (let Some(callExpr) <- (desugar as AstCallExpr)) {
                for (arg in callExpr.args) {
                    if (let Some(argExpr) <- arg.expr) {
                        out.add(argExpr)
                    }
                }
            }
        }
        return out
    }

    static func FindSubscriptSetter(subscriptExpr: AstSubscriptExpr, rightExpr: AstExpr): Option<AstFuncDecl> {
        if (let Some(desugar) <- subscriptExpr.desugarExpr) {
            if (let Some(callExpr) <- (desugar as AstCallExpr)) {
                if (let Some(baseFunc) <- callExpr.baseFunc) {
                    if (let Some(target) <- baseFunc.GetTarget()) {
                        if (let Some(funcDecl2) <- (target as AstFuncDecl)) {
                            if (IsSubscriptSetterCandidate(funcDecl2, subscriptExpr, rightExpr)) {
                                return Some(funcDecl2)
                            }
                        }
                        if (let Some(owner) <- target.outerDecl) {
                            if (let Some(ownerCandidate) <- FindSubscriptSetterInDecl(owner, subscriptExpr,
                                rightExpr)) {
                                return Some(ownerCandidate)
                            }
                        }
                    }
                }
            }
        }
        if (let Some(baseExpr) <- subscriptExpr.baseExpr) {
            if (let Some(baseDecl) <- AstTy.GetDeclPtrOfTy(baseExpr.GetTy())) {
                if (let Some(baseCandidate) <- FindSubscriptSetterInDecl(baseDecl, subscriptExpr, rightExpr)) {
                    return Some(baseCandidate)
                }
            }
        }
        return None
    }

    static func FindSubscriptSetterInDecl(owner: AstDecl, subscriptExpr: AstSubscriptExpr,
        rightExpr: AstExpr): Option<AstFuncDecl> {
        for (member in owner.GetMemberDecls()) {
            if (let Some(funcDecl) <- (member as AstFuncDecl)) {
                if (IsSubscriptSetterCandidate(funcDecl, subscriptExpr, rightExpr)) {
                    return Some(funcDecl)
                }
            }
        }
        return None
    }

    static func IsSubscriptSetterCandidate(funcDecl: AstFuncDecl, subscriptExpr: AstSubscriptExpr,
        rightExpr: AstExpr): Bool {
        if (funcDecl.identifier.Val() != "[]") {
            return false
        }
        let funcTy = FuncDeclAstFuncTy(funcDecl) ?? return false
        let indexExprs = GetSubscriptIndexExprs(subscriptExpr)
        if (!funcTy.retTy.IsUnit() || funcTy.paramTys.size != indexExprs.size + 1) {
            return false
        }
        var idx: Int64 = 0
        for (indexExpr in indexExprs) {
            let indexTy = indexExpr.GetTy() ?? return false
            if (!AstParamAcceptsArg(funcTy.paramTys[idx], indexTy)) {
                return false
            }
            idx++
        }
        let rhsTy = rightExpr.GetTy() ?? return false
        return AstParamAcceptsArg(funcTy.paramTys[idx], rhsTy)
    }

    static func AstParamAcceptsArg(paramTy: AstTy, argTy: AstTy): Bool {
        return paramTy.IsGeneric() || paramTy.String() == argTy.String()
    }

    static func FuncDeclAstFuncTy(funcDecl: AstFuncDecl): Option<AstFuncTy> {
        if (let Some(declTy) <- funcDecl.GetTy()) {
            if (let Some(funcTy) <- (declTy as AstFuncTy)) {
                return Some(funcTy)
            }
        }
        return None
    }

    static func IsPackageMemberAccess(expr: AstMemberAccess): Bool {
        let _ = expr
        if (let Some(target) <- expr.target) {
            return target.TestAttr(AstAttribute.GLOBAL)
        }
        return false
    }

    static func IsInstanceMember(decl: AstDecl): Bool {
        if (decl.TestAttr(AstAttribute.STATIC)) {
            return false
        }
        if (let Some(outer) <- decl.outerDecl) {
            return outer.IsNominalDecl()
        }
        return false
    }

    static func ShouldInGlobalTable(node: AstNode): Bool {
        if (node.TestAttr(AstAttribute.GLOBAL) && !node.IsNominalDecl()) {
            return true
        }
        if ((node.TestAttr(AstAttribute.STATIC) && node.astKind == ASTKind.VAR_DECL) ||
            node.astKind == ASTKind.FUNC_DECL) {
            if (let Some(decl) <- (node as AstDecl)) {
                if (let Some(outerDecl) <- decl.outerDecl) {
                    if (outerDecl.IsNominalDecl()) {
                        return true
                    }
                }
            }
        }
        return false
    }

    static func UInt64LiteralBitsToInt64(value: UInt64): Int64 {
        if (value <= UInt64(Int64.Max)) {
            return Int64(value)
        }
        return -Int64(UInt64.Max - value) - 1
    }

    static func ToCHIRBinaryOp(op: AstTokenKind): ExprKind {
        return match (op) {
            case AstTokenKind.ADD => ExprKind.ADD
            case AstTokenKind.SUB => ExprKind.SUB
            case AstTokenKind.MUL => ExprKind.MUL
            case AstTokenKind.DIV => ExprKind.DIV
            case AstTokenKind.MOD => ExprKind.MOD
            case AstTokenKind.EXP => ExprKind.EXP
            case AstTokenKind.LSHIFT => ExprKind.LSHIFT
            case AstTokenKind.RSHIFT => ExprKind.RSHIFT
            case AstTokenKind.BITAND => ExprKind.BITAND
            case AstTokenKind.BITOR => ExprKind.BITOR
            case AstTokenKind.BITXOR => ExprKind.BITXOR
            case AstTokenKind.LT => ExprKind.LT
            case AstTokenKind.GT => ExprKind.GT
            case AstTokenKind.LE => ExprKind.LE
            case AstTokenKind.GE => ExprKind.GE
            case AstTokenKind.EQUAL => ExprKind.EQUAL
            case AstTokenKind.NOTEQ => ExprKind.NOTEQUAL
            case AstTokenKind.AND => ExprKind.AND
            case AstTokenKind.OR => ExprKind.OR
            case _ =>
                CJC_ASSERT(false)
                ExprKind.ADD
        }
    }

    static func IsCompoundAssignOp(op: AstTokenKind): Bool {
        return match (op) {
            case AstTokenKind.ADD_ASSIGN => true
            case AstTokenKind.SUB_ASSIGN => true
            case AstTokenKind.MUL_ASSIGN => true
            case AstTokenKind.EXP_ASSIGN => true
            case AstTokenKind.DIV_ASSIGN => true
            case AstTokenKind.MOD_ASSIGN => true
            case AstTokenKind.AND_ASSIGN => true
            case AstTokenKind.OR_ASSIGN => true
            case AstTokenKind.BITAND_ASSIGN => true
            case AstTokenKind.BITOR_ASSIGN => true
            case AstTokenKind.BITXOR_ASSIGN => true
            case AstTokenKind.LSHIFT_ASSIGN => true
            case AstTokenKind.RSHIFT_ASSIGN => true
            case _ => false
        }
    }

    static func ToCHIRCompoundAssignOp(op: AstTokenKind): ExprKind {
        CJC_ASSERT(IsCompoundAssignOp(op))
        return if (op == AstTokenKind.ADD_ASSIGN) {
            ExprKind.ADD
        } else if (op == AstTokenKind.SUB_ASSIGN) {
            ExprKind.SUB
        } else if (op == AstTokenKind.MUL_ASSIGN) {
            ExprKind.MUL
        } else if (op == AstTokenKind.EXP_ASSIGN) {
            ExprKind.EXP
        } else if (op == AstTokenKind.DIV_ASSIGN) {
            ExprKind.DIV
        } else if (op == AstTokenKind.MOD_ASSIGN) {
            ExprKind.MOD
        } else if (op == AstTokenKind.BITAND_ASSIGN) {
            ExprKind.BITAND
        } else if (op == AstTokenKind.BITOR_ASSIGN) {
            ExprKind.BITOR
        } else if (op == AstTokenKind.BITXOR_ASSIGN) {
            ExprKind.BITXOR
        } else if (op == AstTokenKind.LSHIFT_ASSIGN) {
            ExprKind.LSHIFT
        } else {
            CJC_ASSERT(op == AstTokenKind.RSHIFT_ASSIGN)
            ExprKind.RSHIFT
        }
    }

    static func FindMemberTargetInDecl(owner: AstDecl, fieldName: String): Option<AstDecl> {
        if (let Some(classDecl) <- (owner as AstClassDecl)) {
            return FindClassMemberDecl(classDecl, fieldName)
        }
        if (let Some(structDecl) <- (owner as AstStructDecl)) {
            return FindMemberDecl(structDecl.GetMemberDeclPtrs(), fieldName)
        }
        if (let Some(interfaceDecl) <- (owner as AstInterfaceDecl)) {
            return FindMemberDecl(interfaceDecl.GetMemberDeclPtrs(), fieldName)
        }
        if (let Some(enumDecl) <- (owner as AstEnumDecl)) {
            return FindMemberDecl(enumDecl.GetMemberDeclPtrs(), fieldName)
        }
        return None
    }

    static func ResolveMemberTargetFromAstTy(baseTy: AstTy, fieldName: String): Option<AstDecl> {
        if (let Some(classTy) <- (baseTy as AstClassTy)) {
            if (let Some(classDecl) <- classTy.decl) {
                return FindClassMemberDecl(classDecl, fieldName)
            }
            if (let Some(classDecl) <- classTy.declPtr) {
                return FindClassMemberDecl(classDecl, fieldName)
            }
        }
        if (let Some(structTy) <- (baseTy as AstStructTy)) {
            if (let Some(structDecl) <- structTy.decl) {
                return FindMemberDecl(structDecl.GetMemberDeclPtrs(), fieldName)
            }
            if (let Some(structDecl) <- structTy.declPtr) {
                return FindMemberDecl(structDecl.GetMemberDeclPtrs(), fieldName)
            }
        }
        if (let Some(interfaceTy) <- (baseTy as AstInterfaceTy)) {
            if (let Some(interfaceDecl) <- interfaceTy.decl) {
                return FindMemberDecl(interfaceDecl.GetMemberDeclPtrs(), fieldName)
            }
            if (let Some(interfaceDecl) <- interfaceTy.declPtr) {
                return FindMemberDecl(interfaceDecl.GetMemberDeclPtrs(), fieldName)
            }
        }
        if (let Some(enumTy) <- (baseTy as AstEnumTy)) {
            if (let Some(enumDecl) <- enumTy.decl) {
                return FindMemberDecl(enumDecl.GetMemberDeclPtrs(), fieldName)
            }
            if (let Some(enumDecl) <- enumTy.declPtr) {
                return FindMemberDecl(enumDecl.GetMemberDeclPtrs(), fieldName)
            }
        }
        return None
    }

    static func FindClassMemberDecl(classDecl: AstClassDecl, fieldName: String): Option<AstDecl> {
        var current: Option<AstClassDecl> = classDecl
        while (let Some(currentDecl) <- current) {
            if (let Some(found) <- FindMemberDecl(currentDecl.GetMemberDeclPtrs(), fieldName)) {
                return found
            }
            current = currentDecl.GetSuperClassDecl()
        }
        return None
    }

    static func FindMemberDecl(members: ArrayList<AstDecl>, fieldName: String): Option<AstDecl> {
        for (member in members) {
            if (member.identifier.Val() == fieldName) {
                return member
            }
        }
        return None
    }

    static func RequireExpr(value: Option<AstExpr>, name: String): AstExpr {
        return value ?? throw IllegalStateException("faithful AST2CHIR missing ${name}")
    }

    static func RequireBlock(value: Option<AstBlock>, name: String): AstBlock {
        return value ?? throw IllegalStateException("faithful AST2CHIR missing ${name}")
    }

    static func RequireFuncArgExpr(value: AstFuncArg, name: String): AstExpr {
        return value.expr ?? throw IllegalStateException("faithful AST2CHIR missing ${name}")
    }

    static func RequirePattern(value: Option<AstPattern>, name: String): AstPattern {
        return value ?? throw IllegalStateException("faithful AST2CHIR missing ${name}")
    }

    static func RequireStructType(ty: Type): StructType {
        return (ty as StructType) ?? throw IllegalStateException("faithful AST2CHIR expected StructType")
    }

    static func RequireVArrayType(ty: Type): VArrayType {
        return (ty as VArrayType) ?? throw IllegalStateException("faithful AST2CHIR expected VArrayType")
    }

    static func RequireRawArrayType(ty: Type): RawArrayType {
        return (ty as RawArrayType) ?? throw IllegalStateException("faithful AST2CHIR expected RawArrayType")
    }

    static func RequireFuncType(ty: Type): FuncType {
        return (ty as FuncType) ?? throw IllegalStateException("faithful AST2CHIR expected FuncType")
    }

    static func RequireNodeAsFuncDecl(node: AstNode): AstFuncDecl {
        return (node as AstFuncDecl) ?? throw IllegalArgumentException("ASTKind cast failed: FUNC_DECL")
    }

    static func RequireNodeAsMainDecl(node: AstNode): AstMainDecl {
        return (node as AstMainDecl) ?? throw IllegalArgumentException("ASTKind cast failed: MAIN_DECL")
    }

    static func RequireNodeAsVarDecl(node: AstNode): AstVarDecl {
        return (node as AstVarDecl) ?? throw IllegalArgumentException("ASTKind cast failed: VAR_DECL")
    }

    static func RequireNodeAsBlock(node: AstNode): AstBlock {
        return (node as AstBlock) ?? throw IllegalArgumentException("ASTKind cast failed: BLOCK")
    }

    static func RequireNodeAsLitConstExpr(node: AstNode): AstLitConstExpr {
        return (node as AstLitConstExpr) ?? throw IllegalArgumentException("ASTKind cast failed: LIT_CONST_EXPR")
    }

    static func RequireNodeAsRefExpr(node: AstNode): AstRefExpr {
        return (node as AstRefExpr) ?? throw IllegalArgumentException("ASTKind cast failed: REF_EXPR")
    }

    static func RequireNodeAsReturnExpr(node: AstNode): AstReturnExpr {
        return (node as AstReturnExpr) ?? throw IllegalArgumentException("ASTKind cast failed: RETURN_EXPR")
    }

    static func RequireNodeAsBinaryExpr(node: AstNode): AstBinaryExpr {
        return (node as AstBinaryExpr) ?? throw IllegalArgumentException("ASTKind cast failed: BINARY_EXPR")
    }

    static func RequireNodeAsUnaryExpr(node: AstNode): AstUnaryExpr {
        return (node as AstUnaryExpr) ?? throw IllegalArgumentException("ASTKind cast failed: UNARY_EXPR")
    }

    static func RequireNodeAsParenExpr(node: AstNode): AstParenExpr {
        return (node as AstParenExpr) ?? throw IllegalArgumentException("ASTKind cast failed: PAREN_EXPR")
    }

    static func RequireNodeAsCallExpr(node: AstNode): AstCallExpr {
        return (node as AstCallExpr) ?? throw IllegalArgumentException("ASTKind cast failed: CALL_EXPR")
    }

    static func RequireNodeAsIfExpr(node: AstNode): AstIfExpr {
        return (node as AstIfExpr) ??
            throw IllegalArgumentException("ASTKind cast failed: IF_EXPR")
    }

    static func RequireNodeAsAssignExpr(node: AstNode): AstAssignExpr {
        return (node as AstAssignExpr) ?? throw IllegalArgumentException("ASTKind cast failed: ASSIGN_EXPR")
    }

    static func RequireNodeAsMemberAccess(node: AstNode): AstMemberAccess {
        return (node as AstMemberAccess) ?? throw IllegalArgumentException("ASTKind cast failed: MEMBER_ACCESS")
    }

    static func RequireNodeAsWhileExpr(node: AstNode): AstWhileExpr {
        return (node as AstWhileExpr) ?? throw IllegalArgumentException("ASTKind cast failed: WHILE_EXPR")
    }

    static func RequireNodeAsDoWhileExpr(node: AstNode): AstDoWhileExpr {
        return (node as AstDoWhileExpr) ?? throw IllegalArgumentException("ASTKind cast failed: DO_WHILE_EXPR")
    }

    static func RequireNodeAsForInExpr(node: AstNode): AstForInExpr {
        return (node as AstForInExpr) ?? throw IllegalArgumentException("ASTKind cast failed: FOR_IN_EXPR")
    }

    static func RequireNodeAsJumpExpr(node: AstNode): AstJumpExpr {
        return (node as AstJumpExpr) ?? throw IllegalArgumentException("ASTKind cast failed: JUMP_EXPR")
    }

    static func RequireNodeAsLambdaExpr(node: AstNode): AstLambdaExpr {
        return (node as AstLambdaExpr) ?? throw IllegalArgumentException("ASTKind cast failed: LAMBDA_EXPR")
    }

    static func RequireNodeAsMatchExpr(node: AstNode): AstMatchExpr {
        return (node as AstMatchExpr) ?? throw IllegalArgumentException("ASTKind cast failed: MATCH_EXPR")
    }

    static func RequireNodeAsTryExpr(node: AstNode): AstTryExpr {
        return (node as AstTryExpr) ?? throw IllegalArgumentException("ASTKind cast failed: TRY_EXPR")
    }

    static func RequireNodeAsThrowExpr(node: AstNode): AstThrowExpr {
        return (node as AstThrowExpr) ?? throw IllegalArgumentException("ASTKind cast failed: THROW_EXPR")
    }

    static func RequireNodeAsArrayLit(node: AstNode): AstArrayLit {
        return (node as AstArrayLit) ?? throw IllegalArgumentException("ASTKind cast failed: ARRAY_LIT")
    }

    static func RequireNodeAsArrayExpr(node: AstNode): AstArrayExpr {
        return (node as AstArrayExpr) ?? throw IllegalArgumentException("ASTKind cast failed: ARRAY_EXPR")
    }

    static func RequireNodeAsTupleLit(node: AstNode): AstTupleLit {
        return (node as AstTupleLit) ?? throw IllegalArgumentException("ASTKind cast failed: TUPLE_LIT")
    }

    static func RequireNodeAsSubscriptExpr(node: AstNode): AstSubscriptExpr {
        return (node as AstSubscriptExpr) ?? throw IllegalArgumentException("ASTKind cast failed: SUBSCRIPT_EXPR")
    }

    static func RequireNodeAsTypeConvExpr(node: AstNode): AstTypeConvExpr {
        return (node as AstTypeConvExpr) ?? throw IllegalArgumentException("ASTKind cast failed: TYPE_CONV_EXPR")
    }

    static func RequireNodeAsVarWithPatternDecl(node: AstNode): AstVarWithPatternDecl {
        return (node as AstVarWithPatternDecl) ??
            throw IllegalArgumentException("ASTKind cast failed: VAR_WITH_PATTERN_DECL")
    }

    static func RequireNodeAsPointerExpr(node: AstNode): AstPointerExpr {
        return (node as AstPointerExpr) ?? throw IllegalArgumentException("ASTKind cast failed: POINTER_EXPR")
    }

    static func RequireNodeAsSpawnExpr(node: AstNode): AstSpawnExpr {
        return (node as AstSpawnExpr) ?? throw IllegalArgumentException("ASTKind cast failed: SPAWN_EXPR")
    }
}
