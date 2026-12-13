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

    internal func TranslateType(ty: AstTy): Type { chirTy.TranslateType(ResolveType(ty)) }

    internal func TranslateType(ty: AstTy, mode: ASTMode): Type { chirTy.TranslateType(ResolveType(ty), mode) }

    internal func TranslateType(node: AstNode): Type {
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

    internal func TranslateFuncInstArgs(expr: AstCallExpr, calleeDecl: AstFuncDecl): ArrayList<Type> {
        let out = ArrayList<Type>()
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
            let declared = TranslatorAST.RequireFuncType(TranslateType(calleeDecl))
            let instantiated = TranslatorAST.RequireFuncType(TranslateType(TranslatorAST.CallBaseFuncTy(expr, calleeDecl)))
            let (matched, mapping) = declared.CalculateGenericTyMapping(instantiated)
            if (matched) {
                for (param in TranslateFuncGenericParams(calleeDecl)) {
                    out.add(mapping.get(param) ?? return ArrayList<Type>())
                }
            }
        }
        return out
    }

    internal func TranslateFuncGenericParams(calleeDecl: AstFuncDecl): ArrayList<GenericType> {
        let out = ArrayList<GenericType>()
        if (let Some(generic) <- calleeDecl.GetGeneric()) {
            for (param in generic.typeParameters) {
                if (let Some(paramTy) <- param.GetTy()) {
                    if (let Some(genericTy) <- (TranslateType(paramTy) as GenericType)) {
                        out.add(genericTy)
                    }
                }
            }
        }
        if (out.isEmpty() && calleeDecl.TestAttr(AstAttribute.ENUM_CONSTRUCTOR)) {
            if (let Some(outer) <- calleeDecl.outerDecl) {
                if (let Some(enumDecl) <- (outer as AstEnumDecl)) {
                    if (let Some(generic) <- enumDecl.generic) {
                        for (param in generic.typeParameters) {
                            if (let Some(paramTy) <- param.GetTy()) {
                                if (let Some(genericTy) <- (TranslateType(paramTy) as GenericType)) {
                                    out.add(genericTy)
                                }
                            }
                        }
                    }
                }
            }
        }
        return out
    }

    internal func SubstituteGenericType(ty: Type, genericParams: ArrayList<GenericType>,
        replacements: ArrayList<Type>): Type {
        if (genericParams.isEmpty() || replacements.isEmpty()) {
            return ty
        }
        if (let Some(genericTy) <- (ty as GenericType)) {
            if (let Some(replacement) <- TranslatorAST.FindGenericReplacement(genericTy, genericParams, replacements)) {
                return replacement
            }
            return ty
        }
        if (let Some(refTy) <- (ty as RefType)) {
            return builder.context.GetRefTy(SubstituteGenericType(refTy.GetBaseType(), genericParams, replacements))
        }
        if (let Some(rawArrayTy) <- (ty as RawArrayType)) {
            return builder.context.GetRawArrayTy(SubstituteGenericType(rawArrayTy.GetElementType(), genericParams, replacements),
                dims: rawArrayTy.GetDims())
        }
        if (let Some(varrayTy) <- (ty as VArrayType)) {
            return builder.context.GetVArrayTy(SubstituteGenericType(varrayTy.GetElementType(), genericParams, replacements),
                varrayTy.size)
        }
        if (let Some(pointerTy) <- (ty as CPointerType)) {
            return builder.context.GetCPointerTy(SubstituteGenericType(pointerTy.GetElementType(), genericParams, replacements))
        }
        if (let Some(boxTy) <- (ty as BoxType)) {
            return builder.context.GetBoxTy(SubstituteGenericType(boxTy.GetBaseType(), genericParams, replacements))
        }
        if (let Some(tupleTy) <- (ty as TupleType)) {
            return builder.context.GetTupleTy(SubstituteGenericTypeArgs(tupleTy.GetTypeArgs(), genericParams, replacements))
        }
        if (let Some(funcTy) <- (ty as FuncType)) {
            let params = SubstituteGenericTypeArgs(funcTy.GetParamTypes(), genericParams, replacements)
            let retTy = SubstituteGenericType(funcTy.GetReturnType(), genericParams, replacements)
            return builder.context.GetFuncTy(params, retTy, hasVarLenParam: funcTy.HasVarArg(), isCFunc: funcTy.IsCFunc())
        }
        if (let Some(structTy) <- (ty as StructType)) {
            return builder.context.GetStructTy(structTy.GetStructDef(),
                SubstituteGenericTypeArgs(structTy.GetGenericArgs(), genericParams, replacements))
        }
        if (let Some(classTy) <- (ty as ClassType)) {
            return builder.context.GetClassTy(classTy.GetClassDef(),
                SubstituteGenericTypeArgs(classTy.GetGenericArgs(), genericParams, replacements))
        }
        if (let Some(enumTy) <- (ty as EnumType)) {
            return builder.context.GetEnumTy(enumTy.GetEnumDef(),
                SubstituteGenericTypeArgs(enumTy.GetGenericArgs(), genericParams, replacements))
        }
        return ty
    }

    private func SubstituteGenericTypeArgs(args: ArrayList<Type>, genericParams: ArrayList<GenericType>,
        replacements: ArrayList<Type>): ArrayList<Type> {
        let out = ArrayList<Type>()
        for (arg in args) {
            out.add(SubstituteGenericType(arg, genericParams, replacements))
        }
        return out
    }

    internal func RequireRefBaseType(value: IrVal): Type {
        let ty = value.ty
        if (let Some(refTy) <- (ty as RefType)) {
            return refTy.GetBaseType()
        }
        throw IllegalStateException("faithful AST2CHIR expected ref left value, got ${ty.ToString()}")
    }

    internal func CastValueIfNeeded(value: IrVal, expectedTy: Type): IrVal {
        let valueTy = value.ty
        if (valueTy.IsEqual(expectedTy)) {
            return value
        }
        return emit.CreateClassStaticCast(expectedTy, value, CurrentBlock())
    }

    internal func CoerceValueForExpectedType(value: IrVal, expectedTy: Type): IrVal {
        let valueTy = value.ty
        if (valueTy.IsEqual(expectedTy)) {
            return value
        }
        if (expectedTy.IsGenericRelated() && !valueTy.IsGenericRelated()) {
            return emit.CreateCastToGeneric(expectedTy, value, CurrentBlock())
        }
        if (let Some(refTy) <- (valueTy as RefType)) {
            if (refTy.GetBaseType().IsEqual(expectedTy)) {
                return Load(expectedTy, value, CurrentBlock())
            }
        }
        if (let Some(expectedRefTy) <- (expectedTy as RefType)) {
            if (valueTy.IsEqual(expectedRefTy.GetBaseType())) {
                let slot = emit.CreateAllocate(expectedTy, valueTy, CurrentBlock())
                emit.CreateStore(value, slot, CurrentBlock())
                return slot
            }
        }
        return emit.CreateClassStaticCast(expectedTy, value, CurrentBlock())
    }

    internal func TypeCastOrBoxIfNeeded(value: IrVal, expectedTy: Type, loc: DebugLocation,
        needCheck!: Bool = true): IrVal {
        return emit.CastOrBox(value, expectedTy, CurrentBlock(), loc, needCheck: needCheck)
    }
}
