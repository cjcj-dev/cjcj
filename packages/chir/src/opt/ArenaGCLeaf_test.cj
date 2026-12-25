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
}
