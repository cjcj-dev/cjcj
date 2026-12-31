package cjcj::incremental_compilation

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::parse.ASTHasher
import cjcj::utils.SipHash

private func makeSimpleFunc(name: String, file: File, value: Int64): FuncDecl {
    let lit = LitConstExpr(LitConstKind.INTEGER, "${value}")
    lit.curFile = file
    let block = Block()
    block.curFile = file
    block.body.add(lit)
    let paramList = FuncParamList()
    paramList.curFile = file
    let body = FuncBody()
    body.curFile = file
    body.paramLists.add(paramList)
    body.body = block
    let fn = FuncDecl()
    fn.identifier = SrcIdentifier(name)
    fn.funcBody = body
    body.funcDecl = fn
    fn.curFile = file
    fn.EnableAttr(Attribute.PUBLIC)
    return fn
}

private func makeDirectExtend(targetName: String, methodName: String, file: File, value: Int64): ExtendDecl {
    let ext = ExtendDecl()
    let refTy = RefType()
    refTy.curFile = file
    refTy.ref.identifier = SrcIdentifier(targetName)
    ext.extendedType = refTy
    ext.curFile = file
    let method = makeSimpleFunc(methodName, file, value)
    method.outerDecl = ext
    ext.members.add(method)
    return ext
}

@Test
class ImportedBodyHashTest {
    @TestCase
    func SignatureOnlyFunctionUsesTheExportedDefaultBody(): Unit {
        let file = File()
        let fn = makeSimpleFunc("withDefault", file, 0)
        let body = fn.funcBody.getOrThrow()
        body.body = None
        fn.hash.bodyHash = 1u64
        @Expect(ASTHasher.ImportedDeclBodyHash(fn), 0u64)

        let param = FuncParam()
        body.paramLists[0].params.add(param)
        param.desugarDecl = Some(makeSimpleFunc("defaultValue", file, 10))
        let fingerprint = ASTHasher.ImportedDeclBodyHash(fn)
        @Expect(fingerprint != 0u64, true)
        fn.hash.bodyHash = 2u64
        @Expect(ASTHasher.ImportedDeclBodyHash(fn), fingerprint)

        param.desugarDecl = Some(makeSimpleFunc("defaultValue", file, 12))
        @Expect(ASTHasher.ImportedDeclBodyHash(fn) != fingerprint, true)
    }
}

private func makeTopLevelVar(name: String, file: File, value: Int64): VarDecl {
    let lit = LitConstExpr(LitConstKind.INTEGER, "${value}")
    lit.curFile = file
    let v = VarDecl()
    v.identifier = SrcIdentifier(name)
    v.initializer = lit
    v.curFile = file
    v.EnableAttr(Attribute.GLOBAL)
    return v
}

private func buildMultiFilePackage(duplicateFileName!: Bool = false): Package {
    let pkg = Package("inc.parity")
    for (i in 0..6) {
        let file = File()
        file.curPackage = pkg
        file.fileName = if (duplicateFileName && i == 3) { "file_0.cj" } else { "file_${i}.cj" }
        file.filePath = "inc.parity/dir_${i}/${file.fileName}"

        if (i % 2 == 0) {
            file.decls.add(makeTopLevelVar("gv_${i}", file, i * 10 + 1))
        }
        file.decls.add(makeSimpleFunc("fn_${i}", file, i * 100 + 7))
        // Cross-file direct extends targeting the same type verify deterministic merge order.
        if (i == 1 || i == 4) {
            file.decls.add(makeDirectExtend("TargetType", "extMethod_${i}", file, i + 50))
        }
        // Duplicate mangle across files 2 and 5 verifies deterministic duplicatedMangleNames tracking.
        if (i == 2 || i == 5) {
            file.decls.add(makeSimpleFunc("dupFn", file, 999))
        }
        pkg.files.add(file)
    }
    return pkg
}

