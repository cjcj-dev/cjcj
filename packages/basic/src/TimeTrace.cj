package cjcj::basic

import std.collection.*
import std.env.atExit
@When[os != "JS"]
import std.fs.File
import std.sync.*
import std.time.*

@When[os != "JS"]
private func timeTraceWriteBytes(path: String, bytes: Array<UInt8>): Unit {
    File.writeTo(path, bytes)
}

@When[os == "JS"]
private func timeTraceWriteBytes(path: String, bytes: Array<UInt8>): Unit {
    VfsFile.writeTo(path, bytes)
}

/**
 * One complete ("ph":"X") span of the Chrome Trace Event Format.
 * Times are microseconds relative to the start of the compilation.
 */
public struct TimeTraceEvent {
    public let name: String
    public let category: String
    public let startUs: Int64
    public let durationUs: Int64
    public let tid: Int64
    public let detail: String

    public init(name: String, category: String, startUs: Int64, durationUs: Int64, tid: Int64, detail: String) {
        this.name = name
        this.category = category
        this.startUs = startUs
        this.durationUs = durationUs
        this.tid = tid
        this.detail = detail
    }
}

/**
 * Lightweight `--time-trace` recorder. When disabled every entry point is a single
 * atomic load, so the compiler pays nothing unless the flag is passed.
 */
public class TimeTrace {
    public static let DEFAULT_PATH: String = "cjc-time-trace.json"
    public static let MIN_DURATION_US: Int64 = 10

    private static let enabled = AtomicBool(false)
    private static let mutex = Mutex()
    private static let origin = MonoTime.now()
    private static let events = ArrayList<TimeTraceEvent>()
    private static let open = HashMap<String, Int64>()
    private static var outputPath: String = ""
    private static var packageName: String = ""
    private static var exitHookInstalled: Bool = false

    public static func IsEnabled(): Bool {
        return enabled.load()
    }

    /** Turn recording on and flush to `path` when the process exits. */
    public static func Enable(path: String): Unit {
        synchronized(mutex) {
            outputPath = if (path.isEmpty()) { DEFAULT_PATH } else { path }
            if (!exitHookInstalled) {
                exitHookInstalled = true
                atExit({ => TimeTrace.Flush() })
            }
        }
        enabled.store(true)
    }

    /** Stop recording and drop all collected state (used by tests). */
    public static func Reset(): Unit {
        enabled.store(false)
        synchronized(mutex) {
            events.clear()
            open.clear()
            outputPath = ""
            packageName = ""
        }
    }

    public static func SetPackageName(name: String): Unit {
        if (!enabled.load()) { return }
        synchronized(mutex) { packageName = name }
    }

    public static func NowUs(): Int64 {
        return (MonoTime.now() - origin).toMicroseconds()
    }

    public static func Begin(category: String, name: String): Unit {
        if (!enabled.load()) { return }
        let key = spanKey(Thread.currentThread.id, category, name)
        let now = NowUs()
        synchronized(mutex) { open[key] = now }
    }

    public static func End(category: String, name: String): Unit {
        if (!enabled.load()) { return }
        let tid = Thread.currentThread.id
        let key = spanKey(tid, category, name)
        let now = NowUs()
        synchronized(mutex) {
            if (let Some(start) <- open.remove(key)) {
                addLocked(TimeTraceEvent(name, category, start, now - start, tid, packageName))
            }
        }
    }

    /** Time `body` as one span on the calling thread. */
    public static func Scope<T>(category: String, name: String, body: () -> T): T {
        if (!enabled.load()) { return body() }
        let start = NowUs()
        try {
            return body()
        } finally {
            let now = NowUs()
            synchronized(mutex) {
                addLocked(TimeTraceEvent(name, category, start, now - start, Thread.currentThread.id, packageName))
            }
        }
    }

    /** Record an already measured span; spans under the threshold are dropped. */
    public static func Record(event: TimeTraceEvent): Unit {
        if (!enabled.load()) { return }
        synchronized(mutex) { addLocked(event) }
    }

