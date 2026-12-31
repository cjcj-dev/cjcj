package cjcj::option

import cjcj::basic.PrintCommandDesc as BasicPrintCommandDesc
import cjcj::basic.PrintIndentOnly as BasicPrintIndentOnly
import cjcj::basic.applyLocaleOption
import cjcj::basic.isZh
import cjcj::basic.tr
import std.collection.*
import std.core.Option as CoreOption
import std.sync.Mutex

private let OPTION_WIDTH: Int64 = 28

private func printIndentOnly(indent: Int64, numSpaces!: Int64 = 2): Unit {
    BasicPrintIndentOnly(UInt64(indent), numSpaces: UInt64(numSpaces))
}

private func printCommandDesc(option: String, desc: String): Unit {
    BasicPrintCommandDesc(option, desc, OPTION_WIDTH)
}

private func containsBackendValue(values: Array<Backend>, target: Backend): Bool {
    for (value in values) {
        if (value == Backend.ALL || value == target) { return true }
    }
    return false
}

private func containsGroupValue(values: Array<Group>, target: Group): Bool {
    for (value in values) {
        if (value == target) { return true }
    }
    return false
}

public enum Visibility { | VISIBLE | INVISIBLE }

public enum OptionType { | GENERAL | EXPERIMENTAL }

public class OptionValue {
    public let value: String
    public let help: String
    public let backends: Array<Backend>
    public let groups: Array<Group>

    public init(value: String, help: String, backends: Array<Backend>, groups: Array<Group>) {
        this.value = value
        this.help = help
        this.backends = backends
        this.groups = groups
    }
}

public class OptionInfo {
    public let name: String
    public let id: ID
    public let kind: Kind
    public let backends: Array<Backend>
    public let groups: Array<Group>
    public let alias: String
    public let values: Array<OptionValue>
    public let occurrence: Occurrence
    public let help: String
    public let visible: Visibility
    public let optionType: OptionType

    public init(
        name: String,
        id: ID,
        kind: Kind,
        backends: Array<Backend>,
        groups: Array<Group>,
        alias: String,
        values: Array<OptionValue>,
        occurrence: Occurrence,
        help: String,
        visible!: Visibility = Visibility.VISIBLE,
        optionType!: OptionType = OptionType.GENERAL
    ) {
        this.name = name
        this.id = id
        this.kind = kind
        this.backends = backends
        this.groups = groups
        this.alias = alias
        this.values = values
        this.occurrence = occurrence
        this.help = help
        this.visible = visible
        this.optionType = optionType
    }

    public func GetID(): ID { return id }
    public func GetAlias(): String { return alias }
    public func GetKind(): Kind { return kind }
    public func GetGroups(): Array<Group> { return groups }
    public func GetName(): String { return name }
    public func GetOptionValues(): Array<OptionValue> { return values }
    public func GetOccurrenceType(): Occurrence { return occurrence }

    public func BelongsGroup(group: Group): Bool {
        for (item in groups) { if (item == group) { return true } }
        return false
    }

    public func BelongsToAnyOfGroup(targets: Array<Group>): Bool {
        for (target in targets) {
            if (BelongsGroup(target)) { return true }
        }
        return false
    }

    public func BelongsToBackend(target: Backend): Bool {
        for (backend in backends) {
            if (backend == Backend.ALL || backend == target) { return true }
        }
        return false
    }
}

public open class ArgInstance {
    public let argInstanceType: ArgInstanceType
    public var str: String = ""
    protected init(argInstanceType: ArgInstanceType) {
        this.argInstanceType = argInstanceType
    }
}

public class InputArgInstance <: ArgInstance {
    public let value: String
    public init(value: String) {
        super(ArgInstanceType.Input)
        this.value = value
        str = value
    }
}

public class OptionArgInstance <: ArgInstance {
    public let info: OptionInfo
    public var name: String
    public var argType: ArgType = ArgType.PartiallyParsed
    public var hasJoinedValue: Bool = false
    public var value: String

    public init(info: OptionInfo, name: String, value!: String = "") {
        super(ArgInstanceType.Option)
        this.info = info
        this.name = name
        this.value = value
    }
}

public class ArgListEntry {
    public let argInstanceType: ArgInstanceType
    public let index: Int64
    public init(argInstanceType: ArgInstanceType, index: Int64) {
        this.argInstanceType = argInstanceType
        this.index = index
    }
}

