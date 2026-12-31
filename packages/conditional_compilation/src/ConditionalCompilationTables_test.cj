package cjcj::conditional_compilation

import cjcj::ast.TokenKind
import cjcj::option.{EnvironmentType, GlobalOptions, OSType}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ConditionalCompilationTablesTest {
    @TestCase
    func onlyCompilerVersionsSupportOrdering(): Unit {
        for (op in [TokenKind.GT, TokenKind.GE, TokenKind.LT, TokenKind.LE]) {
            @Expect(!ConditionSupportsOp("feature", op))
            @Expect(ConditionSupportsOp(CJC_VERSION_STR, op))
        }
        @Expect(ConditionSupportsOp("feature", TokenKind.EQUAL))
        @Expect(ConditionSupportsOp("feature", TokenKind.NOTEQ))
    }

    @TestCase
    func mobileAliasesPreserveLinuxKernelConditions(): Unit {
        for ((env, name) in [(EnvironmentType.ANDROID, "Android"), (EnvironmentType.OHOS, "OHOS")]) {
            let options = GlobalOptions()
            options.target.os = OSType.LINUX
            options.target.env = env
            let conditions = ConditionalCompilation(options)
            let kernel = conditions.ResolveJudgeCondition(OS_STR, "Linux")
            @Expect(kernel.relatedInfo, Some("Linux"))
            let mobile = conditions.ResolveJudgeCondition(OS_STR, name)
            @Expect(mobile.conditionStr, ENV_STR)
            @Expect(mobile.relatedInfo, Some(mobile.rightValue))
            let other = conditions.ResolveJudgeCondition(OS_STR, if (name == "Android") { "OHOS" } else { "Android" })
            @Expect(other.relatedInfo != Some(other.rightValue))
        }
    }

    @TestCase
    func backendAcceptsBothCjcjAndCjnativeSpellings(): Unit {
        @Expect(ConditionSupportsValue(BACKEND_STR, "cjcj"))
        @Expect(ConditionSupportsValue(BACKEND_STR, "cjnative"))
        @Expect(!ConditionSupportsValue(BACKEND_STR, "cjvm"))
        @Expect(SupportedValuesText(BACKEND_STR), "cjcj cjnative")
    }

    @TestCase
    func cjcjBackendValueEvaluatesAsTheNativeBackend(): Unit {
        @Expect(NormalizeConditionValue(BACKEND_STR, "cjcj"), "cjnative")
        @Expect(NormalizeConditionValue(BACKEND_STR, "cjnative"), "cjnative")
        @Expect(NormalizeConditionValue(ARCH_STR, "cjcj"), "cjcj")
    }

    @TestCase
    func osAcceptsAllNativeAndWasmSpellings(): Unit {
        for (value in ["Linux", "macOS", "iOS", "Windows", "Android", "OHOS", "WASI", "JS"]) {
            @Expect(ConditionSupportsValue(OS_STR, value))
        }
    }
}
