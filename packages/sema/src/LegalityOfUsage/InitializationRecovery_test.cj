package cjcj::sema.LegalityOfUsage

import cjcj::ast.*
import cjcj::basic.{DiagnosticEngine, DiagCategory, DiagKindRefactor}
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class InitializationRecoveryTest {
    private func store(target: VarDecl): AssignExpr {
        target.EnableAttr(Attribute.INITIALIZATION_CHECKED)
        target.isVar = true
        let left = CreateRefExpr(target)
        left.EnableAttr(Attribute.LEFT_VALUE)
        let assign = AssignExpr()
        assign.leftValue = left
        assign.rightExpr = LitConstExpr()
        return assign
    }

    @TestCase
    func emptySetterStillChecksReceiver(): Unit {
        let target = VarDecl()
        let call = CallExpr()
        call.sourceExpr = AssignExpr()
        call.baseFunc = store(target)
        CheckInitialization(ASTContext(Package()), DiagnosticEngine(), call)
        @Expect(target.TestAttr(Attribute.INITIALIZED))
    }

    @TestCase
    func missingReorderedArgumentStillChecksRemainingSlots(): Unit {
        let target = VarDecl()
        let call = CallExpr()
        let slots = ArrayList<Option<FuncArg>>()
        slots.add(None)
        slots.add(CreateFuncArg(store(target)))
        call.desugarArgs = slots
        CheckInitialization(ASTContext(Package()), DiagnosticEngine(), call)
        @Expect(target.TestAttr(Attribute.INITIALIZED))
    }

    @TestCase
    func defaultReturnDoesNotExitConstructor(): Unit {
        let owner = ClassDecl()
        let members = ClassBody()
        owner.body = members
        let field = VarDecl()
        field.outerDecl = owner
        members.decls.add(field)
        let ctor = FuncDecl()
        ctor.outerDecl = owner
        ctor.EnableAttr(Attribute.CONSTRUCTOR)
        let body = FuncBody()
        ctor.funcBody = body
        body.funcDecl = ctor
        let params = FuncParamList()
        let param = FuncParam()
        param.assignment = ReturnExpr()
        params.params.add(param)
        body.paramLists.add(params)
        let block = Block()
        block.body.add(store(field))
        body.body = block
        CheckInitialization(ASTContext(Package()), DiagnosticEngine(), ctor)
        @Expect(field.TestAttr(Attribute.INITIALIZED))
    }

    @TestCase
    func initializedThisDoesNotInitializeItsField(): Unit {
        let ctx = ASTContext(Package())
        let owner = StructDecl()
        owner.EnableAttr(Attribute.INITIALIZED)
        let gate = Symbol("S", node: owner)
        gate.scopeName = "a_a"
        ctx.invertedIndex.Index(gate)
        let field = VarDecl()
        field.identifier = SrcIdentifier("value")
        field.outerDecl = owner
        field.scopeName = "a0a"
        let base = CreateRefExpr(owner)
        base.isThis = true
        base.isAlone = false
        let member = CreateMemberAccess(base, field)
        member.scopeName = field.scopeName
        let diag = DiagnosticEngine()
        CheckInitialization(ctx, diag, member)
        @Expect(diag.GetCategoryDiagnostic(DiagCategory.SEMA).any({ d =>
            d.rKind == DiagKindRefactor.sema_used_before_initialization
        }))
    }
}
