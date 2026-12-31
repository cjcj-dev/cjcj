package cjcj::sema.FFI

import cjcj::ast.*
import cjcj::sema.TypeManager
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ZeroSizedVArrayTest {
    @TestCase
    func emptySiblingsAreIndependentButBackEdgesAreRecursive(): Unit {
        let tm = TypeManager()
        let empty = StructDecl()
        empty.body = StructBody()
        let emptyTy = tm.GetStructTy(empty, [])
        empty.SetTy(emptyTy)
        let parent = StructDecl()
        let body = StructBody()
        parent.body = body
        let parentTy = tm.GetStructTy(parent, [])
        parent.SetTy(parentTy)
        let first = VarDecl()
        let second = VarDecl()
        first.SetTy(emptyTy)
        second.SetTy(emptyTy)
        body.decls.add(first)
        body.decls.add(second)
        @Expect(IsZeroSizedTy(parentTy))
        second.SetTy(StructTy(emptyTy.name, empty, []))
        @Expect(IsZeroSizedTy(parentTy))
        second.SetTy(parentTy)
        @Expect(!IsZeroSizedTy(parentTy))
    }

    @TestCase
    func zeroSizedVArrayDetectedByIsZeroSizedTy(): Unit {
        let tm = TypeManager()
        let emptyStruct = StructDecl()
        emptyStruct.identifier = SrcIdentifier("Empty")
        emptyStruct.EnableAttr(Attribute.C)
        emptyStruct.body = StructBody()
        let emptyTy = tm.GetStructTy(emptyStruct, [])
        emptyStruct.SetTy(emptyTy)

        let int32Ty = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT32)
        let vaEmpty = tm.GetVArrayTy(emptyTy, 4)
        let vaZeroLen = tm.GetVArrayTy(int32Ty, 0)
        let vaNonZero = tm.GetVArrayTy(int32Ty, 4)

        @Expect(IsZeroSizedTy(vaEmpty), true)
        @Expect(IsZeroSizedTy(vaZeroLen), true)
        @Expect(IsZeroSizedTy(vaNonZero), false)

        let wrap = StructDecl()
        wrap.identifier = SrcIdentifier("Wrap")
        wrap.EnableAttr(Attribute.C)
        let body = StructBody()
        let field = VarDecl()
        field.identifier = SrcIdentifier("a")
        field.SetTy(vaEmpty)
        body.decls.add(field)
        wrap.body = body
        let wrapTy = tm.GetStructTy(wrap, [])
        wrap.SetTy(wrapTy)
        @Expect(IsZeroSizedTy(wrapTy), true)
    }
}
