package cjcj::ast

import std.unittest.*
import std.unittest.testmacro.*
import cjcj::basic.{DiagnosticEngine, Position}

@Test
class PositionIdentityAuditTest {
    @TestCase
    func sameSymbolDistinguishesDistinctZeroPosSyntheticNodes(): Unit {
        let first = LambdaExpr()
        let second = LambdaExpr()
        let sym1 = Symbol()
        sym1.name = "anon"
        sym1.node = Some(first)
        let sym2 = Symbol()
        sym2.name = "anon"
        sym2.node = Some(second)
        let sym1Same = Symbol()
        sym1Same.name = "anon"
        sym1Same.node = Some(first)

        @Expect(SameSymbol(sym1, sym1Same))
        @Expect(!SameSymbol(sym1, sym2))
    }

    @TestCase
    func astTypeValidatorValidRangeStackUsesNodeIdentityAndPopsUncheckedAncestors(): Unit {
        // Part 1: popValidRangeIfCurrent must compare by refEq, not (astKind, begin, end).
        let outerBlock = Block()
        outerBlock.SetTy(PrimitiveTy(TypeKind.TYPE_UNIT))
        outerBlock.begin = Position(1, 8, 1)
        outerBlock.end = Position(1, 8, 20)

        let siblingBlock = Block()
        siblingBlock.SetTy(PrimitiveTy(TypeKind.TYPE_UNIT))

        let badZeroRef = RefExpr()
        badZeroRef.SetTy(InvalidTy())

        let diag1 = DiagnosticEngine()
        let _ = diag1.DisableDiagnose()
        let v1 = ASTTypeValidator()
        // Simulate walking outerBlock -> zero-pos siblingBlock whose span is later stamped -> badZeroRef.
        let pkgDummy = Package("dummy")
        let _ = v1.Validate(diag1, pkgDummy)
        let _ = v1.PreVisitor(outerBlock)
        let _ = v1.PreVisitor(siblingBlock)
        siblingBlock.begin = outerBlock.begin
        siblingBlock.end = outerBlock.end
        let _ = v1.PostVisitor(siblingBlock)
        let _ = v1.PreVisitor(badZeroRef)
        let _ = v1.PostVisitor(badZeroRef)
        @Assert(diag1.GetStoredDiags().size, 1)
        @Expect(diag1.GetStoredDiags()[0].mainHint.range.begin == Position(1, 8, 1))

        // Part 2: unchecked non-zero-range nodes (e.g. ReturnExpr) must pop on PostVisitor
        // instead of leaking onto validRangeNodes for subsequent zero-pos functions.
        let pkg = Package("validatorStackBalance")
        let file = File()
        file.begin = Position(1, 1, 1)
        file.end = Position(1, 30, 1)
        pkg.files.add(file)

        let unitTy = PrimitiveTy(TypeKind.TYPE_UNIT)
        let fnTy = FuncTy([], unitTy)

        let fn1 = FuncDecl()
        fn1.begin = Position(1, 2, 1)
        fn1.end = Position(1, 5, 1)
        fn1.SetTy(fnTy)
        let fb1 = FuncBody()
        fb1.SetTy(fnTy)
        fb1.paramLists.add(FuncParamList())
        let body1 = Block()
        body1.begin = Position(1, 2, 10)
        body1.end = Position(1, 5, 1)
        body1.SetTy(unitTy)
        let ret1 = ReturnExpr()
        ret1.begin = Position(1, 3, 5)
        ret1.end = Position(1, 3, 12)
        let lit1 = LitConstExpr()
        lit1.SetTy(unitTy)
        ret1.expr = Some(lit1)
        body1.body.add(ret1)
        fb1.body = Some(body1)
        fn1.funcBody = Some(fb1)
        file.decls.add(fn1)

        let fn2 = FuncDecl()
        fn2.SetTy(fnTy)
        let fb2 = FuncBody()
        fb2.SetTy(fnTy)
        fb2.paramLists.add(FuncParamList())
        let body2 = Block()
        body2.SetTy(unitTy)
        let badExpr = RefExpr()
        badExpr.SetTy(InvalidTy())
        body2.body.add(badExpr)
        fb2.body = Some(body2)
        fn2.funcBody = Some(fb2)
        file.decls.add(fn2)

        let diag2 = DiagnosticEngine()
        let _ = diag2.DisableDiagnose()
        ValidateUsedNodes(diag2, pkg)
        @Assert(diag2.GetStoredDiags().size, 1)
        @Expect(diag2.GetStoredDiags()[0].mainHint.range.begin == Position(1, 1, 1))
    }
}
