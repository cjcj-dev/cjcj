package cjcj::sema.FFI

import cjcj::ast.*
import cjcj::sema.TypeManager
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ZeroSizedVArrayTest {
    @TestCase
    func zeroSizedVArrayDetectedByIsZeroSizedTy(): Unit {
        let tm = TypeManager()
        let emptyStruct = StructDecl()
        emptyStruct.identifier = SrcIdentifier("Empty")
        emptyStruct.EnableAttr(Attribute.C)
        emptyStruct.body = StructBody()
        let emptyTy = tm.GetStructTy(emptyStruct)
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
        let wrapTy = tm.GetStructTy(wrap)
        wrap.SetTy(wrapTy)
        @Expect(IsZeroSizedTy(wrapTy), true)
    }
}
