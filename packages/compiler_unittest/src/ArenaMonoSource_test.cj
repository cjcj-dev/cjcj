package cjcj::compiler_unittest

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::chir.{ChirArenaVerifier, ChirFuncArena, ExprKind, ArenaExprKind, TypeKind, TypeKindIndex}
import cjcj::ast.ASTCloner
import cjcj::option.{MockMode, OptimizationLevel}
import std.env.getVariable
import std.fs.Directory as FSDirectory
import std.fs.File as FSFile
import std.fs.removeIfExists
import cjcj::frontend.{CompilerInstance as FrontendInstance, CompilerInvocation, CompileStage, DiagnosticEngine as FrontendDiag}
import cjcj::option.{CandidateEmitCHIRPhase, OutputMode}
import cjcj::utils.{FileUtil, OverflowStrategy, OverflowStrategyIndex}

@Test
class ArenaMonoSourceTest {
    private func CompileFixture(dir: String, name: String, source: String, mock!: Bool = false): FrontendInstance {
        let file = dir + "/" + name + ".cj"
        FSFile.writeTo(file, source.toArray())
        let invocation = CompilerInvocation()
        let opts = invocation.globalOptions
        opts.cangjieHome = getVariable("CANGJIE_HOME").getOrThrow()
        opts.executablePath = opts.cangjieHome + "/bin/cjc"
        opts.srcFiles.add(file)
        opts.importPaths.add(dir)
        opts.output = dir + "/" + name + ".a"
        opts.outputMode = OutputMode.STATIC_LIB
        opts.optimizationLevel = OptimizationLevel.O2
        opts.disableCodeGen = true
        if (mock) {
            opts.mock = MockMode.ON
            opts.enableCompileTest = true
        }
        opts.SetCompilationCachedPath()
        opts.UpdateCachedDirName(name)
        let ci = FrontendInstance(invocation, FrontendDiag())
        ci.buildTrie = false
        ci.importManager.getOrThrow().SetSourceCodeImportStatus(true)
        @Assert(ci.Compile(stage: CompileStage.DESUGAR_AFTER_SEMA))
        let clones = ASTCloner.GetCloneCount()
        @Assert(ci.PerformGenericInstantiation())
        @Expect(ASTCloner.GetCloneCount(), clones)
        @Assert(ci.PerformOverflowStrategy())
        @Assert(ci.PerformMangling())
        return ci
    }

