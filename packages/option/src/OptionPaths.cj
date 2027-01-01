package cjcj::option

import cjcj::utils.CJC_ASSERT
import std.collection.*
import std.sort.*

private func replaceStrings(target: ArrayList<String>, values: Array<String>): Unit {
    target.clear()
    for (value in values) { target.add(value) }
}

private func joinSortedStrings(values: ArrayList<String>): String {
    sort(values)
    var result = ""
    // Length-prefix each name so that different input lists never produce the same key.
    for (name in values) { result += "${name.size}:${name}" }
    result
}

extend GlobalOptions {
    public func ReadPathsFromEnvironmentVars(environmentVars: HashMap<String, String>): Unit {
        environment.allVariables.clear()
        for ((key, value) in environmentVars) {
            environment.allVariables.add(key, value)
        }
        if (let Some(value) <- environmentVars.get("CANGJIE_PATH")) {
            replaceStrings(environment.cangjiePaths, SplitEnvironmentPaths(value))
        }
        if (let Some(value) <- environmentVars.get("CANGJIE_HOME")) {
            environment.cangjieHome = MaybeString(GetAbsPath(value))
        }
        if (let Some(value) <- environmentVars.get("LIBRARY_PATH")) {
            replaceStrings(environment.libraryPaths, SplitEnvironmentPaths(value))
        }
        if (let Some(value) <- environmentVars.get("PATH")) {
            replaceStrings(environment.paths, SplitEnvironmentPaths(value))
        }
        if (let Some(value) <- environmentVars.get("SDKROOT")) {
            environment.macOSSDKRoot = MaybeString(GetAbsPath(value))
        }
    }

    public func GetCangjieLibHostPathName(): String {
        var name = host.OSToString()
        if (host.env == EnvironmentType.OHOS) { name += "_" + host.EnvironmentToString() }
        return name + "_" + host.ArchToString() + "_" + BackendToString(backend)
    }

    public func GetCangjieLibTargetPathName(): String {
        if (target.IsWasm()) {
            return target.ArchToString() + "_" + target.OSToString() + "_" + BackendToString(backend)
        }
        var name = target.OSToString()
        if (target.env != EnvironmentType.GNU && target.env != EnvironmentType.NOT_AVAILABLE) {
            var envName = target.EnvironmentToString()
            if (target.env == EnvironmentType.ANDROID && target.ArchToString() != "arm" &&
                !target.apiLevel.isEmpty() && envName.size >= target.apiLevel.size) {
                envName = envName[0..envName.size - target.apiLevel.size]
            }
            name += "_" + envName
        }
        return name + "_" + target.ArchToString() + "_" + BackendToString(backend)
    }

    public func SetCompilationCachedPath(): Unit {
        if (let Some(dir) <- outputDir.ToOption()) {
            compilationCachedPath = dir
        } else if (IsDir(output)) {
            compilationCachedPath = output
        } else {
            compilationCachedPath = GetDirPath(output)
        }
        CJC_ASSERT(!compilationCachedPath.isEmpty())
        compilationCacheNamespace = ".cached"
        if (target.IsWasm() && enIncrementalCompilation) {
            if (let Some(identity) <- GetWasmToolchainIdentity(cangjieHome, GetCangjieLibTargetPathName())) {
                compilationCacheNamespace = ".cached-wasm-" + identity
            } else {
                enIncrementalCompilation = false
                Warningln("The wasm toolchain identity (lib/" + GetCangjieLibTargetPathName() +
                    "/wasm-toolchain.id) is missing; compiling without the incremental cache.")
            }
        }
    }

    public func GetCacheRelativeFilePath(filePath: String): String {
        if (compilationCachedPath.isEmpty()) { return GetFileName(filePath) }
        let absFilePath = GetAbsPath(filePath) ?? return GetFileName(filePath)
        return GetRelativePath(JoinPath(compilationCachedPath, ""), absFilePath) ?? GetFileName(filePath)
    }

    public func GenerateNamesOfCachedDirAndFile(fullPackageName: String): CachePathName {
        let fileName = if (compilePackage) {
            fullPackageName
        } else {
            let sortedSrcFiles = ArrayList<String>()
            for (srcFile in srcFiles) {
                sortedSrcFiles.add(GetCacheRelativeFilePath(srcFile))
            }
            joinSortedStrings(sortedSrcFiles)
        }
        let folder = JoinPath(compilationCachedPath, compilationCacheNamespace)
        return CachePathName(folder, StableHashString(fileName))
    }

    public func GenerateCachedPathName(fullPackageName: String, extension: String): String {
        let names = GenerateNamesOfCachedDirAndFile(fullPackageName)
        if (!FileExist(names.dir)) { let _ = CreateDirectory(names.dir) }
        return JoinPath(names.dir, names.file + extension)
    }

    public func GenerateCachedPathNameForCodeGen(subModuleName: String, extension: String): String {
        let hashedFileName = if (codegenDebugMode) { subModuleName } else { StableHashString(subModuleName) }
        let folder = JoinPath(compilationCachedPath, compilationCacheNamespace)
        if (!FileExist(folder)) { let _ = CreateDirectory(folder) }
        return JoinPath(folder, hashedFileName + extension)
    }

    public func GetHashedObjFileName(objFileName: String): String {
        return JoinPath(compilationCachedDir, StableHashString(compilationCachedFileName + objFileName))
    }

    public func GetHashedObjFileNameForPackage(fullPackageName: String, objFileName: String): String {
        let names = GenerateNamesOfCachedDirAndFile(fullPackageName)
        return JoinPath(names.dir, StableHashString(names.file + objFileName))
    }

    public func UpdateCachedDirName(fullPackageName: String): Unit {
        let names = GenerateNamesOfCachedDirAndFile(fullPackageName)
        compilationCachedDir = names.dir
        compilationCachedFileName = names.file
    }

    public static func GetSharedLibraryExtension(osType: OSType): String {
        return match (osType) {
            case OSType.WINDOWS => ".dll"
            case OSType.DARWIN | OSType.IOS => ".dylib"
            case OSType.LINUX => ".so"
            case OSType.WASI | OSType.WASIP2 | OSType.WASIP3 | OSType.JS => ".a"
            case OSType.UNKNOWN => ".so"
        }
    }
}
