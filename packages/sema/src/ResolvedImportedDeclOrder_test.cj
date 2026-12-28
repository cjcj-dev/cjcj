package cjcj::sema

import cjcj::ast.*
import std.collection.{ArrayList, HashMap}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ResolvedImportedDeclOrderTest {
    @TestCase
    func batchSeedingMatchesInsertionOrderOracle(): Unit {
        let tm = TypeManager()
        let file = File()
        file.fileHash = 17u64
        let decls = Array<Decl>(120, { i =>
            let decl = FuncDecl()
            decl.begin = Position(UInt64(i % 3 + 1), 1 + i % 5, 1 + i % 7)
            decl
        })
        let expected = ArrayList<Decl>()
        // Deliberately interleave positions and repeat identities within and across batches.
        for (batch in 0..4) {
            let input = ArrayList<Decl>()
            for (i in 0..40) {
                let decl = decls[(batch * 17 + i * 11) % decls.size]
                input.add(decl)
                input.add(decl)
                if (expected.contains(decl)) { continue }
                var index = 0
                while (index < expected.size) {
                    let other = expected[index]
                    if (decl.begin.fileID < other.begin.fileID ||
                        (decl.begin.fileID == other.begin.fileID && decl.begin < other.begin) ||
                        (decl.begin.fileID == other.begin.fileID && decl.begin == other.begin &&
                            decl.objectId < other.objectId)) {
                        break
                    }
                    index++
                }
                expected.add(decl, at: index)
            }
            tm.AddResolvedImportedDecls(file.fileHash, "alias", input)
            let actual = tm.getResolvedImportedDeclsByName(file, "alias")
            @Assert(actual.size, expected.size)
            for (i in 0..actual.size) { @Expect(refEq(actual[i], expected[i])) }
        }
        @Expect(tm.getResolvedImportedDeclsByName(file, "other").isEmpty())
    }

    @TestCase
    func sharedGlobalImportsCopyOnWriteWithoutAliasing(): Unit {
        let instance = CompilerInstance()
        let fileA = File()
        fileA.fileHash = 101u64
        let fileB = File()
        fileB.fileHash = 202u64

        let sharedDecl = FuncDecl()
        sharedDecl.identifier = SrcIdentifier("shared")
        sharedDecl.begin = Position(1, 1, 1)
        let localBDecl = FuncDecl()
        localBDecl.identifier = SrcIdentifier("shared")
        localBDecl.begin = Position(2, 1, 1)

        let sharedGlobals = HashMap<String, ArrayList<Decl>>()
        sharedGlobals["shared"] = ArrayList<Decl>([sharedDecl])
        instance.RegisterSharedImportedTypeAliases(sharedGlobals)
        instance.SeedSharedImportedDeclMap(fileA.fileHash, sharedGlobals)
        instance.SeedSharedImportedDeclMap(fileB.fileHash, sharedGlobals)

        let mapA = instance.resolvedImportedDeclsMap.get(fileA.fileHash).getOrThrow()
        let mapB = instance.resolvedImportedDeclsMap.get(fileB.fileHash).getOrThrow()
        let sharedListA = mapA.get("shared").getOrThrow()
        let sharedListB = mapB.get("shared").getOrThrow()
        // Before any per-file merge, both files share the immutable decl list instance.
        @Expect(refEq(sharedListA, sharedListB), true)

        // Adding a file-local overload to fileB copy-on-writes fileB's entry without mutating fileA.
        instance.AddResolvedImportedDecls(fileB.fileHash, "shared", ArrayList<Decl>([localBDecl]))
        @Expect(mapA.get("shared").getOrThrow().size, 1)
        @Expect(mapB.get("shared").getOrThrow().size, 2)
        @Expect(instance.typeManager.getResolvedImportedDeclsByName(fileA, "shared").size, 1)
        @Expect(instance.typeManager.getResolvedImportedDeclsByName(fileB, "shared").size, 2)

        // Sharing maps with an ASTContext and then mutating CompilerInstance must detach without polluting ctx.
        let ctx = ASTContext(Package("demo"))
        instance.MarkResolvedImportsShared()
        for ((hash, fileMap) in instance.resolvedImportedDeclsMap) {
            ctx.resolvedImportedDeclsMap[hash] = fileMap
        }
        @Expect(refEq(ctx.resolvedImportedDeclsMap.get(fileA.fileHash).getOrThrow(),
            instance.resolvedImportedDeclsMap.get(fileA.fileHash).getOrThrow()), true)

        let postSeedDecl = FuncDecl()
        postSeedDecl.identifier = SrcIdentifier("late")
        postSeedDecl.begin = Position(3, 1, 1)
        instance.AddResolvedImportedDecls(fileA.fileHash, "late", ArrayList<Decl>([postSeedDecl]))
        @Expect(instance.resolvedImportedDeclsMap.get(fileA.fileHash).getOrThrow().contains("late"), true)
        @Expect(ctx.resolvedImportedDeclsMap.get(fileA.fileHash).getOrThrow().contains("late"), false)
    }

    @TestCase
    func typeManagerDetachesBoundFileAndSharedLists(): Unit {
        let instance = CompilerInstance()
        let fileA = File()
        fileA.fileHash = 101u64
        let fileB = File()
        fileB.fileHash = 202u64
        let globals = HashMap<String, ArrayList<Decl>>()
        globals["shared"] = ArrayList<Decl>([FuncDecl()])
        globals["other"] = ArrayList<Decl>([FuncDecl()])
        instance.SeedSharedImportedDeclMap(fileA.fileHash, globals)
        instance.SeedSharedImportedDeclMap(fileB.fileHash, globals)
        let sharedListA = instance.resolvedImportedDeclsMap[fileA.fileHash]["shared"]
        let ctx = ASTContext(Package("demo"))
        instance.MarkResolvedImportsShared()
        let mapB = instance.resolvedImportedDeclsMap[fileB.fileHash]
        ctx.resolvedImportedDeclsMap[fileB.fileHash] = mapB
        @Assert(refEq(sharedListA, mapB["shared"]))

        let local = FuncDecl()
        instance.typeManager.AddResolvedImportedDecls(fileB.fileHash, "shared", ArrayList<Decl>([local]))
        @Expect(sharedListA.size, 1)
        @Expect(refEq(mapB["shared"], sharedListA))
        @Expect(instance.typeManager.getResolvedImportedDeclsByName(fileA, "shared").size, 1)
        @Expect(instance.typeManager.getResolvedImportedDeclsByName(fileB, "shared").size, 2)

        // Other lists still alias the original map after the first write.
        instance.typeManager.AddResolvedImportedDecls(fileB.fileHash, "other", ArrayList<Decl>([local]))
        instance.typeManager.AddResolvedImportedDecls(fileB.fileHash, "late", ArrayList<Decl>([local]))
        @Expect(globals["other"].size, 1)
        @Expect(ctx.resolvedImportedDeclsMap[fileB.fileHash].contains("late"), false)
        @Expect(instance.typeManager.getResolvedImportedDeclsByName(fileB, "late").size, 1)

        instance.AddResolvedImportedDecls(fileB.fileHash, "later", ArrayList<Decl>([FuncDecl()]))
        @Expect(instance.typeManager.getResolvedImportedDeclsByName(fileB, "late").size, 1)
        @Expect(instance.typeManager.getResolvedImportedDeclsByName(fileB, "shared").size, 2)
        @Expect(instance.typeManager.getResolvedImportedDeclsByName(fileB, "later").size, 1)
    }

    @TestCase
    func seedResolvedPackageMemberMapAdoptsAndDetachesOnMutation(): Unit {
        let instance = CompilerInstance()
        let d1 = FuncDecl()
        d1.identifier = SrcIdentifier("alpha")
        d1.begin = Position(1, 1, 1)
        let d2 = FuncDecl()
        d2.identifier = SrcIdentifier("beta")
        d2.begin = Position(1, 2, 1)

        let members = HashMap<String, ArrayList<Decl>>()
        members["alpha"] = ArrayList<Decl>([d1])
        instance.SeedResolvedPackageMemberMap("dep.pkg", members)
        // First seed adopts the map directly with zero copy.
        @Expect(refEq(instance.resolvedPackageMemberDeclsMap.get("dep.pkg").getOrThrow(), members), true)

        let ctx = ASTContext(Package("demo"))
        instance.MarkResolvedImportsShared()
        for ((pkgName, pkgMap) in instance.resolvedPackageMemberDeclsMap) {
            ctx.resolvedPackageMemberDeclsMap[pkgName] = pkgMap
        }
        @Expect(refEq(ctx.resolvedPackageMemberDeclsMap.get("dep.pkg").getOrThrow(), members), true)

        // Post-seed mutation detaches the shared inner map so ctx stays isolated.
        instance.AddResolvedPackageMemberDecls("dep.pkg", "beta", ArrayList<Decl>([d2]))
        @Expect(instance.resolvedPackageMemberDeclsMap.get("dep.pkg").getOrThrow().contains("beta"), true)
        @Expect(ctx.resolvedPackageMemberDeclsMap.get("dep.pkg").getOrThrow().contains("beta"), false)
    }

    @TestCase
    func interleavedOverloadsAreSortedOnceAtPublicationAndDetachOnLaterWrites(): Unit {
        let ci = CompilerInstance()
        let file = File()
        file.fileHash = 42u64
        let decls = Array<Decl>(64, { i =>
            let fn = FuncDecl()
            fn.begin = Position(1, i + 1, 1)
            fn
        })
        for (i in 0..decls.size) {
            let decl = decls[decls.size - i - 1]
            let batch = ArrayList<Decl>([decl, decl])
            ci.AddResolvedImportedDecls(file.fileHash, "f", batch)
            ci.AddResolvedPackageMemberDecls("dep", "f", batch)
            ci.AddResolvedCjoPackageMemberDecls("dep", "f", batch)
            ci.AddResolvedUsedMacroDecls(5u64, "dep", batch)
            ci.AddResolvedPackageMemberDecls("other", "f", ArrayList<Decl>([decls[0]]))
        }
        ci.MarkResolvedImportsShared()
        let snapshot = ci.resolvedPackageMemberDeclsMap["dep"]["f"]
        for (group in [snapshot, ci.resolvedCjoPackageMemberDeclsMap["dep"]["f"],
            ci.resolvedUsedMacroDeclsMap[5u64]["dep"], ci.typeManager.getResolvedImportedDeclsByName(file, "f")]) {
            @Assert(group.size, decls.size)
            for (i in 0..decls.size) { @Expect(refEq(group[i], decls[i])) }
        }
        @Expect(ci.resolvedPackageMemberDeclsMap["other"]["f"].size, 1)
        ci.AddResolvedPackageMemberDecls("dep", "f", ArrayList<Decl>([FuncDecl()]))
        @Expect(ci.resolvedPackageMemberDeclsMap["dep"]["f"].size, decls.size + 1)
        @Expect(snapshot.size, decls.size)
    }
}
