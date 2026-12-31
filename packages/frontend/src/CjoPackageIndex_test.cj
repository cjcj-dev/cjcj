package cjcj::frontend

import cjcj::ast.*
import cjcj::incremental_compilation.{IncreKind, IncrementalScopeAnalysis,
    IncrementalScopeAnalysisArgs, WriteCache}
import cjcj::modules.ASTLoader
import cjcj::modules.{ABSENT_CJO_SLOT, CjoFlatBuffer, CjoPackageIndex, PrebuildCjoArtifacts, PrebuiltCjoArtifacts}
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::basic.DiagCategory
import cjcj::mangle.BaseMangler
import cjcj::option.{EnvironmentType, MaybeString, MockMode, OptimizationLevel, OutputMode}
import cjcj::parse.ASTHasher
import cjcj::sema.NativeFFI.ArkTS.{ArkTSClassifyType, AttachEnumMembers}
import cjcj::sema.NativeFFI.ArkTS.Utils.ArkTSTypeDesc
import cjcj::sema.NativeFFI.IsJArray
import cjcj::sema.NativeFFI.Java.JavaInteropManager
import cjcj::utils.{FileUtil, TaskQueue, TaskResult}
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

private func IndexCompiler(root: String, path: String, source: String, mock!: Bool = false): CompilerInstance {
    let invocation = CompilerInvocation()
    let opts = invocation.globalOptions
    opts.cangjieHome = getVariable("CANGJIE_HOME").getOrThrow()
    opts.executablePath = opts.cangjieHome + "/bin/cjc"
    opts.output = root + "/"
    opts.outputMode = OutputMode.STATIC_LIB
    opts.disableCodeGen = true
    if (mock) {
        opts.chirLLVM = true
        opts.optimizationLevel = OptimizationLevel.O0
        opts.enableCompileTest = true
        opts.mock = MockMode.ON
    }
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

    init(extraSource!: String = "", optimize!: Bool = false, debug!: Bool = false) {
        producer = IndexCompiler(root, "lib.cj", """
            package indexed
            public func Az(x: Int64): Int64 { x }
            public func BY(x: Int64): Int64 { x }
            public func Az(x: Bool): Bool { x }
            public func unused(): Int64 { 77 }
            public class Left { public func swap(x: Right): Right { x } }
            public class Right { public func swap(x: Left): Left { x } }
            """ + "\n" + extraSource)
        let options = producer.invocation.globalOptions
        if (optimize) {
            options.chirLLVM = true
            options.optimizationLevel = OptimizationLevel.O2
        }
        options.enableCompileDebug = debug
        if (!producer.Compile(stage: CompileStage.MANGLING)) { throw IllegalStateException("fixture producer") }
        bytes = producer.ExportAST(false, producer.GetSourcePackages()[0])
    }

    func DeclWireIndex(name: String): UInt32 {
        let reader = CjoFlatBuffer(bytes)
        let vec = reader.VectorField(reader.RootTable(), 20)
        for (i in 0..reader.VectorLength(vec)) {
            let table = reader.VectorOffsetElement(vec, i)
            if (reader.StringField(table, 18) == name) { return UInt32(i + 1) }
        }
        throw IllegalStateException("missing fixture declaration ${name}")
    }

    func DeclTable(name: String): Int64 {
        let reader = CjoFlatBuffer(bytes)
        return reader.VectorOffsetElement(reader.VectorField(reader.RootTable(), 20), Int64(DeclWireIndex(name)) - 1)
    }

    func CorruptReturnType(name: String): Unit {
        let reader = CjoFlatBuffer(bytes)
        let body = reader.OffsetField(reader.OffsetField(DeclTable(name), 38), 4)
        let field = reader.TableField(body, 6)
        for (i in 0..4) { bytes[field + i] = 255 }
    }

    func Loader(name!: String = "indexed", importSrcCode!: Bool = false, canInline!: Bool = false,
        canLoadFrozen!: Bool = true): CjoSignatureMaterializer {
        let core = producer.importManager.getOrThrow().GetPackage("std.core").getOrThrow()
        let dependencies = HashMap<String, PackageDecl>()
        dependencies["std.core"] = PackageDecl(core)
        let coreDecls = HashMap<String, Decl>()
        for (file in core.files) {
            for (decl in file.decls) { coreDecls[decl.exportId] = decl }
        }
        exports["std.core"] = coreDecls
        return CjoSignatureMaterializer(name, Package(name), HashMap<UInt32, File>(),
            HashMap<UInt64, File>(), ArrayList<Package>([core]), dependencies, exports, producer.diag,
            producer.typeManager.getOrThrow().AsFaithfulSemaTypeManager(), importSrcCode: importSrcCode,
            canInline: canInline, canLoadFrozen: canLoadFrozen)
    }

    func Close(): Unit { let _ = removeIfExists(root, recursive: true) }
}

@Test
class CjoExportFingerprintTest {
    private func SourceDecl(fixture: IndexFixture, name: String): Decl {
        return NamedDecl(fixture.producer.GetSourcePackages()[0].files[0].decls, name)
    }

    private func NamedDecl(decls: ArrayList<Decl>, name: String): Decl {
        for (decl in decls where decl.identifier.Val() == name) { return decl }
        throw IllegalStateException("missing declaration ${name}")
    }

    private func CheckSameInterface(left: Decl, right: Decl): Unit {
        @Expect(left.rawMangleName, right.rawMangleName)
        @Expect(left.hash.instVar, right.hash.instVar)
        @Expect(left.hash.virt, right.hash.virt)
        @Expect(left.hash.sig, right.hash.sig)
        @Expect(left.hash.srcUse, right.hash.srcUse)
    }

    @TestCase
    func SameWidthOrdinaryBodyEditsKeepCjoBytes(): Unit {
        let before = IndexFixture(extraSource: "public func plain(): Int64 { 1 }")
        let after = IndexFixture(extraSource: "public func plain(): Int64 { 2 }")
        try {
            @Expect(SourceDecl(before, "plain").hash.bodyHash != SourceDecl(after, "plain").hash.bodyHash, true)
            @Assert(before.bytes.size, after.bytes.size)
            for (i in 0..before.bytes.size) { @Assert(before.bytes[i], after.bytes[i]) }
        } finally {
            before.Close()
            after.Close()
        }
    }

    @TestCase
    func OrdinaryAndPrivateEditsKeepExportFingerprints(): Unit {
        let before = IndexFixture(debug: true, extraSource: """
            private func hidden(): Int64 { 11 }
            public func plain(): Int64 { hidden() }
            public struct Value { public func inferred() { 17 } }
            public open class Reader { public open func read() { 21 } }
            @Frozen public func frozen(): Int64 { 31 }
            """)
        let after = IndexFixture(debug: true, extraSource: """
            private func hidden(): Int64 {
                12
            }
            public func plain(): Int64 { hidden() + 1 }
            public struct Value { public func inferred() { 18 } }
            public open class Reader { public open func read() { 22 } }
            @Frozen public func frozen(): Int64 { 31 }
            """)
        try {
            for (name in ["hidden", "plain", "frozen"]) {
                @Expect(SourceDecl(before, name).hash.bodyHash != SourceDecl(after, name).hash.bodyHash, true)
            }
            let first = before.Loader(importSrcCode: true, canInline: true)
            let second = after.Loader(importSrcCode: true, canInline: true)
            @Assert(first.LoadPackageDependencies(before.bytes))
            @Assert(second.LoadPackageDependencies(after.bytes))
            @Expect(first.MaterializeByName("hidden").isEmpty(), true)
            @Expect(second.MaterializeByName("hidden").isEmpty(), true)
            for (name in ["plain", "Value", "Reader", "frozen"]) {
                let left = first.MaterializeByName(name)[0]
                let right = second.MaterializeByName(name)[0]
                CheckSameInterface(left, right)
                @Expect(left.hash.bodyHash, right.hash.bodyHash)
                @Expect(ASTHasher.ImportedDeclBodyHash(left), ASTHasher.ImportedDeclBodyHash(right))
                if (name != "frozen") { @Expect(left.hash.bodyHash, 0u64) }
            }
            for ((typeName, memberName) in [("Value", "inferred"), ("Reader", "read")]) {
                let left = NamedDecl(first.MaterializeByName(typeName)[0].GetMemberDeclPtrs(), memberName)
                let right = NamedDecl(second.MaterializeByName(typeName)[0].GetMemberDeclPtrs(), memberName)
                CheckSameInterface(left, right)
                @Expect(left.hash.bodyHash, 0u64)
                @Expect(right.hash.bodyHash, 0u64)
            }
            let frozen = first.MaterializeByName("frozen")[0] as FuncDecl
            @Expect(frozen.getOrThrow().funcBody.getOrThrow().body.isSome(), true)
        } finally {
            before.Close()
            after.Close()
        }
    }

