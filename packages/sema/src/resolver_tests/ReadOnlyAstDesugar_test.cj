package cjcj::sema.resolver_tests

import std.unittest.*
import std.unittest.testmacro.*
import std.time.MonoTime
import cjcj::ast.*
import cjcj::basic.{DiagCategory, DiagKindRefactor}
import cjcj::compiler_unittest.{RequireFirstPackage, TestCompileResult}
import cjcj::frontend.CompileStage
import cjcj::chir.{ArenaExprKind, ExprKind as ChirExprKind, ValId}
import cjcj::option.CandidateEmitCHIRPhase
import cjcj::sema.GenericInstantiation.PartialInstantiation

private let operatorSource = """
    package readonlyoperators

    public class Value {
        public init() {}
        public operator func +(other: Value): Value { other }
        public operator func -(): Value { this }
        public operator func [](index: Int64): Value { this }
        public operator func [](index: Int64, value!: Value): Unit {}
        public operator func ()(value: Value): Value { value }
    }

    public func binary(a: Value, b: Value): Value { a + b }
    public func unary(a: Value): Value { -a }
    public func read(a: Value): Value { a[0] }
    public func write(a: Value, b: Value): Unit { a[0] = b }
    public func compound(a: Value, b: Value): Unit { a[0] += b }
    public func invoke(a: Value, b: Value): Value { a(b) }
    """

private func ParseBeforeSema(source: String): TestCompileResult {
    let result = CompileResolverSource(source, jobs: 1u64, stage: CompileStage.AST_DIFF)
    @Assert(result.ok)
    return result
}

private func ReadBody<T>(decl: FuncDecl): T where T <: Node {
    return (decl.funcBody.getOrThrow().body.getOrThrow().body[0] as T).getOrThrow()
}

private func ReadBody<T>(result: TestCompileResult, name: String): T where T <: Node {
    return ReadBody<T>((FindResolverDecl(result, name) as FuncDecl).getOrThrow())
}

private func HasChild(slot: Option<Expr>, expected: Expr): Bool {
    return slot.map({ actual => actual == expected }) ?? false
}

private func Visits(root: Expr, descendIntoDesugar: Bool, child: Node,
    skip!: Option<Expr> = None): Int64 {
    let count = [0]
    Walker(root, walkExprDesugar: descendIntoDesugar, visitPre: { node: Node =>
        if (node == child) { count[0]++ }
        if ((let Some(pruned) <- skip) && node == pruned) { return VisitAction.SKIP_CHILDREN }
        return VisitAction.WALK_CHILDREN
    }).Walk()
    return count[0]
}

@Test
public class ReadOnlyAstDesugarTest {
    @TestCase
    func binaryRetainsParsedOperands(): Unit {
        let result = ParseBeforeSema(operatorSource)
        let binary = ReadBody<BinaryExpr>(result, "binary")
        let left = binary.leftExpr.getOrThrow()
        let right = binary.rightExpr.getOrThrow()

        @Assert(result.instance.PerformSema())
        @Assert(HasChild(binary.leftExpr, left) && HasChild(binary.rightExpr, right))
        @Assert(binary.desugarExpr.isSome())

        let call = (binary.desugarExpr.getOrThrow() as CallExpr).getOrThrow()
        let member = (call.baseFunc.getOrThrow() as MemberAccess).getOrThrow()
        @Expect(HasChild(member.baseExpr, left) && HasChild(call.args[0].expr, right))
        @Expect(Visits(binary, false, left), 1)
        RecoverToBinaryExpr(binary)
        @Expect(binary.desugarExpr.isNone() && HasChild(binary.leftExpr, left) && HasChild(binary.rightExpr, right))
    }

    @TestCase
    func binaryWalkerFollowsOnlyTheSelectedEdges(): Unit {
        let result = ParseBeforeSema(operatorSource)
        let binary = ReadBody<BinaryExpr>(result, "binary")
        let left = binary.leftExpr.getOrThrow()
        let right = binary.rightExpr.getOrThrow()

        @Assert(result.instance.PerformSema())
        let desugar = binary.desugarExpr.getOrThrow()
        @Expect(Visits(binary, true, left), 1)
        @Expect(Visits(binary, true, right), 1)
        @Expect(Visits(binary, false, desugar), 0)
        // Pruning the rewrite exposes any original edge that identity deduplication would hide.
        @Expect(Visits(binary, true, left, skip: desugar) + Visits(binary, true, right, skip: desugar), 0)
        // The right slot remains populated in both precision controls.
        @Expect(Visits(binary, false, right), 1)
    }

