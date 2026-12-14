package cjcj::codegen

import cjcj::mangle.*
import std.collection.*

// Pure std.* packages whose package initializers only initialize package-private
// constants/state with no external side effects when the importing package
// references zero non-init symbols from them.
// Excludes std.core ("at"), std.console ("au"), std.ast ("ax"),
// std.runtime ("ao", tracing startup / atExit side effects),
// std.deriving* ("ad","bj","bk","bl","bm", builtin @Derive registration side effects),
// std.unittest* ("aq","bv","bw","bx","by","ca","cb","cc","cd"),
// and all non-std user packages (which may rely on import-only side effects).
private func PureStdPackageNameByShortCode(code: String): Option<String> {
    return match (code) {
        case "ab" => Some("std.sync")
        case "ac" => Some("std.collection")
        case "ae" => Some("std.database")
        case "af" => Some("std.net")
        case "ah" => Some("std.io")
        case "ai" => Some("std.convert")
        case "ak" => Some("std.argopt")
        case "al" => Some("std.objectpool")
        case "am" => Some("std.reflect")
        case "an" => Some("std.fs")
        case "ap" => Some("std.overflow")
        case "ar" => Some("std.binary")
        case "as" => Some("std.unicode")
        case "av" => Some("std.random")
        case "aw" => Some("std.sort")
        case "ay" => Some("std.env")
        case "ba" => Some("std.process")
        case "bb" => Some("std.time")
        case "bc" => Some("std.regex")
        case "bd" => Some("std.posix")
        case "be" => Some("std.crypto")
        case "bf" => Some("std.ref")
        case "bg" => Some("std.math")
        case "bh" => Some("std.collection.concurrent")
        case "bn" => Some("std.database.sql")
        case "cm" => Some("std.crypto.digest")
        case "cn" => Some("std.crypto.cipher")
        case "co" => Some("std.math.numeric")
        case "cr" => Some("std.concurrent")
        case _ => None
    }
}

private func TryExtractStdPkgInitTarget(calleeName: String): Option<(String, String)> {
    // Matches _CGP<code>iiHv, _CGP<code>ilHv, _CGP<code>ifHv (exact length 10).
    if (calleeName.size != 10 || !calleeName.startsWith("_CGP") || !calleeName.endsWith("Hv")) {
        return None
    }
    let code = calleeName[4..6]
    let kind = calleeName[6..8]
    if (kind != SPECIAL_NAME_FOR_INIT_FUNCTION &&
        kind != SPECIAL_NAME_FOR_INIT_LITERAL_FUNCTION &&
        kind != SPECIAL_NAME_FOR_INIT_FLAG_RESET_FUNCTION) {
        return None
    }
    if (PureStdPackageNameByShortCode(code).isSome()) {
        return Some((code, kind))
    }
    return None
}

private func IsCurrentPkgImportsInitOrResetFunc(fnName: String, currentPkgPrefix: String): Bool {
    if (!fnName.startsWith(currentPkgPrefix) || !fnName.endsWith("Hv")) {
        return false
    }
    let suffixStart = currentPkgPrefix.size
    let suffixEnd = fnName.size - 2
    if (suffixEnd <= suffixStart) {
        return false
    }
    let suffix = fnName[suffixStart..suffixEnd]
    return suffix == SPECIAL_NAME_FOR_IMPORTS_INIT_FUNCTION ||
        suffix == SPECIAL_NAME_FOR_LITERAL_IMPORTS_INIT_FUNCTION ||
        suffix == SPECIAL_NAME_FOR_INIT_FLAG_RESET_FUNCTION
}

private func IsCurrentPkgAnyInitFunc(fnName: String, currentPkgPrefix: String): Bool {
    return fnName.startsWith(currentPkgPrefix) && fnName.endsWith("Hv")
}

