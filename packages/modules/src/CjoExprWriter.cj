package cjcj::modules

import cjcj::ast.*
import cjcj::basic.DiagKindRefactor
import cjcj::flatbuffers.{FlatBufferBuilder, FlatBufferOffset}
import cjcj::utils.{CJC_ASSERT, CJC_ABORT}
import std.collection.*

extend ASTWriter {
    // Mirrors ASTWriter.cpp:307-310 GetCallee.
    func GetCallee(ce: CallExpr): Option<Decl> {
        if (let Some(resolved) <- ce.resolvedFunction) {
            return resolved
        }
        return ce.baseFunc.getOrThrow().GetTarget()
    }

    // Only get desugared expression. 'ParenExpr' is just a wrapper which can be ignored.
    // Mirrors ASTWriter::ASTWriterImpl::GetRealExpr (ExprWriter.cpp:45-57).
    private func GetRealExpr(expr: Expr): Expr {
        var realExpr = expr
        while (let Some(desugar) <- realExpr.desugarExpr) {
            realExpr = desugar
        }
        if (let Some(pe) <- (realExpr as ParenExpr)) {
            return GetRealExpr(pe.expr.getOrThrow())
        }
        return realExpr
    }

    // ASTWriterImpl.h:336-343 GetExprIndex.
    private func GetExprIndex(expr: Expr): UInt32 {
        let found = savedExprMap.get(GetRealExpr(expr))
        CJC_ASSERT(found.isSome())
        return found.getOrThrow()
    }

    // ExprWriter.cpp:33-43 PackNodeInfo.
    private func PackNodeInfo(node: Node): NodeInfo {
        let ty = if (let Some(nodeTy) <- node.GetTy()) { SaveType(nodeTy) } else { 0u32 }
        let info = NodeInfo(PositionBytes(node.begin), PositionBytes(node.end), ty)
        info.mode = OptionalMode(node.resolvedMode)
        return info
    }

    // ExprWriter.cpp:23-31 SaveBasicNodeInfo, expressed through the generated CreateExpr binding.
    private func SaveBasicNodeInfo(kind: UInt16, operands: FlatBufferOffset, infoType: UInt8,
        exprInfo: FlatBufferOffset, info: NodeInfo): FlatBufferOffset {
        return CreateExpr(builder, kind, info.begin, info.end, info.mapExpr, operands, info.ty, info.ov,
            infoType, exprInfo, tyMode: info.mode)
    }

    // Recursive EXPR-serialization dispatcher. Mirrors ASTWriter::ASTWriterImpl::SaveExpr
    // (ExprWriter.cpp:59-85): (i) GetRealExpr unwrap, (ii) savedExprMap dedup/cycle-safety,
    // (iii) INDEX-PREALLOCATE-THEN-FILL. Child expr offsets are computed first (recursively, with
    // no parent table open); only after children are fully built/closed is the parent expr's table
    // opened — honouring FlatBufferBuilder.StartTable's one-open-table constraint.
    func SaveExpr(expr: Expr): UInt32 {
        let realExpr = GetRealExpr(expr)
        if (let Some(found) <- savedExprMap.get(realExpr)) {
            return found
        }
        let exprIndex = UInt32(allExprs.size + 1)
        allExprs.add(0u32)
        savedExprMap[realExpr] = exprIndex
        let offset = SaveExprByKind(realExpr, expr.overflowStrategy)
        // Overwrite the slot with the actual expr.
        allExprs[Int64(exprIndex) - 1] = offset
        return exprIndex
    }

    // Per-kind dispatch. Bounded faithful slice: RefExpr, MemberAccess, CallExpr, UnaryExpr,
    // BinaryExpr, SubscriptExpr, AssignExpr, JumpExpr, PointerExpr, TypeConvExpr, ThrowExpr, SpawnExpr, TryExpr, WhileExpr, DoWhileExpr,
    // MatchExpr, ForInExpr, IfExpr, Block, ReturnExpr, LitConstExpr, ArrayLit, TupleLit. Other kinds throw
    // a package_unsupport_save diagnostic through SaveUnsupportExpr.
    private func SaveExprByKind(realExpr: Expr, overflowStrategy: OverflowStrategy): FlatBufferOffset {
        let nodeInfo = PackNodeInfo(realExpr)
        nodeInfo.mapExpr = if (let Some(jump) <- (realExpr as JumpExpr)) {
            if (let Some(refLoop) <- jump.refLoop) { GetExprIndex(refLoop) } else { 0u32 }
        } else if (let Some(mapExpr) <- realExpr.mapExpr) {
            GetExprIndex(mapExpr)
        } else {
            0u32
        }
        nodeInfo.ov = OverflowPolicyToFlat(overflowStrategy)
        // Names, member accesses, literals and returns are by far the most frequent expressions, so
        // test for them first instead of after every other kind. These four classes are final and
        // no other tested class is one of their ancestors, so the order cannot change which branch
        // a node takes.
        if (let Some(refExpr) <- (realExpr as RefExpr)) {
            return SaveExpression(refExpr, nodeInfo)
        }
        if (let Some(ma) <- (realExpr as MemberAccess)) {
            return SaveExpression(ma, nodeInfo)
        }
        if (let Some(lce) <- (realExpr as LitConstExpr)) {
            return SaveExpression(lce, nodeInfo)
        }
        if (let Some(re) <- (realExpr as ReturnExpr)) {
            return SaveExpression(re, nodeInfo)
        }
        if (let Some(pte) <- (realExpr as PrimitiveTypeExpr)) {
            return SaveExpression(pte, nodeInfo)
        }
        if (let Some(we) <- (realExpr as WildcardExpr)) {
            return SaveExpression(we, nodeInfo)
        }
        if (let Some(block) <- (realExpr as Block)) {
            return SaveExpression(block, nodeInfo)
        }
        if (let Some(ce) <- (realExpr as CallExpr)) {
            return SaveExpression(ce, nodeInfo)
        }
        if (let Some(ue) <- (realExpr as UnaryExpr)) {
            return SaveExpression(ue, nodeInfo)
        }
        if (let Some(ide) <- (realExpr as IncOrDecExpr)) {
            return SaveExpression(ide, nodeInfo)
        }
        if (let Some(be) <- (realExpr as BinaryExpr)) {
            return SaveExpression(be, nodeInfo)
        }
        if (let Some(se) <- (realExpr as SubscriptExpr)) {
            return SaveExpression(se, nodeInfo)
        }
        if (let Some(ae) <- (realExpr as AssignExpr)) {
            return SaveExpression(ae, nodeInfo)
        }
        if (let Some(je) <- (realExpr as JumpExpr)) {
            return SaveExpression(je, nodeInfo)
        }
        if (let Some(pe) <- (realExpr as PointerExpr)) {
            return SaveExpression(pe, nodeInfo)
        }
        if (let Some(tce) <- (realExpr as TypeConvExpr)) {
            return SaveExpression(tce, nodeInfo)
        }
        if (let Some(ex) <- (realExpr as ExclaveExpr)) {
            let operands = ArrayList<UInt32>()
            operands.add(SaveExpr(ex.body.getOrThrow()))
            return SaveBasicNodeInfo(39u16, builder.CreateVectorU32(operands), 0u8, 0u32, nodeInfo)
        }
        if (let Some(te) <- (realExpr as ThrowExpr)) {
            return SaveExpression(te, nodeInfo)
        }
        if (let Some(se) <- (realExpr as SpawnExpr)) {
            return SaveExpression(se, nodeInfo)
        }
        if (let Some(te) <- (realExpr as TryExpr)) {
            return SaveExpression(te, nodeInfo)
        }
        if (let Some(ie) <- (realExpr as IfExpr)) {
            return SaveExpression(ie, nodeInfo)
        }
        if (let Some(we) <- (realExpr as WhileExpr)) {
            return SaveExpression(we, nodeInfo)
        }
        if (let Some(dwe) <- (realExpr as DoWhileExpr)) {
            return SaveExpression(dwe, nodeInfo)
        }
        if (let Some(me) <- (realExpr as MatchExpr)) {
            return SaveExpression(me, nodeInfo)
        }
        if (let Some(lpd) <- (realExpr as LetPatternDestructor)) {
            return SaveExpression(lpd, nodeInfo)
        }
        if (let Some(fie) <- (realExpr as ForInExpr)) {
            return SaveExpression(fie, nodeInfo)
        }
        if (let Some(ae2) <- (realExpr as ArrayExpr)) {
            return SaveExpression(ae2, nodeInfo)
        }
        if (let Some(al) <- (realExpr as ArrayLit)) {
            return SaveExpression(al, nodeInfo)
        }
        if (let Some(tl) <- (realExpr as TupleLit)) {
            return SaveExpression(tl, nodeInfo)
        }
        if (let Some(le) <- (realExpr as LambdaExpr)) {
            return SaveExpression(le, nodeInfo)
        }
        if (let Some(pe2) <- (realExpr as PerformExpr)) {
            return SaveExpression(pe2, nodeInfo)
        }
        if (let Some(re2) <- (realExpr as ResumeExpr)) {
            return SaveExpression(re2, nodeInfo)
        }
        return SaveUnsupportExpr(realExpr, nodeInfo)
    }

    // Mirrors ExprWriter.cpp:87-95 SaveUnsupportExpr: diagnose the unsupported expression and
    // finish a PackageFormat::Expr with SaveBasicNodeInfo fields, leaving kind as the schema default.
    private func SaveUnsupportExpr(expr: Expr, nodeInfo: NodeInfo): FlatBufferOffset {
        DiagnoseRefactor(diag.AsBasicDiagnosticEngine(), DiagKindRefactor.package_unsupport_save,
            expr, arguments: ["expression", ASTKindName(expr.astKind)]).Emit()
        return SaveBasicNodeInfo(0u16, 0u32, 0u8, 0u32, nodeInfo)
    }

    // Mirrors ExprWriter.cpp:97-103 SaveExpression(PrimitiveTypeExpr). It carries only basic Expr fields.
    private func SaveExpression(_: PrimitiveTypeExpr, nodeInfo: NodeInfo): FlatBufferOffset {
        return SaveBasicNodeInfo(2u16, 0u32, 0u8, 0u32, nodeInfo)
    }

    // Mirrors ExprWriter.cpp:320-332 SaveExpression(PointerExpr): optional operand 0 is
    // a FuncArg, serialized via SaveFuncArg. PointerExpr has no ExprInfo union.
    // ExprKind_PointerExpr is index 15 of enum ExprKind (ModuleFormat.fbs:333-373).
    private func SaveExpression(pe: PointerExpr, nodeInfo: NodeInfo): FlatBufferOffset {
        let operands = ArrayList<UInt32>()
        if (let Some(arg) <- pe.arg) {
            operands.add(SaveFuncArg(arg))
        }
        let operandsVec = builder.CreateVectorU32(operands)

        return SaveBasicNodeInfo(15u16, operandsVec, 0u8, 0u32, nodeInfo)
    }

    // Mirrors ExprWriter.cpp:520-549 SaveExpression(Block) + BlockInfo (fbs:483-485).
    // Child offsets (operands, isExpr bool vector, BlockInfo table) are all built and CLOSED
    // before the Block's Expr table is opened.
    private func SaveExpression(block: Block, nodeInfo: NodeInfo): FlatBufferOffset {
        let operands = ArrayList<UInt32>()
        let childrenCond = ArrayList<Bool>()
        for (node in block.body) {
            if (let Some(childExpr) <- (node as Expr)) {
                operands.add(SaveExpr(childExpr))
                childrenCond.add(true)
            } else if (let Some(childDecl) <- (node as Decl)) {
                operands.add(GetDeclIndex(childDecl))
                childrenCond.add(false)
            } else {
                CJC_ABORT()
            }
        }
        // Save the 'unsafe' condition as the last value (childrenCond has size+1 entries).
        childrenCond.add(block.TestAttr(Attribute.UNSAFE))
        let operandsVec = builder.CreateVectorU32(operands)
        let condVec = builder.CreateVectorBool(childrenCond)
        let info = CreateBlockInfo(builder, condVec)

        return SaveBasicNodeInfo(28u16, operandsVec, 14u8, info, nodeInfo)
    }

    // Mirrors ExprWriter.cpp:507-517 SaveExpression(LambdaExpr): LambdaInfo carries the
    // nested FuncBody and supportMock flag; ExprInfo_LambdaInfo's union tag value is 7.
    private func SaveExpression(le: LambdaExpr, nodeInfo: NodeInfo): FlatBufferOffset {
        if (let None <- le.funcBody) {
            throw IllegalArgumentException("LambdaExpr without FuncBody is not supported in faithful .cjo writer")
        }
        let funcBody = SaveFuncBody(le.funcBody.getOrThrow())
        let info = CreateLambdaInfo(builder, funcBody, le.TestAttr(Attribute.MOCK_SUPPORTED))

        return SaveBasicNodeInfo(27u16, 0u32, 7u8, info, nodeInfo)
    }

    // Mirrors ExprWriter.cpp:203-215 SaveExpression(UnaryExpr): operand 0 is expr and UnaryInfo
    // carries only OP_KIND_MAP.at(ue.op). ExprInfo_UnaryInfo's union tag value is 2 (fbs:412-438).
    private func SaveExpression(ue: UnaryExpr, nodeInfo: NodeInfo): FlatBufferOffset {
        if (let None <- ue.expr) {
            throw IllegalArgumentException("UnaryExpr without operand is not supported in faithful .cjo writer")
        }
        let operands = ArrayList<UInt32>()
        operands.add(SaveExpr(ue.expr.getOrThrow()))
        let operandsVec = builder.CreateVectorU32(operands)
        let info = CreateUnaryInfo(builder, OperatorKindToFlat(ue.op))

        return SaveBasicNodeInfo(8u16, operandsVec, 2u8, info, nodeInfo)
    }

    // Mirrors ExprWriter.cpp:218-230 SaveExpression(IncOrDecExpr): operand 0 is expr and IncOrDecInfo
    // carries only OP_KIND_MAP.at(ide.op). ExprInfo_IncOrDecInfo's union tag value is 4.
    private func SaveExpression(ide: IncOrDecExpr, nodeInfo: NodeInfo): FlatBufferOffset {
        let operands = ArrayList<UInt32>()
        operands.add(SaveExpr(ide.expr.getOrThrow()))
        let operandsVec = builder.CreateVectorU32(operands)
        let info = CreateIncOrDecInfo(builder, OperatorKindToFlat(ide.op))

        return SaveBasicNodeInfo(9u16, operandsVec, 4u8, info, nodeInfo)
    }

    // Mirrors ExprWriter.cpp:427-441 SaveExpression(IfExpr): operands are condExpr, thenBody, and
    // elseBody-or-INVALID_FORMAT_INDEX. There is no IfExprInfo table in ModuleFormat.fbs.
    private func SaveExpression(ie: IfExpr, nodeInfo: NodeInfo): FlatBufferOffset {
        if (let None <- ie.condExpr) {
            throw IllegalArgumentException("IfExpr without condition is not supported in faithful .cjo writer")
        }
        if (let None <- ie.thenBody) {
            throw IllegalArgumentException("IfExpr without then body is not supported in faithful .cjo writer")
        }
        let operands = ArrayList<UInt32>()
        operands.add(SaveExpr(ie.condExpr.getOrThrow()))
        operands.add(SaveExpr(ie.thenBody.getOrThrow()))
        let elseIdx = if (let Some(elseBody) <- ie.elseBody) { SaveExpr(elseBody) } else { 0u32 }
        operands.add(elseIdx)
        let operandsVec = builder.CreateVectorU32(operands)

        return SaveBasicNodeInfo(23u16, operandsVec, 0u8, 0u32, nodeInfo)
    }

    // Mirrors ExprWriter.cpp:347-357 SaveExpression(ThrowExpr): operand 0 is the thrown expr.
    // ExprKind_ThrowExpr is index 17 of enum ExprKind (ModuleFormat.fbs:333-373).
    private func SaveExpression(te: ThrowExpr, nodeInfo: NodeInfo): FlatBufferOffset {
        if (let None <- te.expr) {
            throw IllegalArgumentException("ThrowExpr without expr is not supported in faithful .cjo writer")
        }
        let operands = ArrayList<UInt32>()
        operands.add(SaveExpr(te.expr.getOrThrow()))
        let operandsVec = builder.CreateVectorU32(operands)

        return SaveBasicNodeInfo(17u16, operandsVec, 0u8, 0u32, nodeInfo)
    }

    // Mirrors ExprWriter.cpp:360-370 SaveExpression(PerformExpr): operand 0 is the performed expr.
    private func SaveExpression(pe: PerformExpr, nodeInfo: NodeInfo): FlatBufferOffset {
        let operands = ArrayList<UInt32>()
        operands.add(SaveExpr(pe.expr.getOrThrow()))
        let operandsVec = builder.CreateVectorU32(operands)

        return SaveBasicNodeInfo(37u16, operandsVec, 0u8, 0u32, nodeInfo)
    }

    // Mirrors ExprLoader.cpp:244-247 & ResumeExpr with/throwing payloads.
    // ExprKind_ResumeExpr is index 38 of enum ExprKind (MF_EXPR_KIND_RESUME_EXPR).
    private func SaveExpression(re: ResumeExpr, nodeInfo: NodeInfo): FlatBufferOffset {
        let operands = ArrayList<UInt32>()
        if (re.withExpr.isSome() || re.throwingExpr.isSome()) {
            let withIdx = if (let Some(we) <- re.withExpr) { SaveExpr(we) } else { 0u32 }
            let throwingIdx = if (let Some(te) <- re.throwingExpr) { SaveExpr(te) } else { 0u32 }
            operands.add(withIdx)
            operands.add(throwingIdx)
        }
        let operandsVec = if (operands.isEmpty()) { 0u32 } else { builder.CreateVectorU32(operands) }
        return SaveBasicNodeInfo(38u16, operandsVec, 0u8, 0u32, nodeInfo)
    }

    // Mirrors ExprWriter.cpp:444-474 SaveExpression(TryExpr): operands are tryBlock, each catch block,
    // then a mandatory finallyBlock-or-0 slot. TryInfo owns resource FullIds, catch patterns, and
    // optional algebraic-effect handlers (ExprInfo_TryInfo's union tag value is 15).
    private func SaveExpression(te: TryExpr, nodeInfo: NodeInfo): FlatBufferOffset {
        if (let None <- te.tryBlock) {
            throw IllegalArgumentException("TryExpr without tryBlock is not supported in faithful .cjo writer")
        }
        let resources = ArrayList<FlatBufferOffset>()
        for (resource in te.resourceSpec) {
            let declIndex = GetDeclIndex(resource)
            resources.add(SaveFullId(LOCAL_PACKAGE_INDEX, "", declIndex))
        }
        let operands = ArrayList<UInt32>()
        operands.add(SaveExpr(te.tryBlock.getOrThrow()))
        for (catchBlock in te.catchBlocks) {
            operands.add(SaveExpr(catchBlock))
        }
        let finallyIndex = if (let Some(finallyBlock) <- te.finallyBlock) { SaveExpr(finallyBlock) } else { 0u32 }
        operands.add(finallyIndex)
        let patterns = ArrayList<FlatBufferOffset>()
        for (pattern in te.catchPatterns) {
            patterns.add(SavePattern(pattern))
        }
        var handlerPatternsVec: FlatBufferOffset = 0u32
        var handlerBlocksVec: FlatBufferOffset = 0u32
        var handlerResultTysVec: FlatBufferOffset = 0u32
        if (!te.handlers.isEmpty()) {
            let handlerPatterns = ArrayList<FlatBufferOffset>()
            let handlerBlocks = ArrayList<UInt32>()
            let handlerResultTys = ArrayList<UInt32>()
            for (handler in te.handlers) {
                let pat = handler.commandPattern ?? WildcardPattern()
                handlerPatterns.add(SavePattern(pat))
                let blkIdx = if (let Some(blk) <- handler.block) { SaveExpr(blk) } else { 0u32 }
                handlerBlocks.add(blkIdx)
                let resTyIdx = if (let Some(resTy) <- handler.commandResultTy) { SaveType(resTy) } else { 0u32 }
                handlerResultTys.add(resTyIdx)
            }
            handlerPatternsVec = builder.CreateVectorOffsets(handlerPatterns)
            handlerBlocksVec = builder.CreateVectorU32(handlerBlocks)
            handlerResultTysVec = builder.CreateVectorU32(handlerResultTys)
        }
        let resourcesVec = builder.CreateVectorOffsets(resources)
        let operandsVec = builder.CreateVectorU32(operands)
        let patternsVec = builder.CreateVectorOffsets(patterns)

        let info = CreateTryInfo(builder, resourcesVec, patternsVec,
            handlerPatterns: handlerPatternsVec, handlerBlocks: handlerBlocksVec,
            handlerResultTys: handlerResultTysVec)

        return SaveBasicNodeInfo(24u16, operandsVec, 15u8, info, nodeInfo)
    }

    // Mirrors ExprWriter.cpp:105-111 SaveExpression(WildcardExpr). It carries only basic Expr fields.
    private func SaveExpression(_: WildcardExpr, nodeInfo: NodeInfo): FlatBufferOffset {
        return SaveBasicNodeInfo(1u16, 0u32, 0u8, 0u32, nodeInfo)
    }

    // Mirrors ExprWriter.cpp:125-134 SaveExpression(JumpExpr): no operands; JumpInfo carries isBreak.
    // ExprKind_JumpExpr is index 4 and ExprInfo_JumpInfo is union tag 10 (ModuleFormat.fbs:333-373, 412-432).
    private func SaveExpression(je: JumpExpr, nodeInfo: NodeInfo): FlatBufferOffset {
        let info = CreateJumpInfo(builder, je.isBreak)

        return SaveBasicNodeInfo(4u16, 0u32, 10u8, info, nodeInfo)
    }

    // Mirrors ExprWriter.cpp:551-577 SaveExpression(MatchExpr). MatchInfo carries matchMode
    // (ModuleFormat.fbs:480-482, union tag 13). With a selector, operands are selector followed by
    // MatchCase wrapper indexes; without a selector, operands are MatchCaseOther wrapper indexes.
    private func SaveExpression(me: MatchExpr, nodeInfo: NodeInfo): FlatBufferOffset {
        let operands = ArrayList<UInt32>()
        if (me.matchMode) {
            if (let None <- me.selector) {
                throw IllegalArgumentException("MatchExpr selector mode without selector is not supported")
            }
            operands.add(SaveExpr(me.selector.getOrThrow()))
            for (matchCase in me.matchCases) {
                operands.add(SaveMatchCase(matchCase))
            }
        } else {
            for (matchCase in me.matchCaseOthers) {
                operands.add(SaveMatchCaseOther(matchCase))
            }
        }
        let operandsVec = builder.CreateVectorU32(operands)
        let info = CreateMatchInfo(builder, me.matchMode)

        return SaveBasicNodeInfo(21u16, operandsVec, 13u8, info, nodeInfo)
    }

    // Mirrors ExprWriter.cpp:620-645 SaveMatchCase. MatchCase is stored in allExprs as an Expr table
    // with kind MatchCase=29; operands are patternGuard-or-0 then body, and MatchCaseInfo owns patterns.
    private func SaveMatchCase(mc: MatchCase): UInt32 {
        let exprIndex = UInt32(allExprs.size + 1)
        allExprs.add(0u32)
        let nodeInfo = PackNodeInfo(mc)
        let operands = ArrayList<UInt32>()
        let guardIndex = if (let Some(guard) <- mc.patternGuard) { SaveExpr(guard) } else { 0u32 }
        operands.add(guardIndex)
        let patterns = ArrayList<FlatBufferOffset>()
        for (pattern in mc.patterns) {
            patterns.add(SavePattern(pattern))
        }
        if (let None <- mc.exprOrDecls) {
            throw IllegalArgumentException("MatchCase without body is not supported")
        }
        operands.add(SaveExpr(mc.exprOrDecls.getOrThrow()))
        let operandsVec = builder.CreateVectorU32(operands)
        let patternsVec = builder.CreateVectorOffsets(patterns)
        let info = CreateMatchCaseInfo(builder, patternsVec)

        allExprs[Int64(exprIndex) - 1] = SaveBasicNodeInfo(29u16, operandsVec, 18u8, info, nodeInfo)
        return exprIndex
    }

    // Mirrors ExprWriter.cpp:647-664 SaveMatchCaseOther. MatchCaseOther is stored in allExprs as an
    // Expr table with kind MatchCaseOther=30 and operands matchExpr then body; no info table is used.
    private func SaveMatchCaseOther(mco: MatchCaseOther): UInt32 {
        let exprIndex = UInt32(allExprs.size + 1)
        allExprs.add(0u32)
        let nodeInfo = PackNodeInfo(mco)
        if (let None <- mco.matchExpr) {
            throw IllegalArgumentException("MatchCaseOther without condition is not supported")
        }
        if (let None <- mco.exprOrDecls) {
            throw IllegalArgumentException("MatchCaseOther without body is not supported")
        }
        let operands = ArrayList<UInt32>()
        operands.add(SaveExpr(mco.matchExpr.getOrThrow()))
        operands.add(SaveExpr(mco.exprOrDecls.getOrThrow()))
        let operandsVec = builder.CreateVectorU32(operands)

        allExprs[Int64(exprIndex) - 1] = SaveBasicNodeInfo(30u16, operandsVec, 0u8, 0u32, nodeInfo)
        return exprIndex
    }

    // Mirrors ExprWriter.cpp:579-595 SaveExpression(LetPatternDestructor): operand 0 is the
    // initializer, and LetPatternDestructorInfo owns the serialized pattern list (fbs:490-492).
    private func SaveExpression(lpd: LetPatternDestructor, nodeInfo: NodeInfo): FlatBufferOffset {
        if (let None <- lpd.initializer) {
            throw IllegalArgumentException(
                "LetPatternDestructor without initializer is not supported in faithful .cjo writer")
        }
        let patterns = ArrayList<FlatBufferOffset>()
        for (pattern in lpd.patterns) {
            patterns.add(SavePattern(pattern))
        }
        let initializer = SaveExpr(lpd.initializer.getOrThrow())
        let patternsVec = builder.CreateVectorOffsets(patterns)
        let operands = ArrayList<UInt32>()
        operands.add(initializer)
        let operandsVec = builder.CreateVectorU32(operands)

        let info = CreateLetPatternDestructorInfo(builder, patternsVec)

        return SaveBasicNodeInfo(22u16, operandsVec, 16u8, info, nodeInfo)
    }

    // Mirrors ExprWriter.cpp:598-617 SaveExpression(ForInExpr): operands are inExpression,
    // patternGuard-or-0, then body. ForInInfo owns the loop pattern and ForInKind
    // (ModuleFormat.fbs:493-496, union tag 17). C++ SaveExpr has already unwrapped desugarExpr
    // (ExprWriter.cpp:45-56), so this is the original ForInExpr only when it has no desugarExpr.
    private func SaveExpression(fie: ForInExpr, nodeInfo: NodeInfo): FlatBufferOffset {
        if (let None <- fie.pattern) {
            throw IllegalArgumentException("ForInExpr without pattern is not supported in faithful .cjo writer")
        }
        if (let None <- fie.inExpression) {
            throw IllegalArgumentException("ForInExpr without inExpression is not supported in faithful .cjo writer")
        }
        if (let None <- fie.body) {
            throw IllegalArgumentException("ForInExpr without body is not supported in faithful .cjo writer")
        }
        let pattern = SavePattern(fie.pattern.getOrThrow())
        let operands = ArrayList<UInt32>()
        operands.add(SaveExpr(fie.inExpression.getOrThrow()))
        let guardIndex = if (let Some(guard) <- fie.patternGuard) { SaveExpr(guard) } else { 0u32 }
        operands.add(guardIndex)
        operands.add(SaveExpr(fie.body.getOrThrow()))
        let operandsVec = builder.CreateVectorU32(operands)

        let info = CreateForInInfo(builder, pattern, ForInKindToFlat(fie.forInKind))

        return SaveBasicNodeInfo(35u16, operandsVec, 17u8, info, nodeInfo)
    }

    // Mirrors ExprWriter.cpp:284-299 SaveExpression(AssignExpr): operands are leftValue and
    // rightExpr; AssignInfo carries isCompound plus OP_KIND_MAP.at(ae.op).
    private func SaveExpression(ae: AssignExpr, nodeInfo: NodeInfo): FlatBufferOffset {
        if (let None <- ae.leftValue) {
            throw IllegalArgumentException("AssignExpr without leftValue is not supported in faithful .cjo writer")
        }
        if (let None <- ae.rightExpr) {
            throw IllegalArgumentException("AssignExpr without rightExpr is not supported in faithful .cjo writer")
        }
        let operands = ArrayList<UInt32>()
        operands.add(SaveExpr(ae.leftValue.getOrThrow()))
        operands.add(SaveExpr(ae.rightExpr.getOrThrow()))
        let operandsVec = builder.CreateVectorU32(operands)
        let info = CreateAssignInfo(builder, ae.isCompound, OperatorKindToFlat(ae.op))

        return SaveBasicNodeInfo(13u16, operandsVec, 8u8, info, nodeInfo)
    }

    // Mirrors ExprWriter.cpp:334-345 SaveExpression(TypeConvExpr): operand 0 is the converted expr.
    // ExprKind_TypeConvExpr is index 16 of enum ExprKind (ModuleFormat.fbs:333-373).
    private func SaveExpression(tce: TypeConvExpr, nodeInfo: NodeInfo): FlatBufferOffset {
        if (let None <- tce.expr) {
            throw IllegalArgumentException("TypeConvExpr without expr is not supported in faithful .cjo writer")
        }
        let operands = ArrayList<UInt32>()
        operands.add(SaveExpr(tce.expr.getOrThrow()))
        let operandsVec = builder.CreateVectorU32(operands)

        return SaveBasicNodeInfo(16u16, operandsVec, 0u8, 0u32, nodeInfo)
    }

    // Mirrors ExprWriter.cpp:373-392 SaveExpression(SpawnExpr): optional operand 0 is the
    // thread-context arg. SpawnInfo owns futureObj as a local FullId after the VarDecl is serialized.
    private func SaveExpression(se: SpawnExpr, nodeInfo: NodeInfo): FlatBufferOffset {
        if (let None <- se.futureObj) {
            throw IllegalArgumentException("SpawnExpr without futureObj is not supported in faithful .cjo writer")
        }
        let operands = ArrayList<UInt32>()
        if (let Some(arg) <- se.arg) {
            operands.add(SaveExpr(arg))
        }
        let operandsVec = builder.CreateVectorU32(operands)
        let futureIndex = GetDeclIndex(se.futureObj.getOrThrow())
        let future = SaveFullId(LOCAL_PACKAGE_INDEX, "", futureIndex)
        let info = CreateSpawnInfo(builder, future)

        return SaveBasicNodeInfo(18u16, operandsVec, 19u8, info, nodeInfo)
    }

    // Mirrors ExprWriter.cpp:477-490 SaveExpression(WhileExpr): operands are condExpr and body.
    private func SaveExpression(we: WhileExpr, nodeInfo: NodeInfo): FlatBufferOffset {
        if (let None <- we.condExpr) {
            throw IllegalArgumentException("WhileExpr without condition is not supported in faithful .cjo writer")
        }
        if (let None <- we.body) {
            throw IllegalArgumentException("WhileExpr without body is not supported in faithful .cjo writer")
        }
        let operands = ArrayList<UInt32>()
        operands.add(SaveExpr(we.condExpr.getOrThrow()))
        operands.add(SaveExpr(we.body.getOrThrow()))
        let operandsVec = builder.CreateVectorU32(operands)

        return SaveBasicNodeInfo(25u16, operandsVec, 0u8, 0u32, nodeInfo)
    }

    // Mirrors ExprWriter.cpp:492-505 SaveExpression(DoWhileExpr): operands are body and condExpr.
    private func SaveExpression(dwe: DoWhileExpr, nodeInfo: NodeInfo): FlatBufferOffset {
        if (let None <- dwe.body) {
            throw IllegalArgumentException("DoWhileExpr without body is not supported in faithful .cjo writer")
        }
        if (let None <- dwe.condExpr) {
            throw IllegalArgumentException("DoWhileExpr without condition is not supported in faithful .cjo writer")
        }
        let operands = ArrayList<UInt32>()
        operands.add(SaveExpr(dwe.body.getOrThrow()))
        operands.add(SaveExpr(dwe.condExpr.getOrThrow()))
        let operandsVec = builder.CreateVectorU32(operands)

        return SaveBasicNodeInfo(26u16, operandsVec, 0u8, 0u32, nodeInfo)
    }

    // Lowered tuple comparisons rely on SIDE_EFFECT to evaluate mapped bases only once.
    private func SaveExpression(be: BinaryExpr, nodeInfo: NodeInfo): FlatBufferOffset {
        if (let None <- be.leftExpr) {
            throw IllegalArgumentException("BinaryExpr without left operand is not supported in faithful .cjo writer")
        }
        if (let None <- be.rightExpr) {
            throw IllegalArgumentException("BinaryExpr without right operand is not supported in faithful .cjo writer")
        }
        let operands = ArrayList<UInt32>()
        operands.add(SaveExpr(be.leftExpr.getOrThrow()))
        operands.add(SaveExpr(be.rightExpr.getOrThrow()))
        let operandsVec = builder.CreateVectorU32(operands)
        let info = CreateBinaryInfo(builder, OperatorKindToFlat(be.op), hasSideEffect: be.TestAttr(Attribute.SIDE_EFFECT))

        return SaveBasicNodeInfo(11u16, operandsVec, 3u8, info, nodeInfo)
    }

    // Mirrors ExprWriter.cpp:264-281 SaveExpression(SubscriptExpr): operands are baseExpr followed by
    // indexExprs; SubscriptInfo carries isTupleAccess (ExprInfo union tag 12).
    private func SaveExpression(se: SubscriptExpr, nodeInfo: NodeInfo): FlatBufferOffset {
        if (let None <- se.baseExpr) {
            throw IllegalArgumentException("SubscriptExpr without baseExpr is not supported in faithful .cjo writer")
        }
        let operands = ArrayList<UInt32>()
        operands.add(SaveExpr(se.baseExpr.getOrThrow()))
        for (indexExpr in se.indexExprs) {
            operands.add(SaveExpr(indexExpr))
        }
        let operandsVec = builder.CreateVectorU32(operands)
        let info = CreateSubscriptInfo(builder, se.isTupleAccess)

        return SaveBasicNodeInfo(12u16, operandsVec, 12u8, info, nodeInfo)
    }

    // Mirrors ExprWriter.cpp:302-317 SaveExpression(ArrayExpr): operands are FuncArg wrapper indexes,
    // ArrayInfo carries initFunc and isValueArray.
    private func SaveExpression(ae: ArrayExpr, nodeInfo: NodeInfo): FlatBufferOffset {
        let operands = ArrayList<UInt32>()
        for (arg in ae.args) {
            operands.add(SaveFuncArg(arg))
        }
        let operandsVec = builder.CreateVectorU32(operands)
        let initFunc = if (let Some(decl) <- ae.initFunc) { CreateFullIdForDecl(decl) } else { CreateInvalidFullId() }
        let info = CreateArrayInfo(builder, initFunc, ae.isValueArray)

        return SaveBasicNodeInfo(14u16, operandsVec, 9u8, info, nodeInfo)
    }

    // Mirrors ExprWriter.cpp:395-410 SaveExpression(ArrayLit): operands are element expressions and
    // ArrayInfo carries initFunc. isValueArray remains the schema default false for ArrayLit.
    private func SaveExpression(al: ArrayLit, nodeInfo: NodeInfo): FlatBufferOffset {
        let operands = ArrayList<UInt32>()
        for (child in al.children) {
            operands.add(SaveExpr(child))
        }
        let operandsVec = builder.CreateVectorU32(operands)
        let initFunc = if (let Some(decl) <- al.initFunc) { CreateFullIdForDecl(decl) } else { CreateInvalidFullId() }
        let info = CreateArrayInfo(builder, initFunc, false)

        return SaveBasicNodeInfo(19u16, operandsVec, 9u8, info, nodeInfo)
    }

    // Mirrors ExprWriter.cpp:413-424 SaveExpression(TupleLit): operands are element expressions; no
    // ExprInfo table is used.
    private func SaveExpression(tl: TupleLit, nodeInfo: NodeInfo): FlatBufferOffset {
        let operands = ArrayList<UInt32>()
        for (child in tl.children) {
            operands.add(SaveExpr(child))
        }
        let operandsVec = builder.CreateVectorU32(operands)

        return SaveBasicNodeInfo(20u16, operandsVec, 0u8, 0u32, nodeInfo)
    }

    // Mirrors ExprWriter.cpp:179-200 SaveExpression(CallExpr): operand 0 is baseFunc, following
    // operands are FuncArg wrapper indices from desugarArgs if present, else args. CallInfo follows
    // ModuleFormat.fbs:433-436 and ExprInfo_CallInfo's union tag value is 1 (fbs:412-432).
    private func SaveExpression(ce: CallExpr, nodeInfo: NodeInfo): FlatBufferOffset {
        if (let None <- ce.baseFunc) {
            throw IllegalArgumentException("CallExpr without baseFunc is not supported in faithful .cjo writer")
        }
        let operands = ArrayList<UInt32>()
        operands.add(SaveExpr(ce.baseFunc.getOrThrow()))
        if (let Some(desugarArgs) <- ce.desugarArgs) {
            for (arg in desugarArgs) {
                operands.add(SaveFuncArg(arg.getOrThrow()))
            }
        } else {
            for (arg in ce.args) {
                operands.add(SaveFuncArg(arg))
            }
        }
        let operandsVec = builder.CreateVectorU32(operands)
        let info = CreateCallInfo(builder, ce.TestAttr(Attribute.SIDE_EFFECT), CallKindToFlat(ce.callKind))

        return SaveBasicNodeInfo(7u16, operandsVec, 1u8, info, nodeInfo)
    }

    // Mirrors ExprWriter.cpp:667-687 SaveFuncArg. FuncArg is stored in allExprs as an Expr table
    // without Expr.kind; its info is FuncArgInfo (ModuleFormat.fbs:473-476), union tag 11.
    private func SaveFuncArg(arg: FuncArg): UInt32 {
        let exprIndex = UInt32(allExprs.size + 1)
        allExprs.add(0u32)
        let nodeInfo = PackNodeInfo(arg)
        let isDefaultVal = arg.TestAttr(Attribute.HAS_INITIAL)
        let operands = ArrayList<UInt32>()
        if (!isDefaultVal) {
            if (let None <- arg.expr) {
                throw IllegalArgumentException("FuncArg without expr is not supported in faithful .cjo writer")
            }
            operands.add(SaveExpr(arg.expr.getOrThrow()))
        }
        let operandsVec = builder.CreateVectorU32(operands)
        let info = CreateFuncArgInfo(builder, arg.withInout, isDefaultVal)

        allExprs[Int64(exprIndex) - 1] = SaveBasicNodeInfo(0u16, operandsVec, 11u8, info, nodeInfo)
        return exprIndex
    }

    // Mirrors ExprWriter.cpp:689-718 SavePattern dispatch. VarOrEnumPattern is not represented in
    // ModuleFormat.fbs, so the desugared pattern is serialized directly as in C++ lines 708-711.
    func SavePattern(pattern: Pattern): FlatBufferOffset {
        if (let Some(cp) <- (pattern as ConstPattern)) {
            return SaveConstPattern(cp)
        }
        if (let Some(wp) <- (pattern as WildcardPattern)) {
            return SaveWildcardPattern(wp)
        }
        if (let Some(vp) <- (pattern as VarPattern)) {
            return SaveVarPattern(vp)
        }
        if (let Some(tp) <- (pattern as TuplePattern)) {
            return SaveTuplePattern(tp)
        }
        if (let Some(tp2) <- (pattern as TypePattern)) {
            return SaveTypePattern(tp2)
        }
        if (let Some(ep) <- (pattern as EnumPattern)) {
            return SaveEnumPattern(ep)
        }
        if (let Some(etp) <- (pattern as ExceptTypePattern)) {
            return SaveExceptTypePattern(etp)
        }
        if (let Some(ctp) <- (pattern as CommandTypePattern)) {
            return SaveCommandTypePattern(ctp)
        }
        if (let Some(vep) <- (pattern as VarOrEnumPattern)) {
            if (let Some(realPattern) <- vep.pattern) {
                return SavePattern(realPattern)
            }
        }
        CJC_ABORT()
        return 0u32
    }

    // Mirrors ExprWriter.cpp:720-737 SaveConstPattern: exprs contains literal and optional
    // operatorCallExpr; types contains the pattern ty at index 0 (fbs:527-536).
    private func SaveConstPattern(cp: ConstPattern): FlatBufferOffset {
        if (let None <- cp.literal) {
            throw IllegalArgumentException("ConstPattern without literal is not supported in faithful .cjo writer")
        }
        let exprs = ArrayList<UInt32>()
        exprs.add(SaveExpr(cp.literal.getOrThrow()))
        if (let Some(operatorCallExpr) <- cp.operatorCallExpr) {
            exprs.add(SaveExpr(operatorCallExpr))
        }
        let exprsVec = builder.CreateVectorU32(exprs)
        let typesVec = SavePatternTypeVector(cp)
        return SavePatternTable(1u8, cp, patterns: 0u32, types: typesVec, exprs: exprsVec)
    }

    // Mirrors ExprWriter.cpp:740-749 SaveWildcardPattern.
    private func SaveWildcardPattern(wp: WildcardPattern): FlatBufferOffset {
        return SavePatternTable(2u8, wp, types: SavePatternTypeVector(wp))
    }

    // Mirrors ExprWriter.cpp:752-765 SaveVarPattern: exprs[0] is the VarDecl index, whose Decl.type
    // serializes the bound variable ty through the regular declaration/type path.
    private func SaveVarPattern(vp: VarPattern): FlatBufferOffset {
        if (let None <- vp.varDecl) {
            throw IllegalArgumentException("VarPattern without VarDecl is not supported in faithful .cjo writer")
        }
        let varDecl = vp.varDecl.getOrThrow()
        let declIndex = GetDeclIndex(varDecl)
        let exprs = ArrayList<UInt32>()
        exprs.add(declIndex)
        let exprsVec = builder.CreateVectorU32(exprs)
        return SavePatternTable(3u8, vp, types: SavePatternTypeVector(vp), exprs: exprsVec)
    }

    // Mirrors ExprWriter.cpp:768-783 SaveTuplePattern.
    private func SaveTuplePattern(tp: TuplePattern): FlatBufferOffset {
        let patterns = ArrayList<FlatBufferOffset>()
        for (pattern in tp.patterns) {
            patterns.add(SavePattern(pattern))
        }
        let patternsVec = builder.CreateVectorOffsets(patterns)
        return SavePatternTable(4u8, tp, patterns: patternsVec, types: SavePatternTypeVector(tp))
    }

    // Mirrors ExprWriter.cpp:786-801 SaveTypePattern.
    private func SaveTypePattern(tp: TypePattern): FlatBufferOffset {
        if (let None <- tp.pattern) {
            throw IllegalArgumentException("TypePattern without child pattern is not supported in faithful .cjo writer")
        }
        let patterns = ArrayList<FlatBufferOffset>()
        patterns.add(SavePattern(tp.pattern.getOrThrow()))
        let patternsVec = builder.CreateVectorOffsets(patterns)
        return SavePatternTable(5u8, tp, patterns: patternsVec, types: SavePatternTypeVector(tp),
            matchBeforeRuntime: tp.matchBeforeRuntime, needRuntimeTypeCheck: tp.needRuntimeTypeCheck)
    }

    // Mirrors ExprWriter.cpp:804-823 SaveEnumPattern.
    private func SaveEnumPattern(ep: EnumPattern): FlatBufferOffset {
        if (let None <- ep.constructor) {
            throw IllegalArgumentException("EnumPattern without constructor is not supported in faithful .cjo writer")
        }
        let exprs = ArrayList<UInt32>()
        exprs.add(SaveExpr(ep.constructor.getOrThrow()))
        let exprsVec = builder.CreateVectorU32(exprs)
        let patterns = ArrayList<FlatBufferOffset>()
        for (pattern in ep.patterns) {
            patterns.add(SavePattern(pattern))
        }
        let patternsVec = builder.CreateVectorOffsets(patterns)
        return SavePatternTable(6u8, ep, patterns: patternsVec, types: SavePatternTypeVector(ep), exprs: exprsVec)
    }

    // Mirrors ExprWriter.cpp:826-843 SaveExceptTypePattern.
    private func SaveExceptTypePattern(etp: ExceptTypePattern): FlatBufferOffset {
        let patterns = ArrayList<FlatBufferOffset>()
        patterns.add(SavePattern(etp.pattern.getOrThrow()))
        let patternsVec = builder.CreateVectorOffsets(patterns)
        let types = ArrayList<UInt32>()
        types.add(SavePatternTy(etp))
        for (typeNode in etp.types) {
            types.add(SaveType(typeManager.ObtainsAliasType(Some(typeNode)).getOrThrow()))
        }
        let typesVec = builder.CreateVectorU32(types)
        return SavePatternTable(7u8, etp, patterns: patternsVec, types: typesVec, additionalTypes: etp.types.toArray())
    }

    // Mirrors ExprWriter.cpp:846-863 SaveCommandTypePattern.
    private func SaveCommandTypePattern(ctp: CommandTypePattern): FlatBufferOffset {
        let patterns = ArrayList<FlatBufferOffset>()
        patterns.add(SavePattern(ctp.pattern.getOrThrow()))
        let patternsVec = builder.CreateVectorOffsets(patterns)
        let types = ArrayList<UInt32>()
        types.add(SavePatternTy(ctp))
        for (typeNode in ctp.types) {
            types.add(SaveType(typeManager.ObtainsAliasType(Some(typeNode)).getOrThrow()))
        }
        let typesVec = builder.CreateVectorU32(types)
        return SavePatternTable(8u8, ctp, patterns: patternsVec, types: typesVec, additionalTypes: ctp.types.toArray())
    }

    private func SavePatternTypeVector(pattern: Pattern): FlatBufferOffset {
        let types = ArrayList<UInt32>()
        types.add(SavePatternTy(pattern))
        return builder.CreateVectorU32(types)
    }

    private func SavePatternTy(pattern: Pattern): UInt32 {
        if (let Some(ty) <- pattern.GetTy()) {
            return SaveType(ty)
        }
        return 0u32
    }

    private func SavePatternTable(kind: UInt8, pattern: Pattern, patterns!: FlatBufferOffset = 0u32,
        types!: FlatBufferOffset = 0u32, exprs!: FlatBufferOffset = 0u32, matchBeforeRuntime!: Bool = false,
        needRuntimeTypeCheck!: Bool = false, additionalTypes!: Array<Type> = []): FlatBufferOffset {
        let nodeInfo = PackNodeInfo(pattern)
        var tyModes = 0u32
        if (nodeInfo.mode != 0u32 || additionalTypes.any({ t => t.resolvedMode != ASTMode.NOT })) {
            let modes = ArrayList<FlatBufferOffset>()
            modes.add(if (nodeInfo.mode != 0u32) { nodeInfo.mode } else { SaveMode(ASTMode.NOT) })
            for (typeNode in additionalTypes) { modes.add(SaveMode(typeNode.resolvedMode)) }
            tyModes = builder.CreateVectorOffsets(modes)
        }
        return CreatePattern(builder, Int64(kind), nodeInfo.begin, nodeInfo.end, patterns, types, exprs, 0u32, 0u32,
            matchBeforeRuntime, needRuntimeTypeCheck, tyModes: tyModes)
    }

    // Mirrors ExprWriter.cpp:136-157 SaveExpression(MemberAccess), using ReferenceInfo from
    // ModuleFormat.fbs:451-457. Base expr, target FullId, instTys vector, and info table are all
    // built and closed before the parent Expr table opens.
    private func SaveExpression(ma: MemberAccess, nodeInfo: NodeInfo): FlatBufferOffset {
        if (let None <- ma.baseExpr) {
            throw IllegalArgumentException("MemberAccess without base expr is not supported in faithful .cjo writer")
        }
        let baseIdx = SaveExpr(ma.baseExpr.getOrThrow())
        let operands = ArrayList<UInt32>()
        operands.add(baseIdx)
        let operandsVec = builder.CreateVectorU32(operands)
        let info = SaveReferenceInfo(ma.field, ma.target, ma.instTys, ma.matchedParentTy)

        return SaveBasicNodeInfo(5u16, operandsVec, 6u8, info, nodeInfo)
    }

    // Mirrors ExprWriter.cpp:159-177 SaveExpression(RefExpr), including the genericDecl target
    // normalization at ExprWriter.cpp:162 before writing ReferenceInfo (fbs:451-457).
    private func SaveExpression(re: RefExpr, nodeInfo: NodeInfo): FlatBufferOffset {
        let refTarget: Option<Decl> = if (let Some(target) <- re.ref.target) {
            if (let Some(genericDecl) <- target.genericDecl) {
                Some(genericDecl)
            } else {
                Some(target)
            }
        } else {
            None
        }
        let info = SaveReferenceInfo(re.ref.identifier, refTarget, re.instTys, re.matchedParentTy)

        return SaveBasicNodeInfo(6u16, 0u32, 6u8, info, nodeInfo)
    }

    private func SaveReferenceInfo(reference: SrcIdentifier, target: Option<Decl>, instTys: ArrayList<Ty>,
        matchedParentTy: Option<Ty>): FlatBufferOffset {
        let referenceOffset = builder.CreateString(reference.Val())
        let targetOffset = if (let Some(targetDecl) <- target) {
            CreateFullIdForDecl(targetDecl)
        } else {
            CreateInvalidFullId()
        }
        let types = ArrayList<UInt32>()
        for (ty in instTys) {
            types.add(SaveType(ty))
        }
        let tyVec = builder.CreateVectorU32(types)
        let parentTy = if (let Some(ty) <- matchedParentTy) { SaveType(ty) } else { 0u32 }
        return CreateReferenceInfo(builder, referenceOffset, targetOffset, tyVec, parentTy, isRaw: reference.IsRaw())
    }

    // Mirrors ExprWriter.cpp:113-123 SaveExpression(ReturnExpr).
    // The operand (return value) sub-expr is saved (and closed) before the Expr table is opened.
    private func SaveExpression(re: ReturnExpr, nodeInfo: NodeInfo): FlatBufferOffset {
        if (let None <- re.expr) {
            throw IllegalArgumentException("ReturnExpr without operand is not supported in this slice")
        }
        let subExprIdx = SaveExpr(re.expr.getOrThrow())
        let operands = ArrayList<UInt32>()
        operands.add(subExprIdx)
        let operandsVec = builder.CreateVectorU32(operands)

        return SaveBasicNodeInfo(3u16, operandsVec, 0u8, 0u32, nodeInfo)
    }

    // Mirrors ExprWriter.cpp:233-244 SaveExpression(LitConstExpr) + LitConstInfo (fbs:446-450).
    private func SaveExpression(lce: LitConstExpr, nodeInfo: NodeInfo): FlatBufferOffset {
        let strValue = builder.CreateString(lce.stringValue)
        let info = CreateLitConstInfo(builder, strValue, LitConstKindToFlat(lce.kind),
            StringKindToFlat(lce.stringKind))

        return SaveBasicNodeInfo(10u16, 0u32, 5u8, info, nodeInfo)
    }

    private func ForInKindToFlat(kind: ForInKind): UInt8 {
        match (kind) {
            case ForInKind.FORIN_INVALID => 0u8
            case ForInKind.FORIN_RANGE => 1u8
            case ForInKind.FORIN_STRING => 2u8
            case ForInKind.FORIN_ITER => 3u8
        }
    }
}
