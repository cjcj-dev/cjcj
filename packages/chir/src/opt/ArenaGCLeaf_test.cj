package cjcj::chir.opt

import cjcj::chir.*
import cjcj::utils.OverflowStrategy
import std.unittest.*
import std.unittest.testmacro.*

private let leafAttrs = [Attribute.RUNTIME_FN, Attribute.NO_HEAP_ALLOC, Attribute.NO_STACK_GROW]

private class LeafFixture {
    let b = OptIR("gc_leaf")
    let int64: ChirTypeId
    let unit: ChirTypeId

    init() {
        int64 = b.types.GetInt64Ty()
        unit = b.types.GetUnitTy()
    }

    func Declare(name: String, attrs!: Array<Attribute> = leafAttrs): OptFn {
        let fn = b.Declare(b.types.GetFuncTy([int64], unit), name)
        for (attr in attrs) { fn.EnableAttr(attr) }
        return fn
    }

    func Add(name: String, strategy: OverflowStrategy, attrs!: Array<Attribute> = leafAttrs): OptFn {
        let fn = Declare(name, attrs: attrs)
        let entry = fn.Group().Block()
        entry.Binary(ExprKind.ADD, int64, fn.Param(0), fn.Param(0), overflowStrategy: strategy)
        entry.Exit()
        return fn
    }

    func Caller(name: String, callee: OptFn): OptFn {
        let fn = Declare(name)
        let entry = fn.Group().Block()
        entry.Apply(unit, callee, args: [fn.Param(0)])
        entry.Exit()
        return fn
    }

    func Leaves(functions: Array<OptFn>): Array<Bool> {
        let pkg = b.Finish()
        pkg.FreezeCodeGenBodies()
        return functions.map({ fn => pkg.IsProvenGCLeaf(fn.id) })
    }
}

@Test
class ArenaGCLeafTest {
    @TestCase
    func wrappingArithmeticIsALeafAndThrowingArithmeticIsNot(): Unit {
        let f = LeafFixture()
        let wrapping = f.Add("wrapping", OverflowStrategy.WRAPPING)
        let throwing = f.Add("throwing", OverflowStrategy.THROWING)
        @Expect(f.Leaves([wrapping, throwing]), [true, false])
    }

    @TestCase
    func everyAnnotationIsRequired(): Unit {
        let f = LeafFixture()
        let missing = Array<OptFn>(3, { i =>
            f.Add("missing${i}", OverflowStrategy.WRAPPING,
                attrs: [leafAttrs[(i + 1) % 3], leafAttrs[(i + 2) % 3]])
        })
        let complete = f.Add("complete", OverflowStrategy.WRAPPING)
        @Expect(f.Leaves(missing), [false, false, false])
        @Expect(complete.pkg.IsProvenGCLeaf(complete.id))
    }

    @TestCase
    func aCallerIsALeafOnlyWhenItsCalleeIs(): Unit {
        let f = LeafFixture()
        let leaf = f.Add("leaf", OverflowStrategy.WRAPPING)
        let ordinary = f.Add("ordinary", OverflowStrategy.WRAPPING, attrs: [])
        let imported = f.Declare("imported", attrs: leafAttrs.concat([Attribute.IMPORTED]))
        let foreignFn = f.Declare("foreignFn", attrs: [Attribute.FOREIGN])
        let fast = f.Declare("fast", attrs: [Attribute.FOREIGN, Attribute.FAST_NATIVE])
        let callers = [leaf, ordinary, imported, foreignFn, fast].map({ callee =>
            f.Caller("call" + callee.id.toString(), callee)
        })
        @Expect(f.Leaves(callers), [true, false, false, false, true])
    }

    @TestCase
    func recursionAndLoopsAreNotLeaves(): Unit {
        let f = LeafFixture()
        let recursive = f.Declare("recursive")
        let entry = recursive.Group().Block()
        entry.Apply(f.unit, recursive, args: [recursive.Param(0)])
        entry.Exit()
        let loop = f.Declare("loop")
        let group = loop.Group()
        let first = group.Block()
        let body = group.Block()
        let done = group.Block()
        first.Jump(body)
        body.Branch(body.BoolConst(true), body, done)
        done.Exit()
        @Expect(f.Leaves([recursive, loop]), [false, false])
    }

