package cjcj::mangle

import cjcj::ast.*
import std.collection.*
import std.sync.Barrier
import std.unittest.*
import std.unittest.testmacro.*

foreign {
    func CJ_MCC_getTypeByQualifiedName(name: CString): CPointer<UInt8>
}

@C
private struct SlotTypeInfo {
    var name: CPointer<UInt8> = CPointer<UInt8>()
    var kind: UInt8 = 0
    var flags: UInt8 = 0
    var fieldCount: UInt16 = 0
    var size: UInt32 = 0
    var bitmap: UIntNative = 0
}

public struct SlotReferenceControl {
    let payload: Array<UInt8> = [1]
}

private func SlotMetadata(name: String): SlotTypeInfo {
    var result = SlotTypeInfo()
    try (qualified = unsafe { LibC.mallocCString(name) }.asResource()) {
        let ptr = unsafe { CJ_MCC_getTypeByQualifiedName(qualified.value) }
        if (ptr.isNull()) { throw IllegalStateException("missing TypeInfo for " + name) }
        result = unsafe { CPointer<SlotTypeInfo>(ptr).read() }
    }
    return result
}

@Test
class ManglerContextTest {
    @TestCase
    func RuntimeLayout(): Unit {
        let empty = UIntNative(1) << (sizeOf<UIntNative>() * 8 - 1)
        for (name in ["MangleEntrySlot"]) {
            let ti = SlotMetadata("cjcj/mangle:" + name)
            println("${name} size=${ti.size} bitmap=${ti.bitmap}")
            @Expect(ti.bitmap, empty)
        }
        let control = Array<SlotReferenceControl>(1, repeat: SlotReferenceControl())
        @Expect(control[0].payload[0], 1u8)
        let bitmap = SlotMetadata("cjcj/mangle$test:SlotReferenceControl").bitmap
        println("SlotReferenceControl bitmap=${bitmap}")
        @Expect(bitmap != empty)
    }

    private func Wildcard(): VarWithPatternDecl {
        let decl = VarWithPatternDecl()
        decl.irrefutablePattern = WildcardPattern()
        return decl
    }

    private func Extension(): ExtendDecl {
        let decl = ExtendDecl()
        let ty = PrimitiveType("Int64")
        ty.SetTy(Ty(TypeKind.TYPE_INT64))
        decl.extendedType = ty
        return decl
    }

    @TestCase
    func FileGroupsAndLaterSameNamedExtends(): Unit {
        let ctx = ManglerContext()
        let pkg = Package("multi")
        let files = Array<File>(3, { i =>
            let file = File()
            file.fileName = if (i == 1) { "different.cj" } else { "same.cj" }
            file.fileHash = UInt64(i + 1)
            file.curPackage = pkg
            pkg.files.add(file)
            file
        })
        let first = Wildcard()
        let second = Wildcard()
        let a = Extension()
        let b = Extension()
        let later = Extension()
        for (file in files) {
            ctx.SaveGlobalWildcardVar(file, first)
            ctx.SaveExtend2CurFile(file, a)
        }
        ctx.SaveGlobalWildcardVar(files[0], second)
        ctx.SaveExtend2CurFile(files[2], later)
        ctx.SaveExtend2CurFile(files[0], b)
        @Expect(ctx.GetIndexOfGlobalWildcardVar(files[0], second).getOrThrow(), 1)
        @Expect(ctx.GetIndexOfGlobalWildcardVar(files[2], second).isNone())
        @Expect(ctx.GetIndexOfExtend(files[0], b).getOrThrow(), 3)
        @Expect(ctx.GetIndexOfExtend(files[1], a).getOrThrow(), 0)
        @Expect(ctx.GetIndexOfExtend(files[2], later).getOrThrow(), 1)

        let wildcards: HashMap<Node, ArrayList<VarWithPatternDecl>> = ctx.file2GlobalWildcardVar
        wildcards[files[0]].remove(at: 0)
        @Expect(ctx.GetIndexOfGlobalWildcardVar(files[0], second).getOrThrow(), 0)
        ctx.SaveGlobalWildcardVar(files[0], first)
        @Expect(refEq(wildcards[files[0]][1], first))
        let name = a.extendedType.getOrThrow().GetTy().getOrThrow().String()
        ctx.file2ExtendDecl[files[2]][name].clear()
        @Expect(ctx.GetIndexOfExtend(files[0], b).getOrThrow(), 1)
    }

