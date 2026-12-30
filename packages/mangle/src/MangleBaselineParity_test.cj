package cjcj::mangle

import cjcj::ast.*
import std.collection.*
import std.sync.Barrier
import std.unittest.*
import std.unittest.testmacro.*

// Declarations covering generic / nested / extension / std / non-std shapes. Nothing here ever
// assigns `mangledName`, so every Mangle call recomputes the name instead of taking the
// already-mangled early return.
private class BaselineParityFixture {
    let labels = ArrayList<String>()
    let decls = ArrayList<Decl>()
    let prefixes = ArrayList<Option<ArrayList<Node>>>()

    func add(label: String, decl: Decl): Unit {
        labels.add(label)
        decls.add(decl)
        prefixes.add(None)
    }

    func addWithPrefix(label: String, decl: Decl, prefix: Array<Node>): Unit {
        let nodes = ArrayList<Node>()
        for (node in prefix) {
            nodes.add(node)
        }
        labels.add(label)
        decls.add(decl)
        prefixes.add(Some(nodes))
    }

    func mangleAll(mangler: BaseMangler): ArrayList<String> {
        let names = ArrayList<String>()
        for (index in 0..decls.size) {
            let name = try {
                match (prefixes[index]) {
                    case Some(prefix) => mangler.Mangle(decls[index], prefix)
                    case None => mangler.Mangle(decls[index])
                }
            } catch (e: Exception) {
                "ERR:" + e.message
            }
            names.add(name)
        }
        return names
    }
}

private func baselineParityFunc(name: String, pkgName: String, file: File, outer: Option<Decl>,
    paramTys: Array<Ty>, generic!: Option<Generic> = None): FuncDecl {
    let decl = FuncDecl()
    decl.identifier = SrcIdentifier(name)
    decl.fullPackageName = pkgName
    decl.outerDecl = outer
    decl.curFile = file
    let functionType = FuncTy(paramTys, Ty(TypeKind.TYPE_UNIT))
    decl.SetTy(functionType)
    let body = FuncBody()
    body.body = Block()
    let paramList = FuncParamList()
    for (index in 0..paramTys.size) {
        let param = FuncParam()
        param.identifier = SrcIdentifier("arg${index}")
        param.fullPackageName = pkgName
        param.curFile = file
        param.outerDecl = decl
        param.SetTy(paramTys[index])
        paramList.params.add(param)
    }
    body.paramLists.add(paramList)
    body.generic = generic
    body.SetTy(functionType)
    decl.funcBody = body
    return decl
}

private func baselineParityVar(name: String, pkgName: String, file: File, outer: Option<Decl>, ty: Ty): VarDecl {
    let decl = VarDecl()
    decl.identifier = SrcIdentifier(name)
    decl.fullPackageName = pkgName
    decl.outerDecl = outer
    decl.curFile = file
    decl.SetTy(ty)
    return decl
}

private func baselineParityGenericParam(name: String, pkgName: String, file: File, outer: Decl): GenericParamDecl {
    let parameter = GenericParamDecl()
    parameter.identifier = SrcIdentifier(name)
    parameter.fullPackageName = pkgName
    parameter.outerDecl = outer
    parameter.curFile = file
    parameter.SetTy(GenericsTy(name, parameter))
    return parameter
}

