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
    func simultaneousDirectExtensionsKeepBothDeclarations(): Unit {
        let source = ExtendDecl()
        let imported = ExtendDecl()
        imported.EnableAttr(Attribute.IMPORTED)
        let name = "extend.Target"
        source.rawMangleName = name
        imported.rawMangleName = name
        let current = ASTCache()
        let imports = ASTCache()
        current[name] = MakeDeclCache(ASTKind.EXTEND_DECL, 1u64)
        imports[name] = MakeDeclCache(ASTKind.EXTEND_DECL, 2u64)
        let localMap = RawMangled2DeclMap()
        let importedMap = RawMangled2DeclMap()
        localMap[name] = source
        importedMap[name] = imported
        let result = ASTDiff(ASTDiffArgs(CompilationCache(), imports, importedMap, localMap, current,
            FileMap(), GlobalOptions()))
        @Expect(result.changedDecls.added.contains(source))
        @Expect(result.changedDecls.added.contains(imported))
    }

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

    @TestCase
    func pollutionForChangedNonTypeDeclRunsBodyPollutionWhenSrcUseOrSigAlsoChanged(): Unit {
        let callee = FuncDecl()
        callee.identifier = SrcIdentifier("callee")
        callee.rawMangleName = "p.callee"
        let calleeBody = FuncBody()
        calleeBody.body = Some(Block())
        calleeBody.retType = Some(PrimitiveType(TypeKind.TYPE_UNIT))
        callee.funcBody = Some(calleeBody)
        let caller = FuncDecl()
        caller.identifier = SrcIdentifier("caller")
        caller.rawMangleName = "p.caller"
        let callerBody = FuncBody()
        callerBody.body = Some(Block())
        caller.funcBody = Some(callerBody)

        let mangled2Decl = RawMangled2DeclMap()
        mangled2Decl[callee.rawMangleName] = callee
        mangled2Decl[caller.rawMangleName] = caller

        let chirOpt = OptEffectStrMap()
        chirOpt[callee.rawMangleName] = HashSet<String>([caller.rawMangleName])

        let analyzer = PollutionAnalyzer(ChangePollutedMap(), TypeMap(), mangled2Decl, chirOpt,
            HashMap<RawMangledName, ArrayList<(ExtendDecl, Int64)>>())
        // Both srcUse and body changed on callee -> PollutionForBodyChangedDecl MUST still run
        // so CHIR-inlined callers are polluted!
        analyzer.PollutionForChangedNonTypeDecl(CommonChange(callee, false, true, true))
        @Expect(analyzer.GetPollutionResult().contains(caller), true)
    }

    @TestCase
    func orderDiffGetAddedDeclsRecordsNestedMemberMangleName(): Unit {
        let cls = ClassDecl()
        cls.identifier = SrcIdentifier("Box")
        cls.rawMangleName = "p.Box"
        cls.body = ClassBody()

        let propDecl = PropDecl()
        propDecl.identifier = SrcIdentifier("val")
        propDecl.rawMangleName = "p.Box.val"
        let getter = FuncDecl()
        getter.identifier = SrcIdentifier("get")
        getter.rawMangleName = "p.Box.val.get"
        getter.isConst = true
        let getterBody = FuncBody()
        getterBody.body = Some(Block())
        getter.funcBody = Some(getterBody)
        propDecl.getters.add(getter)
        cls.body.getOrThrow().decls.add(propDecl)

        let modified = ModifiedDecls()
        modified.added.add(cls)
        let added = OrderDiffCompare.GetAddedDecls(modified)
        @Expect(added.contains("p.Box.val.get"), true)
        @Expect(added.contains("p.Box"), false)
    }
}
