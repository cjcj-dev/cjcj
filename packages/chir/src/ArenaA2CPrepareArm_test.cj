package cjcj::chir

import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.{ArrayLit, AssignExpr, BinaryExpr, CallExpr, ForInExpr, IfExpr, LambdaExpr, LitConstExpr,
    MatchExpr, MemberAccess, ParenExpr, RefExpr, ReturnExpr, SpawnExpr, SubscriptExpr, ThrowExpr, TryExpr,
    TupleLit, TypeConvExpr, UnaryExpr, VarDecl, VarWithPatternDecl, WhileExpr}

// PrepareNode picks its arm from the AST kind instead of walking a class cascade.
// For every node class the cascade handles, the kind table has to name the arm
// the cascade itself would have chosen.
@Test
class ArenaA2CPrepareArmTest {
    @TestCase
    func kindDispatchAgreesWithTheClassCascade(): Unit {
        @Expect(ArenaPrepareArm(LitConstExpr()), 0)
        @Expect(ArenaPrepareArmByType(LitConstExpr()), 0)
        @Expect(ArenaPrepareArm(BinaryExpr()), 1)
        @Expect(ArenaPrepareArmByType(BinaryExpr()), 1)
        @Expect(ArenaPrepareArm(UnaryExpr()), 2)
        @Expect(ArenaPrepareArmByType(UnaryExpr()), 2)
        @Expect(ArenaPrepareArm(TypeConvExpr()), 3)
        @Expect(ArenaPrepareArmByType(TypeConvExpr()), 3)
        @Expect(ArenaPrepareArm(RefExpr()), 4)
        @Expect(ArenaPrepareArmByType(RefExpr()), 4)
        @Expect(ArenaPrepareArm(VarDecl()), 5)
        @Expect(ArenaPrepareArmByType(VarDecl()), 5)
        @Expect(ArenaPrepareArm(VarWithPatternDecl()), 6)
        @Expect(ArenaPrepareArmByType(VarWithPatternDecl()), 6)
        @Expect(ArenaPrepareArm(AssignExpr()), 7)
        @Expect(ArenaPrepareArmByType(AssignExpr()), 7)
        @Expect(ArenaPrepareArm(CallExpr()), 8)
        @Expect(ArenaPrepareArmByType(CallExpr()), 8)
        @Expect(ArenaPrepareArm(LambdaExpr()), 9)
        @Expect(ArenaPrepareArmByType(LambdaExpr()), 9)
        @Expect(ArenaPrepareArm(ArrayLit()), 10)
        @Expect(ArenaPrepareArmByType(ArrayLit()), 10)
        @Expect(ArenaPrepareArm(SubscriptExpr()), 11)
        @Expect(ArenaPrepareArmByType(SubscriptExpr()), 11)
        @Expect(ArenaPrepareArm(MemberAccess()), 12)
        @Expect(ArenaPrepareArmByType(MemberAccess()), 12)
        @Expect(ArenaPrepareArm(SpawnExpr()), 13)
        @Expect(ArenaPrepareArmByType(SpawnExpr()), 13)
        @Expect(ArenaPrepareArm(ForInExpr()), 14)
        @Expect(ArenaPrepareArmByType(ForInExpr()), 14)
        @Expect(ArenaPrepareArm(TryExpr()), 15)
        @Expect(ArenaPrepareArmByType(TryExpr()), 15)
        @Expect(ArenaPrepareArm(MatchExpr()), 16)
        @Expect(ArenaPrepareArmByType(MatchExpr()), 16)
    }

    @TestCase
    func structuralExpressionsShareTheGenericArm(): Unit {
        @Expect(ArenaPrepareArm(IfExpr()), 17)
        @Expect(ArenaPrepareArmByType(IfExpr()), 17)
        @Expect(ArenaPrepareArm(ParenExpr()), 17)
        @Expect(ArenaPrepareArmByType(ParenExpr()), 17)
        @Expect(ArenaPrepareArm(ReturnExpr()), 17)
        @Expect(ArenaPrepareArmByType(ReturnExpr()), 17)
        @Expect(ArenaPrepareArm(WhileExpr()), 17)
        @Expect(ArenaPrepareArmByType(WhileExpr()), 17)
        @Expect(ArenaPrepareArm(TupleLit()), 17)
        @Expect(ArenaPrepareArmByType(TupleLit()), 17)
        @Expect(ArenaPrepareArm(ThrowExpr()), 17)
        @Expect(ArenaPrepareArmByType(ThrowExpr()), 17)
    }

    @TestCase
    func armsThatPrepareTheirOwnChildrenSkipTheGenericWalk(): Unit {
        let own: Array<Int64> = [3, 5, 6, 8, 9, 13, 14, 15]
        for (arm in 0..19) {
            @Expect(ArenaPrepareArmWalksChildren(arm), !own.contains(arm))
        }
    }
}
