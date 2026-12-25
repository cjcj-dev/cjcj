package cjcj::driver

import std.collection.{ArrayList, HashSet}
import std.convert.*
import std.fs.{File, OpenMode}
import std.sort.sort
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

internal func ParseBitcodePackageName(sourceName: String): Option<String> {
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

internal struct BitcodeModuleExports {
    let path: String
    let packageName: String
    let symbols: Array<String>

    init(path: String, packageName: String, symbols: Array<String>) {
        this.path = path
        this.packageName = packageName
        this.symbols = symbols
    }
}

internal func ShouldApplyElfLtoPackageVisibility(driverOptions: DriverOptions): Bool {
    return driverOptions.IsLTOEnabled() &&
        driverOptions.outputMode == OutputMode.SHARED_LIB &&
        driverOptions.target.os == OSType.LINUX &&
        (driverOptions.GetLtoVisiblePkgs().size > 0 ||
            driverOptions.ltoHideAllPkgs ||
            driverOptions.IsCompileAsExeEnabled())
}

internal func ComputeHiddenLtoBitcodeSymbols(
    modules: Array<BitcodeModuleExports>,
    visiblePkgs: Array<String>,
    hideAllPkgs: Bool
): Array<String> {
    let effectiveHideAll = visiblePkgs.isEmpty() && hideAllPkgs
    let visibleSet = HashSet<String>(visiblePkgs)
    if (!effectiveHideAll) {
        var hasVisiblePkgMatch = false
        for (mod in modules) {
            if (visibleSet.contains(mod.packageName)) {
                hasVisiblePkgMatch = true
                break
            }
        }
        // Mirror upstream LLD --visible-pkgs fallback: when non-empty visible packages
        // match none of the input bitcode packages, keep all bitcode packages visible.
        if (!hasVisiblePkgMatch) {
            return []
        }
    }
    let seen = HashSet<String>()
    let hidden = ArrayList<String>()
    for (mod in modules) {
        let isVisible = !effectiveHideAll && visibleSet.contains(mod.packageName)
        if (isVisible) {
            continue
        }
        for (sym in mod.symbols) {
            if (!sym.isEmpty() && !sym.contains("\"") && !sym.contains("\n") && seen.add(sym)) {
                hidden.add(sym)
            }
        }
    }
    let out = hidden.toArray()
    sort(out)
    return out
}

internal func RenderElfLocalVersionScript(hiddenSymbols: Array<String>): String {
    if (hiddenSymbols.isEmpty()) {
        return "{\n};\n"
    }
    let builder = StringBuilder()
    builder.append("{\n  local:\n    extern \"C\" {\n")
    for (sym in hiddenSymbols) {
        builder.append("      \"")
        builder.append(sym)
        builder.append("\";\n")
    }
    builder.append("    };\n};\n")
    return builder.toString()
}

internal func HasBitcodeMagic(filePath: String): Bool {
    if (!FileUtil.FileExist(filePath) || FileUtil.IsDir(filePath)) {
        return false
    }
    var matched = false
    try (file = File(filePath, OpenMode.Read)) {
        let header = Array<Byte>(4, repeat: 0u8)
        let n = file.read(header)
        if (n >= 4) {
            let isRawBitcode = header[0] == 0x42u8 && header[1] == 0x43u8 &&
                header[2] == 0xC0u8 && header[3] == 0xDEu8
            let isWrappedBitcode = header[0] == 0xDEu8 && header[1] == 0xC0u8 &&
                header[2] == 0x17u8 && header[3] == 0x0Bu8
            matched = isRawBitcode || isWrappedBitcode
        }
    } catch (_: Exception) {
        matched = false
    }
    return matched
}

internal struct ElfLinkBitcodeCandidate {
    let path: String
    let requiredBitcode: Bool

    init(path: String, requiredBitcode: Bool) {
        this.path = path
        this.requiredBitcode = requiredBitcode
    }
}

internal func CollectElfLinkBitcodeCandidates(
    tool: Tool,
    objFiles: ArrayList<TempFileInfo>,
    driverOptions: DriverOptions
): Array<ElfLinkBitcodeCandidate> {
    let seen = HashSet<String>()
    let candidates = ArrayList<ElfLinkBitcodeCandidate>()
    for (obj in objFiles) {
        if (!obj.filePath.isEmpty() && seen.add(obj.filePath)) {
            candidates.add(ElfLinkBitcodeCandidate(obj.filePath, true))
        }
    }
    let args = tool.GetArgs()
    var idx: Int64 = 0
    while (idx < args.size) {
        let arg = args[idx]
        if (arg == "-o" || arg == "-m" || arg == "-z" || arg == "-T" || arg == "-u" ||
            arg == "-L" || arg == "-dynamic-linker" || arg == "-rpath" || arg == "-rpath-link") {
            idx += 2
            continue
        }
        if (!arg.startsWith("-") && arg.endsWith(".bc") && seen.add(arg)) {
            candidates.add(ElfLinkBitcodeCandidate(arg, true))
        }
        idx++
    }
    for (inputObj in driverOptions.inputObjs) {
        if (!inputObj.isEmpty() && seen.add(inputObj)) {
            candidates.add(ElfLinkBitcodeCandidate(inputObj, inputObj.endsWith(".bc")))
        }
    }
    return candidates.toArray()
}

internal func WriteElfLtoVisibilityVersionScript(
    versionScriptPath: String,
    candidates: Array<ElfLinkBitcodeCandidate>,
    driverOptions: DriverOptions
): Bool {
    let modules = ArrayList<BitcodeModuleExports>()
    for (candidate in candidates) {
        if (!candidate.requiredBitcode && !HasBitcodeMagic(candidate.path)) {
            continue
        }
        let (openOk, openMsg, sourceNameOpt, symbols) = GetCodeGenBackend().ReadBitcodeExportableSymbols(candidate.path)
        if (!openOk) {
            eprintln("error: failed to open bitcode file '" + candidate.path + "': " + openMsg)
            return false
        }
        if (let Some(sourceName) <- sourceNameOpt) {
            if (let Some(pkgName) <- ParseBitcodePackageName(sourceName)) {
                modules.add(BitcodeModuleExports(candidate.path, pkgName, symbols))
            } else {
                eprintln("error: invalid Cangjie bitcode module identifier '" + sourceName +
                    "' for --visible-pkgs, expected <split-index>-<package-name>")
                return false
            }
        } else {
            eprintln("error: failed to parse bitcode file '" + candidate.path + "'")
            return false
        }
    }
    let hidden = ComputeHiddenLtoBitcodeSymbols(
        modules.toArray(),
        driverOptions.GetLtoVisiblePkgs(),
        driverOptions.ltoHideAllPkgs || driverOptions.IsCompileAsExeEnabled()
    )
    if (!FileUtil.WriteToFile(versionScriptPath, RenderElfLocalVersionScript(hidden))) {
        eprintln("error: failed to write LTO visibility version script: " + versionScriptPath)
        return false
    }
    return true
}