    @TestCase
    func frozenIndexPreservesOrdinalsAndRejectsFurtherSaves(): Unit {
        let ctx = ManglerContext()
        let (first, last) = SameNamedFiles()
        first.fileHash = 1
        let wildcard = Wildcard()
        let a = Extension()
        let b = Extension()
        ctx.SaveGlobalWildcardVar(first, wildcard)
        ctx.SaveExtend2CurFile(first, a)
        ctx.SaveExtend2CurFile(last, b)
        ctx.Freeze()
        @Expect(ctx.GetIndexOfGlobalWildcardVar(first, wildcard), Some(0))
        @Expect(ctx.GetIndexOfExtend(first, a), Some(1))
        @Expect(ctx.GetIndexOfExtend(last, b), Some(0))
        @ExpectThrows[IllegalStateException](ctx.SaveGlobalWildcardVar(first, Wildcard()))
    }

    private func SameNamedFiles(): (File, File) {
        let pkg = Package("shared")
        let first = File()
        let later = File()
        for (file in [first, later]) {
            file.fileName = "shared.cj"
            file.curPackage = pkg
            pkg.files.add(file)
        }
        return (first, later)
    }

    @TestCase
    func ParallelMissingExtendKeepsFlatIndex(): Unit {
        let ctx = ManglerContext()
        let (first, later) = SameNamedFiles()
        let decl = Extension()
        let other = Extension()
        let absent = File()
        ctx.SaveExtend2CurFile(first, decl)
        ctx.SaveExtend2CurFile(later, other)
        let start = Barrier(8)
        let workers = Array<Future<Bool>>(8, { i =>
            spawn {
                start.wait()
                var ok = true
                for (_ in 0..64) {
                    if (i % 2 == 0) {
                        try {
                            let _ = ctx.GetIndexOfExtend(absent, decl)
                            ok = false
                        } catch (e: NoneValueException) {
                            ok = ok && e.message == "Value does not exist."
                        }
                    } else {
                        ok = ok && ctx.GetIndexOfExtend(first, decl).getOrThrow() == 1 &&
                            ctx.GetIndexOfExtend(later, decl).isNone()
                    }
                }
                ok
            }
        })
        for (worker in workers) { @Expect(worker.get()) }
        @Expect(!ctx.HasExtendMap())
    }

    @TestCase
    func ConcurrentExtendLookupAndSaveNeverReturnsImpossibleNone(): Unit {
        let file = File()
        let target = Extension()
        for (round in 0..1024) {
            let ctx = ManglerContext()
            if (round % 2 == 1) { let _ = ctx.file2ExtendDecl }
            let start = Barrier(8)
            let workers = Array<Future<Bool>>(8, { i =>
                spawn {
                    start.wait()
                    if (i == round % 8) {
                        ctx.SaveExtend2CurFile(file, target)
                        true
                    } else {
                        try {
                            ctx.GetIndexOfExtend(file, target) == Some(0)
                        } catch (_: NoneValueException) {
                            true
                        }
                    }
                }
            })
            for (worker in workers) { @Assert(worker.get()) }
            @Assert(ctx.GetIndexOfExtend(file, target), Some(0))
        }
    }

    @TestCase
    func InterleavedSavesAgreeWithRetainedMaps(): Unit {
        for (_ in 0..16) {
            let ctx = ManglerContext()
            let (first, later) = SameNamedFiles()
            first.fileHash = 1
            let decls = Array<ExtendDecl>(48, { _ => Extension() })
            let wildcards = Array<VarWithPatternDecl>(48, { _ => Wildcard() })
            let name = decls[0].extendedType.getOrThrow().GetTy().getOrThrow().String()
            ctx.SaveExtend2CurFile(first, decls[0])
            ctx.SaveExtend2CurFile(later, decls[0])
            ctx.SaveGlobalWildcardVar(first, wildcards[0])
            let start = Barrier(2)
            let saver = spawn {
                start.wait()
                for (i in 1..decls.size - 1) {
                    ctx.SaveExtend2CurFile(later, decls[i])
                    ctx.SaveGlobalWildcardVar(first, wildcards[i])
                }
            }
            start.wait()
            let named = ctx.file2ExtendDecl
            let plain = ctx.file2GlobalWildcardVar
            saver.get()
            let last = decls.size - 1
            ctx.SaveExtend2CurFile(later, decls[last])
            ctx.SaveGlobalWildcardVar(first, wildcards[last])
            @Assert(named[later][name].size, decls.size)
            @Assert(plain[first].size, wildcards.size)
            for (i in 0..decls.size) {
                @Expect(refEq(named[later][name][i], decls[i]))
                @Expect(ctx.GetIndexOfExtend(later, decls[i]).getOrThrow(), i)
                @Expect(refEq(plain[first][i], wildcards[i]))
                @Expect(ctx.GetIndexOfGlobalWildcardVar(first, wildcards[i]).getOrThrow(), i)
            }
            @Expect(ctx.GetIndexOfExtend(first, decls[0]).getOrThrow(), named[later][name].size)
        }
    }

