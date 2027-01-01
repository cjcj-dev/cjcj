package cjcj::parse

import cjcj::ast.TypeKindIndex

extend ASTHasherImpl {
    func HashConstPattern(cp: ConstPattern, mode!: Int64 = ALL): Unit {
        HashPattern(cp, mode: mode)
        SuperHash(cp.literal, mode: mode)
    }

    func HashEnumPattern(ep: EnumPattern, mode!: Int64 = ALL): Unit {
        HashPattern(ep, mode: mode)
        SuperHash(ep.constructor, mode: mode)
        SuperHash(ep.patterns, mode: mode)
    }

    func HashExceptTypePattern(etp: ExceptTypePattern, mode!: Int64 = ALL): Unit {
        HashPattern(etp, mode: mode)
        SuperHash(etp.pattern, mode: mode)
        SuperHash(etp.patternPos, mode: mode)
        SuperHash(etp.colonPos, mode: mode)
        SuperHash(etp.types, mode: mode)
        SuperHash(etp.bitOrPosVector, mode: mode)
    }

    func HashCommandTypePattern(ctp: CommandTypePattern, mode!: Int64 = ALL): Unit {
        HashPattern(ctp, mode: mode)
        SuperHash(ctp.pattern, mode: mode)
        SuperHash(ctp.patternPos, mode: mode)
        SuperHash(ctp.colonPos, mode: mode)
        SuperHash(ctp.types, mode: mode)
        SuperHash(ctp.bitOrPosVector, mode: mode)
    }

    func HashTuplePattern(tp: TuplePattern, mode!: Int64 = ALL): Unit {
        HashPattern(tp, mode: mode)
        SuperHash(tp.leftBracePos, mode: mode)
        SuperHash(tp.patterns, mode: mode)
        SuperHash(tp.rightBracePos, mode: mode)
    }

    func HashTypePattern(tp: TypePattern, mode!: Int64 = ALL): Unit {
        HashPattern(tp, mode: mode)
        SuperHash(tp.pattern, mode: mode)
        SuperHash(tp.typeNode, mode: mode)
    }

    func HashVarOrEnumPattern(voe: VarOrEnumPattern, mode!: Int64 = ALL): Unit {
        HashPattern(voe, mode: mode)
        SuperHash(voe.identifier.Val(), mode: mode)
    }

    func HashVarPattern(vp: VarPattern, mode!: Int64 = ALL): Unit {
        HashPattern(vp, mode: mode)
        SuperHash(vp.varDecl, mode: mode)
    }

    func HashFuncType(ft: FuncType, mode!: Int64 = ALL): Unit {
        HashType(ft, mode: mode)
        SuperHash(ft.paramTypes, mode: mode)
        SuperHash(ft.retType, mode: mode)
        SuperHash(ft.isC, mode: mode)
    }

    func HashOptionType(ot: OptionType, mode!: Int64 = ALL): Unit {
        HashType(ot, mode: mode)
        SuperHash(ot.componentType, mode: mode)
        SuperHash(ot.questNum, mode: mode)
    }

    func HashConstantType(ct: ConstantType, mode!: Int64 = ALL): Unit {
        HashType(ct, mode: mode)
        SuperHash(ct.constantExpr, mode: mode)
    }

    func HashVArrayType(vt: VArrayType, mode!: Int64 = ALL): Unit {
        HashType(vt, mode: mode)
        SuperHash(vt.typeArgument, mode: mode)
        SuperHash(vt.constantType, mode: mode)
    }

    func HashParenType(pt: ParenType, mode!: Int64 = ALL): Unit {
        HashType(pt, mode: mode)
        SuperHash(pt.innerType, mode: mode)
    }

    func HashPrimitiveType(pt: PrimitiveType, mode!: Int64 = ALL): Unit {
        HashType(pt, mode: mode)
        SuperHash(Int64(TypeKindIndex(pt.kind)), mode: mode)
    }

    func HashQualifiedType(qt: QualifiedType, mode!: Int64 = ALL): Unit {
        HashType(qt, mode: mode)
        SuperHash(qt.baseType, mode: mode)
        SuperHash(qt.field, mode: mode)
        SuperHash(qt.typeArguments, mode: mode)
        HashTarget(qt.target, mode)
    }

    func HashRefType(rt: RefType, mode!: Int64 = ALL): Unit {
        HashType(rt, mode: mode)
        SuperHash(rt.ref.identifier.Val(), mode: mode)
        SuperHash(rt.typeArguments, mode: mode)
        HashTarget(rt.ref.target, mode)
    }

    func HashTupleType(tt: TupleType, mode!: Int64 = ALL): Unit {
        HashType(tt, mode: mode)
        SuperHash(tt.fieldTypes, mode: mode)
    }

    func HashPattern(pattern: Pattern, mode!: Int64 = ALL): Unit {
        HashNode(pattern, mode: mode)
    }

    func HashWildcardPattern(wp: WildcardPattern, mode!: Int64 = ALL): Unit {
        HashPattern(wp, mode: mode)
    }

    func HashType(typeNode: Type, mode!: Int64 = ALL): Unit {
        SuperHash(typeNode.typeParameterName, mode: mode)
    }

    func HashThisType(tt: ThisType, mode!: Int64 = ALL): Unit {
        HashType(tt, mode: mode)
    }
}
