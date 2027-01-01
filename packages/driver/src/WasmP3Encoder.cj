package cjcj::driver

import std.collection.*

// Component index spaces. The first four match the binary core sort codes.
let P3_CORE_FUNC: Int64 = 0

let P3_CORE_TABLE: Int64 = 1
let P3_CORE_MEMORY: Int64 = 2
let P3_CORE_TYPE: Int64 = 4
let P3_CORE_MODULE: Int64 = 5
let P3_CORE_INSTANCE: Int64 = 6

// Component sorts 1 to 5 follow in order.
let P3_FUNC: Int64 = 7

let P3_VALUE: Int64 = 8
let P3_TYPE: Int64 = 9
let P3_COMPONENT: Int64 = 10
let P3_INSTANCE: Int64 = 11

class P3ComponentEncoder {
    private let out = WasmWriter().Bytes(COMPONENT_HEADER)
    private let counts = Array<Int64>(12, repeat: 0)
    private var core = CoreSurface()
    private var mainInstance = -1
    private var trampolineModule = -1
    private var trampolineInstance = -1
    private var socketsTrampolineModule = -1
    private var socketsTrampolineInstance = -1
    private var memory = -1
    private var realloc = -1
    private var taskReturn = -1
    private var clock = -1
    private var stream = -1
    private var future = -1
    private var socketsTypes = -1
    private var socketsLookup = -1
    private var tcpSocketType = -1
    private var udpSocketType = -1
    private var socketErrorType = -1
    private var ipAddressType = -1
    private var incomingTcpStream = -1
    private var socketDoneFuture = -1
    private let runInstances = HashSet<String>()
    private let importNames = HashSet<String>()
    private let exportNames = HashSet<String>()

    private func Added(space: Int64, count!: Int64 = 1): Int64 {
        let first = counts[space]
        counts[space] = first + count
        return first
    }

    private func LoadIndex(items: WasmReader, space: Int64): Int64 {
        let index = items.Unsigned()
        if (index >= counts[space]) { throw WasmP3Error("index out of bounds in component") }
        return index
    }

    // Copies the WASI 0.2 component while tracking the size of every index space.
    func LoadBase(base: Array<UInt8>): Unit {
        let reader = ReadWasmHeader(base, COMPONENT_HEADER, "WebAssembly component")
        while (!reader.AtEnd()) {
            let id = reader.Byte()
            var body = reader.Take(reader.Unsigned())
            let items = WasmReader(body)
            match (id) {
                case 0 => ()
                case 1 => body = LoadModule(body)
                case 2 => for (_ in 0..items.Unsigned()) { LoadCoreInstance(items) }
                case 3 => Added(P3_CORE_TYPE, count: items.Unsigned())
                case 4 => Added(P3_COMPONENT)
                case 5 => Added(P3_INSTANCE, count: items.Unsigned())
                case 6 => for (_ in 0..items.Unsigned()) { LoadAlias(items) }
                case 7 => Added(P3_TYPE, count: items.Unsigned())
                case 8 => for (_ in 0..items.Unsigned()) { LoadCanon(items) }
                case 10 => for (_ in 0..items.Unsigned()) {
                    importNames.add(LoadExternName(items))
                    LoadExternDesc(items, define: true)
                }
                case 11 => for (_ in 0..items.Unsigned()) { LoadExport(items) }
                case _ => throw WasmP3Error("unsupported component section " + id.toString())
            }
            // The other sections hold types, instances or nested binaries, whose items are not decoded here.
            let decoded = id == 2 || id == 6 || id == 8 || id == 10 || id == 11
            if (decoded && !items.AtEnd()) {
                throw WasmP3Error("trailing bytes in component section " + id.toString())
            }
            out.Byte(id).Unsigned(body.size).Bytes(body)
        }
        if (mainInstance < 0) { throw WasmP3Error("the component does not instantiate its core module") }
    }

    private static func MatchesAdapterTable(surface: CoreSurface, table: Array<(String, String, String)>,
        tableName: String): Bool {
        // A foreign module may share names with an adapter. Classify the
        // entire export set before reporting any kind or signature mismatch.
        let slots = HashMap<String, Int64>()
        for (i in 0..table.size) { slots[table[i][0]] = i }
        for ((name, _) in surface.exports where name != tableName) {
            if (!slots.contains(name)) { return false }
        }
        var matched = 0
        for ((name, (kind, _)) in surface.exports) {
            if (name == tableName) {
                if (kind != 1) {
                    throw WasmP3Error("adapter export '" + name + "' is not a table")
                }
                continue
            }
            let slot = slots[name]
            if (kind != 0) {
                throw WasmP3Error("adapter export '" + name + "' is not a function")
            }
            let signature = surface.ExportSignature(name) ??
                throw WasmP3Error("adapter export '" + name + "' has no function signature")
            if (signature != table[slot][1] + ">" + table[slot][2]) {
                throw WasmP3Error("adapter export '" + name + "' has an incompatible signature")
            }
            matched++
        }
        // wasm-tools component new trims placeholders to imported functions.
        return matched > 0
    }