    @TestCase
    func FailedExtendSaveKeepsEmptyFileEntry(): Unit {
        let ctx = ManglerContext()
        let file = File()
        var threw = false
        try { ctx.SaveExtend2CurFile(file, ExtendDecl()) } catch (_: NoneValueException) { threw = true }
        @Assert(threw)
        @Expect(ctx.file2ExtendDecl[file].isEmpty())
    }

    @TestCase
    func ScopeBucketsGrowWithoutChangingOrdinals(): Unit {
        let ctx = ManglerContext()
        let first = Wildcard()
        let second = Wildcard()
        let files = Array<File>(65, { i =>
            let file = File()
            file.fileHash = UInt64(i + 1)
            ctx.SaveGlobalWildcardVar(file, first)
            file
        })
        for (file in files) { ctx.SaveGlobalWildcardVar(file, second) }
        for (file in files) {
            @Expect(ctx.GetIndexOfGlobalWildcardVar(file, first).getOrThrow(), 0)
            @Expect(ctx.GetIndexOfGlobalWildcardVar(file, second).getOrThrow(), 1)
        }
    }

    private func LocalFunction(name: String, pkg: Package, outer: Option<Decl>): FuncDecl {
        let decl = FuncDecl()
        decl.identifier = SrcIdentifier(name)
        decl.fullPackageName = pkg.fullPackageName
        decl.outerDecl = outer
        decl.curFile = pkg.files[0]
        let functionType = FuncTy([], Ty(TypeKind.TYPE_INT64))
        decl.SetTy(functionType)
        let body = FuncBody()
        body.body = Block()
        body.paramLists.add(FuncParamList())
        body.SetTy(functionType)
        decl.funcBody = body
        return decl
    }

    @TestCase
    func NestedBodiesKeepLegacyMangledOrdinals(): Unit {
        let pkg = Package("nested")
        let file = File()
        pkg.files.add(file)
        file.curPackage = pkg
        let root = LocalFunction("root", pkg, None)
        root.EnableAttr(Attribute.GLOBAL)
        file.decls.add(root)
        let first = LocalFunction("same", pkg, root)
        let inner = LocalFunction("same", pkg, first)
        let lambda = LambdaExpr()
        let lambdaBody = FuncBody()
        lambdaBody.body = Block()
        lambdaBody.paramLists.add(FuncParamList())
        lambda.funcBody = lambdaBody
        let inLambda = LocalFunction("same", pkg, root)
        let last = LocalFunction("same", pkg, root)
        first.funcBody.getOrThrow().body.getOrThrow().body.add(inner)
        lambdaBody.body.getOrThrow().body.add(inLambda)
        let block = root.funcBody.getOrThrow().body.getOrThrow()
        let nodes: Array<Node> = [first, lambda, last, lambda]
        for (node in nodes) { block.body.add(node) }

        let mangler = BaseMangler()
        let ctx = mangler.PrepareContextForPackage(pkg)
        mangler.CollectLocalDecls(ctx, pkg)
        let indexed = ctx.node2LocalFunc[root.funcBody.getOrThrow()]["same"]
        let reference = ArrayList<FuncDecl>()
        Walker(root.funcBody.getOrThrow(), localVisits: true, visitPre: { node: Node =>
            if (let Some(fn) <- (node as FuncDecl)) { reference.add(fn) }
            VisitAction.WALK_CHILDREN
        }).Walk()
        @Assert(indexed.size, 4)
        @Assert(reference.size, indexed.size)
        for (i in 0..reference.size) { @Expect(refEq(indexed[i], reference[i])) }
        @Expect(ctx.GetIndexOfFunc(first, inner).getOrThrow(), 0)
        @Expect(ctx.GetIndexOfFunc(lambda, inLambda).getOrThrow(), 0)

        let names = ArrayList<String>()
        for (decl in reference) { names.add(mangler.Mangle(decl)) }
        ctx.node2LocalFunc[root.funcBody.getOrThrow()]["same"] = reference
        for (i in 0..reference.size) { @Expect(mangler.Mangle(reference[i]), names[i]) }
        @Expect(names[0] != names[3])
        let lambdaPrefix = ArrayList<Node>([root])
        let lambdaName = CJMangledCompression("_CN6nested4rootHvEL" + DecimalToManglingNumber("0") + "E")
        @Expect(mangler.MangleLambda(lambda, lambdaPrefix), lambdaName)
    }

