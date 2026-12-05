package cjcj::sema

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*

private class OverflowFixtureNodes {
    let pkg: Package
    let defaultAdd: BinaryExpr
    let wrappingAdd: BinaryExpr
    let wrappingInc: IncOrDecExpr
    let wrappingIncTarget: RefExpr
    let saturatingMul: BinaryExpr
    let inheritedSaturatingSub: BinaryExpr
    let innerThrowingAdd: BinaryExpr
    let restoredWrappingNeg: UnaryExpr
    let wrappingTypeConv: TypeConvExpr
    let wrappingTypeConvDesugar: CallExpr
    let floatAdd: BinaryExpr
    let sharedInstAdd: BinaryExpr

    init() {
        let int64Ty = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let float64Ty = TypeManager.GetPrimitiveTy(TypeKind.TYPE_FLOAT64)
        let unitTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)

        pkg = Package("overflow.parity")

        // File 0: default (inherits optionStrategy) + float non-integer op
        let file0 = File()
        file0.fileName = "f0.cj"
        file0.curPackage = pkg
        let defaultFn = FuncDecl()
        defaultFn.curFile = file0
        let defaultBody = FuncBody()
        let defaultBlock = Block()
        defaultAdd = BinaryExpr()
        defaultAdd.op = TokenKind.ADD
        defaultAdd.SetTy(int64Ty)
        let l0 = LitConstExpr(LitConstKind.INTEGER, "1")
        l0.SetTy(int64Ty)
        let r0 = LitConstExpr(LitConstKind.INTEGER, "2")
        r0.SetTy(int64Ty)
        defaultAdd.leftExpr = l0
        defaultAdd.rightExpr = r0
        defaultBlock.body.add(defaultAdd)

        floatAdd = BinaryExpr()
        floatAdd.op = TokenKind.ADD
        floatAdd.SetTy(float64Ty)
        let fl = LitConstExpr(LitConstKind.FLOAT, "1.0")
        fl.SetTy(float64Ty)
        let fr = LitConstExpr(LitConstKind.FLOAT, "2.0")
        fr.SetTy(float64Ty)
        floatAdd.leftExpr = fl
        floatAdd.rightExpr = fr
        defaultBlock.body.add(floatAdd)
        defaultBody.body = defaultBlock
        defaultFn.funcBody = defaultBody
        file0.decls.add(defaultFn)
        pkg.files.add(file0)

        // File 1: @OverflowWrapping outer -> @OverflowSaturating lambda -> plain inner lambda
        //         -> @OverflowThrowing inner func -> trailing expr restored to @OverflowWrapping
        let file1 = File()
        file1.fileName = "f1.cj"
        file1.curPackage = pkg
        let outerFn = FuncDecl()
        outerFn.curFile = file1
        outerFn.EnableAttr(Attribute.NUMERIC_OVERFLOW)
        outerFn.overflowStrategy = OverflowStrategy.WRAPPING
        let outerBody = FuncBody()
        let outerBlock = Block()

        wrappingAdd = BinaryExpr()
        wrappingAdd.op = TokenKind.ADD
        wrappingAdd.SetTy(int64Ty)
        let wl = LitConstExpr(LitConstKind.INTEGER, "10")
        wl.SetTy(int64Ty)
        let wr = LitConstExpr(LitConstKind.INTEGER, "20")
        wr.SetTy(int64Ty)
        wrappingAdd.leftExpr = wl
        wrappingAdd.rightExpr = wr
        outerBlock.body.add(wrappingAdd)

        wrappingInc = IncOrDecExpr()
        wrappingInc.op = TokenKind.INCR
        wrappingInc.SetTy(unitTy)
        wrappingIncTarget = RefExpr()
        wrappingIncTarget.SetTy(int64Ty)
        wrappingInc.expr = wrappingIncTarget
        outerBlock.body.add(wrappingInc)

        // Nested @OverflowSaturating lambda containing a plain nested lambda
        let satLambdaBody = FuncBody()
        let satLambdaBlock = Block()
        saturatingMul = BinaryExpr()
        saturatingMul.op = TokenKind.MUL
        saturatingMul.SetTy(int64Ty)
        let sl = LitConstExpr(LitConstKind.INTEGER, "3")
        sl.SetTy(int64Ty)
        let sr = LitConstExpr(LitConstKind.INTEGER, "4")
        sr.SetTy(int64Ty)
        saturatingMul.leftExpr = sl
        saturatingMul.rightExpr = sr
        satLambdaBlock.body.add(saturatingMul)

