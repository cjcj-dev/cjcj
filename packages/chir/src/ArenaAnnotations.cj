package cjcj::chir

import std.collection.*
import std.sync.AtomicOptionReference

// AnnoFactoryInfo is arena-only and has no CHIRFB union arm.
let ARENA_ANNOTATION_FACTORY_INFO: UInt8 = 15

public enum SkipKind {
    | NO_SKIP | SKIP_DCE_WARNING | SKIP_FORIN_EXIT | SKIP_VIC
}

public func SkipKindIndex(kind: SkipKind): Int64 {
    return match (kind) {
        case SkipKind.NO_SKIP => 0
        case SkipKind.SKIP_DCE_WARNING => 1
        case SkipKind.SKIP_FORIN_EXIT => 2
        case SkipKind.SKIP_VIC => 3
    }
}

extend SkipKind <: Equatable<SkipKind> {
    public operator func ==(right: SkipKind): Bool {
        return SkipKindIndex(this) == SkipKindIndex(right)
    }

    public operator func !=(right: SkipKind): Bool {
        return !(this == right)
    }
}

public class CustomAnnoInstance {
    private let annoClassName: String
    private let argValues: ArrayList<String> = ArrayList<String>()
    private let loc: DebugLocation

    public init(className: String, argValues: ArrayList<String>, loc: DebugLocation) {
        annoClassName = className
        for (argValue in argValues) {
            this.argValues.add(argValue)
        }
        this.loc = loc
    }

    public func ToString(indent: Int64): String {
        var out = IndentToString(indent) + "@" + annoClassName
        let argStr = JoinStrings(argValues, ", ")
        if (!argStr.isEmpty()) {
            out += "[" + argStr + "]"
        }
        out += CommentToString(loc.ToString())
        return out
    }

    public func GetAnnoClassName(): String {
        return annoClassName
    }

    public func GetArgValues(): ArrayList<String> {
        let out = ArrayList<String>()
        for (argValue in argValues) {
            out.add(argValue)
        }
        return out
    }

    public func GetDebugLocation(): DebugLocation {
        return loc
    }
}

public class AnnoInfo {
    var mangledName: String = "none"
    // Readers take one snapshot. Concurrent additions publish a new list so
    // neither a reader nor another writer observes an in-progress append.
    private let instances = AtomicOptionReference<ArrayList<CustomAnnoInstance>>(None)

    @When[test]
    prop annoInstances: ArrayList<CustomAnnoInstance> {
        get() {
            if (let Some(items) <- instances.load()) { return items }
            let items = ArrayList<CustomAnnoInstance>()
            if (instances.compareAndSwap(None, Some(items))) { return items }
            return instances.load().getOrThrow()
        }
    }

    public init() {}

    public init(funcName: String, instances: ArrayList<CustomAnnoInstance>) {
        mangledName = funcName
        if (!instances.isEmpty()) { this.instances.store(Some(instances.clone())) }
    }

    public func Add(annotation: String): Unit {
        let item = CustomAnnoInstance(annotation, ArrayList<String>(0), DebugLocation())
        while (true) {
            let previous = instances.load()
            let next = if (let Some(items) <- previous) { items.clone() } else { ArrayList<CustomAnnoInstance>() }
            next.add(item)
            if (instances.compareAndSwap(previous, Some(next))) { return }
        }
    }

    public func IsAvailable(): Bool { mangledName != "none" }

    // Instances without a factory still matter: annotation targets are checked from them.
    public func IsEmpty(): Bool { !IsAvailable() && instances.load().isNone() }

    public func GetAnnotations(): ArrayList<String> {
        let items = instances.load() ?? return ArrayList<String>(0)
        let out = ArrayList<String>(items.size)
        for (instance in items) { out.add(instance.GetAnnoClassName()) }
        return out
    }

    public func ToString(indent!: Int64 = 0): String {
        if (!IsAvailable()) { return "" }
        let lines = ArrayList<String>()
        lines.add("${IndentToString(indent)}@AnnoFactoryFunc: ${mangledName}")
        if (let Some(items) <- instances.load()) {
            for (instance in items) { lines.add(instance.ToString(indent)) }
        }
        return JoinStrings(lines, "\n")
    }

    public func GetAnnoFactoryFuncMangledName(): String { mangledName }

    public func GetCustomAnnoInstances(): ArrayList<CustomAnnoInstance> {
        if (let Some(items) <- instances.load()) { return items.clone() }
        return ArrayList<CustomAnnoInstance>(0)
    }
}