    private func LoadModule(body: Array<UInt8>): Array<UInt8> {
        let index = Added(P3_CORE_MODULE)
        let surface = CoreSurface.Parse(body)
        // wasm-tools encodes the main module first, followed by its adapters and shims.
        if (index == 0) {
            core = surface
            return body
        }
        if (MatchesAdapterTable(surface, P3_ASYNC_FUNCS, P3_TABLE)) {
            trampolineModule = index
            return P3AsyncModule(placeholder: false)
        }
        if (MatchesAdapterTable(surface, P3_SOCKETS_FUNCS, P3_SOCKETS_TABLE)) {
            socketsTrampolineModule = index
            return P3SocketsModule(placeholder: false)
        }
        return body
    }

    private func LoadCoreInstance(items: WasmReader): Unit {
        let index = Added(P3_CORE_INSTANCE)
        let inlined = items.Byte() != 0
        if (!inlined) {
            let from = LoadIndex(items, P3_CORE_MODULE)
            if (from == 0) { mainInstance = index }
            if (from == trampolineModule) { trampolineInstance = index }
            if (from == socketsTrampolineModule) { socketsTrampolineInstance = index }
        }
        for (_ in 0..items.Unsigned()) {
            items.Name()
            items.Byte()
            items.Unsigned()
        }
    }

    private func LoadSort(items: WasmReader): Int64 {
        let sort = items.Byte()
        if (sort != 0) {
            if (sort > 5) { throw WasmP3Error("unsupported sort in component") }
            return P3_FUNC + sort - 1
        }
        return match (items.Byte()) {
            case 0 => P3_CORE_FUNC
            case 1 => P3_CORE_TABLE
            case 2 => P3_CORE_MEMORY
            case 3 => 3
            case 0x10 => P3_CORE_TYPE
            case 0x11 => P3_CORE_MODULE
            case 0x12 => P3_CORE_INSTANCE
            case _ => throw WasmP3Error("unsupported core sort in component")
        }
    }

    private func LoadAlias(items: WasmReader): Unit {
        Added(LoadSort(items))
        let outer = items.Byte() == 2
        items.Unsigned()
        if (outer) { items.Unsigned() } else { items.Name() }
    }

    private func LoadOptions(items: WasmReader): Unit {
        for (_ in 0..items.Unsigned()) {
            match (items.Byte()) {
                case 0 | 1 | 2 | 6 => ()
                case 3 | 4 | 5 | 7 => items.Unsigned()
                case _ => throw WasmP3Error("unsupported canonical option in component")
            }
        }
    }

    private func LoadCanon(items: WasmReader): Unit {
        let code = items.Byte()
        if (code == 0) {
            items.Take(1)
            LoadIndex(items, P3_CORE_FUNC)
            LoadOptions(items)
            LoadIndex(items, P3_TYPE)
            Added(P3_FUNC)
            return
        }
        match (code) {
            case 1 =>
                items.Take(1)
                items.Unsigned()
                LoadOptions(items)
            case 2 | 3 | 4 | 0x0e | 0x13 | 0x14 | 0x15 | 0x1a | 0x1b => items.Unsigned()
            case 5 | 0x0d | 0x1e | 0x1f | 0x22 | 0x23 | 0x24 | 0x25 => ()
            case 6 | 0x0c => items.Take(1)
            case 9 =>
                items.Take(1)
                items.Unsigned()
                LoadOptions(items)
            case 0x0a | 0x0b | 0x11 | 0x12 | 0x18 | 0x19 | 0x20 | 0x21 =>
                items.Unsigned()
                items.Unsigned()
            case 0x0f | 0x10 | 0x16 | 0x17 =>
                items.Unsigned()
                LoadOptions(items)
            case 0x1c | 0x1d => LoadOptions(items)
            case _ => throw WasmP3Error("unsupported canonical built-in " + code.toString() + " in component")
        }
        Added(P3_CORE_FUNC)
    }

    private func LoadExternName(items: WasmReader): String {
        if (items.Byte() > 1) { throw WasmP3Error("unsupported component name") }
        return items.Name()
    }

    private func LoadExternDesc(items: WasmReader, define!: Bool): Unit {
        let space = LoadSort(items)
        if (space == P3_VALUE) { throw WasmP3Error("unsupported value in component") }
        // A type bound is either an equality with an index or a fresh resource.
        if (space != P3_TYPE || items.Byte() == 0) { items.Unsigned() }
        if (define) { Added(space) }
    }

