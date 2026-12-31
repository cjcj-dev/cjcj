package cjcj::sema.TypeCheckExpr

import cjcj::ast.*
import cjcj::sema.{ChkArrayLit, TypeManager}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class LiteralTypingTest {
    private let tm = TypeManager()
    private let int8 = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT8)

    private func Optional(payload: Ty): Ty {
        let decl = EnumDecl()
        decl.identifier = SrcIdentifier("Option")
        decl.fullPackageName = "std.core"
        return tm.GetEnumTy(decl, typeArgs: [payload])
    }

    private func Interpolation(ty: Ty): InterpolationExpr {
        let part = InterpolationExpr()
        let block = Block()
        block.SetTy(ty)
        part.block = block
        return part
    }

    private func CheckString(parts: Array<Expr>, toStringTy: Ty, textValid!: Bool = true): Ty {
        let literal = LitConstExpr(LitConstKind.STRING, "")
        let interpolation = StrInterpolationExpr()
        for (part in parts) { interpolation.strPartExprs.add(part) }
        literal.siExpr = interpolation
        return SynLitConstStringExpr(literal, stringTy: tm.GetStructTy(StructDecl(), []),
            toStringTy: toStringTy, typeManager: tm, synthesizer: { block: Block => block.GetTy().getOrThrow() },
            checker: { _: Ty, _: Expr => textValid })
    }

    @TestCase
    func invalidInterpolationPreservesLaterBlockType(): Unit {
        let toStringTy = tm.GetInterfaceTy(InterfaceDecl(), [])
        for (badTy in [int8, TypeManager.GetNothingTy()]) {
            let bad = Interpolation(badTy)
            let good = Interpolation(toStringTy)
            @Expect(CheckString([bad, good], toStringTy).IsInvalid())
            @Expect(bad.block.getOrThrow().GetTy().getOrThrow().IsInvalid())
            @Expect(bad.GetTy().getOrThrow().IsInvalid())
            @Expect(refEq(good.block.getOrThrow().GetTy().getOrThrow(), toStringTy))
            @Expect(refEq(good.GetTy().getOrThrow(), toStringTy))
        }
    }

    @TestCase
    func textValidityOnlyAffectsEnclosingLiteral(): Unit {
        let toStringTy = tm.GetInterfaceTy(InterfaceDecl(), [])
        for (valid in [false, true]) {
            let part = Interpolation(toStringTy)
            let text = LitConstExpr(LitConstKind.STRING, "prefix")
            let result = CheckString([text, part], toStringTy, textValid: valid)
            @Expect(result.IsInvalid(), !valid)
            @Expect(refEq(part.block.getOrThrow().GetTy().getOrThrow(), toStringTy))
            @Expect(refEq(part.GetTy().getOrThrow(), toStringTy))
        }
    }

    @TestCase
    func optionalIntegerChecksSuffixAndRange(): Unit {
        let target = Optional(int8)
        for (text in ["1i64", "1u64", "128", "128i8"]) {
            @Expect(!ChkLitConstExpr(tm, target, LitConstExpr(LitConstKind.INTEGER, text)))
        }
        @Expect(!ChkLitConstExpr(tm, Optional(target), LitConstExpr(LitConstKind.INTEGER, "1i64")))
        let wide = Optional(TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64))
        @Expect(!ChkLitConstExpr(tm, wide, LitConstExpr(LitConstKind.INTEGER, "128i8")))
        for (text in ["127", "127i8"]) {
            let literal = LitConstExpr(LitConstKind.INTEGER, text)
            @Expect(ChkLitConstExpr(tm, Optional(target), literal))
            @Expect(literal.GetTy().getOrThrow().kind == TypeKind.TYPE_INT8)
        }
    }

    @TestCase
    func optionalFloatChecksSuffix(): Unit {
        let target = Optional(TypeManager.GetPrimitiveTy(TypeKind.TYPE_FLOAT32))
        @Expect(!ChkLitConstExpr(tm, target, LitConstExpr(LitConstKind.FLOAT, "1.0f64")))
        for (text in ["1.0", "1.0f32"]) {
            let literal = LitConstExpr(LitConstKind.FLOAT, text)
            @Expect(ChkLitConstExpr(tm, target, literal))
            @Expect(literal.GetTy().getOrThrow().kind == TypeKind.TYPE_FLOAT32)
        }
    }

    @TestCase
    func emptyVArrayRequiresZeroLength(): Unit {
        let literal = ArrayLit()
        @Expect(!ChkArrayLit(tm, tm.GetVArrayTy(int8, 2), literal))
        @Expect(literal.GetTy().getOrThrow().IsInvalid())
        @Expect(ChkArrayLit(tm, tm.GetVArrayTy(int8, 0), literal))
    }
}
