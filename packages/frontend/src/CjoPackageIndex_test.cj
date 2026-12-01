package cjcj::frontend

import cjcj::ast.*
import cjcj::option.OutputMode
import std.collection.*
import std.env.getVariable
import std.fs.Directory
import std.fs.File as SourceFile
import std.fs.removeIfExists
import std.unittest.*
import std.unittest.testmacro.*

foreign {
    func CJ_MCC_GetTypeByMangledName(name: CString): CPointer<CPointer<UInt8>>
}

// TypeInfo starts with its name pointer, type byte, flag byte and UInt16 field count.
// Read the same HAS_REF_FIELD bit that the runtime tests before tracing RawArray elements.
private func SlotLayout(name: String): (Bool, UInt16) {
    var result = (false, 0u16)
    try (cName = unsafe { LibC.mallocCString(name) }.asResource()) {
        let ti = unsafe { CJ_MCC_GetTypeByMangledName(cName.value) }
        if (ti.isNull()) { throw IllegalStateException("missing runtime TypeInfo for " + name) }
        unsafe {
            let header = CPointer<UInt8>(ti + 1)
            result = (((header + 1).read() & 1u8) != 0, CPointer<UInt16>(header + 2).read())
        }
    }
    return result
}

private func IndexCompiler(root: String, path: String, source: String): CompilerInstance {
    let invocation = CompilerInvocation()
    let opts = invocation.globalOptions
    opts.cangjieHome = getVariable("CANGJIE_HOME").getOrThrow()
    opts.executablePath = opts.cangjieHome + "/bin/cjc"
    opts.output = root + "/"
    opts.outputMode = OutputMode.STATIC_LIB
    opts.disableCodeGen = true
    opts.importPaths.add(root)
    opts.SetCompilationCachedPath()
    opts.UpdateCachedDirName("index")
    SourceFile.writeTo(root + "/" + path, source.toArray())
    opts.srcFiles.add(root + "/" + path)
    let instance = CompilerInstance(invocation, DiagnosticEngine())
    instance.buildTrie = false
    return instance
}

private class IndexFixture {
    let root = Directory.createTemp(".").toString()
    let producer: CompilerInstance
    let bytes: Array<UInt8>
    let exports = HashMap<String, HashMap<String, Decl>>()

    init() {
        producer = IndexCompiler(root, "lib.cj", """
            package indexed
            public func Az(x: Int64): Int64 { x }
            public func BY(x: Int64): Int64 { x }
            public func Az(x: Bool): Bool { x }
            public func unused(): Int64 { 77 }
            public class Left { public func swap(x: Right): Right { x } }
            public class Right { public func swap(x: Left): Left { x } }
            """)
        if (!producer.Compile(stage: CompileStage.MANGLING)) { throw IllegalStateException("fixture producer") }
        bytes = producer.ExportAST(false, producer.GetSourcePackages()[0])
    }

    func Loader(): CjoSignatureMaterializer {
        let core = producer.importManager.getOrThrow().GetPackage("std.core").getOrThrow()
        let dependencies = HashMap<String, PackageDecl>()
        dependencies["std.core"] = PackageDecl(core)
        let coreDecls = HashMap<String, Decl>()
        for (file in core.files) {
            for (decl in file.decls) { coreDecls[decl.exportId] = decl }
        }
        exports["std.core"] = coreDecls
        return CjoSignatureMaterializer("indexed", Package("indexed"), HashMap<UInt32, File>(),
            HashMap<UInt64, File>(), ArrayList<Package>([core]), dependencies, exports, producer.diag,
            producer.typeManager.getOrThrow().AsFaithfulSemaTypeManager(), importSrcCode: false)
    }

    func Close(): Unit { let _ = removeIfExists(root, recursive: true) }
}

@Test
class CjoPackageIndexTest {
    @TestCase
    func SlotHasOnlyPrimitiveFields(): Unit {
        let (hasRef, fields) = SlotLayout("cjcj/frontend:CjoDeclIndexSlot")
        @Expect(fields, 12u16)
        @Expect(!hasRef)
        @Expect(SlotLayout("cjcj/lex:Token")[0])
    }

    @TestCase
    func OneBasedWireBoundary(): Unit {
        let f = IndexFixture()
        try {
            let loader = f.Loader()
            @Assert(loader.LoadPackageDependencies(f.bytes))
            let index = loader.packageIndex.getOrThrow()
            @Expect(index.SlotForWire(0), ABSENT_CJO_SLOT)
            @Expect(index.SlotForWire(1), 0u32)
            @Expect(index.Row(0).wireDeclIndex, 1u32)
            @Expect(index.SlotForWire(ABSENT_CJO_SLOT), ABSENT_CJO_SLOT)
        } finally { f.Close() }
    }