private func BuildBaselineParityFixture(): BaselineParityFixture {
    let fixture = BaselineParityFixture()
    let appPkg = "demo::app.core"
    let stdPkg = "std.collection"
    let plainPkg = "plain"
    let appFile = File()
    appFile.fileName = "core_main.cj"
    let stdFile = File()
    stdFile.fileName = "array_list.cj"
    let int64Ty = Ty(TypeKind.TYPE_INT64)
    let boolTy = Ty(TypeKind.TYPE_BOOLEAN)

    // Non-generic struct in an organization-qualified (non-std) package.
    let point = StructDecl()
    point.identifier = SrcIdentifier("Point")
    point.fullPackageName = appPkg
    point.curFile = appFile
    point.EnableAttr(Attribute.GLOBAL)
    let pointTy = StructTy("Point", point, Array<Ty>())
    point.SetTy(pointTy)
    fixture.add("struct", point)

    // Generic class in a std package (two-letter std short code) with one type parameter.
    let box = ClassDecl()
    box.identifier = SrcIdentifier("Box")
    box.fullPackageName = stdPkg
    box.curFile = stdFile
    box.EnableAttr(Attribute.GLOBAL)
    box.EnableAttr(Attribute.GENERIC)
    let boxParam = baselineParityGenericParam("T", stdPkg, stdFile, box)
    let boxGeneric = Generic()
    boxGeneric.typeParameters.add(boxParam)
    box.generic = boxGeneric
    let boxParamTy = boxParam.GetTy().getOrThrow()
    let boxTy = ClassTy("Box", box, [boxParamTy])
    box.SetTy(boxTy)
    fixture.add("generic class", box)
    fixture.add("generic param", boxParam)

    // Enum in a package without organization.
    let color = EnumDecl()
    color.identifier = SrcIdentifier("Color")
    color.fullPackageName = plainPkg
    color.curFile = appFile
    color.EnableAttr(Attribute.GLOBAL)
    let colorTy = EnumTy("Color", color, Array<Ty>())
    color.SetTy(colorTy)
    fixture.add("enum", color)

    let boxOfPoint = ClassTy("Box", box, [pointTy])
    let tupleTy = TupleTy([int64Ty, pointTy, colorTy])
    let callbackTy = FuncTy([int64Ty, boxOfPoint], boolTy)

    // Globals.
    let counter = baselineParityVar("counter", appPkg, appFile, None, int64Ty)
    counter.EnableAttr(Attribute.GLOBAL)
    fixture.add("global var", counter)
    let stdGlobal = baselineParityVar("defaultBox", stdPkg, stdFile, None, boxOfPoint)
    stdGlobal.EnableAttr(Attribute.GLOBAL)
    fixture.add("std global var", stdGlobal)
    let globalFunc = baselineParityFunc("compute", appPkg, appFile, None,
        [int64Ty, pointTy, boxOfPoint, tupleTy, callbackTy, colorTy, pointTy, boxOfPoint])
    globalFunc.EnableAttr(Attribute.GLOBAL)
    fixture.add("global func", globalFunc)
    let noArgFunc = baselineParityFunc("reset", plainPkg, appFile, None, Array<Ty>())
    noArgFunc.EnableAttr(Attribute.GLOBAL)
    fixture.add("global func without params", noArgFunc)
    let privateFunc = baselineParityFunc("hidden", appPkg, appFile, None, [boolTy])
    privateFunc.EnableAttr(Attribute.GLOBAL)
    privateFunc.EnableAttr(Attribute.PRIVATE)
    fixture.add("file private func", privateFunc)

    // Members of the non-generic struct.
    let field = baselineParityVar("x", appPkg, appFile, point, int64Ty)
    fixture.add("member var", field)
    let method = baselineParityFunc("distance", appPkg, appFile, point, [pointTy, int64Ty])
    fixture.add("member func", method)
    let ctor = baselineParityFunc("init", appPkg, appFile, point, [int64Ty, int64Ty])
    ctor.EnableAttr(Attribute.CONSTRUCTOR)
    fixture.add("constructor", ctor)
    let plus = baselineParityFunc("+", appPkg, appFile, point, [pointTy])
    plus.EnableAttr(Attribute.OPERATOR)
    fixture.add("operator", plus)
    let getter = baselineParityFunc("$sizeget", appPkg, appFile, point, Array<Ty>())
    fixture.add("prop getter", getter)
    let staticMethod = baselineParityFunc("origin", appPkg, appFile, point, Array<Ty>())
    staticMethod.EnableAttr(Attribute.STATIC)
    fixture.add("static member func", staticMethod)

    // Members of the generic std class: the receiver's type parameter is declared by the prefix
    // and referenced by the parameter list.
    let boxField = baselineParityVar("value", stdPkg, stdFile, box, boxParamTy)
    fixture.add("generic member var", boxField)
    let boxMethod = baselineParityFunc("put", stdPkg, stdFile, box, [boxParamTy, int64Ty, boxTy])
    fixture.add("generic member func", boxMethod)
    let mapGeneric = Generic()
    let mapFunc = baselineParityFunc("map", stdPkg, stdFile, box, Array<Ty>(), generic: mapGeneric)
    let mapParam = baselineParityGenericParam("U", stdPkg, stdFile, mapFunc)
    mapGeneric.typeParameters.add(mapParam)
    let mapParamTy = mapParam.GetTy().getOrThrow()
    let mapFuncGeneric = baselineParityFunc("map", stdPkg, stdFile, box, [mapParamTy, boxParamTy, pointTy],
        generic: mapGeneric)
    mapFuncGeneric.EnableAttr(Attribute.GENERIC)
    fixture.add("generic member generic func", mapFuncGeneric)

    // Locals nested in functions: the enclosing function's whole signature is part of the prefix.
    let localA = baselineParityVar("first", appPkg, appFile, method, int64Ty)
    let localB = baselineParityVar("second", appPkg, appFile, method, pointTy)
    let localC = baselineParityVar("third", appPkg, appFile, method, boxOfPoint)
    fixture.addWithPrefix("local var a", localA, [point, method])
    fixture.addWithPrefix("local var b", localB, [point, method])
    fixture.addWithPrefix("local var c", localC, [point, method])
    fixture.addWithPrefix("local in global func", baselineParityVar("tmp", appPkg, appFile, globalFunc, tupleTy),
        [globalFunc])
    fixture.addWithPrefix("local in generic member", baselineParityVar("slot", stdPkg, stdFile, boxMethod, boxParamTy),
        [box, boxMethod])
    fixture.addWithPrefix("local in generic func", baselineParityVar("item", stdPkg, stdFile, mapFuncGeneric, mapParamTy),
        [box, mapFuncGeneric])
    fixture.addWithPrefix("param of member func", method.funcBody.getOrThrow().paramLists[0].params[0],
        [point, method])

    // Extend members: public members use the extended type, private ones the extension entity.
    let extension = ExtendDecl()
    extension.fullPackageName = appPkg
    extension.curFile = appFile
    let extendedType = RefType()
    extendedType.SetTy(boxOfPoint)
    extension.extendedType = extendedType
    extension.SetTy(boxOfPoint)
    let extendPublic = baselineParityFunc("show", appPkg, appFile, extension, [int64Ty, pointTy])
    fixture.add("extension public member", extendPublic)
    let extendPrivate = baselineParityFunc("conceal", appPkg, appFile, extension, [int64Ty])
    extendPrivate.EnableAttr(Attribute.PRIVATE)
    fixture.add("extension private member", extendPrivate)
    fixture.addWithPrefix("local in extension member", baselineParityVar("acc", appPkg, appFile, extendPublic, boxOfPoint),
        [extension, extendPublic])
    return fixture
}

