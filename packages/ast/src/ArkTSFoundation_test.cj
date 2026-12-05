package cjcj::ast

import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArkTSFoundationTest {
    @TestCase
    func clonePreservesInjectedImportMetadata(): Unit {
        let spec = ImportSpec()
        @Expect(spec.isCompilerInjectedImport, false)
        @Expect(spec.hidesFromNameLookup, false)
        @Expect(spec.implicitDependencyPackage, "")
        spec.isCompilerInjectedImport = true
        spec.hidesFromNameLookup = true
        spec.implicitDependencyPackage = "std.interop.arkts"
        let copy = (ASTCloner.Clone(spec) as ImportSpec).getOrThrow()
        @Expect(copy.isCompilerInjectedImport, true)
        @Expect(copy.hidesFromNameLookup, true)
        @Expect(copy.implicitDependencyPackage, "std.interop.arkts")
    }

    @TestCase
    func preparedWrappersKeepSourceForeignAttribute(): Unit {
        let decls: Array<Decl> = [FuncDecl(), ClassDecl(), ClassDecl(), InterfaceDecl(), VarDecl(), EnumDecl()]
        let markers = [Attribute.ARKTS_FUNCTION_WRAPPER, Attribute.ARKTS_CLASS_WRAPPER,
            Attribute.ARKTS_INTERFACE_WRAPPER, Attribute.ARKTS_INTERFACE_WRAPPER,
            Attribute.ARKTS_FUNCTION_WRAPPER, Attribute.ARKTS_CLASS_WRAPPER]
        for (i in 0..decls.size) {
            let decl = decls[i]
            @Expect(IsExternalForeign(decl), false)
            decl.EnableAttr(Attribute.FOREIGN)
            decl.EnableAttr(Attribute.ARKTS)
            @Expect(IsExternalForeign(decl), true)
            decl.EnableAttr(markers[i])
            @Expect(IsArkTSPrepared(decl), i < 4)
            @Expect(IsExternalForeign(decl), i >= 4)
            @Expect(decl.TestAttr(Attribute.FOREIGN), true)
        }
        @Expect(AttributeIndex(Attribute.AST_ATTR_END), 97)
        @Expect(AttributeIndex(Attribute.ARKTS), 98)
        let pack = AttributePack()
        pack.SetAttr(Attribute.ARKTS_FUNCTION_WRAPPER, true)
        @Expect(pack.ToString(), "[ARKTS_FUNCTION_WRAPPER]")
    }
}