    @TestCase
    func SignatureEditsChangeInterfaceAndExportedBodyEditsChangeBodyHash(): Unit {
        let before = IndexFixture(optimize: true, extraSource: """
            public func result(): Int64 { 1 }
            public func pick<T>(first: T, second: T): T { first }
            @Frozen public func frozen(): Int64 { 7 }
            """)
        let after = IndexFixture(optimize: true, extraSource: """
            public func result(): Int32 { 1 }
            public func pick<T>(first: T, second: T): T { second }
            @Frozen public func frozen(): Int64 { 8 }
            """)
        try {
            let first = before.Loader(importSrcCode: true, canInline: true)
            let second = after.Loader(importSrcCode: true, canInline: true)
            @Assert(first.LoadPackageDependencies(before.bytes))
            @Assert(second.LoadPackageDependencies(after.bytes))
            @Expect(first.MaterializeByName("result")[0].hash.sig != second.MaterializeByName("result")[0].hash.sig,
                true)
            for (name in ["pick", "frozen"]) {
                let left = (first.MaterializeByName(name)[0] as FuncDecl).getOrThrow()
                let right = (second.MaterializeByName(name)[0] as FuncDecl).getOrThrow()
                CheckSameInterface(left, right)
                @Assert(left.funcBody.getOrThrow().body.isSome(), true)
                @Assert(right.funcBody.getOrThrow().body.isSome(), true)
                @Expect(left.hash.bodyHash != right.hash.bodyHash, true)
                @Expect(ASTHasher.ImportedDeclBodyHash(left) != ASTHasher.ImportedDeclBodyHash(right), true)
            }
        } finally {
            before.Close()
            after.Close()
        }
    }

    @TestCase
    func PrivateStorageAffectsThePublicLayout(): Unit {
        let before = IndexFixture(extraSource: "public struct Box { private var payload: Int64 = 0 }")
        let after = IndexFixture(extraSource: "public struct Box { private var payload: Int32 = 0 }")
        try {
            let diag = before.producer.diag.AsBasicDiagnosticEngine()
            let left = ASTLoader(before.bytes, "indexed", diag).LoadExportHashes().getOrThrow()
            let right = ASTLoader(after.bytes, "indexed", diag).LoadExportHashes().getOrThrow()
            @Expect(left.signatureHash != right.signatureHash)
            @Expect(left.exportBodyHash, right.exportBodyHash)
        } finally {
            before.Close()
            after.Close()
        }
    }

    private func Publish(root: String, source: String): CjoExportHashes {
        let producer = IndexCompiler(root, "lib.cj", "package indexed\n" + source)
        if (!producer.Compile(stage: CompileStage.MANGLING)) { throw IllegalStateException("producer failed") }
        let pkg = producer.GetSourcePackages()[0]
        let diag = producer.diag.AsBasicDiagnosticEngine()
        let regular = ASTLoader(producer.ExportAST(false, pkg), "indexed", diag).LoadExportHashes().getOrThrow()
        // The driver publishes this second form for an incremental producer.
        let bytes = producer.importManager.getOrThrow().ExportASTSignature(pkg)
        let hashes = ASTLoader(bytes, "indexed", diag).LoadExportHashes().getOrThrow()
        @Expect(hashes.signatureHash, regular.signatureHash)
        @Expect(hashes.exportBodyHash, regular.exportBodyHash)
        SourceFile.writeTo(root + "/indexed.cjo", bytes)
        return hashes
    }

    private func AnalyzeConsumer(root: String, seed!: Bool = false): IncreKind {
        let client = IndexCompiler(root, "client.cj", """
            package client
            import indexed.*
            public func run() { pick(plain(), plain()) }
            public func useFrozen(): Int64 { frozen() + constant() }
            """)
        let opts = client.invocation.globalOptions
        opts.enIncrementalCompilation = true
        let stage = if (seed) { CompileStage.MANGLING } else { CompileStage.AST_DIFF }
        if (!client.Compile(stage: stage)) { throw IllegalStateException("consumer failed") }
        let pkg = client.GetSourcePackages()[0]
        let imports = client.importManager.getOrThrow()
        @Expect(imports.GetPackage("indexed").getOrThrow().cjoExportHashes.isSome())
        let result = IncrementalScopeAnalysis(IncrementalScopeAnalysisArgs(client.rawMangleName2DeclMap,
            client.astCacheInfo, pkg, opts, imports, client.cachedInfo, client.fileMap, client.directExtends))
        if (seed) {
            client.cachedInfo = result.cacheInfo
            client.CacheCompileArgs()
            @Expect(WriteCache(pkg, client.cachedInfo, client.order,
                opts.GenerateCachedPathName("client", CACHED_AST_EXTENSION)))
            SourceFile.writeTo(opts.GenerateCachedPathName("client", SERIALIZED_FILE_EXTENSION),
                imports.ExportASTSignature(pkg))
        }
        return result.kind
    }