    @TestCase
    func unaryAndSubscriptsRetainParsedChildren(): Unit {
        let result = ParseBeforeSema(operatorSource)
        let unary = ReadBody<UnaryExpr>(result, "unary")
        let operand = unary.expr.getOrThrow()
        let read = ReadBody<SubscriptExpr>(result, "read")
        let readBase = read.baseExpr.getOrThrow()
        let readIndex = read.indexExprs[0]
        let write = ReadBody<AssignExpr>(result, "write")
        let writeSubscript = (write.leftValue.getOrThrow() as SubscriptExpr).getOrThrow()
        let writeBase = writeSubscript.baseExpr.getOrThrow()
        let writeIndex = writeSubscript.indexExprs[0]
        let writeValue = write.rightExpr.getOrThrow()
        let compound = ReadBody<AssignExpr>(result, "compound")
        let compoundSubscript = (compound.leftValue.getOrThrow() as SubscriptExpr).getOrThrow()
        let compoundBase = compoundSubscript.baseExpr.getOrThrow()
        let compoundIndex = compoundSubscript.indexExprs[0]
        let compoundValue = compound.rightExpr.getOrThrow()

        @Assert(result.instance.PerformSema())
        @Assert(unary.desugarExpr.isSome() && read.desugarExpr.isSome() &&
            write.desugarExpr.isSome() && compound.desugarExpr.isSome())
        @Expect(HasChild(unary.expr, operand))
        @Assert(HasChild(read.baseExpr, readBase) && read.indexExprs.size == 1 && read.indexExprs[0] == readIndex)
        @Assert(write.leftValue.getOrThrow() == writeSubscript &&
            HasChild(writeSubscript.baseExpr, writeBase) &&
            writeSubscript.indexExprs.size == 1 && writeSubscript.indexExprs[0] == writeIndex &&
            HasChild(write.rightExpr, writeValue))
        @Assert(compoundSubscript.indexExprs.size == 1 && compoundSubscript.indexExprs[0] == compoundIndex &&
            HasChild(compound.rightExpr, compoundValue))

        @Expect(Visits(unary, true, operand), 1)
        @Expect(Visits(read, true, readIndex), 1)
        @Expect(Visits(write, true, writeIndex), 1)
        @Expect(Visits(write, true, writeSubscript), 0)
        @Expect(Visits(write, false, writeSubscript), 1)
        RecoverToUnaryExpr(unary)
        RecoverToSubscriptExpr(read)
        RecoverToAssignExpr(write)
        RecoverToAssignExpr(compound)
        @Expect(unary.desugarExpr.isNone() && HasChild(unary.expr, operand))
        @Expect(read.desugarExpr.isNone() && HasChild(read.baseExpr, readBase) &&
            read.indexExprs.size == 1 && read.indexExprs[0] == readIndex)
        @Expect(write.desugarExpr.isNone() && HasChild(writeSubscript.baseExpr, writeBase) &&
            writeSubscript.indexExprs.size == 1 && writeSubscript.indexExprs[0] == writeIndex &&
            HasChild(write.rightExpr, writeValue))
        @Expect(compound.desugarExpr.isNone() && HasChild(compoundSubscript.baseExpr, compoundBase) &&
            compoundSubscript.indexExprs.size == 1 && compoundSubscript.indexExprs[0] == compoundIndex &&
            HasChild(compound.rightExpr, compoundValue))
        @Expect(compoundBase.mapExpr.isNone() && compoundIndex.mapExpr.isNone())
    }

    @TestCase
    func tupleAssignmentStillChecksItsSourceOperands(): Unit {
        let result = ParseBeforeSema("""
            package readonlytupleassign
            func next(value: Int64): ?(Int64, Int64) { Some((value, value + 1)) }
            public func tuplePair(value: Int64): (Int64, Int64) {
                var a = 0
                var b = 0
                (a, b) = next(value) ?? return (0, 0)
                (a, b)
            }
            """)
        @Assert(result.instance.PerformSema())
    }