    @TestCase
    func concreteSourceBodiesAndCrossPackageClosures(): Unit {
        let dir = FSDirectory.createTemp(getVariable("TMPDIR") ?? "/tmp").toString()
        try {
            let dep = CompileFixture(dir, "dep", """
                package dep
                @Frozen
                public func outer<T>(x: T): T {
                    func inner<U>(a: T, b: U, fallback!: ?T = None): T { a }
                    let closure = { => inner<Bool>(x, true) }
                    closure()
                }
                """)
            @Assert(FileUtil.WriteBufferToASTFile(dir + "/dep.cjo", dep.ExportAST(false, dep.GetSourcePackages()[0])))
            let ci = CompileFixture(dir, "use", """
                package use
                import dep.*
                class Cell<T> {
                    var stored: T
                    init(x: T) { stored = x }
                    public mut prop value: T { get() { stored } set(x) { stored = x } }
                    func myself(): This { this }
                }
                extend<T> Cell<T> {
                    func identity(x: T): T { this.myself().value = x; this.value }
                }
                enum Chain<T> { | End | More(Link<T>) }
                struct Link<T> {
                    let next: Chain<T>
                    init(x: Chain<T>) { next = x }
                }
                const func first<T>(x: T): T { x }
                func check<T>(x: T): Bool { match (x) { case _: Int64 => true case _ => false } }
                @OverflowWrapping
                func wrap<T>(x: Int64): Int64 { x + 1 }
                @OverflowSaturating
                func sat<T>(x: Int64): Int64 { -x }
                @OverflowThrowing
                func checked<T>(x: Int64): Int64 { x + 1 }
                func same<T>(x: T, y: T): Bool where T <: Equatable<T> { x == y }
                public func probe(): Int64 {
                    let chain = Chain<Int64>.More(Link<Int64>(Chain<Int64>.End))
                    let value = Cell<Int64>(3).identity(outer<Int64>(first<Int64>(7)))
                    if (same(value, value) && check(value) && !check(false)) {
                        wrap<Bool>(value) + sat<Bool>(value) + checked<Bool>(value)
                    } else { 0 }
                }
                """)
            let pkg = ci.GetSourcePackages()[0]
            @Assert(pkg.genericInstantiatedDecls.isEmpty())
            let catalog = pkg.monoCatalog.getOrThrow()
            ci.invocation.globalOptions.emitCHIRPhase = CandidateEmitCHIRPhase.RAW
            @Assert(ci.PerformCHIRCompilation())
            let arena = ci.chirData.getOrThrow().GetArenaPackage().getOrThrow()
            let observed = HashSet<String>()
            for (item in catalog.funcItems) {
                let name = item.genericDecl.identifier.Val()
                if (!["wrap", "sat", "checked", "same", "check", "first", "identity", "outer"].contains(name)) { continue }
                let fn = ci.chirData.getOrThrow().GetCurrentRealCHIRPackage().getOrThrow().GetGlobalFunctions().toArray()
                    .filter({ f => f.GetIdentifierWithoutPrefix() == item.mangledName })[0]
                let body = arena.GetBody(arena.FindFunctionId(fn).getOrThrow()).getOrThrow()
                ChirArenaVerifier.Verify(body)
                observed.add(name)
                if (name == "first") { @Expect(item.isConst) }
                if (name == "same") { @Expect(HasOperation(body, ExprKind.EQUAL)) }
                if (name == "check") { @Expect(!HasOperation(body, ExprKind.INSTANCEOF)) }
                if (name == "wrap" || name == "sat" || name == "checked") {
                    let strategy = if (name == "wrap") { OverflowStrategy.WRAPPING }
                        else if (name == "sat") { OverflowStrategy.SATURATING } else { OverflowStrategy.THROWING }
                    @Expect(HasOperation(body, if (name == "sat") { ExprKind.NEG } else { ExprKind.ADD }, strategy: strategy))
                }
            }
            @Expect(observed.size, 8)
        } finally {
            removeIfExists(dir, recursive: true)
        }
    }

    @TestCase
    func localGenericFunctionInGlobalInitializer(): Unit {
        CompileToRawCHIR("""
            package mono_source
            let value = { =>
                func id<T>(v: T): T { v }
                id<Int64>(1)
            }()
            public func probe(): Int64 { value }
            """)
    }

    @TestCase
    func localFunctionInGenericMemberInitializer(): Unit {
        CompileToRawCHIR("""
            package mono_source
            class Box<T> {
                let f = { x: T =>
                    func id(v: T): T { v }
                    id(x)
                }
                init() {}
                func apply(x: T): T { f(x) }
            }
            public func probe(): Int64 { Box<Int64>().apply(1) }
            """)
    }

    @TestCase
    func genericInterfaceMethodOnStruct(): Unit {
        CompileToRawCHIR("""
            package mono_source
            interface I { func f<V>(y: V): V }
            struct S <: I {
                public func f<V>(y: V): V { y }
            }
            func invoke<T>(x: T): Int64 where T <: I { x.f<Int64>(42) }
            public func probe(): Int64 { invoke<S>(S()) }
            """)
    }

    @TestCase
    func genericInterfaceMethodOnGenericExtend(): Unit {
        CompileToRawCHIR("""
            package mono_source
            interface I { func f<V>(y: V): V }
            struct G<A> {
                let value: A
                init(value: A) { this.value = value }
            }
            extend<A> G<A> <: I {
                public func f<V>(y: V): V {
                    let value: A = this.value
                    y
                }
            }
            func invoke<T>(x: T): Int64 where T <: I { x.f<Int64>(42) }
            public func probe(): Int64 { invoke<G<Bool>>(G<Bool>(true)) }
            """)
    }

    @TestCase
    func frozenInterfaceImplementationIsRetained(): Unit {
        let dir = FSDirectory.createTemp(getVariable("TMPDIR") ?? "/tmp").toString()
        try {
            let dep = CompileFixture(dir, "dep", """
                package dep
                public interface I { func read(): Int64 }
                public struct S <: I {
                    public init() {}
                    @Frozen
                    public func read(): Int64 { 42 }
                }
                """)
            @Assert(FileUtil.WriteBufferToASTFile(dir + "/dep.cjo", dep.ExportAST(false, dep.GetSourcePackages()[0])))
            let ci = CompileFixture(dir, "use", """
                package use
                import dep.*
                func invoke<T>(x: T): Int64 where T <: I { x.read() }
                public func probe(): Int64 { invoke<S>(S()) }
                """)
            let pkg = ci.GetSourcePackages()[0]
            let catalog = pkg.monoCatalog.getOrThrow()
            @Expect(catalog.usedSrcImportedDecls.toArray().any({ decl => decl.identifier.Val() == "read" }))
            ci.invocation.globalOptions.emitCHIRPhase = CandidateEmitCHIRPhase.RAW
            @Assert(ci.PerformCHIRCompilation())
        } finally {
            removeIfExists(dir, recursive: true)
        }
    }

