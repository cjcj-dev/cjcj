package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{ChirTypeId, CustomDefKind}
import cjcj::option.{GlobalOptions, OutputMode}
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
public class OuterTypeInfoRootsTest {
    private func NewContext(chir: ArenaCGDeclarations, mode: OutputMode): CGPkgContext {
        let options = GlobalOptions()
        options.outputMode = mode
        return TestCodeGenContext(FrozenPackage(chir.pkg), options, false, DiagnosticEngine())
    }

    private func NewClass(chir: ArenaCGDeclarations, name: String, isClass: Bool, isGeneric: Bool): ArenaDefinition {
        let def = chir.CreateClassDef("pkg", name, isClass: isClass)
        let args = ArrayList<ArenaTypeRef>()
        if (isGeneric) {
            let param = chir.GetGenericTy("T_" + name)
            def.AddGenericTypeParam(param)
            args.add(param)
        }
        def.SetType(chir.GetClassTy(def, args))
        return def
    }

    // The definition of the property: walk every subtype path from the queried type.
    private func Walk(ty: ArenaTypeRef, subTypes: HashMap<ChirTypeId, ArrayList<ArenaTypeRef>>): Bool {
        let declared = ty.GetClassDef().GetType().getOrThrow()
        if (!declared.GetGenericArgs().isEmpty()) { return true }
        for (sub in subTypes.get(declared.id) ?? return false) {
            if (!sub.GetTypeArgs().isEmpty()) { return true }
            if (sub.IsClass() && Walk(sub, subTypes)) { return true }
        }
        return false
    }

    @TestCase
    public func matchesSubTypeWalkOnMixedHierarchies(): Unit {
        let seed = [20251225u64]
        let next = { bound: UInt64 =>
            seed[0] = (seed[0] * 1103515245u64 + 12345u64) % 2147483648u64
            Int64((seed[0] >> 8) % bound)
        }
        var positive = 0
        var negative = 0
        for (round in 0..40) {
            let chir = CGFixture("outer_type_info_${round}")
            let interfaces = ArrayList<ArenaDefinition>()
            let classes = ArrayList<ArenaDefinition>()
            let pickParent = { =>
                let parent = interfaces[next(UInt64(interfaces.size))]
                let args = ArrayList<ArenaTypeRef>()
                if (parent.IsGenericDef()) { args.add(chir.GetInt64Ty()) }
                chir.GetClassTy(parent, args)
            }
            for (i in 0..24) {
                let isInterface = interfaces.isEmpty() || next(2) == 0
                let def = if (!isInterface && next(4) == 0) {
                    let value = chir.CreateStructDef("pkg", "S${i}")
                    value.SetType(chir.GetStructTy(value, ArrayList<ArenaTypeRef>()))
                    value
                } else {
                    NewClass(chir, "C${i}", !isInterface, next(12) == 0)
                }
                if (!interfaces.isEmpty()) {
                    for (_ in 0..next(3)) { def.AddImplementedInterfaceTy(pickParent()) }
                }
                if (def.IsClassLike()) { classes.add(def) }
                if (def.IsClass() && !def.IsGenericDef() && next(3) == 0) {
                    // An extension contributes parents to the type it extends.
                    let ext = chir.Nominal(CustomDefKind.TYPE_EXTEND, "pkg", "E${i}")
                    ext.SetType(def.GetType().getOrThrow())
                    ext.AddImplementedInterfaceTy(pickParent())
                }
                if (isInterface) { interfaces.add(def) }
            }
            let subTypes = HashMap<ChirTypeId, ArrayList<ArenaTypeRef>>()
            for (def in chir.GetAllCustomTypeDef()) {
                for (parent in def.GetSuperTypesInCurDef()) {
                    let known = subTypes.get(parent.id) ?? ArrayList<ArenaTypeRef>()
                    known.add(def.GetType().getOrThrow())
                    subTypes[parent.id] = known
                }
            }
            let context = NewContext(chir, OutputMode.EXECUTABLE)
            try {
                for (def in classes) {
                    let ty = def.GetType().getOrThrow()
                    let expected = Walk(ty, subTypes)
                    @Expect(context.NeedOuterTypeInfo(ty), expected)
                    if (!def.IsGenericDef()) { if (expected) { positive++ } else { negative++ } }
                }
            } finally {
                context.Clear()
            }
        }
        // Both answers must occur for non-generic types, or the comparison proves nothing.
        @Expect(positive > 20)
        @Expect(negative > 20)
    }

    // Two interfaces per level, each extending both of the level above: 2^48 subtype
    // paths below the root. Finishing at all requires work linear in the edges.
    private func CheckLattice(genericLeaf: Bool): Unit {
        let chir = CGFixture("outer_type_info_lattice")
        let none = ArrayList<ArenaTypeRef>()
        let all = ArrayList<ArenaDefinition>()
        var above = [NewClass(chir, "Root", false, false)]
        all.add(above[0])
        for (level in 0..48) {
            let current = Array<ArenaDefinition>(2, { i => NewClass(chir, "L${level}_${i}", false, false) })
            for (def in current) {
                for (parent in above) { def.AddImplementedInterfaceTy(chir.GetClassTy(parent, none)) }
                all.add(def)
            }
            above = current
        }
        if (genericLeaf) {
            NewClass(chir, "Leaf", true, true).AddImplementedInterfaceTy(chir.GetClassTy(above[0], none))
        }
        let context = NewContext(chir, OutputMode.EXECUTABLE)
        try {
            for (def in all) {
                // The leaf is below every interface except its parent's sibling.
                let expected = genericLeaf && def != above[1]
                @Expect(context.NeedOuterTypeInfo(def.GetType().getOrThrow()), expected)
            }
        } finally {
            context.Clear()
        }
    }

    @TestCase
    public func sharedSubTypesAreVisitedOnce(): Unit {
        CheckLattice(false)
        CheckLattice(true)
    }

    @TestCase
    public func librariesAlwaysNeedOuterTypeInfo(): Unit {
        let chir = CGFixture("outer_type_info_library")
        let ty = NewClass(chir, "Sealed", true, false).GetType().getOrThrow()
        let library = NewContext(chir, OutputMode.STATIC_LIB)
        try { @Expect(library.NeedOuterTypeInfo(ty)) } finally { library.Clear() }
    }
}