    private func LoadExport(items: WasmReader): Unit {
        let name = LoadExternName(items)
        if (exportNames.contains(name)) { throw WasmP3Error("duplicate component export '" + name + "'") }
        exportNames.add(name)
        let space = LoadSort(items)
        LoadIndex(items, space)
        if (space == P3_INSTANCE && (name == "wasi:cli/run" || name.startsWith("wasi:cli/run@"))) {
            runInstances.add(name)
        }
        if (items.Byte() != 0) { LoadExternDesc(items, define: false) }
        Added(space)
    }

    private func One(section: Int64, item: WasmWriter): Unit {
        out.Section(section, WasmWriter().Unsigned(1).Bytes(item.ToArray()))
    }

    private func AliasCore(instance: Int64, name: String, space: Int64): Int64 {
        One(6, WasmWriter().Byte(0).Byte(space).Byte(1).Unsigned(instance).Name(name))
        return Added(space)
    }

    private func AliasCompExport(instance: Int64, name: String, compSort: Int64, space: Int64): Int64 {
        One(6, WasmWriter().Byte(compSort).Byte(0).Unsigned(instance).Name(name))
        return Added(space)
    }

    private func ImportInstance(name: String, typeIdx: Int64): Int64 {
        One(10, WasmWriter().ExternName(name).Byte(5).Unsigned(typeIdx))
        importNames.add(name)
        return Added(P3_INSTANCE)
    }

    private func MainMemory(): Int64 {
        if (memory < 0) {
            let (kind, _) = core.exports.get("memory") ?? throw WasmP3Error("core module does not export 'memory'")
            if (kind != 2) { throw WasmP3Error("core export 'memory' is not a memory") }
            memory = AliasCore(mainInstance, "memory", P3_CORE_MEMORY)
        }
        return memory
    }

    private func MainRealloc(): Int64 {
        if (realloc < 0) {
            let (kind, _) = core.exports.get("cabi_realloc") ??
                throw WasmP3Error("core module does not export 'cabi_realloc'")
            if (kind != 0) { throw WasmP3Error("core export 'cabi_realloc' is not a function") }
            realloc = AliasCore(mainInstance, "cabi_realloc", P3_CORE_FUNC)
        }
        return realloc
    }

    private func LowerFunc(funcIdx: Int64, isAsync!: Bool = false, mem!: ?Int64 = None,
        reallocFn!: ?Int64 = None): Int64 {
        let opts = ArrayList<Array<UInt8>>()
        if (isAsync) { opts.add([6]) }
        if (let Some(m) <- mem) { opts.add(WasmWriter().Byte(3).Unsigned(m).ToArray()) }
        if (let Some(r) <- reallocFn) { opts.add(WasmWriter().Byte(4).Unsigned(r).ToArray()) }
        let out = WasmWriter().Bytes([1, 0]).Unsigned(funcIdx).Unsigned(opts.size)
        for (opt in opts) { out.Bytes(opt) }
        return Canon(out)
    }

    private func Canon(item: WasmWriter): Int64 {
        One(8, item)
        return Added(P3_CORE_FUNC)
    }

    private func DefineType(item: WasmWriter): Int64 {
        One(7, item)
        return Added(P3_TYPE)
    }

    private func ClockFunction(name: String): Int64 {
        if (clock < 0) {
            // now: func() -> u64; wait-for: async func(how-long: u64)
            let instance = WasmWriter().Bytes([0x42, 4, 1, 0x40, 0, 0, 0x77]).Byte(4).ExternName("now").Bytes([1, 0])
                .Bytes([1, 0x43, 1]).Name("how-long").Bytes([0x77, 1, 0]).Byte(4).ExternName("wait-for").Bytes([1, 1])
            let instanceType = DefineType(instance)
            One(10, WasmWriter().ExternName(P3_CLOCK_INTERFACE).Byte(5).Unsigned(instanceType))
            clock = Added(P3_INSTANCE)
        }
        One(6, WasmWriter().Byte(1).Byte(0).Unsigned(clock).Name(name))
        return Added(P3_FUNC)
    }

    private func ResultType(): Int64 { return DefineType(WasmWriter().Bytes([0x6a, 0, 0])) }

    private func TaskReturn(): Int64 {
        if (taskReturn < 0) {
            taskReturn = Canon(WriteSleb33(WasmWriter().Bytes([9, 0]), ResultType()).Unsigned(0))
        }
        return taskReturn
    }

    // Stream and future copies are async and read or write core memory.
    private func Copy(code: Int64, element: Int64): Int64 {
        return Canon(WasmWriter().Byte(code).Unsigned(element).Bytes([2, 6, 3]).Unsigned(memory))
    }

