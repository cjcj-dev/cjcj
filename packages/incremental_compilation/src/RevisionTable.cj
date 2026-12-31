package cjcj::incremental_compilation

import std.collection.*

private func FormatQueryCycle(path: ArrayList<String>): String {
    let message = StringBuilder()
    message.append("incremental query cycle: ")
    for (i in 0..path.size) {
        if (i != 0) { message.append(" -> ") }
        message.append(path[i])
    }
    return message.toString()
}

// A dependency cycle is a programming error in a query graph. Keeping the
// complete path makes the failure actionable and also makes cycle handling
// deterministic for callers and tests.
public class QueryCycleException <: Exception {
    public let path: ArrayList<String>

    public init(path: ArrayList<String>) {
        super(FormatQueryCycle(path))
        this.path = path
    }
}

private class RevisionInput {
    var value: UInt64
    var changedAt: UInt64
    var readAt: UInt64 = 0u64

    init(value: UInt64, changedAt: UInt64) {
        this.value = value
        this.changedAt = changedAt
    }
}

private class RevisionMemo {
    var value: UInt64
    var changedAt: UInt64
    var verifiedAt: UInt64 = 0u64
    var reads: ArrayList<String> = ArrayList<String>()
    var compute: (RevisionQueryReader) -> UInt64
    var computeCount: Int64 = 0

    init(value: UInt64, changedAt: UInt64, compute: (RevisionQueryReader) -> UInt64) {
        this.value = value
        this.changedAt = changedAt
        this.compute = compute
    }
}

// Reads made by one query. A read is recorded once, in execution order. This
// mirrors Rattle's read log while avoiding a pointer graph between declarations.
public class RevisionQueryReader {
    private let engine: RevisionQueryEngine
    private let reads: ArrayList<String> = ArrayList<String>()

    init(engine: RevisionQueryEngine) {
        this.engine = engine
    }

    public func Get(key: String): UInt64 {
        if (!reads.contains(key)) { reads.add(key) }
        return engine.Evaluate(key)
    }

    func ReadLog(): ArrayList<String> {
        return reads
    }
}

// A small revision table for incremental compiler queries.
//
// Inputs are immutable for a revision. Queries record the slots they read and
// are lazily revalidated in the next revision. If a re-run produces the same
// value, changedAt is retained, so dependants are cut off without running.
public class RevisionQueryEngine {
    private var revision: UInt64 = 1u64
    private let inputs: HashMap<String, RevisionInput> = HashMap<String, RevisionInput>()
    private let queries: HashMap<String, RevisionMemo> = HashMap<String, RevisionMemo>()
    private let active: ArrayList<String> = ArrayList<String>()

    public init() {}

    public func BeginRevision(): UInt64 {
        revision++
        return revision
    }

    public func CurrentRevision(): UInt64 {
        return revision
    }

    public func SetInput(key: String, value: UInt64): Unit {
        if (queries.contains(key)) {
            throw IllegalStateException("query and input share key '${key}'")
        }
        if (let Some(old) <- inputs.get(key)) {
            if (old.value != value) {
                if (old.readAt == revision) {
                    throw IllegalStateException("incremental input '${key}' already read in this revision")
                }
                old.value = value
                old.changedAt = revision
            }
        } else {
            inputs[key] = RevisionInput(value, revision)
        }
    }

    // Register a query without evaluating it. This lets mutually recursive
    // definitions be installed before a root is requested, so cycles are
    // reported by the evaluator instead of looking like missing keys.
    public func Define(key: String, compute: (RevisionQueryReader) -> UInt64): Unit {
        if (inputs.contains(key)) {
            throw IllegalStateException("query and input share key '${key}'")
        }
        if (let Some(memo) <- queries.get(key)) {
            memo.compute = compute
        } else {
            queries[key] = RevisionMemo(0u64, revision, compute)
        }
    }

    public func Query(key: String, compute: (RevisionQueryReader) -> UInt64): UInt64 {
        Define(key, compute)
        return Evaluate(key)
    }

    public func ComputeCount(key: String): Int64 {
        if (let Some(memo) <- queries.get(key)) { return memo.computeCount }
        return 0
    }

    public func Dependencies(key: String): ArrayList<String> {
        if (let Some(memo) <- queries.get(key)) { return ArrayList<String>(memo.reads) }
        return ArrayList<String>()
    }

    // Checks a memo without executing its query. Callers that can schedule
    // stale work in parallel use this as the early-cutoff probe, then publish
    // the completed value with Publish.
    public func CanReuse(key: String): Bool {
        let memo = queries.get(key) ?? return false
        if (memo.verifiedAt == revision) { return true }
        if (memo.verifiedAt == 0u64) { return false }
        for (dependency in memo.reads) {
            let _ = Evaluate(dependency)
            if (ChangedAt(dependency) > memo.verifiedAt) { return false }
        }
        memo.verifiedAt = revision
        return true
    }

    // Commits a result produced outside the evaluator, preserving changedAt
    // when the value is unchanged so downstream queries still cut off.
    public func Publish(key: String, value: UInt64, reads: ArrayList<String>): Unit {
        let memo = queries.get(key) ?? throw IllegalStateException("unknown incremental query '${key}'")
        if (memo.verifiedAt == 0u64 || memo.value != value) {
            memo.value = value
            memo.changedAt = revision
        }
        // Published computations bypass Evaluate, so freeze their input reads here too.
        for (dependency in reads) {
            if (let Some(input) <- inputs.get(dependency)) { input.readAt = revision }
        }
        memo.reads = ArrayList<String>(reads)
        memo.verifiedAt = revision
    }

    func Evaluate(key: String): UInt64 {
        if (let Some(input) <- inputs.get(key)) {
            input.readAt = revision
            return input.value
        }
        if (active.contains(key)) {
            let path = ArrayList<String>()
            var inCycle = false
            for (item in active) {
                if (item == key) { inCycle = true }
                if (inCycle) { path.add(item) }
            }
            path.add(key)
            throw QueryCycleException(path)
        }
        let memo = queries.get(key) ?? throw IllegalStateException("unknown incremental query '${key}'")
        if (memo.verifiedAt == revision) {
            return memo.value
        }

        // Published read logs can contain cycles too. Keep the query active for
        // both validation and computation, including early returns and exceptions.
        active.add(key)
        try {
            if (CanReuse(key)) { return memo.value }
            let reader = RevisionQueryReader(this)
            let value = memo.compute(reader)
            memo.computeCount++
            if (memo.verifiedAt == 0u64 || memo.value != value) {
                memo.value = value
                memo.changedAt = revision
            }
            memo.reads = reader.ReadLog()
            memo.verifiedAt = revision
            return memo.value
        } finally {
            active.remove(at: active.size - 1)
        }
    }

    private func ChangedAt(key: String): UInt64 {
        if (let Some(input) <- inputs.get(key)) { return input.changedAt }
        if (let Some(memo) <- queries.get(key)) { return memo.changedAt }
        throw IllegalStateException("unknown incremental dependency '${key}'")
    }
}
