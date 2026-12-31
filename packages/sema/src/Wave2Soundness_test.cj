package cjcj::sema

import cjcj::ast.*
import cjcj::basic.{DiagnosticEngine, Position}
import cjcj::utils.FloatFormat
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class Wave2SoundnessTest {
    private func CheckTypePatternReachable(tm: TypeManager, selectorTy: Ty, patternTy: Ty): Bool {
        let diag = DiagnosticEngine()
        diag.DisableDiagnose()
        let selector = RefExpr()
        selector.SetTy(selectorTy)
        selector.begin = Position(1, 1)
        selector.end = Position(1, 2)

        let innerWild = WildcardPattern()
        innerWild.SetTy(patternTy)
        innerWild.begin = Position(2, 1)
        innerWild.end = Position(2, 2)
        let typePat = TypePattern()
        typePat.pattern = innerWild
        typePat.SetTy(patternTy)
        typePat.begin = Position(2, 1)
        typePat.end = Position(2, 10)
        let mc1 = MatchCase()
        mc1.patterns.add(typePat)
        mc1.begin = Position(2, 1)
        mc1.end = Position(2, 10)

        let wild = WildcardPattern()
        wild.SetTy(selectorTy)
        wild.begin = Position(3, 1)
        wild.end = Position(3, 2)
        let mc2 = MatchCase()
        mc2.patterns.add(wild)
        mc2.begin = Position(3, 1)
        mc2.end = Position(3, 10)

        let me = MatchExpr()
        me.selector = selector
        me.matchCases.add(mc1)
        me.matchCases.add(mc2)

        let _ = CheckMatchExprHasSelectorExhaustivenessAndReachability(diag, tm, me)
        return !mc1.TestAttr(Attribute.UNREACHABLE)
    }

    @TestCase
    func sealedInterfacesNotMarkedUnreachableDisjoint(): Unit {
        let tm = TypeManager()
        let ifaceA = InterfaceDecl()
        ifaceA.identifier = SrcIdentifier("A")
        ifaceA.EnableAttr(Attribute.SEALED)
        let tyA = tm.GetInterfaceTy(ifaceA)
        ifaceA.SetTy(tyA)

        let ifaceB = InterfaceDecl()
        ifaceB.identifier = SrcIdentifier("B")
        ifaceB.EnableAttr(Attribute.SEALED)
        let tyB = tm.GetInterfaceTy(ifaceB)
        ifaceB.SetTy(tyB)

        @Expect(CheckTypePatternReachable(tm, tyA, tyB), true)

        // Two unrelated final classes remain provably disjoint.
        let cls1 = ClassDecl()
        cls1.identifier = SrcIdentifier("FinalA")
        let ty1 = tm.GetClassTy(cls1)
        cls1.SetTy(ty1)

        let cls2 = ClassDecl()
        cls2.identifier = SrcIdentifier("FinalB")
        let ty2 = tm.GetClassTy(cls2)
        cls2.SetTy(ty2)

        @Expect(CheckTypePatternReachable(tm, ty1, ty2), false)
    }

    @TestCase
    func isNeedRuntimeCheckHandlesTupleAndFuncStructuralOverlap(): Unit {
        let tm = TypeManager()
        let baseDecl = ClassDecl()
        baseDecl.identifier = SrcIdentifier("Base")
        baseDecl.EnableAttr(Attribute.OPEN)
        let baseTy = tm.GetClassTy(baseDecl)
        baseDecl.SetTy(baseTy)

        let sub1Decl = ClassDecl()
        sub1Decl.identifier = SrcIdentifier("Sub1")
        let sub1Ty = tm.GetClassTy(sub1Decl)
        sub1Decl.SetTy(sub1Ty)
        let baseRef1 = RefType()
        baseRef1.SetTy(baseTy)
        sub1Decl.inheritedTypes.add(baseRef1)

        let sub2Decl = ClassDecl()
        sub2Decl.identifier = SrcIdentifier("Sub2")
        let sub2Ty = tm.GetClassTy(sub2Decl)
        sub2Decl.SetTy(sub2Ty)
        let baseRef2 = RefType()
        baseRef2.SetTy(baseTy)
        sub2Decl.inheritedTypes.add(baseRef2)

        let ifaceA = InterfaceDecl()
        ifaceA.identifier = SrcIdentifier("A")
        let tyA = tm.GetInterfaceTy(ifaceA)
        ifaceA.SetTy(tyA)

        let ifaceB = InterfaceDecl()
        ifaceB.identifier = SrcIdentifier("B")
        let tyB = tm.GetInterfaceTy(ifaceB)
        ifaceB.SetTy(tyB)

        let intTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let boolTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN)

        let tup1 = tm.GetTupleTy([baseTy, sub1Ty])
        let tup2 = tm.GetTupleTy([sub1Ty, baseTy])
        @Expect(IsNeedRuntimeCheck(tm, tup1, tup2), true)

        let fnRetA = tm.GetFunctionTy([], tyA)
        let fnRetB = tm.GetFunctionTy([], tyB)
        @Expect(IsNeedRuntimeCheck(tm, fnRetA, fnRetB), true)

        let fnSub1 = tm.GetFunctionTy([sub1Ty], intTy)
        let fnSub2 = tm.GetFunctionTy([sub2Ty], intTy)
        @Expect(IsNeedRuntimeCheck(tm, fnSub1, fnSub2), true)

        let fnInt = tm.GetFunctionTy([intTy], intTy)
        let fnBool = tm.GetFunctionTy([boolTy], intTy)
        @Expect(IsNeedRuntimeCheck(tm, fnInt, fnBool), false)

        let tupDisjoint1 = tm.GetTupleTy([intTy, boolTy])
        let tupDisjoint2 = tm.GetTupleTy([boolTy, intTy])
        @Expect(IsNeedRuntimeCheck(tm, tupDisjoint1, tupDisjoint2), false)

        // Inhabited `() -> Nothing` makes `() -> Int64` overlap with `() -> Bool` / `() -> Nothing`,
        // and `((Nothing) -> Unit) -> Unit` makes `((Int64) -> Unit) -> Unit` overlap with `((Bool) -> Unit) -> Unit`.
        let unitTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
        let nothingTy = TypeManager.GetNothingTy()
        let fnZeroInt = tm.GetFunctionTy([], intTy)
        let fnZeroBool = tm.GetFunctionTy([], boolTy)
        let fnZeroNothing = tm.GetFunctionTy([], nothingTy)
        @Expect(IsNeedRuntimeCheck(tm, fnZeroInt, fnZeroBool), true)
        @Expect(IsNeedRuntimeCheck(tm, fnZeroInt, fnZeroNothing), true)

        let hoInt = tm.GetFunctionTy([tm.GetFunctionTy([intTy], unitTy)], unitTy)
        let hoBool = tm.GetFunctionTy([tm.GetFunctionTy([boolTy], unitTy)], unitTy)
        let hoNothing = tm.GetFunctionTy([tm.GetFunctionTy([nothingTy], unitTy)], unitTy)
        @Expect(IsNeedRuntimeCheck(tm, hoInt, hoBool), true)
        @Expect(IsNeedRuntimeCheck(tm, hoInt, hoNothing), true)

        // CFunc has no Nothing return subtyping: disjoint C return types stay false.
        let cCfg = FuncTyConfig()
        cCfg.isC = true
        let cFnInt = tm.GetFunctionTy([], intTy, cfg: cCfg)
        let cFnBool = tm.GetFunctionTy([], boolTy, cfg: cCfg)
        @Expect(IsNeedRuntimeCheck(tm, cFnInt, cFnBool), false)
    }

    @TestCase
    func float16NegativeOverflowAndSmallPositiveUnderflowDetected(): Unit {
        // Underflow shift >= 32 must produce 0u16, never wraparound garbage bits.
        @Expect(FloatFormat.Float32ToFloat16(Float32(1.0e-10)), 0u16)
        @Expect(FloatFormat.Float32ToFloat16(Float32(-1.0e-10)), 0x8000u16)

        let f16Ty = TypeManager.GetPrimitiveTy(TypeKind.TYPE_FLOAT16)
        let makeLit = { s: String, v: Float64 =>
            let lit = LitConstExpr(LitConstKind.FLOAT, s)
            lit.SetTy(f16Ty)
            lit.constNumValue.asFloat.value = v
            lit
        }
        @Expect(ChkFloatTypeOverflow(makeLit("-65536.0f16", -65536.0)), false)
        @Expect(ChkFloatTypeOverflow(makeLit("-1.0e-8f16", -1.0e-8)), false)
        @Expect(ChkFloatTypeOverflow(makeLit("1.0e-10f16", 1.0e-10)), false)
        @Expect(ChkFloatTypeOverflow(makeLit("-1.0f16", -1.0)), true)
        @Expect(ChkFloatTypeOverflow(makeLit("1.0e-4f16", 1.0e-4)), true)
    }

    @TestCase
    func runeByteAndIntegerPatternsMatchInReachability(): Unit {
        let tm = TypeManager()
        let diag = DiagnosticEngine()
        diag.DisableDiagnose()
        let u8Ty = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UINT8)

        let selector = RefExpr()
        selector.SetTy(u8Ty)
        selector.begin = Position(1, 1)
        selector.end = Position(1, 2)

        let litByte = LitConstExpr(LitConstKind.RUNE_BYTE, "A")
        litByte.SetTy(u8Ty)
        litByte.constNumValue.asInt.InitIntLiteral("65", u8Ty.kind)
        litByte.begin = Position(2, 1)
        litByte.end = Position(2, 5)
        let pat1 = ConstPattern()
        pat1.literal = litByte
        pat1.SetTy(u8Ty)
        pat1.begin = Position(2, 1)
        pat1.end = Position(2, 5)
        let mc1 = MatchCase()
        mc1.patterns.add(pat1)
        mc1.begin = Position(2, 1)
        mc1.end = Position(2, 10)

        let litInt = LitConstExpr(LitConstKind.INTEGER, "65u8")
        litInt.SetTy(u8Ty)
        litInt.constNumValue.asInt.InitIntLiteral("65", u8Ty.kind)
        litInt.begin = Position(3, 1)
        litInt.end = Position(3, 5)
        let pat2 = ConstPattern()
        pat2.literal = litInt
        pat2.SetTy(u8Ty)
        pat2.begin = Position(3, 1)
        pat2.end = Position(3, 5)
        let mc2 = MatchCase()
        mc2.patterns.add(pat2)
        mc2.begin = Position(3, 1)
        mc2.end = Position(3, 10)

        let wild = WildcardPattern()
        wild.SetTy(u8Ty)
        wild.begin = Position(4, 1)
        wild.end = Position(4, 2)
        let mc3 = MatchCase()
        mc3.patterns.add(wild)
        mc3.begin = Position(4, 1)
        mc3.end = Position(4, 10)

        let me = MatchExpr()
        me.selector = selector
        me.matchCases.add(mc1)
        me.matchCases.add(mc2)
        me.matchCases.add(mc3)

        let exhaustive = CheckMatchExprHasSelectorExhaustivenessAndReachability(diag, tm, me)
        @Expect(exhaustive, true)
        @Expect(mc1.TestAttr(Attribute.UNREACHABLE), false)
        @Expect(mc2.TestAttr(Attribute.UNREACHABLE), true)
        @Expect(mc3.TestAttr(Attribute.UNREACHABLE), false)
    }

    @TestCase
    func localSynthesisRejectsIncomparableSolutionsAndTrimsTupleBranches(): Unit {
        let tm = TypeManager()
        let clsA = ClassDecl()
        clsA.identifier = SrcIdentifier("IncompA")
        let tyA = tm.GetClassTy(clsA)
        clsA.SetTy(tyA)

        let clsB = ClassDecl()
        clsB.identifier = SrcIdentifier("IncompB")
        let tyB = tm.GetClassTy(clsB)
        clsB.SetTy(tyB)

        // Sub <: A and Sub <: B via interfaces I1, I2 so we can test branching in tuple unification.
        let i1Decl = InterfaceDecl()
        i1Decl.identifier = SrcIdentifier("I1")
        let gpI1 = GenericParamDecl()
        gpI1.identifier = SrcIdentifier("X")
        let gpI1Ty = tm.GetGenericsTy(gpI1)
        gpI1.SetTy(gpI1Ty)
        let gI1 = Generic()
        gI1.typeParameters.add(gpI1)
        i1Decl.generic = Some(gI1)
        let i1GenTy = tm.GetInterfaceTy(i1Decl, [gpI1Ty])
        i1Decl.SetTy(i1GenTy)

        let tvDecl = GenericParamDecl()
        tvDecl.identifier = SrcIdentifier("T")
        let tvTy = tm.GetGenericsTy(tvDecl)
        tvTy.isPlaceholder = true
        tvDecl.SetTy(tvTy)

        // 1) Incomparable union candidates (tyA | tyB) for T must return None (ambiguous),
        //    not silently pick tyB (last candidate).
        let unionParam = tm.GetUnionTy([tyA, tyB])
        let ambigPack = LocTyArgSynArgPack()
        ambigPack.tyVarsToSolve.add(tvTy)
        ambigPack.argTys.add(tvTy)
        ambigPack.paramTys.add(unionParam)
        let ambigRes = LocalTypeArgumentSynthesis(tm, ambigPack, GCBlames()).SynthesizeTypeArguments()
        @Expect(ambigRes.isNone(), true)

        // 2) Tuple unification where element 0 branches cms (via union param) and element 1 trims to a unique branch.
        let tupArg = tm.GetTupleTy([tyB, tyB])
        let tupParam = tm.GetTupleTy([tm.GetUnionTy([tyA, tvTy]), tvTy])
        let tupPack = LocTyArgSynArgPack()
        tupPack.tyVarsToSolve.add(tvTy)
        tupPack.argTys.add(tupArg)
        tupPack.paramTys.add(tupParam)
        let tupRes = LocalTypeArgumentSynthesis(tm, tupPack, GCBlames()).SynthesizeTypeArguments()
        @Assert(tupRes.isSome())
        @Expect(tm.IsTyEqual(tm.GetInstantiatedTy(tvTy, tupRes.getOrThrow()), tyB), true)
    }
}
