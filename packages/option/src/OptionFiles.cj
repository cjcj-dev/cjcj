package cjcj::option

import cjcj::basic.DEFAULT_POSITION as BasicDefaultPosition
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.tr
import cjcj::utils.AccessResultType as UtilsAccessResultType
import cjcj::utils.FileMode as UtilsFileMode
import std.collection.*

let CJO_EXTENSION: String = "cjo"
private let BC_EXTENSION: String = "bc"
private let CJ_EXTENSION: String = "cj"
private let ARCHIVE_EXTENSION: String = "a"
private let OBJECT_EXTENSION: String = "o"
private let COFF_OBJECT_EXTENSION: String = "obj"

private func emitDirectoryAccessFailure(path: String, result: UtilsAccessResultType): Unit {
    match (result) {
        case UtilsAccessResultType.NO_PERMISSION => emitOptionDiag(BasicDiagKindRefactor.permission_denied, path)
        case _ => emitOptionDiag(BasicDiagKindRefactor.no_such_directory, path)
    }
}

extend GlobalOptions {
    private func ReplaceInputFileName(oldName: String, newName: String): Unit {
        for (index in 0..inputFileOrder.size where inputFileOrder[index].value == oldName) {
            inputFileOrder[index] = OrderedInput(newName, inputFileOrder[index].index)
        }
    }

    // Keep the MaybeString overloads for callers that use hasValue and value.
    public func CheckDirectoryPath(path: String): MaybeString {
        return MaybeString(CheckedDirectoryPath(path))
    }

    public static func ValidateInputFilePath(path: String, notFoundError: BasicDiagKindRefactor): MaybeString {
        return MaybeString(ValidateInputFilePath(path, notFoundError, None))
    }

    internal func CheckedDirectoryPath(path: String): ?String {
        if (!FileExist(path)) {
            emitOptionDiag(BasicDiagKindRefactor.driver_warning_no_such_directory, path, ARGUMENT_IGNORED_SUFFIX)
            return None
        }
        if (!IsDir(path)) {
            emitOptionDiag(BasicDiagKindRefactor.driver_warning_not_a_directory, path, ARGUMENT_IGNORED_SUFFIX)
            return None
        }
        let absPath = GetAbsPath(path)
        if (absPath.isNone()) {
            emitOptionDiag(BasicDiagKindRefactor.driver_warning_invalid_path, path, ARGUMENT_IGNORED_SUFFIX)
        }
        return absPath
    }

    public func ValidateDirectoryPath(path: String, mode!: UtilsFileMode = UtilsFileMode.FM_EXIST): ?String {
        let accessResult = AccessFileWithResult(path, mode)
        if (!IsAccessOK(accessResult)) {
            emitDirectoryAccessFailure(path, accessResult)
            return None
        }
        if (!IsDir(path)) {
            emitOptionDiag(BasicDiagKindRefactor.not_a_directory, path)
            return None
        }
        if (mode == UtilsFileMode.FM_WRITE) {
            let execResult = AccessFileWithResult(path, UtilsFileMode.FM_EXE)
            if (!IsAccessOK(execResult)) {
                emitDirectoryAccessFailure(path, execResult)
                return None
            }
        }
        let absPath = GetAbsPath(path)
        if (absPath.isNone()) {
            emitOptionDiag(BasicDiagKindRefactor.invalid_path, path)
        }
        return absPath
    }

    public func CheckInputFilePath(path: String): ?String {
        if (!FileExist(path)) {
            emitOptionDiag(BasicDiagKindRefactor.driver_warning_no_such_file_or_directory, path, ARGUMENT_IGNORED_SUFFIX)
            return None
        }
        if (!CanAccessFile(path, UtilsFileMode.FM_READ)) {
            emitOptionDiag(BasicDiagKindRefactor.driver_warning_permission_denied, path, ARGUMENT_IGNORED_SUFFIX)
            return None
        }
        if (IsDir(path)) {
            emitOptionDiag(BasicDiagKindRefactor.driver_warning_not_a_file, path, ARGUMENT_IGNORED_SUFFIX)
            return None
        }
        let absPath = GetAbsPath(path)
        if (absPath.isNone()) {
            emitOptionDiag(BasicDiagKindRefactor.driver_warning_invalid_path, path, ARGUMENT_IGNORED_SUFFIX)
        }
        return absPath
    }

    public static func ValidateInputFilePath(path: String): ?String {
        return ValidateInputFilePath(path, BasicDiagKindRefactor.driver_invalid_source_file, None)
    }

    public static func ValidateInputFilePath(
        path: String,
        notFoundError: BasicDiagKindRefactor,
        diag: ?BasicDiagnosticEngine
    ): ?String {
        if (IsPathAboveLengthLimit(path)) {
            (diag ?? BasicDiagnosticEngine()).DiagnoseRefactor(
                BasicDiagKindRefactor.driver_path_exceeds_length_limit,
                BasicDefaultPosition,
                path,
                FILE_PATH_MAX_LENGTH.toString()).Emit()
            return None
        }
        if (!FileExist(path)) {
            emitOptionDiag(notFoundError, path, diag: diag)
            return None
        }
        if (!CanAccessFile(path, UtilsFileMode.FM_READ)) {
            emitOptionDiag(BasicDiagKindRefactor.permission_denied, path, diag: diag)
            return None
        }
        if (IsDir(path)) {
            emitOptionDiag(BasicDiagKindRefactor.not_a_file, path, diag: diag)
            return None
        }
        let absPath = GetAbsPath(path)
        if (absPath.isNone()) {
            emitOptionDiag(BasicDiagKindRefactor.invalid_path, path, diag: diag)
        }
        return absPath
    }

    private func VerifyFileExtension(file: String, fullPath: String, extension: String): Bool {
        if (GetFileExtension(fullPath) != extension) {
            emitOptionDiag(
                BasicDiagKindRefactor.driver_warning_unexpected_file_extension,
                extension,
                file,
                fullPath,
                ARGUMENT_IGNORED_SUFFIX
            )
            return false
        }
        return true
    }

    private func HandleArchiveExtension(value: String): Bool {
        let fullPath = ValidateInputFilePath(value, BasicDiagKindRefactor.driver_invalid_binary_file, None) ?? return false
        let extension = GetFileExtension(value)
        if (!VerifyFileExtension(value, fullPath, extension)) { return true }
        inputObjs.add(fullPath)
        ReplaceInputFileName(value, fullPath)
        return true
    }

    private func HandleCJOExtension(value: String): Bool {
        let fullPath = ValidateInputFilePath(value, BasicDiagKindRefactor.driver_invalid_binary_file, None) ?? return false
        if (!VerifyFileExtension(value, fullPath, CJO_EXTENSION)) { return true }
        if (!inputCjoFile.isEmpty()) {
            emitOptionDiag(BasicDiagKindRefactor.driver_require_one_package_directory_scan_dependency, "--scan-dependency")
            return false
        }
        inputCjoFile = value
        return true
    }

    private func HandleCJExtension(value: String): Bool {
        if (compilePackage) {
            emitOptionDiag(BasicDiagKindRefactor.driver_unsupport_compile_package_with_source_file, value)
            return false
        }
        let fullPath = ValidateInputFilePath(value) ?? return false
        if (!VerifyFileExtension(value, fullPath, CJ_EXTENSION)) { return true }
        srcFiles.add(value)
        return true
    }

    private func HandleCJDExtension(value: String): Bool {
        if (compilePackage) {
            emitOptionDiag(BasicDiagKindRefactor.driver_unsupport_compile_package_with_source_file, value)
            return false
        }
        if (ValidateInputFilePath(value).isNone()) { return false }
        srcFiles.add(value)
        return true
    }

    private func HandleBCExtension(value: String): Bool {
        let fullPath = ValidateInputFilePath(value) ?? return false
        if (!VerifyFileExtension(value, fullPath, BC_EXTENSION)) { return true }
        bcInputFiles.add(fullPath)
        ReplaceInputFileName(value, fullPath)
        return true
    }

    private func HandleNoExtension(value: String): Bool {
        if (IsPathAboveLengthLimit(value)) {
            emitOptionDiag(
                BasicDiagKindRefactor.driver_path_exceeds_length_limit,
                value,
                FILE_PATH_MAX_LENGTH.toString()
            )
            return false
        }
        if (!FileExist(value)) {
            emitOptionDiag(BasicDiagKindRefactor.driver_invalid_file_or_directory, value)
            return false
        }
        if (IsDir(value)) {
            if (!compilePackage) {
                emitOptionDiag(BasicDiagKindRefactor.driver_unsupport_compile_source_file_with_path, value)
            }
            if (ValidateDirectoryPath(value).isNone()) { return false }
            packagePaths.add(value)
        } else {
            emitOptionDiag(BasicDiagKindRefactor.driver_warning_argument_unused, value)
        }
        return true
    }

    func ProcessInputs(inputs: Array<String>): Bool {
        for (input in inputs) {
            let ext = GetFileExtension(input)
            let accepted = match {
                case ext == OBJECT_EXTENSION || ext == ARCHIVE_EXTENSION || ext == COFF_OBJECT_EXTENSION =>
                    HandleArchiveExtension(input)
                case ext == CJ_EXTENSION && !compileCjd => HandleCJExtension(input)
                case ext == BC_EXTENSION => HandleBCExtension(input)
                case ext == CJO_EXTENSION => HandleCJOExtension(input)
                case HasCJDExtension(input) && compileCjd => HandleCJDExtension(input)
                case _ => HandleNoExtension(input)
            }
            if (!accepted) { return false }
        }
        if (compilePackage && packagePaths.isEmpty()) {
            emitOptionDiag(BasicDiagKindRefactor.driver_require_package_directory)
            return false
        }
        // C++ src/Option/Option.cpp:894-908 (dev_perf ancestor 18da0bfb).
        if (compilePackage && packagePaths.size > 1) {
            let seenPaths = HashSet<String>()
            for (packagePath in packagePaths) {
                let canonical = GetAbsPath(packagePath) ?? NormalizePath(packagePath)
                if (seenPaths.contains(canonical)) {
                    Errorln(tr(
                        "duplicate package path '" + packagePath + "' specified with '-p'",
                        "使用 '-p' 指定了重复的包路径 '" + packagePath + "'"
                    ))
                    return false
                }
                seenPaths.add(canonical)
            }
        }
        return true
    }

    private func CheckOutputPathLength(): Bool {
        let defaultOutputNameLen = GetDefaultOutputNameLength(target: target)
        let fullLength = if (IsDir(output)) { output.size + defaultOutputNameLen } else { output.size }
        if (fullLength > FILE_PATH_MAX_LENGTH) {
            emitOptionDiag(
                BasicDiagKindRefactor.driver_path_exceeds_length_limit,
                "the output file",
                FILE_PATH_MAX_LENGTH.toString()
            )
            return false
        }
        if (fullLength > FILE_PATH_MAX_LENGTH - 15) {
            emitOptionDiag(
                BasicDiagKindRefactor.driver_warning_path_close_to_length_limit,
                "the output file",
                FILE_PATH_MAX_LENGTH.toString()
            )
        }
        return true
    }

    func ReprocessOutputs(): Bool {
        if (outputsReprocessed) { return true }
        if (let Some(dir) <- outputDir.ToOption()) {
            if (IsAbsolutePath(output)) {
                Errorln(tr(
                    "'-o' does not accept absolute path when '--output-dir' is specified",
                    "指定 '--output-dir' 时，'-o' 不接受绝对路径"
                ))
                return false
            }
            output = JoinPath(dir, output)
            let outputDirAbs = ValidateDirectoryPath(dir, mode: UtilsFileMode.FM_WRITE) ?? return false
            outputDir = MaybeString(outputDirAbs)
        }

        let outputIsDir = IsDir(output)
        let dirPath = GetDirPath(output)
        let saveDir = if (outputIsDir) { output } else if (dirPath.isEmpty()) { "/" } else { dirPath }
        let saveDirAbs = ValidateDirectoryPath(saveDir, mode: UtilsFileMode.FM_WRITE) ?? return false
        output = if (outputIsDir) { saveDirAbs } else { JoinPath(saveDirAbs, GetFileName(output)) }
        if (!CheckOutputPathLength()) { return false }
        if (!compileMacroPackage && StartsWith(GetFileName(output), "lib-macro_")) {
                Errorln(tr(
                    "Cannot support specify file prefix 'lib-macro_' without '--compile-macro' option.",
                    "未使用 '--compile-macro' 选项时，不能指定文件前缀 'lib-macro_'。"
                ))
            return false
        }
        outputsReprocessed = true
        return true
    }

    // The driver also checks the resolved filename and SDK adapter when either was implicit.
    public func CheckWasmComponentOutput(file: String, adapter: String): Bool {
        // Both callers resolve the parent directory even when the output does not exist yet.
        let destination = GetAbsPath(file) ?? file
        for (input in [adapter, wasmWit] where !input.isEmpty()) {
            if (let Some(source) <- GetAbsPath(input)) {
                @When[os == "Windows"]
                let (src, dest, path) = (source.toAsciiLower(), destination.toAsciiLower(), file.toAsciiLower())
                @When[os != "Windows"]
                let (src, dest, path) = (source, destination, file)
                // Atomic publication replaces the directory entry even if it is a symlink.
                let prefix = JoinPath(src, "")
                let insideWit = input == wasmWit && IsDir(source) &&
                    (path.startsWith(prefix) || dest.startsWith(prefix))
                if (src == dest || insideWit) {
                    emitOptionDiag(BasicDiagKindRefactor.input_file_overwritten_by_generated_output, input)
                    return false
                }
            }
        }
        return true
    }

    func ReprocessInputs(): Bool {
        if (IsDir(output)) { return true }
        if (target.IsWasiComponent() && !CheckWasmComponentOutput(output, wasmAdapter)) { return false }
        let inputsToCheck = ArrayList<String>()
        for (input in argList.GetInputs()) { inputsToCheck.add(input) }
        if (compilePackage) {
            for (packagePath in packagePaths) {
                for (fileName in GetAllFilesUnderCurrentPath(packagePath, "cj")) {
                    inputsToCheck.add(JoinPath(packagePath, fileName))
                }
            }
        }
        for (inputFile in inputsToCheck) {
            if (let Some(absInputFile) <- GetAbsPath(inputFile)) {
                if (absInputFile != output) { continue }
                emitOptionDiag(BasicDiagKindRefactor.input_file_overwritten_by_generated_output, inputFile)
            } else {
                emitOptionDiag(BasicDiagKindRefactor.no_such_file_or_directory, inputFile)
            }
            return false
        }
        return true
    }
}
