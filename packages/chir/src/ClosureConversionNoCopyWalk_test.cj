package cjcj::chir

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

// Reference: the snapshot-copy walk ClosureConversion.CollectNestedFunctionsInBlockGroup
// used before the no-copy walker (GetBlocks()/GetExpressions()/GetBlockGroups()).
private func CollectNestedLambdasWithCopies(group: BlockGroup, out: ArrayList<Lambda>): Unit {
    for (block in group.GetBlocks()) {
        for (expr in block.GetExpressions()) {
            if (let Some(lambdaExpr) <- (expr as Lambda)) {
                if (let Some(lambdaBody) <- lambdaExpr.GetBody()) {
                    CollectNestedLambdasWithCopies(lambdaBody, out)
                }
                out.add(lambdaExpr)
            } else {
                for (subGroup in expr.GetBlockGroups()) {
                    CollectNestedLambdasWithCopies(subGroup, out)
                }
            }
        }
    }
}

private func AddNoCopyWalkLambda(builder: CHIRBuilder, fn: Function, parent: Block, name: String): (Lambda, Block) {
    let ctx = builder.context
    let ft = ctx.GetFuncTy(ArrayList<Type>(), ctx.GetUnitTy())
    let lambda = builder.CreateLambda(ft, ft, parent, identifier: name)
    parent.AppendExpression(lambda)
    let body = builder.CreateBlockGroup(fn)
    lambda.InitBody(body)
    let entry = builder.CreateBlock(body)
    body.SetEntryBlock(entry)
    return (lambda, entry)
}

@Test
public class ClosureConversionNoCopyWalkTest {
    @TestCase
    public func noCopyWalkMatchesSnapshotWalkOrderAndLeavesIRUntouched(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let _ = builder.CreatePackage("cc_nocopy_walk")
        let ctx = builder.context
        let fn = builder.CreateFunction(ctx.GetFuncTy(ArrayList<Type>(), ctx.GetUnitTy()), "ccNoCopyHost",
            packageName: "cc_nocopy_walk")
        let top = builder.CreateBlockGroup(fn)
        fn.InitBody(top)
        let topEntry = builder.CreateBlock(top)
        top.SetEntryBlock(topEntry)
        let topSecond = builder.CreateBlock(top)
        // topEntry: L1 { L2 { L3 }, L4 }, L5 ; topSecond: L6 { L7 }
        let (l1, e1) = AddNoCopyWalkLambda(builder, fn, topEntry, "L1")
        let (l2, e2) = AddNoCopyWalkLambda(builder, fn, e1, "L2")
        let (l3, _) = AddNoCopyWalkLambda(builder, fn, e2, "L3")
        let (l4, _) = AddNoCopyWalkLambda(builder, fn, e1, "L4")
        let (l5, _) = AddNoCopyWalkLambda(builder, fn, topEntry, "L5")
        let (l6, e6) = AddNoCopyWalkLambda(builder, fn, topSecond, "L6")
        let (l7, _) = AddNoCopyWalkLambda(builder, fn, e6, "L7")

        let blocksBefore = top.GetBlocksRef().size
        let topExprsBefore = topEntry.GetExpressionsRef().size

        let fast = ArrayList<Lambda>()
        CollectNestedLambdasNoCopy(top, fast)
        let reference = ArrayList<Lambda>()
        CollectNestedLambdasWithCopies(top, reference)

        // Post-order per lambda (body first), program order across blocks.
        let expected = ArrayList<Lambda>([l3, l2, l4, l1, l5, l7, l6])
        @Expect(fast.size, expected.size)
        @Expect(reference.size, expected.size)
        for (i in 0..expected.size) {
            @Expect(refEq(fast[i], expected[i]), true)
            @Expect(refEq(fast[i], reference[i]), true)
        }
        // Deterministic: a second walk yields the same sequence.
        let again = ArrayList<Lambda>()
        CollectNestedLambdasNoCopy(top, again)
        @Expect(again.size, fast.size)
        for (i in 0..again.size) {
            @Expect(refEq(again[i], fast[i]), true)
        }
        // Read-only: the walk does not change the IR it iterates in place.
        @Expect(top.GetBlocksRef().size, blocksBefore)
        @Expect(topEntry.GetExpressionsRef().size, topExprsBefore)
    }
}
