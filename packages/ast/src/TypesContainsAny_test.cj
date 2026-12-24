package cjcj::ast

import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class TypesContainsAnyTest {
    @TestCase
    func MatchesContainsForEachCandidate(): Unit {
        let vars = Array<GenericsTy>(3, { i => GenericsTy("T${i}", GenericParamDecl()) })
        let integer = PrimitiveTy(TypeKind.TYPE_INT64)
        let nested = TupleTy([integer, FuncTy([TupleTy([vars[0]])], vars[1])])
        let types: Array<Ty> = [nested, TupleTy([integer]), vars[2], integer]
        for (ty in types) {
            for (mask in 0..8) {
                let some = ArrayList<GenericsTy>()
                var expected = false
                for (i in 0..3 where (mask & (1 << i)) != 0) {
                    some.add(vars[i])
                    expected = expected || ty.Contains(vars[i])
                }
                @Expect(ty.ContainsAny(some), expected)
            }
        }
        @Expect(nested.ContainsAny(ArrayList<GenericsTy>([vars[2], vars[1]])))
        @Expect(!nested.ContainsAny(ArrayList<GenericsTy>([vars[2]])))
    }
}
