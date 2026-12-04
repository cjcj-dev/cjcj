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

private func SuperTyQuerySameMembers(left: TySet, right: TySet): Bool {
    if (left.values.size != right.values.size) {
        return false
    }
    for (member in left.values) {
        if (!right.Contains(member)) {
            return false
        }
    }
    return true
}

private func SuperTyQueryExtendOf(iface: Ty): ExtendDecl {
    let inherited = RefType()
    inherited.SetTy(iface)
    let extension = ExtendDecl()
    extension.inheritedTypes.add(inherited)
    return extension
}

// A struct whose only super interface arrives through an extension, plus a mapping that binds a
// type variable none of these types mention: reads through it take the keyed cache probe.
private class SuperTyQueryFixture {
    let tm = TypeManager()
    let ty: Ty
    let iface: Ty
    let entry: DeclExtendsEntry
    let unrelated: TypeSubst

    init() {
        let base = StructDecl()
        ty = tm.GetStructTy(base, [])
        iface = tm.GetInterfaceTy(InterfaceDecl(), [])
        entry = DeclExtendsEntry(base)
        entry.extends.add(SuperTyQueryExtendOf(iface))
        tm.AddDeclExtendsEntry(entry)
        unrelated = TypeSubst([(tm.GetGenericsTy(GenericParamDecl()), TypeManager.GetBoolTy())])
    }

    func Keyed(withExtended: Bool): TySet {
        return tm.GetAllSuperTys(ty, typeMapping: unrelated, withExtended: withExtended)
    }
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

    // Empty-mapping reads answer from the identity-indexed mirror, while a non-empty mapping still
    // takes the SubstitutionCacheKey probe. Both must name the same members on the miss and on
    // every later hit, separately for each withExtended variant.
    @TestCase
    func noSubstReadsMatchKeyedReadsOnMissAndHit(): Unit {
        let fx = SuperTyQueryFixture()
        for (extended in [true, false]) {
            for (_ in 0..3) {
                let direct = fx.tm.GetAllSuperTys(fx.ty, withExtended: extended)
                let keyed = fx.Keyed(extended)
                @Expect(SuperTyQuerySameMembers(direct, keyed))
                @Expect(direct.Contains(fx.ty))
                @Expect(direct.Contains(fx.iface), keyed.Contains(fx.iface))
            }
        }
        @Assert(fx.tm.GetAllSuperTys(fx.ty).Contains(fx.iface))
    }

    // The read-only walkers share the mirror with GetAllSuperTys and must see the keyed members.
    @TestCase
    func readOnlyWalkersMatchKeyedReads(): Unit {
        let fx = SuperTyQueryFixture()
        for (extended in [true, false]) {
            let keyed = fx.Keyed(extended)
            let seen = TySet()
            fx.tm.ForEachSuperTy(fx.ty, { t: Ty => seen.Add(t); () }, withExtended: extended)
            @Expect(SuperTyQuerySameMembers(seen, keyed))
            let copied = TySet()
            fx.tm.CopyAllSuperTysTo(fx.ty, copied, withExtended: extended)
            @Expect(SuperTyQuerySameMembers(copied, keyed))
            @Expect(fx.tm.AnySuperTy(fx.ty, { t: Ty => refEq(t, fx.iface) }, withExtended: extended),
                keyed.Contains(fx.iface))
            @Expect(fx.tm.AnySuperTy(fx.ty, { t: Ty => refEq(t, fx.ty) }, withExtended: extended),
                keyed.Contains(fx.ty))
        }
    }

    // Dropping the keyed rows must drop the mirror rows too. The extension table changes between
    // the reads, so a mirror row that outlived the release would disagree with the recomputed set.
    @TestCase
    func noSubstMirrorIsDroppedWithKeyedCache(): Unit {
        let fx = SuperTyQueryFixture()
        @Assert(SuperTyQuerySameMembers(fx.tm.GetAllSuperTys(fx.ty), fx.Keyed(true)))
        @Assert(SuperTyQuerySameMembers(fx.tm.GetAllSuperTys(fx.ty, withExtended: false), fx.Keyed(false)))

        fx.tm.ReleaseSemaQueryCaches()
        let added = fx.tm.GetInterfaceTy(InterfaceDecl(), [])
        fx.entry.extends.add(SuperTyQueryExtendOf(added))
        for (extended in [true, false]) {
            let keyed = fx.Keyed(extended)
            let direct = fx.tm.GetAllSuperTys(fx.ty, withExtended: extended)
            @Expect(SuperTyQuerySameMembers(direct, keyed))
            @Expect(direct.Contains(added), keyed.Contains(added))
        }

        fx.tm.ClearMapCache()
        for (extended in [true, false]) {
            let keyed = fx.Keyed(extended)
            let direct = fx.tm.GetAllSuperTys(fx.ty, withExtended: extended)
            @Expect(SuperTyQuerySameMembers(direct, keyed))
            @Expect(direct.Contains(fx.iface), keyed.Contains(fx.iface))
            @Expect(direct.Contains(fx.ty))
        }
    }

    // A set handed out by GetAllSuperTys is a copy on the mirror path as well.
    @TestCase
    func mutatingReturnedCopyLeavesMirrorIntact(): Unit {
        let fx = SuperTyQueryFixture()
        for (extended in [true, false]) {
            let warm = fx.tm.GetAllSuperTys(fx.ty, withExtended: extended)
            warm.Clear()
            warm.Add(TypeManager.GetBoolTy())
            let again = fx.tm.GetAllSuperTys(fx.ty, withExtended: extended)
            @Expect(!again.Contains(TypeManager.GetBoolTy()))
            @Expect(SuperTyQuerySameMembers(again, fx.Keyed(extended)))
        }
    }
}
