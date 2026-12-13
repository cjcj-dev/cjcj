package cjcj::chir.tests

import cjcj::chir.*
import cjcj::chir.opt.{ArenaClosureConversion, ArenaReplaceSrcCodeImportedVal, OptBodyFixture, OptPackageFixture}
import cjcj::chir.ser.{ChirArenaDeserializer, ChirArenaSerializer}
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

    private func ImportedFunction(f: OptPackageFixture, name: String): OptBodyFixture {
        let host = f.Fn(name, pkgName: "dependency", attrs: ArenaAttr(Attribute.IMPORTED))
        var row = f.types.ReadFunction(host.id)
        row.linkage = UInt8(CHIRFB_LINKAGE_EXTERNAL)
        f.types.SetFunction(host.id, row)
        f.pkg.srcCodeImportedFuncs.add(host.id)
        return host
    }

    private func NestedLambdas(f: OptPackageFixture, host: OptBodyFixture, consume: FuncId, prefix: String): Unit {
        // Only the inner callback escapes. Its environment is allocated in the lifted outer body.
        let (outer, outerEntry) = Lambda(f.types, host, host.entry, prefix + "outer")
        let (inner, innerEntry) = Lambda(f.types, host, outerEntry, prefix + "inner")
        host.Exit(innerEntry)
        host.Apply(outerEntry, consume, args: [inner], result: host.Value(f.unit))
        host.Exit(outerEntry)
        host.body.AppendExpr(host.entry, ExprKind.APPLY, [outer], result: host.Value(f.unit),
            payload: [0u64, UInt64(ARENA_INVALID_ID), 0u64])
        host.Exit(host.entry)
        host.Verify()
    }

    private func ClosureWire(omitOuter!: Bool = false): ChirArenaWirePackage {
        let f = OptPackageFixture()
        let host = ImportedFunction(f, "host")
        let consume = f.Decl("consume", [f.types.ReadFunction(host.id).signature], f.unit)
        NestedLambdas(f, host, consume, "_CL")

        // Both imports have a local caller, but only the simple body is safe to keep for codegen.
        let simple = ImportedFunction(f, "simple")
        simple.Exit(simple.entry)
        simple.Verify()
        let localHost = f.Fn("localHost")
        localHost.Apply(localHost.entry, host.id, result: localHost.Value(f.unit))
        localHost.Apply(localHost.entry, simple.id, result: localHost.Value(f.unit))
        NestedLambdas(f, localHost, consume, "_CLlocal_")

        let opts = GlobalOptions()
        opts.SetOptimizationLevel(OptimizationLevel.O2)
        let closure = ArenaClosureConversion.RunOnPackage(f.pkg, opts: opts)
        @Assert(closure.uselessClasses.size, 1)
        @Assert(closure.uselessLambdas.size, 2)
        let lambdas = closure.uselessLambdas.toArray().filter({ id =>
            !omitOuter || f.types.ReadString(f.types.ReadFunction(id).name) != "@_CLouter"
        })
        ArenaReplaceSrcCodeImportedVal().Run(f.pkg, uselessClasses: closure.uselessClasses.toArray(),
            uselessLambda: lambdas, keepForCodegen: true)
        @Assert(f.pkg.codegenSourceImports.contains(simple.id))
        @Assert(!f.pkg.codegenSourceImports.contains(host.id))
        return ArenaPhase5BWirePackage(f.pkg)
    }

    @TestCase
    func nestedEscapingLambdaInImportedBodyRoundTripsCR01(): Unit {
        let wire = ClosureWire()
        try (data = ChirArenaSerializer.Serialize(wire)) {
            let decoded = ChirArenaDeserializer.Deserialize(data.GetBufferPointer(), data.size)
            let nameOf = { body: ChirFuncArena =>
                decoded.types.ReadString(decoded.types.ReadFunction(body.FunctionId()).name)
            }
            let names = decoded.functions.map(nameOf)
            @Expect(names.contains("host"))
            @Expect(names.contains("consume"))
            @Expect(!names.contains("@_CLouter"))
            @Expect(!names.contains("@_CLinner"))

            let bodies = decoded.functions.filter({ body => body.RootGroup() != ARENA_INVALID_ID }).map(nameOf)
            @Expect(!bodies.contains("host"))
            @Expect(bodies.contains("simple"))
            @Expect(bodies.contains("localHost"))
            @Expect(bodies.contains("@_CLlocal_outer"))
            @Expect(bodies.contains("@_CLlocal_inner"))

            let classes = decoded.definitions.map({ id =>
                decoded.types.ReadString(decoded.types.ReadDefinition(id).name)
            })
            @Expect(classes.contains("$ClLlocal_inner$0"))
            @Expect(!classes.contains("$ClLinner$0"))
        }
    }

    @TestCase
    func keepingImportedOuterAfterDroppingInnerClassBreaksCR01(): Unit {
        let wire = ClosureWire(omitOuter: true)
        let error = try {
            ChirArenaSerializer.Serialize(wire).close()
            ""
        } catch (e: IllegalArgumentException) {
            e.message
        }
        @Expect(error, "missing declaration or body row in CR01 directory")
    }
}
