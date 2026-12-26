package cjcj::option

import cjcj::basic.{Locale, applyLocaleOption, getLocale, setLocale}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class LangOptionTest {
    @TestCase
    func parsesLanguageOptionAndPreScansHelp(): Unit {
        setLocale(Locale.EN)
        let zhArgs = ["cjc", "--lang=zh", "--help"]
        let zhList = ArgList()
        @Assert(CreateOptionTable().ParseArgs(zhArgs, zhList))
        @Expect(getLocale(), Locale.ZH)

        let enArgs = ["cjc", "--lang", "en", "--help"]
        let enList = ArgList()
        @Assert(CreateOptionTable().ParseArgs(enArgs, enList))
        @Expect(getLocale(), Locale.EN)
    }

    @TestCase
    func rejectsUnknownLanguageOption(): Unit {
        let args = ["cjc", "--lang=fr"]
        let list = ArgList()
        @Expect(CreateOptionTable().ParseArgs(args, list), false)
        @Expect(applyLocaleOption("fr"), false)
    }
}
