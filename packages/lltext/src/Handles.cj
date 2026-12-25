package cjcj::lltext

import std.collection.*
import std.sync.*

/*
 * Every IR object that crosses the LLVM-C shaped facade is addressed by an
 * integer handle. Zero is the null handle. Slots live in fixed-size chunks so
 * growing the table never moves an entry another worker is reading.
 */
public open class LLObj {
    public var handle: UIntNative = 0
}

const CHUNK_SIZE: Int64 = 4096
const MAX_CHUNKS: Int64 = 262144

class HandleChunk {
    let slots: Array<Option<LLObj>> = Array<Option<LLObj>>(CHUNK_SIZE, repeat: None)
}

public class LLHandles {
    private static let chunks: Array<Option<HandleChunk>> = Array<Option<HandleChunk>>(MAX_CHUNKS, repeat: None)
    private static let lock: Mutex = Mutex()
    private static var next: Int64 = 1
    private static var firstLiveChunk: Int64 = 0
    private static var liveContexts: Int64 = 0

    public static func Of(obj: LLObj): UIntNative {
        if (obj.handle != 0) {
            return obj.handle
        }
        synchronized(lock) {
            if (obj.handle == 0) {
                let id = next
                let chunkIndex = id / CHUNK_SIZE
                if (chunkIndex >= MAX_CHUNKS) {
                    throw IllegalStateException("lltext: handle table exhausted")
                }
                let chunk = match (chunks[chunkIndex]) {
                    case Some(existing) => existing
                    case None =>
                        let created = HandleChunk()
                        chunks[chunkIndex] = Some(created)
                        created
                }
                chunk.slots[id % CHUNK_SIZE] = Some(obj)
                next = id + 1
                obj.handle = UIntNative(id)
            }
        }
        return obj.handle
    }

    public static func Get(handle: UIntNative): Option<LLObj> {
        if (handle == 0) {
            return None
        }
        let id = Int64(handle)
        if (id / CHUNK_SIZE >= MAX_CHUNKS) {
            return None
        }
        return match (chunks[id / CHUNK_SIZE]) {
            case Some(chunk) => chunk.slots[id % CHUNK_SIZE]
            case None => None
        }
    }

    static func ContextCreated(): Unit {
        synchronized(lock) {
            liveContexts++
        }
    }

    // Ids are never reused. Once no context is alive the slots are released and
    // a stale handle resolves to None instead of an unrelated object.
    static func ContextDisposed(): Unit {
        synchronized(lock) {
            liveContexts--
            if (liveContexts == 0) {
                let last = (next - 1) / CHUNK_SIZE
                for (i in firstLiveChunk..=last) {
                    chunks[i] = None
                }
                firstLiveChunk = last + 1
                next = firstLiveChunk * CHUNK_SIZE
            }
        }
    }
}

public class LLNames {
    private static let lock: Mutex = Mutex()
    private static let ids: HashMap<String, UInt32> = HashMap<String, UInt32>()
    private static let names: ArrayList<String> = ArrayList<String>()

    // LLVM reserves kind 0 for "unknown", and MD kind 0 is dbg.
    public static func Id(name: String): UInt32 {
        synchronized(lock) {
            if (let Some(id) <- ids.get(name)) {
                return id
            }
            names.add(name)
            let id = UInt32(names.size)
            ids[name] = id
            return id
        }
    }

    public static func Name(id: UInt32): String {
        synchronized(lock) {
            return names[Int64(id) - 1]
        }
    }
}