private func MarkUsedStdPackagesFromFFISymbol(name: String, usedCodes: HashSet<String>): Unit {
    if (!name.startsWith("CJ_")) {
        return
    }
    if (name.startsWith("CJ_REGEX_")) { usedCodes.add("bc") }
    else if (name.startsWith("CJ_FS_")) { usedCodes.add("an") }
    else if (name.startsWith("CJ_MATH_")) { usedCodes.add("bg"); usedCodes.add("co") }
    else if (name.startsWith("CJ_TIME_")) { usedCodes.add("bb") }
    else if (name.startsWith("CJ_OS_")) { usedCodes.add("ao"); usedCodes.add("ay"); usedCodes.add("ba"); usedCodes.add("bd") }
    else if (name.startsWith("CJ_ENV_")) { usedCodes.add("ay") }
    else if (name.startsWith("CJ_STRTOD") || name.startsWith("CJ_FORMAT_")) { usedCodes.add("ai") }
    else if (name.startsWith("CJ_NET_") ||
             name.startsWith("CJ_MRT_Sock") ||
             name.startsWith("CJ_MRT_Tcpsock") ||
             name.startsWith("CJ_MRT_Udpsock") ||
             name.startsWith("CJ_MRT_Rawsock") ||
             name.startsWith("CJ_MRT_Domainsock") ||
             name.startsWith("CJ_SockWin")) { usedCodes.add("af") }
    else if (name.startsWith("CJ_CRYPTO_")) { usedCodes.add("be"); usedCodes.add("cm"); usedCodes.add("cn") }
    else if (name.startsWith("CJ_POSIX_")) { usedCodes.add("bd") }
    else if (name.startsWith("CJ_RANDOM_")) { usedCodes.add("av") }
    else if (name.startsWith("CJ_BINARY_") || name.startsWith("CJ_Bswap")) { usedCodes.add("ar") }
    else if (name.startsWith("CJ_SYNC_")) { usedCodes.add("ab") }
    else if (name.startsWith("CJ_IO_") || name.startsWith("CJ_BUFFER_")) { usedCodes.add("ah") }
    else if (name.startsWith("CJ_REFLECT_")) { usedCodes.add("am") }
}

private func SymbolReferencesStdPackage(name: String, code: String, pkgName: String): Bool {
    if (name.startsWith("_CN" + code) ||
        name.startsWith("_CV" + code) ||
        name.startsWith("_CPI" + code) ||
        name.startsWith("_CGF" + code) ||
        name.startsWith("_CGV" + code)) {
        return true
    }
    if (name.startsWith(pkgName + ":") || name.startsWith(pkgName + ".") || name.contains(pkgName + ":")) {
        return true
    }
    // Generic instantiations or cross-package signatures referencing types from this std package.
    if (name.startsWith("_C") &&
        (name.contains("CN" + code) || name.contains("RN" + code) || name.contains("NN" + code))) {
        return true
    }
    return false
}

private func MarkUsedStdPackagesFromSymbol(name: String, candidates: HashMap<String, String>,
    usedCodes: HashSet<String>): Unit {
    if (name.isEmpty()) {
        return
    }
    if (SymbolReferencesStdPackage(name, "am", "std.reflect")) {
        usedCodes.add("am")
    }
    MarkUsedStdPackagesFromFFISymbol(name, usedCodes)
    for ((code, pkgName) in candidates) {
        if (usedCodes.contains(code)) {
            continue
        }
        if (SymbolReferencesStdPackage(name, code, pkgName)) {
            usedCodes.add(code)
        }
    }
}

private func CurrentPackageInitPrefix(pkgName: String): String {
    var orgName = ""
    var newPkgName = pkgName
    if (let Some(pos) <- pkgName.indexOf("::")) {
        orgName = pkgName[0..pos + 1]
        if (pkgName.size > pos + 2) {
            newPkgName = pkgName[pos + 2..]
        } else {
            newPkgName = ""
        }
    }
    let encoded = if (let Some(shortCode) <- StdPackageMangle(newPkgName)) {
        shortCode
    } else {
        MangleName(orgName + newPkgName)
    }
    return "_CGP" + encoded
}

private func HasAnyUseOutsideInitCallers(fn: LLVMValueRef, currentPkgPrefix: String): Bool {
    var useRef = unsafe { LLVMGetFirstUse(fn) }
    while (!useRef.isNull()) {
        let userInst = unsafe { LLVMSelfhostGetUserInstruction(useRef) }
        if (userInst.isNull()) {
            return true
        }
        let parentBB = unsafe { LLVMGetInstructionParent(userInst) }
        if (parentBB.isNull()) {
            return true
        }
        let parentFn = unsafe { LLVMGetBasicBlockParent(parentBB) }
        if (parentFn.isNull()) {
            return true
        }
        let parentName = LLVMCStringToString(unsafe { LLVMGetValueName(parentFn) }) ?? ""
        if (!IsCurrentPkgImportsInitOrResetFunc(parentName, currentPkgPrefix)) {
            return true
        }
        useRef = unsafe { LLVMGetNextUse(useRef) }
    }
    return false
}