private func assertCalculatorsEqual(serial: ASTCacheCalculator, parallel: ASTCacheCalculator): Unit {
    @Assert(parallel.order.size, serial.order.size)
    for (i in 0..serial.order.size) {
        @Expect(parallel.order[i].rawMangleName, serial.order[i].rawMangleName)
        @Expect(parallel.order[i].hash.sig, serial.order[i].hash.sig)
        @Expect(parallel.order[i].hash.bodyHash, serial.order[i].hash.bodyHash)
        @Expect(parallel.order[i].hash.srcUse, serial.order[i].hash.srcUse)
        @Expect(parallel.order[i].hash.gvid, serial.order[i].hash.gvid)
    }
    @Assert(parallel.ret.size, serial.ret.size)
    for ((mangle, sCache) in serial.ret) {
        @Assert(parallel.ret.contains(mangle), true)
        let pCache = parallel.ret[mangle]
        @Expect(pCache.sigHash, sCache.sigHash)
        @Expect(pCache.bodyHash, sCache.bodyHash)
        @Expect(pCache.srcUse, sCache.srcUse)
        @Expect(pCache.instVarHash, sCache.instVarHash)
        @Expect(pCache.virtHash, sCache.virtHash)
        @Expect(pCache.gvid.file, sCache.gvid.file)
        @Expect(pCache.gvid.id, sCache.gvid.id)
        @Expect(pCache.astKind, sCache.astKind)
        @Expect(pCache.isGV, sCache.isGV)
        @Assert(pCache.members.size, sCache.members.size)
        for (m in 0..sCache.members.size) {
            @Expect(pCache.members[m].rawMangle, sCache.members[m].rawMangle)
            @Expect(pCache.members[m].bodyHash, sCache.members[m].bodyHash)
            @Expect(pCache.members[m].sigHash, sCache.members[m].sigHash)
            @Expect(pCache.members[m].gvid.id, sCache.members[m].gvid.id)
        }
    }
    @Assert(parallel.mangled2Decl.size, serial.mangled2Decl.size)
    for ((mangle, sDecl) in serial.mangled2Decl) {
        @Assert(parallel.mangled2Decl.contains(mangle), true)
        @Expect(parallel.mangled2Decl[mangle].curFile.getOrThrow().filePath,
            sDecl.curFile.getOrThrow().filePath)
    }
    @Expect(parallel.duplicatedMangleNames.size, serial.duplicatedMangleNames.size)
    @Assert(parallel.directExtends.size, serial.directExtends.size)
    for ((mangle, sExts) in serial.directExtends) {
        @Assert(parallel.directExtends.contains(mangle), true)
        let pExts = parallel.directExtends[mangle]
        @Assert(pExts.size, sExts.size)
        for (k in 0..sExts.size) {
            @Expect(pExts[k][0].curFile.getOrThrow().filePath, sExts[k][0].curFile.getOrThrow().filePath)
            @Expect(pExts[k][1], sExts[k][1])
        }
    }
    @Assert(parallel.fileMap.size, serial.fileMap.size)
    for ((path, sDecls) in serial.fileMap) {
        @Assert(parallel.fileMap.contains(path), true)
        let pDecls = parallel.fileMap[path]
        @Assert(pDecls.size, sDecls.size)
        for (k in 0..sDecls.size) {
            @Expect(pDecls[k].rawMangleName, sDecls[k].rawMangleName)
        }
    }
}

@Test
class ASTCacheCalculatorParallelTest {
    @TestCase
    func equalPathsDoNotShareFileWalks(): Unit {
        for (jobs in [1, 2]) {
            let pkg = buildMultiFilePackage()
            pkg.files[1].filePath = pkg.files[0].filePath
            let calculator = ASTCacheCalculator(pkg, (false, false), jobs: jobs)
            for (_ in 0..2) {
                calculator.Walk()
                @Expect(calculator.order.contains(pkg.files[1].decls[0]))
            }
        }
    }

    @TestCase
    func packageHashInvalidatesUnframedFunctionTypeKeys(): Unit {
        let pkg = Package("audit")
        let oldKey = ASTHasher.CombineHash(ASTHasher.HashSpecs(pkg), SipHash.GetHashValue("globalAsm-v1"))
        @Expect(PackageInputHash(pkg) != oldKey)
    }

    @TestCase
    func parallelWalkMatchesSerialDeterministically(): Unit {
        let pkgSerial = buildMultiFilePackage(duplicateFileName: false)
        let pkgParallel = buildMultiFilePackage(duplicateFileName: false)

        let serial = ASTCacheCalculator(pkgSerial, (true, false), jobs: 1)
        serial.Walk()
        let parallel = ASTCacheCalculator(pkgParallel, (true, false), jobs: 4)
        parallel.Walk()

        @Expect(serial.duplicatedMangleNames.size >= 2, true)
        @Expect(serial.directExtends.size, 1)
        assertCalculatorsEqual(serial, parallel)
    }

    @TestCase
    func duplicateFileNameFallsBackCleanlyWithExactParity(): Unit {
        let pkgSerial = buildMultiFilePackage(duplicateFileName: true)
        let pkgParallel = buildMultiFilePackage(duplicateFileName: true)

        let serial = ASTCacheCalculator(pkgSerial, (false, false), jobs: 1)
        serial.Walk()
        let parallel = ASTCacheCalculator(pkgParallel, (false, false), jobs: 4)
        parallel.Walk()

        assertCalculatorsEqual(serial, parallel)
    }