    @TestCase
    func DownstreamCutoffUsesBothPublishedHashes(): Unit {
        let root = Directory.createTemp(".").toString()
        let source = """
            private func hidden(): Int64 { 1 }
            public func plain(): Int64 { 2 }
            public func pick<T>(first: T, second: T): T { first }
            @Frozen public func frozen(): Int64 { 3 }
            public const func constant(): Int64 { 4 }
            public const size: Int64 = 5
            """
        try {
            let baseline = Publish(root, source)
            @Assert(AnalyzeConsumer(root, seed: true) == IncreKind.ROLLBACK)
            for (edit in [source.replace("{ 1 }", "{\n    111\n}"), source.replace("{ 2 }", "{ 222 }")]) {
                let same = Publish(root, edit)
                @Expect(same.signatureHash, baseline.signatureHash)
                @Expect(same.exportBodyHash, baseline.exportBodyHash)
                @Expect(AnalyzeConsumer(root) == IncreKind.NO_CHANGE)
            }
            let changed = Publish(root, source.replace("plain(): Int64", "plain(): Int32"))
            @Expect(changed.signatureHash != baseline.signatureHash)
            @Expect(changed.exportBodyHash, baseline.exportBodyHash)
            @Expect(AnalyzeConsumer(root) == IncreKind.ROLLBACK)
            for (edit in [source.replace("{ first }", "{ second }"), source.replace("{ 3 }", "{ 33 }"),
                source.replace("{ 4 }", "{ 44 }")]) {
                let implementation = Publish(root, edit)
                @Expect(implementation.signatureHash, baseline.signatureHash)
                @Expect(implementation.exportBodyHash != baseline.exportBodyHash)
                @Expect(AnalyzeConsumer(root) == IncreKind.ROLLBACK)
            }
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    private func StripAlwaysFlags(source: Array<UInt8>): Array<UInt8> {
        let legacy = source.clone()
        let reader = CjoFlatBuffer(legacy)
        let decls = reader.VectorField(reader.RootTable(), 20)
        for (i in 0..reader.VectorLength(decls)) {
            let table = reader.VectorOffsetElement(decls, i)
            if (reader.U16Field(table, 4, 0u16) != 3u16) { continue }
            let info = reader.OffsetField(table, 38)
            if (info < 0) { continue }
            let body = reader.OffsetField(info, 4)
            if (body < 0) { continue }
            let alwaysField = reader.TableField(body, 10)
            if (alwaysField >= 0) { legacy[alwaysField] = 0u8 }
        }
        return legacy
    }

    private func HasNestedFuncBody(fn: FuncDecl, nestedName: String): Bool {
        let block = fn.funcBody.flatMap({ b => b.body }) ?? return false
        for (node in block.body) {
            if (let Some(nested) <- (node as FuncDecl)) {
                if (nested.identifier.Val() == nestedName) {
                    return nested.funcBody.flatMap({ b => b.body }).isSome()
                }
            }
        }
        return false
    }

    private func FirstParamDesugarHasBody(fn: FuncDecl): Bool {
        let body = fn.funcBody ?? return false
        if (body.paramLists.isEmpty() || body.paramLists[0].params.isEmpty()) { return false }
        let desugar = body.paramLists[0].params[0].desugarDecl ?? return false
        return desugar.funcBody.flatMap({ b => b.body }).isSome()
    }

    @TestCase
    func LazyFuncBodyGatingAndLegacyAlwaysCompatibility(): Unit {
        let fixture = IndexFixture(optimize: true, extraSource: """
            public const func constHelper(x!: Int64 = 10): Int64 { x + 1 }
            public interface Greeter {
                func greet(): Int64 {
                    func inner(): Int64 { 9 }
                    return inner() + 33
                }
            }
            @Frozen public func frozenHelper(x!: Int64 = 3): Int64 { x * 2 }
            public func inlineGeneric<T>(x: T): T { x }
            public func inlinePlain(x!: Int64 = 5): Int64 { x + 7 }
            """)
        try {
            // 1. O0 consumer (canInline=false, canLoadFrozen=false) on new v0.0.7 CJO and legacy v0.0.6 CJO (always=0).
            for (cjoBytes in [fixture.bytes, StripAlwaysFlags(fixture.bytes)]) {
                fixture.exports.remove("indexed")
                let o0Loader = fixture.Loader(importSrcCode: true, canInline: false, canLoadFrozen: false)
                @Assert(o0Loader.LoadPackageDependencies(cjoBytes))

                let constFn = (o0Loader.MaterializeByName("constHelper")[0] as FuncDecl).getOrThrow()
                @Expect(constFn.funcBody.getOrThrow().body.isSome(), true)
                @Expect(FirstParamDesugarHasBody(constFn), true)

                let iface = (o0Loader.MaterializeByName("Greeter")[0] as InterfaceDecl).getOrThrow()
                let greet = (NamedDecl(iface.GetMemberDeclPtrs(), "greet") as FuncDecl).getOrThrow()
                @Expect(greet.funcBody.getOrThrow().body.isSome(), true)
                @Expect(HasNestedFuncBody(greet, "inner"), true)

                let inlineGen = (o0Loader.MaterializeByName("inlineGeneric")[0] as FuncDecl).getOrThrow()
                @Expect(inlineGen.funcBody.getOrThrow().body.isSome(), false)
                @Expect(inlineGen.TestAttr(Attribute.SRC_IMPORTED), false)

                let inlinePlain = (o0Loader.MaterializeByName("inlinePlain")[0] as FuncDecl).getOrThrow()
                @Expect(inlinePlain.funcBody.getOrThrow().body.isSome(), false)
                @Expect(FirstParamDesugarHasBody(inlinePlain), false)

                let frozenFn = (o0Loader.MaterializeByName("frozenHelper")[0] as FuncDecl).getOrThrow()
                @Expect(frozenFn.funcBody.getOrThrow().body.isSome(), false)
                @Expect(FirstParamDesugarHasBody(frozenFn), false)
            }

            // 2. O2 --test consumer (canInline=false, canLoadFrozen=true): @Frozen loads, pure inline stays skipped.
            fixture.exports.remove("indexed")
            let frozenLoader = fixture.Loader(importSrcCode: true, canInline: false, canLoadFrozen: true)
            @Assert(frozenLoader.LoadPackageDependencies(fixture.bytes))
            let frozenO2Test = (frozenLoader.MaterializeByName("frozenHelper")[0] as FuncDecl).getOrThrow()
            @Expect(frozenO2Test.funcBody.getOrThrow().body.isSome(), true)
            @Expect(FirstParamDesugarHasBody(frozenO2Test), true)
            let inlineGenO2Test = (frozenLoader.MaterializeByName("inlineGeneric")[0] as FuncDecl).getOrThrow()
            @Expect(inlineGenO2Test.funcBody.getOrThrow().body.isSome(), false)

            // 3. O2 consumer (canInline=true, canLoadFrozen=true): all exported bodies load.
            fixture.exports.remove("indexed")
            let o2Loader = fixture.Loader(importSrcCode: true, canInline: true, canLoadFrozen: true)
            @Assert(o2Loader.LoadPackageDependencies(fixture.bytes))
            let inlineGenO2 = (o2Loader.MaterializeByName("inlineGeneric")[0] as FuncDecl).getOrThrow()
            @Expect(inlineGenO2.funcBody.getOrThrow().body.isSome(), true)
            let inlinePlainO2 = (o2Loader.MaterializeByName("inlinePlain")[0] as FuncDecl).getOrThrow()
            @Expect(inlinePlainO2.funcBody.getOrThrow().body.isSome(), true)
            @Expect(FirstParamDesugarHasBody(inlinePlainO2), true)
        } finally {
            fixture.Close()
        }
    }

    private func LegacyNestedBodyFixture(): IndexFixture {
        return IndexFixture(optimize: true, extraSource: """
            public interface Greeter {
                func greet(): Int64 {
                    func inner(): Int64 { 9 }
                    return inner() + 33
                }
            }
            """)
    }

    @TestCase
    func LegacyNestedBodyLoadsAfterDirectWireLookup(): Unit {
        let fixture = LegacyNestedBodyFixture()
        try {
            let loader = fixture.Loader(importSrcCode: true, canInline: false, canLoadFrozen: false)
            @Assert(loader.LoadPackageDependencies(StripAlwaysFlags(fixture.bytes)))
            let innerIndex = fixture.DeclWireIndex("inner")
            let inner = (loader.MaterializeDeclByWireIndex(innerIndex).getOrThrow() as FuncDecl).getOrThrow()
            let signature = inner.funcBody.getOrThrow()
            @Assert(signature.body.isNone())
            let iface = (loader.MaterializeByName("Greeter")[0] as InterfaceDecl).getOrThrow()
            let greet = (NamedDecl(iface.GetMemberDeclPtrs(), "greet") as FuncDecl).getOrThrow()
            @Expect(HasNestedFuncBody(greet, "inner"), true)
            @Expect(inner.TestAttr(Attribute.SRC_IMPORTED), true)
            @Expect(refEq(signature, inner.funcBody.getOrThrow()))
        } finally {
            fixture.Close()
        }
    }

    @TestCase
    func FailedBatchRollsBackLegacyNestedBody(): Unit {
        let fixture = LegacyNestedBodyFixture()
        try {
            fixture.CorruptReturnType("BY")
            let loader = fixture.Loader(importSrcCode: true, canInline: false, canLoadFrozen: false)
            @Assert(loader.LoadPackageDependencies(StripAlwaysFlags(fixture.bytes)))
            let wire = fixture.DeclWireIndex("inner")
            let inner = (loader.MaterializeDeclByWireIndex(wire).getOrThrow() as FuncDecl).getOrThrow()
            let priorSrcImported = inner.TestAttr(Attribute.SRC_IMPORTED)
            @Assert(inner.funcBody.getOrThrow().body.isNone())

            loader.ReserveNamedImports(HashSet<String>(["Greeter", "BY"]))
            @Assert(inner.funcBody.getOrThrow().body.isSome())
            @Assert(inner.TestAttr(Attribute.SRC_IMPORTED))
            @Assert(fixture.producer.diag.GetErrorCount(), 0u64)
            loader.LoadRefs()
            @Assert(fixture.producer.diag.GetErrorCount(), 1u64)
            @Expect(inner.funcBody.getOrThrow().body.isNone())
            @Expect(inner.TestAttr(Attribute.SRC_IMPORTED), priorSrcImported)
        } finally {
            fixture.Close()
        }
    }

    @TestCase
    func MockFuncInfoKeepsLazyFrozenImplementation(): Unit {
        let fixture = IndexFixture(extraSource: """
            public open class Reader {
                public init() {}
                @Frozen public open func read(): Int64 { 42 }
            }
            """)
        try {
            SourceFile.writeTo(fixture.root + "/indexed.cjo", fixture.bytes)
            let client = IndexCompiler(fixture.root, "client.cj", """
                package client
                import indexed.Reader
                import std.unittest.mock.*
                public func create(): Reader { mock<Reader>() }
                """, mock: true)
            client.importManager.getOrThrow().SetSourceCodeImportStatus(true)
            @Assert(client.Compile(stage: CompileStage.DESUGAR_AFTER_SEMA))
            @Assert(client.PerformGenericInstantiation())
            let reader = client.importManager.getOrThrow().GetPackageMembers("indexed")["Reader"][0]
            let original = (NamedDecl(reader.GetMemberDeclPtrs(), "read") as FuncDecl).getOrThrow()
            @Expect(original.funcBody.getOrThrow().body.isNone())

            let flags = ArrayList<String>()
            for (decl in client.GetSourcePackages()[0].files[0].decls) {
                let cls = (decl as ClassDecl) ?? continue
                if (!cls.isMockedDecl) { continue }
                let method = NamedDecl(cls.GetMemberDeclPtrs(), "read")
                Walker(method, visitPre: { node: Node =>
                    let call = (node as CallExpr) ?? return VisitAction.WALK_CHILDREN
                    let ctor = call.resolvedFunction ?? return VisitAction.WALK_CHILDREN
                    let owner = ctor.outerDecl ?? return VisitAction.WALK_CHILDREN
                    if (owner.identifier.Val() == "FuncInfo") {
                        // FuncInfo's fifth argument is hasImplementation.
                        let flag = (call.args[4].expr.getOrThrow() as LitConstExpr).getOrThrow()
                        flags.add(flag.stringValue)
                    }
                    VisitAction.WALK_CHILDREN
                }).Walk()
            }
            @Assert(flags.size, 1)
            @Expect(flags[0], "true")
        } finally {
            fixture.Close()
        }
    }

    @TestCase
    func SemaSeedingSharesResolvedMapsAndRestrictsCjoMembersToCore(): Unit {
        let fixture = IndexFixture(optimize: true, extraSource: """
            public const func constAdd(x!: Int64 = 4): Int64 { x + 1 }
            public interface Greeter { func greet(): Int64 { 42 } }
            @Frozen public func frozenTwice(x!: Int64 = 3): Int64 { x * 2 }
            public func inlineId<T>(x: T): T { x }
            """)
        try {
            SourceFile.writeTo(fixture.root + "/indexed.cjo", fixture.bytes)
            let client = IndexCompiler(fixture.root, "client.cj", """
                package client
                import indexed.*
                class Impl <: Greeter {}
                public const val = constAdd()
                public func useAll(): Int64 {
                    var sum = val + Impl().greet() + frozenTwice() + inlineId(5)
                    for (i in 0..3) { sum += i }
                    return sum
                }
                """)
            client.invocation.globalOptions.chirLLVM = true
            client.invocation.globalOptions.optimizationLevel = OptimizationLevel.O0
            @Assert(client.Compile(stage: CompileStage.SEMA))
            let sema = client.faithfulSemaInstance.getOrThrow()
            // Only std.core is seeded into resolvedCjoPackageMemberDeclsMap (for GetCoreDecl).
            @Expect(sema.resolvedCjoPackageMemberDeclsMap.contains("std.core"), true)
            @Expect(sema.resolvedCjoPackageMemberDeclsMap.contains("indexed"), false)
            @Expect(sema.resolvedCjoPackageMemberDeclsMap.contains("client"), false)

            let pkg = client.GetSourcePackages()[0]
            let ctx = sema.GetASTContextByPackage(Some(pkg)).getOrThrow()
            @Expect(refEq(ctx.resolvedPackageMemberDeclsMap.get("indexed").getOrThrow(),
                sema.resolvedPackageMemberDeclsMap.get("indexed").getOrThrow()), true)
            let fileHash = pkg.files[0].fileHash
            @Expect(refEq(ctx.resolvedImportedDeclsMap.get(fileHash).getOrThrow(),
                sema.resolvedImportedDeclsMap.get(fileHash).getOrThrow()), true)
        } finally {
            fixture.Close()
        }
    }
}

@Test
class CjoPackageIndexTest {
    @TestCase
    func arkTSHasThisContractSurvivesCjoImport(): Unit {
        let f = IndexFixture()
        try {
            let pkg = f.producer.GetSourcePackages()[0]
            let fn = pkg.files[0].decls.toArray().filter({ d => d.identifier.Val() == "unused" })[0]
            fn.EnableAttr(Attribute.ARKTS)
            fn.EnableAttr(Attribute.FOREIGN)
            fn.EnableAttr(Attribute.ARKTS_FUNCTION_WRAPPER)
            fn.resolvedMode = ASTMode.FULL
            let anno = Annotation()
            anno.kind = AstAnnotationKind.ARKTS_HAS_THIS
            anno.identifier = Identifier("HasThis")
            anno.args.add(CreateFuncArg(CreateRefExpr("Left")))
            fn.annotations.add(anno)
            let bytes = f.producer.ExportAST(false, pkg)
            let loader = f.Loader()
            @Assert(loader.LoadPackageDependencies(bytes))
            let imported = (loader.MaterializeByName("unused")[0] as FuncDecl).getOrThrow()
            @Expect(imported.TestAttr(Attribute.ARKTS), true)
            @Expect(IsArkTSPrepared(imported), true)
            @Expect(IsExternalForeign(imported), false)
            @Assert(imported.TestAttr(Attribute.ARKTS_HAS_THIS))
            @Assert(imported.annotations.size, 1)
            let arg = imported.annotations[0].args[0].expr.getOrThrow()
            @Expect((arg as LitConstExpr).getOrThrow().stringValue, "Left")
            @Expect(imported.funcBody.getOrThrow().resolvedMode, ASTMode.FULL)
            @Expect((imported.funcBody.getOrThrow().GetTy().getOrThrow() as FuncTy).isSome(), true)
            @Expect((anno.args[0].expr.getOrThrow() as RefExpr).isSome(), true)
        } finally { f.Close() }
    }

    @TestCase
    func importedArkTSEnumRebuildsRawValuesFromProducerCjo(): Unit {
        let root = Directory.createTemp(".").toString()
        try {
            let lib = IndexCompiler(root, "code.cj", #"package codes
@ArkTS public foreign enum Code { @RawValue[7] First | Next }"#)
            let opts = lib.invocation.globalOptions
            lib.cangjieModules = opts.cangjieHome + "/modules/" + opts.GetCangjieLibTargetPathName()
            opts.experimentalMode = true
            opts.target.env = EnvironmentType.OHOS
            @Assert(lib.Compile(stage: CompileStage.MANGLING))
            let pkg = lib.GetSourcePackages()[0]
            SourceFile.writeTo(root + "/codes.cjo", lib.ExportAST(false, pkg))
            let consumer = IndexCompiler(root, "use.cj", "package client\nimport codes.Code")
            @Assert(consumer.Compile(stage: CompileStage.IMPORT_PACKAGE))
            let imports = consumer.importManager.getOrThrow()
            let ed = imports.GetImportedDecl<EnumDecl>("codes", "Code").getOrThrow()
            @Expect(ed.TestAttr(Attribute.ARKTS_LOWERED))
            let desc = ArkTSClassifyType(ed.GetTy())
            AttachEnumMembers(desc, { _ => ArkTSTypeDesc() }, { _ => ArkTSTypeDesc() }, Some(imports))
            @Assert(desc.enumMembers.size, 2)
            @Expect(desc.enumMembers[0].value, "7")
            @Expect(desc.enumMembers[1].value, "8")
            let file = ed.curFile.getOrThrow()
            @Expect(file.imports.toArray().any({ spec => spec.isCompilerInjectedImport &&
                spec.hidesFromNameLookup && spec.implicitDependencyPackage == "std.core" }))
        } finally { let _ = removeIfExists(root, recursive: true) }
    }

    @TestCase
    func PreparedExportIdsAndSharedStringsRoundTrip(): Unit {
        let f = IndexFixture(extraSource: "public const func body(): Int64 { 42 }")
        try {
            let pkg = f.producer.GetSourcePackages()[0]
            let overloads = ArrayList<Decl>()
            for (decl in pkg.files[0].decls) {
                if (decl.identifier.Val() == "Az") { overloads.add(decl) }
            }
            @Assert(overloads.size, 2)
            let ids = overloads.toArray().map({ decl => decl.exportId })
            let writer = ASTWriter("", f.producer.importManager.getOrThrow(), false,
                f.producer.invocation.globalOptions.optimizationLevel, diag: f.producer.diag,
                saveFileWithAbsPath: false, serializingCommon: false, exportContent: true,
                exportForIncr: false, exportFuncBody: true)
            let data = try {
                writer.PreSaveFullExportDecls(pkg)
                @Assert(!overloads[0].exportId.isEmpty())
                // A distinct value detects a second mangler invocation on this declaration.
                overloads[0].exportId = ids[0] + "$prepared"
                writer.ExportAST(pkg, reusePreparedExportIds: true)
                writer.AST2FB(pkg)
            } finally { writer.close() }
            let reader = CjoFlatBuffer(data)
            let tables = reader.VectorField(reader.RootTable(), 20)
            let identifiers = ArrayList<Int64>()
            for (i in 0..reader.VectorLength(tables)) {
                let table = reader.VectorOffsetElement(tables, i)
                if (reader.StringField(table, 18) == "Az") { identifiers.add(reader.OffsetField(table, 18)) }
            }
            @Assert(identifiers.size, 2)
            @Expect(identifiers[0], identifiers[1])
            let loader = f.Loader()
            @Assert(loader.LoadPackageDependencies(data))
            let loaded = loader.MaterializeByName("Az")
            @Assert(loaded.size, 2)
            @Expect(loaded[0].exportId, ids[0] + "$prepared")
            @Expect(loaded[1].exportId, ids[1])
            @Expect(loaded[0].mangledName, overloads[0].mangledName)
            @Expect(loaded[1].mangledName, overloads[1].mangledName)
            @Expect(f.producer.diag.GetErrorCount(), 0u64)
        } finally { f.Close() }
    }

    @TestCase
    func RepeatedSerializationIsByteDeterministicAndRoundTrips(): Unit {
        // Pins the CJO wire bytes across repeated writer runs over the same settled AST
        // (presized struct buffers, memoized file indexes, lazy top-level probes).
        let f = IndexFixture(extraSource: "public const func body(): Int64 { 42 }")
        try {
            let pkg = f.producer.GetSourcePackages()[0]
            let im = f.producer.importManager.getOrThrow()
            let level = f.producer.invocation.globalOptions.optimizationLevel
            // Warm-up run: the fixture exported with importSrcCode, while these calls export full
            // content, so let any one-time AST normalization (implicit import specs) settle first.
            let _ = SerializePackageToCjoFlatBuffer(pkg, "", im, false, level, diag: f.producer.diag)
            let first = SerializePackageToCjoFlatBuffer(pkg, "", im, false, level, diag: f.producer.diag)
            let second = SerializePackageToCjoFlatBuffer(pkg, "", im, false, level, diag: f.producer.diag)
            @Assert(first.size, second.size)
            var firstMismatch: Int64 = -1
            for (i in 0..first.size) {
                if (first[i] != second[i]) {
                    firstMismatch = i
                    break
                }
            }
            @Expect(firstMismatch, -1)
            let loader = f.Loader()
            @Assert(loader.LoadPackageDependencies(second))
            @Expect(loader.MaterializeByName("Az").size, 2)
            @Expect(f.producer.diag.GetErrorCount(), 0u64)
        } finally { f.Close() }
    }

    @TestCase
    func ExportASTDropsClosedSavedWriter(): Unit {
        let f = IndexFixture()
        try {
            let pkg = f.producer.GetSourcePackages()[0]
            let im = f.producer.importManager.getOrThrow()
            im.DeleteASTWriters()
            im.ExportDeclsWithContent(false, pkg)
            let saved = im.ExportAST(false, pkg)
            // The saved writer is closed by the export above; a later export must not reuse it.
            let fresh = im.ExportAST(false, pkg)
            @Expect(saved.size > 0)
            @Expect(fresh.size > 0)
            let loader = f.Loader()
            @Assert(loader.LoadPackageDependencies(fresh))
            @Expect(loader.MaterializeByName("Az").size, 2)
            @Expect(f.producer.diag.GetErrorCount(), 0u64)
        } finally { f.Close() }
    }

    @TestCase
    func SavedWriterExportASTReManglesDeclsAddedAfterPreSave(): Unit {
        let f = IndexFixture(extraSource: "public const func body(): Int64 { 42 }")
        try {
            let pkg = f.producer.GetSourcePackages()[0]
            let im = f.producer.importManager.getOrThrow()
            im.DeleteASTWriters()
            im.ExportDeclsWithContent(false, pkg)

            let template = pkg.files[0].decls.toArray().filter({ decl => decl.identifier.Val() == "unused" })[0]
            let added = (ASTCloner.Clone(template) as FuncDecl).getOrThrow()
            added.identifier = SrcIdentifier("AddedAfterPreSave")
            added.curFile = template.curFile
            added.fullPackageName = template.fullPackageName
            added.mangledName = ""
            added.exportId = ""
            @Assert(added.exportId.isEmpty())
            pkg.files[0].decls.add(added)

            // Reusing a saved writer (preparedHere == false) must re-mangle exportIds
            // so declarations added after PreSaveFullExportDecls receive non-empty IDs.
            let savedData = im.ExportAST(false, pkg)
            @Expect(!added.exportId.isEmpty())
            let savedLoader = f.Loader()
            @Assert(savedLoader.LoadPackageDependencies(savedData))
            let savedLoaded = savedLoader.MaterializeByName("AddedAfterPreSave")
            @Assert(savedLoaded.size, 1)
            @Expect(savedLoaded[0].exportId, added.exportId)

            // When no writer was saved (preparedHere == true), ExportAST prepares and
            // reuses fresh exportIds cleanly without error.
            im.DeleteASTWriters()
            let freshData = im.ExportAST(false, pkg)
            let freshLoader = f.Loader()
            @Assert(freshLoader.LoadPackageDependencies(freshData))
            let freshLoaded = freshLoader.MaterializeByName("AddedAfterPreSave")
            @Assert(freshLoaded.size, 1)
            @Expect(freshLoaded[0].exportId, added.exportId)
            @Expect(f.producer.diag.GetErrorCount(), 0u64)
        } finally { f.Close() }
    }

    @TestCase
    func ImportsNormalizeAliasedTypesAndSkipAliasFreeFiles(): Unit {
        let f = IndexFixture(extraSource: """
            public type Numeric = Int64
            public func number(): Int64 { 42 }
            """)
        try {
            let pkg = f.producer.GetSourcePackages()[0]
            let decls = pkg.files[0].decls.toArray()
            let alias = decls.filter({ decl => decl.identifier.Val() == "Numeric" })[0] as TypeAliasDecl
            let number = decls.filter({ decl => decl.identifier.Val() == "number" })[0]
            let result = (number as FuncDecl).getOrThrow().funcBody.getOrThrow().retType.getOrThrow()
            result.aliasTy = Some(TypeAliasTy("Numeric", alias.getOrThrow(), []))
            let bytes = SerializePackageToCjoFlatBuffer(pkg, "", f.producer.importManager.getOrThrow(), false,
                f.producer.invocation.globalOptions.optimizationLevel, diag: f.producer.diag)
            let raw = f.Loader()
            @Assert(raw.LoadPackageDependencies(bytes))
            @Expect(raw.MaterializeByName("number")[0].GetTy().getOrThrow().HasAliasTy())
            SourceFile.writeTo(f.root + "/indexed.cjo", bytes)

            let plain = IndexCompiler(f.root, "plain.cj", """
                package plain
                public func value(): Int64 { 17 }
                """)
            @Assert(plain.Compile(stage: CompileStage.MANGLING))
            SourceFile.writeTo(f.root + "/plain.cjo", plain.ExportAST(false, plain.GetSourcePackages()[0]))

            let client = IndexCompiler(f.root, "aliasclient.cj", """
                package aliasclient
                import indexed.*
                import plain.*
                """)
            @Assert(client.Compile(stage: CompileStage.IMPORT_PACKAGE))
            let imports = client.importManager.getOrThrow()
            let aliased = imports.GetPackage("indexed").getOrThrow()
            let aliasFree = imports.GetPackage("plain").getOrThrow()
            @Expect(aliased.importedAliasesNormalized)
            @Expect(aliasFree.importedAliasesNormalized)
            let normalized = imports.GetImportedDecl<FuncDecl>("indexed", "number").getOrThrow()
            let ret = (normalized.GetTy().getOrThrow() as FuncTy).getOrThrow().retTy
            @Expect(ret.kind == TypeKind.TYPE_INT64)
            // Import materialization already walks files to attach curFile. Isolate the
            // alias pass on the same published package to detect a second walk.
            let mark = aliasFree.files[0].visitedByWalkerID
            imports.SubstituteImportedTypeAliasTyInPackage(aliasFree, client.GetSourcePackages(),
                client.invocation.globalOptions)
            @Expect(aliasFree.files[0].visitedByWalkerID, mark)
        } finally { f.Close() }
    }

    private func WriteJavaInteropFixture(root: String): Unit {
        let library = IndexCompiler(root, "bridge.cj", """
            package java.internal
            public func marker(): Int64 { 1 }
            """)
        if (!library.Compile(stage: CompileStage.MANGLING)) { throw IllegalStateException("bridge fixture") }
        let pkg = library.GetSourcePackages()[0]
        SourceFile.writeTo(root + "/" + FileUtil.ToCjoFileName(pkg.fullPackageName) + ".cjo", library.ExportAST(false, pkg))
    }

    @TestCase
    func JavaCallSiteSkipsFilesWithoutMirrorTypes(): Unit {
        let root = Directory.createTemp(".").toString()
        try {
            WriteJavaInteropFixture(root)
            let client = IndexCompiler(root, "plain.cj", """
                package plain
                import java.internal.*
                public func value(): Int64 { 17 }
                """)
            @Assert(client.Compile(stage: CompileStage.IMPORT_PACKAGE))
            let imports = client.importManager.getOrThrow()
            @Assert(imports.GetPackageDecl("java.internal").isSome())
            let pkg = client.GetSourcePackages()[0]
            let file = pkg.files[0]
            let mark = file.visitedByWalkerID
            JavaInteropManager(imports, client.typeManager.getOrThrow().AsFaithfulSemaTypeManager(),
                client.diag.AsBasicDiagnosticEngine(), BaseMangler(), MaybeString(), "", "").DesugarPackage(pkg, { _ => })
            @Expect(file.visitedByWalkerID, mark)
        } finally { let _ = removeIfExists(root, recursive: true) }
    }

    @TestCase
    func ImportedJArrayKeepsCallSiteDesugaring(): Unit {
        let root = Directory.createTemp(".").toString()
        try {
            WriteJavaInteropFixture(root)
            let library = IndexCompiler(root, "array.cj", """
                package java.lang
                public class Item {}
                public class JArray<T> {
                    public func ordinary(i: Int64, v: T): Unit {}
                    public func bridge(i: Int64, v: T): Unit {}
                }
                """)
            @Assert(library.Compile(stage: CompileStage.MANGLING))
            let lib = library.GetSourcePackages()[0]
            for (decl in lib.files[0].decls) {
                if (decl.identifier.Val() == "JArray") { decl.EnableAttr(Attribute.JAVA_FOREIGN) }
            }
            SourceFile.writeTo(root + "/" + FileUtil.ToCjoFileName(lib.fullPackageName) + ".cjo", library.ExportAST(false, lib))
            let client = IndexCompiler(root, "client.cj", """
                package client
                import java.internal.*
                import java.lang.*
                public func useArray(): Unit {}
                """)
            @Assert(client.Compile(stage: CompileStage.IMPORT_PACKAGE))
            let imports = client.importManager.getOrThrow()
            let jarray = imports.GetImportedDecl<ClassDecl>("java.lang", "JArray").getOrThrow()
            @Assert(jarray.TestAttr(Attribute.IMPORTED))
            let item = imports.GetImportedDecl<ClassDecl>("java.lang", "Item").getOrThrow()
            let annotation = Annotation()
            annotation.kind = AstAnnotationKind.JAVA_MIRROR
            let name = LitConstExpr()
            name.stringValue = "[]"
            annotation.args.add(CreateFuncArg(name))
            jarray.annotations.add(annotation)
            @Assert(IsJArray(jarray))
            let members = jarray.GetMemberDeclPtrs()
            let original = (members.toArray().filter({ decl => decl.identifier.Val() == "ordinary" })[0] as FuncDecl)
                .getOrThrow()
            let bridge = (members.toArray().filter({ decl => decl.identifier.Val() == "bridge" })[0] as FuncDecl)
                .getOrThrow()
            original.identifier = SrcIdentifier("[]")
            bridge.identifier = SrcIdentifier("$javaarrayset")

            let pkg = client.GetSourcePackages()[0]
            let file = pkg.files[0]
            let body = (file.decls[0] as FuncDecl).getOrThrow().funcBody.getOrThrow().body.getOrThrow()
            let receiver = RefExpr()
            receiver.SetTy(ClassTy("JArray", jarray, [item.GetTy().getOrThrow()]))
            let base = MemberAccess()
            base.baseExpr = receiver
            base.target = original
            let value = RefExpr()
            value.curFile = file
            value.SetTy(item.GetTy().getOrThrow())
            let call = CallExpr()
            call.baseFunc = base
            call.resolvedFunction = original
            call.curFile = file
            call.args.add(CreateFuncArg(LitConstExpr()))
            call.args.add(CreateFuncArg(value))
            body.body.add(call)
            JavaInteropManager(imports, client.typeManager.getOrThrow().AsFaithfulSemaTypeManager(),
                client.diag.AsBasicDiagnosticEngine(), BaseMangler(), MaybeString(), "", "").DesugarPackage(pkg, { _ => })
            @Expect(call.resolvedFunction.map({ decl => refEq(decl, bridge) }).getOrDefault({ => false }))
            @Expect(call.desugarExpr.isSome())
        } finally { let _ = removeIfExists(root, recursive: true) }
    }

    @TestCase
    func SlotHasOnlyPrimitiveFields(): Unit {
        let (hasRef, fields) = SlotLayout("cjcj/modules:CjoDeclIndexSlot")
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
            let index = loader.GetPackageIndex().getOrThrow()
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
            let index = loader.GetPackageIndex().getOrThrow()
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
            @Expect(index.SlotStates()[Int64(index.SlotForWire(unused))], 0u8)
            @Expect(index.SlotStates()[Int64(index.SlotForWire(other[0]))], 0u8)
            @Expect(f.producer.diag.GetErrorCount(), 0u64)
        } finally { f.Close() }
    }

    @TestCase
    func RecursiveSignaturesReuseReservedShells(): Unit {
        let f = IndexFixture()
        try {
            let loader = f.Loader()
            @Assert(loader.LoadPackageDependencies(f.bytes))
            let index = loader.GetPackageIndex().getOrThrow()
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
                @Expect(index.SlotStates()[Int64(index.SlotForWire(wire))], 2u8)
            }
            let unused = index.LookupByName("unused")[0]
            @Expect(index.SlotStates()[Int64(index.SlotForWire(unused))], 0u8)
        } finally { f.Close() }
    }

    @TestCase
    func MalformedSignatureRollsBackAndDiagnosesOnce(): Unit {
        let f = IndexFixture()
        try {
            let loader = f.Loader()
            let reader = CjoFlatBuffer(f.bytes)
            f.CorruptReturnType("BY")
            let key = reader.StringField(f.DeclTable("BY"), 30)
            @Assert(loader.LoadPackageDependencies(f.bytes))
            let index = loader.GetPackageIndex().getOrThrow()
            let wire = index.LookupByName("BY")[0]
            @Expect(loader.MaterializeDeclByWireIndex(wire).isNone())
            @Expect(index.SlotStates()[Int64(index.SlotForWire(wire))], 3u8)
            @Expect(!f.exports.get("indexed").getOrThrow().contains(key))
            @Expect(loader.MaterializeDeclByWireIndex(wire).isNone())
            @Expect(f.producer.diag.GetErrorCount(), 1u64)
            f.producer.diag.AsBasicDiagnosticEngine().Reset()
            let invalid = f.Loader()
            @Expect(!invalid.LoadPackageDependencies([1u8, 2u8]))
            @Expect(invalid.GetPackageIndex().isNone())
            @Expect(f.producer.diag.GetErrorCount(), 1u64)
        } finally { f.Close() }
    }

    @TestCase
    func NamedImportRejectsUnrelatedInvalidDeclType(): Unit {
        let f = IndexFixture()
        try {
            let field = CjoFlatBuffer(f.bytes).TableField(f.DeclTable("BY"), 26)
            for (i in 0..4) { f.bytes[field + i] = 255 }
            SourceFile.writeTo(f.root + "/indexed.cjo", f.bytes)
            let consumer = IndexCompiler(f.root, "client.cj",
                "package client\nimport indexed.Az\npublic func call(): Int64 { Az(1) }")
            @Assert(!consumer.Compile(stage: CompileStage.MANGLING))
            let diagnostics = consumer.diag.AsBasicDiagnosticEngine().GetCategoryDiagnostic(DiagCategory.IMPORT_PACKAGE)
            @Assert(diagnostics.size, 1)
            @Expect(diagnostics[0].errorMessage,
                "failed to decode imported package 'indexed': FlatBuffer type index 4294967295 exceeds the package type count")
        } finally { f.Close() }
    }

    @TestCase
    func SelectiveAnnotationUsesPublishedConstructorType(): Unit {
        let f = IndexFixture(extraSource: """
            @Annotation
            public class Tag { public const init() {} }
            public func tagged(): Int64 { 1 }
            """)
        try {
            // Serialize a resolved local constructor reference without initializing the process-wide macro runtime.
            let pkg = f.producer.GetSourcePackages()[0]
            let decls = HashMap<String, Decl>()
            for (decl in pkg.files[0].decls) { decls[decl.identifier.Val()] = decl }
            let tag = (decls.get("Tag").getOrThrow() as ClassDecl).getOrThrow()
            let target = tag.GetMemberDeclPtrs()[0]
            @Assert(target.TestAttr(Attribute.CONSTRUCTOR))
            let annotation = Annotation()
            annotation.kind = AstAnnotationKind.CUSTOM
            annotation.identifier = tag.identifier
            annotation.isCompileTimeVisible = true
            annotation.baseExpr = Some(CreateRefExpr(target))
            decls.get("tagged").getOrThrow().annotations.add(annotation)
            let loader = f.Loader()
            let data = SerializePackageToCjoFlatBuffer(pkg, "", f.producer.importManager.getOrThrow(), false,
                f.producer.invocation.globalOptions.optimizationLevel, diag: f.producer.diag)
            @Assert(loader.LoadPackageDependencies(data))
            let tagged = loader.MaterializeByName("tagged")[0]
            let base = tagged.annotations[0].baseExpr.getOrThrow()
            let ctor = base.GetTarget().getOrThrow()
            @Expect(ctor.TestAttr(Attribute.CONSTRUCTOR))
            @Expect(ctor.GetTy().getOrThrow() is FuncTy)
            @Expect(base.GetTy().getOrThrow() == ctor.GetTy().getOrThrow())
        } finally { f.Close() }
    }

    @TestCase
    func RolledBackNominalTypeDropsItsShell(): Unit {
        let f = IndexFixture()
        try {
            f.CorruptReturnType("BY")
            let loader = f.Loader()
            @Assert(loader.LoadPackageDependencies(f.bytes))
            let nominal = CjoFlatBuffer(f.bytes).U32Field(f.DeclTable("Left"), 26, 0)
            loader.ReserveNamedImports(HashSet<String>(["Left", "BY"]))
            @Assert(Ty.GetDeclPtrOfTy(Some(loader.LoadType(nominal))).isSome())
            loader.LoadRefs()
            @Assert(f.producer.diag.GetErrorCount(), 1u64)
            @Expect(Ty.GetDeclPtrOfTy(Some(loader.LoadType(nominal))).isNone())
        } finally { f.Close() }
    }

    @TestCase
    func PeerTypeCacheDropsRolledBackShell(): Unit {
        let f = IndexFixture()
        try {
            SourceFile.writeTo(f.root + "/indexed.cjo", f.bytes)
            let client = IndexCompiler(f.root, "client.cj",
                "package client\nimport indexed.Left\npublic func echo(x: Left): Left { x }")
            @Assert(client.Compile(stage: CompileStage.MANGLING))
            let data = client.ExportAST(false, client.GetSourcePackages()[0])
            let reader = f.Loader(name: "client")
            let owner = f.Loader()
            f.CorruptReturnType("BY")
            @Assert(reader.LoadPackageDependencies(data))
            @Assert(owner.LoadPackageDependencies(f.bytes))
            let peers = HashMap<String, CjoSignatureMaterializer>([("client", reader), ("indexed", owner)])
            reader.SetPeerLoaders(peers)
            owner.SetPeerLoaders(peers)

            let index = reader.GetPackageIndex().getOrThrow()
            let echo = index.Row(index.SlotForWire(index.LookupByName("echo")[0]))
            let flat = CjoFlatBuffer(data)
            let body = flat.OffsetField(flat.OffsetField(Int64(echo.tableOffset), 38), 4)
            let nominal = flat.U32Field(body, 6, 0)
            let leftKey = CjoFlatBuffer(f.bytes).StringField(f.DeclTable("Left"), 30)
            let owned = owner.GetPackageIndex().getOrThrow()
            let slot = Int64(owned.SlotForWire(owned.LookupByName("Left")[0]))
            owner.ReserveNamedImports(HashSet<String>(["Left", "BY"]))
            @Assert(owned.SlotStates()[slot], 1u8)
            let shell = f.exports.get("indexed").getOrThrow().get(leftKey).getOrThrow()
            @Assert(Ty.GetDeclPtrOfTy(Some(reader.LoadType(nominal))).getOrThrow(), shell)
            for (state in index.SlotStates()) { @Assert(state, 0u8) }

            owner.LoadRefs()
            @Assert(owned.SlotStates()[slot], 3u8)
            @Assert(f.producer.diag.GetErrorCount(), 1u64)
            var message = ""
            try {
                reader.LoadType(nominal)
            } catch (error: IllegalStateException) { message = error.message }
            @Expect(message, "failed CJO dependency 'indexed'")
        } finally { f.Close() }
    }

    @TestCase
    func FailedIncrementalLoadRemovesOnlyNewExports(): Unit {
        let f = IndexFixture()
        try {
            f.CorruptReturnType("BY")
            let reader = CjoFlatBuffer(f.bytes)
            let table = f.DeclTable("BY")
            let loader = f.Loader()
            @Assert(loader.LoadPackageDependencies(f.bytes))
            let pkg = f.producer.GetSourcePackages()[0]
            let matched = HashMap<String, Decl>()
            for (decl in pkg.files[0].decls) {
                if (decl.identifier.Val() == "BY") {
                    decl.toBeCompiled = false
                    matched[reader.StringField(table, 32)] = decl
                }
            }
            @Assert(matched.size, 1)
            let exports = f.exports.get("indexed").getOrThrow()
            let existing = FuncDecl()
            exports["existing"] = existing
            var message = ""
            try {
                loader.LoadCachedTypeForPackage(pkg, matched)
            } catch (error: Exception) { message = error.message }
            @Expect(message, "FlatBuffer type index 4294967295 exceeds the package type count")
            @Expect(exports.size, 1)
            @Expect(exports.get("existing").getOrThrow(), existing)
        } finally { f.Close() }
    }

    @TestCase
    func RemovePackageReleasesIndexedLoader(): Unit {
        let f = IndexFixture()
        try {
            let manager = f.producer.importManager.getOrThrow()
            let core = manager.GetPackage("std.core").getOrThrow()
            @Assert(manager.HasIndexedLoader("std.core"))
            manager.RemovePackage("std.core", core)
            @Expect(!manager.HasIndexedLoader("std.core"))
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

@Test
class CjoPackageIndexJobsParityTest {
    private func Build(bytes: Array<UInt8>, jobs: Int64): CjoPackageIndex {
        let reader = CjoFlatBuffer(bytes)
        let vec = reader.VectorField(reader.RootTable(), 20)
        return CjoPackageIndex(reader, vec, false, false, jobs)
    }

    private func Seq(values: ArrayList<UInt32>): String {
        var text = ""
        for (value in values) { text += "${value}," }
        return text
    }

    @TestCase
    func UpperBoundOrderAndImportedRefsKeepWireBytesAcrossJobs(): Unit {
        // Four upper bounds drive the writer's sorted upper-bound insertion, and the std.core
        // references are resolved on load through the per-import-slot export map.
        let f = IndexFixture(extraSource: """
            public interface Pc {}
            public interface Pa {}
            public interface Pb {}
            public func pick<T>(x: T): T where T <: Pc & Pa & Pb & ToString { x }
            public func show(x: String, y: String): String { x + y }
            public func twice<T>(x: T): (T, T) { (x, x) }
            """)
        try {
            let pkg = f.producer.GetSourcePackages()[0]
            let im = f.producer.importManager.getOrThrow()
            let level = f.producer.invocation.globalOptions.optimizationLevel
            let _ = SerializePackageToCjoFlatBuffer(pkg, "", im, false, level, diag: f.producer.diag)
            let first = SerializePackageToCjoFlatBuffer(pkg, "", im, false, level, diag: f.producer.diag)
            let second = SerializePackageToCjoFlatBuffer(pkg, "", im, false, level, diag: f.producer.diag)
            @Assert(first.size, second.size)
            var firstMismatch: Int64 = -1
            for (i in 0..first.size) {
                if (first[i] != second[i]) {
                    firstMismatch = i
                    break
                }
            }
            @Expect(firstMismatch, -1)
            let serial = Build(second, 1)
            let parallel = Build(second, 4)
            @Expect(Seq(parallel.EnumerateTopLevel()), Seq(serial.EnumerateTopLevel()))
            @Expect(Seq(parallel.LookupByName("show")), Seq(serial.LookupByName("show")))
            @Expect(Seq(parallel.LookupByName("pick")), Seq(serial.LookupByName("pick")))
            @Expect(serial.LookupByName("show").size, 1)
            @Expect(serial.LookupByName("pick").size, 1)
            // Decl positions decode consistently: begin (slot 14), end (16) and identifier (20)
            // structs keep their line at +8 and column at +12; all three decls are one-liners.
            let reader = CjoFlatBuffer(second)
            var previousLine: Int64 = -1
            for (name in ["pick", "show", "twice"]) {
                let wire = serial.LookupByName(name)[0]
                let table = Int64(serial.Row(serial.SlotForWire(wire)).tableOffset)
                let beginLine = reader.I32At(reader.TableField(table, 14) + 8)
                let beginColumn = reader.I32At(reader.TableField(table, 14) + 12)
                @Expect(reader.I32At(reader.TableField(table, 16) + 8), beginLine)
                @Expect(reader.I32At(reader.TableField(table, 20) + 8), beginLine)
                @Expect(reader.I32At(reader.TableField(table, 20) + 12) > beginColumn, true)
                @Expect(reader.I32At(reader.TableField(table, 16) + 12) > beginColumn, true)
                if (previousLine >= 0) {
                    @Expect(beginLine, previousLine + 1)
                }
                previousLine = beginLine
            }
            let loader = f.Loader()
            @Assert(loader.LoadPackageDependencies(second))
            @Expect(loader.MaterializeByName("show").size, 1)
            @Expect(loader.MaterializeByName("Az").size, 2)
            @Expect(f.producer.diag.GetErrorCount(), 0u64)
        } finally { f.Close() }
    }

    @TestCase
    func SerialAndParallelIndexBuildsAreIdentical(): Unit {
        let f = IndexFixture(extraSource: "public const func body(): Int64 { 42 }")
        try {
            let reader = CjoFlatBuffer(f.bytes)
            let vec = reader.VectorField(reader.RootTable(), 20)
            let count = reader.VectorLength(vec)
            let serial = Build(f.bytes, 1)
            for (jobs in [2, 4, 7]) {
                let parallel = Build(f.bytes, jobs)
                @Expect(Seq(parallel.EnumerateTopLevel()), Seq(serial.EnumerateTopLevel()))
                @Expect(Seq(parallel.ImplicitAndExtendSlots()), Seq(serial.ImplicitAndExtendSlots()))
                for (i in 0..count) {
                    let left = serial.Row(UInt32(i))
                    let right = parallel.Row(UInt32(i))
                    @Expect(right.wireDeclIndex, left.wireDeclIndex)
                    @Expect(right.tableOffset, left.tableOffset)
                    @Expect(right.flags, left.flags)
                    @Expect(right.nameHash, left.nameHash)
                    @Expect(right.nextNameSlot, left.nextNameSlot)
                    @Expect(right.nextExportSlot, left.nextExportSlot)
                    let table = reader.VectorOffsetElement(vec, i)
                    let name = reader.StringField(table, 18)
                    @Expect(Seq(parallel.LookupByName(name)), Seq(serial.LookupByName(name)))
                    let exportId = reader.StringField(table, 30)
                    if (!exportId.isEmpty()) {
                        @Expect(parallel.LookupByExportId(exportId), serial.LookupByExportId(exportId))
                        @Expect(serial.LookupByExportId(exportId) != 0u32, true)
                    }
                }
            }
        } finally {
            f.Close()
        }
    }
}

@Test
class CjoPrebuiltArtifactsParityTest {
    private func Seq(values: ArrayList<UInt32>): String {
        var text = ""
        for (value in values) { text += "${value}," }
        return text
    }

    // Mirrors CjoSignatureMaterializer.BuildDeclIndex on the owner thread with all jobs.
    private func Reference(bytes: Array<UInt8>): CjoPackageIndex {
        let reader = CjoFlatBuffer(bytes)
        let root = reader.RootTable()
        let vec = reader.VectorField(root, 20)
        let macroPkg = reader.U8Field(root, 26, 0u8) != 0u8
        return CjoPackageIndex(reader, vec, false, macroPkg, 4)
    }

    private func ExpectSameIndex(bytes: Array<UInt8>, left: CjoPackageIndex, right: CjoPackageIndex): Unit {
        let reader = CjoFlatBuffer(bytes)
        let vec = reader.VectorField(reader.RootTable(), 20)
        @Expect(Seq(right.EnumerateTopLevel()), Seq(left.EnumerateTopLevel()))
        @Expect(Seq(right.ImplicitAndExtendSlots()), Seq(left.ImplicitAndExtendSlots()))
        for (i in 0..reader.VectorLength(vec)) {
            let lhs = left.Row(UInt32(i))
            let rhs = right.Row(UInt32(i))
            @Expect(rhs.wireDeclIndex, lhs.wireDeclIndex)
            @Expect(rhs.tableOffset, lhs.tableOffset)
            @Expect(rhs.flags, lhs.flags)
            @Expect(rhs.nameHash, lhs.nameHash)
            @Expect(rhs.nextNameSlot, lhs.nextNameSlot)
            @Expect(rhs.nextExportSlot, lhs.nextExportSlot)
            let table = reader.VectorOffsetElement(vec, i)
            let name = reader.StringField(table, 18)
            @Expect(Seq(right.LookupByName(name)), Seq(left.LookupByName(name)))
            let exportId = reader.StringField(table, 30)
            if (!exportId.isEmpty()) {
                @Expect(right.LookupByExportId(exportId), left.LookupByExportId(exportId))
            }
        }
    }

    @TestCase
    func SerialAndParallelPrebuildBatchesAreIdentical(): Unit {
        let first = IndexFixture()
        let second = IndexFixture(extraSource: "public const func body(): Int64 { 42 }")
        try {
            let corrupt = first.bytes[0..first.bytes.size / 2].clone()
            let buffers = ArrayList<Array<UInt8>>([first.bytes, second.bytes, corrupt, first.bytes])
            let serial = PrebuildCjoArtifactsBatch(buffers, false, 1)
            let parallel = PrebuildCjoArtifactsBatch(buffers, false, 4)
            @Expect(serial.size, buffers.size)
            @Expect(parallel.size, buffers.size)
            for (slot in 0..buffers.size) {
                let lhs = serial[slot]
                let rhs = parallel[slot]
                @Expect(rhs.dataSize, buffers[slot].size)
                @Expect(rhs.dataSize, lhs.dataSize)
                @Expect(rhs.verified, lhs.verified)
                @Expect(rhs.vector, lhs.vector)
                @Expect(rhs.macroPkg, lhs.macroPkg)
                @Expect(rhs.packageName, lhs.packageName)
                @Expect(rhs.index.isSome(), lhs.index.isSome())
                if (slot == 2) {
                    // A buffer that fails verification never carries an index; the owner rediagnoses it.
                    @Expect(rhs.verified, false)
                    @Expect(rhs.index.isNone(), true)
                    continue
                }
                @Expect(rhs.verified, true)
                @Expect(rhs.packageName, "indexed")
                let reference = Reference(buffers[slot])
                if (let Some(serialIndex) <- lhs.index) { ExpectSameIndex(buffers[slot], reference, serialIndex) }
                if (let Some(parallelIndex) <- rhs.index) {
                    ExpectSameIndex(buffers[slot], reference, parallelIndex)
                } else {
                    @Expect(rhs.index.isSome(), true)
                }
            }
            // A lone buffer is only verified; its index stays on the serial all-jobs path.
            let single = PrebuildCjoArtifactsBatch(ArrayList<Array<UInt8>>([second.bytes]), false, 4)
            @Expect(single.size, 1)
            @Expect(single[0].verified, true)
            @Expect(single[0].index.isNone(), true)
        } finally {
            second.Close()
            first.Close()
        }
    }
}

// One independent slot per buffer, collected in input order regardless of completion order.
private func PrebuildCjoArtifactsBatch(buffers: ArrayList<Array<UInt8>>, source: Bool,
    jobs: Int64): ArrayList<PrebuiltCjoArtifacts> {
    let out = ArrayList<PrebuiltCjoArtifacts>()
    let buildIndex = buffers.size >= 2
    if (jobs <= 1 || buffers.size < 2) {
        for (buffer in buffers) { out.add(PrebuildCjoArtifacts(buffer, source, buildIndex)) }
        return out
    }
    let queue = TaskQueue(jobs)
    let results = ArrayList<TaskResult<PrebuiltCjoArtifacts>>()
    for (buffer in buffers) {
        results.add(queue.AddTask<PrebuiltCjoArtifacts>({ => PrebuildCjoArtifacts(buffer, source, buildIndex) }))
    }
    queue.RunAndWaitForAllTasksCompleted()
    for (result in results) { out.add(result.get()) }
    return out
}