    private func CompileToRawCHIR(source: String, check!: (FrontendInstance) -> Unit = { _ => () }): Unit {
        let dir = FSDirectory.createTemp(getVariable("TMPDIR") ?? "/tmp").toString()
        try {
            let ci = CompileFixture(dir, "mono_source", source)
            ci.invocation.globalOptions.emitCHIRPhase = CandidateEmitCHIRPhase.RAW
            @Assert(ci.PerformCHIRCompilation())
            check(ci)
        } finally {
            removeIfExists(dir, recursive: true)
        }
    }

    @TestCase
    func primitiveRangeOperandsUseScalarLoops(): Unit {
        let dir = FSDirectory.createTemp(getVariable("TMPDIR") ?? "/tmp").toString()
        try {
            let ci = CompileFixture(dir, "range_source", """
                package range_source
                public func literal(start: Int64, end: Int64): Int64 {
                    var result = 0
                    for (i in start..end : 3) { result += i }
                    result
                }
                public func stored(range: Range<UInt8>): UInt64 {
                    var result = 0u64
                    for (i in range) { result += UInt64(i) }
                    result
                }
                public func nonInteger(range: Range<Rune>): UInt64 {
                    var result = 0u64
                    for (i in range) { result += UInt64(UInt32(i)) }
                    result
                }
                """)
            ci.invocation.globalOptions.emitCHIRPhase = CandidateEmitCHIRPhase.RAW
            @Assert(ci.PerformCHIRCompilation())
            let data = ci.chirData.getOrThrow()
            let arena = data.GetArenaPackage().getOrThrow()
            let observed = HashSet<String>()
            for (fn in data.GetCurrentRealCHIRPackage().getOrThrow().GetGlobalFunctions()) {
                let name = fn.GetSrcCodeIdentifier()
                if (!["literal", "stored", "nonInteger"].contains(name)) { continue }
                let body = arena.GetBody(arena.FindFunctionId(fn).getOrThrow()).getOrThrow()
                ChirArenaVerifier.Verify(body)
                observed.add(name)
                if (name == "nonInteger") {
                    @Expect(HasOperation(body, ExprKind.INVOKE))
                } else {
                    @Expect(HasOperation(body, ExprKind.MOD))
                    @Expect(!HasOperation(body, ExprKind.INVOKE))
                    @Expect(!HasOperation(body, ExprKind.BOX))
                }
            }
            @Expect(observed.size, 3)
        } finally {
            removeIfExists(dir, recursive: true)
        }
    }

    @TestCase
    func primitiveRangeBoundsCanExit(): Unit {
        CompileToRawCHIR("""
            package mono_source
            public func throwingStart(): Int64 {
                for (i in (throw Exception("start"))..10 : 2) { return i }
                return 0
            }
            public func returningStop(): Int64 {
                for (i in 0..(return 1) : 2) { return i }
                return 0
            }
            """, check: { ci =>
            let data = ci.chirData.getOrThrow()
            let arena = data.GetArenaPackage().getOrThrow()
            let functions = data.GetCurrentRealCHIRPackage().getOrThrow().GetGlobalFunctions().toArray()
            let nothing = UInt8(TypeKindIndex(TypeKind.TYPE_NOTHING))
            for (name in ["throwingStart", "returningStop"]) {
                let fn = functions.filter({ fn => fn.GetSrcCodeIdentifier() == name })[0]
                let body = arena.GetBody(arena.FindFunctionId(fn).getOrThrow()).getOrThrow()
                ChirArenaVerifier.Verify(body)
                let types = body.Types()
                for (expr in 0..body.ExprCount()) {
                    let row = body.ReadExpr(expr)
                    match (ArenaExprKind(row.kind)) {
                        case ExprKind.ALLOCATE =>
                            let refTy = body.ReadValue(row.result).typeId
                            let base = types.TypeArgument(refTy, 0)
                            @Expect(types.ReadType(base).kind != nothing)
                        case ExprKind.LE | ExprKind.GE =>
                            for (operand in 0u32..2u32) {
                                let ty = body.ReadValue(body.Operand(expr, operand)).typeId
                                @Expect(types.ReadType(ty).kind != nothing)
                            }
                        case _ => ()
                    }
                }
            }
        })
    }

