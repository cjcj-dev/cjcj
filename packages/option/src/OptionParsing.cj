package cjcj::option

import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.tr
import cjcj::utils.CJC_ASSERT
import cjcj::utils.TryParseInt as UtilsTryParseInt
import std.collection.*
import std.core.Option as CoreOption

private func optionValueBelongsBackend(values: Array<Backend>, target: Backend): Bool {
    for (value in values) {
        if (value == Backend.ALL || value == target) { return true }
    }
    return false
}

private func optionValueBelongsGroup(values: Array<Group>, target: Group): Bool {
    for (value in values) {
        if (value == target) { return true }
    }
    return false
}

extend GlobalOptions {
    func ParseArguments(argList: ArgList): Bool {
        let delayed = ArrayList<OptionArgInstance>()
        var skipParsing = false
        for ((index, entry) in argList.entries.enumerate()) {
            CollectOrderedInputFiles(entry, UInt64(index))
            if (entry.argInstanceType == ArgInstanceType.Input) {
                argList.AddInput(argList.inputArgs[entry.index].value)
            } else {
                let opt = argList.optionArgs[entry.index]
                let pre = ParsePreAction(this, opt)
                if (pre.handled) {
                    OccurrenceCheck(opt, argList)
                    DeprecatedOptionCheck(opt)
                    if (!pre.success) { return false }
                    skipParsing = skipParsing || pre.skipParsing
                } else {
                    delayed.add(opt)
                }
            }
        }
        if (skipParsing) { return true }
        for (opt in delayed) {
            if (!TryParseOption(opt, argList)) { return false }
        }
        ProcessInputs(argList.GetInputs()) && PerformPostActions()
    }

    private func ErrorExperimentalOption(argName: String): Unit {
        Errorln(tr(
            argName + " is an experimental feature. \"--experimental\" option is required to enable experimental features.",
            argName + " 是实验性功能。启用实验性功能需要使用 \"--experimental\" 选项。"
        ))
    }

    private func TryParseOption(arg: OptionArgInstance, argList: ArgList): Bool {
        if (CANGJIE_VISIBLE_OPTIONS_ONLY && !arg.info.BelongsGroup(Group.VISIBLE)) {
            return false
        }
        if (!experimentalMode && !arg.info.BelongsGroup(Group.STABLE)) {
            ErrorExperimentalOption(arg.str)
            return false
        }
        for (optionValue in arg.info.values where optionValue.value == arg.value &&
            optionValueBelongsBackend(optionValue.backends, GetOptionsBackend())) {
            if (CANGJIE_VISIBLE_OPTIONS_ONLY && !optionValueBelongsGroup(optionValue.groups, Group.VISIBLE)) {
                Errorln(tr(
                    "invalid value: '" + optionValue.value + "'",
                    "值无效：'" + optionValue.value + "'"
                ))
                return false
            }
            if (!experimentalMode && !optionValueBelongsGroup(optionValue.groups, Group.STABLE)) {
                ErrorExperimentalOption(arg.str)
                return false
            }
            break
        }
        DeprecatedOptionCheck(arg)
        match (ParseOption(arg)) {
            case Some(success) =>
                OccurrenceCheck(arg, argList)
                return success
            case None =>
                // Every recognized option must have a handler.
                CJC_ASSERT(false)
                throw NoneValueException()
        }
    }

    private func DeprecatedOptionCheck(arg: OptionArgInstance): Unit {
        let id = arg.info.GetID()
        if (id == ID.STATIC_LIBS || id == ID.DY_LIBS || id == ID.COMPILE_AS_EXE) {
            emitOptionDiag(BasicDiagKindRefactor.driver_deprecated_option, arg.str, "")
        }
    }

    private func CollectOrderedInputFiles(entry: ArgListEntry, index: UInt64): Unit {
        if (entry.argInstanceType == ArgInstanceType.Input) {
            inputFileOrder.add(OrderedInput(argList.inputArgs[entry.index].value, index))
        } else {
            let opt = argList.optionArgs[entry.index]
            match (opt.info.GetID()) {
                case ID.LIBRARY => inputLibraryOrder.add(OrderedInput(opt.value, index))
                case ID.LINK_OPTION => inputLinkOptionOrder.add(OrderedInput(opt.value, index))
                case ID.LINK_OPTIONS => inputLinkOptionsOrder.add(OrderedInput(opt.value, index))
                case _ => ()
            }
        }
    }

    private func OccurrenceCheck(arg: OptionArgInstance, argList: ArgList): Unit {
        if (argList.IsSpecified(arg.info.GetID()) &&
            arg.info.GetOccurrenceType() == Occurrence.SINGLE_OCCURRENCE && !argList.IsWarned(arg.info.GetID())) {
            var name = arg.info.GetName()
            if (!arg.info.GetAlias().isEmpty()) { name += "' or '" + arg.info.GetAlias() }
            Warningln("'" + name + "' is specified multiple times. The last one is chosen.")
            argList.MarkWarned(arg.info.GetID())
        }
        argList.MarkSpecified(arg)
    }

    public func GenerateFrontendOptions(): Array<String> {
        let out = ArrayList<String>()
        var outputIndex: Int64 = -1
        for (i in 0..=argList.entries.size) {
            if (i == argList.endOfOptions) {
                outputIndex = out.size
                out.add("--")
            }
            if (i == argList.entries.size) { break }
            let entry = argList.entries[i]
            if (entry.argInstanceType == ArgInstanceType.Input) {
                out.add(argList.inputArgs[entry.index].value)
            } else {
                let opt = argList.optionArgs[entry.index]
                if (opt.info.GetID() != ID.OUTPUT_FILE && !opt.info.BelongsGroup(Group.DRIVER)) {
                    if (opt.argType == ArgType.PartiallyParsed) {
                        out.add(opt.name)
                        out.add(opt.value)
                    } else {
                        out.add(opt.str)
                    }
                }
            }
        }
        let multiBC = (aggressiveParallelCompile.ToOption() ?? 0u64) > 1u64
        if (!frontendOutputFiles.isEmpty() && !multiBC) {
            if (outputIndex < 0) { outputIndex = out.size }
            out.add("-o", at: outputIndex)
            out.add(frontendOutputFiles[0].filePath, at: outputIndex + 1)
        }
        return out.toArray()
    }

    public static func ParseIntOptionValue(
        arg: OptionArgInstance,
        from!: Int64 = -2147483648,
        to!: Int64 = 2147483647
    ): CoreOption<Int64> {
        if (let Some(number) <- UtilsTryParseInt(arg.value)) {
            let parsedValue = Int64(number)
            if (parsedValue >= from && parsedValue <= to) {
                return Some(parsedValue)
            }
        }
        Errorln(tr("The value of " + arg.name + " is invalid.", arg.name + " 的值无效。"))
        return None
    }
}
