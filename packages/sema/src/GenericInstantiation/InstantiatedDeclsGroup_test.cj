package cjcj::sema.GenericInstantiation

import cjcj::ast.*
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class InstantiatedDeclsGroupTest {
    @TestCase
    func smallGroupDedupsByObjectId(): Unit {
        let group = InstantiatedDecls()
        let first = FuncDecl()
        let second = FuncDecl()
        @Expect(group.Add(first))
        @Expect(group.Add(second))
        @Expect(!group.Add(first))
        @Expect(!group.Add(second))
        @Expect(group.values.size, 2)
        @Expect(refEq(group.values[0], first))
        @Expect(refEq(group.values[1], second))
    }

    @TestCase
    func dedupHoldsAcrossScanLimitSwitch(): Unit {
        let group = InstantiatedDecls()
        let decls = ArrayList<Decl>()
        for (_ in 0..INSTANTIATED_DECLS_SCAN_LIMIT) {
            decls.add(FuncDecl())
        }
        for (decl in decls) {
            @Expect(group.Add(decl))
        }
        // Re-adding at exactly the limit still goes through the linear scan.
        @Expect(!group.Add(decls[0]))
        let extra = FuncDecl()
        @Expect(group.Add(extra))
        // Every decl added before the id set was built must still be rejected.
        for (decl in decls) {
            @Expect(!group.Add(decl))
        }
        @Expect(!group.Add(extra))
        @Expect(group.values.size, INSTANTIATED_DECLS_SCAN_LIMIT + 1)
        @Expect(refEq(group.values[INSTANTIATED_DECLS_SCAN_LIMIT], extra))
    }

    @TestCase
    func largeGroupKeepsFirstInsertionOrder(): Unit {
        let group = InstantiatedDecls()
        let decls = ArrayList<Decl>()
        for (_ in 0..(INSTANTIATED_DECLS_SCAN_LIMIT * 3)) {
            decls.add(FuncDecl())
        }
        for (decl in decls) {
            @Expect(group.Add(decl))
        }
        var i = decls.size - 1
        while (i >= 0) {
            @Expect(!group.Add(decls[i]))
            i--
        }
        @Expect(group.values.size, decls.size)
        for (j in 0..decls.size) {
            @Expect(refEq(group.values[j], decls[j]))
        }
    }
}
