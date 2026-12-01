package cjcj::mangle

import cjcj::ast.*
import std.collection.*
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
        let g = FuncDecl()
        g.identifier = SrcIdentifier("nested")
        let w = Wildcard()
        let w2 = Wildcard()
        let lambda = LambdaExpr()
        let nodes: Array<Node> = [a, w, f, other, lambda, g, w2, b]
        for (node in nodes) { block.body.add(node) }
        let annotation = ArrayLit()
        let extra = LambdaExpr()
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