    @TestCase
    func aManagedAllocationIsNotALeaf(): Unit {
        let f = LeafFixture()
        let types = f.b.types
        let object = f.b.Nominal(CustomDefKind.TYPE_CLASS, "gc_leaf", "Object")
        let classTy = types.GetClassTy(object, [])
        f.b.SetNominalType(object, classTy)
        let heap = f.Declare("heap")
        let heapEntry = heap.Group().Block()
        heapEntry.Allocate(types.GetRefTy(classTy), classTy)
        heapEntry.Exit()
        let stack = f.Declare("stack")
        let stackEntry = stack.Group().Block()
        let slot = stackEntry.Allocate(types.GetRefTy(f.int64), f.int64)
        stackEntry.Store(stack.Param(0), slot)
        stackEntry.Exit()
        @Expect(f.Leaves([heap, stack]), [false, true])
    }

    @TestCase
    func genericOwnerAndGenericAttributeAreNotLeaves(): Unit {
        let f = LeafFixture()
        let types = f.b.types
        let tParam = types.InternGenericType("Box_T", "T")
        let genericBox = f.b.Nominal(CustomDefKind.TYPE_STRUCT, "gc_leaf", "Box", isClass: false)
        var boxRow = types.ReadDefinition(genericBox)
        boxRow.genericParams = types.StoreDeclarationIds([tParam])
        boxRow.typeId = types.GetStructTy(genericBox, [tParam])
        types.SetDefinition(genericBox, boxRow)

        let concretePlain = f.b.Nominal(CustomDefKind.TYPE_STRUCT, "gc_leaf", "Plain", isClass: false)
        f.b.SetNominalType(concretePlain, types.GetStructTy(concretePlain, []))

        let onGenericOwner = f.Add("onGenericOwner", OverflowStrategy.WRAPPING)
        onGenericOwner.SetOwner(genericBox)
        let genericAttrOnly = f.Add("genericAttrOnly", OverflowStrategy.WRAPPING,
            attrs: leafAttrs.concat([Attribute.GENERIC]))
        let onConcreteOwner = f.Add("onConcreteOwner", OverflowStrategy.WRAPPING)
        onConcreteOwner.SetOwner(concretePlain)

        @Expect(f.Leaves([onGenericOwner, genericAttrOnly, onConcreteOwner]), [false, false, true])
    }

    @TestCase
    func genericCPointerIsNotALeafWhileConcreteCPointerIs(): Unit {
        let f = LeafFixture()
        let types = f.b.types
        let tParam = types.InternGenericType("Wrap_T", "T")
        let wrapDef = f.b.Nominal(CustomDefKind.TYPE_STRUCT, "gc_leaf", "Wrap", isClass: false)
        var wrapRow = types.ReadDefinition(wrapDef)
        wrapRow.genericParams = types.StoreDeclarationIds([tParam])
        wrapRow.typeId = types.GetStructTy(wrapDef, [tParam])
        types.SetDefinition(wrapDef, wrapRow)

        let genericPtr = types.GetCPointerTy(types.GetStructTy(wrapDef, [tParam]))
        let directGenericPtr = types.GetCPointerTy(tParam)
        let concreteIntPtr = types.GetCPointerTy(f.int64)
        let concreteWrapPtr = types.GetCPointerTy(types.GetStructTy(wrapDef, [f.int64]))

        let makeAdvance = { name: String, ptrTy: ChirTypeId =>
            let fn = f.b.Declare(types.GetFuncTy([ptrTy], ptrTy), name)
            for (attr in leafAttrs) { fn.EnableAttr(attr) }
            let entry = fn.Group().Block()
            let one = entry.Int(f.int64, 1)
            let next = entry.emit.CreateIntrinsic(ptrTy, IntrinsicKind.CPOINTER_ADD,
                [fn.Param(0), one], [], entry.id)
            entry.Exit(value: Some(next))
            fn
        }

        let advWrapGeneric = makeAdvance("advWrapGeneric", genericPtr)
        let advDirectGeneric = makeAdvance("advDirectGeneric", directGenericPtr)
        let bodyOnlyGenericPtr = f.Declare("bodyOnlyGenericPtr")
        let bodyEntry = bodyOnlyGenericPtr.Group().Block()
        let zeroGenericPtr = bodyEntry.emit.CreateIntrinsic(genericPtr, IntrinsicKind.CPOINTER_INIT0,
            [], [], bodyEntry.id)
        bodyEntry.emit.CreateIntrinsic(genericPtr, IntrinsicKind.CPOINTER_ADD,
            [zeroGenericPtr, bodyEntry.Int(f.int64, 1)], [], bodyEntry.id)
        bodyEntry.Exit()
        let advConcreteInt = makeAdvance("advConcreteInt", concreteIntPtr)
        let advConcreteWrap = makeAdvance("advConcreteWrap", concreteWrapPtr)

        @Expect(f.Leaves([advWrapGeneric, advDirectGeneric, bodyOnlyGenericPtr, advConcreteInt, advConcreteWrap]),
            [false, false, false, true, true])
    }
}
