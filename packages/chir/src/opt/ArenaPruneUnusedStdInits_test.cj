package cjcj::chir.opt

import cjcj::chir.*
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
public class ArenaPruneUnusedStdInitsTest {
    private func DeclareStdInit(f: OptPackageFixture, pkgName: String, suffix: String): FuncId {
        let sig = f.types.GetFuncTy([], f.types.GetUnitTy())
        var row = FuncSlot()
        let name = "@_CGP_" + pkgName.replace(".", "_") + "_" + suffix
        row.name = f.types.strings.Intern(name)
        row.sourceName = row.name
        row.packageName = f.types.strings.Intern(pkgName)
        row.signature = sig
        row.kind = UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT))
        row.attrBits = ArenaAttr(Attribute.IMPORTED) | ArenaAttr(Attribute.INITIALIZER) | ArenaAttr(Attribute.PUBLIC)
        return f.types.AddFunction(row)
    }

    private func DeclareImportedFunc(f: OptPackageFixture, pkgName: String, name: String,
        foreignFunc!: Bool = false): FuncId {
        let sig = f.types.GetFuncTy([], f.types.GetUnitTy())
        var row = FuncSlot()
        row.name = f.types.strings.Intern("@" + name)
        row.sourceName = f.types.strings.Intern(name)
        row.packageName = f.types.strings.Intern(pkgName)
        row.signature = sig
        row.attrBits = ArenaAttr(Attribute.IMPORTED) | (if (foreignFunc) { ArenaAttr(Attribute.FOREIGN) } else { 0u64 })
        return f.types.AddFunction(row)
    }

    private func CountCalls(body: ChirFuncArena, callee: FuncId): Int64 {
        var count: Int64 = 0
        for (e in 0..body.ExprCount()) {
            if (body.IsDeleted(e)) { continue }
            if (ArenaExprKind(body.ReadExpr(e).kind) != ExprKind.APPLY) { continue }
            if (body.OperandCount(e) > 0) {
                let opId = body.Operand(e, 0)
                if (ArenaValueTag(opId) == ARENA_FUNCTION && body.ReadValue(opId).meta == callee) { count++ }
            }
        }
        return count
    }

    @TestCase
    public func prunesUnusedPureStdInitsAndSyncsDependentInitPackages(): Unit {
        let f = OptPackageFixture()
        let importsInit = f.Fn("imports_init", kind: FuncKind.GLOBALVAR_INIT)
        let litImportsInit = f.Fn("lit_imports_init", kind: FuncKind.GLOBALVAR_INIT)
        f.pkg.importsInitFunc = importsInit.id
        f.pkg.literalImportsInitFunc = litImportsInit.id

        let coreInit = DeclareStdInit(f, "std.core", "ii")
        let regexInit = DeclareStdInit(f, "std.regex", "ii")
        let regexLitInit = DeclareStdInit(f, "std.regex", "il")
        let convertInit = DeclareStdInit(f, "std.convert", "ii")
        let mathInit = DeclareStdInit(f, "std.math", "ii")
        let fsInit = DeclareStdInit(f, "std.fs", "ii")
        let runtimeInit = DeclareStdInit(f, "std.runtime", "ii")
        let derivingInit = DeclareStdInit(f, "std.deriving", "ii")
        let userPkgInit = DeclareStdInit(f, "my.user.pkg", "ii")

        for (dep in [coreInit, regexInit, convertInit, mathInit, fsInit, runtimeInit, derivingInit, userPkgInit]) {
            importsInit.Apply(importsInit.entry, dep)
        }
        importsInit.Exit(importsInit.entry)
        litImportsInit.Apply(litImportsInit.entry, regexLitInit)
        litImportsInit.Exit(litImportsInit.entry)

        f.pkg.dependentInitPackages.add(("std.core", coreInit))
        f.pkg.dependentInitPackages.add(("std.regex", regexInit))
        f.pkg.dependentInitPackages.add(("std.convert", convertInit))
        f.pkg.dependentInitPackages.add(("std.math", mathInit))
        f.pkg.dependentInitPackages.add(("std.fs", fsInit))
        f.pkg.dependentInitPackages.add(("std.runtime", runtimeInit))
        f.pkg.dependentInitPackages.add(("std.deriving", derivingInit))
        f.pkg.dependentInitPackages.add(("my.user.pkg", userPkgInit))

        // Main calls a regular std.math function and a foreign func declared in std.fs.
        let mathSin = DeclareImportedFunc(f, "std.math", "sin")
        let fsFfi = DeclareImportedFunc(f, "std.fs", "CJ_FS_PathSize", foreignFunc: true)
        let mainFn = f.Fn("main", kind: FuncKind.MAIN_ENTRY)
        mainFn.Apply(mainFn.entry, mathSin)
        mainFn.Apply(mainFn.entry, fsFfi)
        mainFn.Exit(mainFn.entry)

        let pruned = ArenaPruneUnusedStdInits.RunOnPackage(f.pkg)
        // Pruned: regexInit, regexLitInit, convertInit (3 calls).
        @Expect(pruned, 3)
        let impBody = f.pkg.GetBody(importsInit.id).getOrThrow()
        let litBody = f.pkg.GetBody(litImportsInit.id).getOrThrow()
        @Expect(CountCalls(impBody, regexInit), 0)
        @Expect(CountCalls(litBody, regexLitInit), 0)
        @Expect(CountCalls(impBody, convertInit), 0)
        @Expect(CountCalls(impBody, coreInit), 1)
        @Expect(CountCalls(impBody, mathInit), 1)
        @Expect(CountCalls(impBody, fsInit), 1)
        @Expect(CountCalls(impBody, runtimeInit), 1)
        @Expect(CountCalls(impBody, derivingInit), 1)
        @Expect(CountCalls(impBody, userPkgInit), 1)

        // dependentInitPackages must also drop std.regex and std.convert while keeping the rest.
        let remainingDeps = HashSet<String>()
        for ((depPkg, _) in f.pkg.dependentInitPackages) { remainingDeps.add(depPkg) }
        @Expect(remainingDeps.contains("std.regex"), false)
        @Expect(remainingDeps.contains("std.convert"), false)
        @Expect(remainingDeps.contains("std.core"), true)
        @Expect(remainingDeps.contains("std.math"), true)
        @Expect(remainingDeps.contains("std.fs"), true)
        @Expect(remainingDeps.contains("std.runtime"), true)
        @Expect(remainingDeps.contains("std.deriving"), true)
        @Expect(remainingDeps.contains("my.user.pkg"), true)
    }

    @TestCase
    public func preservesStdInitWhenReferencedByTypeAndAbortsWhenReflectUsed(): Unit {
        let f = OptPackageFixture()
        let importsInit = f.Fn("imports_init", kind: FuncKind.GLOBALVAR_INIT)
        f.pkg.importsInitFunc = importsInit.id
        let regexInit = DeclareStdInit(f, "std.regex", "ii")
        let convertInit = DeclareStdInit(f, "std.convert", "ii")
        importsInit.Apply(importsInit.entry, regexInit)
        importsInit.Apply(importsInit.entry, convertInit)
        importsInit.Exit(importsInit.entry)

        // Create a class definition belonging to std.regex and reference it in a live global.
        var regexDef = DefSlot()
        regexDef.kind = 2
        regexDef.packageName = f.types.strings.Intern("std.regex")
        regexDef.name = f.types.strings.Intern("Regex")
        regexDef.sourceName = regexDef.name
        let regexDefId = f.types.ReserveDefinition(regexDef)
        let regexTy = f.types.GetClassTy(regexDefId, [])
        regexDef.typeId = regexTy
        f.types.SetDefinition(regexDefId, regexDef)
        var gv = GlobalSlot()
        gv.name = f.types.strings.Intern("@g_regex")
        gv.packageName = f.types.strings.Intern(f.pkg.name)
        gv.typeId = f.types.GetRefTy(regexTy)
        f.pkg.globals.add(f.types.AddGlobal(gv))

        let pruned1 = ArenaPruneUnusedStdInits.RunOnPackage(f.pkg)
        @Expect(pruned1, 1)
        let impBody = f.pkg.GetBody(importsInit.id).getOrThrow()
        @Expect(CountCalls(impBody, regexInit), 1)
        @Expect(CountCalls(impBody, convertInit), 0)

        // Now verify std.reflect guard aborts pruning completely.
        let f2 = OptPackageFixture()
        let imp2 = f2.Fn("imports_init", kind: FuncKind.GLOBALVAR_INIT)
        f2.pkg.importsInitFunc = imp2.id
        let regexInit2 = DeclareStdInit(f2, "std.regex", "ii")
        let reflectInit2 = DeclareStdInit(f2, "std.reflect", "ii")
        imp2.Apply(imp2.entry, regexInit2)
        imp2.Apply(imp2.entry, reflectInit2)
        imp2.Exit(imp2.entry)
        let reflectCall = DeclareImportedFunc(f2, "std.reflect", "PackageInfo_get")
        let entry2 = f2.Fn("main", kind: FuncKind.MAIN_ENTRY)
        entry2.Apply(entry2.entry, reflectCall)
        entry2.Exit(entry2.entry)

        let pruned2 = ArenaPruneUnusedStdInits.RunOnPackage(f2.pkg)
        @Expect(pruned2, 0)
        @Expect(CountCalls(f2.pkg.GetBody(imp2.id).getOrThrow(), regexInit2), 1)
        @Expect(CountCalls(f2.pkg.GetBody(imp2.id).getOrThrow(), reflectInit2), 1)
    }

    @TestCase
    public func preservesStdInitReferencedByCatchTypesAndIntrinsicTypeArgs(): Unit {
        let f = OptPackageFixture()
        let importsInit = f.Fn("imports_init", kind: FuncKind.GLOBALVAR_INIT)
        f.pkg.importsInitFunc = importsInit.id
        let fsInit = DeclareStdInit(f, "std.fs", "ii")
        let mathInit = DeclareStdInit(f, "std.math", "ii")
        let convertInit = DeclareStdInit(f, "std.convert", "ii")
        importsInit.Apply(importsInit.entry, fsInit)
        importsInit.Apply(importsInit.entry, mathInit)
        importsInit.Apply(importsInit.entry, convertInit)
        importsInit.Exit(importsInit.entry)

        // std.fs.FSException only appears in a landing-pad block's CatchTypes.
        var fsExcDef = DefSlot()
        fsExcDef.kind = 2
        fsExcDef.packageName = f.types.strings.Intern("std.fs")
        fsExcDef.name = f.types.strings.Intern("FSException")
        fsExcDef.sourceName = fsExcDef.name
        let fsExcDefId = f.types.ReserveDefinition(fsExcDef)
        let fsExcTy = f.types.GetClassTy(fsExcDefId, [])
        fsExcDef.typeId = fsExcTy
        f.types.SetDefinition(fsExcDefId, fsExcDef)

        // std.math.Vec only appears as an ExprKind.INTRINSIC instantiated type argument.
        var mathVecDef = DefSlot()
        mathVecDef.kind = 1
        mathVecDef.packageName = f.types.strings.Intern("std.math")
        mathVecDef.name = f.types.strings.Intern("Vec")
        mathVecDef.sourceName = mathVecDef.name
        let mathVecDefId = f.types.ReserveDefinition(mathVecDef)
        let mathVecTy = f.types.GetStructTy(mathVecDefId, [])
        mathVecDef.typeId = mathVecTy
        f.types.SetDefinition(mathVecDefId, mathVecDef)

        let mainFn = f.Fn("main", kind: FuncKind.MAIN_ENTRY)
        let landingPad = mainFn.Block()
        mainFn.body.SetCatchTypes(landingPad, [f.types.GetRefTy(fsExcTy)], landingPad: true)
        mainFn.Exit(landingPad)
        let res = mainFn.body.CreateValue(ARENA_LOCAL, f.types.GetInt64Ty())
        let _ = mainFn.body.AppendExpr(mainFn.entry, ExprKind.INTRINSIC, [], result: res,
            payload: [mainFn.body.StoreIds([mathVecTy]).Pack(), UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.SIZE_OF))])
        mainFn.Exit(mainFn.entry)

        let pruned = ArenaPruneUnusedStdInits.RunOnPackage(f.pkg)
        @Expect(pruned, 1)
        let impBody = f.pkg.GetBody(importsInit.id).getOrThrow()
        @Expect(CountCalls(impBody, fsInit), 1)
        @Expect(CountCalls(impBody, mathInit), 1)
        @Expect(CountCalls(impBody, convertInit), 0)
    }
}
