package cjcj::ast

import std.sync.Barrier
import std.unittest.*
import std.unittest.testmacro.*

private func raceFirstRead<T>(read: () -> T): Array<T> {
    let start = Barrier(8)
    let workers = Array<Future<T>>(8, { _ =>
        spawn {
            start.wait()
            read()
        }
    })
    return Array<T>(workers.size, { i => workers[i].get() })
}

@Test
class ASTCompactionTest {
    @TestCase
    func concurrentFirstNumericReadPublishesOneInstance(): Unit {
        for (_ in 0..64) {
            let expr = RefExpr()
            @Assert(expr.GetConstNumValue().isNone(), true)
            let values = raceFirstRead({ => expr.constNumValue })
            for (value in values) {
                @Assert(refEq(values[0], value), true)
            }
            values[0].asInt.SetUint64(42)
            @Expect(values[7].asInt.Uint64(), 42u64)
            @Expect(refEq(expr.GetConstNumValue().getOrThrow(), values[0]), true)

            let replacement = ConstNumValue()
            expr.constNumValue = replacement
            @Expect(refEq(expr.GetConstNumValue().getOrThrow(), replacement), true)
            @Expect(refEq(expr.constNumValue, replacement), true)
        }
    }

    @TestCase
    func concurrentFirstHashReadPublishesOneInstance(): Unit {
        for (_ in 0..64) {
            let decl = VarDecl()
            @Assert(decl.GetHashOrNone().isNone(), true)
            let values = raceFirstRead({ => decl.hash })
            for (value in values) {
                @Assert(refEq(values[0], value), true)
            }
            values[0].sig = 77
            @Expect(values[7].sig, 77u64)
            @Expect(refEq(decl.GetHashOrNone().getOrThrow(), values[0]), true)

            let replacement = DeclHash()
            decl.hash = replacement
            @Expect(refEq(decl.GetHashOrNone().getOrThrow(), replacement), true)
            @Expect(refEq(decl.hash, replacement), true)
        }
    }

    @TestCase
    func lazyNumericStorageClonesOnlyPresentValues(): Unit {
        let source = RefExpr()
        let clone = (ASTCloner.Clone(source) as RefExpr).getOrThrow()
        @Expect(source.GetConstNumValue().isNone(), true)
        @Expect(clone.GetConstNumValue().isNone(), true)
        source.constNumValue.asInt.SetUint64(42)
        clone.CopyConstNumValueFrom(source)
        source.constNumValue.asInt.SetUint64(9)
        @Expect(clone.constNumValue.asInt.Uint64(), 42u64)
    }

    @TestCase
    func emptyASTListsUseZeroCapacityBackingArrays(): Unit {
        let decl = VarDecl()
        @Expect(decl.modifiers.capacity, 0)
        @Expect(decl.annotations.capacity, 0)
        @Expect(decl.dependencies.capacity, 0)
        @Expect(decl.GetHashOrNone().isNone(), true)
        decl.hash.sig = 77
        @Expect(decl.GetHashOrNone().getOrThrow().sig, 77u64)

        let expr = TryExpr()
        @Expect(expr.resourceSpec.capacity, 0)
        @Expect(expr.resourceSpecCommaPos.capacity, 0)
        @Expect(expr.catchPosVector.capacity, 0)
        @Expect(expr.catchLParenPosVector.capacity, 0)
        @Expect(expr.catchRParenPosVector.capacity, 0)
        @Expect(expr.catchBlocks.capacity, 0)
        @Expect(expr.catchPatterns.capacity, 0)
        @Expect(expr.handlers.capacity, 0)

        let symbol = Symbol()
        let reference = Reference()
        let ty = Ty(TypeKind.TYPE_UNIT)
        @Expect(symbol.children.capacity, 0)
        @Expect(reference.targets.capacity, 0)
        @Expect(ty.typeArgs.capacity, 0)
    }
}
