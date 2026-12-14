package cjcj::chir.translate

import cjcj::basic.DiagnosticEngine
import cjcj::chir.*
import cjcj::incremental_compilation.IncreKind
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.{
    Attribute as AstAttr, CreateRefExpr, File as AstFile, Package as AstPackage, SrcIdentifier,
    TokenKind, VarDecl as AstVarDecl
}

@Test
class ArenaA2CInitFileIndexTest {
    private func MakeFile(name: String): AstFile {
        let file = AstFile()
        file.fileName = name
        return file
    }

    private func LinearFind(values: ArrayList<ArenaInitFileVars>, file: AstFile): Option<ArenaInitFileVars> {
        for (value in values) {
            if (ArenaInitSameFile(value.file, file)) {
                return value
            }
        }
        return None
    }

    @TestCase
    func indexMatchesLinearScanIncludingDuplicateKeys(): Unit {
        let fileB = MakeFile("b.cj")
        let fileA1 = MakeFile("a.cj")
        let fileC = MakeFile("c.cj")
        let fileA2 = MakeFile("a.cj")
        let fileD = MakeFile("d.cj")
        let values = ArrayList<ArenaInitFileVars>()
        // Same AstFile instance repeated (`fileA1`) resolves to first entry,
        // while a distinct AstFile with identical fileName (`fileA2`) stays separate.
        for (file in [fileB, fileA1, fileC, fileA1, fileA2, fileD]) {
            values.add(ArenaInitFileVars(file))
        }
        let index = ArenaInitFileVarsIndex(values)
        let missing = MakeFile("a.cj")
        for (probe in [fileA1, fileA2, fileB, fileC, fileD, missing]) {
            let expected = LinearFind(values, probe)
            let actual = index.Find(probe)
            @Expect(expected.isSome(), actual.isSome())
            if (let Some(e) <- expected) {
                @Expect(refEq(e, actual.getOrThrow()), true)
            }
        }
        @Expect(refEq(index.Find(fileA1).getOrThrow(), values[1]), true)
        @Expect(refEq(index.Find(fileA2).getOrThrow(), values[4]), true)
        @Expect(index.Find(missing).isNone(), true)
    }

    @TestCase
    func incrementalAddMatchesBulkBuild(): Unit {
        let fileX1 = MakeFile("x.cj")
        let fileY = MakeFile("y.cj")
        let fileX2 = MakeFile("x.cj")
        let values = ArrayList<ArenaInitFileVars>()
        let incremental = ArenaInitFileVarsIndex()
        for (file in [fileX1, fileY, fileX1, fileX2]) {
            let entry = ArenaInitFileVars(file)
            values.add(entry)
            incremental.Add(entry)
        }
        let bulk = ArenaInitFileVarsIndex(values)
        let fileZ = MakeFile("z.cj")
        for (probe in [fileX1, fileX2, fileY, fileZ]) {
            let a = incremental.Find(probe)
            let b = bulk.Find(probe)
            @Expect(a.isSome(), b.isSome())
            if (let Some(av) <- a) {
                @Expect(refEq(av, b.getOrThrow()), true)
            }
        }
        @Expect(refEq(incremental.Find(fileX1).getOrThrow(), values[0]), true)
        @Expect(refEq(incremental.Find(fileX2).getOrThrow(), values[3]), true)
        @Expect(incremental.Find(fileZ).isNone(), true)
    }