    // Synchronous, so the runtime may release the buffer as soon as the call returns.
    private func Cancel(code: Int64, element: Int64): Int64 {
        return Canon(WasmWriter().Byte(code).Unsigned(element).Byte(0))
    }

    private func AsyncBuiltin(slot: Int64): Int64 {
        let name = P3_ASYNC_FUNCS[slot][0]
        if (name.startsWith("stream-") && stream < 0) { stream = DefineType(WasmWriter().Bytes([0x66, 1, 0x7d])) }
        if (name.startsWith("future-") && future < 0) { future = DefineType(WasmWriter().Bytes([0x65, 1, 0x79])) }
        return match (name) {
            case "waitable-set-new" => Canon(WasmWriter().Byte(0x1f))
            case "waitable-set-wait" => Canon(WasmWriter().Bytes([0x20, 0]).Unsigned(memory))
            case "waitable-set-poll" => Canon(WasmWriter().Bytes([0x21, 0]).Unsigned(memory))
            case "waitable-set-drop" => Canon(WasmWriter().Byte(0x22))
            case "waitable-join" => Canon(WasmWriter().Byte(0x23))
            case "subtask-drop" => Canon(WasmWriter().Byte(0x0d))
            case "subtask-cancel" => Canon(WasmWriter().Bytes([6, 0]))
            case "task-return-run" => TaskReturn()
            case "monotonic-now" => Canon(WasmWriter().Bytes([1, 0]).Unsigned(ClockFunction("now")).Unsigned(0))
            case "monotonic-wait-for" =>
                Canon(WasmWriter().Bytes([1, 0]).Unsigned(ClockFunction("wait-for")).Bytes([1, 6]))
            case "stream-u8-new" => Canon(WasmWriter().Byte(0x0e).Unsigned(stream))
            case "stream-u8-read" => Copy(0x0f, stream)
            case "stream-u8-write" => Copy(0x10, stream)
            case "stream-u8-drop-readable" => Canon(WasmWriter().Byte(0x13).Unsigned(stream))
            case "stream-u8-drop-writable" => Canon(WasmWriter().Byte(0x14).Unsigned(stream))
            case "stream-u8-cancel-read" => Cancel(0x11, stream)
            case "stream-u8-cancel-write" => Cancel(0x12, stream)
            case "future-u32-new" => Canon(WasmWriter().Byte(0x15).Unsigned(future))
            case "future-u32-read" => Copy(0x16, future)
            case "future-u32-write" => Copy(0x17, future)
            case "future-u32-drop-readable" => Canon(WasmWriter().Byte(0x1a).Unsigned(future))
            case "future-u32-drop-writable" => Canon(WasmWriter().Byte(0x1b).Unsigned(future))
            case "future-u32-cancel-read" => Cancel(0x18, future)
            case "future-u32-cancel-write" => Cancel(0x19, future)
            case _ => throw WasmP3Error("unknown import " + name)
        }
    }

    // Instantiates a generated module whose only import namespace is "".
    private func Instantiate(module: Array<UInt8>, arguments: ArrayList<(String, Int64, Int64)>): Int64 {
        out.Byte(1).Unsigned(module.size).Bytes(module)
        let moduleIndex = Added(P3_CORE_MODULE)
        let inlined = WasmWriter().Byte(1).Unsigned(arguments.size)
        for ((name, space, index) in arguments) { inlined.Name(name).Byte(space).Unsigned(index) }
        One(2, inlined)
        let instance = Added(P3_CORE_INSTANCE)
        One(2, WasmWriter().Byte(0).Unsigned(moduleIndex).Unsigned(1).Name("").Byte(0x12).Unsigned(instance))
        return Added(P3_CORE_INSTANCE)
    }

    func WireAsyncImports(): Unit {
        let slots = core.AsyncImports()
        if (slots.isEmpty()) { return }
        if (trampolineInstance < 0) { throw WasmP3Error("the component has no adapter for " + P3_ASYNC_MODULE) }
        MainMemory()
        let arguments = ArrayList<(String, Int64, Int64)>()
        arguments.add((P3_TABLE, P3_CORE_TABLE, AliasCore(trampolineInstance, P3_TABLE, P3_CORE_TABLE)))
        for (slot in slots) { arguments.add((P3_ASYNC_FUNCS[slot][0], P3_CORE_FUNC, AsyncBuiltin(slot))) }
        Instantiate(P3FixupModule(slots), arguments)
    }

