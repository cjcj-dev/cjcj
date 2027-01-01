package cjcj::codegen

import std.collection.*

@When[os == "Windows"]
private let PATH_SEPARATOR: String = "\\"
@When[os != "Windows"]
private let PATH_SEPARATOR: String = "/"

// Windows paths compare without regard to ASCII case.
@When[os == "Windows"]
private func HasPathPrefix(path: String, prefix: String): Bool {
    path.toAsciiLower().startsWith(prefix.toAsciiLower())
}
@When[os != "Windows"]
private func HasPathPrefix(path: String, prefix: String): Bool {
    path.startsWith(prefix)
}

// Strips the first matching prefix together with the separator that follows it. The path is matched with a
// trailing separator so that a prefix naming the whole directory also matches.
func RemovePathPrefix(absolutePath: String, removedPathPrefix: ArrayList<String>): String {
    let path = absolutePath + PATH_SEPARATOR
    for (prefix in removedPathPrefix where HasPathPrefix(path, prefix)) {
        return path[prefix.size..].removePrefix(PATH_SEPARATOR).removeSuffix(PATH_SEPARATOR)
    }
    return absolutePath
}
