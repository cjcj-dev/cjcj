package cjcj::chir.translate

import cjcj::chir.*
import std.collection.*
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.Decl as AstDecl
import cjcj::ast.EnumDecl as AstEnumDecl
import cjcj::ast.EnumPattern as AstEnumPattern
import cjcj::ast.EnumTy as AstEnumTy
import cjcj::ast.Expr as AstExpr
import cjcj::ast.FuncDecl as AstFuncDecl
import cjcj::ast.FuncTy as AstFuncTy
import cjcj::ast.LitConstExpr as AstLitConstExpr
import cjcj::ast.LitConstKind as AstLitConstKind
import cjcj::ast.Node as AstNode
import cjcj::ast.Pattern as AstPattern
import cjcj::ast.Ty as AstTy
import cjcj::ast.TuplePattern as AstTuplePattern
import cjcj::ast.TypePattern as AstTypePattern
import cjcj::ast.VarOrEnumPattern as AstVarOrEnumPattern
import cjcj::ast.VarPattern as AstVarPattern

extend Translator {
    internal func TranslateSubExprToDiscarded(node: AstNode): Unit {
        let _ = Translator.TranslateASTNode(node, this)
        if (let Some(literal) <- (node as AstLitConstExpr)) {
            if (literal.kind == AstLitConstKind.UNIT) {
                let unit = emit.CreateConstant(builder.context.GetUnitTy(), UnitLiteral(), CurrentBlock())
                SetExpressionLocation(unit, TranslateLocation(node))
                if (literal.TestAttr(AstAttribute.COMPILER_ADD)) {
                    AppendAttrs(unit.id, ArenaAttr(Attribute.COMPILER_ADD), 0)
                }
            }
        }
    }

    internal func TranslateSubExprToLoc(node: AstNode, location: Option<IrVal>): Unit {
        if (let None <- location) {
            let _ = Translator.TranslateASTNode(node, this)
            return
        }
        let loc = location.getOrThrow()
        let debugLoc = if (let Some(localVar) <- AsLocal(loc)) {
            ValueLocation(localVar)
        } else {
            ValueLocation(loc)
        }
        TranslateSubExprToLoc(node, location, debugLoc)
    }

    internal func TranslateSubExprToLoc(node: AstNode, location: Option<IrVal>, debugLoc: DebugLocation): Unit {
        let value = Translator.TranslateASTNode(node, this)
        if (let None <- location) {
            return
        }
        let loc = location.getOrThrow()
        let targetTy = (loc.ty as RefType) ??
            throw IllegalStateException("faithful AST2CHIR location is not ref")
        if (targetTy.GetBaseType().IsNothing()) {
            return
        }
        var storedValue = value
        if (RequireAstTy(node).IsUnit() && !targetTy.GetBaseType().IsUnit()) {
            let createdConstant6734 = emit.CreateConstant(builder.context.GetUnitTy(), UnitLiteral(),
                CurrentBlock())

            storedValue = createdConstant6734
            SetExpressionLocation(storedValue.getOrThrow(), debugLoc)
        }
        if (targetTy.GetBaseType().IsUnit() || storedValue.isNone()) {
            if (!opts.enableCompileDebug) {
                return
            }
            if (storedValue.isNone()) {
                if (RequireAstTy(node).IsUnit()) {
                    let createdConstant6744 = emit.CreateConstant(builder.context.GetUnitTy(), UnitLiteral(),
                        CurrentBlock())

                    storedValue = createdConstant6744
                    SetExpressionLocation(storedValue.getOrThrow(), debugLoc)
                } else {
                    let createdConstant6748 = emit.CreateConstant(builder.context.GetNothingType(), NullLiteral(),
                        CurrentBlock())

                    storedValue = createdConstant6748
                    SetExpressionLocation(storedValue.getOrThrow(), debugLoc)
                    SetSkipPrintWarning(storedValue.getOrThrow())
                }
            }
        }
        var realValue = GetDerefedValue(storedValue.getOrThrow())
        if (realValue.ty.IsNothing()) {
            return
        }
        realValue = TypeCastOrBoxIfNeeded(realValue, targetTy.GetBaseType(), debugLoc)
        CreateAndAppendWrappedStore(realValue, loc, debugLoc)
    }

    internal func CreateWrappedBranch(sourceExpr: SourceExpr, cond: IrVal, trueBlock: BlockId, falseBlock: BlockId,
        parent: BlockId): Unit {
        let branch = emit.CreateBranch(cond, trueBlock, falseBlock, parent)
        SetBranchSource(branch, sourceExpr)
    }

    internal func CreateWrappedBranch(sourceExpr: SourceExpr, loc: DebugLocation, cond: IrVal, trueBlock: BlockId,
        falseBlock: BlockId, parent: BlockId): Unit {
        let branch = emit.CreateBranch(cond, trueBlock, falseBlock, parent)
        SetExpressionLocation(branch, loc)
        SetBranchSource(branch, sourceExpr)
    }

    internal func CreateWrappedTypeCast(ty: Type, operand: IrVal, parent: BlockId): IrVal {
        return emit.CreateClassStaticCast(ty, operand, parent)
    }

    internal func CreateWrappedTypeCast(loc: DebugLocation, ty: Type, operand: IrVal, parent: BlockId): IrVal {
        let typeCast = emit.CreateClassStaticCast(ty, operand, parent)
        SetExpressionLocation(typeCast, loc)
        return typeCast
    }

    internal func SetSkipPrintWarning(value: IrVal): Unit {
        SetValueAnnotation(value.id, CHIRFB_ANNOTATION_SKIP_CHECK, UInt64(SkipKindIndex(SkipKind.SKIP_DCE_WARNING)))
    }

    internal func BindPatternValues(pattern: AstPattern, selector: IrVal): Unit {
        BindPatternValues(pattern, selector, CurrentBlock())
    }

    internal func BindPatternValues(pattern: AstPattern, selector: IrVal, block: BlockId): Unit {
        if (let Some(varPattern) <- (pattern as AstVarPattern)) {
            BindVarPatternValue(varPattern, selector, block)
            return
        }
        if (let Some(varOrEnum) <- (pattern as AstVarOrEnumPattern)) {
            if (let Some(realPattern) <- varOrEnum.pattern) {
                BindPatternValues(realPattern, selector, block)
            }
            return
        }
        if (let Some(tuplePattern) <- (pattern as AstTuplePattern)) {
            var idx: Int64 = 0
            for (subPattern in tuplePattern.patterns) {
                let fieldValue = ExtractPatternField(selector, idx, TranslateType(subPattern))
                BindPatternValues(subPattern, fieldValue, block)
                idx++
            }
            return
        }
        if (let Some(enumPattern) <- (pattern as AstEnumPattern)) {
            let enumSelector = EnumPatternPayloadSelector(selector, enumPattern)
            let payloadTypes = EnumPatternPayloadTypes(enumPattern)
            var idx: Int64 = 0
            for (subPattern in enumPattern.patterns) {
                let fieldTy = if (idx < payloadTypes.size) {
                    payloadTypes[idx]
                } else {
                    TranslateType(subPattern)
                }
                let payloadValue = ExtractPatternField(enumSelector, idx + 1, fieldTy)
                BindPatternValues(subPattern, payloadValue, block)
                idx++
            }
            return
        }
        if (let Some(typePattern) <- (pattern as AstTypePattern)) {
            if (let Some(inner) <- typePattern.pattern) {
                BindPatternValues(inner, selector, block)
            }
            return
        }
    }

    private func BindVarPatternValue(pattern: AstVarPattern, value: IrVal, block: BlockId): Unit {
        let varDecl = pattern.varDecl ??
            throw IllegalStateException("faithful AST2CHIR match VarPattern has no VarDecl")
        let backup = currentBlock
        currentBlock = block
        let boundValue = TypeCastOrBoxIfNeeded(value, VarPatternBindingType(pattern, value), TranslateLocation(pattern))
        AppendAttrs(boundValue.id, ArenaAttr(Attribute.READONLY), 0)
        currentBlock = backup
        if (let Some(desugar) <- pattern.desugarExpr) {
            if (let Some(desugarTarget) <- desugar.GetTarget()) {
                localValSymbolTable.Set(desugarTarget, boundValue)
            }
        } else {
            localValSymbolTable.Set(varDecl, boundValue)
        }
    }

    private func VarPatternBindingType(pattern: AstVarPattern, value: IrVal): Type {
        let astTy = RequireAstTy(pattern)
        if (!astTy.IsAny()) {
            return TranslateType(astTy)
        }
        return value.ty
    }

    internal func SetExprValue(expr: AstExpr, value: IrVal): Unit {
        exprValueTable[expr.objectId] = value
    }

    internal func TryGetExprValue(expr: AstExpr): Option<IrVal> {
        return exprValueTable.get(expr.objectId)
    }

    private func EnumPatternPayloadTypes(pattern: AstEnumPattern): ArrayList<Type> {
        let out = ArrayList<Type>()
        if (let Some(funcDecl) <- (TranslatorAST.RequireEnumPatternConstructor(pattern) as AstFuncDecl)) {
            if (let Some(ctorTy) <- funcDecl.GetTy()) {
                if (let Some(funcTy) <- (ctorTy as AstFuncTy)) {
                    for (paramTy in funcTy.paramTys) {
                        out.add(TranslateEnumPatternPayloadType(pattern, paramTy))
                    }
                    return out
                }
            }
        }
        if (let Some(constructorExpr) <- pattern.constructor) {
            if (let Some(constructorTy) <- constructorExpr.GetTy()) {
                if (let Some(funcTy) <- (constructorTy as AstFuncTy)) {
                    for (paramTy in funcTy.paramTys) {
                        out.add(TranslateEnumPatternPayloadType(pattern, paramTy))
                    }
                }
            }
        }
        return out
    }

    private func TranslateEnumPatternPayloadType(pattern: AstEnumPattern, paramTy: AstTy): Type {
        let translated = TranslateType(paramTy)
        if (let Some(enumTy) <- (TranslateType(pattern) as EnumType)) {
            return SubstituteGenericType(translated, enumTy.GetEnumDef().GetGenericTypeParams(),
                enumTy.GetGenericArgs())
        }
        return translated
    }

    private func ExtractPatternField(value: IrVal, index: Int64, fieldTy: Type): IrVal {
        let path = ArrayList<UInt64>()
        path.add(UInt64(index))
        return emit.CreateField(fieldTy, GetDerefedValue(value), path.toArray(), CurrentBlock())
    }

    private func EnumPatternPayloadSelector(value: IrVal, pattern: AstEnumPattern): IrVal {
        return CastEnumValueToConstructorTupleType(value, pattern)
    }

    internal func CastEnumValueToConstructorTupleType(value: IrVal, pattern: AstEnumPattern): IrVal {
        let constructor = TranslatorAST.RequireEnumPatternConstructor(pattern)
        let enumDecl = ((constructor.outerDecl ?? throw IllegalStateException(
            "faithful AST2CHIR enum constructor has no outer enum")) as AstEnumDecl) ??
            throw IllegalStateException("faithful AST2CHIR enum constructor outer is not enum")
        let fieldTys = ArrayList<Type>()
        fieldTys.add(GetSelectorType((RequireAstTy(enumDecl) as AstEnumTy) ??
            throw IllegalStateException("faithful AST2CHIR enum decl type is not EnumTy")))
        let payloadTypes = EnumPatternPayloadTypes(pattern)
        if (!payloadTypes.isEmpty()) {
            for (payloadTy in payloadTypes) {
                fieldTys.add(payloadTy)
            }
        } else if (!pattern.patterns.isEmpty()) {
            let constructorTy = RequireAstTy(TranslatorAST.RequireExpr(pattern.constructor, "enum pattern constructor"))
            if (let Some(funcTy) <- (constructorTy as AstFuncTy)) {
                for (payloadTy in funcTy.paramTys) {
                    fieldTys.add(TranslateEnumPatternPayloadType(pattern, payloadTy))
                }
            } else {
                for (payloadTy in constructorTy.typeArgs) {
                    fieldTys.add(TranslateEnumPatternPayloadType(pattern, payloadTy))
                }
            }
        }
        let resultValue = TypeCastOrBoxIfNeeded(value, builder.context.GetTupleTy(fieldTys), ValueLocation(value))
        SetValueAnnotation(resultValue.id, CHIRFB_ANNOTATION_ENUM_CASE_INDEX, UInt64(TranslatorAST.GetEnumCtorId(constructor)))
        return resultValue
    }

    internal func CreateEnumSelectorConstantForName(enumTy: Type, ctorName: String): IrVal {
        return CreateEnumSelectorConstant(GetEnumSelectorType(enumTy), TranslatorAST.GetEnumCtorIdByName(enumTy, ctorName))
    }

    private func CreateEnumSelectorConstant(selectorTy: Type, enumId: Int64): IrVal {
        if (selectorTy.IsBoolean()) {
            return emit.CreateConstant(selectorTy, BoolLiteral(enumId != 0), CurrentBlock())
        }
        return emit.CreateConstant(selectorTy, IntLiteral(enumId), CurrentBlock())
    }

    internal func GetEnumSelectorType(constructor: AstDecl): Type {
        let outer = constructor.outerDecl ??
            throw IllegalStateException("faithful AST2CHIR enum constructor has no outer enum")
        let enumDecl = (outer as AstEnumDecl) ??
            throw IllegalStateException("faithful AST2CHIR enum constructor outer is not enum")
        return if (TranslatorAST.IsOptionLikeEnumDecl(enumDecl)) {
            builder.context.GetBoolTy()
        } else {
            builder.context.GetUInt32Ty()
        }
    }

    internal func GetEnumSelectorType(ty: Type): Type {
        if (let Some(enumTy) <- (ty.StripAllRefs() as EnumType)) {
            return if (enumTy.GetEnumDef().IsOptionLike()) {
                builder.context.GetBoolTy()
            } else {
                builder.context.GetUInt32Ty()
            }
        }
        return builder.context.GetUInt32Ty()
    }
}