public class ArgList {
    public let args: ArrayList<ArgInstance> = ArrayList<ArgInstance>()
    public let inputArgs: ArrayList<InputArgInstance> = ArrayList<InputArgInstance>()
    public let optionArgs: ArrayList<OptionArgInstance> = ArrayList<OptionArgInstance>()
    public let entries: ArrayList<ArgListEntry> = ArrayList<ArgListEntry>()
    // Entry index of an explicit --, which is neither an option nor an input.
    var endOfOptions: Int64 = -1
    public prop EndOfOptions: Int64 { get() { endOfOptions } }
    private let specified: ArrayList<ID> = ArrayList<ID>()
    private let warned: ArrayList<ID> = ArrayList<ID>()
    private let inputs: ArrayList<String> = ArrayList<String>()

    public init() {}

    public func AddParsedInput(input: String): Unit {
        let arg = InputArgInstance(input)
        inputArgs.add(arg)
        args.add(arg)
        entries.add(ArgListEntry(ArgInstanceType.Input, inputArgs.size - 1))
    }

    public func AddParsedOption(arg: OptionArgInstance): Unit {
        optionArgs.add(arg)
        args.add(arg)
        entries.add(ArgListEntry(ArgInstanceType.Option, optionArgs.size - 1))
    }

    public func MarkSpecified(arg: OptionArgInstance): Unit {
        if (!containsID(specified, arg.info.GetID())) { specified.add(arg.info.GetID()) }
    }

    public func IsSpecified(id: ID): Bool { return containsID(specified, id) }
    public func AddInput(input: String): Unit { inputs.add(input) }
    public func GetInputs(): Array<String> { return inputs.toArray() }
    public func MarkWarned(id: ID): Unit { if (!containsID(warned, id)) { warned.add(id) } }
    public func IsWarned(id: ID): Bool { return containsID(warned, id) }
}

private func containsID(values: ArrayList<ID>, target: ID): Bool {
    for (value in values) { if (value == target) { return true } }
    return false
}

public class OptionTable {
    private let frontendMode: Bool
    private let definitions: Array<OptionDefinition>
    private let parsedInfos: Array<CoreOption<OptionInfo>>
    private let infoMutex = Mutex()
    private var infos: CoreOption<Array<OptionInfo>>

    public prop optionInfos: Array<OptionInfo> {
        get() {
            synchronized(infoMutex) {
                if (let Some(existing) <- infos) { return existing }
                let materialized = Array<OptionInfo>(definitions.size, { i => materializeInfo(i) })
                infos = Some(materialized)
                return materialized
            }
        }
    }

    public init(infos: Array<OptionInfo>, frontendMode: Bool) {
        this.infos = Some(infos)
        this.frontendMode = frontendMode
        definitions = []
        parsedInfos = []
    }

    internal init(definitions: Array<OptionDefinition>, frontendMode: Bool) {
        this.definitions = definitions
        this.frontendMode = frontendMode
        parsedInfos = Array<CoreOption<OptionInfo>>(definitions.size, { _ => None })
        infos = None
    }

    // Reuse the same OptionInfo when a parsed option is later exposed through optionInfos.
    private func materializeInfo(index: Int64): OptionInfo {
        if (let Some(info) <- parsedInfos[index]) { return info }
        let info = definitions[index].makeInfo()
        parsedInfos[index] = Some(info)
        return info
    }

    private func ParseArgumentName(argStr: String): (String, CoreOption<String>) {
        if (let Some(pos) <- argStr.indexOf("=")) {
            return (argStr[0..pos], Some(argStr[pos + 1..]))
        }
        return (argStr, None)
    }

    private func matchesName(arg: String, hasValue: Bool, joined: Bool, name: String, alias: String, kind: Kind): Bool {
        if (joined) {
            return (kind == Kind.SEPARATED && !alias.isEmpty() && StartsWith(arg, alias)) ||
                (kind == Kind.CONTINOUS && StartsWith(arg, name))
        }
        return (arg == name || arg == alias) && (!hasValue || kind == Kind.FLAG_WITH_ARG || kind == Kind.SEPARATED)
    }

    private func matchesInfo(arg: String, hasValue: Bool, joined: Bool, info: OptionInfo, mode: Group): Bool {
        return (!CANGJIE_VISIBLE_OPTIONS_ONLY || info.BelongsGroup(Group.VISIBLE)) &&
            matchesName(arg, hasValue, joined, info.name, info.alias, info.kind) &&
            containsBackendValue(info.backends, Backend.CJNATIVE) &&
            (info.BelongsGroup(Group.GLOBAL) || info.BelongsGroup(mode))
    }

