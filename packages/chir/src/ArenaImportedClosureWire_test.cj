package cjcj::chir

import cjcj::option.{GlobalOptions, OptimizationLevel}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaImportedClosureWireTest {
    private func Lambda(types: ChirTypeArena, host: OptBodyFixture, block: BlockId, name: String): (ValId, BlockId) {
        let body = host.body
        let sig = types.ReadFunction(host.id).signature
        let symbol = UInt64(types.strings.Intern(name))
        let value = host.Value(sig)
        let lambda = body.AppendExpr(block, ExprKind.LAMBDA, [], result: value,
            payload: [UInt64(sig), symbol, symbol, 1u64, 0u64, UInt64(ARENA_INVALID_ID), UInt64(ARENA_INVALID_ID)])
        let group = body.CreateGroup()
        let entry = body.CreateBlock(group)
        body.SetGroupEntry(group, entry)
        body.SetOwnedGroups(lambda, [group])
        return (value, entry)
    }

    @TestCase
    func nestedEscapingLambdaInImportedBodyRoundTripsCR01(): Unit {
        let f = OptPackageFixture()
        let host = f.Fn("host", pkgName: "dependency", attrs: ArenaAttr(Attribute.IMPORTED))
        f.pkg.srcCodeImportedFuncs.add(host.id)
        let consume = f.Decl("consume", [f.types.ReadFunction(host.id).signature], f.unit)
        // Only the inner callback escapes. Its environment is allocated in the lifted outer body.
        let (outer, outerEntry) = Lambda(f.types, host, host.entry, "_CLouter")
        let (inner, innerEntry) = Lambda(f.types, host, outerEntry, "_CLinner")
        host.Exit(innerEntry)
        host.Apply(outerEntry, consume, args: [inner], result: host.Value(f.unit))
        host.Exit(outerEntry)
        host.body.AppendExpr(host.entry, ExprKind.APPLY, [outer], result: host.Value(f.unit),
            payload: [0u64, UInt64(ARENA_INVALID_ID), 0u64])
        host.Exit(host.entry)
        host.Verify()

        let opts = GlobalOptions()
        opts.SetOptimizationLevel(OptimizationLevel.O2)
        let closure = ArenaClosureConversion.RunOnPackage(f.pkg, opts: opts)
        @Assert(closure.uselessClasses.size, 1)
        ArenaReplaceSrcCodeImportedVal().Run(f.pkg, uselessClasses: closure.uselessClasses.toArray(),
            uselessLambda: closure.uselessLambdas.toArray(), keepForCodegen: true)
        let wire = ArenaPhase5BWirePackage(f.pkg)
        try (data = ChirArenaSerializer.Serialize(wire)) {
            let decoded = ChirArenaDeserializer.Deserialize(data.GetBufferPointer(), data.size)
            let names = decoded.functions.map({ body =>
                decoded.types.ReadString(decoded.types.ReadFunction(body.FunctionId()).name)
            })
            @Expect(names.contains("host"))
            @Expect(names.contains("consume"))
            @Expect(!names.contains("@_CLouter"))
            @Expect(!names.contains("@_CLinner"))
        }
    }
}
