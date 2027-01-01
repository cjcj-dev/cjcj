package cjcj::codegen

import cjcj::chir.*
import std.collection.*

@When[os == "Windows"]
func RemovePathPrefix(absolutePath: String, removedPathPrefix: ArrayList<String>): String {
    let split = b'\\'
    var res = absolutePath + "\\"
    let tempRes = LowerAscii(res)
    for (prefix in removedPathPrefix) {
        let lowerPrefix = LowerAscii(prefix)
        let pos = tempRes.indexOf(lowerPrefix) ?? -1
        if (pos == 0) {
            res = res[prefix.size..]
            if (res.isEmpty()) {
                return res
            }
            res = if (res[0] == split) { res[1..] } else { res }
            break
        }
    }
    return if (res.isEmpty()) { res } else { res[0..res.size - 1] }
}

@When[os != "Windows"]
func RemovePathPrefix(absolutePath: String, removedPathPrefix: ArrayList<String>): String {
    let split = b'/'
    var res = absolutePath + "/"
    for (prefix in removedPathPrefix) {
        let pos = res.indexOf(prefix) ?? -1
        if (pos == 0) {
            res = res[prefix.size..]
            if (res.isEmpty()) {
                return res
            }
            res = if (res[0] == split) { res[1..] } else { res }
            break
        }
    }
    return if (res.isEmpty()) { res } else { res[0..res.size - 1] }
}

@When[os == "Windows"]
private func LowerAscii(value: String): String {
    let builder = StringBuilder()
    for (byte in value.toArray()) {
        if (byte >= b'A' && byte <= b'Z') {
            builder.append(String.fromUtf8([byte - b'A' + b'a']))
        } else {
            builder.append(String.fromUtf8([byte]))
        }
    }
    return builder.toString()
}
