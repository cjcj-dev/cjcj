package cjcj::ast

import std.unittest.*
import std.unittest.testmacro.*

@Test
public class BodyTypeckResultsStorageTest {
    @TestCase
    public func clearingSubrangeDropsDenseAndSparseEdits(): Unit {
        let pkg = Package("storage")
        let file = File()
        let root = VarDecl()
        let parsed = RefExpr()
        root.initializer = Some(parsed)
        parsed.ref.targets.add(Some(root))
        pkg.files.add(file)
        file.decls.add(root)
        let ctx = ASTContext(pkg)
        ctx.AssignPackageNodeIds(pkg)
        let base = Int64(ctx.GetNodeId(root).raw)
        let child = Int64(ctx.GetNodeId(parsed).raw)
        let slots = Array<Int32>(ctx.GetAssignedNodeCount(), repeat: 0)
        let result = BodyTypeckResults(root, base, child - base + 1, 0, slots)
        let mark = parsed.visitedByWalkerID
        let ty = PrimitiveTy(TypeKind.TYPE_INT64)
        WithParallelBodySema({ =>
            result.Run<Unit>({ =>
                root.EnableAttr(Attribute.IS_CHECK_VISITED)
                parsed.EnableAttr(Attribute.IS_CAPTURE)
                parsed.SetTy(ty)
                parsed.ref.target = Some(root)
                parsed.ref.targets.clear()
                let _ = Walker(parsed).Walk()
                @Expect(parsed.TestAttr(Attribute.IS_CAPTURE) && parsed.ref.target.isSome())
                @Expect(parsed.ref.targets.isEmpty())
                @Expect(parsed.TyKind(), TypeKind.TYPE_INT64)
                result.ClearRange(child, child + 1)
                @Expect(!parsed.TestAttr(Attribute.IS_CAPTURE) && parsed.ref.target.isNone())
                @Expect(parsed.ref.targets.size, 1)
                @Expect(parsed.TyKind(), TypeKind.TYPE_INITIAL)
            })
        })
        @Expect(!root.TestAttr(Attribute.IS_CHECK_VISITED))
        result.ApplyToAST()
        @Expect(root.TestAttr(Attribute.IS_CHECK_VISITED))
        @Expect(!parsed.TestAttr(Attribute.IS_CAPTURE) && parsed.ref.target.isNone())
        @Expect(parsed.ref.targets.size, 1)
        @Expect(parsed.visitedByWalkerID, mark)
    }

    @TestCase
    public func numericLiteralEditsPreserveOverflowState(): Unit {
        let pkg = Package("literal")
        let file = File()
        let decl = VarDecl()
        let literal = LitConstExpr()
        literal.constNumValue.asInt = IntLiteral(300i64, TypeKind.TYPE_INT8, true, max: true)
        decl.initializer = Some(literal)
        file.decls.add(decl)
        pkg.files.add(file)
        let ctx = ASTContext(pkg)
        ctx.AssignPackageNodeIds(pkg)
        let id = Int64(ctx.GetNodeId(literal).raw)
        let slots = Array<Int32>(ctx.GetAssignedNodeCount(), repeat: 0)
        let result = BodyTypeckResults(literal, id, 1, 0, slots)

        WithParallelBodySema({ =>
            result.Run<Unit>({ =>
                literal.constNumValue.asInt.SetSaturatingValue()
                @Expect(literal.constNumValue.asInt.`Int64`(), 127)
            })
        })
        @Expect(literal.constNumValue.asInt.`Int64`(), 300)
        result.ApplyToAST()
        @Expect(literal.constNumValue.asInt.`Int64`(), 127)
    }
}