    private func EnsureSocketsTypes(): Unit {
        if (socketsTypes >= 0) { return }
        let typesInstType = DefineType(BuildWasiSocketsTypesInstanceType())
        socketsTypes = ImportInstance(P3_SOCKETS_TYPES_INTERFACE, typesInstType)
        tcpSocketType = AliasCompExport(socketsTypes, "tcp-socket", 3, P3_TYPE)
        udpSocketType = AliasCompExport(socketsTypes, "udp-socket", 3, P3_TYPE)
        socketErrorType = AliasCompExport(socketsTypes, "error-code", 3, P3_TYPE)
        ipAddressType = AliasCompExport(socketsTypes, "ip-address", 3, P3_TYPE)
    }

    private func EnsureSocketsLookup(): Unit {
        if (socketsLookup >= 0) { return }
        EnsureSocketsTypes()
        let lookupInstType = DefineType(BuildWasiSocketsLookupInstanceType(ipAddressType))
        socketsLookup = ImportInstance(P3_SOCKETS_LOOKUP_INTERFACE, lookupInstType)
    }

    private func EnsureIncomingTcpStream(): Int64 {
        if (incomingTcpStream < 0) {
            EnsureSocketsTypes()
            let ownTcp = DefineType(P3Own(tcpSocketType))
            incomingTcpStream = DefineType(P3Stream(P3ValType.Idx(ownTcp)))
        }
        return incomingTcpStream
    }

    private func EnsureSocketDoneFuture(): Int64 {
        if (socketDoneFuture < 0) {
            EnsureSocketsTypes()
            let resErr = DefineType(P3Result(None, Some(P3ValType.Idx(socketErrorType))))
            socketDoneFuture = DefineType(P3Future(P3ValType.Idx(resErr)))
        }
        return socketDoneFuture
    }

    private func SocketLower(witName: String, isAsync!: Bool = false): Int64 {
        EnsureSocketsTypes()
        let fn = AliasCompExport(socketsTypes, witName, 1, P3_FUNC)
        return LowerFunc(fn, isAsync: isAsync, mem: Some(MainMemory()), reallocFn: Some(MainRealloc()))
    }

    private func SocketsBuiltin(slot: Int64): Int64 {
        let name = P3_SOCKETS_FUNCS[slot][0]
        return match (name) {
            case "tcp-create" => SocketLower("[static]tcp-socket.create")
            case "tcp-bind" => SocketLower("[method]tcp-socket.bind")
            case "tcp-connect" => SocketLower("[method]tcp-socket.connect", isAsync: true)
            case "tcp-listen" => SocketLower("[method]tcp-socket.listen")
            case "tcp-send" => SocketLower("[method]tcp-socket.send")
            case "tcp-receive" => SocketLower("[method]tcp-socket.receive")
            case "tcp-get-local-address" => SocketLower("[method]tcp-socket.get-local-address")
            case "tcp-get-remote-address" => SocketLower("[method]tcp-socket.get-remote-address")
            case "tcp-set-listen-backlog-size" => SocketLower("[method]tcp-socket.set-listen-backlog-size")
            case "tcp-get-keep-alive-enabled" => SocketLower("[method]tcp-socket.get-keep-alive-enabled")
            case "tcp-set-keep-alive-enabled" => SocketLower("[method]tcp-socket.set-keep-alive-enabled")
            case "tcp-get-keep-alive-idle-time" => SocketLower("[method]tcp-socket.get-keep-alive-idle-time")
            case "tcp-set-keep-alive-idle-time" => SocketLower("[method]tcp-socket.set-keep-alive-idle-time")
            case "tcp-get-keep-alive-interval" => SocketLower("[method]tcp-socket.get-keep-alive-interval")
            case "tcp-set-keep-alive-interval" => SocketLower("[method]tcp-socket.set-keep-alive-interval")
            case "tcp-get-keep-alive-count" => SocketLower("[method]tcp-socket.get-keep-alive-count")
            case "tcp-set-keep-alive-count" => SocketLower("[method]tcp-socket.set-keep-alive-count")
            case "tcp-get-hop-limit" => SocketLower("[method]tcp-socket.get-hop-limit")
            case "tcp-set-hop-limit" => SocketLower("[method]tcp-socket.set-hop-limit")
            case "tcp-get-receive-buffer-size" => SocketLower("[method]tcp-socket.get-receive-buffer-size")
            case "tcp-set-receive-buffer-size" => SocketLower("[method]tcp-socket.set-receive-buffer-size")
            case "tcp-get-send-buffer-size" => SocketLower("[method]tcp-socket.get-send-buffer-size")
            case "tcp-set-send-buffer-size" => SocketLower("[method]tcp-socket.set-send-buffer-size")
            case "tcp-drop" =>
                EnsureSocketsTypes()
                Canon(WasmWriter().Byte(3).Unsigned(tcpSocketType))
            case "udp-create" => SocketLower("[static]udp-socket.create")
            case "udp-bind" => SocketLower("[method]udp-socket.bind")
            case "udp-connect" => SocketLower("[method]udp-socket.connect")
            case "udp-disconnect" => SocketLower("[method]udp-socket.disconnect")
            case "udp-send" => SocketLower("[method]udp-socket.send", isAsync: true)
            case "udp-receive" => SocketLower("[method]udp-socket.receive", isAsync: true)
            case "udp-get-local-address" => SocketLower("[method]udp-socket.get-local-address")
            case "udp-get-remote-address" => SocketLower("[method]udp-socket.get-remote-address")
            case "udp-get-unicast-hop-limit" => SocketLower("[method]udp-socket.get-unicast-hop-limit")
            case "udp-set-unicast-hop-limit" => SocketLower("[method]udp-socket.set-unicast-hop-limit")
            case "udp-get-receive-buffer-size" => SocketLower("[method]udp-socket.get-receive-buffer-size")
            case "udp-set-receive-buffer-size" => SocketLower("[method]udp-socket.set-receive-buffer-size")
            case "udp-get-send-buffer-size" => SocketLower("[method]udp-socket.get-send-buffer-size")
            case "udp-set-send-buffer-size" => SocketLower("[method]udp-socket.set-send-buffer-size")
            case "udp-drop" =>
                EnsureSocketsTypes()
                Canon(WasmWriter().Byte(3).Unsigned(udpSocketType))
            case "resolve-addresses" =>
                EnsureSocketsLookup()
                let fn = AliasCompExport(socketsLookup, "resolve-addresses", 1, P3_FUNC)
                LowerFunc(fn, isAsync: true, mem: Some(MainMemory()), reallocFn: Some(MainRealloc()))
            case "stream-tcp-read" =>
                let st = EnsureIncomingTcpStream()
                Canon(WasmWriter().Byte(0x0f).Unsigned(st).Bytes([2, 6, 3]).Unsigned(MainMemory()))
            case "stream-tcp-cancel-read" => Cancel(0x11, EnsureIncomingTcpStream())
            case "stream-tcp-drop-readable" => Canon(WasmWriter().Byte(0x13).Unsigned(EnsureIncomingTcpStream()))
            case "future-result-read" =>
                let ft = EnsureSocketDoneFuture()
                Canon(WasmWriter().Byte(0x16).Unsigned(ft).Bytes([3, 6, 3]).Unsigned(MainMemory())
                    .Byte(4).Unsigned(MainRealloc()))
            case "future-result-cancel-read" => Cancel(0x18, EnsureSocketDoneFuture())
            case "future-result-drop-readable" => Canon(WasmWriter().Byte(0x1a).Unsigned(EnsureSocketDoneFuture()))
            case _ => throw WasmP3Error("unknown socket import " + name)
        }
    }

