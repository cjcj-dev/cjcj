// Build with src/opt/ArenaOptTestHelper_test.cj in the chir.opt test package.
package cjcj::chir.opt

import cjcj::chir.*

@Test
class PartialEscapeTest {
    @TestCase
    func ImportedSpecializationAndReadOnlyApply(): Unit {
        for (mutates in [false, true]) {
            let ir = OptIR("client")
            let int = ir.types.GetInt64Ty()
            let t = ir.types.InternGenericType("T", "T")
            let generic = ir.Nominal(CustomDefKind.TYPE_CLASS, "builder", "Box")
            ir.SetNominalType(generic, ir.types.GetClassTy(generic, [t]))
            var decl = ir.types.ReadDefinition(generic)
            decl.genericParams = ir.types.StoreDeclarationIds([t])
            ir.types.SetDefinition(generic, decl)
            ir.Field(generic, "x", t)
            let def = ir.Nominal(CustomDefKind.TYPE_CLASS, "builder", "IntBox")
            let ty = ir.types.GetClassTy(def, [])
            ir.SetNominalType(def, ty)
            var row = ir.types.ReadDefinition(def)
            row.attrBits = ArenaAttr(Attribute.IMPORTED)
            row.genericDecl = generic
            ir.types.SetDefinition(def, row)
            ir.Field(def, "x", int)
            let ref = ir.types.GetRefTy(ty)
            let getter = ir.Declare(ir.types.GetFuncTy([ref], int), "get")
            let block = getter.Group().Block()
            if (mutates) {
                block.emit.CreateStoreElementRef(block.Int(int, 99), getter.Param(0), [0], block.id)
            }
            block.Exit(value: Some(block.emit.CreateField(int, getter.Param(0), [0], block.id)))
            let fn = ir.Declare(ir.types.GetFuncTy([int], int), "read")
            let entry = fn.Group().Block()
            let object = entry.Allocate(ref, ty)
            let alloc = fn.emit.DefExpr(object)
            entry.emit.CreateStoreElementRef(fn.Param(0), object, [0], entry.id)
            let call = entry.Apply(int, getter, args: [object])
            let exit = entry.Exit(value: Some(call))
            let pkg = ir.Finish()
            let facts = ArenaEscapeAnalysis.AnalyzePackage(pkg)
            @Assert(facts.FunctionFacts(getter.id).getOrThrow().summary.IsNonCapturing(0))
            ArenaScalarReplacement.RunOnPackage(pkg, jobs: 2)
            fn.Verify()
            @Expect(fn.body.IsDeleted(alloc), !mutates)
            if (!mutates) { @Expect(fn.body.Operand(exit, 0), fn.Param(0).id) }
        }
    }

    @TestCase
    func RetainNonInlinedCallOnScalarSlot(): Unit {
        let ir = OptIR("client")
        let int = ir.types.GetInt64Ty()
        let ref = ir.types.GetRefTy(int)
        let def = ir.Nominal(CustomDefKind.TYPE_CLASS, "client", "Box")
        let ty = ir.types.GetClassTy(def, [])
        ir.SetNominalType(def, ty)
        ir.Field(def, "x", int)
        let read = ir.Declare(ir.types.GetFuncTy([ref], int), "read")
        let block = read.Group().Block()
        block.Exit(value: Some(block.Load(int, read.Param(0))))
        let fn = ir.Declare(ir.types.GetFuncTy([int], int), "use")
        let entry = fn.Group().Block()
        let object = entry.Allocate(ir.types.GetRefTy(ty), ty)
        let alloc = fn.emit.DefExpr(object)
        entry.emit.CreateStoreElementRef(fn.Param(0), object, [0], entry.id)
        let addr = entry.emit.CreateGetElementRef(ref, object, [0], entry.id)
        let call = entry.Apply(int, read, args: [addr])
        let use = fn.emit.DefExpr(call)
        entry.Exit(value: Some(call))
        let pkg = ir.Finish()
        ArenaScalarReplacement.RunOnPackage(pkg)
        fn.Verify()
        @Assert(fn.body.IsDeleted(alloc))
        @Assert(!fn.body.IsDeleted(use))
        let slot = fn.body.Operand(use, 1)
        @Expect(fn.body.ReadValue(slot).typeId, ref)
        @Expect(ArenaKind(fn.body, fn.body.ReadValue(slot).defExpr), ExprKind.ALLOCATE)
    }

    @TestCase
    func IndependentScalarSlotsAcrossDiamond(): Unit {
        for (width in [32, 33]) {
            let ir = OptIR("client")
            let int = ir.types.GetInt64Ty()
            let def = ir.Nominal(CustomDefKind.TYPE_CLASS, "client", "Wide")
            let ty = ir.types.GetClassTy(def, [])
            ir.SetNominalType(def, ty)
            for (i in 0..width) { ir.Field(def, "x" + i.toString(), int) }
            let fn = ir.Declare(ir.types.GetFuncTy([ir.types.GetBoolTy(), int], int), "wide")
            let group = fn.Group()
            let entry = group.Block()
            let left = group.Block()
            let join = group.Block()
            let object = entry.Allocate(ir.types.GetRefTy(ty), ty)
            let alloc = fn.emit.DefExpr(object)
            entry.Branch(fn.Param(0), left, join)
            for (i in 0..width) {
                left.emit.CreateStoreElementRef(fn.Param(1), object, [UInt64(i)], left.id)
            }
            left.Jump(join)
            join.Exit(value: Some(join.emit.CreateField(int, object, [UInt64(width - 1)], join.id)))
            ir.Finish()
            ArenaScalarReplacement.Run(fn.body)
            fn.Verify()
            @Expect(fn.body.IsDeleted(alloc), width == 32)
        }
    }

    @TestCase
    func OnlyConstantInBoundsArrayElementsForward(): Unit {
        for (index in [1, 2, -1]) {
            let ir = OptIR("client")
            let int = ir.types.GetInt64Ty()
            let fn = ir.Declare(ir.types.GetFuncTy([int], int), "array")
            let entry = fn.Group().Block()
            let ref = ir.types.GetRefTy(ir.types.GetRawArrayTy(int, 1))
            let array = entry.emit.CreateRawArrayAllocate(ref, int, entry.Int(int, 2), entry.id)
            let alloc = fn.emit.DefExpr(array)
            let i = if (index < 0) { fn.Param(0) } else { entry.Int(int, index) }
            entry.emit.CreateIntrinsic(ir.types.GetUnitTy(), IntrinsicKind.ARRAY_SET,
                [array, i, fn.Param(0)], [int], entry.id)
            let value = entry.emit.CreateIntrinsic(int, IntrinsicKind.ARRAY_GET, [array, i], [int], entry.id)
            let exit = entry.Exit(value: Some(value))
            ir.Finish()
            ArenaScalarReplacement.Run(fn.body)
            fn.Verify()
            @Expect(fn.body.IsDeleted(alloc), index == 1)
            if (index == 1) { @Expect(fn.body.Operand(exit, 0), fn.Param(0).id) }
        }
    }
}
