package cjcj::chir

import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.{ArrayLit, AssignExpr, BinaryExpr, Block as AstBlock, CallExpr, DoWhileExpr, ForInExpr,
    IfExpr, JumpExpr, LambdaExpr, LitConstExpr, MatchExpr, MemberAccess, ParenExpr, RefExpr, ReturnExpr,
    SpawnExpr, SubscriptExpr, ThrowExpr, TryExpr, TupleLit, TypeConvExpr, UnaryExpr, VarDecl,
    VarWithPatternDecl, WhileExpr}

// PrepareNode and PreFilterNode pick their arm from the AST kind instead of walking
// a class cascade. For every node class a cascade handles, its kind table has to
// name the arm the cascade itself would have chosen.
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

    @TestCase
    func preFilterKindDispatchAgreesWithTheClassCascade(): Unit {
        @Expect(ArenaPreFilterArm(LitConstExpr()), 0)
        @Expect(ArenaPreFilterArmByType(LitConstExpr()), 0)
        @Expect(ArenaPreFilterArm(BinaryExpr()), 1)
        @Expect(ArenaPreFilterArmByType(BinaryExpr()), 1)
        @Expect(ArenaPreFilterArm(UnaryExpr()), 2)
        @Expect(ArenaPreFilterArmByType(UnaryExpr()), 2)
        @Expect(ArenaPreFilterArm(TypeConvExpr()), 3)
        @Expect(ArenaPreFilterArmByType(TypeConvExpr()), 3)
        @Expect(ArenaPreFilterArm(RefExpr()), 4)
        @Expect(ArenaPreFilterArmByType(RefExpr()), 4)
        @Expect(ArenaPreFilterArm(VarDecl()), 5)
        @Expect(ArenaPreFilterArmByType(VarDecl()), 5)
        @Expect(ArenaPreFilterArm(VarWithPatternDecl()), 6)
        @Expect(ArenaPreFilterArmByType(VarWithPatternDecl()), 6)
        @Expect(ArenaPreFilterArm(AssignExpr()), 7)
        @Expect(ArenaPreFilterArmByType(AssignExpr()), 7)
        @Expect(ArenaPreFilterArm(CallExpr()), 8)
        @Expect(ArenaPreFilterArmByType(CallExpr()), 8)
        @Expect(ArenaPreFilterArm(LambdaExpr()), 9)
        @Expect(ArenaPreFilterArmByType(LambdaExpr()), 9)
        @Expect(ArenaPreFilterArm(ArrayLit()), 10)
        @Expect(ArenaPreFilterArmByType(ArrayLit()), 10)
        @Expect(ArenaPreFilterArm(SubscriptExpr()), 11)
        @Expect(ArenaPreFilterArmByType(SubscriptExpr()), 11)
        @Expect(ArenaPreFilterArm(MemberAccess()), 12)
        @Expect(ArenaPreFilterArmByType(MemberAccess()), 12)
        @Expect(ArenaPreFilterArm(SpawnExpr()), 13)
        @Expect(ArenaPreFilterArmByType(SpawnExpr()), 13)
        @Expect(ArenaPreFilterArm(ForInExpr()), 14)
        @Expect(ArenaPreFilterArmByType(ForInExpr()), 14)
        @Expect(ArenaPreFilterArm(TryExpr()), 15)
        @Expect(ArenaPreFilterArmByType(TryExpr()), 15)
        @Expect(ArenaPreFilterArm(MatchExpr()), 16)
        @Expect(ArenaPreFilterArmByType(MatchExpr()), 16)
        @Expect(ArenaPreFilterArm(AstBlock()), 17)
        @Expect(ArenaPreFilterArmByType(AstBlock()), 17)
        @Expect(ArenaPreFilterArm(IfExpr()), 18)
        @Expect(ArenaPreFilterArmByType(IfExpr()), 18)
        @Expect(ArenaPreFilterArm(WhileExpr()), 19)
        @Expect(ArenaPreFilterArmByType(WhileExpr()), 19)
        @Expect(ArenaPreFilterArm(DoWhileExpr()), 20)
        @Expect(ArenaPreFilterArmByType(DoWhileExpr()), 20)
        @Expect(ArenaPreFilterArm(JumpExpr()), 21)
        @Expect(ArenaPreFilterArmByType(JumpExpr()), 21)
        @Expect(ArenaPreFilterArm(ThrowExpr()), 22)
        @Expect(ArenaPreFilterArmByType(ThrowExpr()), 22)
        @Expect(ArenaPreFilterArm(ParenExpr()), 23)
        @Expect(ArenaPreFilterArmByType(ParenExpr()), 23)
        @Expect(ArenaPreFilterArm(ReturnExpr()), 24)
        @Expect(ArenaPreFilterArmByType(ReturnExpr()), 24)
        @Expect(ArenaPreFilterArm(TupleLit()), 25)
        @Expect(ArenaPreFilterArmByType(TupleLit()), 25)
    }
}