// Names produced by the mangler at base 8e5a9f1c07 for BuildBaselineParityFixture, in
// fixture order. "ERR:" entries record the exception message of a declaration the fixture cannot
// mangle (no prepared ManglerContext); the failure text is part of the pinned behaviour.
private let BASELINE_PARITY_GOLDEN: Array<(String, String)> = [
    ("struct", "_CN13demo:app.core5PointE"),
    ("generic class", "_CNac3BoxIG_E"),
    ("generic param", "_CNac3BoxIG_E1TE"),
    ("enum", "_CN5plain5ColorE"),
    ("global var", "_CN13demo:app.core7counterE"),
    ("std global var", "_CNac10defaultBoxE"),
    ("global func", "_CN13demo:app.core7computeHlRNY_5PointECNac3BoxIY2_ET2_lY2_NN5plain5ColorEEF0blY4_EY8_Y2_Y4_"),
    ("global func without params", "_CN5plain5resetHv"),
    ("file private func", "_CN13demo:app.coreUcore_main$6hiddenHb"),
    ("member var", "_CN13demo:app.core5Point1xE"),
    ("member func", "_CN13demo:app.core5Point8distanceHRNY_Y0_El"),
    ("constructor", "_CN13demo:app.core5Point6<init>Hll"),
    ("operator", "_CN13demo:app.core5PointplHRNY_Y0_E"),
    ("prop getter", "_CN13demo:app.core5Point4sizepgHv"),
    ("static member func", "_CN13demo:app.core5Point6originHv"),
    ("generic member var", "_CNac3BoxIG_E5valueE"),
    ("generic member func", "_CNac3BoxIG_E3putHG_lCNacY1_IG_E"),
    ("generic member generic func", "_CNac3BoxIG_E3mapIG0_HG0_G_RN13demo:app.core5PointE"),
    ("local var a", "_CN13demo:app.core5Point8distanceHRNY_Y0_ElE5firstE"),
    ("local var b", "_CN13demo:app.core5Point8distanceHRNY_Y0_ElE6secondE"),
    ("local var c", "_CN13demo:app.core5Point8distanceHRNY_Y0_ElE5thirdE"),
    ("local in global func", "_CN13demo:app.core7computeHlRNY_5PointECNac3BoxIY2_ET2_lY2_NN5plain5ColorEEF0blY4_EY8_Y2_Y4_E3tmpE"),
    ("local in generic member", "_CNac3BoxIG_E3putHG_lCNacY1_IG_EE4slotE"),
    ("local in generic func", "_CNac3BoxIG_E3mapIG0_HG0_G_RN13demo:app.core5PointEE4itemE"),
    ("param of member func", "_CN13demo:app.core5Point8distanceHRNY_Y0_ElE4arg0E"),
    ("extension public member", "_CN13demo:app.coreXCNac3BoxIRNY_5PointEE4showHlY4_"),
    ("extension private member", "ERR:Mangler context not prepared for package: demo::app.core"),
    ("local in extension member", "_CN13demo:app.coreXCNac3BoxIRNY_5PointEE4showHlY4_E3accE")
]

