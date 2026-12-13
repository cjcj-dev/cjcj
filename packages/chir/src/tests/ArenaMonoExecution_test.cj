package cjcj::chir.tests

import cjcj::chir.*
import cjcj::chir.ser.ArenaTestWireBytes
import cjcj::chir.translate.{ArenaASTBody, MonoCalls, MonoFixture}
import cjcj::ast.{Attribute as AstAttr, CallExpr, FuncDecl, FuncTy, GenericsTy, Node, TypeSubst, VisitAction, Walker}
import cjcj::basic.Linkage as BasicLinkage
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaMonoExecutionTest {
    @TestCase
    func sharedBodiesAndConcreteCallEdges(): Unit {
        let m = MonoFixture()
        m.Functions()
        m.Prepare()
        let source = ArrayList<(Node, Int64, UInt32)>()
        Walker(m.f.file, localVisits: true, visitPre: { n: Node =>
            source.add((n, n.GetTy().map({ ty => ty.objectId }) ?? -1, n.visitedByWalkerID))
            VisitAction.WALK_CHILDREN
        }).Walk()
        let before = Node().objectId
        let catalog = m.Collect()
        let (one, _, _) = m.f.Build()
        let (four, lowered, _) = m.f.Build(workers: 4)
        let allocated = Node().objectId - before - 1
        @Expect(allocated, 0)
        for ((node, ty, visited) in source) {
            @Expect(node.GetTy().map({ t => t.objectId }) ?? -1, ty)
            @Expect(node.visitedByWalkerID, visited)
            if (let Some(call) <- (node as CallExpr)) { @Expect(!call.HasDefaultArgs()) }
        }
        @Assert(catalog.funcItems.size, 7)
        @Expect(m.f.ast.genericInstantiatedDecls.size, 0)
        @Expect(one.directTranslatedCount, 18)
        @Expect(one.fallbackTranslatedCount, 0)
        @Expect(four.directTranslatedCount, one.directTranslatedCount)
        @Expect(four.fallbackTranslatedCount, 0)
        @Expect(ArenaTestWireBytes(one.arena), ArenaTestWireBytes(four.arena))
        let entry = ArenaASTBody(four.arena, "answer")
        for (item in catalog.funcItems) {
            let body = ArenaASTBody(four.arena, item.mangledName)
            ChirArenaVerifier.Verify(body)
            let sig = body.Types().ReadFunction(body.FunctionId())
            @Expect(sig.genericParams.len, 0u32)
            @Expect(body.Types().ReadString(sig.packageName), item.genericDecl.fullPackageName)
            let shell = lowered.GetGlobalFunctions().toArray().filter({ f => f.GetIdentifierWithoutPrefix() == item.mangledName })[0]
            @Expect(shell.GetLinkTypeInfo() == BasicLinkage.INTERNAL)
            if (item.genericDecl.identifier.Val() == "forward") {
                @Expect(MonoCalls(entry, item.mangledName))
                let target = (m.f.file.decls[0] as FuncDecl).getOrThrow()
                let concreteCallees = ArrayList<String>()
                for (callee in catalog.funcItems where callee.genericDecl == target &&
                    refEq((callee.instTy as FuncTy).getOrThrow().retTy, (item.instTy as FuncTy).getOrThrow().retTy)) {
                    concreteCallees.add(callee.mangledName)
                }
                @Assert(concreteCallees.size, 1)
                @Expect(MonoCalls(body, concreteCallees[0]))
            }
        }
        for (item in catalog.funcItems where item.genericDecl.identifier.Val() == "wrap") {
            let id = m.f.file.decls[0]
            let tuple = (item.instTy as FuncTy).getOrThrow().retTy
            let arg = (id.GetGeneric().getOrThrow().typeParameters[0].GetTy().getOrThrow() as GenericsTy).getOrThrow()
            let callee = catalog.FindFunc(id, TypeSubst([(arg, tuple)])).getOrThrow()
            @Expect(MonoCalls(ArenaASTBody(four.arena, item.mangledName), callee.mangledName))
        }
        @Expect(ArenaASTExecute(m.f, four.arena, "answer"), 42)
        for (name in ["tuple_result", "wrapped"]) {
            let pair = ArenaASTExecuteValue(m.f, four.arena, name).GetElements()
            @Assert(pair.size, 2)
            @Expect(pair[0].GetInt(), if (name == "tuple_result") { 17 } else { 9 })
            @Expect(pair[1].GetBool(), name == "wrapped")
        }
    }

    @TestCase
    func methodOwnerAndMethodArguments(): Unit {
        let m = MonoFixture()
        m.Methods(false)
        m.Methods(true)
        m.Prepare()
        let before = Node().objectId
        let catalog = m.Collect()
        let (stats, _, _) = m.f.Build(workers: 4)
        let allocated = Node().objectId - before - 1
        @Expect(allocated, 0)
        @Assert(catalog.funcItems.size, 4)
        @Expect(stats.fallbackTranslatedCount, 0)
        @Expect(stats.directTranslatedCount, 16)
        for (item in catalog.funcItems where !item.genericDecl.TestAttr(AstAttr.CONSTRUCTOR)) {
            @Expect(item.subst.entries.size, 2)
            let owner = item.ownerMono.getOrThrow().genericDecl.identifier.Val()
            let body = ArenaASTBody(stats.arena, item.mangledName)
            ChirArenaVerifier.Verify(body)
            @Expect(MonoCalls(ArenaASTBody(stats.arena, "call" + owner), item.mangledName))
        }
        for (name in ["runRecord", "runHolder"]) {
            @Expect(ArenaASTExecute(m.f, stats.arena, name), 31)
        }
    }
}