    @TestCase
    func LocalOrderNamesScopesAndAnnotationOffset(): Unit {
        let ctx = ManglerContext()
        let outer = FuncDecl()
        let body = FuncBody()
        let block = Block()
        body.body = block
        outer.funcBody = body
        let a = VarDecl()
        a.identifier = SrcIdentifier("x")
        let b = VarDecl()
        b.identifier = SrcIdentifier("x")
        let other = VarDecl()
        other.identifier = SrcIdentifier("y")
        let f = FuncDecl()
        f.identifier = SrcIdentifier("nested")
        f.funcBody = FuncBody()
        let g = FuncDecl()
        g.identifier = SrcIdentifier("nested")
        g.funcBody = FuncBody()
        let w = Wildcard()
        let w2 = Wildcard()
        let lambda = LambdaExpr()
        lambda.funcBody = FuncBody()
        let nodes: Array<Node> = [a, w, f, other, lambda, g, w2, b]
        for (node in nodes) { block.body.add(node) }
        let annotation = ArrayLit()
        let extra = LambdaExpr()
        extra.funcBody = FuncBody()
        annotation.children.add(extra)
        outer.annotationsArray = annotation
        ctx.SaveVar2CurDecl(outer)
        ctx.SaveFunc2CurDecl(outer)
        ctx.SaveLocalWildcardVar2Decl(outer)
        ctx.SaveLambda2CurDecl(outer)
        @Expect(ctx.GetIndexOfVar(outer, b).getOrThrow(), 1)
        @Expect(ctx.GetIndexOfVar(outer, other).getOrThrow(), 0)
        @Expect(ctx.GetIndexOfFunc(outer, g).getOrThrow(), 1)
        @Expect(ctx.GetIndexOfLocalWildcardVar(outer, w2).getOrThrow(), 1)
        @Expect(ctx.GetIndexOfLambda(outer, extra).getOrThrow(), 1)
        let pkg = Package("locals")
        let file = File()
        pkg.files.add(file)
        file.decls.add(outer)
        let mangler = BaseMangler()
        for (localVisits in [false, true]) {
            let combined = mangler.PrepareContextForPackage(pkg, localVisits: localVisits)
            mangler.CollectLocalDecls(combined, pkg)
            @Expect(combined.GetIndexOfVar(outer, b), Some(1))
            @Expect(combined.GetIndexOfVar(outer, other), Some(0))
            @Expect(combined.GetIndexOfLocalWildcardVar(outer, w2), Some(1))
            @Expect(combined.GetIndexOfLambda(outer, extra), 1)
        }
        let unrelated = FuncDecl()
        unrelated.funcBody = FuncBody()
        @Expect(ctx.GetIndexOfVar(unrelated, b).isNone())
        ctx.node2LocalVar[body]["x"].remove(at: 0)
        ctx.node2LocalFunc[body]["nested"].remove(at: 0)
        ctx.node2LocalWildcardVar[body].remove(at: 0)
        ctx.node2Lambda[body].clear()
        @Expect(ctx.GetIndexOfVar(outer, b).getOrThrow(), 0)
        @Expect(ctx.GetIndexOfFunc(outer, g).getOrThrow(), 0)
        @Expect(ctx.GetIndexOfLocalWildcardVar(outer, w2).getOrThrow(), 0)
        @Expect(ctx.GetIndexOfLambda(outer, extra).getOrThrow(), 0)
    }
}