        let plainInnerLambdaBody = FuncBody()
        let plainInnerLambdaBlock = Block()
        inheritedSaturatingSub = BinaryExpr()
        inheritedSaturatingSub.op = TokenKind.SUB
        inheritedSaturatingSub.SetTy(int64Ty)
        let pl = LitConstExpr(LitConstKind.INTEGER, "9")
        pl.SetTy(int64Ty)
        let pr = LitConstExpr(LitConstKind.INTEGER, "5")
        pr.SetTy(int64Ty)
        inheritedSaturatingSub.leftExpr = pl
        inheritedSaturatingSub.rightExpr = pr
        plainInnerLambdaBlock.body.add(inheritedSaturatingSub)
        plainInnerLambdaBody.body = plainInnerLambdaBlock
        let plainInnerLambda = LambdaExpr(plainInnerLambdaBody)
        satLambdaBlock.body.add(plainInnerLambda)
        satLambdaBody.body = satLambdaBlock
        let satLambda = LambdaExpr(satLambdaBody)
        satLambda.EnableAttr(Attribute.NUMERIC_OVERFLOW)
        satLambda.overflowStrategy = OverflowStrategy.SATURATING
        outerBlock.body.add(satLambda)

        // Nested @OverflowThrowing inner FuncDecl
        let innerFn = FuncDecl()
        innerFn.EnableAttr(Attribute.NUMERIC_OVERFLOW)
        innerFn.overflowStrategy = OverflowStrategy.THROWING
        let innerFnBody = FuncBody()
        let innerFnBlock = Block()
        innerThrowingAdd = BinaryExpr()
        innerThrowingAdd.op = TokenKind.ADD
        innerThrowingAdd.SetTy(int64Ty)
        let il = LitConstExpr(LitConstKind.INTEGER, "7")
        il.SetTy(int64Ty)
        let ir = LitConstExpr(LitConstKind.INTEGER, "8")
        ir.SetTy(int64Ty)
        innerThrowingAdd.leftExpr = il
        innerThrowingAdd.rightExpr = ir
        innerFnBlock.body.add(innerThrowingAdd)
        innerFnBody.body = innerFnBlock
        innerFn.funcBody = innerFnBody
        outerBlock.body.add(innerFn)

        // Trailing UnaryExpr after nested scopes must observe restored WRAPPING strategy!
        restoredWrappingNeg = UnaryExpr()
        restoredWrappingNeg.op = TokenKind.SUB
        restoredWrappingNeg.SetTy(int64Ty)
        let negOperand = LitConstExpr(LitConstKind.INTEGER, "42")
        negOperand.SetTy(int64Ty)
        restoredWrappingNeg.expr = negOperand
        outerBlock.body.add(restoredWrappingNeg)

        wrappingTypeConv = TypeConvExpr()
        wrappingTypeConv.SetTy(int64Ty)
        wrappingTypeConvDesugar = CallExpr()
        wrappingTypeConv.desugarExpr = wrappingTypeConvDesugar
        outerBlock.body.add(wrappingTypeConv)

        outerBody.body = outerBlock
        outerFn.funcBody = outerBody
        file1.decls.add(outerFn)
        pkg.files.add(file1)

        // File 2: shared decl in both file2 and pkg.genericInstantiatedDecls + srcImportedNonGenericDecls
        let file2 = File()
        file2.fileName = "f2.cj"
        file2.curPackage = pkg
        let sharedFn = FuncDecl()
        sharedFn.curFile = file2
        sharedFn.EnableAttr(Attribute.NUMERIC_OVERFLOW)
        sharedFn.overflowStrategy = OverflowStrategy.SATURATING
        let sharedBody = FuncBody()
        let sharedBlock = Block()
        sharedInstAdd = BinaryExpr()
        sharedInstAdd.op = TokenKind.ADD
        sharedInstAdd.SetTy(int64Ty)
        let shl = LitConstExpr(LitConstKind.INTEGER, "11")
        shl.SetTy(int64Ty)
        let shr = LitConstExpr(LitConstKind.INTEGER, "12")
        shr.SetTy(int64Ty)
        sharedInstAdd.leftExpr = shl
        sharedInstAdd.rightExpr = shr
        sharedBlock.body.add(sharedInstAdd)
        sharedBody.body = sharedBlock
        sharedFn.funcBody = sharedBody
        file2.decls.add(sharedFn)
        pkg.files.add(file2)
        pkg.genericInstantiatedDecls.add(sharedFn)
        pkg.srcImportedNonGenericDecls.add(sharedFn)
    }
}

private func strategyId(s: OverflowStrategy): Int64 {
    return match (s) {
        case OverflowStrategy.NA => 0
        case OverflowStrategy.CHECKED => 1
        case OverflowStrategy.WRAPPING => 2
        case OverflowStrategy.THROWING => 3
        case OverflowStrategy.SATURATING => 4
        case _ => -1
    }
}

