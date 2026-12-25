package cjcj::chir.opt

import cjcj::chir.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
public class FreestandingGenericPruneTest {
    @TestCase
    public func prunesUninstantiatedGenericOwnerMembersButKeepsInstantiatedAndPlain(): Unit {
        let b = OptIR("rt_mem_prune")
        let u32 = b.types.GetUInt32Ty()
        let genT = b.types.InternGenericType("_CN6rt_mem6RawPtrE.G0.T", "T")

        // Uninstantiated generic struct RawPtr<T>
        let rawPtrDef = b.Nominal(CustomDefKind.TYPE_STRUCT, b.pkg.name, "RawPtr", source: "RawPtr")
        b.SetNominalType(rawPtrDef, b.types.GetStructTy(rawPtrDef, [genT]))
        var rawPtrRow = b.types.ReadDefinition(rawPtrDef)
        rawPtrRow.attrBits |= ArenaAttr(Attribute.GENERIC)
        rawPtrRow.genericParams = b.types.StoreDeclarationIds([genT])
        b.types.SetDefinition(rawPtrDef, rawPtrRow)

        // Member method RawPtr<T>.read() — uninstantiated template owned by generic struct
        let tmplFn = b.Declare(b.types.GetFuncTy([], genT), "_CN6rt_mem6RawPtrIG_E4readHv")
        var tmplRow = b.types.ReadFunction(tmplFn.id)
        tmplRow.owner = rawPtrDef
        b.types.SetFunction(tmplFn.id, tmplRow)
        let tmplEntry = tmplFn.Group().Block()
        tmplEntry.Exit()

        // Monomorphized specialization RawPtr<UInt32>.read() — must be retained
        let instFn = b.Declare(b.types.GetFuncTy([], u32), "_CN6rt_mem6RawPtrIjE4readHv")
        var instRow = b.types.ReadFunction(instFn.id)
        instRow.owner = rawPtrDef
        instRow.attrBits |= ArenaAttr(Attribute.GENERIC_INSTANTIATED)
        b.types.SetFunction(instFn.id, instRow)
        let instEntry = instFn.Group().Block()
        instEntry.Exit()

        // Plain non-generic function — must be retained
        let plainFn = b.Declare(b.types.GetFuncTy([], u32), "_CN6rt_mem10rawReadU32Hv")
        let plainEntry = plainFn.Group().Block()
        plainEntry.Exit()

        let pkg = b.Finish()
        ChirPassManager.PruneFreestandingPackageInits(pkg)

        @Expect(!pkg.typeArena.ReadFunction(tmplFn.id).defined)
        @Expect(pkg.GetBody(tmplFn.id).isNone())
        @Expect(pkg.typeArena.ReadFunction(instFn.id).defined)
        @Expect(pkg.GetBody(instFn.id).isSome())
        @Expect(pkg.typeArena.ReadFunction(plainFn.id).defined)
        @Expect(pkg.GetBody(plainFn.id).isSome())
    }
}