    @TestCase
    func callAndBuiltinConstructorsRetainParsedArguments(): Unit {
        let result = ParseBeforeSema(operatorSource + """
            public func array(): Array<Int64> { Array<Int64>(2, repeat: 7) }
            public type Vector = VArray<Int64, $2>
            public func varray(): Vector { Vector(repeat: 7) }
            public func collect(values: Array<Int64>): Int64 { values.size }
            public func variadic(): Int64 { collect(1, 2) }
            public class Variadic {
                public operator func ()(values: Array<Int64>): Int64 { values.size }
            }
            public func invokeVariadic(a: Variadic): Int64 { a(1, 2) }
            """)
        let call = ReadBody<CallExpr>(result, "invoke")
        let array = ReadBody<CallExpr>(result, "array")
        let varray = ReadBody<CallExpr>(result, "varray")
        let variadic = ReadBody<CallExpr>(result, "variadic")
        let invokeVariadic = ReadBody<CallExpr>(result, "invokeVariadic")
        let calls = [call, array, varray, variadic, invokeVariadic]
        let bases = calls.map({ expr => expr.baseFunc.getOrThrow() })
        let args = calls.map({ expr => expr.args.toArray() })
        let values = args.map({ list => list.map({ arg => arg.expr.getOrThrow() }) })

        @Assert(result.instance.PerformSema())
        @Expect(call.desugarExpr.getOrThrow() is CallExpr)
        @Expect(array.desugarExpr.isNone())
        @Expect(varray.desugarExpr.getOrThrow() is ArrayExpr)
        @Expect(variadic.callKind == CallKind.CALL_VARIADIC_FUNCTION)
        @Expect(invokeVariadic.desugarExpr.getOrThrow() is CallExpr)
        for (i in 0..calls.size) {
            let expr = calls[i]
            @Assert(HasChild(expr.baseFunc, bases[i]) && expr.args.size == args[i].size)
            @Expect(Visits(expr, true, bases[i]), 1)
            @Expect(Visits(expr, false, bases[i]), 1)
            for (j in 0..args[i].size) {
                let arg = args[i][j]
                @Expect(expr.args[j] == arg)
                @Expect(HasChild(arg.expr, values[i][j]))
                @Expect(Visits(expr, false, arg), 1)
                @Expect(Visits(expr, true, values[i][j]), 1)
            }
            RecoverToCallExpr(expr)
            @Expect(expr.desugarExpr.isNone() && HasChild(expr.baseFunc, bases[i]) && expr.args.size == args[i].size)
            for (j in 0..args[i].size) {
                @Expect(expr.args[j] == args[i][j])
            }
        }
        @Expect(variadic.callKind != CallKind.CALL_VARIADIC_FUNCTION)
        @Expect(invokeVariadic.callKind != CallKind.CALL_VARIADIC_FUNCTION)
    }

    @TestCase
    func variadicBoxingUsesPackedArguments(): Unit {
        let result = ParseBeforeSema("""
            package readonlyvariadicbox
            func take(xs: Array<Int64>, tag!: ?Int64): Int64 {
                xs[0] + xs[1] + (tag ?? 0)
            }
            public func run(): Int64 { take(1, 2, tag: Some(3)) }
            public func boxed(): ?Int64 {
                let result: ?Int64 = take(1, 2, tag: Some(3))
                result
            }
            """)
        let call = ReadBody<CallExpr>(result, "run")
        let second = call.args[1].expr.getOrThrow()
        let boxed = (ReadBody<VarDecl>(result, "boxed").initializer.getOrThrow() as CallExpr).getOrThrow()

        @Assert(result.instance.PerformSema())
        @Assert(result.instance.PerformDesugarAfterSema())
        let packed = (call.desugarExpr.getOrThrow() as CallExpr).getOrThrow()
        let elements = (packed.args[0].expr.getOrThrow() as ArrayLit).getOrThrow().children
        @Assert(elements.size, 2)
        @Expect(elements[1] == second)
        @Expect(second.TyKind() == TypeKind.TYPE_INT64)
        @Expect(second.desugarExpr.isNone())
        let wrapper = (boxed.desugarExpr.getOrThrow() as CallExpr).getOrThrow()
        @Assert(wrapper.baseFunc.getOrThrow() is RefExpr)
        RecoverToCallExpr(boxed)
        @Expect(HasChild(boxed.desugarExpr, wrapper))
    }

