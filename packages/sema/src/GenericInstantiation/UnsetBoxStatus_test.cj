package cjcj::sema.GenericInstantiation

import cjcj::ast.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class UnsetBoxStatusTest {
    @TestCase
    func sharedSubtreeIsUnboxedWithoutChangingOtherAttributes(): Unit {
        let pkg = Package()
        let file = File()
        let shared = VarDecl()
        let leaf = LitConstExpr()
        shared.initializer = leaf
        file.decls.add(shared)
        pkg.files.add(file)
        pkg.genericInstantiatedDecls.add(shared)
        pkg.srcImportedNonGenericDecls.add(shared)
        for (jobs in [1, 8]) {
            let nodes: Array<Node> = [pkg, file, shared, leaf]
            for (node in nodes) {
                node.EnableAttr(Attribute.NEED_AUTO_BOX)
                node.EnableAttr(Attribute.UNSAFE)
            }
            UnsetBoxStatus(pkg, jobs)
            for (node in nodes) {
                @Expect(!node.TestAttr(Attribute.NEED_AUTO_BOX))
                @Expect(node.TestAttr(Attribute.UNSAFE))
            }
        }
    }
}