// Fixed copy of the full-package-name algorithm at base 8e5a9f1c07, kept outside BaseMangler so
// MangleFullPackageName is compared against a definition that later changes cannot move.
private func referenceFullPackageName(packageName: String): String {
    var orgName = ""
    var newPkgName = packageName
    if (let Some(pos) <- packageName.indexOf("::")) {
        orgName = packageName[0..pos + 1]
        if (packageName.size > pos + 2) {
            newPkgName = packageName[pos + 2..]
        } else {
            newPkgName = ""
        }
    }
    if (orgName.isEmpty()) {
        if (let Some(shortName) <- StdPackageMangle(newPkgName)) {
            return shortName
        }
    }
    return MangleName(orgName + newPkgName)
}

@Test
class MangleBaselineParityTest {
    @TestCase
    func FixtureNamesMatchBaselineGoldens(): Unit {
        let fixture = BuildBaselineParityFixture()
        let names = fixture.mangleAll(BaseMangler())
        @Assert(names.size, BASELINE_PARITY_GOLDEN.size)
        for (index in 0..names.size) {
            @Expect(fixture.labels[index], BASELINE_PARITY_GOLDEN[index][0])
            @Expect(names[index], BASELINE_PARITY_GOLDEN[index][1])
        }
    }

    @TestCase
    func WarmManglerRepeatsTheSameBytes(): Unit {
        // One long-lived mangler: a name must not depend on state left behind by earlier calls.
        let fixture = BuildBaselineParityFixture()
        let mangler = CHIRMangler(false)
        for (_ in 0..3) {
            let names = fixture.mangleAll(mangler)
            for (index in 0..names.size) {
                @Expect(names[index], BASELINE_PARITY_GOLDEN[index][1])
            }
        }
    }

    @TestCase
    func SharedManglerAcrossWorkersMatchesSerial(): Unit {
        // jobs=1: one mangler, one thread. jobs=N: the frontend hands the same mangler to every
        // worker, so N threads share one instance here as well.
        let fixture = BuildBaselineParityFixture()
        let serial = fixture.mangleAll(BaseMangler())
        let shared = BaseMangler()
        let workerCount = 8
        let start = Barrier(workerCount)
        let workers = Array<Future<Bool>>(workerCount, { _ =>
            spawn {
                start.wait()
                var ok = true
                for (_ in 0..40) {
                    let names = fixture.mangleAll(shared)
                    for (index in 0..names.size) {
                        ok = ok && names[index] == serial[index] && names[index] == BASELINE_PARITY_GOLDEN[index][1]
                    }
                }
                ok
            }
        })
        for (worker in workers) {
            @Expect(worker.get())
        }
    }

    @TestCase
    func FullPackageNameMatchesReferenceAlgorithm(): Unit {
        let packages = ["std.core", "std.collection", "std.collection.concurrent", "std.sync", "std.ad", "std.",
            "std", "stdx.net", "plain", "demo::app.core", "demo::std.core", "demo::", "::tail", "a::b::c",
            "default", "", "cjcj::mangle", "x"]
        let mangler = BaseMangler()
        for (_ in 0..3) {
            for (name in packages) {
                @Expect(mangler.MangleFullPackageName(name), referenceFullPackageName(name))
            }
        }
        // Many distinct names, then the first set again.
        for (index in 0..5000) {
            let name = "org${index % 7}::pkg${index}.sub"
            @Expect(mangler.MangleFullPackageName(name), referenceFullPackageName(name))
        }
        for (name in packages) {
            @Expect(mangler.MangleFullPackageName(name), referenceFullPackageName(name))
        }
    }

