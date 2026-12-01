package cjcj::chir

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class CallGraphPostOrderTest {
    @TestCase
    func recursiveDiamond(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let pkg = b.CreatePackage("waves")
        let ty = b.context.GetFuncTy(ArrayList<Type>(), b.context.GetUnitTy())
        let graph = CallGraph(pkg)
        let nodes = ArrayList<CallGraphNode>()
        for (name in ["root", "left", "right", "loop", "back"]) {
            nodes.add(graph.GetOrCreateNode(b.CreateFunction(ty, name)))
        }
        graph.GetEntryNode().AddCalledEdge(CallGraphEdge(nodes[0], CallGraphEdgeKind.DIRECT))
        for ((src, dst) in [(0, 1), (0, 2), (1, 3), (2, 3), (3, 4), (4, 3)]) {
            nodes[src].AddCalledEdge(CallGraphEdge(nodes[dst], CallGraphEdgeKind.DIRECT))
        }
        let analysis = CallGraphAnalysis()
        analysis.BuildSCC(graph)
        let names = ArrayList<String>()
        for (item in analysis.postOrderSCCFunctionlist) {
            if (let Some(fn) <- item) { names.add(fn.GetIdentifierWithoutPrefix()) }
        }
        @Expect(names.toArray(), ["back", "loop", "left", "right", "root"])
    }
}
