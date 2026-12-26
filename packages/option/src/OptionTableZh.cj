package cjcj::option

public func OptionHelpZh(name: String, help: String): String {
    let _ = name
    if (help.isEmpty()) { return help }
    return "中文： " + help
}

public func OptionSectionTitleZh(title: String): String {
    return if (title == "Usage:") { "用法：" } else { "选项：" }
}
