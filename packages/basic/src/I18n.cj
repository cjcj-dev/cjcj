package cjcj::basic

import std.env.getVariable
import std.sync.Mutex

public enum Locale { | EN | ZH }

public func LocaleIndex(locale: Locale): Int64 {
    return match (locale) {
        case Locale.EN => 0
        case Locale.ZH => 1
    }
}

extend Locale <: Equatable<Locale> {
    public operator func ==(right: Locale): Bool { return LocaleIndex(this) == LocaleIndex(right) }
    public operator func !=(right: Locale): Bool { return !(this == right) }

    public func toString(): String {
        return match (this) {
            case Locale.EN => "en"
            case Locale.ZH => "zh"
        }
    }
}

private let localeMutex = Mutex()
private var activeLocale: Option<Locale> = None

private func normalizedLocale(raw: String): String {
    return raw.trimAscii().toAsciiLower().replace("-", "_").replace(".", "_")
}

public func parseLocaleSpec(raw: String): Option<Locale> {
    let value = normalizedLocale(raw)
    if (value == "zh" || value.startsWith("zh_") || value == "chinese") {
        return Some(Locale.ZH)
    }
    if (value.isEmpty() || value == "en" || value.startsWith("en_") || value == "c" ||
        value.startsWith("c_") || value == "posix") {
        return Some(Locale.EN)
    }
    return None
}

private func firstLocaleEnvironmentValue(): String {
    for (name in ["CJCJ_LANG", "LC_ALL", "LC_MESSAGES", "LANG"]) {
        if (let Some(value) <- getVariable(name)) {
            if (!value.trimAscii().isEmpty()) { return value }
        }
    }
    return ""
}

@When[os == "Windows"]
foreign func GetUserDefaultUILanguage(): UInt16

@When[os == "Windows"]
private func detectPlatformFallbackLocale(): Locale {
    let langId = unsafe { GetUserDefaultUILanguage() }
    if ((langId & 0x3FFu16) == 0x04u16) {
        return Locale.ZH
    }
    return Locale.EN
}

@When[os != "Windows"]
private func detectPlatformFallbackLocale(): Locale {
    return Locale.EN
}

public func detectLocaleFromEnv(): Locale {
    let envVal = firstLocaleEnvironmentValue()
    if (envVal.isEmpty()) {
        return detectPlatformFallbackLocale()
    }
    if (let Some(locale) <- parseLocaleSpec(envVal)) {
        return locale
    }
    return Locale.EN
}

public func applyLocaleOption(raw: String): Bool {
    let value = raw.trimAscii().toAsciiLower().replace("-", "_")
    if (value == "auto") {
        resetLocaleFromEnv()
        return true
    }
    if (let Some(locale) <- parseLocaleSpec(value)) {
        setLocale(locale)
        return true
    }
    return false
}

public func getLocale(): Locale {
    synchronized(localeMutex) {
        if (let Some(locale) <- activeLocale) { return locale }
        let locale = detectLocaleFromEnv()
        activeLocale = Some(locale)
        return locale
    }
}

public func setLocale(locale: Locale): Unit {
    synchronized(localeMutex) { activeLocale = Some(locale) }
}

public func resetLocaleFromEnv(): Locale {
    synchronized(localeMutex) {
        let locale = detectLocaleFromEnv()
        activeLocale = Some(locale)
        return locale
    }
}

public func isZh(): Bool { return getLocale() == Locale.ZH }

public func tr(en: String, zh: String): String {
    return if (isZh()) { zh } else { en }
}