    func WireSocketsImports(): Unit {
        let slots = core.SocketsImports()
        if (slots.isEmpty()) { return }
        if (socketsTrampolineInstance < 0) {
            throw WasmP3Error("the component has no adapter for " + P3_SOCKETS_MODULE)
        }
        let arguments = ArrayList<(String, Int64, Int64)>()
        arguments.add((P3_SOCKETS_TABLE, P3_CORE_TABLE,
            AliasCore(socketsTrampolineInstance, P3_SOCKETS_TABLE, P3_CORE_TABLE)))
        for (slot in slots) { arguments.add((P3_SOCKETS_FUNCS[slot][0], P3_CORE_FUNC, SocketsBuiltin(slot))) }
        Instantiate(P3SocketsFixupModule(slots), arguments)
    }

    func WireHttpImports(): Unit {
        let (tableKind, _) = match (core.exports.get(P3_HTTP_TABLE)) {
            case Some(entry) => entry
            case None => return
        }
        if (importNames.contains(P3_HTTP_CLIENT_INTERFACE)) { return }
        if (tableKind != 1) { throw WasmP3Error("core export '" + P3_HTTP_TABLE + "' is not a table") }

        let mem = MainMemory()
        let reallocFn = MainRealloc()
        let table = AliasCore(mainInstance, P3_HTTP_TABLE, P3_CORE_TABLE)

        let typesInstType = DefineType(BuildWasiHttpTypesInstanceType())
        let typesInst = ImportInstance(P3_HTTP_TYPES_INTERFACE, typesInstType)

        let fieldsType = AliasCompExport(typesInst, "fields", 3, P3_TYPE)
        let reqType = AliasCompExport(typesInst, "request", 3, P3_TYPE)
        let roType = AliasCompExport(typesInst, "request-options", 3, P3_TYPE)
        let respType = AliasCompExport(typesInst, "response", 3, P3_TYPE)
        let errType = AliasCompExport(typesInst, "error-code", 3, P3_TYPE)

        let fnFieldsFromList = AliasCompExport(typesInst, "[static]fields.from-list", 1, P3_FUNC)
        let fnFieldsCopyAll = AliasCompExport(typesInst, "[method]fields.copy-all", 1, P3_FUNC)
        let fnReqNew = AliasCompExport(typesInst, "[static]request.new", 1, P3_FUNC)
        let fnReqSetMethod = AliasCompExport(typesInst, "[method]request.set-method", 1, P3_FUNC)
        let fnReqSetPath = AliasCompExport(typesInst, "[method]request.set-path-with-query", 1, P3_FUNC)
        let fnReqSetScheme = AliasCompExport(typesInst, "[method]request.set-scheme", 1, P3_FUNC)
        let fnReqSetAuth = AliasCompExport(typesInst, "[method]request.set-authority", 1, P3_FUNC)
        let fnRoNew = AliasCompExport(typesInst, "[constructor]request-options", 1, P3_FUNC)
        let fnRoConnect = AliasCompExport(typesInst, "[method]request-options.set-connect-timeout", 1, P3_FUNC)
        let fnRoFirst = AliasCompExport(typesInst, "[method]request-options.set-first-byte-timeout", 1, P3_FUNC)
        let fnRoBetween = AliasCompExport(typesInst, "[method]request-options.set-between-bytes-timeout", 1, P3_FUNC)
        let fnRespStatus = AliasCompExport(typesInst, "[method]response.get-status-code", 1, P3_FUNC)
        let fnRespHeaders = AliasCompExport(typesInst, "[method]response.get-headers", 1, P3_FUNC)
        let fnRespConsume = AliasCompExport(typesInst, "[static]response.consume-body", 1, P3_FUNC)

        let clientInstType = DefineType(BuildWasiHttpClientInstanceType(reqType, respType, errType))
        let clientInst = ImportInstance(P3_HTTP_CLIENT_INTERFACE, clientInstType)
        let fnClientSend = AliasCompExport(clientInst, "send", 1, P3_FUNC)

        let ownFieldsType = DefineType(P3Own(fieldsType))
        let optOwnFieldsType = DefineType(P3Option(P3ValType.Idx(ownFieldsType)))
        let trailersResType = DefineType(P3Result(Some(P3ValType.Idx(optOwnFieldsType)), Some(P3ValType.Idx(errType))))
        let trailersFutType = DefineType(P3Future(P3ValType.Idx(trailersResType)))

        let ioResType = DefineType(P3Result(None, Some(P3ValType.Idx(errType))))
        let ioFutType = DefineType(P3Future(P3ValType.Idx(ioResType)))

        let slots: Array<Int64> = [
            // 0..3: resource drops
            Canon(WasmWriter().Byte(3).Unsigned(fieldsType)),
            Canon(WasmWriter().Byte(3).Unsigned(reqType)),
            Canon(WasmWriter().Byte(3).Unsigned(roType)),
            Canon(WasmWriter().Byte(3).Unsigned(respType)),
            // 4..18: lowered HTTP functions
            LowerFunc(fnFieldsFromList, mem: Some(mem), reallocFn: Some(reallocFn)),
            LowerFunc(fnFieldsCopyAll, mem: Some(mem), reallocFn: Some(reallocFn)),
            LowerFunc(fnReqNew, mem: Some(mem)),
            LowerFunc(fnReqSetMethod, mem: Some(mem)),
            LowerFunc(fnReqSetPath, mem: Some(mem)),
            LowerFunc(fnReqSetScheme, mem: Some(mem)),
            LowerFunc(fnReqSetAuth, mem: Some(mem)),
            LowerFunc(fnRoNew),
            LowerFunc(fnRoConnect, mem: Some(mem), reallocFn: Some(reallocFn)),
            LowerFunc(fnRoFirst, mem: Some(mem), reallocFn: Some(reallocFn)),
            LowerFunc(fnRoBetween, mem: Some(mem), reallocFn: Some(reallocFn)),
            LowerFunc(fnRespStatus),
            LowerFunc(fnRespHeaders),
            LowerFunc(fnRespConsume, mem: Some(mem)),
            LowerFunc(fnClientSend, isAsync: true, mem: Some(mem), reallocFn: Some(reallocFn)),
            // 19..25: future<result<option<own<fields>>, error-code>>
            Canon(WasmWriter().Byte(0x15).Unsigned(trailersFutType)),
            Canon(WasmWriter().Byte(0x16).Unsigned(trailersFutType).Bytes([3, 6, 3]).Unsigned(mem)
                .Byte(4).Unsigned(reallocFn)),
            Canon(WasmWriter().Byte(0x17).Unsigned(trailersFutType).Bytes([2, 6, 3]).Unsigned(mem)),
            Cancel(0x18, trailersFutType),
            Cancel(0x19, trailersFutType),
            Canon(WasmWriter().Byte(0x1a).Unsigned(trailersFutType)),
            Canon(WasmWriter().Byte(0x1b).Unsigned(trailersFutType)),
            // 26..32: future<result<_, error-code>>
            Canon(WasmWriter().Byte(0x15).Unsigned(ioFutType)),
            Canon(WasmWriter().Byte(0x16).Unsigned(ioFutType).Bytes([3, 6, 3]).Unsigned(mem)
                .Byte(4).Unsigned(reallocFn)),
            Canon(WasmWriter().Byte(0x17).Unsigned(ioFutType).Bytes([2, 6, 3]).Unsigned(mem)),
            Cancel(0x18, ioFutType),
            Cancel(0x19, ioFutType),
            Canon(WasmWriter().Byte(0x1a).Unsigned(ioFutType)),
            Canon(WasmWriter().Byte(0x1b).Unsigned(ioFutType))
        ]

        let arguments = ArrayList<(String, Int64, Int64)>()
        arguments.add((P3_HTTP_TABLE, P3_CORE_TABLE, table))
        for (i in 0..slots.size) { arguments.add(("f" + i.toString(), P3_CORE_FUNC, slots[i])) }
        Instantiate(P3HttpFixupModule(), arguments)
    }