    @TestCase
    func genericEqualityKeepsItsOptionWrapper(): Unit {
        let result = ParseBeforeSema("""
            package readonlygenericequality
            func compare<T>(a: T, b: T): ?Bool where T <: Equatable<T> {
                let equal: ?Bool = a == b
                equal
            }
            public func run(a: Int64, b: Int64): ?Bool { compare<Int64>(a, b) }
            """)
        @Assert(result.instance.PerformSema())
        @Assert(result.instance.PerformDesugarAfterSema())
        let generic = ReadBody<VarDecl>(result, "compare")
        let source = (generic.initializer.getOrThrow() as BinaryExpr).getOrThrow()
        let boxed = (source.desugarExpr.getOrThrow() as CallExpr).getOrThrow()
        @Assert(boxed.baseFunc.getOrThrow() is RefExpr)
        @Assert(boxed.args[0].expr.getOrThrow() is CallExpr)

        @Assert(result.instance.PerformGenericInstantiation())
        let pkg = RequireFirstPackage(result)
        if (let Some(catalog) <- pkg.monoCatalog) {
            let items = catalog.FindByGenericDecl(FindResolverDecl(result, "compare"))
            @Assert(items.size, 1)
            @Expect(HasChild(source.desugarExpr, boxed))
            @Expect((boxed.baseFunc.getOrThrow() as RefExpr).getOrThrow().ref.identifier.Val(), "Some")
            @Expect(boxed.GetTy().getOrThrow().IsCoreOptionType())
            let ci = result.instance
            @Assert(ci.PerformOverflowStrategy() && ci.PerformMangling())
            ci.invocation.globalOptions.emitCHIRPhase = CandidateEmitCHIRPhase.RAW
            @Assert(ci.PerformCHIRCompilation())
            let data = ci.chirData.getOrThrow()
            let arena = data.GetArenaPackage().getOrThrow()
            let fn = data.GetCurrentRealCHIRPackage().getOrThrow().GetGlobalFunctions().toArray()
                .filter({ shell => shell.GetIdentifierWithoutPrefix() == items[0].mangledName })[0]
            let body = arena.GetBody(arena.FindFunctionId(fn).getOrThrow()).getOrThrow()
            var equal: Option<ValId> = None
            var wrapsEqual = false
            for (i in 0..body.ExprCount()) {
                let expr = body.ReadExpr(i)
                if (ArenaExprKind(expr.kind) == ChirExprKind.EQUAL) {
                    @Expect(equal.isNone())
                    equal = expr.result
                }
                if (ArenaExprKind(expr.kind) == ChirExprKind.TUPLE && body.OperandCount(i) == 2) {
                    wrapsEqual = wrapsEqual || equal == Some(body.Operand(i, 1))
                }
            }
            @Expect(wrapsEqual)
            return
        }
        var matches = 0
        for (decl in RequireFirstPackage(result).genericInstantiatedDecls) {
            if (decl.identifier.Val() != "compare") { continue }
            let binding = ReadBody<VarDecl>((decl as FuncDecl).getOrThrow())
            let comparison = (binding.initializer.getOrThrow() as BinaryExpr).getOrThrow()
            let some = comparison.desugarExpr.flatMap({ expr => expr as CallExpr })
            @Assert(some.isSome())
            let constructor = some.getOrThrow()
            let base = (constructor.baseFunc.getOrThrow() as RefExpr).getOrThrow()
            @Expect(base.ref.identifier.Val(), "Some")
            @Expect(constructor.GetTy().getOrThrow().IsCoreOptionType())
            let innerCall = (constructor.args[0].expr.getOrThrow() as CallExpr).getOrThrow()
            let builtin = (innerCall.desugarExpr.getOrThrow() as BinaryExpr).getOrThrow()
            @Expect(builtin.op == TokenKind.EQUAL && builtin.TyKind() == TypeKind.TYPE_BOOLEAN)
            matches++
        }
        @Expect(matches, 1)
    }

