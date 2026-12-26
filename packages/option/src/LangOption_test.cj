package cjcj::option

import cjcj::basic.{Locale, applyLocaleOption, getLocale, setLocale}
import std.unittest.*
import std.unittest.testmacro.*

private func hasCjk(value: String): Bool {
    for (rune in value.runes()) {
        let code = UInt32(rune)
        if (code >= 0x3400u32 && code <= 0x9fffu32) { return true }
    }
    return false
}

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

    @TestCase
    func ignoresLangAfterDoubleDashTerminator(): Unit {
        setLocale(Locale.EN)
        let args = ["cjc", "--", "--lang", "zh", "file.cj"]
        let list = ArgList()
        @Assert(CreateOptionTable().ParseArgs(args, list))
        @Expect(getLocale(), Locale.EN)
    }

    @TestCase
    func visibleOptionHelpIsGenuineChinese(): Unit {
        setLocale(Locale.ZH)
        for (info in CreateOptionTable().optionInfos) {
            let isVisible = match (info.visible) {
                case Visibility.VISIBLE => true
                case _ => false
            }
            if (isVisible && !info.help.isEmpty()) {
                let translated = OptionHelpZh(info.name, info.help)
                @Assert(hasCjk(translated))
                @Assert(!translated.startsWith("中文："))
            }
            for (value in info.values) {
                if (value.groups.contains(Group.VISIBLE) && !value.help.isEmpty()) {
                    let translated = OptionHelpZh(info.name, value.help)
                    @Assert(hasCjk(translated))
                    @Assert(!translated.startsWith("中文："))
                }
            }
        }
        @Expect(OptionSectionTitleZh("Usage:"), "用法：")
        @Expect(OptionSectionTitleZh("Options:"), "选项：")
        setLocale(Locale.EN)
    }
}
