package cjcj::incremental_compilation

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::option.GlobalOptions

private func MakeDeclCache(kind: ASTKind, sigHash: UInt64): TopLevelDeclCache {
    let cache = TopLevelDeclCache()
    cache.astKind = UInt8(ASTKindIndex(kind))
    cache.sigHash = sigHash
    return cache
}

@Test
class ASTDiffTest {
    @TestCase
    func changedBuiltInAndGlobalAsmDeclsAreComparedWithoutInvalidCasts(): Unit {
        let builtin = BuiltInDecl(BuiltInType.ARRAY)
        builtin.rawMangleName = "builtin.array"
        let globalAsm = GlobalAsmDecl()
        globalAsm.rawMangleName = "global.asm"

        let previous = CompilationCache()
        previous.curPkgASTCache[builtin.rawMangleName] = MakeDeclCache(ASTKind.BUILTIN_DECL, 1u64)
        previous.curPkgASTCache[globalAsm.rawMangleName] = MakeDeclCache(ASTKind.GLOBAL_ASM_DECL, 3u64)

        let current = ASTCache()
        current[builtin.rawMangleName] = MakeDeclCache(ASTKind.BUILTIN_DECL, 2u64)
        current[globalAsm.rawMangleName] = MakeDeclCache(ASTKind.GLOBAL_ASM_DECL, 4u64)

        let declarations = RawMangled2DeclMap()
        declarations[builtin.rawMangleName] = builtin
        declarations[globalAsm.rawMangleName] = globalAsm
        let result = ASTDiff(ASTDiffArgs(previous, ASTCache(), RawMangled2DeclMap(), declarations, current,
            FileMap(), GlobalOptions()))

        @Expect(result.changedDecls.commons.contains(builtin), true)
        @Expect(result.changedDecls.commons.contains(globalAsm), true)
    }
}
