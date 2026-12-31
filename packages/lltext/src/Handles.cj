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
        return synchronized(lock) {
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
            obj.handle
        }
    }

    public static func Get(handle: UIntNative): Option<LLObj> {
        if (handle == 0 || handle >= UIntNative(MAX_CHUNKS * CHUNK_SIZE)) {
            return None
        }
        let id = Int64(handle)
        if (id <= 0 || id / CHUNK_SIZE >= MAX_CHUNKS) {
            return None
        }
        return synchronized(lock) {
            match (chunks[id / CHUNK_SIZE]) {
                case Some(chunk) => chunk.slots[id % CHUNK_SIZE]
                case None => None
            }
        }
    }

    static func ContextCreated(): Unit {
        synchronized(lock) {
            liveContexts++
        }
    }

    // Once no context is alive, release slots and recycle from chunk 0 so
    // long-lived browser sessions cannot exhaust MAX_CHUNKS.
    static func ContextDisposed(): Unit {
        synchronized(lock) {
            if (liveContexts <= 0) {
                return
            }
            liveContexts--
            if (liveContexts == 0) {
                let last = (next - 1) / CHUNK_SIZE
                for (i in firstLiveChunk..=last) {
                    chunks[i] = None
                }
                firstLiveChunk = 0
                next = 1
            }
        }
    }
}

// The enum, type and integer attribute names of LLVM 23.
private let ENUM_ATTRS: HashSet<String> = HashSet<String>((
        "allocalign allocptr alwaysinline builtin cold convergent coro_only_destroy_when_complete " +
        "coro_elide_safe dead_on_unwind disable_sanitizer_instrumentation flatten fn_ret_thunk_extern " +
        "hot hybrid_patchable immarg inreg inlinehint jumptable minsize mustprogress naked nest noalias " +
        "nobuiltin nocallback nocf_check nocreateundeforpoison nodivergencesource noduplicate noext " +
        "nofree noipa noimplicitfloat noinline nomerge nooutline noprofile norecurse noredzone noreturn " +
        "nosanitize_bounds nosanitize_coverage nosync noundef nounwind nonlazybind nonnull " +
        "null_pointer_is_valid optforfuzzing optdebug optsize optnone presplitcoroutine readnone " +
        "readonly returned returns_twice signext safestack sanitize_address sanitize_alloc_token " +
        "sanitize_hwaddress sanitize_memtag sanitize_memory sanitize_numerical_stability " +
        "sanitize_realtime sanitize_realtime_blocking sanitize_thread sanitize_type shadowcallstack " +
        "skipprofile speculatable speculative_load_hardening ssp sspreq sspstrong strictfp swiftasync " +
        "swifterror swiftself willreturn writable writeonly zeroext byref byval elementtype inalloca " +
        "preallocated sret align allockind allocsize captures dead_on_return denormal_fpenv " +
        "dereferenceable dereferenceable_or_null memory nofpclass alignstack uwtable vscale_range range " +
        "initializes").split(" "))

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

    // As LLVMGetEnumAttributeKindForName: 0 means "not an enum attribute", and callers then
    // create a string attribute, which has to be printed in quotes.
    public static func AttrId(name: String): UInt32 {
        return if (ENUM_ATTRS.contains(name)) { Id(name) } else { 0 }
    }

    public static func TryName(id: UInt32): Option<String> {
        synchronized(lock) {
            if (id == 0 || Int64(id) > names.size) {
                return None
            }
            return Some(names[Int64(id) - 1])
        }
    }

    public static func Name(id: UInt32): String {
        synchronized(lock) {
            if (id == 0 || Int64(id) > names.size) {
                throw IllegalArgumentException("lltext: invalid name id ${id} (table size ${names.size})")
            }
            return names[Int64(id) - 1]
        }
    }
}
