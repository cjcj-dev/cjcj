package cjcj::modules

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::ast.Attribute as AstAttribute
import cjcj::basic.{DiagCategory, DiagKindRefactor, DiagnosticEngine, Position, SourceManager}
import cjcj::option.GlobalOptions

private func OracleCompDeclByPos(left: Decl, right: Decl): Bool {
    return left.begin.fileID < right.begin.fileID ||
        (left.begin.fileID == right.begin.fileID && left.begin < right.begin) ||
        (left.begin.fileID == right.begin.fileID && left.begin == right.begin && left.objectId < right.objectId)
}

private func OracleAddDeclIfMissing(values: ArrayList<Decl>, decl: Decl): Unit {
    for (value in values) {
        if (value == decl) {
            return
        }
    }
    var idx: Int64 = 0
    while (idx < values.size) {
        if (OracleCompDeclByPos(decl, values[idx])) {
            values.add(decl, at: idx)
            return
        }
        idx++
    }
    values.add(decl)
}

private func MakeDecl(name: String, fileID: UInt64, line: Int64, col: Int64, curFile!: Bool = false): FuncDecl {
    let d = FuncDecl()
    d.identifier = SrcIdentifier(name)
    d.begin = Position(fileID, line, col, curFile)
    return d
}

private class ImportLookupTestServices <: CjoDiagnostics & CjoTypeManager {
    private func unexpected(): Nothing { throw IllegalStateException("unexpected CJO service call") }
    var cycles: UInt64 = 0
    public func GetErrorCount(): UInt64 { return cycles }
    public func AsBasicDiagnosticEngine(): DiagnosticEngine { unexpected() }
    public func GetSourceManager(): SourceManager { unexpected() }
    public func Diagnose(_: DiagCategory, _: Position, _: String): Unit { unexpected() }
    public func DiagnoseWithoutLocation(_: DiagCategory, _: String): Unit { unexpected() }
    public func DiagnoseRefactor(kind: DiagKindRefactor, _: Position, arguments!: Array<String>): Unit {
        if (kind == DiagKindRefactor.module_unsupport_circular_dependencies && arguments.size == 1) {
            cycles++
            return
        }
        unexpected()
    }
    public func NewWriterTypes(): CjoTypeManager { unexpected() }
    public func AddArkTSImports(_: ArrayList<Package>, _: GlobalOptions, _: DiagnosticEngine,
        _: Option<SourceManager>, _: (String) -> Bool): Unit { unexpected() }
    public func GetInvalidTy(): InvalidTy { unexpected() }
    public func GetCStringTy(): CStringTy { unexpected() }
    public func GetPrimitiveTy(_: TypeKind): PrimitiveTy { unexpected() }
    public func GetGenericsTy(_: GenericParamDecl): GenericsTy { unexpected() }
    public func GetEnumTy(_: EnumDecl, typeArgs!: Array<Ty>): EnumTy {
        let _ = typeArgs
        unexpected()
    }
    public func GetStructTy(_: StructDecl, _: Array<Ty>): StructTy { unexpected() }
    public func GetTupleTy(_: Array<Ty>, isClosureTy!: Bool): TupleTy {
        let _ = isClosureTy
        unexpected()
    }
    public func GetFunctionTy(params: Array<Ty>, ret: Ty, cfg!: FuncTyConfig): FuncTy {
        return FuncTy(params, ret, cfg: cfg)
    }
    public func GetArrayTy(_: Ty, _: UInt64): ArrayTy { unexpected() }
    public func GetVArrayTy(_: Ty, _: Int64): VArrayTy { unexpected() }
    public func GetPointerTy(_: Ty): PointerTy { unexpected() }
    public func GetClassTy(_: ClassDecl, _: Array<Ty>): ClassTy { unexpected() }
    public func GetClassThisTy(_: ClassDecl, _: Array<Ty>): ClassThisTy { unexpected() }
    public func GetInterfaceTy(_: InterfaceDecl, _: Array<Ty>): InterfaceTy { unexpected() }
    public func GetTypeAliasTy(_: TypeAliasDecl, _: Array<Ty>): TypeAliasTy { unexpected() }
    public func ObtainsAliasType(_: Option<Node>): Option<Ty> { return None }
    public func SubstituteTypeAliasInTy(ty: Ty): Ty { return ty }
    public func PairIsOverrideOrImpl(child: Decl, parent: Decl): Bool {
        return child.identifier == parent.identifier
    }
    public func GetExtendDeclByMember(_: Decl, _: Ty): Option<ExtendDecl> { unexpected() }
    public func Clear(): Unit {}
    public func ClearMapCache(): Unit {}
}