    @TestCase
    func repeatedWalkReusesUnchangedFileResults(): Unit {
        let pkg = buildMultiFilePackage()
        let calculator = ASTCacheCalculator(pkg, (true, false), jobs: 4)
        calculator.Walk()
        let firstOrder = calculator.order.size
        let firstCache = calculator.ret.size
        calculator.Walk()
        @Expect(calculator.order.size, firstOrder)
        @Expect(calculator.ret.size, firstCache)
        @Expect(calculator.fileMap.size, 6)
    }

    @TestCase
    func repeatedWalkDetectsModifiedFunctionBodyAndReparsedFile(): Unit {
        let pkg = Package("demo.rewalk")
        let file1 = File()
        file1.curPackage = pkg
        file1.fileName = "f.cj"
        file1.filePath = "demo.rewalk/f.cj"
        let fn1 = makeSimpleFunc("f", file1, 1)
        file1.decls.add(fn1)
        pkg.files.add(file1)

        let calc = ASTCacheCalculator(pkg, (false, false), jobs: 1)
        calc.Walk()
        let mangle = fn1.rawMangleName
        let firstBodyHash = calc.ret[mangle].bodyHash
        @Expect(refEq(calc.mangled2Decl[mangle], fn1), true)

        // Replace with a freshly constructed File at the same path with modified body { 2 }.
        let file2 = File()
        file2.curPackage = pkg
        file2.fileName = "f.cj"
        file2.filePath = "demo.rewalk/f.cj"
        let fn2 = makeSimpleFunc("f", file2, 2)
        file2.decls.add(fn2)
        pkg.files[0] = file2

        calc.Walk()
        @Expect(calc.ret[mangle].bodyHash != firstBodyHash, true)
        @Expect(refEq(calc.mangled2Decl[mangle], fn2), true)
    }
}

@Test
class GlobalAsmCacheTest {
    @TestCase
    func packageHashTracksAssemblyOrderAndFileBoundaries(): Unit {
        let pkg = Package("audit")
        let first = File()
        let second = File()
        first.filePath = "a.cj"
        second.filePath = "b.cj"
        pkg.files.add(first)
        pkg.files.add(second)
        let empty = PackageInputHash(pkg)
        let a = GlobalAsmDecl()
        a.templates.add(".globl audit_A")
        let b = GlobalAsmDecl()
        b.templates.add(".globl audit_B")
        first.decls.add(a)
        let single = PackageInputHash(pkg)
        @Expect(single != empty)
        first.decls[0] = b
        @Expect(PackageInputHash(pkg) != single)
        first.decls.add(a)
        let reversed = PackageInputHash(pkg)
        first.decls[0] = a
        first.decls[1] = b
        let ordered = PackageInputHash(pkg)
        @Expect(ordered != reversed)
        let calculator = ASTCacheCalculator(pkg, (false, false), jobs: 2)
        calculator.Walk()
        @Expect(calculator.duplicatedMangleNames.isEmpty())
        first.decls.remove(at: 1)
        second.decls.add(b)
        @Expect(PackageInputHash(pkg) != ordered)
        second.decls.clear()
        @Expect(PackageInputHash(pkg), single)
        first.decls.clear()
        @Expect(PackageInputHash(pkg), empty)
    }
}

@Test
class ImportHashesTest {
    @TestCase
    func CacheRoundTripPreservesBothHashesIndependentlyOfImportOrder(): Unit {
        let source = Package("consumer")
        let a = Package("a")
        let b = Package("b")
        let old = Package("legacy")
        a.cjoExportHashes = CjoExportHashes(1u64, 2u64)
        b.cjoExportHashes = CjoExportHashes(3u64, 4u64)
        let packages = ArrayList<PackageDecl>([PackageDecl(b), PackageDecl(old), PackageDecl(a)])
        let first = ImportHashes(packages, source)
        let writer = HashedASTWriter()
        try {
            let data = writer.AST2FB("consumer", importHashes: first)
            let cache = HashedASTLoader(data).TryDeserializeData(RawMangled2DeclMap()).getOrThrow()
            let reordered = ImportHashes(ArrayList<PackageDecl>([PackageDecl(a), PackageDecl(b)]), source)
            @Expect(cache.importHashes.signatureHash, reordered.signatureHash)
            @Expect(cache.importHashes.exportBodyHash, reordered.exportBodyHash)
            b.cjoExportHashes = CjoExportHashes(3u64, 5u64)
            let edited = ImportHashes(packages, source)
            @Expect(edited.signatureHash, first.signatureHash)
            @Expect(edited.exportBodyHash != first.exportBodyHash)
            a.cjoExportHashes = CjoExportHashes(6u64, 2u64)
            let changed = ImportHashes(packages, source)
            @Expect(changed.signatureHash != edited.signatureHash)
            @Expect(changed.exportBodyHash, edited.exportBodyHash)
        } finally {
            writer.close()
        }
    }
}
