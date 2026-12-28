package cjcj::sema.TypeCheckExpr

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::sema.*

@Test
class PackagePlanningTest {
    @TestCase
    func packageFallbackPreservesAliasesFirstMatchAndResolvedPrecedence(): Unit {
        let pkg = Package("source")
        let first = CreateFuncDecl("f")
        for (fn in [first, CreateFuncDecl("f")]) {
            let file = File()
            file.decls.add(fn)
            pkg.files.add(file)
        }
        let pd = PackageDecl(pkg)
        pd.fullPackageName = "declared"
        let ctx = ASTContext(Package("client"))
        let checker = TypeChecker(None)
        checker.IndexPackageDecls(ArrayList<PackageDecl>([pd]))
        let resolved = CreateFuncDecl("f")
        let members = HashMap<String, ArrayList<Decl>>()
        let overloads = ArrayList<Decl>([CreateFuncDecl("alias")])
        members["f"] = overloads
        ctx.resolvedPackageMemberDeclsMap["source"] = members
        for (name in ["source", "declared"]) {
            @Expect(refEq(checker.lookupResolvedPackageDecl(ctx, name, "f").getOrThrow(), first))
            @Expect(checker.lookupResolvedPackageDecl(ctx, name, "missing").isNone())
        }
        overloads.add(resolved)
        @Expect(refEq(checker.lookupResolvedPackageDecl(ctx, "source", "f").getOrThrow(), resolved))
        @Expect(checker.lookupResolvedPackageDecl(ctx, "missing", "f").isNone())
    }

    @TestCase
    func fusedNodeLayoutMatchesPackageWalkAndDetectsSharedBodies(): Unit {
        let pkg = Package("layout")
        let file = File()
        pkg.files.add(file)
        let work = ArrayList<BodyWork>()
        let shared = Block()
        for (i in 0..3) {
            let block = if (i == 0) { Block() } else { shared }
            let body = FuncBody()
            body.body = block
            body.retType = PrimitiveType(TypeKind.TYPE_UNIT)
            let fd = CreateFuncDecl("f${i}", body, TypeManager().GetFunctionTy([],
                TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)))
            fd.symbol = Symbol()
            file.decls.add(fd)
            work.add(BodyWork(fd, i))
        }
        file.decls.add(VarDecl())
        let ctx = ASTContext(pkg)
        ctx.AssignPackageNodeIds(pkg)
        let expected = ctx.GetPackageSemaNodes(pkg)
        let (owners, nodes) = FindBodyOwners(ctx, pkg, work)
        @Assert(nodes.size, expected.size)
        for (i in 0..nodes.size) { @Expect(refEq(nodes[i], expected[i])) }
        @Expect(!work[0].serial)
        @Expect(owners[Int64(ctx.GetNodeId(work[0].decl).raw)], 0i32)
        @Expect(work[1].serial && work[2].serial)
        @Expect(owners[Int64(ctx.GetNodeId(shared).raw)], PackageSemaTable.SERIAL_SLOT)
    }
}