    @TestCase
    func OverloadOrderExactHashAndImmutableSpans(): Unit {
        let f = IndexFixture()
        try {
            let loader = f.Loader()
            @Assert(loader.LoadPackageDependencies(f.bytes))
            let index = loader.packageIndex.getOrThrow()
            let reader = CjoFlatBuffer(f.bytes)
            let vec = reader.VectorField(reader.RootTable(), 20)
            let expected = ArrayList<UInt32>()
            for (i in 0..reader.VectorLength(vec)) {
                let table = reader.VectorOffsetElement(vec, i)
                if (reader.StringField(table, 18) == "Az") { expected.add(UInt32(i + 1)) }
            }
            let overloads = index.LookupByName("Az")
            @Assert(overloads.size, 2)
            @Expect(overloads[0], expected[0])
            @Expect(overloads[1], expected[1])
            let other = index.LookupByName("BY")
            @Assert(other.size, 1)
            let az = index.Row(index.SlotForWire(overloads[0]))
            let by = index.Row(index.SlotForWire(other[0]))
            @Expect(az.nameHash, by.nameHash)
            @Expect(index.LookupByExportId(reader.StringField(Int64(by.tableOffset), 30)), other[0])
            @Expect(index.LookupByExportId("missing"), 0u32)
            f.bytes[Int64(az.nameOff)] = b'X'
            @Expect(loader.MaterializeByName("Az").size, 2)
            let unused = index.LookupByName("unused")[0]
            @Expect(index.state[Int64(index.SlotForWire(unused))], 0u8)
            @Expect(index.state[Int64(index.SlotForWire(other[0]))], 0u8)
            @Expect(f.producer.diag.GetErrorCount(), 0u64)
        } finally { f.Close() }
    }

    @TestCase
    func RecursiveSignaturesReuseReservedShells(): Unit {
        let f = IndexFixture()
        try {
            let loader = f.Loader()
            @Assert(loader.LoadPackageDependencies(f.bytes))
            let index = loader.packageIndex.getOrThrow()
            let left = (loader.MaterializeByName("Left")[0] as ClassDecl).getOrThrow()
            let right = (loader.MaterializeByName("Right")[0] as ClassDecl).getOrThrow()
            for ((owner, peer) in [(left, right), (right, left)]) {
                var found = false
                for (member in owner.GetMemberDeclPtrs()) {
                    if (member.identifier.Val() == "swap") {
                        let ty = (member.GetTy().getOrThrow() as FuncTy).getOrThrow()
                        @Expect(Ty.GetDeclPtrOfTy(Some(ty.retTy)).getOrThrow(), peer)
                        found = true
                    }
                }
                @Expect(found)
                let wire = index.LookupByName(owner.identifier.Val())[0]
                @Expect(index.state[Int64(index.SlotForWire(wire))], 2u8)
            }
            let unused = index.LookupByName("unused")[0]
            @Expect(index.state[Int64(index.SlotForWire(unused))], 0u8)
        } finally { f.Close() }
    }

    @TestCase
    func MalformedSignatureRollsBackAndDiagnosesOnce(): Unit {
        let f = IndexFixture()
        try {
            let loader = f.Loader()
            let reader = CjoFlatBuffer(f.bytes)
            let vec = reader.VectorField(reader.RootTable(), 20)
            var wire = 0u32
            var key = ""
            for (i in 0..reader.VectorLength(vec)) {
                let table = reader.VectorOffsetElement(vec, i)
                if (reader.StringField(table, 18) == "BY") {
                    wire = UInt32(i + 1)
                    key = reader.StringField(table, 30)
                    let typeField = reader.TableField(table, 26)
                    for (j in 0..4) { f.bytes[typeField + j] = 255 }
                    break
                }
            }
            @Assert(wire != 0)
            @Assert(loader.LoadPackageDependencies(f.bytes))
            let index = loader.packageIndex.getOrThrow()
            @Expect(loader.MaterializeDeclByWireIndex(wire).isNone())
            @Expect(index.state[Int64(index.SlotForWire(wire))], 3u8)
            @Expect(!f.exports.get("indexed").getOrThrow().contains(key))
            @Expect(loader.MaterializeDeclByWireIndex(wire).isNone())
            @Expect(f.producer.diag.GetErrorCount(), 1u64)
            f.producer.diag.AsBasicDiagnosticEngine().Reset()
            let invalid = f.Loader()
            @Expect(!invalid.LoadPackageDependencies([1u8, 2u8]))
            @Expect(invalid.packageIndex.isNone())
            @Expect(f.producer.diag.GetErrorCount(), 1u64)
        } finally { f.Close() }
    }

    @TestCase
    func NamedAndWildcardImportsAgreeThroughMangling(): Unit {
        let f = IndexFixture()
        try {
            SourceFile.writeTo(f.root + "/indexed.cjo", f.bytes)
            var mangled = ""
            for (name in ["Az", "*"]) {
                let consumer = IndexCompiler(f.root, "client.cj", "package client\nimport indexed." + name +
                    "\npublic func call(): Int64 { Az(1) }\n")
                @Assert(consumer.Compile(stage: CompileStage.MANGLING))
                @Expect(consumer.diag.GetErrorCount(), 0u64)
                let pkg = consumer.GetSourcePackages()[0]
                let call = pkg.files[0].decls[0]
                @Assert(!call.mangledName.isEmpty())
                if (name == "Az") { mangled = call.mangledName } else { @Expect(call.mangledName, mangled) }
                @Expect(!consumer.ExportAST(false, pkg).isEmpty())
                let imported = consumer.importManager.getOrThrow().GetPackage("indexed").getOrThrow()
                var hasUnused = false
                for (file in imported.files) {
                    for (decl in file.decls) { if (decl.identifier.Val() == "unused") { hasUnused = true } }
                }
                @Expect(hasUnused, name == "*")
            }
        } finally { f.Close() }
    }

}
