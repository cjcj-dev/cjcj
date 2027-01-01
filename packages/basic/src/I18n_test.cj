package cjcj::basic

import std.unittest.*
import std.unittest.testmacro.*
import std.env.{getVariable, removeVariable, setVariable}

private func placeholderSignature(value: String): String {
    var sequential: Int64 = 0
    var positional: Int64 = 0
    var named: Int64 = 0
    var percent: Int64 = 0
    var pos: Int64 = 0
    while (let Some(found) <- value.indexOf("%s", pos)) {
        sequential++
        pos = found + 2
    }
    for (token in ["%1$s", "%2$s", "%3$s", "%4$s", "%5$s", "%6$s", "%7$s", "%8$s", "%9$s"]) {
        pos = 0
        while (let Some(found) <- value.indexOf(token, pos)) {
            positional++
            pos = found + token.size
        }
    }
    pos = 0
    while (let Some(found) <- value.indexOf("%m", pos)) {
        named++
        pos = found + 2
    }
    pos = 0
    while (let Some(found) <- value.indexOf("%p", pos)) {
        percent++
        pos = found + 2
    }
    return "total=" + (sequential + positional).toString() + ";m=" + named.toString() +
        ";p=" + percent.toString() + ";mixed=" + (sequential > 0 && positional > 0).toString()
}

private func hasCjk(value: String): Bool {
    for (rune in value.runes()) {
        let code = UInt32(rune)
        if (code >= 0x3400u32 && code <= 0x9fffu32) { return true }
    }
    return false
}

private func assertLocalizedField(english: String, localized: String): Unit {
    @Assert(!localized.contains("中文："))
    @Expect(placeholderSignature(localized), placeholderSignature(english))
    @Assert(!placeholderSignature(localized).endsWith("mixed=true"))
    if (!localized.isEmpty() && localized != "%s") {
        @Assert(hasCjk(localized))
    }
}

@Test
class I18nTest {
    private func restoreVariable(name: String, previous: Option<String>): Unit {
        if (let Some(value) <- previous) { setVariable(name, value) } else { removeVariable(name) }
    }

    @TestCase
    func parsesEnvironmentLocaleForms(): Unit {
        @Expect(parseLocaleSpec("zh"), Some(Locale.ZH))
        @Expect(parseLocaleSpec("zh_CN.UTF-8"), Some(Locale.ZH))
        @Expect(parseLocaleSpec("zh-Hans"), Some(Locale.ZH))
        @Expect(parseLocaleSpec("en"), Some(Locale.EN))
        @Expect(parseLocaleSpec("en_US.UTF-8"), Some(Locale.EN))
        @Expect(parseLocaleSpec("C"), Some(Locale.EN))
        @Expect(parseLocaleSpec("POSIX"), Some(Locale.EN))
        @Expect(parseLocaleSpec(""), Some(Locale.EN))
        @Expect(parseLocaleSpec("fr_FR"), None)
        @Expect(applyLocaleOption("zh-CN"), true)
        @Expect(getLocale(), Locale.ZH)
        @Expect(applyLocaleOption("en-US"), true)
        @Expect(getLocale(), Locale.EN)
        @Expect(applyLocaleOption("auto"), true)
    }

    @TestCase
    func environmentPrecedenceIsStable(): Unit {
        let names = ["CJCJ_LANG", "LC_ALL", "LC_MESSAGES", "LANG"]
        let previous = [getVariable(names[0]), getVariable(names[1]), getVariable(names[2]), getVariable(names[3])]
        setVariable("LANG", "en_US.UTF-8")
        setVariable("LC_MESSAGES", "zh_CN.UTF-8")
        setVariable("LC_ALL", "en_US.UTF-8")
        setVariable("CJCJ_LANG", "zh-Hans")
        @Expect(resetLocaleFromEnv(), Locale.ZH)
        removeVariable("CJCJ_LANG")
        @Expect(resetLocaleFromEnv(), Locale.EN)
        removeVariable("LC_ALL")
        @Expect(resetLocaleFromEnv(), Locale.ZH)
        removeVariable("LC_MESSAGES")
        @Expect(resetLocaleFromEnv(), Locale.EN)
        restoreVariable(names[0], previous[0])
        restoreVariable(names[1], previous[1])
        restoreVariable(names[2], previous[2])
        restoreVariable(names[3], previous[3])
    }

    @TestCase
    func insertsSequentialAndPositionalArguments(): Unit {
        @Expect(Diagnostic.InsertArguments("%s then %s", ["first", "second"]), "first then second")
        @Expect(Diagnostic.InsertArguments("%2$s then %1$s", ["first", "second"]), "second then first")
        @Expect(Diagnostic.InsertArguments("100%%: %1$s", ["done"]), "100%: done")
    }

    @TestCase
    func getErrorDataRespectsActiveLocale(): Unit {
        let idx = DiagKindRefactorIndex(DiagKindRefactor.sema_undeclared_identifier)
        setLocale(Locale.EN)
        @Expect(getErrorData(idx).message, errorData[idx].message)
        @Assert(!hasCjk(getErrorData(idx).message))
        setLocale(Locale.ZH)
        @Expect(getErrorData(idx).message, errorDataZh[idx].message)
        @Assert(hasCjk(getErrorData(idx).message))
        setLocale(Locale.EN)
    }

    @TestCase
    func localizedCatalogHasAllDiagnosticSlots(): Unit {
        @Expect(errorData.Get().size, RE_DIAG_KIND_STR_SIZE)
        @Expect(errorDataZh.Get().size, RE_DIAG_KIND_STR_SIZE)
        for (index in 0..errorDataZh.Get().size) {
            let english = errorData[index]
            let localized = errorDataZh[index]
            let isSentinel = english.message.endsWith("_diag_begin") || english.message.endsWith("_diag_end")
            if (!english.message.isEmpty() && !isSentinel) {
                @Assert(!localized.message.isEmpty())
                if (english.message != "%s") {
                    @Assert(localized.message != english.message)
                }
            }
            if (!isSentinel) {
                assertLocalizedField(english.message, localized.message)
            }
            assertLocalizedField(english.mainHint, localized.mainHint)
            @Expect(localized.otherHints.size, english.otherHints.size)
            for (hintIndex in 0..english.otherHints.size) {
                assertLocalizedField(english.otherHints[hintIndex], localized.otherHints[hintIndex])
            }
        }
    }
}
