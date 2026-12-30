package cjcj::modules

import cjcj::ast.*
import cjcj::basic.{DiagKindRefactor, StringConvertor}
import std.collection.*

// ModuleFormat.fbs enum LitConstKind (fbs:388-397). Mirrors ASTLoader.cpp LIT_CONST_KIND_RMAP.
private func FlatToLitConstKind(value: UInt8): LitConstKind {
    return match (value) {
        case 0u8 => LitConstKind.INTEGER
        case 1u8 => LitConstKind.RUNE_BYTE
        case 2u8 => LitConstKind.FLOAT
        case 3u8 => LitConstKind.RUNE
        case 4u8 => LitConstKind.STRING
        case 5u8 => LitConstKind.JSTRING
        case 6u8 => LitConstKind.BOOL
        case 7u8 => LitConstKind.UNIT
        case _ => LitConstKind.NONE
    }
}

// ModuleFormat.fbs enum StringKind (fbs:398-403).
private func FlatToStringKind(value: UInt8): StringKind {
    return match (value) {
        case 1u8 => StringKind.JSTRING
        case 2u8 => StringKind.MULTILINE
        case 3u8 => StringKind.MULTILINE_RAW
        case _ => StringKind.NORMAL
    }
}

extend CjoSignatureMaterializer {
    private func RecordExpr(wire: UInt32, expr: Expr): Unit {
        allLoadedExprs.add(wire, expr)
        pendingExprs.add(wire)
    }

    // Generic LoadExpr<Expr> entry: loads the raw expr then applies the C++ dummy-RefExpr wrap when
    // the loaded node is a Block (ExprLoader.cpp:417-443 — the `if constexpr (!is_same<ExprT,Block>)`
    // branch creates a COMPILER_ADD RefExpr whose desugarExpr is the Block, so CHIR can generate the
    // 'goto'). Used for sub-expr operands (default ExprT). For funcBody.body, the un-wrapped Block is
    // needed, so that call site uses LoadFlatExprRaw + a direct Block cast instead.
    func LoadFlatExpr(reader: CjoFlatBuffer, exprIndex: UInt32): Option<Expr> {
        let loaded = LoadFlatExprRaw(reader, exprIndex)
        if (let Some(expr) <- loaded) {
            if (let Some(block) <- (expr as Block)) {
                let dummy = RefExpr()
                allDummyExprs.add(dummy)
                pendingDummies.add(dummy)
                dummy.EnableAttr(Attribute.COMPILER_ADD)
                if (let Some(ty) <- block.GetTy()) {
                    dummy.SetTy(ty)
                }
                dummy.resolvedMode = block.resolvedMode
                dummy.desugarExpr = block
                return dummy
            }
        }
        return loaded
    }

    // Recursive EXPR-load dispatcher. Loads an Expr by its 1-based index from the package allExprs
    // vector (root field 9, slot 22). Mirrors ExprLoader.cpp LoadExpr (:417-443) + per-kind loaders.
    // Bounded faithful slice: all expression kinds materialized by C++ ExprLoader.cpp.
    // Returns None for INVALID_FORMAT_INDEX (0) and malformed FuncArg/subnode wrapper records only.
    func LoadFlatExprRaw(reader: CjoFlatBuffer, exprIndex: UInt32): Option<Expr> {
        if (exprIndex == 0u32 || flatAllExprs < 0) {
            return None
        }
        let count = reader.VectorLength(flatAllExprs)
        let idx = Int64(exprIndex) - 1
        if (idx < 0 || idx >= count) {
            return None
        }
        let exprTable = reader.VectorOffsetElement(flatAllExprs, idx)
        if (exprTable < 0) {
            return None
        }
        // Expr field 0 (slot 4) = kind.
        let kind = reader.U16Field(exprTable, 4, 0u16)
        if (kind == MF_EXPR_KIND_WILDCARD_EXPR) {
            return Some(LoadFlatWildcardExpr(reader, exprTable, exprIndex))
        }
        if (kind == MF_EXPR_KIND_PRIMITIVE_TYPE_EXPR) {
            return Some(LoadFlatPrimitiveTypeExpr(reader, exprTable, exprIndex))
        }
        if (kind == MF_EXPR_KIND_LIT_CONST_EXPR) {
            return Some(LoadFlatLitConstExpr(reader, exprTable, exprIndex))
        }
        if (kind == MF_EXPR_KIND_MEMBER_ACCESS) {
            return Some(LoadFlatMemberAccess(reader, exprTable, exprIndex))
        }
        if (kind == MF_EXPR_KIND_REF_EXPR) {
            return Some(LoadFlatRefExpr(reader, exprTable, exprIndex))
        }
        if (kind == MF_EXPR_KIND_UNARY_EXPR) {
            return Some(LoadFlatUnaryExpr(reader, exprTable, exprIndex))
        }
        if (kind == MF_EXPR_KIND_INC_OR_DEC_EXPR) {
            return Some(LoadFlatIncOrDecExpr(reader, exprTable, exprIndex))
        }
        if (kind == MF_EXPR_KIND_BINARY_EXPR) {
            return Some(LoadFlatBinaryExpr(reader, exprTable, exprIndex))
        }
        if (kind == MF_EXPR_KIND_SUBSCRIPT_EXPR) {
            return Some(LoadFlatSubscriptExpr(reader, exprTable, exprIndex))
        }
        if (kind == MF_EXPR_KIND_ASSIGN_EXPR) {
            return Some(LoadFlatAssignExpr(reader, exprTable, exprIndex))
        }
        if (kind == MF_EXPR_KIND_ARRAY_EXPR) {
            return Some(LoadFlatArrayExpr(reader, exprTable, exprIndex))
        }
        if (kind == MF_EXPR_KIND_POINTER_EXPR) {
            return Some(LoadFlatPointerExpr(reader, exprTable, exprIndex))
        }
        if (kind == MF_EXPR_KIND_JUMP_EXPR) {
            return Some(LoadFlatJumpExpr(reader, exprTable, exprIndex))
        }
        if (kind == MF_EXPR_KIND_TYPE_CONV_EXPR) {
            return Some(LoadFlatTypeConvExpr(reader, exprTable, exprIndex))
        }
        if (kind == 39u16) {
            let ex = ExclaveExpr()
            RecordExpr(exprIndex, ex)
            CreateAndLoadBasicInfo(reader, exprTable, ex)
            let operands = reader.VectorField(exprTable, 12)
            if (operands < 0 || reader.VectorLength(operands) != 1) {
                throw IllegalStateException("invalid CJO exclave operands")
            }
            ex.body = LoadFlatExprRaw(reader, reader.VectorU32(operands, 0)).getOrThrow() as Block
            if (ex.body.isNone()) { throw IllegalStateException("invalid CJO exclave body") }
            ex.EnableAttr(Attribute.IMPORTED)
            return Some(ex)
        }
        if (kind == MF_EXPR_KIND_THROW_EXPR) {
            return Some(LoadFlatThrowExpr(reader, exprTable, exprIndex))
        }
        if (kind == MF_EXPR_KIND_PERFORM_EXPR) {
            return Some(LoadFlatPerformExpr(reader, exprTable, exprIndex))
        }
        if (kind == MF_EXPR_KIND_RESUME_EXPR) {
            return Some(LoadFlatResumeExpr(reader, exprTable, exprIndex))
        }
        if (kind == MF_EXPR_KIND_SPAWN_EXPR) {
            return Some(LoadFlatSpawnExpr(reader, exprTable, exprIndex))
        }
        if (kind == MF_EXPR_KIND_TRY_EXPR) {
            return Some(LoadFlatTryExpr(reader, exprTable, exprIndex))
        }
        if (kind == MF_EXPR_KIND_IF_EXPR) {
            return Some(LoadFlatIfExpr(reader, exprTable, exprIndex))
        }
        if (kind == MF_EXPR_KIND_WHILE_EXPR) {
            return Some(LoadFlatWhileExpr(reader, exprTable, exprIndex))
        }
        if (kind == MF_EXPR_KIND_DO_WHILE_EXPR) {
            return Some(LoadFlatDoWhileExpr(reader, exprTable, exprIndex))
        }
        if (kind == MF_EXPR_KIND_ARRAY_LIT) {
            return Some(LoadFlatArrayLit(reader, exprTable, exprIndex))
        }
        if (kind == MF_EXPR_KIND_TUPLE_LIT) {
            return Some(LoadFlatTupleLit(reader, exprTable, exprIndex))
        }
        if (kind == MF_EXPR_KIND_MATCH_EXPR) {
            return Some(LoadFlatMatchExpr(reader, exprTable, exprIndex))
        }
        if (kind == MF_EXPR_KIND_LET_PATTERN_DESTRUCTOR) {
            return Some(LoadFlatLetPatternDestructor(reader, exprTable, exprIndex))
        }
        if (kind == MF_EXPR_KIND_FOR_IN_EXPR) {
            return Some(LoadFlatForInExpr(reader, exprTable, exprIndex))
        }
        if (kind == MF_EXPR_KIND_LAMBDA_EXPR) {
            return Some(LoadFlatLambdaExpr(reader, exprTable, exprIndex))
        }
        if (kind == MF_EXPR_KIND_CALL_EXPR) {
            // Mirrors ExprLoader.cpp:92-115 LoadCallExpr and ExprLoader.cpp:516-531 LoadFuncArg.
            let ce = CallExpr()
            if (!allLoadedExprs.contains(exprIndex)) {
                RecordExpr(exprIndex, ce)
            }
            CreateAndLoadBasicInfo(reader, exprTable, ce)
            let operands = reader.VectorField(exprTable, 12)
            if (operands < 0 || reader.VectorLength(operands) < 1) {
                return None
            }
            if (let Some(base) <- LoadFlatExpr(reader, reader.VectorU32(operands, 0))) {
                ce.baseFunc = Some(base)
            } else {
                return None
            }
            var argIdx: Int64 = 1
            let argCount = reader.VectorLength(operands)
            while (argIdx < argCount) {
                if (let Some(arg) <- LoadFlatFuncArg(reader, reader.VectorU32(operands, argIdx))) {
                    ce.args.add(arg)
                } else {
                    return None
                }
                argIdx++
            }
            let desugarArgs = ArrayList<Option<FuncArg>>()
            for (arg in ce.args) {
                desugarArgs.add(Some(arg))
            }
            ce.desugarArgs = Some(desugarArgs)
            let infoTable = reader.OffsetField(exprTable, 20)
            if (infoTable >= 0) {
                let flatCallKind = reader.U8Field(infoTable, 6, 0u8)
                if (flatCallKind == 1u8) {
                    ce.callKind = CallKind.CALL_DECLARED_FUNCTION
                } else if (flatCallKind == 2u8) {
                    ce.callKind = CallKind.CALL_OBJECT_CREATION
                } else if (flatCallKind == 3u8) {
                    ce.callKind = CallKind.CALL_FUNCTION_PTR
                } else if (flatCallKind == 4u8) {
                    ce.callKind = CallKind.CALL_STRUCT_CREATION
                } else if (flatCallKind == 5u8) {
                    ce.callKind = CallKind.CALL_SUPER_FUNCTION
                } else if (flatCallKind == 6u8) {
                    ce.callKind = CallKind.CALL_VARIADIC_FUNCTION
                } else if (flatCallKind == 7u8) {
                    ce.callKind = CallKind.CALL_ANNOTATION
                } else if (flatCallKind == 8u8) {
                    ce.callKind = CallKind.CALL_BUILTIN_FUNCTION
                } else if (flatCallKind == 9u8) {
                    ce.callKind = CallKind.CALL_INTRINSIC_FUNCTION
                }
                if (reader.U8Field(infoTable, 4, 0u8) != 0u8) {
                    ce.EnableAttr(Attribute.SIDE_EFFECT)
                }
            }
            if (let Some(base) <- ce.baseFunc) {
                if (let Some(nameRef) <- (base as NameReferenceExpr)) {
                    nameRef.isAlone = false
                }
            }
            ce.EnableAttr(Attribute.IMPORTED)
            return Some(ce)
        }
        if (kind == MF_EXPR_KIND_RETURN_EXPR) {
            return Some(LoadFlatReturnExpr(reader, exprTable, exprIndex))
        }
        if (kind == MF_EXPR_KIND_BLOCK) {
            return Some(LoadFlatBlock(reader, exprTable, exprIndex))
        }
        return Some(LoadFlatInvalidExpr(reader, exprTable, exprIndex))
    }

    // Mirrors ExprLoader.cpp:25-31 LoadInvalidExpr, used when Expr.kind has no registered loader.
    private func LoadFlatInvalidExpr(reader: CjoFlatBuffer, exprTable: Int64, exprIndex: UInt32): InvalidExpr {
        diag.DiagnoseRefactor(DiagKindRefactor.package_unsupported_load, DEFAULT_POSITION,
            arguments: ["expression"])
        let invalidExpr = InvalidExpr(INVALID_POSITION)
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, invalidExpr)
        }
        CreateAndLoadBasicInfo(reader, exprTable, invalidExpr)
        return invalidExpr
    }

    // Mirrors ExprLoader.cpp:348-358 LoadLambdaExpr: LambdaInfo owns a nested FuncBody and
    // supportMock restores Attribute.MOCK_SUPPORTED. LoadFuncBody is called with C++ defaults
    // (isInline=false, isConst=true), so the lambda body is imported when source is present.
    private func LoadFlatLambdaExpr(reader: CjoFlatBuffer, exprTable: Int64, exprIndex: UInt32): LambdaExpr {
        let le = LambdaExpr()
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, le)
        }
        CreateAndLoadBasicInfo(reader, exprTable, le)
        let infoTable = reader.OffsetField(exprTable, 20)
        if (infoTable >= 0) {
            let bodyTable = reader.OffsetField(infoTable, 4)
            if (bodyTable >= 0) {
                le.funcBody = Some(LoadFlatFuncBody(reader, bodyTable, None, false, true))
            }
            if (reader.U8Field(infoTable, 6, 0u8) != 0u8) {
                le.EnableAttr(Attribute.MOCK_SUPPORTED)
            }
        }
        le.EnableAttr(Attribute.IMPORTED)
        return le
    }

    // Mirrors ExprLoader.cpp:33-37 LoadWildcardExpr. WildcardExpr has no extra ExprInfo table.
    private func LoadFlatWildcardExpr(reader: CjoFlatBuffer, exprTable: Int64, exprIndex: UInt32): WildcardExpr {
        let we = WildcardExpr()
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, we)
        }
        CreateAndLoadBasicInfo(reader, exprTable, we)
        we.EnableAttr(Attribute.IMPORTED)
        return we
    }

    // Mirrors ExprLoader.cpp:39-48 LoadPrimitiveTypeExpr. The serialized Expr.type field points to
    // the PackageFormat::Type; the type kind is recovered through the same primitive type map used by
    // LoadFlatType.
    private func LoadFlatPrimitiveTypeExpr(reader: CjoFlatBuffer, exprTable: Int64,
        exprIndex: UInt32): PrimitiveTypeExpr {
        let pte = PrimitiveTypeExpr(FlatPrimitiveExprKind(reader, reader.U32Field(exprTable, 14, 0u32)))
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, pte)
        }
        CreateAndLoadBasicInfo(reader, exprTable, pte)
        pte.EnableAttr(Attribute.IMPORTED)
        return pte
    }

    private func FlatPrimitiveExprKind(reader: CjoFlatBuffer, typeIndex: UInt32): TypeKind {
        if (typeIndex == 0u32 || flatAllTypes < 0) {
            return TypeKind.TYPE_INVALID
        }
        let idx = Int64(typeIndex) - 1
        if (idx < 0 || idx >= reader.VectorLength(flatAllTypes)) {
            return TypeKind.TYPE_INVALID
        }
        let typeTable = reader.VectorOffsetElement(flatAllTypes, idx)
        if (typeTable < 0) {
            return TypeKind.TYPE_INVALID
        }
        return FlatPrimitiveTypeKind(reader.U16Field(typeTable, 4, 1u16)) ?? TypeKind.TYPE_INVALID
    }

    // Mirrors ExprLoader.cpp:58-66 LoadJumpExpr. JumpInfo carries only isBreak.
    private func LoadFlatJumpExpr(reader: CjoFlatBuffer, exprTable: Int64, exprIndex: UInt32): JumpExpr {
        let je = JumpExpr()
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, je)
        }
        CreateAndLoadBasicInfo(reader, exprTable, je)
        let infoTable = reader.OffsetField(exprTable, 20)
        if (infoTable >= 0) {
            je.isBreak = reader.U8Field(infoTable, 4, 0u8) != 0u8
        }
        je.EnableAttr(Attribute.IMPORTED)
        return je
    }

    // Mirrors ExprLoader.cpp:130-138 LoadIncOrDecExpr. Operand 0 is expr; IncOrDecInfo field 0
    // (slot 4) is the OperatorKind encoded through OP_KIND_RMAP.
    private func LoadFlatIncOrDecExpr(reader: CjoFlatBuffer, exprTable: Int64, exprIndex: UInt32): IncOrDecExpr {
        let ide = IncOrDecExpr()
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, ide)
        }
        CreateAndLoadBasicInfo(reader, exprTable, ide)
        let operands = reader.VectorField(exprTable, 12)
        if (operands >= 0 && reader.VectorLength(operands) >= 1) {
            ide.expr = LoadFlatExpr(reader, reader.VectorU32(operands, 0))
        }
        let infoTable = reader.OffsetField(exprTable, 20)
        if (infoTable >= 0) {
            ide.op = FlatOperatorKind(reader.U8Field(infoTable, 4, 0u8))
        }
        ide.EnableAttr(Attribute.IMPORTED)
        return ide
    }

    // Mirrors ExprLoader.cpp:220-227 LoadTypeConvExpr. Operand 0 is the converted expr.
    private func LoadFlatTypeConvExpr(reader: CjoFlatBuffer, exprTable: Int64, exprIndex: UInt32): TypeConvExpr {
        let tce = TypeConvExpr()
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, tce)
        }
        CreateAndLoadBasicInfo(reader, exprTable, tce)
        let operands = reader.VectorField(exprTable, 12)
        if (operands >= 0 && reader.VectorLength(operands) >= 1) {
            tce.expr = LoadFlatExpr(reader, reader.VectorU32(operands, 0))
        }
        tce.EnableAttr(Attribute.IMPORTED)
        return tce
    }

    // Mirrors ExprLoader.cpp:228-233 LoadThrowExpr. Operand 0 is the thrown expr.
    private func LoadFlatThrowExpr(reader: CjoFlatBuffer, exprTable: Int64, exprIndex: UInt32): ThrowExpr {
        let te = ThrowExpr()
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, te)
        }
        CreateAndLoadBasicInfo(reader, exprTable, te)
        let operands = reader.VectorField(exprTable, 12)
        if (operands >= 0 && reader.VectorLength(operands) >= 1) {
            te.expr = LoadFlatExpr(reader, reader.VectorU32(operands, 0))
        }
        te.EnableAttr(Attribute.IMPORTED)
        return te
    }

    // Mirrors ExprLoader.cpp:236-241 LoadPerformExpr. Operand 0 is the performed expr.
    private func LoadFlatPerformExpr(reader: CjoFlatBuffer, exprTable: Int64, exprIndex: UInt32): PerformExpr {
        let pe = PerformExpr()
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, pe)
        }
        CreateAndLoadBasicInfo(reader, exprTable, pe)
        let operands = reader.VectorField(exprTable, 12)
        if (operands >= 0 && reader.VectorLength(operands) >= 1) {
            pe.expr = LoadFlatExpr(reader, reader.VectorU32(operands, 0))
        }
        pe.EnableAttr(Attribute.IMPORTED)
        return pe
    }

    // Mirrors ExprLoader.cpp:244-247 LoadResumeExpr, plus optional withExpr/throwingExpr operands.
    private func LoadFlatResumeExpr(reader: CjoFlatBuffer, exprTable: Int64, exprIndex: UInt32): ResumeExpr {
        let re = ResumeExpr()
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, re)
        }
        CreateAndLoadBasicInfo(reader, exprTable, re)
        let operands = reader.VectorField(exprTable, 12)
        if (operands >= 0) {
            let len = reader.VectorLength(operands)
            if (len >= 1) {
                let withIdx = reader.VectorU32(operands, 0)
                if (withIdx != 0u32) {
                    re.withExpr = LoadFlatExpr(reader, withIdx)
                }
            }
            if (len >= 2) {
                let throwingIdx = reader.VectorU32(operands, 1)
                if (throwingIdx != 0u32) {
                    re.throwingExpr = LoadFlatExpr(reader, throwingIdx)
                }
            }
        }
        re.EnableAttr(Attribute.IMPORTED)
        return re
    }

    // Mirrors ExprLoader.cpp:250-262 LoadSpawnExpr. Operand 0 is the optional thread-context arg;
    // SpawnInfo.future is a local VarDecl FullId.
    private func LoadFlatSpawnExpr(reader: CjoFlatBuffer, exprTable: Int64, exprIndex: UInt32): SpawnExpr {
        let se = SpawnExpr()
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, se)
        }
        CreateAndLoadBasicInfo(reader, exprTable, se)
        let operands = reader.VectorField(exprTable, 12)
        if (operands >= 0 && reader.VectorLength(operands) > 0) {
            se.arg = LoadFlatExpr(reader, reader.VectorU32(operands, 0))
        }
        let infoTable = reader.OffsetField(exprTable, 20)
        if (infoTable >= 0) {
            if (let Some(decl) <- LoadFlatLocalDeclFromFullId(reader, reader.OffsetField(infoTable, 4))) {
                se.futureObj = decl as VarDecl
            }
        }
        se.EnableAttr(Attribute.IMPORTED)
        return se
    }

    // Mirrors ExprLoader.cpp:198-208 LoadArrayExpr and ReferenceLoader.cpp:622-630 for optional
    // ArrayInfo.initFunc on non-VArray array constructor expressions.
    private func LoadFlatArrayExpr(reader: CjoFlatBuffer, exprTable: Int64, exprIndex: UInt32): ArrayExpr {
        let ae = ArrayExpr()
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, ae)
        }
        CreateAndLoadBasicInfo(reader, exprTable, ae)
        let operands = reader.VectorField(exprTable, 12)
        if (operands >= 0) {
            var idx: Int64 = 0
            let count = reader.VectorLength(operands)
            while (idx < count) {
                if (let Some(arg) <- LoadFlatFuncArg(reader, reader.VectorU32(operands, idx))) {
                    ae.args.add(arg)
                }
                idx++
            }
        }
        let infoTable = reader.OffsetField(exprTable, 20)
        if (infoTable >= 0) {
            ae.isValueArray = reader.U8Field(infoTable, 6, 0u8) != 0u8
        }
        ae.EnableAttr(Attribute.IMPORTED)
        return ae
    }

    // Mirrors ExprLoader.cpp:211-217 LoadPointerExpr. Optional operand 0 is a FuncArg wrapper.
    private func LoadFlatPointerExpr(reader: CjoFlatBuffer, exprTable: Int64, exprIndex: UInt32): PointerExpr {
        let pe = PointerExpr()
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, pe)
        }
        CreateAndLoadBasicInfo(reader, exprTable, pe)
        let operands = reader.VectorField(exprTable, 12)
        if (operands >= 0 && reader.VectorLength(operands) == 1) {
            pe.arg = LoadFlatFuncArg(reader, reader.VectorU32(operands, 0))
        }
        pe.EnableAttr(Attribute.IMPORTED)
        return pe
    }

    // Mirrors ExprLoader.cpp:303-327 LoadTryExpr and ReferenceLoader.cpp:676-682. Operands are
    // tryBlock, zero or more catch blocks, then finallyBlock-or-0; TryInfo owns catch patterns and
    // resource VarDecl FullIds (ModuleFormat.fbs:486-489).
    private func LoadFlatTryExpr(reader: CjoFlatBuffer, exprTable: Int64, exprIndex: UInt32): TryExpr {
        let te = TryExpr()
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, te)
        }
        CreateAndLoadBasicInfo(reader, exprTable, te)
        let operands = reader.VectorField(exprTable, 12)
        if (operands >= 0 && reader.VectorLength(operands) >= 1) {
            if (let Some(tryExpr) <- LoadFlatExprRaw(reader, reader.VectorU32(operands, 0))) {
                te.tryBlock = tryExpr as Block
            }
            var operandIdx: Int64 = 1
            let operandCount = reader.VectorLength(operands)
            while (operandIdx < operandCount - 1) {
                if (let Some(catchExpr) <- LoadFlatExprRaw(reader, reader.VectorU32(operands, operandIdx))) {
                    if (let Some(catchBlock) <- (catchExpr as Block)) {
                        te.catchBlocks.add(catchBlock)
                    }
                }
                operandIdx++
            }
            let finallyIndex = reader.VectorU32(operands, operandCount - 1)
            if (let Some(finallyExpr) <- LoadFlatExprRaw(reader, finallyIndex)) {
                te.finallyBlock = finallyExpr as Block
            }
        }
        let infoTable = reader.OffsetField(exprTable, 20)
        if (infoTable >= 0) {
            let resources = reader.VectorField(infoTable, 4)
            if (resources >= 0) {
                var resourceIdx: Int64 = 0
                let resourceCount = reader.VectorLength(resources)
                while (resourceIdx < resourceCount) {
                    if (let Some(resourceDecl) <- LoadFlatLocalDeclFromFullId(reader,
                        reader.VectorOffsetElement(resources, resourceIdx))) {
                        if (let Some(varDecl) <- (resourceDecl as VarDecl)) {
                            te.resourceSpec.add(varDecl)
                        }
                    }
                    resourceIdx++
                }
            }
            let patterns = reader.VectorField(infoTable, 6)
            if (patterns >= 0) {
                var patternIdx: Int64 = 0
                let patternCount = reader.VectorLength(patterns)
                while (patternIdx < patternCount) {
                    if (let Some(pattern) <- LoadFlatPattern(reader, reader.VectorOffsetElement(patterns, patternIdx))) {
                        te.catchPatterns.add(pattern)
                    }
                    patternIdx++
                }
            }
            let handlerPatterns = reader.VectorField(infoTable, Int64(MF_TRY_INFO_VT_HANDLER_PATTERNS))
            let handlerBlocks = reader.VectorField(infoTable, Int64(MF_TRY_INFO_VT_HANDLER_BLOCKS))
            let handlerCount = if (handlerPatterns >= 0) {
                reader.VectorLength(handlerPatterns)
            } else if (handlerBlocks >= 0) {
                reader.VectorLength(handlerBlocks)
            } else {
                0
            }
            var handlerIdx: Int64 = 0
            while (handlerIdx < handlerCount) {
                let handler = Handler()
                if (handlerPatterns >= 0 && handlerIdx < reader.VectorLength(handlerPatterns)) {
                    handler.commandPattern = LoadFlatPattern(reader,
                        reader.VectorOffsetElement(handlerPatterns, handlerIdx))
                }
                if (handlerBlocks >= 0 && handlerIdx < reader.VectorLength(handlerBlocks)) {
                    let blkIdx = reader.VectorU32(handlerBlocks, handlerIdx)
                    if (blkIdx != 0u32) {
                        if (let Some(blkExpr) <- LoadFlatExprRaw(reader, blkIdx)) {
                            if (let Some(blk) <- (blkExpr as Block)) {
                                handler.block = Some(blk)
                                Walker(blk, visitPre: { node: Node =>
                                    if (let Some(nestedTry) <- (node as TryExpr) && !nestedTry.handlers.isEmpty()) {
                                        return VisitAction.SKIP_CHILDREN
                                    }
                                    if (let Some(re) <- (node as ResumeExpr) && re.enclosing.isNone()) {
                                        re.enclosing = Some(handler)
                                    }
                                    return VisitAction.WALK_CHILDREN
                                }).Walk()
                            }
                        }
                    }
                }
                te.handlers.add(handler)
                handlerIdx++
            }
        }
        te.EnableAttr(Attribute.IMPORTED)
        return te
    }

    // Mirrors ExprLoader.cpp:285-300 LoadIfExpr. Operands are condExpr, thenBody, elseBody; hasElse
    // and isElseIf are recovered from the loaded else node rather than serialized as fields.
    private func LoadFlatIfExpr(reader: CjoFlatBuffer, exprTable: Int64, exprIndex: UInt32): IfExpr {
        let ie = IfExpr()
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, ie)
        }
        CreateAndLoadBasicInfo(reader, exprTable, ie)
        let operands = reader.VectorField(exprTable, 12)
        if (operands >= 0 && reader.VectorLength(operands) >= 2) {
            ie.condExpr = LoadFlatExpr(reader, reader.VectorU32(operands, 0))
            if (let Some(thenExpr) <- LoadFlatExprRaw(reader, reader.VectorU32(operands, 1))) {
                ie.thenBody = thenExpr as Block
            }
            if (reader.VectorLength(operands) > 2) {
                ie.elseBody = LoadFlatExpr(reader, reader.VectorU32(operands, 2))
            }
        }
        ie.hasElse = ie.elseBody.isSome()
        if (let Some(elseExpr) <- ie.elseBody) {
            ie.isElseIf = elseExpr.astKind == ASTKind.IF_EXPR
            if (let Some(desugar) <- elseExpr.desugarExpr) {
                allDummyExprs.remove(elseExpr)
                ie.elseBody = Some(desugar)
            }
        }
        ie.EnableAttr(Attribute.IMPORTED)
        return ie
    }

    // Mirrors ExprLoader.cpp:330-337 LoadWhileExpr. Operands are condExpr then body; the body is
    // loaded raw as Block, matching C++ LoadExpr<Block>.
    private func LoadFlatWhileExpr(reader: CjoFlatBuffer, exprTable: Int64, exprIndex: UInt32): WhileExpr {
        let we = WhileExpr()
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, we)
        }
        CreateAndLoadBasicInfo(reader, exprTable, we)
        let operands = reader.VectorField(exprTable, 12)
        if (operands >= 0 && reader.VectorLength(operands) == 2) {
            we.condExpr = LoadFlatExpr(reader, reader.VectorU32(operands, 0))
            if (let Some(bodyExpr) <- LoadFlatExprRaw(reader, reader.VectorU32(operands, 1))) {
                we.body = bodyExpr as Block
            }
        }
        we.EnableAttr(Attribute.IMPORTED)
        return we
    }

    // Mirrors ExprLoader.cpp:339-346 LoadDoWhileExpr. Operands are body then condExpr; the body is
    // loaded raw as Block, matching C++ LoadExpr<Block>.
    private func LoadFlatDoWhileExpr(reader: CjoFlatBuffer, exprTable: Int64, exprIndex: UInt32): DoWhileExpr {
        let dwe = DoWhileExpr()
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, dwe)
        }
        CreateAndLoadBasicInfo(reader, exprTable, dwe)
        let operands = reader.VectorField(exprTable, 12)
        if (operands >= 0 && reader.VectorLength(operands) == 2) {
            if (let Some(bodyExpr) <- LoadFlatExprRaw(reader, reader.VectorU32(operands, 0))) {
                dwe.body = bodyExpr as Block
            }
            dwe.condExpr = LoadFlatExpr(reader, reader.VectorU32(operands, 1))
        }
        dwe.EnableAttr(Attribute.IMPORTED)
        return dwe
    }

    // Mirrors ExprLoader.cpp:383-402 LoadMatchExpr. MatchInfo.matchMode decides whether operands are
    // selector + MatchCase indexes or MatchCaseOther indexes.
    private func LoadFlatMatchExpr(reader: CjoFlatBuffer, exprTable: Int64, exprIndex: UInt32): MatchExpr {
        let me = MatchExpr()
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, me)
        }
        CreateAndLoadBasicInfo(reader, exprTable, me)
        let infoTable = reader.OffsetField(exprTable, 20)
        if (infoTable >= 0) {
            me.matchMode = reader.U8Field(infoTable, 4, 0u8) != 0u8
        }
        let operands = reader.VectorField(exprTable, 12)
        if (operands >= 0) {
            if (me.matchMode) {
                if (reader.VectorLength(operands) >= 1) {
                    me.selector = LoadFlatExpr(reader, reader.VectorU32(operands, 0))
                    var idx: Int64 = 1
                    let count = reader.VectorLength(operands)
                    while (idx < count) {
                        if (let Some(matchCase) <- LoadFlatMatchCase(reader, reader.VectorU32(operands, idx))) {
                            if (let Some(selector) <- me.selector) {
                                matchCase.SetCtxExprForPatterns(selector)
                            }
                            me.matchCases.add(matchCase)
                        }
                        idx++
                    }
                }
            } else {
                var idx: Int64 = 0
                let count = reader.VectorLength(operands)
                while (idx < count) {
                    if (let Some(matchCase) <- LoadFlatMatchCaseOther(reader, reader.VectorU32(operands, idx))) {
                        me.matchCaseOthers.add(matchCase)
                    }
                    idx++
                }
            }
        }
        me.EnableAttr(Attribute.IMPORTED)
        return me
    }

    // Mirrors ExprLoader.cpp:445-458 LoadMatchCase plus ReferenceLoader.cpp:732-743: this loader
    // restores the wrapper ty and pattern tys immediately so imported Frozen bodies can CHIR-lower.
    private func LoadFlatMatchCase(reader: CjoFlatBuffer, exprIndex: UInt32): Option<MatchCase> {
        let exprTable = FlatExprTable(reader, exprIndex)
        if (exprTable < 0 || reader.U16Field(exprTable, 4, 0u16) != MF_EXPR_KIND_MATCH_CASE) {
            return None
        }
        let mc = MatchCase()
        LoadFlatNodeBasicInfo(reader, exprTable, mc)
        let operands = reader.VectorField(exprTable, 12)
        if (operands >= 0 && reader.VectorLength(operands) >= 2) {
            mc.patternGuard = LoadFlatExpr(reader, reader.VectorU32(operands, 0))
            if (let Some(bodyExpr) <- LoadFlatExprRaw(reader, reader.VectorU32(operands, 1))) {
                mc.exprOrDecls = bodyExpr as Block
            }
        }
        let infoTable = reader.OffsetField(exprTable, 20)
        if (infoTable >= 0) {
            let patterns = reader.VectorField(infoTable, 4)
            if (patterns >= 0) {
                var idx: Int64 = 0
                let count = reader.VectorLength(patterns)
                while (idx < count) {
                    if (let Some(pattern) <- LoadFlatPattern(reader, reader.VectorOffsetElement(patterns, idx))) {
                        mc.patterns.add(pattern)
                    }
                    idx++
                }
            }
        }
        mc.EnableAttr(Attribute.IMPORTED)
        return Some(mc)
    }

    // Mirrors ExprLoader.cpp:478-486 LoadMatchCaseOther; this wrapper has no ExprInfo table.
    private func LoadFlatMatchCaseOther(reader: CjoFlatBuffer, exprIndex: UInt32): Option<MatchCaseOther> {
        let exprTable = FlatExprTable(reader, exprIndex)
        if (exprTable < 0 || reader.U16Field(exprTable, 4, 0u16) != MF_EXPR_KIND_MATCH_CASE_OTHER) {
            return None
        }
        let mco = MatchCaseOther()
        LoadFlatNodeBasicInfo(reader, exprTable, mco)
        let operands = reader.VectorField(exprTable, 12)
        if (operands >= 0 && reader.VectorLength(operands) >= 2) {
            mco.matchExpr = LoadFlatExpr(reader, reader.VectorU32(operands, 0))
            if (let Some(bodyExpr) <- LoadFlatExprRaw(reader, reader.VectorU32(operands, 1))) {
                mco.exprOrDecls = bodyExpr as Block
            }
        }
        mco.EnableAttr(Attribute.IMPORTED)
        return Some(mco)
    }

    // Mirrors ExprLoader.cpp:404-414 LoadLetPatternDestructor plus ReferenceLoader.cpp:717-724:
    // the selfhost loader restores expr and pattern tys eagerly instead of in a later refs pass.
    private func LoadFlatLetPatternDestructor(reader: CjoFlatBuffer, exprTable: Int64,
        exprIndex: UInt32): LetPatternDestructor {
        let lpd = LetPatternDestructor()
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, lpd)
        }
        CreateAndLoadBasicInfo(reader, exprTable, lpd)
        let operands = reader.VectorField(exprTable, 12)
        if (operands >= 0 && reader.VectorLength(operands) >= 1) {
            lpd.initializer = LoadFlatExpr(reader, reader.VectorU32(operands, 0))
        }
        let infoTable = reader.OffsetField(exprTable, 20)
        if (infoTable >= 0) {
            let patterns = reader.VectorField(infoTable, 4)
            if (patterns >= 0) {
                var idx: Int64 = 0
                let count = reader.VectorLength(patterns)
                while (idx < count) {
                    if (let Some(pattern) <- LoadFlatPattern(reader, reader.VectorOffsetElement(patterns, idx))) {
                        lpd.patterns.add(pattern)
                    }
                    idx++
                }
            }
        }
        lpd.EnableAttr(Attribute.IMPORTED)
        return lpd
    }

    // Mirrors ExprLoader.cpp:460-475 LoadForInExpr. Desugared for-in variants have non-invalid
    // ForInKind and load operand 0 as a raw Block, matching C++ LoadExpr<Block>.
    private func LoadFlatForInExpr(reader: CjoFlatBuffer, exprTable: Int64, exprIndex: UInt32): ForInExpr {
        let fie = ForInExpr()
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, fie)
        }
        CreateAndLoadBasicInfo(reader, exprTable, fie)
        let infoTable = reader.OffsetField(exprTable, 20)
        if (infoTable >= 0) {
            fie.forInKind = FlatToForInKind(reader.U8Field(infoTable, 6, 0u8))
            fie.pattern = LoadFlatPattern(reader, reader.OffsetField(infoTable, 4))
        }
        let operands = reader.VectorField(exprTable, 12)
        if (operands >= 0 && reader.VectorLength(operands) == 3) {
            if (IsInvalidForInKind(fie.forInKind)) {
                fie.inExpression = LoadFlatExpr(reader, reader.VectorU32(operands, 0))
            } else if (let Some(inExpr) <- LoadFlatExprRaw(reader, reader.VectorU32(operands, 0))) {
                if (let Some(block) <- (inExpr as Block)) {
                    fie.inExpression = Some(block)
                }
            }
            fie.patternGuard = LoadFlatExpr(reader, reader.VectorU32(operands, 1))
            if (let Some(bodyExpr) <- LoadFlatExprRaw(reader, reader.VectorU32(operands, 2))) {
                fie.body = bodyExpr as Block
            }
        }
        fie.EnableAttr(Attribute.IMPORTED)
        return fie
    }

    private func FlatToForInKind(kind: UInt8): ForInKind {
        if (kind == 1u8) {
            return ForInKind.FORIN_RANGE
        }
        if (kind == 2u8) {
            return ForInKind.FORIN_STRING
        }
        if (kind == 3u8) {
            return ForInKind.FORIN_ITER
        }
        return ForInKind.FORIN_INVALID
    }

    private func IsInvalidForInKind(kind: ForInKind): Bool {
        match (kind) {
            case ForInKind.FORIN_INVALID => true
            case _ => false
        }
    }

    // Mirrors ExprLoader.cpp:118-127 LoadUnaryExpr. Operand 0 is expr; UnaryInfo field 0 (slot 4)
    // is the OperatorKind encoded through OP_KIND_RMAP.
    private func LoadFlatUnaryExpr(reader: CjoFlatBuffer, exprTable: Int64, exprIndex: UInt32): UnaryExpr {
        let ue = UnaryExpr()
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, ue)
        }
        CreateAndLoadBasicInfo(reader, exprTable, ue)
        let operands = reader.VectorField(exprTable, 12)
        if (operands >= 0 && reader.VectorLength(operands) >= 1) {
            ue.expr = LoadFlatExpr(reader, reader.VectorU32(operands, 0))
        }
        let infoTable = reader.OffsetField(exprTable, 20)
        if (infoTable >= 0) {
            ue.op = FlatOperatorKind(reader.U8Field(infoTable, 4, 0u8))
        }
        ue.EnableAttr(Attribute.IMPORTED)
        return ue
    }

    // Mirrors ExprLoader.cpp:154-163 LoadBinaryExpr. Operands are left then right; BinaryInfo field
    // 0 (slot 4) is the OperatorKind encoded through OP_KIND_RMAP.
    private func LoadFlatBinaryExpr(reader: CjoFlatBuffer, exprTable: Int64, exprIndex: UInt32): BinaryExpr {
        let be = BinaryExpr()
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, be)
        }
        CreateAndLoadBasicInfo(reader, exprTable, be)
        let operands = reader.VectorField(exprTable, 12)
        if (operands >= 0 && reader.VectorLength(operands) >= 2) {
            be.leftExpr = LoadFlatExpr(reader, reader.VectorU32(operands, 0))
            be.rightExpr = LoadFlatExpr(reader, reader.VectorU32(operands, 1))
        }
        let infoTable = reader.OffsetField(exprTable, 20)
        if (infoTable >= 0) {
            be.op = FlatOperatorKind(reader.U8Field(infoTable, 4, 0u8))
            if (reader.U8Field(infoTable, Int64(MF_BINARY_INFO_VT_HASSIDEEFFECT), 0u8) != 0u8) {
                be.EnableAttr(Attribute.SIDE_EFFECT)
            }
        }
        be.EnableAttr(Attribute.IMPORTED)
        return be
    }

    // Mirrors ExprLoader.cpp:166-183 LoadSubscriptExpr. Operand 0 is baseExpr; remaining operands are
    // indexExprs. SubscriptInfo.isTupleAccess is restored from ModuleFormat.fbs:477-479.
    private func LoadFlatSubscriptExpr(reader: CjoFlatBuffer, exprTable: Int64, exprIndex: UInt32): SubscriptExpr {
        let se = SubscriptExpr()
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, se)
        }
        CreateAndLoadBasicInfo(reader, exprTable, se)
        let operands = reader.VectorField(exprTable, 12)
        if (operands >= 0 && reader.VectorLength(operands) > 1) {
            se.baseExpr = LoadFlatExpr(reader, reader.VectorU32(operands, 0))
            var idx: Int64 = 1
            let count = reader.VectorLength(operands)
            while (idx < count) {
                if (let Some(indexExpr) <- LoadFlatExpr(reader, reader.VectorU32(operands, idx))) {
                    se.indexExprs.add(indexExpr)
                }
                idx++
            }
            if (let Some(base) <- se.baseExpr) {
                if (let Some(nameRef) <- (base as NameReferenceExpr)) {
                    nameRef.isAlone = false
                }
            }
        }
        let infoTable = reader.OffsetField(exprTable, 20)
        if (infoTable >= 0) {
            se.isTupleAccess = reader.U8Field(infoTable, 4, 0u8) != 0u8
        }
        se.EnableAttr(Attribute.IMPORTED)
        return se
    }

    // Mirrors ExprLoader.cpp:186-195 LoadAssignExpr. Operands are leftValue then rightExpr; AssignInfo
    // restores op and isCompound through OP_KIND_RMAP.
    private func LoadFlatAssignExpr(reader: CjoFlatBuffer, exprTable: Int64, exprIndex: UInt32): AssignExpr {
        let ae = AssignExpr()
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, ae)
        }
        CreateAndLoadBasicInfo(reader, exprTable, ae)
        let operands = reader.VectorField(exprTable, 12)
        if (operands >= 0 && reader.VectorLength(operands) >= 2) {
            ae.leftValue = LoadFlatExpr(reader, reader.VectorU32(operands, 0))
            ae.rightExpr = LoadFlatExpr(reader, reader.VectorU32(operands, 1))
        }
        let infoTable = reader.OffsetField(exprTable, 20)
        if (infoTable >= 0) {
            ae.op = FlatOperatorKind(reader.U8Field(infoTable, 6, 0u8))
            ae.isCompound = reader.U8Field(infoTable, 4, 0u8) != 0u8
        }
        ae.EnableAttr(Attribute.IMPORTED)
        return ae
    }

    // Mirrors ExprLoader.cpp:265-272 LoadArrayLit for children and ReferenceLoader.cpp:612-620 for
    // ArrayInfo.initFunc on non-VArray literals.
    private func LoadFlatArrayLit(reader: CjoFlatBuffer, exprTable: Int64, exprIndex: UInt32): ArrayLit {
        let al = ArrayLit()
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, al)
        }
        CreateAndLoadBasicInfo(reader, exprTable, al)
        LoadFlatExprOperands(reader, exprTable, al.children)
        al.EnableAttr(Attribute.IMPORTED)
        return al
    }

    // Mirrors ExprLoader.cpp:275-282 LoadTupleLit. Operands are tuple element expressions.
    private func LoadFlatTupleLit(reader: CjoFlatBuffer, exprTable: Int64, exprIndex: UInt32): TupleLit {
        let tl = TupleLit()
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, tl)
        }
        CreateAndLoadBasicInfo(reader, exprTable, tl)
        LoadFlatExprOperands(reader, exprTable, tl.children)
        tl.EnableAttr(Attribute.IMPORTED)
        return tl
    }

    private func LoadFlatExprOperands(reader: CjoFlatBuffer, exprTable: Int64, out: ArrayList<Expr>): Unit {
        let operands = reader.VectorField(exprTable, 12)
        if (operands < 0) {
            return
        }
        var idx: Int64 = 0
        let count = reader.VectorLength(operands)
        while (idx < count) {
            if (let Some(child) <- LoadFlatExpr(reader, reader.VectorU32(operands, idx))) {
                out.add(child)
            }
            idx++
        }
    }

    // Mirrors ExprLoader.cpp:67-79 LoadMemberAccess, plus ReferenceLoader.cpp:586-600 deferred
    // reference restoration for target, instTys, and matchedParentTy.
    private func LoadFlatMemberAccess(reader: CjoFlatBuffer, exprTable: Int64, exprIndex: UInt32): MemberAccess {
        let ma = MemberAccess()
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, ma)
        }
        CreateAndLoadBasicInfo(reader, exprTable, ma)
        let operands = reader.VectorField(exprTable, 12)
        if (operands >= 0 && reader.VectorLength(operands) >= 1) {
            ma.baseExpr = LoadFlatExpr(reader, reader.VectorU32(operands, 0))
            if (let Some(base) <- ma.baseExpr) {
                if (let Some(nameRef) <- (base as NameReferenceExpr)) {
                    nameRef.isAlone = false
                }
            }
        }
        let infoTable = reader.OffsetField(exprTable, 20)
        if (infoTable >= 0) {
            ma.field = LoadFlatReferenceIdentifier(reader, infoTable)
        }
        ma.EnableAttr(Attribute.IMPORTED)
        return ma
    }

    private func LoadFlatReferenceIdentifier(reader: CjoFlatBuffer, infoTable: Int64): SrcIdentifier {
        let name = reader.StringField(infoTable, 4)
        let isRaw = reader.U8Field(infoTable, Int64(MF_REFERENCE_INFO_VT_ISRAW), 0u8) != 0u8
        return SrcIdentifier(name, INVALID_POSITION, INVALID_POSITION, isRaw)
    }

    // Mirrors ExprLoader.cpp:81-90 LoadRefExpr, plus ReferenceLoader.cpp:586-610 deferred
    // reference restoration for target, instTys, and matchedParentTy.
    private func LoadFlatRefExpr(reader: CjoFlatBuffer, exprTable: Int64, exprIndex: UInt32): RefExpr {
        let infoTable = reader.OffsetField(exprTable, 20)
        let re = if (infoTable >= 0) { RefExpr(LoadFlatReferenceIdentifier(reader, infoTable)) } else { RefExpr() }
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, re)
        }
        CreateAndLoadBasicInfo(reader, exprTable, re)
        re.EnableAttr(Attribute.IMPORTED)
        return re
    }

    private func CreateAndLoadBasicInfo(reader: CjoFlatBuffer, exprTable: Int64, expr: Expr): Unit {
        LoadFlatNodeBasicInfo(reader, exprTable, expr)
        expr.overflowStrategy = FlatOverflowStrategy(reader.U8Field(exprTable, 16, 0u8))
    }

    private func LoadFlatNodeBasicInfo(reader: CjoFlatBuffer, exprTable: Int64, node: Node): Unit {
        node.resolvedMode = FlatMode(reader, exprTable, 22)
        node.begin = LoadFlatPosition(reader, reader.TableField(exprTable, 6))
        node.end = LoadFlatPosition(reader, reader.TableField(exprTable, 8))
    }

    private func FlatExprTable(reader: CjoFlatBuffer, exprIndex: UInt32): Int64 {
        if (exprIndex == 0u32 || flatAllExprs < 0) {
            return -1
        }
        let idx = Int64(exprIndex) - 1
        if (idx < 0 || idx >= reader.VectorLength(flatAllExprs)) {
            return -1
        }
        return reader.VectorOffsetElement(flatAllExprs, idx)
    }

    // Mirrors ExprLoader.cpp:516-531 LoadFuncArg. FuncArg is encoded as an Expr table with no
    // Expr.kind, operand 0 for the value expression, and ExprInfo_FuncArgInfo at slot 20.
    private func LoadFlatFuncArg(reader: CjoFlatBuffer, argExprIndex: UInt32): Option<FuncArg> {
        let argTable = FlatExprTable(reader, argExprIndex)
        if (argTable < 0) {
            return None
        }
        let arg = FuncArg()
        LoadFlatNodeBasicInfo(reader, argTable, arg)
        let argInfo = reader.OffsetField(argTable, 20)
        let isDefaultVal = if (argInfo >= 0) {
            reader.U8Field(argInfo, 6, 0u8) != 0u8
        } else {
            false
        }
        if (argInfo >= 0) {
            arg.withInout = reader.U8Field(argInfo, 4, 0u8) != 0u8
        }
        if (isDefaultVal) {
            arg.expr = Some(InvalidExpr())
            arg.EnableAttr(Attribute.HAS_INITIAL)
            return Some(arg)
        }
        let argOperands = reader.VectorField(argTable, 12)
        if (argOperands < 0 || reader.VectorLength(argOperands) != 1) {
            return None
        }
        if (let Some(argExpr) <- LoadFlatExpr(reader, reader.VectorU32(argOperands, 0))) {
            arg.expr = Some(argExpr)
            return Some(arg)
        }
        return None
    }

    // Mirrors ExprLoader.cpp:50-56 LoadReturnExpr. Operand 0 = return value sub-expr.
    private func LoadFlatReturnExpr(reader: CjoFlatBuffer, exprTable: Int64, exprIndex: UInt32): ReturnExpr {
        let re = ReturnExpr()
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, re)
        }
        // Expr field 4 (slot 12) = operands (uint32 vector of sub-expr indices).
        let operands = reader.VectorField(exprTable, 12)
        if (operands >= 0 && reader.VectorLength(operands) >= 1) {
            re.expr = LoadFlatExpr(reader, reader.VectorU32(operands, 0))
        }
        re.EnableAttr(Attribute.IMPORTED)
        return re
    }

    // Mirrors ExprLoader.cpp:361-381 LoadBlock + BlockInfo (fbs:483-485). operands[i] is an Expr when
    // BlockInfo.isExpr[i] is true, else a Decl; the trailing isExpr entry is the 'unsafe' flag.
    private func LoadFlatBlock(reader: CjoFlatBuffer, exprTable: Int64, exprIndex: UInt32): Block {
        let block = Block()
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, block)
        }
        // Expr field 8 (slot 20) = info (BlockInfo); BlockInfo field 0 (slot 4) = isExpr bool vector.
        let infoTable = reader.OffsetField(exprTable, 20)
        let isExprVec = if (infoTable >= 0) { reader.VectorField(infoTable, 4) } else { -1 }
        let operands = reader.VectorField(exprTable, 12)
        if (operands >= 0) {
            let size = reader.VectorLength(operands)
            var i = 0
            while (i < size) {
                let childIndex = reader.VectorU32(operands, i)
                let isExpr = isExprVec >= 0 && i < reader.VectorLength(isExprVec) && reader.VectorBool(isExprVec, i)
                if (isExpr) {
                    if (let Some(childExpr) <- LoadFlatExpr(reader, childIndex)) {
                        block.body.add(childExpr)
                    }
                } else {
                    if (let Some(childRecord) <- GetFormatDeclByIndexImpl(childIndex)) {
                        if (let Some(childDecl) <- EnsureFlatDecl(childRecord)) {
                            block.body.add(childDecl)
                        }
                    }
                }
                i++
            }
            // Trailing isExpr entry encodes the block's 'unsafe' attribute (ExprWriter.cpp:538).
            if (isExprVec >= 0 && reader.VectorLength(isExprVec) > size && reader.VectorBool(isExprVec, size)) {
                block.EnableAttr(Attribute.UNSAFE)
            }
        }
        block.EnableAttr(Attribute.IMPORTED)
        return block
    }

    // Mirrors ExprLoader.cpp:141-152 LoadLitConstExpr + LitConstInfo (fbs:446-450).
    private func LoadFlatLitConstExpr(reader: CjoFlatBuffer, exprTable: Int64, exprIndex: UInt32): LitConstExpr {
        // Expr field 7 (slot 18) = info_type, field 8 (slot 20) = info (LitConstInfo table).
        let infoTable = reader.OffsetField(exprTable, 20)
        let lce = LitConstExpr()
        if (!allLoadedExprs.contains(exprIndex)) {
            RecordExpr(exprIndex, lce)
        }
        CreateAndLoadBasicInfo(reader, exprTable, lce)
        if (infoTable >= 0) {
            // LitConstInfo field 0 (slot 4) strValue, 1 (slot 6) constKind, 2 (slot 8) strKind.
            lce.stringValue = reader.StringField(infoTable, 4)
            lce.kind = FlatToLitConstKind(reader.U8Field(infoTable, 6, 0u8))
            lce.stringKind = FlatToStringKind(reader.U8Field(infoTable, 8, 0u8))
        }
        lce.rawString = lce.stringValue
        // ExprLoader.cpp:148-150: compute codepoints for RUNE/STRING literals.
        if (lce.kind == LitConstKind.RUNE || lce.kind == LitConstKind.STRING) {
            for (point in StringConvertor.UTF8ToCodepoint(lce.stringValue)) {
                lce.codepoint.add(point)
            }
        }
        lce.EnableAttr(Attribute.IMPORTED)
        return lce
    }

    func LoadFlatVarWithPatternInfo(reader: CjoFlatBuffer, record: CjoFlatDecl,
        varDecl: VarWithPatternDecl): Unit {
        let infoTable = reader.OffsetField(record.table, 38)
        if (infoTable < 0) {
            return
        }
        varDecl.isVar = reader.U8Field(infoTable, 4, 0u8) != 0u8
        varDecl.isConst = reader.U8Field(infoTable, 6, 0u8) != 0u8
        // Mirrors ASTLoader.cpp:742-743: initializer is field 3, irrefutablePattern is field 2.
        if (let Some(initializer) <- LoadFlatExpr(reader, reader.U32Field(infoTable, 10, 0u32))) {
            varDecl.initializer = Some(initializer)
        }
        varDecl.irrefutablePattern = LoadFlatPattern(reader, reader.OffsetField(infoTable, 8))
    }

    // Mirrors ExprLoader.cpp:534-634 and ReferenceLoader.cpp:745-785 for cjo Pattern records.
    private func LoadFlatPattern(reader: CjoFlatBuffer, patternTable: Int64): Option<Pattern> {
        if (patternTable < 0) {
            return None
        }
        let kind = reader.U8Field(patternTable, 4, 0u8)
        let pattern = if (kind == UInt8(MF_PATTERN_KIND_CONST_PATTERN)) {
            LoadFlatConstPattern(reader, patternTable)
        } else if (kind == UInt8(MF_PATTERN_KIND_WILDCARD_PATTERN)) {
            WildcardPattern()
        } else if (kind == UInt8(MF_PATTERN_KIND_VAR_PATTERN)) {
            LoadFlatVarPattern(reader, patternTable)
        } else if (kind == UInt8(MF_PATTERN_KIND_TUPLE_PATTERN)) {
            LoadFlatTuplePattern(reader, patternTable)
        } else if (kind == UInt8(MF_PATTERN_KIND_TYPE_PATTERN)) {
            LoadFlatTypePattern(reader, patternTable)
        } else if (kind == UInt8(MF_PATTERN_KIND_ENUM_PATTERN)) {
            LoadFlatEnumPattern(reader, patternTable)
        } else if (kind == UInt8(MF_PATTERN_KIND_EXCEPT_TYPE_PATTERN)) {
            LoadFlatExceptTypePattern(reader, patternTable)
        } else if (kind == UInt8(MF_PATTERN_KIND_COMMAND_TYPE_PATTERN)) {
            LoadFlatCommandTypePattern(reader, patternTable)
        } else {
            return None
        }
        pattern.begin = LoadFlatPosition(reader, reader.TableField(patternTable, 6))
        pattern.end = LoadFlatPosition(reader, reader.TableField(patternTable, 8))
        return Some(pattern)
    }

    private func LoadFlatConstPattern(reader: CjoFlatBuffer, patternTable: Int64): ConstPattern {
        let pattern = ConstPattern()
        let exprs = reader.VectorField(patternTable, 14)
        if (exprs >= 0 && reader.VectorLength(exprs) >= 1) {
            pattern.literal = LoadFlatExpr(reader, reader.VectorU32(exprs, 0))
            // SaveConstPattern stores the resolved equality call after the literal for overloaded ==.
            if (reader.VectorLength(exprs) > 1) {
                let call = LoadFlatExpr(reader, reader.VectorU32(exprs, 1)).flatMap({ expr => expr as CallExpr })
                pattern.operatorCallExpr = call ?? throw IllegalStateException("invalid CJO constant pattern operator call")
            }
        }
        return pattern
    }

    private func LoadFlatVarPattern(reader: CjoFlatBuffer, patternTable: Int64): VarPattern {
        let pattern = VarPattern()
        let exprs = reader.VectorField(patternTable, 14)
        if (exprs >= 0 && reader.VectorLength(exprs) >= 1) {
            let declIndex = reader.VectorU32(exprs, 0)
            if (let Some(record) <- GetFormatDeclByIndexImpl(declIndex)) {
                if (let Some(decl) <- EnsureFlatDecl(record)) {
                    if (let Some(varDecl) <- (decl as VarDecl)) {
                        pattern.varDecl = Some(varDecl)
                        varDecl.parentPattern = pattern
                    }
                }
            }
        }
        return pattern
    }

    private func LoadFlatTuplePattern(reader: CjoFlatBuffer, patternTable: Int64): TuplePattern {
        let pattern = TuplePattern()
        LoadFlatChildPatterns(reader, patternTable, pattern.patterns)
        return pattern
    }

    private func LoadFlatTypePattern(reader: CjoFlatBuffer, patternTable: Int64): TypePattern {
        let pattern = TypePattern()
        let children = reader.VectorField(patternTable, 10)
        if (children >= 0 && reader.VectorLength(children) >= 1) {
            pattern.pattern = LoadFlatPattern(reader, reader.VectorOffsetElement(children, 0))
        }
        pattern.matchBeforeRuntime = reader.U8Field(patternTable, 20, 0u8) != 0u8
        pattern.needRuntimeTypeCheck = reader.U8Field(patternTable, 22, 0u8) != 0u8
        return pattern
    }

    private func LoadFlatEnumPattern(reader: CjoFlatBuffer, patternTable: Int64): EnumPattern {
        let pattern = EnumPattern()
        LoadFlatChildPatterns(reader, patternTable, pattern.patterns)
        let exprs = reader.VectorField(patternTable, 14)
        if (exprs >= 0 && reader.VectorLength(exprs) >= 1) {
            pattern.constructor = LoadFlatExpr(reader, reader.VectorU32(exprs, 0))
        }
        return pattern
    }

    private func LoadFlatExceptTypePattern(reader: CjoFlatBuffer, patternTable: Int64): ExceptTypePattern {
        let pattern = ExceptTypePattern()
        let children = reader.VectorField(patternTable, 10)
        if (children >= 0 && reader.VectorLength(children) >= 1) {
            pattern.pattern = LoadFlatPattern(reader, reader.VectorOffsetElement(children, 0))
        }
        return pattern
    }

    private func LoadFlatCommandTypePattern(reader: CjoFlatBuffer, patternTable: Int64): CommandTypePattern {
        let pattern = CommandTypePattern()
        let children = reader.VectorField(patternTable, 10)
        if (children >= 0 && reader.VectorLength(children) >= 1) {
            pattern.pattern = LoadFlatPattern(reader, reader.VectorOffsetElement(children, 0))
        }
        return pattern
    }

    private func LoadFlatChildPatterns(reader: CjoFlatBuffer, patternTable: Int64, out: ArrayList<Pattern>): Unit {
        let children = reader.VectorField(patternTable, 10)
        if (children < 0) {
            return
        }
        var idx: Int64 = 0
        let count = reader.VectorLength(children)
        while (idx < count) {
            if (let Some(child) <- LoadFlatPattern(reader, reader.VectorOffsetElement(children, idx))) {
                out.add(child)
            }
            idx++
        }
    }

    func FlatOverflowStrategy(kind: UInt8): OverflowStrategy {
        if (kind == 0u8) { return OverflowStrategy.NA }
        if (kind == 1u8) { return OverflowStrategy.CHECKED }
        if (kind == 2u8) { return OverflowStrategy.WRAPPING }
        if (kind == 3u8) { return OverflowStrategy.THROWING }
        if (kind == 4u8) { return OverflowStrategy.SATURATING }
        throw IllegalArgumentException("unsupported FlatBuffer OverflowPolicy ${kind}")
    }

    func FlatOperatorKind(kind: UInt8): TokenKind {
        if (kind == 0u8) { return TokenKind.ILLEGAL }
        if (kind == 1u8) { return TokenKind.LSQUARE }
        if (kind == 2u8) { return TokenKind.LPAREN }
        if (kind == 3u8) { return TokenKind.NOT }
        if (kind == 4u8) { return TokenKind.EXP }
        if (kind == 5u8) { return TokenKind.MUL }
        if (kind == 6u8) { return TokenKind.DIV }
        if (kind == 7u8) { return TokenKind.MOD }
        if (kind == 8u8) { return TokenKind.ADD }
        if (kind == 9u8) { return TokenKind.SUB }
        if (kind == 10u8) { return TokenKind.LSHIFT }
        if (kind == 11u8) { return TokenKind.RSHIFT }
        if (kind == 12u8) { return TokenKind.LT }
        if (kind == 13u8) { return TokenKind.LE }
        if (kind == 14u8) { return TokenKind.GT }
        if (kind == 15u8) { return TokenKind.GE }
        if (kind == 16u8) { return TokenKind.EQUAL }
        if (kind == 17u8) { return TokenKind.NOTEQ }
        if (kind == 18u8) { return TokenKind.BITAND }
        if (kind == 19u8) { return TokenKind.BITXOR }
        if (kind == 20u8) { return TokenKind.BITOR }
        if (kind == 21u8) { return TokenKind.INCR }
        if (kind == 22u8) { return TokenKind.DECR }
        if (kind == 23u8) { return TokenKind.IS }
        if (kind == 24u8) { return TokenKind.AS }
        if (kind == 25u8) { return TokenKind.AND }
        if (kind == 26u8) { return TokenKind.OR }
        if (kind == 27u8) { return TokenKind.COALESCING }
        if (kind == 28u8) { return TokenKind.PIPELINE }
        if (kind == 29u8) { return TokenKind.COMPOSITION }
        if (kind == 30u8) { return TokenKind.ASSIGN }
        if (kind == 31u8) { return TokenKind.EXP_ASSIGN }
        if (kind == 32u8) { return TokenKind.MUL_ASSIGN }
        if (kind == 33u8) { return TokenKind.DIV_ASSIGN }
        if (kind == 34u8) { return TokenKind.MOD_ASSIGN }
        if (kind == 35u8) { return TokenKind.ADD_ASSIGN }
        if (kind == 36u8) { return TokenKind.SUB_ASSIGN }
        if (kind == 37u8) { return TokenKind.LSHIFT_ASSIGN }
        if (kind == 38u8) { return TokenKind.RSHIFT_ASSIGN }
        if (kind == 39u8) { return TokenKind.BITAND_ASSIGN }
        if (kind == 40u8) { return TokenKind.BITXOR_ASSIGN }
        if (kind == 41u8) { return TokenKind.BITOR_ASSIGN }
        if (kind == 42u8) { return TokenKind.AND_ASSIGN }
        if (kind == 43u8) { return TokenKind.OR_ASSIGN }
        throw IllegalArgumentException("unsupported FlatBuffer OperatorKind ${kind}")
    }

    func FlatCaptureKind(kind: UInt8): CaptureKind {
        if (kind == 0u8) { return CaptureKind.NO_CAPTURE }
        if (kind == 1u8) { return CaptureKind.CAPTURE_VAR }
        if (kind == 2u8) { return CaptureKind.TRANSITIVE_CAPTURE }
        throw IllegalArgumentException("unsupported FlatBuffer CaptureKind ${kind}")
    }
}