@Test
public class ImportLookupFastPathTest {
    private func addPackage(mgr: ImportManager, name: String): Package {
        let pkg = Package(name)
        let file = File()
        file.curPackage = Some(pkg)
        pkg.files.add(file)
        mgr.AddImportedPackage(pkg)
        return pkg
    }

    private func reExport(mgr: ImportManager, from: Package, to: Package, restricted!: Bool = false,
        item!: String = "*"): Unit {
        let spec = CreateImportSpec(to.fullPackageName, item, "")
        spec.DisableAttr(AstAttribute.PRIVATE)
        spec.modifier = Modifier(if (restricted) { TokenKind.INTERNAL } else { TokenKind.PUBLIC }, Position(1, 1, 1))
        spec.EnableAttr(if (restricted) { AstAttribute.INTERNAL } else { AstAttribute.PUBLIC })
        spec.content.isDecl = item != "*"
        from.files[0].imports.add(spec)
        mgr.AddImportedPackageName(spec, to.fullPackageName)
    }

    @TestCase
    func privateDependencyBackToSourceIsACycle(): Unit {
        let services = ImportLookupTestServices()
        let mgr = ImportManager(services, services, GlobalOptions())
        let root = addPackage(mgr, "root")
        let lib = addPackage(mgr, "lib")
        lib.EnableAttr(AstAttribute.IMPORTED)
        lib.EnableAttr(AstAttribute.TOOL_ADD)
        reExport(mgr, root, lib)
        root.files[0].imports[0].DisableAttr(AstAttribute.IMPLICIT_ADD)
        let spec = CreateImportSpec("root", "*", "")
        spec.DisableAttr(AstAttribute.IMPLICIT_ADD)
        spec.withImplicitExport = false
        lib.files[0].imports.add(spec)
        @Expect(!mgr.ResolveImportedPackages(ArrayList<Package>([root])))
        @Expect(services.cycles, 1u64)
    }

    @TestCase
    func stdDependenciesDistinguishSourceCycleFromSharedLeaf(): Unit {
        for (cycle in [false, true]) {
            let services = ImportLookupTestServices()
            let mgr = ImportManager(services, services, GlobalOptions())
            let root = addPackage(mgr, "std.ast")
            let a = addPackage(mgr, "std.fs")
            let b = addPackage(mgr, "std.io")
            root.AddDependentStdPkg(a.fullPackageName)
            root.AddDependentStdPkg(b.fullPackageName)
            reExport(mgr, a, b)
            if (cycle) { reExport(mgr, b, root) }
            let _ = mgr.GeneratePkgDepInfo(root)
            @Expect(services.cycles, if (cycle) { 1u64 } else { 0u64 })
        }
    }

    @TestCase
    func importedHeaderBackEdgeFailsButCompletedHeaderCanBeShared(): Unit {
        for (cycle in [true, false]) {
            let services = ImportLookupTestServices()
            let mgr = ImportManager(services, services, GlobalOptions())
            let root = addPackage(mgr, "root")
            let a = addPackage(mgr, "a")
            let b = addPackage(mgr, "b")
            let c = addPackage(mgr, "c")
            // Promote preloaded headers to exercise recursive resolution without filesystem I/O.
            for (pkg in [a, b, c]) {
                pkg.EnableAttr(AstAttribute.IMPORTED)
                pkg.EnableAttr(AstAttribute.TOOL_ADD)
                mgr.SetOnlyUsedByMacro(pkg.fullPackageName, true)
            }
            reExport(mgr, root, a)
            reExport(mgr, a, b)
            if (cycle) { reExport(mgr, b, a) }
            reExport(mgr, root, c)
            reExport(mgr, c, b)
            @Expect(mgr.ResolveImportedPackages(ArrayList<Package>([root])), !cycle)
            @Expect(services.cycles, if (cycle) { 1u64 } else { 0u64 })
            if (cycle) {
                // A new pass sees ordinary, already parsed headers.
                @Expect(!mgr.ResolveImportedPackages(ArrayList<Package>([root])))
                @Expect(services.cycles, 2u64)
                b.files[0].imports.clear()
                @Expect(mgr.ResolveImportedPackages(ArrayList<Package>([root])))
            }
        }
    }

