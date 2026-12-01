package cjcj::ast

import std.unittest.*
import std.unittest.testmacro.*

@Test
class ASTCompactionTest {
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
