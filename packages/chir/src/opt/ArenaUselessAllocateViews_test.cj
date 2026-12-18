package cjcj::chir.opt

import cjcj::chir.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaUselessAllocateViewsTest {
    private func Subclass(f: OptPackageFixture, base: ChirTypeId, name: String): ChirTypeId {
        let ty = f.Nominal(name)
        let def = f.types.ReadType(ty).defId
        var row = f.types.ReadDefinition(def)
        row.superClass = base
        f.types.SetDefinition(def, row)
        return ty
    }

    @TestCase
    func removesAllocationsWrittenOnlyThroughDerivedViews(): Unit {
        let f = OptPackageFixture()
        let record = f.Nominal("Pair", kind: TypeKind.TYPE_STRUCT)
        f.Member(record, "value", f.int)
        let base = f.Nominal("Base")
        f.Member(base, "value", f.int)
        let derived = Subclass(f, base, "Derived")
        let fn = f.Fn("sink", params: [f.int], ret: f.int)
        let body = fn.body
        let slot = fn.Value(ArenaOptRef(f.types, record))
        body.AppendExpr(fn.entry, ExprKind.ALLOCATE, [], result: slot, payload: [UInt64(record)])
        let field = fn.Value(ArenaOptRef(f.types, f.int))
        body.AppendExpr(fn.entry, ExprKind.GET_ELEMENT_REF, [slot], result: field, payload: [0u64])
        body.AppendExpr(fn.entry, ExprKind.STORE, [fn.params[0], field], result: fn.Value(f.unit))
        let obj = fn.Value(ArenaOptRef(f.types, derived))
        body.AppendExpr(fn.entry, ExprKind.ALLOCATE, [], result: obj, payload: [UInt64(derived)])
        let view = fn.Value(ArenaOptRef(f.types, base))
        body.AppendExpr(fn.entry, ExprKind.CLASS_STATIC_CAST, [obj], result: view)
        body.AppendExpr(fn.entry, ExprKind.STORE_ELEMENT_REF, [fn.params[0], view], result: fn.Value(f.unit),
            payload: [0u64])
        let exit = fn.Exit(fn.entry, args: [fn.params[0]])
        fn.Verify()
        body.Unfreeze()
        @Expect(ArenaUselessAllocateElimination.Run(body), 2)
        @Expect(fn.Count(ExprKind.ALLOCATE), 0)
        @Expect(fn.Count(ExprKind.GET_ELEMENT_REF), 0)
        @Expect(fn.Count(ExprKind.CLASS_STATIC_CAST), 0)
        @Expect(fn.Count(ExprKind.STORE), 0)
        @Expect(fn.Count(ExprKind.STORE_ELEMENT_REF), 0)
        @Expect(body.Operand(exit, 0), fn.params[0])
        @Expect(ArenaUselessAllocateElimination.Run(body), 0)
        fn.Verify()
    }

    @TestCase
    func keepsAllocationsWhoseViewsAreReadEscapedOrReturned(): Unit {
        let f = OptPackageFixture()
        let base = f.Nominal("Base")
        f.Member(base, "value", f.int)
        let derived = Subclass(f, base, "Derived")
        let baseRef = ArenaOptRef(f.types, base)
        let intRef = ArenaOptRef(f.types, f.int)
        let escape = f.Decl("escape", [baseRef], f.unit)
        for (scenario in ["load", "escape", "stored", "returned"]) {
            let params = if (scenario == "stored") { [f.int, ArenaOptRef(f.types, intRef)] } else { [f.int] }
            let ret = if (scenario == "returned") { baseRef } else { f.int }
            let fn = f.Fn(scenario, params: params, ret: ret)
            let body = fn.body
            let obj = fn.Value(ArenaOptRef(f.types, derived))
            body.AppendExpr(fn.entry, ExprKind.ALLOCATE, [], result: obj, payload: [UInt64(derived)])
            let view = fn.Value(baseRef)
            body.AppendExpr(fn.entry, ExprKind.CLASS_STATIC_CAST, [obj], result: view)
            let field = fn.Value(intRef)
            body.AppendExpr(fn.entry, ExprKind.GET_ELEMENT_REF, [view], result: field, payload: [0u64])
            body.AppendExpr(fn.entry, ExprKind.STORE, [fn.params[0], field], result: fn.Value(f.unit))
            var out = fn.params[0]
            if (scenario == "load") {
                out = fn.Value(f.int)
                body.AppendExpr(fn.entry, ExprKind.LOAD, [field], result: out)
            } else if (scenario == "escape") {
                fn.Apply(fn.entry, escape, args: [view], result: fn.Value(f.unit))
            } else if (scenario == "stored") {
                body.AppendExpr(fn.entry, ExprKind.STORE, [field, fn.params[1]], result: fn.Value(f.unit))
            } else {
                out = view
            }
            let exit = fn.Exit(fn.entry, args: [out])
            fn.Verify()
            body.Unfreeze()
            @Expect(ArenaUselessAllocateElimination.Run(body), 0)
            @Expect(fn.Count(ExprKind.ALLOCATE), 1)
            @Expect(fn.Count(ExprKind.CLASS_STATIC_CAST), 1)
            @Expect(fn.Count(ExprKind.GET_ELEMENT_REF), 1)
            @Expect(body.Operand(exit, 0), out)
            fn.Verify()
        }
    }

    @TestCase
    func removesChainedUpcastFieldAddress(): Unit {
        let f = OptPackageFixture()
        let base = f.Nominal("Base")
        f.Member(base, "value", f.int)
        let derived = Subclass(f, base, "Derived")
        let fn = f.Fn("chain", params: [f.int], ret: f.int)
        let body = fn.body
        let obj = fn.Value(ArenaOptRef(f.types, derived))
        body.AppendExpr(fn.entry, ExprKind.ALLOCATE, [], result: obj, payload: [UInt64(derived)])
        let view = fn.Value(ArenaOptRef(f.types, base))
        body.AppendExpr(fn.entry, ExprKind.CLASS_STATIC_CAST, [obj], result: view)
        let field = fn.Value(ArenaOptRef(f.types, f.int))
        body.AppendExpr(fn.entry, ExprKind.GET_ELEMENT_REF, [view], result: field, payload: [0u64])
        body.AppendExpr(fn.entry, ExprKind.STORE, [fn.params[0], field], result: fn.Value(f.unit))
        let exit = fn.Exit(fn.entry, args: [fn.params[0]])
        fn.Verify()
        body.Unfreeze()
        @Expect(ArenaUselessAllocateElimination.Run(body), 1)
        @Expect(fn.Count(ExprKind.ALLOCATE), 0)
        @Expect(fn.Count(ExprKind.CLASS_STATIC_CAST), 0)
        @Expect(fn.Count(ExprKind.GET_ELEMENT_REF), 0)
        @Expect(fn.Count(ExprKind.STORE), 0)
        @Expect(body.Operand(exit, 0), fn.params[0])
        fn.Verify()
    }

    @TestCase
    func keepsAllocationsBehindNonUpcastCasts(): Unit {
        let f = OptPackageFixture()
        let base = f.Nominal("Base")
        f.Member(base, "value", f.int)
        let derived = Subclass(f, base, "Derived")
        let other = f.Nominal("Other")
        f.Member(other, "value", f.int)
        for (scenario in ["downcast", "unrelated"]) {
            let allocated = base
            let target = if (scenario == "downcast") { derived } else { other }
            let fn = f.Fn(scenario, params: [f.int], ret: f.int)
            let body = fn.body
            let obj = fn.Value(ArenaOptRef(f.types, allocated))
            body.AppendExpr(fn.entry, ExprKind.ALLOCATE, [], result: obj, payload: [UInt64(allocated)])
            let view = fn.Value(ArenaOptRef(f.types, target))
            body.AppendExpr(fn.entry, ExprKind.CLASS_STATIC_CAST, [obj], result: view)
            body.AppendExpr(fn.entry, ExprKind.STORE_ELEMENT_REF, [fn.params[0], view], result: fn.Value(f.unit),
                payload: [0u64])
            fn.Exit(fn.entry, args: [fn.params[0]])
            fn.Verify()
            body.Unfreeze()
            @Expect(ArenaUselessAllocateElimination.Run(body), 0)
            @Expect(fn.Count(ExprKind.ALLOCATE), 1)
            @Expect(fn.Count(ExprKind.CLASS_STATIC_CAST), 1)
            @Expect(fn.Count(ExprKind.STORE_ELEMENT_REF), 1)
            fn.Verify()
        }
    }
}
