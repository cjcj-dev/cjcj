package cjcj::conditional_compilation

import std.unittest.*
import std.unittest.testmacro.*

@Test
class ConditionalCompilationTablesTest {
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