    @TestCase
    func concreteCountableStepCanExit(): Unit {
        CompileToRawCHIR("""
            package mono_source
            public func returningStep(): Int64 {
                return 1.next(return 0)
            }
            """, check: { ci =>
            let data = ci.chirData.getOrThrow()
            let arena = data.GetArenaPackage().getOrThrow()
            let fn = data.GetCurrentRealCHIRPackage().getOrThrow().GetGlobalFunctions().toArray()
                .filter({ fn => fn.GetSrcCodeIdentifier() == "returningStep" })[0]
            let body = arena.GetBody(arena.FindFunctionId(fn).getOrThrow()).getOrThrow()
            @Expect(!HasOperation(body, ExprKind.NUMERIC_CAST))
        })
    }

    @TestCase
    func concreteCountableUsesWrappingValueOperations(): Unit {
        let dir = FSDirectory.createTemp(getVariable("TMPDIR") ?? "/tmp").toString()
        try {
            let ci = CompileFixture(dir, "countable_source", """
                package countable_source
                func advance<T>(value: T, step: Int64): T where T <: Countable<T> {
                    value.next(step)
                }
                public func probe(value: UInt8, step: Int64): UInt8 {
                    advance(value, step)
                }
                """)
            let catalog = ci.GetSourcePackages()[0].monoCatalog.getOrThrow()
            let item = catalog.funcItems.toArray().filter({ f => f.genericDecl.identifier.Val() == "advance" })[0]
            ci.invocation.globalOptions.emitCHIRPhase = CandidateEmitCHIRPhase.RAW
            @Assert(ci.PerformCHIRCompilation())
            let data = ci.chirData.getOrThrow()
            let arena = data.GetArenaPackage().getOrThrow()
            let fn = data.GetCurrentRealCHIRPackage().getOrThrow().GetGlobalFunctions().toArray()
                .filter({ f => f.GetIdentifierWithoutPrefix() == item.mangledName })[0]
            let body = arena.GetBody(arena.FindFunctionId(fn).getOrThrow()).getOrThrow()
            @Expect(HasOperation(body, ExprKind.ADD, strategy: OverflowStrategy.WRAPPING))
            @Expect(!HasOperation(body, ExprKind.APPLY))
            @Expect(!HasOperation(body, ExprKind.INVOKE))
            @Expect(!HasOperation(body, ExprKind.BOX))
        } finally {
            removeIfExists(dir, recursive: true)
        }
    }

    @TestCase
    func generatedGenericMockConstructorIsCollected(): Unit {
        let dir = FSDirectory.createTemp(getVariable("TMPDIR") ?? "/tmp").toString()
        try {
            let ci = CompileFixture(dir, "mock_generic", """
                package mock_generic
                import std.unittest.mock.*
                public interface Query<T> {
                    func read(): T
                    func choose<U>(a: U, b: U): U where U <: Equatable<U> { if (a == b) { a } else { b } }
                }
                public func create(): Query<Int64> { mock<Query<Int64>>() }
                """, mock: true)
            let pkg = ci.GetSourcePackages()[0]
            @Expect(pkg.genericInstantiatedDecls.isEmpty())
            @Expect(!pkg.monoCatalog.getOrThrow().mockReplacements.isEmpty())
            ci.invocation.globalOptions.emitCHIRPhase = CandidateEmitCHIRPhase.RAW
            @Assert(ci.PerformCHIRCompilation())
        } finally {
            removeIfExists(dir, recursive: true)
        }
    }

    private func HasOperation(body: ChirFuncArena, kind: ExprKind, strategy!: Option<OverflowStrategy> = None): Bool {
        for (i in 0..body.ExprCount() where ArenaExprKind(body.ReadExpr(i).kind) == kind) {
            if (let Some(expected) <- strategy) {
                if (body.WordAt(body.Payload(i), 0) == UInt64(OverflowStrategyIndex(expected))) { return true }
            } else { return true }
        }
        return false
    }
}
