package cjcj::meta_transformation

import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class MetaTransformPluginManagerTest {
    @TestCase
    func moveTransfersCallbacksAndLeavesSourceReusable(): Unit {
        let source = CHIRPluginManager()
        let first = MetaTransformConcept()
        let second = MetaTransformConcept()
        source.AddMetaTransform(first)
        let moved = CHIRPluginManager(source)
        source.AddMetaTransform(second)
        moved.MoveAssignFrom(moved)
        let visited = ArrayList<MetaTransformConcept>()
        moved.ForEachMetaTransformConcept({ item => visited.add(item) })
        @Assert(visited.size, 1)
        @Expect(refEq(visited[0], first))
        source.ForEachMetaTransformConcept({ item => visited.add(item) })
        @Assert(visited.size, 2)
        @Expect(refEq(visited[1], second))
    }
}
