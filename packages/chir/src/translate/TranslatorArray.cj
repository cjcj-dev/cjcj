package cjcj::chir.translate

import cjcj::chir.*
import std.collection.*
import cjcj::utils.CJC_ASSERT
import cjcj::ast.ArrayExpr as AstArrayExpr
import cjcj::ast.ArrayLit as AstArrayLit
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.Expr as AstExpr
import cjcj::ast.SubscriptExpr as AstSubscriptExpr
import cjcj::ast.TupleLit as AstTupleLit
import cjcj::ast.TupleTy as AstTupleTy

extend Translator {
    public func Visit(expr: AstArrayLit): Option<IrVal> {
        let arrayTy = TranslateType(expr)
        if (arrayTy.IsVArray()) {
            let varrayTy = TranslatorAST.RequireVArrayType(arrayTy)
            let elements = ArrayList<IrVal>()
            for (child in expr.children) {
                let element = TranslateExprArg(child, varrayTy.GetElementType())
                elements.add(element)
            }
            return emit.CreateVArray(arrayTy, elements.toArray(), CurrentBlock())
        }
        if (arrayTy.IsStructArray()) {
            return TranslateStructArray(expr, TranslatorAST.RequireStructType(arrayTy))
        }
        CJC_ASSERT(false)
        return None
    }

    public func Visit(expr: AstArrayExpr): Option<IrVal> {
        let arrayTy = TranslateType(expr)
        if (expr.isValueArray) {
            CJC_ASSERT(expr.args.size == 1)
            CJC_ASSERT(!arrayTy.GetTypeArgs().isEmpty())
            return TranslateVArray(expr, TranslatorAST.RequireVArrayType(arrayTy))
        }
        let rawArrayTy = TranslatorAST.RequireRawArrayType(arrayTy.StripAllRefs())
        if (expr.args.isEmpty()) {
            let sizeValue = emit.CreateConstant(builder.context.GetInt64Ty(), IntLiteral(0),
                CurrentBlock())
            let rawArrayRef = TryCreate(CurrentBlock(), TranslateLocation(expr), arrayTy,
                rawArrayTy.GetElementType(), sizeValue)
            emit.CreateRawArrayLiteralInit(builder.context.GetUnitTy(), rawArrayRef, ArrayList<IrVal>().toArray(),
                CurrentBlock())
            return rawArrayRef
        }
        if (expr.args.size == 1) {
            return TranslateRawArrayByCollection(expr, arrayTy, rawArrayTy)
        }
        CJC_ASSERT(expr.args.size == 2)
        if (expr.initFunc.isNone()) {
            let sizeValue = Translator.TranslateASTNode(TranslatorAST.RequireFuncArgExpr(expr.args[0], "RawArray size"), this) ??
                throw IllegalStateException("faithful AST2CHIR RawArray size produced no value")
            let initValue = Translator.TranslateASTNode(TranslatorAST.RequireFuncArgExpr(expr.args[1], "RawArray init value"), this) ??
                throw IllegalStateException("faithful AST2CHIR RawArray init value produced no value")
            let rawArrayRef = TryCreate(CurrentBlock(), TranslateLocation(expr), arrayTy,
                rawArrayTy.GetElementType(), sizeValue)
            emit.CreateRawArrayInitByValue(builder.context.GetUnitTy(), rawArrayRef, sizeValue, initValue,
                CurrentBlock())
            return rawArrayRef
        }
        return TranslateRawArrayByLambda(expr, arrayTy, rawArrayTy)
    }

    public func Visit(expr: AstTupleLit): Option<IrVal> {
        let values = ArrayList<IrVal>()
        let tupleType = (RequireAstTy(expr) as AstTupleTy).getOrThrow()
        var idx: Int64 = 0
        while (idx < expr.children.size) {
            let value = TranslateExprArg(expr.children[idx], TranslateType(tupleType.typeArgs[idx], expr.resolvedMode))
            values.add(value)
            idx++
        }
        let tuple = emit.CreateTuple(TranslateType(expr), values.toArray(), CurrentBlock())
        SetExpressionLocation(tuple, TranslateLocation(expr))
        return tuple
    }

    public func Visit(expr: AstSubscriptExpr): Option<IrVal> {
        if (expr.indexExprs.size != 1) {
            throw IllegalArgumentException("faithful AST2CHIR SubscriptExpr expects exactly one index")
        }
        if (expr.isTupleAccess) {
            return TranslateTupleAccess(expr)
        }
        if (expr.IsVArrayAccess()) {
            return TranslateVArrayAccess(expr)
        }
        CJC_ASSERT(false)
        return None
    }

    private func TranslateVArray(expr: AstArrayExpr, arrayTy: VArrayType): IrVal {
        if (expr.args.size != 1) {
            throw IllegalArgumentException("faithful AST2CHIR VArray expression expects one argument")
        }
        let sizeValue = emit.CreateConstant(builder.context.GetInt64Ty(), IntLiteral(Int64(arrayTy.size)),
            CurrentBlock())
        let argValue = TranslateExprArg(TranslatorAST.RequireFuncArgExpr(expr.args[0], "VArray init argument"))
        let argTy = argValue.ty
        if (expr.args[0].name.Empty() && argTy.IsFunc()) {
            let nullItem = emit.CreateConstant(arrayTy.GetElementType(), NullLiteral(), CurrentBlock())
            return emit.CreateVArrayBuilder(arrayTy, sizeValue, nullItem, argValue, CurrentBlock())
        }
        let fnParamTys = ArrayList<Type>()
        fnParamTys.add(builder.context.GetInt64Ty())
        let nullFnTy = builder.context.GetFuncTy(fnParamTys, arrayTy.GetElementType())
        let nullFn = emit.CreateConstant(nullFnTy, NullLiteral(), CurrentBlock())
        return emit.CreateVArrayBuilder(arrayTy, sizeValue, argValue, nullFn, CurrentBlock())
    }

    private func TranslateStructArray(expr: AstArrayLit, arrayTy: StructType): IrVal {
        let genericArgs = arrayTy.GetGenericArgs()
        if (genericArgs.isEmpty()) {
            throw IllegalStateException("faithful AST2CHIR std.core.Array type has no element type")
        }
        let elementTy = genericArgs[0]
        let elementSize = emit.CreateConstant(builder.context.GetInt64Ty(),
            IntLiteral(Int64(expr.children.size)), CurrentBlock())
        let rawArrayTy = builder.context.GetRawArrayTy(elementTy)
        let rawArrayRefTy = builder.context.GetRefTy(rawArrayTy)
        let rawArrayRef = RequireResult(TryCreate(CurrentBlock(), TranslateLocation(expr), rawArrayRefTy,
            elementTy, elementSize))
        if (TranslatorAST.IsArrayElementPrimitiveForLiteral(elementTy)) {
            let elements = ArrayList<IrVal>()
            for (child in expr.children) {
                let element = TranslateExprArg(child, elementTy)
                if (child.TestAttr(AstAttribute.NO_REFLECT_INFO)) {
                    AppendAttrs(element.id, ArenaAttr(Attribute.NO_REFLECT_INFO), 0)
                }
                elements.add(element)
            }
            emit.CreateRawArrayLiteralInit(builder.context.GetUnitTy(), rawArrayRef, elements.toArray(), CurrentBlock())
        } else {
            var idx: Int64 = 0
            for (child in expr.children) {
                let element = TranslateExprArg(child, elementTy, deref: false)
                if (child.TestAttr(AstAttribute.NO_REFLECT_INFO)) {
                    AppendAttrs(element.id, ArenaAttr(Attribute.NO_REFLECT_INFO), 0)
                }
                let path = ArrayList<UInt64>()
                path.add(UInt64(idx))
                emit.CreateStoreElementRef(element, rawArrayRef, path.toArray(), CurrentBlock())
                idx++
            }
        }
        let initFunc = expr.initFunc ??
            throw IllegalStateException("faithful AST2CHIR std.core.Array literal missing initFunc")
        let resultRefTy = builder.context.GetRefTy(arrayTy)
        let result = emit.CreateAllocate(resultRefTy, arrayTy, CurrentBlock())
        let startIndex = emit.CreateConstant(builder.context.GetInt64Ty(), IntLiteral(0),
            CurrentBlock())
        let args = ArrayList<IrVal>()
        args.add(result)
        args.add(rawArrayRef)
        args.add(startIndex)
        args.add(elementSize)
        let initFnTy = builder.context.GetFuncTy(TypesFromValues(args), builder.context.GetUnitTy())
        let thisTy = result.ty
        let _ = CreateAndAppendApplyCallFromArray(ArrayCallee(expr, initFunc)[0],
            Call(args: args, thisType: thisTy), initFnTy, expr)
        return Load(arrayTy, result, CurrentBlock())
    }

    private func CreateAndAppendApplyCallFromArray(callee: IrVal, callContext: ArenaCallContext,
        instFuncTy: FuncType, array: AstExpr): IrVal {
        let funcCall = TryCreate(CurrentBlock(), instFuncTy.GetReturnType(), callee, callContext)
        SetExpressionLocation(funcCall, TranslateLocation(array))
        return funcCall
    }

    internal func TryCreate(parent: BlockId, loc: DebugLocation, resultTy: Type, elementTy: Type,
        size: IrVal): IrVal {
        if (let Some(errorBlock) <- CurrentTryCatchBlock()) {
            let successBlock = CreateBlock()
            let term = emit.CreateTryRawArrayAllocate(resultTy, elementTy, size, successBlock, errorBlock,
                parent)
            SetExpressionLocation(term, loc)
            currentBlock = successBlock
            return term
        }
        let rawArrayAllocate = emit.CreateRawArrayAllocate(resultTy, elementTy, size, parent)
        SetExpressionLocation(rawArrayAllocate, loc)
        return rawArrayAllocate
    }

    internal func TryCreate(parent: BlockId, resultTy: Type, callee: IrVal,
        callContext: ArenaCallContext): IrVal {
        if (let Some(errorBlock) <- CurrentTryCatchBlock()) {
            let successBlock = CreateBlock()
            let term = emit.CreateTryApply(resultTy, callee, callContext, successBlock, errorBlock, parent)
            currentBlock = successBlock
            return term
        }
        return emit.CreateApply(resultTy, callee, callContext, parent)
    }

    private func TranslateRawArrayByCollection(expr: AstArrayExpr, arrayTy: Type, rawArrayTy: RawArrayType): IrVal {
        let collection = Translator.TranslateASTNode(TranslatorAST.RequireFuncArgExpr(expr.args[0], "RawArray collection"), this) ??
            throw IllegalStateException("faithful AST2CHIR RawArray collection produced no value")
        let collectionTy = collection.ty
        let sizeTy = builder.context.GetInt64Ty()
        let originalObjType = ExactCollectionSizeReceiverType(collectionTy)
        let sizeFuncParamTys = ArrayList<Type>()
        sizeFuncParamTys.add(originalObjType)
        let sizeFuncTy = builder.context.GetFuncTy(sizeFuncParamTys, sizeTy)
        let funcInstTypeArgs = ArrayList<Type>()
        let sizeFunc = collectionTy.StripAllRefs().GetExpectedFunc("$sizeget", sizeFuncTy, false,
            funcInstTypeArgs, builder, true) ??
            throw IllegalStateException("RawArray collection $sizeget method is not available")
        let invokeCtx = ArenaInvokeContext(External(sizeFunc), collection,
            ArenaCallContext(thisType: collectionTy.StripAllRefs()))
        let sizeValue = CreateInvokeMaybeWithException(sizeTy, invokeCtx)

        let rawArrayRef = TryCreate(CurrentBlock(), TranslateLocation(expr), arrayTy,
            rawArrayTy.GetElementType(), sizeValue)
        let initFunc = expr.initFunc ??
            throw IllegalStateException("faithful AST2CHIR RawArray(collection) missing initFunc")
        let args = ArrayList<IrVal>()
        args.add(rawArrayRef)
        args.add(collection)
        let instTypeArgs = ArrayList<Type>()
        let (helper, specialized) = ArrayCallee(expr, initFunc)
        if (!specialized && initFunc.TestAttr(AstAttribute.GENERIC)) {
            instTypeArgs.add(rawArrayTy.GetElementType())
        }
        let initFnTy = builder.context.GetFuncTy(TypesFromValues(args), arrayTy)
        let _ = CreateApplyMaybeWithException(initFnTy.GetReturnType(), helper,
            Call(args: args, instTypeArgs: instTypeArgs, thisType: None))
        return rawArrayRef
    }

    private func TranslateRawArrayByLambda(expr: AstArrayExpr, arrayTy: Type, rawArrayTy: RawArrayType): IrVal {
        let sizeValue = Translator.TranslateASTNode(TranslatorAST.RequireFuncArgExpr(expr.args[0], "RawArray lambda size"), this) ??
            throw IllegalStateException("faithful AST2CHIR RawArray lambda size produced no value")
        let rawArrayRef = TryCreate(CurrentBlock(), TranslateLocation(expr), arrayTy,
            rawArrayTy.GetElementType(), sizeValue)
        let userInitFn = Translator.TranslateASTNode(TranslatorAST.RequireFuncArgExpr(expr.args[1], "RawArray lambda init"), this) ??
            throw IllegalStateException("faithful AST2CHIR RawArray lambda init produced no value")
        let initFunc = expr.initFunc ??
            throw IllegalStateException("faithful AST2CHIR RawArray(size, initFunc) missing initFunc")
        let args = ArrayList<IrVal>()
        args.add(rawArrayRef)
        args.add(userInitFn)
        let instTypeArgs = ArrayList<Type>()
        let (helper, specialized) = ArrayCallee(expr, initFunc)
        if (!specialized && initFunc.TestAttr(AstAttribute.GENERIC)) {
            for (ty in rawArrayTy.GetTypeArgs()) {
                instTypeArgs.add(ty)
            }
        }
        let initFnTy = builder.context.GetFuncTy(TypesFromValues(args), arrayTy)
        let _ = CreateApplyMaybeWithException(initFnTy.GetReturnType(), helper,
            Call(args: args, instTypeArgs: instTypeArgs, thisType: None))
        return rawArrayRef
    }

    private func ExactCollectionSizeReceiverType(collectionTy: Type): Type {
        let strippedTy = collectionTy.StripAllRefs()
        if (let Some(customTy) <- (strippedTy as CustomType)) {
            if (let Some(defTy) <- customTy.GetCustomTypeDef().GetType()) {
                return builder.context.GetRefTy(defTy)
            }
        }
        return collectionTy
    }

    private func TypesFromValues(values: ArrayList<IrVal>): ArrayList<Type> {
        let out = ArrayList<Type>()
        for (value in values) {
            out.add(value.ty)
        }
        return out
    }

    private func TranslateTupleAccess(expr: AstSubscriptExpr): IrVal {
        let loc = TranslateLocation(expr)
        let path = ArrayList<UInt64>()
        var baseExpr: Option<AstExpr> = None
        var current: Option<AstSubscriptExpr> = expr
        while (let Some(subscript) <- current) {
            if (!subscript.isTupleAccess) {
                break
            }
            if (subscript.indexExprs.size != 1) {
                throw IllegalArgumentException("faithful AST2CHIR tuple access expects one index")
            }
            path.add(subscript.indexExprs[0].constNumValue.asInt.Uint64(), at: 0)
            baseExpr = subscript.baseExpr
            current = if (let Some(base) <- subscript.baseExpr) { base as AstSubscriptExpr } else { None }
        }
        let base = TranslateExprArg(TranslatorAST.RequireExpr(baseExpr, "tuple access base"))
        let baseValue = GetDerefedValue(base, loc)
        let field = emit.CreateField(TranslateType(expr), baseValue, path.toArray(), CurrentBlock())
        SetExpressionLocation(field, loc)
        if (expr.TestAttr(AstAttribute.IMPLICIT_ADD)) {
            SetSkipCheck(field, SkipKind.SKIP_DCE_WARNING)
        }
        return field
    }

    private func TranslateVArrayAccess(expr: AstSubscriptExpr): IrVal {
        let indexExprs = ArrayList<AstExpr>()
        var baseExpr: Option<AstExpr> = None
        var current: Option<AstSubscriptExpr> = expr
        while (let Some(subscript) <- current) {
            if (!subscript.IsVArrayAccess()) {
                break
            }
            if (subscript.indexExprs.size != 1) {
                throw IllegalArgumentException("faithful AST2CHIR VArray access expects one index")
            }
            indexExprs.add(subscript.indexExprs[0], at: 0)
            baseExpr = subscript.baseExpr
            current = if (let Some(base) <- subscript.baseExpr) { base as AstSubscriptExpr } else { None }
        }
        let args = ArrayList<IrVal>()
        let base = Translator.TranslateASTNode(TranslatorAST.RequireExpr(baseExpr, "VArray access base"), this) ??
            throw IllegalStateException("faithful AST2CHIR VArray base produced no value")
        args.add(base)
        for (indexExpr in indexExprs) {
            let indexValue = Translator.TranslateASTNode(indexExpr, this) ??
                throw IllegalStateException("faithful AST2CHIR VArray index produced no value")
            args.add(GetDerefedValue(indexValue))
        }
        let callContext = BodyIntrinsicArgs(kind: IntrinsicKind.VARRAY_GET, args: args)
        return CreateIntrinsicMaybeWithException(TranslateType(expr), callContext, loc: TranslateLocation(expr))
    }
}