    private func findOption(arg: String, hasValue: Bool, joined: Bool): CoreOption<OptionInfo> {
        let mode = if (frontendMode) { Group.FRONTEND } else { Group.DRIVER }
        synchronized(infoMutex) {
            if (let Some(existing) <- infos) {
                for (info in existing) {
                    if (matchesInfo(arg, hasValue, joined, info, mode)) { return Some(info) }
                }
            } else {
                for (index in 0..definitions.size) {
                    if (let Some(info) <- parsedInfos[index]) {
                        // Parsed arguments expose their OptionInfo, including its mutable metadata arrays.
                        if (matchesInfo(arg, hasValue, joined, info, mode)) { return Some(info) }
                        continue
                    }
                    let definition = definitions[index]
                    if (CANGJIE_VISIBLE_OPTIONS_ONLY && !definition.groups.isVisible()) { continue }
                    if (definition.groups.isEnabled(frontendMode) &&
                        (definition.backend == Backend.ALL || definition.backend == Backend.CJNATIVE) &&
                        matchesName(arg, hasValue, joined, definition.name, definition.alias, definition.kind)) {
                        return Some(materializeInfo(index))
                    }
                }
            }
            return None
        }
    }

    private func checkValue(value: String, info: OptionInfo): Bool {
        if (info.values.isEmpty()) { return true }
        for (item in info.values) { if (item.value == value) { return true } }
        return false
    }

    public func ParseOptionArg(argStr: String): CoreOption<OptionArgInstance> {
        let (parsedArgName, maybeValue) = ParseArgumentName(argStr)
        var argName = parsedArgName
        var value = maybeValue ?? ""
        var found = findOption(argName, maybeValue.isSome(), false)
        var joinedWithoutSpace = false
        if (found.isNone()) {
            found = findOption(argStr, maybeValue.isSome(), true)
            if (let Some(info) <- found) {
                joinedWithoutSpace = true
                argName = if (info.kind == Kind.SEPARATED) { info.alias } else { info.name }
                value = argStr[argName.size..]
            }
        }
        if (let None <- found) {
            Errorln(tr("invalid option: '" + argName + "'.", "选项无效：'" + argName + "'。"))
            return None
        }
        let arg = OptionArgInstance(found.getOrThrow(), argName)
        arg.str = argStr
        arg.value = value
        arg.hasJoinedValue = maybeValue.isSome()
        if (!frontendMode && arg.info.BelongsGroup(Group.FRONTEND)) {
            Errorln(tr("invalid option: '" + argName + "'.", "选项无效：'" + argName + "'。"))
            return None
        }
        if (arg.hasJoinedValue || arg.info.GetKind() == Kind.CONTINOUS || joinedWithoutSpace) {
            if ((arg.hasJoinedValue || arg.info.GetKind() == Kind.CONTINOUS) && value.isEmpty() &&
                arg.info.GetID() != ID.LTO_KEEP_PKG_VISIBILITY) {
                Warningln(tr("option '" + arg.name + "' requires some values, format: option=value or option=\"v1, v2...\"",
                    "选项 '" + arg.name + "' 需要值，格式：option=value 或 option=\"v1, v2...\""))
            }
            if (!checkValue(value, arg.info)) {
                Errorln(tr("invalid value: '" + value + "'", "值无效：'" + value + "'"))
                return None
            }
            arg.value = value
        }
        let partial = !arg.hasJoinedValue && arg.info.GetKind() == Kind.SEPARATED && !joinedWithoutSpace
        arg.argType = if (partial) { ArgType.PartiallyParsed } else { ArgType.FullyParsed }
        return Some(arg)
    }