// Prunes calls to pure std.* package initializers (_CGP<code>{ii,il,if}Hv) from
// the current package's importsInit / literalImportsInit / flagReset functions
// when zero non-init symbols from that std.* package are referenced anywhere
// across all split LLVM modules of the current package (for example, an unused
// `import std.regex.*` or `import std.convert.*`).
//
// Conservatively aborts if the current package references std.reflect so
// dynamic PackageInfo lookups continue to observe all imported std packages.
public func PruneUnusedStdPackageInitsInModules(modules: ArrayList<LLVMModuleHandle>,
    currentPkgName: String,
    onEraseValue!: (LLVMValueRef) -> Unit = { _ => () },
    onDeleteFunc!: (LLVMValueRef) -> Unit = { _ => () }): Int64 {
    if (modules.isEmpty() || currentPkgName == "std.reflect") {
        return 0
    }
    let currentPkgPrefix = CurrentPackageInitPrefix(currentPkgName)
    let candidates = HashMap<String, String>()
    let callerFuncs = ArrayList<(LLVMModuleHandle, LLVMValueRef)>()

    // Phase 1: Collect candidate pure std.* package init calls inside
    // _CGP<cur>{fi,fl,if}Hv across all split modules.
    for (mod in modules) {
        var fn = unsafe { LLVMGetFirstFunction(mod.raw) }
        while (!fn.isNull()) {
            if (unsafe { LLVMIsDeclaration(fn) } == 0) {
                let fnName = LLVMCStringToString(unsafe { LLVMGetValueName(fn) }) ?? ""
                if (IsCurrentPkgImportsInitOrResetFunc(fnName, currentPkgPrefix)) {
                    callerFuncs.add((mod, fn))
                    var bb = unsafe { LLVMGetFirstBasicBlock(fn) }
                    while (!bb.isNull()) {
                        var inst = unsafe { LLVMGetFirstInstruction(bb) }
                        while (!inst.isNull()) {
                            if (unsafe { LLVMSelfhostIsCallInst(inst) } != 0) {
                                let callee = unsafe { LLVMGetCalledValue(inst) }
                                if (!callee.isNull() && !unsafe { LLVMIsAFunction(callee) }.isNull()) {
                                    let calleeName = LLVMCStringToString(unsafe { LLVMGetValueName(callee) }) ?? ""
                                    if (let Some((code, _)) <- TryExtractStdPkgInitTarget(calleeName)) {
                                        if (let Some(pkgName) <- PureStdPackageNameByShortCode(code)) {
                                            if (pkgName != currentPkgName) {
                                                candidates[code] = pkgName
                                            }
                                        }
                                    }
                                }
                            }
                            inst = unsafe { LLVMGetNextInstruction(inst) }
                        }
                        bb = unsafe { LLVMGetNextBasicBlock(bb) }
                    }
                }
            }
            fn = unsafe { LLVMGetNextFunction(fn) }
        }
    }

    if (candidates.isEmpty()) {
        return 0
    }

    // Phase 2: Scan all used functions and globals across all modules to find
    // which candidate std.* packages have any real (non-init) reference.
    let usedCodes = HashSet<String>()
    for (mod in modules) {
        var fn = unsafe { LLVMGetFirstFunction(mod.raw) }
        while (!fn.isNull()) {
            let isDecl = unsafe { LLVMIsDeclaration(fn) } != 0
            if (!isDecl || !unsafe { LLVMGetFirstUse(fn) }.isNull()) {
                let fnName = LLVMCStringToString(unsafe { LLVMGetValueName(fn) }) ?? ""
                if (let Some((code, _)) <- TryExtractStdPkgInitTarget(fnName)) {
                    if (HasAnyUseOutsideInitCallers(fn, currentPkgPrefix)) {
                        usedCodes.add(code)
                    }
                } else if (!IsCurrentPkgAnyInitFunc(fnName, currentPkgPrefix)) {
                    MarkUsedStdPackagesFromSymbol(fnName, candidates, usedCodes)
                }
            }
            fn = unsafe { LLVMGetNextFunction(fn) }
        }
        var gv = unsafe { LLVMGetFirstGlobal(mod.raw) }
        while (!gv.isNull()) {
            let isDecl = unsafe { LLVMIsDeclaration(gv) } != 0
            if (!isDecl || !unsafe { LLVMGetFirstUse(gv) }.isNull()) {
                let gvName = LLVMCStringToString(unsafe { LLVMGetValueName(gv) }) ?? ""
                MarkUsedStdPackagesFromSymbol(gvName, candidates, usedCodes)
            }
            gv = unsafe { LLVMGetNextGlobal(gv) }
        }
    }

    // If the package actually uses std.reflect, keep all imported std packages
    // alive so dynamic PackageInfo reflection remains complete.
    if (usedCodes.contains("am")) {
        return 0
    }

    let prunedCodes = HashSet<String>()
    for ((code, _) in candidates) {
        if (!usedCodes.contains(code)) {
            prunedCodes.add(code)
        }
    }
    if (prunedCodes.isEmpty()) {
        return 0
    }

    // Phase 3: Erase pruned init/reset calls from _CGP<cur>{fi,fl,if}Hv.
    var prunedCalls: Int64 = 0
    let maybeDeadDecls = ArrayList<LLVMValueRef>()
    for ((_, fn) in callerFuncs) {
        var bb = unsafe { LLVMGetFirstBasicBlock(fn) }
        while (!bb.isNull()) {
            var inst = unsafe { LLVMGetFirstInstruction(bb) }
            while (!inst.isNull()) {
                let nextInst = unsafe { LLVMGetNextInstruction(inst) }
                if (unsafe { LLVMSelfhostIsCallInst(inst) } != 0) {
                    let callee = unsafe { LLVMGetCalledValue(inst) }
                    if (!callee.isNull() && !unsafe { LLVMIsAFunction(callee) }.isNull()) {
                        let calleeName = LLVMCStringToString(unsafe { LLVMGetValueName(callee) }) ?? ""
                        if (let Some((code, _)) <- TryExtractStdPkgInitTarget(calleeName)) {
                            if (prunedCodes.contains(code)) {
                                onEraseValue(inst)
                                unsafe { LLVMInstructionEraseFromParent(inst) }
                                maybeDeadDecls.add(callee)
                                prunedCalls++
                            }
                        }
                    }
                }
                inst = nextInst
            }
            bb = unsafe { LLVMGetNextBasicBlock(bb) }
        }
    }

    let deletedSet = HashSet<UIntNative>()
    for (decl in maybeDeadDecls) {
        let addr = decl.toUIntNative()
        if (deletedSet.contains(addr)) {
            continue
        }
        if (unsafe { LLVMIsDeclaration(decl) } != 0 && unsafe { LLVMGetFirstUse(decl) }.isNull()) {
            deletedSet.add(addr)
            onDeleteFunc(decl)
            unsafe { LLVMDeleteFunction(decl) }
        }
    }
    return prunedCalls
}

internal func PruneUnusedStdPackageInits(cgPkgContext: CGPkgContext): Unit {
    let options = cgPkgContext.GetGlobalOptions()
    if (options.enIncrementalCompilation || cgPkgContext.IsIncrementEnabled()) {
        return
    }
    let cgModules = cgPkgContext.GetCGModules()
    let handles = ArrayList<LLVMModuleHandle>(cgModules.size)
    for (mod in cgModules) {
        if (let Some(handle) <- mod.GetLLVMModule()) {
            handles.add(handle)
        }
    }
    let _ = PruneUnusedStdPackageInitsInModules(
        handles,
        cgPkgContext.GetCurrentPkgName(),
        onEraseValue: { value =>
            for (mod in cgModules) {
                mod.GetCGContext().PurgeDeletedValue(value)
            }
        },
        onDeleteFunc: { fn =>
            for (mod in cgModules) {
                mod.GetCGContext().PurgeDeletedFunction(fn)
            }
        }
    )
}
