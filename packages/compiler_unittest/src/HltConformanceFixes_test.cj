package cjcj::compiler_unittest

import cjcj::basic.{DiagKindRefactor, GetDiagnoseCategory}
import cjcj::chir.{ARENA_INVALID_ID, ArenaExprKind, ArenaSpan, ExprKind, IsGenericRelated}
import cjcj::frontend.CompileStage
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

private func CountDiagKind(result: TestCompileResult, kind: DiagKindRefactor): Int64 {
    return result.diag.AsBasicDiagnosticEngine().GetCategoryDiagnostic(GetDiagnoseCategory(kind)).filter({ d => d.rKind == kind }).size
}

@Test
class HltConformanceFixesTest {
    // Bug 1: Extend/interface/direct_generic_010.cj & direct_generic_011.cj
    // C++ anchor: src/CHIR/Utils/Utils.cpp:803-821 (GetInstMapFromCustomDefAndParent)
    @TestCase
    func extendGenericInterfaceStaticMethodRefBindsInterfaceTypeArgs(): Unit {
        let result = CompileSource("""
            package extend_iface_static_ref
            interface I<T> {
                static func foo<K>(b: K): Int64 { 0 }
            }
            class A<T> {}
            extend<T> A<T> <: I<T> {
                public static func f1(x: T, a!: () -> Int64 = { =>
                    let fn = foo<T>
                    fn(x)
                }): Int64 {
                    let direct = foo<T>
                    direct(x) + a()
                }
            }
            public func run(): Int64 {
                A<Int32>.f1(1i32)
            }
            """, stage: CompileStage.CHIR)
        @Assert(result.ok, true)
        let arena = result.instance.chirData.getOrThrow().GetCurrentArenaPackage().getOrThrow()
        let types = arena.typeArena
        var checkedConcreteBodies = 0
        var uninstantiatedCount = 0
        for (id in 0..arena.FunctionCount()) {
            let fn = types.ReadFunction(id)
            if (fn.genericParams.len != 0) { continue }
            if (fn.owner != ARENA_INVALID_ID) {
                let ownerDef = types.ReadDefinition(fn.owner)
                if (ownerDef.genericParams.len != 0 || IsGenericRelated(types, ownerDef.extendedType)) { continue }
            }
            let body = arena.GetBody(id) ?? continue
            checkedConcreteBodies++
            for (e in 0..body.ExprCount() where !body.IsDeleted(e)) {
                let row = body.ReadExpr(e)
                let kind = ArenaExprKind(row.kind)
                if (kind == ExprKind.GET_INSTANTIATE_VALUE) {
                    uninstantiatedCount++
                }
                if (row.result != ARENA_INVALID_ID && IsGenericRelated(types, body.ReadValue(row.result).typeId)) {
                    uninstantiatedCount++
                }
                if (kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY) {
                    let payload = body.Payload(e)
                    if (payload.len > 0) {
                        let typeArgSpan = ArenaSpan.Unpack(body.WordAt(payload, 0))
                        for (j in 0..typeArgSpan.len) {
                            let argTy = body.IdAt(typeArgSpan, j)
                            if (IsGenericRelated(types, argTy)) {
                                uninstantiatedCount++
                            }
                        }
                    }
                }
            }
        }
        @Expect(checkedConcreteBodies > 0, true)
        @Expect(uninstantiatedCount, 0)
    }

    // Bug 2: Extend/interface/invoke_static_func_13*.cj & direct_generic_00101.cj
    // C++ anchors: src/Sema/TypeCheckReference.cpp:163,223 & src/Sema/TypeChecker.cpp:2648
    @TestCase
    func staticSuperInExtendAndDuplicateInterfaceKeepBothDiagnostics(): Unit {
        let superInExtend = CompileSource("""
            package static_super_extend
            open class Base {
                public static func f(): Int64 { 1 }
            }
            class Sub <: Base {}
            extend Sub {
                static func probe(): Int64 {
                    super.f()
                }
            }
            """, stage: CompileStage.SEMA)
        @Expect(superInExtend.ok, false)
        @Expect(CountDiagKind(superInExtend, DiagKindRefactor.sema_static_members_cannot_call_members), 1)
        @Expect(CountDiagKind(superInExtend, DiagKindRefactor.sema_extend_use_super), 1)

        let dupIface = CompileSource("""
            package dup_iface_ambiguous
            class A<T> {}
            interface I<T> {
                static func foo(a: T): T { a }
            }
            extend<T> A<T> <: I<T> {}
            extend<T> A<T> <: I<Int32> {}
            public func probe(): Int32 {
                A<Int32>.foo(-1i32)
            }
            """, stage: CompileStage.SEMA)
        @Expect(dupIface.ok, false)
        @Expect(CountDiagKind(dupIface, DiagKindRefactor.sema_inherit_duplicate_interface), 1)
        @Expect(CountDiagKind(dupIface, DiagKindRefactor.sema_generic_instantiation_causes_ambiguous_functions), 1)
    }

