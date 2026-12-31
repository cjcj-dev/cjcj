package cjcj::basic

import std.collection.ArrayList
import std.sort.sort
import std.sync.{AtomicBool, Mutex}

public struct OptRemark {
    public let pass: String
    public let outcome: String
    public let function: String
    public let reason: String
    public let detail: String

    public init(pass: String, applied: Bool, function: String, reason: String, detail: String) {
        this.pass = pass
        outcome = if (applied) { "applied" } else { "missed" }
        this.function = function
        this.reason = reason
        this.detail = detail
    }
}

// Workers only append. Sort all fields at flush so scheduling cannot affect the output.
public class OptRemarks {
    private static let enabled = AtomicBool(false)
    private static let mutex = Mutex()
    private static let entries = ArrayList<OptRemark>()
    private static var outputPath = ""
    private static var json = false

    public static func IsEnabled(): Bool { enabled.load() }

    public static func Enable(path: String, format!: String = ""): Unit {
        synchronized(mutex) {
            entries.clear()
            outputPath = path
            json = format == "json" || (format.isEmpty() && !path.isEmpty())
            enabled.store(true)
        }
    }

    public static func Reset(): Unit {
        enabled.store(false)
        synchronized(mutex) {
            entries.clear()
            outputPath = ""
            json = false
        }
    }

    // Guard nontrivial arguments (name lookups, interpolation) with IsEnabled at the call site.
    public static func Record(pass: String, applied: Bool, function: String, reason: String, detail: String): Unit {
        if (!enabled.load()) { return }
        synchronized(mutex) { entries.add(OptRemark(pass, applied, function, reason, detail)) }
    }

    public static func Remarks(): Array<OptRemark> {
        let list = synchronized(mutex) { entries.toArray() }
        sort(list, by: { a: OptRemark, b: OptRemark =>
            if (a.pass != b.pass) { a.pass.compare(b.pass) }
            else if (a.function != b.function) { a.function.compare(b.function) }
            else if (a.outcome != b.outcome) { a.outcome.compare(b.outcome) }
            else if (a.reason != b.reason) { a.reason.compare(b.reason) }
            else { a.detail.compare(b.detail) }
        })
        return list
    }

    public static func ToJson(): String {
        let sb = StringBuilder("[")
        var first = true
        for (r in Remarks()) {
            if (!first) { sb.append(",") }
            first = false
            sb.append("{\"pass\":\"${TimeTrace.EscapeJson(r.pass)}\",\"outcome\":\"${r.outcome}\",")
            sb.append("\"function\":\"${TimeTrace.EscapeJson(r.function)}\",\"reason\":\"${TimeTrace.EscapeJson(r.reason)}\",")
            sb.append("\"detail\":\"${TimeTrace.EscapeJson(r.detail)}\"}")
        }
        sb.append("]")
        return sb.toString()
    }

    public static func ToText(): String {
        let sb = StringBuilder()
        for (r in Remarks()) {
            sb.append("[${r.pass}] ${r.outcome} ${r.function}: ${r.reason} (${r.detail})\n")
        }
        return sb.toString()
    }

    public static func Flush(): Bool {
        if (!enabled.load()) { return false }
        let (path, asJson) = synchronized(mutex) { (outputPath, json) }
        try {
            let output = if (asJson) { ToJson() + "\n" } else { ToText() }
            if (path.isEmpty()) { eprint(output) }
            else { WriteTraceBytes(path, output.toArray()) }
            return true
        } catch (e: Exception) {
            eprintln("warning: failed to write optimization remarks '${path}': ${e.message}")
            return false
        }
    }
}