    private func RequireExport(name: String, signature: String): Unit {
        let found = core.ExportSignature(name) ?? throw WasmP3Error("missing core export '" + name + "'")
        if (found != signature) { throw WasmP3Error("core export '" + name + "' has an incompatible signature") }
    }

    func ExportRun(): Unit {
        // An explicit adapter may already provide the command entry point.
        if (HasRun()) { return }
        if (HasExport(P3_RUN_INTERFACE)) {
            throw WasmP3Error("component export '" + P3_RUN_INTERFACE + "' is not an instance")
        }
        var instance = mainInstance
        if (core.exports.contains("cjw_wasip3_run")) {
            RequireExport("cjw_wasip3_run", ">i")
            RequireExport("cjw_wasip3_callback", "iii>i")
        } else {
            RequireExport("_start", ">")
            let arguments = ArrayList<(String, Int64, Int64)>()
            arguments.add(("_start", P3_CORE_FUNC, AliasCore(mainInstance, "_start", P3_CORE_FUNC)))
            arguments.add(("task-return-run", P3_CORE_FUNC, TaskReturn()))
            instance = Instantiate(P3StartModule(), arguments)
        }
        let run = AliasCore(instance, "cjw_wasip3_run", P3_CORE_FUNC)
        let callback = AliasCore(instance, "cjw_wasip3_callback", P3_CORE_FUNC)
        let runType = DefineType(WriteSleb33(WasmWriter().Bytes([0x43, 0, 0]), ResultType()))
        One(8, WasmWriter().Bytes([0, 0]).Unsigned(run).Bytes([2, 6, 7]).Unsigned(callback).Unsigned(runType))
        One(5, WasmWriter().Byte(1).Unsigned(1).ExternName("run").Byte(1).Unsigned(Added(P3_FUNC)))
        One(11, WasmWriter().ExternName(P3_RUN_INTERFACE).Byte(5).Unsigned(Added(P3_INSTANCE)).Byte(0))
        Added(P3_INSTANCE)
    }