    @TestCase
    func diamondReExportsRespectEachImporterInEitherOrder(): Unit {
        for (childFirst in [true, false]) {
            for (item in ["*", "visible"]) {
                let services = ImportLookupTestServices()
                let mgr = ImportManager(services, services, GlobalOptions())
                let root = addPackage(mgr, "root")
                let child = addPackage(mgr, "m.p.child")
                let sibling = addPackage(mgr, "m.sibling")
                let shared = addPackage(mgr, "m.p")
                let leaf = addPackage(mgr, "leaf")
                let decl = MakeDecl("visible", 1, 1, 1)
                decl.EnableAttr(AstAttribute.PUBLIC)
                leaf.files[0].decls.add(decl)
                // A restricted overload must not mutate the shared package's own bucket.
                for (pkg in [leaf, shared]) {
                    let overload = MakeDecl("overloaded", 1, 2, 1)
                    overload.EnableAttr(AstAttribute.PUBLIC)
                    pkg.files[0].decls.add(overload)
                }
                reExport(mgr, shared, leaf, restricted: true)
                let arms = if (childFirst) { [child, sibling] } else { [sibling, child] }
                for (arm in arms) {
                    reExport(mgr, root, arm)
                    reExport(mgr, arm, shared, item: item)
                }
                mgr.AddPackageDeclMap("root")
                mgr.RebuildPackageMembers("root")
                for (arm in arms) {
                    let visible = arm == child
                    let name = arm.fullPackageName
                    let members = mgr.packageMembers[name].common
                    @Expect(mgr.GetPackageMembers(name).contains("visible"), visible)
                    @Expect(members.contains("visible"), visible)
                    @Expect(mgr.GetPackageMembers(name, "m.p").contains("visible"), visible)
                    mgr.curPackage = Some(arm)
                    @Expect(mgr.GetPackageMembersByName(shared, "visible").isEmpty(), !visible)
                    if (item == "*") {
                        let count = if (visible) { 2 } else { 1 }
                        @Expect(members["overloaded"].size, count)
                        @Expect(mgr.GetPackageMembers(name)["overloaded"].size, count)
                    }
                }
            }
        }
    }

    @TestCase
    func macroReExportsAreSortedBeforeAppending(): Unit {
        let services = ImportLookupTestServices()
        let mgr = ImportManager(services, services, GlobalOptions())
        let root = addPackage(mgr, "root")
        let macroPkg = addPackage(mgr, "mac")
        macroPkg.isMacroPackage = true
        reExport(mgr, root, macroPkg)
        for (name in ["z", "j", "x", "a", "b"]) {
            reExport(mgr, macroPkg, addPackage(mgr, name))
        }
        let graph = DependencyGraph()
        graph.AddDependenciesForPackage(mgr, root)
        let deps = graph.GetDirectDependencyPackageDecls(mgr, "root")
        let expected = ["mac", "a", "b", "j", "x", "z"]
        @Assert(deps.size, expected.size)
        for (i in 0..expected.size) { @Expect(deps[i].srcPackage.fullPackageName, expected[i]) }
    }

