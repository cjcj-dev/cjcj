package cjcj::parse

import cjcj::ast.{AsmOperandKindIndex, PointerExpr}
import cjcj::utils.CJC_ASSERT
import std.collection.*

extend ASTHasherImpl {
    func Hash<T>(node: Option<T>, mode!: Int64 = ALL): UInt64 where T <: Node {
        Hash(node ?? return value, mode: mode)
    }

    private func HashAsmOperands(operands: ArrayList<AsmOperand>, mode: Int64): Unit {
        for (op in operands) {
            CombineHash(AsmOperandKindIndex(op.kind))
            CombineHash(op.name)
            CombineHash(op.regSpec)
            CombineHash(op.regIsQuoted)
            CombineHash(op.isSplitInOut)
            CombineHash(op.isWildcardOut)
            SuperHash(op.inExpr, mode: mode)
            if (op.isSplitInOut || op.inExpr.isNone()) {
                SuperHash(op.outExpr, mode: mode)
            }
        }
    }

    func Hash(node: Node, mode!: Int64 = ALL): UInt64 {
        match ((node.astKind, node)) {
            case (ASTKind.ANNOTATION, n: Annotation) => HashAnnotation(n, mode: mode)
            case (ASTKind.ARRAY_EXPR, n: ArrayExpr) => HashArrayExpr(n, mode: mode)
            case (ASTKind.ARRAY_LIT, n: ArrayLit) => HashArrayLit(n, mode: mode)
            case (ASTKind.AS_EXPR, n: AsExpr) => HashAsExpr(n, mode: mode)
            case (ASTKind.ASSIGN_EXPR, n: AssignExpr) => HashAssignExpr(n, mode: mode)
            case (ASTKind.BINARY_EXPR, n: BinaryExpr) => HashBinaryExpr(n, mode: mode)
            case (ASTKind.BLOCK, n: Block) => HashBlock(n, mode: mode)
            case (ASTKind.CALL_EXPR, n: CallExpr) => HashCallExpr(n, mode: mode)
            case (ASTKind.COMMAND_TYPE_PATTERN, n: CommandTypePattern) => HashCommandTypePattern(n, mode: mode)
            case (ASTKind.CONST_PATTERN, n: ConstPattern) => HashConstPattern(n, mode: mode)
            case (ASTKind.CONSTANT_TYPE, n: ConstantType) => HashConstantType(n, mode: mode)
            case (ASTKind.DO_WHILE_EXPR, n: DoWhileExpr) => HashDoWhileExpr(n, mode: mode)
            case (ASTKind.ENUM_PATTERN, n: EnumPattern) => HashEnumPattern(n, mode: mode)
            case (ASTKind.EXCEPT_TYPE_PATTERN, n: ExceptTypePattern) => HashExceptTypePattern(n, mode: mode)
            case (ASTKind.FOR_IN_EXPR, n: ForInExpr) => HashForInExpr(n, mode: mode)
            case (ASTKind.FUNC_ARG, n: FuncArg) => HashFuncArg(n, mode: mode)
            case (ASTKind.FUNC_BODY, n: FuncBody) => HashFuncBody(n, mode: mode)
            case (ASTKind.FUNC_DECL, n: FuncDecl) => HashFuncDecl(n, mode: mode)
            case (ASTKind.FUNC_PARAM, n: FuncParam) => HashFuncParam(n, mode: mode)
            case (ASTKind.FUNC_PARAM_LIST, n: FuncParamList) => HashFuncParamList(n, mode: mode)
            case (ASTKind.FUNC_TYPE, n: FuncType) => HashFuncType(n, mode: mode)
            case (ASTKind.GENERIC, n: Generic) => HashGeneric(n, mode: mode)
            case (ASTKind.GENERIC_CONSTRAINT, n: GenericConstraint) => HashGenericConstraint(n, mode: mode)
            case (ASTKind.GENERIC_PARAM_DECL, n: GenericParamDecl) => HashGenericParamDecl(n, mode: mode)
            case (ASTKind.IF_AVAILABLE_EXPR, n: IfAvailableExpr) => HashIfAvailableExpr(n, mode: mode)
            case (ASTKind.IF_EXPR, n: IfExpr) => HashIfExpr(n, mode: mode)
            case (ASTKind.IMPORT_SPEC, n: ImportSpec) => HashImportSpec(n, mode: mode)
            case (ASTKind.INC_OR_DEC_EXPR, n: IncOrDecExpr) => HashIncOrDecExpr(n, mode: mode)
            case (ASTKind.INTERPOLATION_EXPR, n: InterpolationExpr) => HashInterpolationExpr(n, mode: mode)
            case (ASTKind.INVALID_EXPR, n: InvalidExpr) => HashInvalidExpr(n, mode: mode)
            case (ASTKind.IS_EXPR, n: IsExpr) => HashIsExpr(n, mode: mode)
            case (ASTKind.JUMP_EXPR, n: JumpExpr) => HashJumpExpr(n, mode: mode)
            case (ASTKind.LAMBDA_EXPR, n: LambdaExpr) => HashLambdaExpr(n, mode: mode)
            case (ASTKind.LET_PATTERN_DESTRUCTOR, n: LetPatternDestructor) => HashLetPatternDestructor(n, mode: mode)
            case (ASTKind.LIT_CONST_EXPR, n: LitConstExpr) => HashLitConstExpr(n, mode: mode)
            case (ASTKind.MATCH_CASE, n: MatchCase) => HashMatchCase(n, mode: mode)
            case (ASTKind.MATCH_CASE_OTHER, n: MatchCaseOther) => HashMatchCaseOther(n, mode: mode)
            case (ASTKind.MATCH_EXPR, n: MatchExpr) => HashMatchExpr(n, mode: mode)
            case (ASTKind.MEMBER_ACCESS, n: MemberAccess) => HashMemberAccess(n, mode: mode)
            case (ASTKind.OPTION_TYPE, n: OptionType) => HashOptionType(n, mode: mode)
            case (ASTKind.OPTIONAL_CHAIN_EXPR, n: OptionalChainExpr) => HashOptionalChainExpr(n, mode: mode)
            case (ASTKind.OPTIONAL_EXPR, n: OptionalExpr) => HashOptionalExpr(n, mode: mode)
            case (ASTKind.PACKAGE_SPEC, n: PackageSpec) => HashPackageSpec(n, mode: mode)
            case (ASTKind.PAREN_EXPR, n: ParenExpr) => HashParenExpr(n, mode: mode)
            case (ASTKind.PAREN_TYPE, n: ParenType) => HashParenType(n, mode: mode)
            case (ASTKind.PERFORM_EXPR, n: PerformExpr) => HashPerformExpr(n, mode: mode)
            case (ASTKind.POINTER_EXPR, n: PointerExpr) => HashPointerExpr(n, mode: mode)
            case (ASTKind.PRIMITIVE_TYPE, n: PrimitiveType) => HashPrimitiveType(n, mode: mode)
            case (ASTKind.PRIMITIVE_TYPE_EXPR, n: PrimitiveTypeExpr) => HashPrimitiveTypeExpr(n, mode: mode)
            case (ASTKind.QUALIFIED_TYPE, n: QualifiedType) => HashQualifiedType(n, mode: mode)
            case (ASTKind.QUOTE_EXPR, n: QuoteExpr) => HashQuoteExpr(n, mode: mode)
            case (ASTKind.RANGE_EXPR, n: RangeExpr) => HashRangeExpr(n, mode: mode)
            case (ASTKind.REF_EXPR, n: RefExpr) => HashRefExpr(n, mode: mode)
            case (ASTKind.REF_TYPE, n: RefType) => HashRefType(n, mode: mode)
            case (ASTKind.RESUME_EXPR, n: ResumeExpr) => HashResumeExpr(n, mode: mode)
            case (ASTKind.RETURN_EXPR, n: ReturnExpr) => HashReturnExpr(n, mode: mode)
            case (ASTKind.SPAWN_EXPR, n: SpawnExpr) => HashSpawnExpr(n, mode: mode)
            case (ASTKind.STR_INTERPOLATION_EXPR, n: StrInterpolationExpr) => HashStrInterpolationExpr(n, mode: mode)
            case (ASTKind.SUBSCRIPT_EXPR, n: SubscriptExpr) => HashSubscriptExpr(n, mode: mode)
            case (ASTKind.SYNCHRONIZED_EXPR, n: SynchronizedExpr) => HashSynchronizedExpr(n, mode: mode)
            case (ASTKind.THIS_TYPE, n: ThisType) => HashThisType(n, mode: mode)
            case (ASTKind.EXCLAVE_EXPR, ex: ExclaveExpr) =>
                HashExpr(ex, mode: mode)
                SuperHash(ex.body, mode: mode)
            case (ASTKind.INLINE_ASM_EXPR, asmExpr: InlineAsmExpr) =>
                HashExpr(asmExpr, mode: mode)
                for (tpl in asmExpr.templates) { CombineHash(tpl) }
                CombineHash(UInt64(asmExpr.optionsMask))
                for (abi in asmExpr.clobberAbis) { CombineHash(abi.abi) }
                HashAsmOperands(asmExpr.operands, mode)
            case (ASTKind.GLOBAL_ASM_DECL, gasm: GlobalAsmDecl) =>
                for (tpl in gasm.templates) { CombineHash(tpl) }
                CombineHash(UInt64(gasm.optionsMask))
                HashAsmOperands(gasm.operands, mode)
            case (ASTKind.THROW_EXPR, n: ThrowExpr) => HashThrowExpr(n, mode: mode)
            case (ASTKind.TRAIL_CLOSURE_EXPR, n: TrailingClosureExpr) => HashTrailingClosureExpr(n, mode: mode)
            case (ASTKind.TOKEN_PART, part: TokenPart) =>
                HashExpr(part, mode: mode)
                for (token in part.tokens) { CombineHash(token, mode: mode) }
            case (ASTKind.TRY_EXPR, n: TryExpr) => HashTryExpr(n, mode: mode)
            case (ASTKind.TUPLE_LIT, n: TupleLit) => HashTupleLit(n, mode: mode)
            case (ASTKind.TUPLE_PATTERN, n: TuplePattern) => HashTuplePattern(n, mode: mode)
            case (ASTKind.TUPLE_TYPE, n: TupleType) => HashTupleType(n, mode: mode)
            case (ASTKind.TYPE_CONV_EXPR, n: TypeConvExpr) => HashTypeConvExpr(n, mode: mode)
            case (ASTKind.TYPE_PATTERN, n: TypePattern) => HashTypePattern(n, mode: mode)
            case (ASTKind.UNARY_EXPR, n: UnaryExpr) => HashUnaryExpr(n, mode: mode)
            case (ASTKind.VARRAY_TYPE, n: VArrayType) => HashVArrayType(n, mode: mode)
            case (ASTKind.VAR_DECL, n: VarDecl) => HashVarDecl(n, mode: mode)
            case (ASTKind.VAR_OR_ENUM_PATTERN, n: VarOrEnumPattern) => HashVarOrEnumPattern(n, mode: mode)
            case (ASTKind.VAR_PATTERN, n: VarPattern) => HashVarPattern(n, mode: mode)
            case (ASTKind.VAR_WITH_PATTERN_DECL, n: VarWithPatternDecl) => HashVarWithPatternDecl(n, mode: mode)
            case (ASTKind.WHILE_EXPR, n: WhileExpr) => HashWhileExpr(n, mode: mode)
            case (ASTKind.WILDCARD_EXPR, n: WildcardExpr) => HashWildcardExpr(n, mode: mode)
            case (ASTKind.WILDCARD_PATTERN, n: WildcardPattern) => HashWildcardPattern(n, mode: mode)
            case _ =>
                CJC_ASSERT(false)
        }
        return value
    }
}
