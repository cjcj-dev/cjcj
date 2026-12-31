package cjcj::sema

import cjcj::ast.*
import cjcj::basic.DiagnosticEngine
import cjcj::option.ArchType
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArrayElementLayoutTest {
    private func errors(arch: ArchType, ty: Ty, count: Int64): UInt64 {
        let ci = CompilerInstance()
        ci.globalOptions.target.arch = arch
        let diag = DiagnosticEngine()
        let tm = TypeManager()
        let checker = TypeCheckerImpl(ci: Some(ci), typeManager: tm, diag: Some(diag))
        let pkg = Package("layout")
        let file = File()
        file.curPackage = Some(pkg)
        pkg.files.add(file)
        let decl = VarDecl()
        decl.SetTy(tm.GetArrayTy(tm.GetVArrayTy(ty, count), 1u64))
        file.decls.add(decl)
        checker.CheckArrayElementSizeLimit(pkg)
        return diag.GetErrorCount()
    }

    @TestCase
    func nativeAndReferenceWidthsFollowTheTarget(): Unit {
        let tm = TypeManager()
        let word = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT32)
        let types: Array<Ty> = [TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT_NATIVE),
            TypeManager.GetPrimitiveTy(TypeKind.TYPE_UINT_NATIVE), tm.GetPointerTy(word),
            TypeManager.GetCStringTy(), tm.GetArrayTy(word, 1u64)]
        for (ty in types) {
            for (arch in [ArchType.WASM32, ArchType.ARM32]) {
                @Expect(errors(arch, ty, 536870911), 0u64)
                @Expect(errors(arch, ty, 536870912), 1u64)
            }
            @Expect(errors(ArchType.X86_64, ty, 268435455), 0u64)
            @Expect(errors(ArchType.X86_64, ty, 268435456), 1u64)
        }
    }

    @TestCase
    func fixedWidthAndNestedElementsKeepTheirOwnBounds(): Unit {
        let tm = TypeManager()
        let pair = tm.GetTupleTy([TypeManager.GetPrimitiveTy(TypeKind.TYPE_UINT_NATIVE),
            TypeManager.GetCStringTy()])
        @Expect(errors(ArchType.WASM32, pair, 268435455), 0u64)
        @Expect(errors(ArchType.WASM32, pair, 268435456), 1u64)
        for (kind in [TypeKind.TYPE_INT64, TypeKind.TYPE_UINT64, TypeKind.TYPE_FLOAT64]) {
            @Expect(errors(ArchType.WASM32, TypeManager.GetPrimitiveTy(kind), 268435456), 1u64)
        }
    }
}