    public func ParseArgs(argsStrs: Array<String>, argList: ArgList): Bool {
        var rawIndex: Int64 = 1
        while (rawIndex < argsStrs.size) {
            let raw = argsStrs[rawIndex]
            if (raw == "--") { break }
            if (raw == "--lang") {
                if (rawIndex + 1 < argsStrs.size) { applyLocaleOption(argsStrs[rawIndex + 1]) }
                rawIndex += 2
                continue
            }
            if (raw.startsWith("--lang=")) { applyLocaleOption(raw[7..]) }
            rawIndex++
        }
        if (argsStrs.size <= 1) { return true }
        var idx: Int64 = 1
        while (idx < argsStrs.size) {
            let argStr = argsStrs[idx]
            if (argStr.trimAscii().isEmpty()) {
                idx++
                continue
            }
            if (argStr == "--") {
                argList.endOfOptions = argList.entries.size
                idx++
                while (idx < argsStrs.size) {
                    argList.AddParsedInput(argsStrs[idx])
                    idx++
                }
                break
            }
            if (argStr[0] != b'-') {
                argList.AddParsedInput(argStr)
                idx++
                continue
            }
            if (argStr.size <= 1) {
                Errorln(tr("invalid option: '-'.", "选项无效：'-'。"))
                return false
            }
            let maybeArg = ParseOptionArg(argStr)
            if (let None <- maybeArg) { return false }
            let arg = maybeArg.getOrThrow()
            if (arg.argType == ArgType.PartiallyParsed) {
                idx++
                if (idx >= argsStrs.size) {
                    Errorln(tr("this Option needs a value: '" + arg.name + "'", "选项需要一个值：'" + arg.name + "'"))
                    return false
                }
                if (!checkValue(argsStrs[idx], arg.info)) {
                    Errorln(tr("invalid value: '" + argsStrs[idx] + "'", "值无效：'" + argsStrs[idx] + "'"))
                    return false
                }
                arg.value = argsStrs[idx]
                arg.str = arg.name + " " + arg.value
            }
            argList.AddParsedOption(arg)
            idx++
        }
        return true
    }

    private func PrintInfo(info: OptionInfo, backend: Backend, showExperimental: Bool): Unit {
        var name = info.name
        if (!info.alias.isEmpty()) { name = info.alias + ", " + name }
        if (info.kind == Kind.SEPARATED) { name += " <value>" }
        else if (info.kind == Kind.CONTINOUS) { name += "<value>" }
        var desc = if (isZh()) { OptionHelpZh(name, info.help) } else { info.help }
        if (!info.BelongsGroup(Group.STABLE)) { desc += " (Experimental)" }
        if (name.size < OPTION_WIDTH) {
            printCommandDesc(name, desc)
        } else {
            printCommandDesc(name, "")
            printCommandDesc("", desc)
        }
        for (optionValue in info.values) {
            if (CANGJIE_VISIBLE_OPTIONS_ONLY && !containsGroupValue(optionValue.groups, Group.VISIBLE)) { continue }
            if (!containsBackendValue(optionValue.backends, backend)) { continue }
            if (!containsGroupValue(optionValue.groups, Group.STABLE) && !showExperimental) { continue }
            let valueName = "  <value>=" + optionValue.value
            var valueHelp = "  " + if (isZh()) { OptionHelpZh(name, optionValue.help) } else { optionValue.help }
            if (!containsGroupValue(optionValue.groups, Group.STABLE)) { valueHelp += " (Experimental)" }
            printCommandDesc(valueName, valueHelp)
        }
    }

    public func Usage(backend: Backend, groups: Array<Group>, showExperimental!: Bool = false): Unit {
        let infos = optionInfos
        if (infos.isEmpty()) { return }
        let usageTitle = if (isZh()) { OptionSectionTitleZh("Usage:") } else { "Usage:" }
        let optionsTitle = if (isZh()) { OptionSectionTitleZh("Options:") } else { "Options:" }
        Println(usageTitle)
        printIndentOnly(usageTitle.size, numSpaces: 1)
        if (containsGroup(groups, Group.FRONTEND)) { Println("cjc-frontend [option] file...") }
        else { Println("cjc [option] file...") }
        Println()
        Println(optionsTitle)
        for (info in infos) {
            var doPrint = true
            if (CANGJIE_VISIBLE_OPTIONS_ONLY) { doPrint = info.BelongsGroup(Group.VISIBLE) }
            if (doPrint && info.BelongsToAnyOfGroup(groups) && info.BelongsToBackend(backend)) {
                PrintInfo(info, backend, showExperimental)
            }
        }
    }
}

private func containsGroup(values: Array<Group>, target: Group): Bool {
    for (value in values) { if (value == target) { return true } }
    return false
}

public func CreateOptionTable(frontendMode!: Bool = false): OptionTable {
    return OptionTable(CreateOptionDefinitions(), frontendMode)
}