    public static func Events(): Array<TimeTraceEvent> {
        synchronized(mutex) { return events.toArray() }
    }

    public static func ToJson(): String {
        return EventsToJson(Events())
    }

    /** Write the trace if enabled. Returns false when disabled or the write failed. */
    public static func Flush(): Bool {
        if (!enabled.load()) { return false }
        let (path, json) = synchronized(mutex) { (outputPath, EventsToJson(events.toArray())) }
        try {
            timeTraceWriteBytes(path, json.toArray())
            return true
        } catch (e: Exception) {
            eprintln("warning: failed to write time trace '${path}': ${e.message}")
            return false
        }
    }

    /** Render events as Chrome Trace Event Format JSON (`chrome://tracing`, Perfetto). */
    public static func EventsToJson(list: Array<TimeTraceEvent>): String {
        let sb = StringBuilder("{\"traceEvents\":[")
        var first = true
        let tids = HashSet<Int64>()
        for (event in list) {
            if (event.durationUs < MIN_DURATION_US) { continue }
            if (!first) { sb.append(",") }
            first = false
            sb.append("{\"name\":\"${EscapeJson(event.name)}\",\"cat\":\"${EscapeJson(event.category)}\",")
            sb.append("\"ph\":\"X\",\"ts\":${event.startUs},\"dur\":${event.durationUs},\"pid\":1,\"tid\":${event.tid}")
            if (!event.detail.isEmpty()) {
                sb.append(",\"args\":{\"package\":\"${EscapeJson(event.detail)}\"}")
            }
            sb.append("}")
            tids.add(event.tid)
        }
        for (tid in tids) {
            if (!first) { sb.append(",") }
            first = false
            sb.append("{\"name\":\"thread_name\",\"ph\":\"M\",\"pid\":1,\"tid\":${tid},\"args\":{\"name\":\"cjc thread ${tid}\"}}")
        }
        sb.append("],\"displayTimeUnit\":\"ms\"}")
        return sb.toString()
    }

    public static func EscapeJson(text: String): String {
        let sb = StringBuilder()
        for (r in text.runes()) {
            match (r) {
                case '"' => sb.append("\\\"")
                case '\\' => sb.append("\\\\")
                case '\n' => sb.append("\\n")
                case '\r' => sb.append("\\r")
                case '\t' => sb.append("\\t")
                case _ =>
                    let code = UInt32(r)
                    if (code < 0x20) {
                        let hex = "0123456789abcdef"
                        sb.append("\\u00")
                        sb.append(Rune(hex[Int64(code >> 4)]))
                        sb.append(Rune(hex[Int64(code & 0xF)]))
                    } else {
                        sb.append(r)
                    }
            }
        }
        return sb.toString()
    }

    /** Map profile recorder (title, subtitle) pairs onto the coarse trace phases. */
    public static func CanonicalPhase(title: String, subtitle: String): String {
        let t = title.toAsciiLower()
        let s = subtitle.toAsciiLower()
        if (s.contains("ast to chir") || t.contains("ast to chir") || t == "translatenominaldecls") { return "ast2chir" }
        if (t == "chir" || s == "chir opt" || t == "consteval") { return "chir-opt" }
        if (t.contains("codegen") || s == "codegen" || t == "emitir") { return "codegen" }
        if (t.contains("lex") || t.contains("pars") || s.contains("lex") || s.contains("pars")) { return "lex/parse" }
        if (s == "semantic" || t.contains("typecheck") || t.contains("sema") || t.contains("desugar") ||
            t.contains("instantiat") || t.contains("legality") || t.contains("precheck") || t.contains("vtable")) {
            return "sema"
        }
        if (t.contains("llvm") || t.contains("opt")) { return "llvm-opt" }
        if (t.contains("link")) { return "link" }
        return if (t.isEmpty()) { "other" } else { t }
    }

    private static func spanKey(tid: Int64, category: String, name: String): String {
        return "${tid}\u{0}${category}\u{0}${name}"
    }

    private static func addLocked(event: TimeTraceEvent): Unit {
        if (event.durationUs >= MIN_DURATION_US) { events.add(event) }
    }
}