    @TestCase
    func FullPackageNameIsConsistentAcrossWorkers(): Unit {
        let mangler = BaseMangler()
        let workerCount = 8
        let start = Barrier(workerCount)
        let workers = Array<Future<Bool>>(workerCount, { worker =>
            spawn {
                start.wait()
                var ok = true
                for (index in 0..2000) {
                    let name = if (index % 3 == 0) { "std.collection" } else { "org${worker}::pkg${index % 97}" }
                    ok = ok && mangler.MangleFullPackageName(name) == referenceFullPackageName(name)
                }
                ok
            }
        })
        for (worker in workers) {
            @Expect(worker.get())
        }
    }

    @TestCase
    func CompressionKeepsStdAndOperatorCodes(): Unit {
        // Raw names whose components start with std short codes / operator codes / primitive pairs.
        @Expect(CJMangledCompression("_CNac3BoxIG_E3putHG_lCNac3BoxIG_E"), "_CNac3BoxIG_E3putHG_lCNacY1_IG_E")
        @Expect(CJMangledCompression("_CN13demo:app.core5PointplHRN13demo:app.core5PointE"),
            "_CN13demo:app.core5PointplHRNY_Y0_E")
        @Expect(CJMangledCompression("_CNac10defaultBoxE"), "_CNac10defaultBoxE")
        @Expect(CJMangledCompression("_CN13demo:app.core5Point6<init>Hll"), "_CN13demo:app.core5Point6<init>Hll")
    }

    @TestCase
    func OrgQualifiedStdPackageDoesNotCollideWithStd(): Unit {
        let mangler = BaseMangler()
        @Expect(mangler.MangleFullPackageName("std.math"), "bg")
        @Expect(mangler.MangleFullPackageName("acme::std.math"), "13acme:std.math")
        @Expect(mangler.MangleFullPackageName("std.core"), "at")
        @Expect(mangler.MangleFullPackageName("demo::std.core"), "13demo:std.core")
        @Expect(mangler.MangleFullPackageName("::std.core"), "9:std.core")
    }

    @TestCase
    func FileHash64Distinguishes32BitFnv1aColliders(): Unit {
        let firstHash = BaseMangler.HashToBase62("module_dsvremkf.cj")
        let secondHash = BaseMangler.HashToBase62("module_ugctxykg.cj")
        @Expect(firstHash.size, FILE_HASH_LEN)
        @Expect(secondHash.size, FILE_HASH_LEN)
        @Expect(firstHash != secondHash)

        let int64Ty = Ty(TypeKind.TYPE_INT64)
        let f1 = File()
        f1.fileName = "module_dsvremkf.cj"
        let f2 = File()
        f2.fileName = "module_ugctxykg.cj"
        let fn1 = baselineParityFunc("helper", "pkg", f1, None, [int64Ty])
        fn1.EnableAttr(Attribute.GLOBAL)
        fn1.EnableAttr(Attribute.PRIVATE)
        let fn2 = baselineParityFunc("helper", "pkg", f2, None, [int64Ty])
        fn2.EnableAttr(Attribute.GLOBAL)
        fn2.EnableAttr(Attribute.PRIVATE)
        let mangler = BaseMangler()
        @Expect(mangler.Mangle(fn1) != mangler.Mangle(fn2))
    }

    @TestCase
    func ByteCodeTablesMatchStringTables(): Unit {
        // Every two-byte ASCII code: the byte-level predicates used by the compressor must agree
        // with the string tables they replace.
        var checked = 0
        for (first in 1..128) {
            for (second in 1..128) {
                let code = String.fromUtf8([UInt8(first), UInt8(second)])
                @Assert(IsStdPackageMangleCodeBytes(UInt8(first), UInt8(second)), IsStdPackageMangleCode(code))
                @Assert(IsOperatorMangleCodeBytes(UInt8(first), UInt8(second)), IsOperatorMangleCode(code))
                checked++
            }
        }
        @Expect(checked, 127 * 127)
    }
}