    @TestCase
    func operatorChainClonesLinearly(): Unit {
        let depth = 24
        var params = "a0: Value"
        var sum = "a0"
        for (i in 1..=depth) {
            params += ", a${i}: Value"
            sum += " + a${i}"
        }
        let result = ParseBeforeSema(operatorSource + "\npublic func chain(${params}): Value { ${sum} }\n")
        let chain = ReadBody<BinaryExpr>(result, "chain")
        @Assert(result.instance.PerformSema())

        let copiers: Array<(String, (Node, (Node, Node) -> Unit) -> Node)> = [
            ("ASTCloner", { node, visit => ASTCloner.Clone(node, visit) }),
            ("PartialInstantiation", { node, visit => PartialInstantiation.Instantiate(node, visit) })
        ]
        for ((name, copy) in copiers) {
            let limit = 500
            let count = [0]
            let start = MonoTime.now()
            var cloned: Option<BinaryExpr> = None
            try {
                cloned = copy(chain, { _: Node, _: Node =>
                    count[0]++
                    // Bound the allocation count even when testing without memoization.
                    if (count[0] > limit) { throw IllegalStateException("operator chain clone exceeded node budget") }
                }) as BinaryExpr
            } catch (error: IllegalStateException) {
                if (count[0] <= limit) { throw error }
            }
            let elapsed = (MonoTime.now() - start).toNanoseconds()
            println("${name} depth=${depth} clonedNodes=${count[0]} elapsedNs=${elapsed}")
            @Expect(count[0] < limit)
            @Expect(elapsed < 1_000_000_000)
            if (let Some(root) <- cloned) {
                @Expect(root != chain && root != copy(chain, DefaultVisitFunc))
                var current: Expr = root
                for (_ in 0..depth) {
                    let binary = (current as BinaryExpr).getOrThrow()
                    let call = (binary.desugarExpr.getOrThrow() as CallExpr).getOrThrow()
                    let member = (call.baseFunc.getOrThrow() as MemberAccess).getOrThrow()
                    @Expect(HasChild(call.sourceExpr, binary))
                    @Expect(HasChild(call.args[0].expr, binary.rightExpr.getOrThrow()))
                    current = binary.leftExpr.getOrThrow()
                    @Expect(HasChild(member.baseExpr, current))
                }
                @Expect(current is RefExpr)
            }
        }
    }

    @TestCase
    func bodySyntaxVisitsPackedCallArgumentWrappers(): Unit {
        let result = ParseBeforeSema("""
            package readonlypackedwrappers
            func collect(xs: Array<Int64>): Int64 { xs.size }
            public func run(): Int64 { collect(1, 2) }
            """)
        let call = ReadBody<CallExpr>(result, "run")
        let args = call.args.toArray()
        let values = args.map({ arg => arg.expr.getOrThrow() })

        @Assert(result.instance.PerformSema())
        @Assert(call.desugarExpr.isSome() && call.desugarArgs.isNone())
        for (local in [true, false]) {
            let argVisits = [0, 0]
            let valueVisits = [0, 0]
            WalkBodySyntax(call, { node =>
                for (i in 0..2) {
                    if (node == args[i]) { argVisits[i]++ }
                    if (node == values[i]) { valueVisits[i]++ }
                }
                VisitAction.WALK_CHILDREN
            }, localVisits: local)
            @Expect(argVisits[0] == 1 && argVisits[1] == 1)
            @Expect(valueVisits[0] == 1 && valueVisits[1] == 1)
        }
    }

    @TestCase
    func rawArrayCallRetainsParsedArguments(): Unit {
        let result = CompileResolverSource("""
            package std.core
            public open class Object {}
            public interface CType {}
            func arrayInitByFunction<T>(size: Int64, initializer: (Int64) -> T): RawArray<T> {
                RawArray<T>()
            }
            public func array(): RawArray<Int64> { RawArray<Int64>(2, repeat: 7) }
            """, jobs: 1u64, stage: CompileStage.PARSE)
        @Assert(result.ok)
        // RawArray and its initializer are private to std.core.
        let instance = result.instance
        instance.invocation.globalOptions.implicitPrelude = false
        @Assert(instance.PerformConditionCompile())
        @Assert(instance.PerformImportPackage())
        @Assert(instance.PerformMacroExpand())
        @Assert(instance.PerformIncrementalScopeAnalysis())
        let call = ReadBody<CallExpr>(result, "array")
        let base = call.baseFunc.getOrThrow()
        let args = call.args.toArray()

        @Assert(instance.PerformSema())
        let array = (call.desugarExpr.getOrThrow() as ArrayExpr).getOrThrow()
        @Assert(HasChild(call.baseFunc, base) && call.args.size == 2 && array.args.size == 2)
        for (i in 0..2) {
            @Expect(call.args[i] == args[i] && array.args[i] == args[i])
        }
        RecoverCallFromArrayExpr(call)
        @Expect(call.desugarExpr.isNone() && HasChild(call.baseFunc, base) && call.args.size == 2 &&
            call.args[0] == args[0] && call.args[1] == args[1])
    }

