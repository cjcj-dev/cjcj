package cjcj::sema.GenericInstantiation

import cjcj::ast.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class AstCompactionWiringTest {
    @TestCase
    func partialInstantiationDeferredBackfillWritesCurrentTargetsAfterVisitorRebuild(): Unit {
        let owner = ClassDecl()
        let method = FuncDecl()
        method.identifier = SrcIdentifier("f")
        method.outerDecl = owner
        method.isConst = true
        method.funcBody = FuncBody()
        let receiver = RefExpr()
        receiver.isThis = true
        let access = MemberAccess()
        access.baseExpr = receiver
        access.field = SrcIdentifier("f")
        access.targets.add(Some(method))
        let field = VarDecl()
        field.initializer = access
        let body = ClassBody()
        body.decls.add(field)
        body.decls.add(method)
        owner.body = body
        let placeholder = FuncDecl()

        let clone = (PartialInstantiation.Instantiate(owner, { from: Node, to: Node =>
            if (refEq(from, access)) {
                let clonedAccess = (to as MemberAccess).getOrThrow()
                clonedAccess.ClearTargets()
                clonedAccess.targets.add(Some(placeholder))
            }
        }) as ClassDecl).getOrThrow()
        let clonedDecls = clone.body.getOrThrow().decls
        @Assert(clonedDecls.size, 2)
        let clonedField = (clonedDecls[0] as VarDecl).getOrThrow()
        let clonedMethod = (clonedDecls[1] as FuncDecl).getOrThrow()
        let clonedAccess = (clonedField.initializer.getOrThrow() as MemberAccess).getOrThrow()
        @Expect(!refEq(clonedMethod, method))
        @Assert(clonedAccess.targets.size, 1)
        @Expect(refEq(clonedAccess.targets[0].getOrThrow(), clonedMethod))
    }
}
