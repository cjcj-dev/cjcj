package cjcj::sema

import cjcj::ast.*
import std.unittest.*
import std.unittest.testmacro.*

private func CheckQueryCopy(query: () -> TySet, member: Ty): Unit {
    let first = query()
    @Assert(first.Contains(member))
    @Expect(!first.diff())
    let stash = first.stash()
    @Expect(!first.Contains(member))
    @Expect(first.diff())
    let stashed = first.Clone()
    stashed.apply(stash)
    @Expect(stashed.Contains(member))
    @Expect(!first.Contains(member))

    let cached = query()
    @Assert(cached.Contains(member))
    @Expect(!cached.diff())
    cached.reset()
    @Expect(!cached.Contains(member))
    @Expect(cached.diff())
    cached.Add(TypeManager.GetBoolTy())
    let finalCopy = query()
    @Expect(finalCopy.Contains(member))
    @Expect(!finalCopy.Contains(TypeManager.GetBoolTy()))
    @Expect(!finalCopy.diff())
}

@Test
class SuperTypeQueryTest {
    @TestCase
    func superTypesPreserveTransactionStateOnMissAndHit(): Unit {
        let tm = TypeManager()
        let ty = tm.GetStructTy(StructDecl(), [])
        CheckQueryCopy({ => tm.GetAllSuperTys(ty, withExtended: false) }, ty)
    }

    @TestCase
    func extensionInterfacesPreserveTransactionStateOnMissAndHit(): Unit {
        let tm = TypeManager()
        let base = StructDecl()
        let ty = tm.GetStructTy(base, [])
        let iface = tm.GetInterfaceTy(InterfaceDecl(), [])
        let inherited = RefType()
        inherited.SetTy(iface)
        let extension = ExtendDecl()
        extension.inheritedTypes.add(inherited)
        let entry = DeclExtendsEntry(base)
        entry.extends.add(extension)
        tm.AddDeclExtendsEntry(entry)
        CheckQueryCopy({ => tm.GetAllExtendInterfaceTy(ty) }, iface)
    }

    // Clearing the set returned by GetAllSuperTys must not reach the cached set that the read-only
    // queries use.
    @TestCase
    func clearingReturnedCopyLeavesCacheIntact(): Unit {
        let tm = TypeManager()
        let ty = tm.GetStructTy(StructDecl(), [])
        @Assert(tm.GetAllSuperTys(ty).Contains(ty))
        tm.GetAllSuperTys(ty).Clear()
        @Expect(tm.GetAllSuperTys(ty).Contains(ty))
        @Expect(tm.AnySuperTy(ty, { t: Ty => refEq(t, ty) }))
        let seen = TySet()
        tm.ForEachSuperTy(ty, { t: Ty => seen.Add(t); () })
        @Expect(seen.Contains(ty))
        let dst = TySet()
        tm.CopyAllSuperTysTo(ty, dst)
        @Expect(dst.Contains(ty))
        dst.Clear()
        @Expect(tm.GetAllSuperTys(ty).Contains(ty))
    }
}