    // Bug 3: Extend/interface/direct_generic_enum_007.cj & direct_generic_enum_00701.cj
    // C++ anchor: src/Sema/InheritanceChecker/StructInheritanceChecker.cpp:1323-1351
    @TestCase
    func mismatchedTypePropertyImplStillChecksVisibilityAndMutability(): Unit {
        let result = CompileSource("""
            package prop_impl_checks
            public interface II<T> {
                mut static prop pa: Int64
            }
            public enum A<T> { X }
            extend<T> A<T> <: II<T> {
                static prop pa: T {
                    get() { throw Exception() }
                }
            }
            """, stage: CompileStage.SEMA)
        @Expect(result.ok, false)
        @Expect(CountDiagKind(result, DiagKindRefactor.sema_property_override_implement_type_diff), 1)
        @Expect(CountDiagKind(result, DiagKindRefactor.sema_weak_visibility), 1)
    }

    // Bug 4: Chir/Warning/deadcode_03.cj & deadcode_04.cj
    // C++ anchor: src/CHIR/CHIR.cpp:1107-1109 & src/CHIR/Optimization/DeadCodeElimination.cpp:136-155
    @TestCase
    func unusedOperandBeforeEarlyReturnEmitsUnusedExpressionWarning(): Unit {
        let earlyReturn = CompileSource("""
            package dce_unused_before_return
            public func probe(): Int64 {
                2 + return 1
            }
            """, stage: CompileStage.CHIR)
        @Assert(earlyReturn.ok, true)
        // Emits both `chir_dce_unused_expression` (on `2`) and `chir_dce_unreachable` (on `+`).
        @Expect(earlyReturn.diag.GetWarningCount(), 2u64)

        // Control: an unused binary operator in a reachable block reports unused_operator once,
        // without cascading unused_expression onto its literal operands.
        let control = CompileSource("""
            package dce_unused_operator_control
            public func probe(): Int64 {
                1 + 2
                return 0
            }
            """, stage: CompileStage.CHIR)
        @Assert(control.ok, true)
        @Expect(control.diag.GetWarningCount(), 1u64)
    }

    // Bug 5: Generics/Function/Variance/variance00202.cj, variance00203.cj, variance00204.cj
    // C++ anchor: src/CHIR/Transformation/ClosureConversion.cpp:705-707,2880-2890
    @TestCase
    func closureVarianceUpcastSkipsAdapterToPreserveRuntimeTypeInfo(): Unit {
        let varianceResult = CompileSource("""
            package closure_variance_upcast
            open class Father {}
            open class Child <: Father {}
            class ChildChild <: Child {}
            func f1(a: (Father, Child)): (Child, ChildChild) { (Child(), ChildChild()) }
            public func probe(): Bool {
                let foo1: ((ChildChild, ChildChild)) -> (Father, Father) = f1
                foo1 is ((Father, Child)) -> (Child, ChildChild)
            }
            """, stage: CompileStage.CHIR)
        @Assert(varianceResult.ok, true)
        let arena = varianceResult.instance.chirData.getOrThrow().GetCurrentArenaPackage().getOrThrow()
        let types = arena.typeArena
        let adapters = ArrayList<String>()
        for (defId in arena.definitions) {
            let nameId = types.ReadDefinition(defId).name
            if (nameId != ARENA_INVALID_ID) {
                let name = types.ReadString(nameId)
                if (name.startsWith("$Cw")) { adapters.add(name) }
            }
        }
        @Expect(adapters.size, 0)

        // Positive control: adapting a generic $Cg-only closure to a concrete specialized function type
        // still requires a $Cw adapter.
        let genericControl = CompileSource("""
            package closure_generic_adapter_control
            func id<T>(x: T): T { x }
            func wrap<T>(x: T): (T) -> T { id<T> }
            public func probe(): Int64 {
                let f: (Int64) -> Int64 = wrap<Int64>(7)
                f(7)
            }
            """, stage: CompileStage.CHIR)
        @Assert(genericControl.ok, true)
        let ctrlArena = genericControl.instance.chirData.getOrThrow().GetCurrentArenaPackage().getOrThrow()
        let ctrlTypes = ctrlArena.typeArena
        var ctrlAdapters = 0
        for (defId in ctrlArena.definitions) {
            let nameId = ctrlTypes.ReadDefinition(defId).name
            if (nameId != ARENA_INVALID_ID && ctrlTypes.ReadString(nameId).startsWith("$Cw")) {
                ctrlAdapters++
            }
        }
        @Expect(ctrlAdapters > 0, true)
    }

    // Bug 6: Generics/Enum/enum_generic_invoke_8001n.cj
    // C++ anchor: src/Sema/TypeArgumentInference.cpp:523-588
    @TestCase
    func nestedUninferredGenericEnumCtorReportsBothMissingTypeArgAndInferenceFailure(): Unit {
        let result = CompileSource("""
            package nested_enum_ctor_infer
            enum TimeUnit1<T> { One(TimeUnit2<T>) }
            enum TimeUnit2<T> { Two(TimeUnit3<T>) }
            enum TimeUnit3<T> { Three }
            public func probe(): Unit {
                let ok = TimeUnit1<Int32>.One(Two(Three))
                let bad = TimeUnit1.One(Two(Three))
            }
            """, stage: CompileStage.SEMA)
        @Expect(result.ok, false)
        @Expect(CountDiagKind(result, DiagKindRefactor.sema_generic_type_without_type_argument), 1)
        @Expect(CountDiagKind(result, DiagKindRefactor.sema_unable_to_infer_generic_func), 1)
    }
}