    @TestCase
    func acceptsAnyVisibleImplementingInterface(): Unit {
        let services = ImportLookupTestServices()
        let mgr = ImportManager(services, services, GlobalOptions())
        let file = File()
        file.curPackage = Package("client")
        let member = FuncDecl()
        member.identifier = SrcIdentifier("run")
        let ext = ExtendDecl()
        ext.fullPackageName = "extension"
        member.outerDecl = ext
        for (name in ["hidden", "client"]) {
            let iface = InterfaceDecl()
            iface.identifier = SrcIdentifier(name)
            iface.fullPackageName = name
            let body = InterfaceBody()
            let method = FuncDecl()
            method.identifier = member.identifier
            method.outerDecl = iface
            body.decls.add(method)
            iface.body = body
            let inherited = RefType(name)
            inherited.ref.target = iface
            inherited.SetTy(InterfaceTy(name, iface, []))
            ext.inheritedTypes.add(inherited)
        }
        @Expect(mgr.IsExtendMemberImported(ext, file, member, None))
        let hidden = ext.inheritedTypes[0]
        let visible = ext.inheritedTypes[1]
        ext.inheritedTypes.clear()
        ext.inheritedTypes.add(visible)
        ext.inheritedTypes.add(hidden)
        @Expect(mgr.IsExtendMemberImported(ext, file, member, None))
        ext.inheritedTypes.clear()
        ext.inheritedTypes.add(hidden)
        @Expect(!mgr.IsExtendMemberImported(ext, file, member, None))
    }

    @TestCase
    func macroReExportCycleVisitsEachPackageOnce(): Unit {
        let services = ImportLookupTestServices()
        let mgr = ImportManager(services, services, GlobalOptions())
        let root = Package("root")
        let a = Package("a")
        let b = Package("b")
        let leaf = Package("leaf")
        a.isMacroPackage = true
        b.isMacroPackage = true
        for (pkg in [root, a, b, leaf]) {
            pkg.files.add(File())
            mgr.AddImportedPackage(pkg)
        }
        for ((from, to) in [(root, a), (a, b), (b, a), (b, leaf), (a, leaf)]) {
            let spec = ImportSpec()
            spec.modifier = Modifier(TokenKind.PUBLIC, Position(1, 1, 1))
            spec.EnableAttr(AstAttribute.PUBLIC)
            from.files[0].imports.add(spec)
            mgr.importedPackageNameMap[spec] = (to.fullPackageName, false)
        }
        let graph = DependencyGraph()
        graph.AddDependenciesForPackage(mgr, root)
        let deps = graph.GetDirectDependencyPackageDecls(mgr, root.fullPackageName)
        @Assert(deps.size, 2)
        @Expect(refEq(deps[0].srcPackage, a))
        @Expect(refEq(deps[1].srcPackage, leaf))
    }

    @TestCase
    public func binarySearchAddDeclIfMissingMatchesOracleAcrossDuplicatesTiesAndWidePositions(): Unit {
        let items = ArrayList<Decl>()
        items.add(MakeDecl("f1", 4, 20, 5, curFile: true))
        items.add(MakeDecl("f2", 1, 10, 8))
        items.add(MakeDecl("f3", 1, 10, 8, curFile: true)) // same coordinate tie broken by objectId
        items.add(MakeDecl("f4", 1, 2, 99))
        items.add(MakeDecl("f5", 0x150000, 3, 1))          // wide fileID
        items.add(MakeDecl("f6", 0, -1, -1))               // DEFAULT_POSITION wide negative
        items.add(MakeDecl("f7", 4, 20, 4))
        items.add(MakeDecl("f8", 4, 20, 6))

        let fast = ArrayList<Decl>()
        let oracle = ArrayList<Decl>()
        // Insert forward, reverse, and repeated duplicates to exercise tail-append, front, middle, and dedup paths.
        for (d in items) {
            AddDeclIfMissing(fast, d)
            OracleAddDeclIfMissing(oracle, d)
        }
        var idx = items.size - 1
        while (idx >= 0) {
            AddDeclIfMissing(fast, items[idx])
            OracleAddDeclIfMissing(oracle, items[idx])
            idx--
        }

        @Expect(fast.size, oracle.size)
        @Expect(fast.size, items.size)
        for (i in 0..oracle.size) {
            @Expect(fast[i].objectId, oracle[i].objectId)
        }
    }

