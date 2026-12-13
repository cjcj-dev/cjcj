package cjcj::driver

import std.convert.*
import cjcj::basic.DiagKindRefactor
import cjcj::frontend.GetCodeGenBackend

func ReadBitcodeInputInfo(bcPath: String): (Bool, String, DiagKindRefactor, String) {
    let (openSuccess, openMessage, sourceName) = GetCodeGenBackend().ReadBitcodeModuleInfo(bcPath)
    if (!openSuccess) {
        return (false, "", DiagKindRefactor.bc_file_open_failed, openMessage)
    }
    if (let None <- sourceName) {
        return (false, "", DiagKindRefactor.bc_parse_failed, "")
    }
    if (let Some(name) <- ParseBitcodePackageName(sourceName.getOrThrow())) {
        return (true, name, DiagKindRefactor.bc_file_open_failed, "")
    }
    return (false, "", DiagKindRefactor.bc_invalid_package_name, "")
}

private func ParseBitcodePackageName(sourceName: String): Option<String> {
    let bytes = sourceName.toArray()
    var idx: Int64 = 0
    while (idx < bytes.size && bytes[idx] >= b'0' && bytes[idx] <= b'9') {
        idx++
    }
    if (idx == 0 || idx >= bytes.size || bytes[idx] != b'-') {
        return None
    }
    let ordinal = sourceName[0..idx]
    try {
        let _ = UInt32.parse(ordinal)
    } catch (e: Exception) {
        return None
    }
    let packageName = sourceName[idx + 1..]
    if (packageName.isEmpty()) {
        return None
    }
    return Some(packageName)
}