    // A plain core export may implement an async function too. It then completes without suspending.
    func ExportFunctions(exports: ArrayList<WitExport>): Unit {
        CheckP3Exports(core, exports)
        for (item in exports) {
            let function = AliasCore(mainInstance, item.name, P3_CORE_FUNC)
            let functionType = WasmWriter().Byte(if (item.isAsync) { 0x43 } else { 0x40 }).Unsigned(item.params.size)
            for ((label, name) in item.params) { functionType.Name(label).Byte(WitScalar(name)[0]) }
            if (item.result.isEmpty()) { functionType.Bytes([1, 0]) }
            else { functionType.Byte(0).Byte(WitScalar(item.result)[0]) }
            let typeIndex = DefineType(functionType)
            One(8, WasmWriter().Bytes([0, 0]).Unsigned(function).Unsigned(0).Unsigned(typeIndex))
            One(11, WasmWriter().ExternName(item.name).Byte(1).Unsigned(Added(P3_FUNC)).Byte(0))
            Added(P3_FUNC)
        }
    }

    func HasRun(anyVersion!: Bool = true): Bool {
        return if (anyVersion) { !runInstances.isEmpty() } else { runInstances.contains(P3_RUN_INTERFACE) }
    }
    func HasImport(name: String): Bool { return importNames.contains(name) }
    func HasExport(name: String): Bool { return exportNames.contains(name) }
    func Finish(): Array<UInt8> { return out.ToArray() }
}
