package cjcj::chir

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaFallbackLocationsTest {
    @TestCase
    func warningBlocksMatchTheImportersLegacyIdsAcrossGroups(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let _ = builder.CreatePackage("warning_blocks")
        let sig = context.GetFuncTy(ArrayList<Type>(), context.GetUnitTy())
        let fn = builder.CreateFunction(sig, "caller")
        let root = builder.CreateBlockGroup(fn)
        fn.InitBody(root)
        let entry = builder.CreateBlock(root)
        let next = builder.CreateBlock(root)
        let lambda = builder.CreateLambda(sig, sig, entry)
        entry.AppendExpression(lambda)
        let nested = builder.CreateBlockGroup(fn)
        lambda.InitBody(nested)
        let inner = builder.CreateBlock(nested)
        let innerExit = builder.CreateExit(None, inner)
        inner.AppendExpression(innerExit)
        let jump = builder.CreateGoTo(next, entry)
        entry.AppendExpression(jump)
        next.AppendExpression(builder.CreateExit(None, next))
        let elsewhere = Block("outside", None)
        let pending = HashMap<Block, Expression>()
        pending[next] = jump
        pending[inner] = innerExit
        pending[entry] = builder.CreateExit(None, entry)
        pending[elsewhere] = jump

        let pkg = ChirArenaPackage(ChirTypeArena(), name: "warning_blocks")
        let (body, values, exprs) = ChirArenaImporter.ImportForMaterialization(fn, pkg.typeArena)
        ArenaApplyMaybeUnreachable(pkg, body, root, pending)
        let expected = HashMap<UInt64, ExprId>()
        for (i in 0..values.size) {
            let marker: Option<Expression> = if (refEq(values[i], next)) { Some(jump) }
                else if (refEq(values[i], inner)) { Some(innerExit) } else { None }
            if (let Some(term) <- marker) {
                for (j in 0..exprs.size) {
                    if (refEq(exprs[j], term)) {
                        let id = body.ReadValue(body.ValueIdAt(UInt32(i))).meta
                        expected[(UInt64(body.FunctionId()) << 32) | UInt64(id)] = UInt32(j)
                    }
                }
            }
        }
        @Expect(expected.size, 2)
        @Expect(pkg.maybeUnreachable.size, expected.size)
        for ((key, id) in expected) { @Expect(pkg.maybeUnreachable.get(key), Some(id)) }
        @Expect(pending.size, 1)
        @Expect(pending.contains(elsewhere))
    }
}