private func assertOverflowFixture(f: OverflowFixtureNodes): Unit {
    @Expect(strategyId(f.defaultAdd.overflowStrategy), strategyId(OverflowStrategy.THROWING))
    @Expect(f.defaultAdd.TestAttr(Attribute.NUMERIC_OVERFLOW), true)

    @Expect(strategyId(f.floatAdd.overflowStrategy), strategyId(OverflowStrategy.THROWING))
    @Expect(f.floatAdd.TestAttr(Attribute.NUMERIC_OVERFLOW), false)

    @Expect(strategyId(f.wrappingAdd.overflowStrategy), strategyId(OverflowStrategy.WRAPPING))
    @Expect(f.wrappingAdd.TestAttr(Attribute.NUMERIC_OVERFLOW), true)

    @Expect(strategyId(f.wrappingInc.overflowStrategy), strategyId(OverflowStrategy.WRAPPING))
    @Expect(f.wrappingInc.TestAttr(Attribute.NUMERIC_OVERFLOW), true)
    @Expect(strategyId(f.wrappingIncTarget.overflowStrategy), strategyId(OverflowStrategy.WRAPPING))
    @Expect(f.wrappingIncTarget.TestAttr(Attribute.NUMERIC_OVERFLOW), true)

    @Expect(strategyId(f.saturatingMul.overflowStrategy), strategyId(OverflowStrategy.SATURATING))
    @Expect(f.saturatingMul.TestAttr(Attribute.NUMERIC_OVERFLOW), true)

    @Expect(strategyId(f.inheritedSaturatingSub.overflowStrategy), strategyId(OverflowStrategy.SATURATING))
    @Expect(f.inheritedSaturatingSub.TestAttr(Attribute.NUMERIC_OVERFLOW), true)

    @Expect(strategyId(f.innerThrowingAdd.overflowStrategy), strategyId(OverflowStrategy.THROWING))
    @Expect(f.innerThrowingAdd.TestAttr(Attribute.NUMERIC_OVERFLOW), true)

    @Expect(strategyId(f.restoredWrappingNeg.overflowStrategy), strategyId(OverflowStrategy.WRAPPING))
    @Expect(f.restoredWrappingNeg.TestAttr(Attribute.NUMERIC_OVERFLOW), true)

    @Expect(strategyId(f.wrappingTypeConv.overflowStrategy), strategyId(OverflowStrategy.WRAPPING))
    @Expect(strategyId(f.wrappingTypeConvDesugar.overflowStrategy), strategyId(OverflowStrategy.WRAPPING))

    @Expect(strategyId(f.sharedInstAdd.overflowStrategy), strategyId(OverflowStrategy.SATURATING))
    @Expect(f.sharedInstAdd.TestAttr(Attribute.NUMERIC_OVERFLOW), true)
}

@Test
class TypeCheckOverflowSinglePassTest {
    @TestCase
    func clonesOwnedByOneFileUseAllOverflowPartitions(): Unit {
        let pkg = Package()
        let file = File()
        pkg.files.add(file)
        let shared = VarDecl()
        shared.curFile = file
        file.decls.add(shared)
        pkg.genericInstantiatedDecls.add(shared)
        for (_ in 0..12) {
            let clone = VarDecl()
            clone.curFile = file
            pkg.genericInstantiatedDecls.add(clone)
        }

        let partitions = BuildDisjointPackagePartitions(pkg, 4).getOrThrow()
        @Assert(partitions.size, 4)
        @Expect(partitions[0].files[0].objectId, file.objectId)
        @Expect(partitions[0].genericInstantiatedDecls[0].objectId, shared.objectId)
        @Expect(partitions[0].genericInstantiatedDecls.size, 4)
        for (i in 1..4) {
            @Expect(partitions[i].files.isEmpty())
            @Expect(partitions[i].genericInstantiatedDecls.size, 3)
        }
    }

    @TestCase
    func singlePassSerialAndParallelPreserveNestedOverflowScopes(): Unit {
        let serialFixture = OverflowFixtureNodes()
        SetOverflowStrategyForPackages(ArrayList<Package>([serialFixture.pkg]), OverflowStrategy.THROWING, jobs: 1)
        assertOverflowFixture(serialFixture)

        let parallelFixture = OverflowFixtureNodes()
        SetOverflowStrategyForPackages(ArrayList<Package>([parallelFixture.pkg]), OverflowStrategy.THROWING, jobs: 4)
        assertOverflowFixture(parallelFixture)
    }

    @TestCase
    func naOptionStrategyStillSetsOverflowFlagsWithoutOverwritingStrategy(): Unit {
        let fixture = OverflowFixtureNodes()
        fixture.defaultAdd.overflowStrategy = OverflowStrategy.WRAPPING
        SetOverflowStrategyForPackages(ArrayList<Package>([fixture.pkg]), OverflowStrategy.NA, jobs: 4)
        @Expect(strategyId(fixture.defaultAdd.overflowStrategy), strategyId(OverflowStrategy.WRAPPING))
        @Expect(fixture.defaultAdd.TestAttr(Attribute.NUMERIC_OVERFLOW), true)
        @Expect(fixture.floatAdd.TestAttr(Attribute.NUMERIC_OVERFLOW), false)
    }
}
