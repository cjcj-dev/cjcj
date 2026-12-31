package cjcj::chir.opt

import cjcj::basic.OptRemarks
import cjcj::chir.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaOptRemarksTest {
    @BeforeEach
    func enable(): Unit { OptRemarks.Enable("") }

    @AfterEach
    func reset(): Unit { OptRemarks.Reset() }

    private func has(pass: String, outcome: String, function: String, reason: String): Bool {
        OptRemarks.Remarks().any({ r => r.pass == pass && r.outcome == outcome &&
            r.function == function && r.reason == reason && !r.detail.isEmpty() })
    }

    @TestCase
    func inlineReportsTheCallerAndRetainsFallbacks(): Unit {
        let f = OptPackageFixture()
        let small = f.Fn("small")
        small.Exit(small.entry)
        let recursive = f.Fn("recursive")
        recursive.Apply(recursive.entry, recursive.id)
        recursive.Exit(recursive.entry)
        let large = f.Fn("large")
        let literal = ArenaOptLiteral(large.body, f.int, LiteralKind.INT, bits: 2)
        for (_ in 0..40) {
            large.body.AppendExpr(large.entry, ExprKind.CONSTANT, [literal], result: large.Value(f.int))
        }
        large.Exit(large.entry)
        let caller = f.Fn("caller")
        caller.Apply(caller.entry, small.id)
        caller.Apply(caller.entry, recursive.id)
        caller.Apply(caller.entry, large.id)
        caller.Apply(caller.entry, f.Decl("external", [], f.unit))
        caller.Exit(caller.entry)
        let pass = ArenaFunctionInline(f.pkg, jobs: 2)
        @Expect(pass.RunOnPackage(), 1)
        @Expect(has("inline", "applied", "caller", "inlined"))
        @Expect(has("inline", "missed", "caller", "recursive"))
        @Expect(has("inline", "missed", "caller", "too-large"))
        @Expect(has("inline", "missed", "caller", "non-inlineable"))
        @Expect(!pass.GetFallbackDiagnostics().isEmpty())
    }

    @TestCase
    func devirtDistinguishesConcreteAndPolymorphicReceivers(): Unit {
        let f = OptPackageFixture()
        let base = f.Nominal("Shape", interfaceDef: true)
        let ref = ArenaOptRef(f.types, base)
        let slot = f.Decl("area", [ref], f.int, owner: f.types.ReadType(base).defId,
            attrs: ArenaAttr(Attribute.ABSTRACT))
        for (name in ["Square", "Circle"]) {
            let leaf = f.Nominal(name, parents: [base])
            let leafRef = ArenaOptRef(f.types, leaf)
            let method = f.Decl("area", [leafRef], f.int, owner: f.types.ReadType(leaf).defId)
            f.Table(leaf, base, slot, method)
            let caller = f.Fn(name, params: [if (name == "Square") { leafRef } else { ref }])
            caller.Invoke(slot, caller.params[0], base, caller.Value(f.int))
            caller.Exit(caller.entry)
            caller.Verify()
        }
        @Expect(ArenaDevirtualization.RunOnPackage(f.pkg, jobs: 2), 1)
        @Expect(has("devirt", "applied", "Square", "direct-call"))
        @Expect(has("devirt", "missed", "Circle", "multiple-targets"))
    }

    @TestCase
    func scalarReplacementReportsEachAllocationOnce(): Unit {
        let ir = OptIR("remarks")
        let int = ir.types.GetInt64Ty()
        let def = ir.Nominal(CustomDefKind.TYPE_CLASS, ir.pkg.name, "Cell")
        let ty = ir.types.GetClassTy(def, [])
        ir.SetNominalType(def, ty)
        ir.Field(def, "field", int)
        let ref = ir.types.GetRefTy(ty)
        let caller = ir.Declare(ir.types.GetFuncTy([], ref), "make", srcCodeIdentifier: "make")
        let entry = caller.Group().Block()
        entry.Allocate(ref, ty)
        let array = ir.types.GetRawArrayTy(int, 1)
        entry.emit.CreateRawArrayAllocate(ir.types.GetRefTy(array), int,
            entry.Int(int, ARENA_SROA_MAX_CFG_SLOTS_PER_ALLOCATION + 1), entry.id)
        entry.Allocate(ir.types.GetRefTy(int), int)
        entry.Exit(value: Some(entry.Allocate(ref, ty)))
        let pkg = ir.Finish()
        @Expect(ArenaScalarReplacement.RunOnPackage(pkg, jobs: 2), 1)
        @Expect(has("escape", "applied", "make", "stack-promoted"))
        @Expect(has("escape", "missed", "make", "escaped"))
        @Expect(has("sroa", "applied", "make", "scalar-replaced"))
        @Expect(has("sroa", "missed", "make", "escapes"))
        @Expect(has("sroa", "missed", "make", "bloat-guard"))
        @Expect(has("sroa", "missed", "make", "non-struct"))
        @Expect(OptRemarks.Remarks().size, 8)
    }
}