    @TestCase
    public func getAllImportedDeclsAndCollectUnseenMatchMultiFileOracleExactOrder(): Unit {
        let services = ImportLookupTestServices()
        let mgr = ImportManager(services, services, GlobalOptions())

        let g1 = MakeDecl("gAlpha", 3, 40, 2)
        let g2 = MakeDecl("gBeta", 1, 5, 1)
        let g3 = MakeDecl("gGamma", 2, 12, 9)
        let shared = MakeDecl("sharedFn", 2, 12, 9) // same position as g3, distinct objectId
        PutImportedDecl(mgr.importedDeclsMap, "gAlpha", g1)
        PutImportedDecl(mgr.importedDeclsMap, "gBeta", g2)
        PutImportedDecl(mgr.importedDeclsMap, "gGamma", g3)
        PutImportedDecl(mgr.importedDeclsMap, "sharedFn", shared)

        let f0 = File()
        f0.fileHash = 101u64
        let f1 = File()
        f1.fileHash = 202u64
        let f2 = File()
        f2.fileHash = 303u64

        let f0OnlyA = MakeDecl("zLocal0", 1, 1, 3)
        let f0OnlyB = MakeDecl("aLocal0", 5, 8, 4)
        let map0 = TreeMap<String, ArrayList<Decl>>()
        PutImportedDecl(map0, "zLocal0", f0OnlyA)
        PutImportedDecl(map0, "aLocal0", f0OnlyB)
        PutImportedDecl(map0, "sharedFn", shared) // duplicate with global importedDeclsMap
        PutImportedDecl(map0, "dupAlias", f0OnlyA) // duplicate across two names in same fileMap
        mgr.fileImportedDeclsMap[f0.fileHash] = map0

        // f1 re-imports everything from f0 plus two new decls out of name/position order.
        let f1NewLate = MakeDecl("bNew1", 4, 3, 1)
        let f1NewEarly = MakeDecl("yNew1", 1, 0, 1)
        let map1 = TreeMap<String, ArrayList<Decl>>()
        PutImportedDecl(map1, "zLocal0", f0OnlyA)
        PutImportedDecl(map1, "aLocal0", f0OnlyB)
        PutImportedDecl(map1, "bNew1", f1NewLate)
        PutImportedDecl(map1, "yNew1", f1NewEarly)
        PutImportedDecl(map1, "gBeta", g2)
        mgr.fileImportedDeclsMap[f1.fileHash] = map1

        // f2 has zero new decls (all already in global or f0/f1).
        let map2 = TreeMap<String, ArrayList<Decl>>()
        PutImportedDecl(map2, "bNew1", f1NewLate)
        PutImportedDecl(map2, "gAlpha", g1)
        mgr.fileImportedDeclsMap[f2.fileHash] = map2

        let files = [f0, f1, f2]
        for (f in files) {
            let oracleFile = ArrayList<Decl>()
            for (group in mgr.GetImportedDecls(f)) {
                for (d in group.decls) {
                    OracleAddDeclIfMissing(oracleFile, d)
                }
            }
            let actualFile = mgr.GetAllImportedDecls(f)
            @Expect(actualFile.size, oracleFile.size)
            for (i in 0..oracleFile.size) {
                @Expect(actualFile[i].objectId, oracleFile[i].objectId)
            }
        }

        // Verify multi-file CollectDeclsWithMember visitation trace via CollectUnseenImportedDecls
        // matches calling GetAllImportedDecls(file) on every file.
        let oracleVisited = ArrayList<Int64>()
        let oracleSeen = HashSet<Decl>()
        for (f in files) {
            for (d in mgr.GetAllImportedDecls(f)) {
                if (oracleSeen.add(d)) {
                    oracleVisited.add(d.objectId)
                }
            }
        }

        let fastVisited = ArrayList<Int64>()
        let fastSeen = HashSet<Decl>()
        var includeGlobal = true
        for (f in files) {
            let unseen = mgr.CollectUnseenImportedDecls(f, fastSeen, includeGlobal)
            if (f.fileHash == f2.fileHash) {
                @Expect(unseen.size, 0)
            }
            for (d in unseen) {
                if (fastSeen.add(d)) {
                    fastVisited.add(d.objectId)
                }
            }
            includeGlobal = false
        }

        @Expect(fastVisited.size, oracleVisited.size)
        for (i in 0..oracleVisited.size) {
            @Expect(fastVisited[i], oracleVisited[i])
        }
    }
}