    @TestCase
    func genericStaticReferenceRetainsTypeArguments(): Unit {
        let result = ParseBeforeSema("""
            package readonlyreferences
            public open class Base {
                public static func echo<T>(x: T): T { x }
                public static func callback(): CFunc<(Int64) -> Int64> {
                    { x: Int64 => echo<Int64>(x) }
                }
            }
            """)
        let callback = FindResolverFunc(FindResolverDecl(result, "Base"), "callback")
        let lambda = ReadBody<LambdaExpr>(callback)
        let call = (lambda.funcBody.getOrThrow().body.getOrThrow().body[0] as CallExpr).getOrThrow()
        let ref = (call.baseFunc.getOrThrow() as RefExpr).getOrThrow()
        let typeArg = ref.typeArguments[0]

        @Assert(result.instance.PerformSema())
        let desugaredCall = (call.desugarExpr.getOrThrow() as CallExpr).getOrThrow()
        let member = (desugaredCall.baseFunc.getOrThrow() as MemberAccess).getOrThrow()
        @Expect(call.baseFunc.getOrThrow() == ref)
        @Expect(ref.typeArguments.size == 1 && ref.typeArguments[0] == typeArg)
        @Expect(member.typeArguments.size == 1 && member.typeArguments[0] == typeArg)
        @Expect(Visits(call, true, typeArg), 1)
        @Expect(Visits(call, false, typeArg), 1)
    }

    @TestCase
    func customAnnotationRetainsParsedInitializer(): Unit {
        let result = ParseBeforeSema("""
            package readonlyannotations
            @Annotation
            public class Mark {
                public let value: Int64
                public const init(value: Int64) { this.value = value }
            }
            @Mark[7]
            public func annotated(): Unit {}
            """)
        let decl = FindResolverDecl(result, "annotated")
        let annotation = decl.annotations[0]
        let base = annotation.baseExpr.getOrThrow()
        let arg = annotation.args[0]

        @Assert(result.instance.PerformSema())
        let call = (decl.annotationsArray.getOrThrow().children[0] as CallExpr).getOrThrow()
        @Expect(HasChild(annotation.baseExpr, base) && annotation.args.size == 1 && annotation.args[0] == arg)
        @Expect(call.args[0] == arg)
    }

    @TestCase
    func failedChecksPreserveTheOriginalChildren(): Unit {
        let result = ParseBeforeSema(operatorSource + """
            public func failedCall(a: Value): Value { a(true) }
            public type Vector = VArray<Int64, $2>
            public func failedVArray(): VArray<Int32, $2> { Vector(repeat: 1) }
            """)
        let call = ReadBody<CallExpr>(result, "failedCall")
        let varray = ReadBody<CallExpr>(result, "failedVArray")
        let bases = [call.baseFunc.getOrThrow(), varray.baseFunc.getOrThrow()]
        let args = [call.args[0], varray.args[0]]

        @Assert(!result.instance.PerformSema())
        @Expect(call.desugarExpr.isNone() && HasChild(call.baseFunc, bases[0]) &&
            call.args.size == 1 && call.args[0] == args[0])
        @Expect(varray.desugarExpr.isNone() && HasChild(varray.baseFunc, bases[1]) &&
            varray.args.size == 1 && varray.args[0] == args[1])
    }

    @TestCase
    func constOperatorChecksThePackedVariadicArguments(): Unit {
        let result = ParseBeforeSema("""
            package readonlyconstcall
            public struct Callable {
                public const init() {}
                public const operator func ()(values: Array<Int64>): Int64 { 7 }
            }
            public const func invoke(): Int64 {
                let callable = Callable()
                callable(1, 2)
            }
            """)
        let invoke = (FindResolverDecl(result, "invoke") as FuncDecl).getOrThrow()
        let call = (invoke.funcBody.getOrThrow().body.getOrThrow().body[1] as CallExpr).getOrThrow()
        let base = call.baseFunc.getOrThrow()
        let args = call.args.toArray()

        @Assert(!result.instance.PerformSema())
        let diag = result.instance.faithfulSemaInstance.getOrThrow().diag.getOrThrow()
        var matches = 0
        for (diagnostic in diag.GetCategoryDiagnostic(DiagCategory.SEMA)) {
            if (diagnostic.isRefactor && diagnostic.rKind == DiagKindRefactor.sema_expect_const &&
                diagnostic.mainHint.str.contains("expressions of type 'Array' are not constant")) {
                @Expect(diagnostic.mainHint.range.begin.line, call.begin.line)
                matches++
            }
        }
        @Expect(matches, 1)
        @Expect(HasChild(call.baseFunc, base) && call.args.size == 2 && call.args[0] == args[0] &&
            call.args[1] == args[1])
    }
}