    @TestCase
    func distinctFilesWithSameNameKeepLocalConstInitializer(): Unit {
        let f = ArenaASTFixture()
        // Two distinct AstFiles from different packages sharing fileName ("atomic.cj")
        // and default begin/end positions (matching imported .cjo files at -O2).
        // Put fileA before fileB, with gB (in fileB) depending on gA (in fileA):
        // GetOrderElement pops freeNodes LIFO, so without the cross-file edge fileB
        // would precede fileA; recording fileB -> fileA forces fileA strictly before fileB.
        // ArenaInitFileVarsIndex must also keep fileA and fileB separate (no duplicate vars / spurious cycle).
        let pkgA = AstPackage("dep_a")
        let fileA = MakeFile("atomic.cj")
        fileA.curPackage = pkgA
        f.ast.files.add(fileA)

        let pkgB = AstPackage("dep_b")
        let fileB = MakeFile("atomic.cj")
        fileB.curPackage = pkgB
        f.ast.files.add(fileB)

        let gA = AstVarDecl()
        gA.identifier = SrcIdentifier("g_a")
        gA.mangledName = "_CN5dep_a3g_aE"
        gA.rawMangleName = gA.mangledName
        gA.fullPackageName = pkgA.fullPackageName
        gA.curFile = fileA
        gA.toBeCompiled = true
        gA.EnableAttr(AstAttr.GLOBAL)
        gA.SetTy(f.intTy)
        gA.initializer = f.Binary(TokenKind.ADD, f.Integer(2), f.Integer(3))
        fileA.decls.add(gA)

        let gB = AstVarDecl()
        gB.identifier = SrcIdentifier("g_b")
        gB.mangledName = "_CN5dep_b3g_bE"
        gB.rawMangleName = gB.mangledName
        gB.fullPackageName = pkgB.fullPackageName
        gB.curFile = fileB
        gB.toBeCompiled = true
        gB.EnableAttr(AstAttr.GLOBAL)
        gB.SetTy(f.intTy)
        gB.initializer = f.Binary(TokenKind.ADD, CreateRefExpr(gA), f.Integer(1))
        fileB.decls.add(gB)

        let localConst = AstVarDecl()
        localConst.identifier = SrcIdentifier("CP_UTF8")
        localConst.mangledName = "_CN13arena_payload15setUtf8OutputCPHvE7CP_UTF8K_E"
        localConst.rawMangleName = localConst.mangledName
        localConst.fullPackageName = f.ast.fullPackageName
        localConst.curFile = f.file
        localConst.isConst = true
        localConst.SetTy(f.intTy)
        localConst.initializer = f.Integer(65001)
        f.Add("setUtf8OutputCP", [localConst, CreateRefExpr(localConst)], f.intTy)

        let (arena, _, _) = f.Arena()
        let types = arena.typeArena
        var found = false
        for (gid in arena.globals) {
            let row = types.ReadGlobal(gid)
            if (types.ReadString(row.name) == "@_CN13arena_payload15setUtf8OutputCPHvE7CP_UTF8K_E") {
                found = true
                @Assert(row.initializerKind, 1u8)
                @Expect(types.ReadConstant(row.initializer).bits, 65001u64)
            }
        }
        @Assert(found, true)

        // Verify packageInit calls fileA's init strictly before fileB's init (against LIFO freeNodes order).
        let pkgInitBody = arena.GetBody(arena.initFunc).getOrThrow()
        var posA: Int64 = -1
        var posB: Int64 = -1
        var order: Int64 = 0
        for (ei in 0u32..pkgInitBody.ExprCount()) {
            if (pkgInitBody.IsDeleted(ei)) { continue }
            let expr = pkgInitBody.ReadExpr(ei)
            if (ArenaExprKind(expr.kind) != ExprKind.APPLY || pkgInitBody.OperandCount(ei) == 0) { continue }
            let calleeVal = pkgInitBody.Operand(ei, 0)
            if (ArenaValueTag(calleeVal) != ARENA_FUNCTION) { continue }
            let fnId = pkgInitBody.ReadValue(calleeVal).meta
            let fnName = types.ReadString(types.ReadFunction(fnId).name)
            if (fnName.contains("5dep_a")) { posA = order }
            if (fnName.contains("5dep_b")) { posB = order }
            order++
        }
        @Assert(posA >= 0, true)
        @Assert(posB >= 0, true)
        @Assert(posA < posB, true)
    }

    @TestCase
    func incrementalSameNameCrossFileDepHasNoFalseUseBeforeInit(): Unit {
        let f = ArenaASTFixture()
        let pkgA = AstPackage("dep_a")
        let fileA = MakeFile("atomic.cj")
        fileA.curPackage = pkgA
        f.ast.files.add(fileA)

        let pkgB = AstPackage("dep_b")
        let fileB = MakeFile("atomic.cj")
        fileB.curPackage = pkgB
        f.ast.files.add(fileB)

        let gB = AstVarDecl()
        gB.identifier = SrcIdentifier("g_b")
        gB.mangledName = "_CN5dep_b3g_bE"
        gB.rawMangleName = gB.mangledName
        gB.fullPackageName = pkgB.fullPackageName
        gB.curFile = fileB
        gB.toBeCompiled = true
        gB.EnableAttr(AstAttr.GLOBAL)
        gB.SetTy(f.intTy)
        gB.initializer = f.Binary(TokenKind.ADD, f.Integer(2), f.Integer(3))
        fileB.decls.add(gB)

        let gA = AstVarDecl()
        gA.identifier = SrcIdentifier("g_a")
        gA.mangledName = "_CN5dep_a3g_aE"
        gA.rawMangleName = gA.mangledName
        gA.fullPackageName = pkgA.fullPackageName
        gA.curFile = fileA
        gA.toBeCompiled = true
        gA.EnableAttr(AstAttr.GLOBAL)
        gA.SetTy(f.intTy)
        gA.initializer = f.Binary(TokenKind.ADD, CreateRefExpr(gB), f.Integer(1))
        fileA.decls.add(gA)

        // Under IncreKind.INCR, CheckUseBeforeInit checks var2varDepsInFile.
        // If AnalysisFileDependencyImpl compared rootFile == depFile via File.==,
        // gA -> gB would be misclassified as a same-file edge and emit a false
        // chir_used_before_initialization diagnostic because gB is not in fileA.vars.
        let diag = DiagnosticEngine()
        let lower = ArenaAST2CHIR(f.sources, diag: Some(diag), kind: IncreKind.INCR, chirWFC: true)
        let _ = lower.BuildArenaPackage(f.ast)
        @Assert(diag.GetErrorCount(), 0u64)
    }
}
