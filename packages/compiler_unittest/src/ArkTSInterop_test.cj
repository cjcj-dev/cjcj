package cjcj::compiler_unittest

import cjcj::ast.{Attribute, ClassDecl, TryExpr, VarDecl, CallExpr, MemberAccess}
import std.fs.{Directory, removeIfExists}
import std.fs.File as SourceFile
import cjcj::basic.{DiagKindRefactor, GetDiagnoseCategory}
import cjcj::frontend.CompileStage
import std.unittest.*
import std.unittest.testmacro.*

private func ArkTSErrorCount(result: TestCompileResult, kind: DiagKindRefactor): Int64 {
    let engine = result.instance.importManager.getOrThrow().GetDiagnosticEngine()
    return engine.GetCategoryDiagnostic(GetDiagnoseCategory(kind)).filter({ d => d.rKind == kind }).size
}

// CJO fixtures expose just the SDK declarations used by the generated entry and its call scope.
private func ExportArkTSSupport(root: String, name: String, source: String): Unit {
    let result = CompileSource("package " + name + "\n" + source, stage: CompileStage.MANGLING, importDir: root)
    if (!result.ok) { throw IllegalStateException("could not compile " + name) }
    SourceFile.writeTo(root + "/" + name + ".cjo", result.instance.ExportAST(false, RequireFirstPackage(result)))
}

private func PrepareArkTSSupport(root: String): Unit {
    ExportArkTSSupport(root, "ohos.ark_interop", #"
public class JSValue { public func toJSValue(): JSValue { this } }
public class JSContext { public func undefined(): JSValue { JSValue() } }
public class JSCallInfo {}
public class JSModule {
    public static func registerFunc(name: String, callback: (JSContext, JSCallInfo) -> JSValue): Unit {}
}"#)
    ExportArkTSSupport(root, "cj_arkts_context_v1", #"
import ohos.ark_interop.JSContext
public func __cj_arkts_current(): JSContext { JSContext() }
public func __cj_arkts_enter(ctx: JSContext): ?JSContext { None }
public func __cj_arkts_restore(previous: ?JSContext): Unit {}
public class ForeignRuntimeException <: Exception {}"#)
    ExportArkTSSupport(root, "arkts.lang", #"
public import ohos.ark_interop.*
public import cj_arkts_context_v1.*
public class BusinessException <: Exception {}"#)
}

@Test
class ArkTSInteropTest {
    @TestCase
    func foreignEnumModifiersRetainForeignAndVisibility(): Unit {
        for (mods in ["public foreign", "foreign public"]) {
            let result = CompileSource("package enums\n@ArkTS ${mods} enum Color { @RawValue[1] Red }",
                stage: CompileStage.PARSE, arkTS: true)
            @Assert(result.ok)
            let decl = RequireFirstPackage(result).files[0].decls[0]
            @Expect(decl.TestAttr(Attribute.FOREIGN))
            @Expect(decl.TestAttr(Attribute.PUBLIC))
            @Expect(decl.TestAttr(Attribute.ARKTS))
        }
    }

    @TestCase
    func foreignVariableRequiresGlobalGetter(): Unit {
        let result = CompileSource("package vars\n@ArkTS foreign var flag: Bool",
            stage: CompileStage.SEMA, arkTS: true)
        @Expect(result.ok, false)
        @Expect(ArkTSErrorCount(result, DiagKindRefactor.sema_arkts_foreign_var_unsupported), 1)
    }

    @TestCase
    func writeOnlyOnOrdinaryFunctionIsMisplaced(): Unit {
        let result = CompileSource("package placement\n@WriteOnly public func run(): Unit {}",
            stage: CompileStage.SEMA, arkTS: true)
        @Expect(result.ok, false)
        @Expect(ArkTSErrorCount(result, DiagKindRefactor.sema_arkts_write_only_placement_invalid), 1)
    }

    @TestCase
    func foreignGetterReportsMissingConversionException(): Unit {
        let root = Directory.createTemp(".").toString()
        try {
            PrepareArkTSSupport(root)
            let result = CompileSource(#"package getter
import arkts.lang.*
@ArkTS[module: "actual", globalVar: true]
foreign func flag(): Bool"#, stage: CompileStage.SEMA, arkTS: true, importDir: root)
            let imports = result.instance.importManager.getOrThrow()
            let missing = imports.GetCoreDecl<ClassDecl>("ExternConversionException").isNone()
            @Expect(ArkTSErrorCount(result, DiagKindRefactor.sema_arkts_foreign_runtime_unavailable),
                if (missing) { 1 } else { 0 })
            if (missing) {
                @Expect(result.ok, false)
                @Expect(FindTopLevelFunc(RequireFirstPackage(result), "flag").getOrThrow().TestAttr(Attribute.IS_BROKEN))
            }
        } finally { let _ = removeIfExists(root, recursive: true) }
    }

    @TestCase
    func entryRestoresPreviousCallingScopeInFinally(): Unit {
        let root = Directory.createTemp(".").toString()
        try {
            PrepareArkTSSupport(root)
            let result = CompileSource("package entry\n@ArkTS public func run(): Unit {}",
                stage: CompileStage.SEMA, arkTS: true, importDir: root)
            @Assert(result.ok)
            let wrapper = FindTopLevelFunc(RequireFirstPackage(result), "__cj_arkts_entry_0").getOrThrow()
            let stmts = wrapper.funcBody.getOrThrow().body.getOrThrow().body
            let previous = (stmts[0] as VarDecl).getOrThrow()
            let enter = (previous.initializer.getOrThrow() as CallExpr).getOrThrow()
            let cleanup = (stmts[1] as TryExpr).getOrThrow().finallyBlock.getOrThrow()
            let restore = (cleanup.body[0] as CallExpr).getOrThrow()
            @Expect((enter.baseFunc.getOrThrow() as MemberAccess).getOrThrow().field.Val(), "__cj_arkts_enter")
            @Expect((restore.baseFunc.getOrThrow() as MemberAccess).getOrThrow().field.Val(), "__cj_arkts_restore")
            @Expect(refEq(restore.args[0].expr.getOrThrow().GetTarget().getOrThrow(), previous))
        } finally { let _ = removeIfExists(root, recursive: true) }
    }
}
