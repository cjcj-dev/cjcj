package cjcj::chir.translate

import cjcj::chir.*
import std.collection.*
import cjcj::utils.OverflowStrategy
import cjcj::ast.ASTMode
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.CallExpr as AstCallExpr
import cjcj::ast.EnumDecl as AstEnumDecl
import cjcj::ast.FuncDecl as AstFuncDecl
import cjcj::ast.NameReferenceExpr as AstNameReferenceExpr
import cjcj::ast.Node as AstNode
import cjcj::ast.Ty as AstTy
import cjcj::ast.TypeConvExpr as AstTypeConvExpr

extend Translator {
    internal func ResolveType(ty: AstTy): AstTy {
        if (!ty.MayNeedInstantiation()) { return ty }
        let mapping = subst ?? return ty
        if (mapping.IsEmpty()) { return ty }
        let cache = resolvedTypes ?? HashMap<Int64, AstTy>()
        if (let Some(value) <- cache.get(ty.objectId)) { return value }
        let value = mono.getOrThrow().manager.GetInstantiatedTy(ty, mapping)
        cache[ty.objectId] = value
        resolvedTypes = cache
        return value
    }

    internal func TranslateType(ty: AstTy): ChirTypeId { chirTy.TranslateType(ResolveType(ty)) }

    internal func TranslateType(ty: AstTy, mode: ASTMode): ChirTypeId { chirTy.TranslateType(ResolveType(ty), mode) }

    internal func TranslateType(node: AstNode): ChirTypeId {
        chirTy.TranslateResolvedType(node, RequireAstTy(node))
    }

    public func Visit(expr: AstTypeConvExpr): Option<IrVal> {
        let loc = TranslateLocation(expr)
        let resultTy = TranslateType(expr)
        let operandExpr = TranslatorAST.RequireExpr(expr.expr, "type conversion operand")
        let operand = TranslateExprArg(operandExpr)
        let sourceTy = RequireAstTy(operandExpr)
        let targetTy = RequireAstTy(expr)
        if (sourceTy.IsFunc() || sourceTy.IsTuple()) {
            return CreateWrappedTypeCast(loc, resultTy, operand, CurrentBlock())
        }
        let overflowStrategy = EffectiveOverflow(expr)
        let mayHaveException = !(targetTy.IsInteger() && overflowStrategy != OverflowStrategy.THROWING)
        if (let Some(errorBlock) <- CurrentTryCatchBlock() && mayHaveException) {
            let successBlock = CreateBlock()
            let typeCast = emit.CreateTryNumericCast(resultTy, operand, successBlock, errorBlock,
                CurrentBlock())
            SetExpressionLocation(typeCast, loc)
            currentBlock = successBlock
            return typeCast
        }
        let typeCast = emit.CreateNumericCast(resultTy, operand, CurrentBlock(),
            overflowStrategy: overflowStrategy)
        SetExpressionLocation(typeCast, loc)
        return typeCast
    }

    internal func TranslateFuncInstArgs(expr: AstCallExpr, calleeDecl: AstFuncDecl): ArrayList<ChirTypeId> {
        let out = ArrayList<ChirTypeId>()
        if (calleeDecl.TestAttr(AstAttribute.CONSTRUCTOR)) {
            return out
        }
        if (let Some(base) <- expr.baseFunc) {
            if (let Some(nameRef) <- (base as AstNameReferenceExpr)) {
                for (instTy in nameRef.instTys) {
                    out.add(TranslateType(instTy))
                }
            }
        }
        if (out.isEmpty() && calleeDecl.TestAttr(AstAttribute.GENERIC)) {
            // Sema can leave instTys empty for an inferred variadic call while
            // retaining the instantiated signature on the call base.
            let declared = TranslatorAST.RequireFuncType(pool, TranslateType(calleeDecl))
            let instantiated = TranslatorAST.RequireFuncType(pool, TranslateType(TranslatorAST.CallBaseFuncTy(expr, calleeDecl)))
            let mapping = HashMap<ChirTypeId, ChirTypeId>()
            let matched = ArenaOptBind(pool, declared, instantiated, mapping)
            if (matched) {
                for (param in TranslateFuncGenericParams(calleeDecl)) {
                    out.add(mapping.get(param) ?? return ArrayList<ChirTypeId>())
                }
            }
        }
        return out
    }

    internal func TranslateFuncGenericParams(calleeDecl: AstFuncDecl): ArrayList<ChirTypeId> {
        let out = ArrayList<ChirTypeId>()
        if (let Some(generic) <- calleeDecl.GetGeneric()) {
            for (param in generic.typeParameters) {
                if (let Some(paramTy) <- param.GetTy()) {
                    let genericTy = TranslateType(paramTy)
                    if (IsGeneric(pool, genericTy)) { out.add(genericTy) }
                }
            }
        }
        if (out.isEmpty() && calleeDecl.TestAttr(AstAttribute.ENUM_CONSTRUCTOR)) {
            if (let Some(outer) <- calleeDecl.outerDecl) {
                if (let Some(enumDecl) <- (outer as AstEnumDecl)) {
                    if (let Some(generic) <- enumDecl.generic) {
                        for (param in generic.typeParameters) {
                            if (let Some(paramTy) <- param.GetTy()) {
                                let genericTy = TranslateType(paramTy)
                                if (IsGeneric(pool, genericTy)) { out.add(genericTy) }
                            }
                        }
                    }
                }
            }
        }
        return out
    }

    internal func SubstituteGenericType(ty: ChirTypeId, genericParams: ArrayList<ChirTypeId>,
        replacements: ArrayList<ChirTypeId>): ChirTypeId {
        if (genericParams.isEmpty() || replacements.isEmpty()) {
            return ty
        }
        let bindings = HashMap<ChirTypeId, ChirTypeId>()
        for (i in 0..min(genericParams.size, replacements.size)) {
            bindings[genericParams[i]] = replacements[i]
        }
        return ArenaOptSubstitute(pool, ty, bindings)
    }

    internal func RequireRefBaseType(value: IrVal): ChirTypeId {
        let ty = value.ty
        if (IsRef(pool, ty)) {
            return StripRef(pool, ty)
        }
        throw IllegalStateException("faithful AST2CHIR expected ref left value, got ${ArenaTypeName(pool, ty)}")
    }

    internal func CastValueIfNeeded(value: IrVal, expectedTy: ChirTypeId): IrVal {
        let valueTy = value.ty
        if (ArenaOptSameType(pool, valueTy, expectedTy)) {
            return value
        }
        return emit.CreateClassStaticCast(expectedTy, value, CurrentBlock())
    }

    internal func CoerceValueForExpectedType(value: IrVal, expectedTy: ChirTypeId): IrVal {
        let valueTy = value.ty
        if (ArenaOptSameType(pool, valueTy, expectedTy)) {
            return value
        }
        if (IsGenericRelated(pool, expectedTy) && !IsGenericRelated(pool, valueTy)) {
            return emit.CreateCastToGeneric(expectedTy, value, CurrentBlock())
        }
        if (IsRef(pool, valueTy)) {
            if (ArenaOptSameType(pool, StripRef(pool, valueTy), expectedTy)) {
                return Load(expectedTy, value, CurrentBlock())
            }
        }
        if (IsRef(pool, expectedTy)) {
            if (ArenaOptSameType(pool, valueTy, StripRef(pool, expectedTy))) {
                let slot = emit.CreateAllocate(expectedTy, valueTy, CurrentBlock())
                emit.CreateStore(value, slot, CurrentBlock())
                return slot
            }
        }
        return emit.CreateClassStaticCast(expectedTy, value, CurrentBlock())
    }

    internal func TypeCastOrBoxIfNeeded(value: IrVal, expectedTy: ChirTypeId, loc: DebugLocation,
        needCheck!: Bool = true): IrVal {
        return emit.CastOrBox(value, expectedTy, CurrentBlock(), loc, needCheck: needCheck)
    }
}
