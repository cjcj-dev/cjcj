package cjcj::driver

import std.collection.*

// Component Model valtype: primitive s33 code or non-negative component type index.
enum P3ValType {
    | Prim(Int64)
    | Idx(Int64)
}

let P3_PRIM_BOOL = P3ValType.Prim(0x7f)
let P3_PRIM_U8 = P3ValType.Prim(0x7d)
let P3_PRIM_U16 = P3ValType.Prim(0x7b)
let P3_PRIM_U32 = P3ValType.Prim(0x79)
let P3_PRIM_U64 = P3ValType.Prim(0x77)
let P3_PRIM_STRING = P3ValType.Prim(0x73)

func WriteP3ValType(out: WasmWriter, vt: P3ValType): WasmWriter {
    return match (vt) {
        case Prim(code) => out.Byte(code)
        case Idx(index) => WriteSleb33(out, index)
    }
}

func P3Own(resIdx: Int64): WasmWriter { return WasmWriter().Byte(0x69).Unsigned(resIdx) }

func P3Borrow(resIdx: Int64): WasmWriter { return WasmWriter().Byte(0x68).Unsigned(resIdx) }

func P3Option(vt: P3ValType): WasmWriter { return WriteP3ValType(WasmWriter().Byte(0x6b), vt) }

func P3List(vt: P3ValType): WasmWriter { return WriteP3ValType(WasmWriter().Byte(0x70), vt) }

func P3Stream(vt: P3ValType): WasmWriter { return WriteP3ValType(WasmWriter().Bytes([0x66, 1]), vt) }

func P3Future(vt: P3ValType): WasmWriter { return WriteP3ValType(WasmWriter().Bytes([0x65, 1]), vt) }

func P3Tuple(vts: Array<P3ValType>): WasmWriter {
    let out = WasmWriter().Byte(0x6f).Unsigned(vts.size)
    for (vt in vts) { WriteP3ValType(out, vt) }
    return out
}

func P3Record(fields: Array<(String, P3ValType)>): WasmWriter {
    let out = WasmWriter().Byte(0x72).Unsigned(fields.size)
    for ((name, vt) in fields) { WriteP3ValType(out.Name(name), vt) }
    return out
}

func P3Enum(cases: Array<String>): WasmWriter {
    let out = WasmWriter().Byte(0x6d).Unsigned(cases.size)
    for (name in cases) { out.Name(name) }
    return out
}

func P3Variant(cases: Array<(String, ?P3ValType)>): WasmWriter {
    let out = WasmWriter().Byte(0x71).Unsigned(cases.size)
    for ((label, payload) in cases) {
        out.Name(label)
        match (payload) {
            case Some(vt) => WriteP3ValType(out.Byte(1), vt).Byte(0)
            case None => out.Bytes([0, 0])
        }
    }
    return out
}

func P3Result(ok: ?P3ValType, err: ?P3ValType): WasmWriter {
    let out = WasmWriter().Byte(0x6a)
    match (ok) {
        case Some(vt) => WriteP3ValType(out.Byte(1), vt)
        case None => out.Byte(0)
    }
    match (err) {
        case Some(vt) => WriteP3ValType(out.Byte(1), vt)
        case None => out.Byte(0)
    }
    return out
}

func P3Func(params: Array<(String, P3ValType)>, result: ?P3ValType, isAsync!: Bool = false): WasmWriter {
    let out = WasmWriter().Byte(if (isAsync) { 0x43 } else { 0x40 }).Unsigned(params.size)
    for ((label, vt) in params) { WriteP3ValType(out.Name(label), vt) }
    match (result) {
        case Some(vt) => WriteP3ValType(out.Byte(0), vt)
        case None => out.Bytes([1, 0])
    }
    return out
}

// Builds a Component Model instance type (0x42) tracking its local type index space.
class P3InstanceTypeBuilder {
    private let decls = ArrayList<Array<UInt8>>()
    private var typeCount: Int64 = 0

    private func NewType(): Int64 {
        let t = typeCount
        typeCount++
        return t
    }

    func DefType(body: WasmWriter): Int64 {
        decls.add(WasmWriter().Byte(1).Bytes(body.ToArray()).ToArray())
        return NewType()
    }

    func AliasOuterType(outerIdx: Int64): Int64 {
        decls.add(WasmWriter().Bytes([2, 3, 2]).Unsigned(1).Unsigned(outerIdx).ToArray())
        return NewType()
    }

    func ExportResource(name: String): Int64 {
        decls.add(WasmWriter().Byte(4).ExternName(name).Bytes([3, 1]).ToArray())
        return NewType()
    }

    func ExportTypeEq(name: String, targetIdx: Int64): Int64 {
        decls.add(WasmWriter().Byte(4).ExternName(name).Bytes([3, 0]).Unsigned(targetIdx).ToArray())
        return NewType()
    }

    func ExportFunc(name: String, funcTypeIdx: Int64): Unit {
        decls.add(WasmWriter().Byte(4).ExternName(name).Byte(1).Unsigned(funcTypeIdx).ToArray())
    }

    func Finish(): WasmWriter {
        let out = WasmWriter().Byte(0x42).Unsigned(decls.size)
        for (decl in decls) { out.Bytes(decl) }
        return out
    }
}

func BuildWasiSocketsTypesInstanceType(): WasmWriter {
    let b = P3InstanceTypeBuilder()
    let tcp = b.ExportResource("tcp-socket")
    let udp = b.ExportResource("udp-socket")
    let optStr = b.DefType(P3Option(P3_PRIM_STRING))
    let errV = b.DefType(P3Variant([
        ("access-denied", None), ("not-supported", None), ("invalid-argument", None), ("out-of-memory", None),
        ("timeout", None), ("invalid-state", None), ("address-not-bindable", None), ("address-in-use", None),
        ("remote-unreachable", None), ("connection-refused", None), ("connection-broken", None),
        ("connection-reset", None), ("connection-aborted", None), ("datagram-too-large", None),
        ("other", Some(P3ValType.Idx(optStr)))
    ]))
    let errT = b.ExportTypeEq("error-code", errV)
    let famV = b.DefType(P3Enum(["ipv4", "ipv6"]))
    let famT = b.ExportTypeEq("ip-address-family", famV)
    let four = b.DefType(P3Tuple([P3_PRIM_U8, P3_PRIM_U8, P3_PRIM_U8, P3_PRIM_U8]))
    let six = b.DefType(P3Tuple([P3_PRIM_U16, P3_PRIM_U16, P3_PRIM_U16, P3_PRIM_U16,
        P3_PRIM_U16, P3_PRIM_U16, P3_PRIM_U16, P3_PRIM_U16]))
    let ipV = b.DefType(P3Variant([("ipv4", Some(P3ValType.Idx(four))), ("ipv6", Some(P3ValType.Idx(six)))]))
    b.ExportTypeEq("ip-address", ipV)
    let v4V = b.DefType(P3Record([("port", P3_PRIM_U16), ("address", P3ValType.Idx(four))]))
    let v4T = b.ExportTypeEq("ipv4-socket-address", v4V)
    let v6V = b.DefType(P3Record([("port", P3_PRIM_U16), ("flow-info", P3_PRIM_U32),
        ("address", P3ValType.Idx(six)), ("scope-id", P3_PRIM_U32)]))
    let v6T = b.ExportTypeEq("ipv6-socket-address", v6V)
    let addrV = b.DefType(P3Variant([("ipv4", Some(P3ValType.Idx(v4T))), ("ipv6", Some(P3ValType.Idx(v6T)))]))
    let addrT = b.ExportTypeEq("ip-socket-address", addrV)

    let ownTcp = b.DefType(P3Own(tcp))
    let borrowTcp = b.DefType(P3Borrow(tcp))
    let ownUdp = b.DefType(P3Own(udp))
    let borrowUdp = b.DefType(P3Borrow(udp))

    let conns = b.DefType(P3Stream(P3ValType.Idx(ownTcp)))
    let bytesStream = b.DefType(P3Stream(P3_PRIM_U8))
    let resUnit = b.DefType(P3Result(None, Some(P3ValType.Idx(errT))))
    let futDone = b.DefType(P3Future(P3ValType.Idx(resUnit)))
    let resOwnTcp = b.DefType(P3Result(Some(P3ValType.Idx(ownTcp)), Some(P3ValType.Idx(errT))))
    let resConns = b.DefType(P3Result(Some(P3ValType.Idx(conns)), Some(P3ValType.Idx(errT))))
    let recvPair = b.DefType(P3Tuple([P3ValType.Idx(bytesStream), P3ValType.Idx(futDone)]))
    let resAddr = b.DefType(P3Result(Some(P3ValType.Idx(addrT)), Some(P3ValType.Idx(errT))))
    let resBool = b.DefType(P3Result(Some(P3_PRIM_BOOL), Some(P3ValType.Idx(errT))))
    let resU8 = b.DefType(P3Result(Some(P3_PRIM_U8), Some(P3ValType.Idx(errT))))
    let resU32 = b.DefType(P3Result(Some(P3_PRIM_U32), Some(P3ValType.Idx(errT))))
    let resU64 = b.DefType(P3Result(Some(P3_PRIM_U64), Some(P3ValType.Idx(errT))))
    let resOwnUdp = b.DefType(P3Result(Some(P3ValType.Idx(ownUdp)), Some(P3ValType.Idx(errT))))
    let listU8 = b.DefType(P3List(P3_PRIM_U8))
    let optAddr = b.DefType(P3Option(P3ValType.Idx(addrT)))
    let udpPacket = b.DefType(P3Tuple([P3ValType.Idx(listU8), P3ValType.Idx(addrT)]))
    let resUdpRecv = b.DefType(P3Result(Some(P3ValType.Idx(udpPacket)), Some(P3ValType.Idx(errT))))

    b.ExportFunc("[static]tcp-socket.create",
        b.DefType(P3Func([("address-family", P3ValType.Idx(famT))], Some(P3ValType.Idx(resOwnTcp)))))
    b.ExportFunc("[method]tcp-socket.bind",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp)), ("local-address", P3ValType.Idx(addrT))],
            Some(P3ValType.Idx(resUnit)))))
    b.ExportFunc("[method]tcp-socket.connect",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp)), ("remote-address", P3ValType.Idx(addrT))],
            Some(P3ValType.Idx(resUnit)), isAsync: true)))
    b.ExportFunc("[method]tcp-socket.listen",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp))], Some(P3ValType.Idx(resConns)))))
    b.ExportFunc("[method]tcp-socket.send",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp)), ("data", P3ValType.Idx(bytesStream))],
            Some(P3ValType.Idx(futDone)))))
    b.ExportFunc("[method]tcp-socket.receive",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp))], Some(P3ValType.Idx(recvPair)))))
    b.ExportFunc("[method]tcp-socket.get-local-address",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp))], Some(P3ValType.Idx(resAddr)))))
    b.ExportFunc("[method]tcp-socket.get-remote-address",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp))], Some(P3ValType.Idx(resAddr)))))
    b.ExportFunc("[method]tcp-socket.set-listen-backlog-size",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp)), ("value", P3_PRIM_U64)],
            Some(P3ValType.Idx(resUnit)))))
    b.ExportFunc("[method]tcp-socket.get-keep-alive-enabled",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp))], Some(P3ValType.Idx(resBool)))))
    b.ExportFunc("[method]tcp-socket.set-keep-alive-enabled",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp)), ("value", P3_PRIM_BOOL)],
            Some(P3ValType.Idx(resUnit)))))
    b.ExportFunc("[method]tcp-socket.get-keep-alive-idle-time",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp))], Some(P3ValType.Idx(resU64)))))
    b.ExportFunc("[method]tcp-socket.set-keep-alive-idle-time",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp)), ("value", P3_PRIM_U64)],
            Some(P3ValType.Idx(resUnit)))))
    b.ExportFunc("[method]tcp-socket.get-keep-alive-interval",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp))], Some(P3ValType.Idx(resU64)))))
    b.ExportFunc("[method]tcp-socket.set-keep-alive-interval",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp)), ("value", P3_PRIM_U64)],
            Some(P3ValType.Idx(resUnit)))))
    b.ExportFunc("[method]tcp-socket.get-keep-alive-count",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp))], Some(P3ValType.Idx(resU32)))))
    b.ExportFunc("[method]tcp-socket.set-keep-alive-count",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp)), ("value", P3_PRIM_U32)],
            Some(P3ValType.Idx(resUnit)))))
    b.ExportFunc("[method]tcp-socket.get-hop-limit",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp))], Some(P3ValType.Idx(resU8)))))
    b.ExportFunc("[method]tcp-socket.set-hop-limit",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp)), ("value", P3_PRIM_U8)],
            Some(P3ValType.Idx(resUnit)))))
    b.ExportFunc("[method]tcp-socket.get-receive-buffer-size",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp))], Some(P3ValType.Idx(resU64)))))
    b.ExportFunc("[method]tcp-socket.set-receive-buffer-size",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp)), ("value", P3_PRIM_U64)],
            Some(P3ValType.Idx(resUnit)))))
    b.ExportFunc("[method]tcp-socket.get-send-buffer-size",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp))], Some(P3ValType.Idx(resU64)))))
    b.ExportFunc("[method]tcp-socket.set-send-buffer-size",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp)), ("value", P3_PRIM_U64)],
            Some(P3ValType.Idx(resUnit)))))

    b.ExportFunc("[static]udp-socket.create",
        b.DefType(P3Func([("address-family", P3ValType.Idx(famT))], Some(P3ValType.Idx(resOwnUdp)))))
    b.ExportFunc("[method]udp-socket.bind",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowUdp)), ("local-address", P3ValType.Idx(addrT))],
            Some(P3ValType.Idx(resUnit)))))
    b.ExportFunc("[method]udp-socket.connect",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowUdp)), ("remote-address", P3ValType.Idx(addrT))],
            Some(P3ValType.Idx(resUnit)))))
    b.ExportFunc("[method]udp-socket.disconnect",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowUdp))], Some(P3ValType.Idx(resUnit)))))
    b.ExportFunc("[method]udp-socket.send",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowUdp)), ("data", P3ValType.Idx(listU8)),
            ("remote-address", P3ValType.Idx(optAddr))], Some(P3ValType.Idx(resUnit)), isAsync: true)))
    b.ExportFunc("[method]udp-socket.receive",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowUdp))], Some(P3ValType.Idx(resUdpRecv)), isAsync: true)))
    b.ExportFunc("[method]udp-socket.get-local-address",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowUdp))], Some(P3ValType.Idx(resAddr)))))
    b.ExportFunc("[method]udp-socket.get-remote-address",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowUdp))], Some(P3ValType.Idx(resAddr)))))
    b.ExportFunc("[method]udp-socket.get-unicast-hop-limit",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowUdp))], Some(P3ValType.Idx(resU8)))))
    b.ExportFunc("[method]udp-socket.set-unicast-hop-limit",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowUdp)), ("value", P3_PRIM_U8)],
            Some(P3ValType.Idx(resUnit)))))
    b.ExportFunc("[method]udp-socket.get-receive-buffer-size",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowUdp))], Some(P3ValType.Idx(resU64)))))
    b.ExportFunc("[method]udp-socket.set-receive-buffer-size",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowUdp)), ("value", P3_PRIM_U64)],
            Some(P3ValType.Idx(resUnit)))))
    b.ExportFunc("[method]udp-socket.get-send-buffer-size",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowUdp))], Some(P3ValType.Idx(resU64)))))
    b.ExportFunc("[method]udp-socket.set-send-buffer-size",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowUdp)), ("value", P3_PRIM_U64)],
            Some(P3ValType.Idx(resUnit)))))
    return b.Finish()
}

func BuildWasiSocketsLookupInstanceType(outerIpType: Int64): WasmWriter {
    let b = P3InstanceTypeBuilder()
    let ips = b.AliasOuterType(outerIpType)
    let ipT = b.ExportTypeEq("ip-address", ips)
    let optStr = b.DefType(P3Option(P3_PRIM_STRING))
    let errV = b.DefType(P3Variant([
        ("access-denied", None), ("invalid-argument", None), ("name-unresolvable", None),
        ("temporary-resolver-failure", None), ("permanent-resolver-failure", None),
        ("other", Some(P3ValType.Idx(optStr)))
    ]))
    let errT = b.ExportTypeEq("error-code", errV)
    let listIp = b.DefType(P3List(P3ValType.Idx(ipT)))
    let resIps = b.DefType(P3Result(Some(P3ValType.Idx(listIp)), Some(P3ValType.Idx(errT))))
    b.ExportFunc("resolve-addresses",
        b.DefType(P3Func([("name", P3_PRIM_STRING)], Some(P3ValType.Idx(resIps)), isAsync: true)))
    return b.Finish()
}

func BuildWasiHttpTypesInstanceType(): WasmWriter {
    let b = P3InstanceTypeBuilder()
    let fieldsRes = b.ExportResource("fields")
    let requestRes = b.ExportResource("request")
    let roRes = b.ExportResource("request-options")
    let responseRes = b.ExportResource("response")

    let methodV = b.DefType(P3Variant([
        ("get", None), ("head", None), ("post", None), ("put", None), ("delete", None),
        ("connect", None), ("options", None), ("trace", None), ("patch", None),
        ("other", Some(P3_PRIM_STRING))
    ]))
    let methodT = b.ExportTypeEq("method", methodV)

    let schemeV = b.DefType(P3Variant([("HTTP", None), ("HTTPS", None), ("other", Some(P3_PRIM_STRING))]))
    let schemeT = b.ExportTypeEq("scheme", schemeV)

    let optStr = b.DefType(P3Option(P3_PRIM_STRING))
    let optU8 = b.DefType(P3Option(P3_PRIM_U8))
    let optU16 = b.DefType(P3Option(P3_PRIM_U16))
    let optU32 = b.DefType(P3Option(P3_PRIM_U32))
    let optU64 = b.DefType(P3Option(P3_PRIM_U64))

    let dnsV = b.DefType(P3Record([("rcode", P3ValType.Idx(optStr)), ("info-code", P3ValType.Idx(optU16))]))
    let dnsT = b.ExportTypeEq("DNS-error-payload", dnsV)

    let tlsV = b.DefType(P3Record([("alert-id", P3ValType.Idx(optU8)), ("alert-message", P3ValType.Idx(optStr))]))
    let tlsT = b.ExportTypeEq("TLS-alert-received-payload", tlsV)

    let fsV = b.DefType(P3Record([("field-name", P3ValType.Idx(optStr)), ("field-size", P3ValType.Idx(optU32))]))
    let fsT = b.ExportTypeEq("field-size-payload", fsV)
    let optFs = b.DefType(P3Option(P3ValType.Idx(fsT)))

    let errV = b.DefType(P3Variant([
        ("DNS-timeout", None),
        ("DNS-error", Some(P3ValType.Idx(dnsT))),
        ("destination-not-found", None),
        ("destination-unavailable", None),
        ("destination-IP-prohibited", None),
        ("destination-IP-unroutable", None),
        ("connection-refused", None),
        ("connection-terminated", None),
        ("connection-timeout", None),
        ("connection-read-timeout", None),
        ("connection-write-timeout", None),
        ("connection-limit-reached", None),
        ("TLS-protocol-error", None),
        ("TLS-certificate-error", None),
        ("TLS-alert-received", Some(P3ValType.Idx(tlsT))),
        ("HTTP-request-denied", None),
        ("HTTP-request-length-required", None),
        ("HTTP-request-body-size", Some(P3ValType.Idx(optU64))),
        ("HTTP-request-method-invalid", None),
        ("HTTP-request-URI-invalid", None),
        ("HTTP-request-URI-too-long", None),
        ("HTTP-request-header-section-size", Some(P3ValType.Idx(optU32))),
        ("HTTP-request-header-size", Some(P3ValType.Idx(optFs))),
        ("HTTP-request-trailer-section-size", Some(P3ValType.Idx(optU32))),
        ("HTTP-request-trailer-size", Some(P3ValType.Idx(fsT))),
        ("HTTP-response-incomplete", None),
        ("HTTP-response-header-section-size", Some(P3ValType.Idx(optU32))),
        ("HTTP-response-header-size", Some(P3ValType.Idx(fsT))),
        ("HTTP-response-body-size", Some(P3ValType.Idx(optU64))),
        ("HTTP-response-trailer-section-size", Some(P3ValType.Idx(optU32))),
        ("HTTP-response-trailer-size", Some(P3ValType.Idx(fsT))),
        ("HTTP-response-transfer-coding", Some(P3ValType.Idx(optStr))),
        ("HTTP-response-content-coding", Some(P3ValType.Idx(optStr))),
        ("HTTP-response-timeout", None),
        ("HTTP-upgrade-failed", None),
        ("HTTP-protocol-error", None),
        ("loop-detected", None),
        ("configuration-error", None),
        ("internal-error", Some(P3ValType.Idx(optStr)))
    ]))
    let errT = b.ExportTypeEq("error-code", errV)

    let hdrErrV = b.DefType(P3Variant([
        ("invalid-syntax", None), ("forbidden", None), ("immutable", None), ("size-exceeded", None),
        ("other", Some(P3ValType.Idx(optStr)))
    ]))
    let hdrErrT = b.ExportTypeEq("header-error", hdrErrV)

    let roErrV = b.DefType(P3Variant([
        ("not-supported", None), ("immutable", None), ("other", Some(P3ValType.Idx(optStr)))
    ]))
    let roErrT = b.ExportTypeEq("request-options-error", roErrV)

    let ownFields = b.DefType(P3Own(fieldsRes))
    let borrowFields = b.DefType(P3Borrow(fieldsRes))
    let ownReq = b.DefType(P3Own(requestRes))
    let borrowReq = b.DefType(P3Borrow(requestRes))
    let ownRo = b.DefType(P3Own(roRes))
    let borrowRo = b.DefType(P3Borrow(roRes))
    let ownResp = b.DefType(P3Own(responseRes))
    let borrowResp = b.DefType(P3Borrow(responseRes))

    let listU8 = b.DefType(P3List(P3_PRIM_U8))
    let fieldPair = b.DefType(P3Tuple([P3_PRIM_STRING, P3ValType.Idx(listU8)]))
    let fieldList = b.DefType(P3List(P3ValType.Idx(fieldPair)))

    let bodyStream = b.DefType(P3Stream(P3_PRIM_U8))
    let optBodyStream = b.DefType(P3Option(P3ValType.Idx(bodyStream)))
    let optOwnFields = b.DefType(P3Option(P3ValType.Idx(ownFields)))
    let trailersRes = b.DefType(P3Result(Some(P3ValType.Idx(optOwnFields)), Some(P3ValType.Idx(errT))))
    let trailersFut = b.DefType(P3Future(P3ValType.Idx(trailersRes)))
    let ioRes = b.DefType(P3Result(None, Some(P3ValType.Idx(errT))))
    let ioFut = b.DefType(P3Future(P3ValType.Idx(ioRes)))
    let optOwnRo = b.DefType(P3Option(P3ValType.Idx(ownRo)))

    let resFieldsHdrErr = b.DefType(P3Result(Some(P3ValType.Idx(ownFields)), Some(P3ValType.Idx(hdrErrT))))
    let reqNewTuple = b.DefType(P3Tuple([P3ValType.Idx(ownReq), P3ValType.Idx(ioFut)]))
    let unitRes = b.DefType(P3Result(None, None))
    let optScheme = b.DefType(P3Option(P3ValType.Idx(schemeT)))
    let roSetRes = b.DefType(P3Result(None, Some(P3ValType.Idx(roErrT))))
    let consumeTuple = b.DefType(P3Tuple([P3ValType.Idx(bodyStream), P3ValType.Idx(trailersFut)]))

    b.ExportFunc("[static]fields.from-list",
        b.DefType(P3Func([("entries", P3ValType.Idx(fieldList))], Some(P3ValType.Idx(resFieldsHdrErr)))))
    b.ExportFunc("[method]fields.copy-all",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowFields))], Some(P3ValType.Idx(fieldList)))))
    b.ExportFunc("[static]request.new",
        b.DefType(P3Func([
            ("headers", P3ValType.Idx(ownFields)),
            ("contents", P3ValType.Idx(optBodyStream)),
            ("trailers", P3ValType.Idx(trailersFut)),
            ("options", P3ValType.Idx(optOwnRo))
        ], Some(P3ValType.Idx(reqNewTuple)))))
    b.ExportFunc("[method]request.set-method",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowReq)), ("method", P3ValType.Idx(methodT))],
            Some(P3ValType.Idx(unitRes)))))
    b.ExportFunc("[method]request.set-path-with-query",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowReq)), ("path-with-query", P3ValType.Idx(optStr))],
            Some(P3ValType.Idx(unitRes)))))
    b.ExportFunc("[method]request.set-scheme",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowReq)), ("scheme", P3ValType.Idx(optScheme))],
            Some(P3ValType.Idx(unitRes)))))
    b.ExportFunc("[method]request.set-authority",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowReq)), ("authority", P3ValType.Idx(optStr))],
            Some(P3ValType.Idx(unitRes)))))
    b.ExportFunc("[constructor]request-options", b.DefType(P3Func([], Some(P3ValType.Idx(ownRo)))))
    for (methodName in [
        "[method]request-options.set-connect-timeout",
        "[method]request-options.set-first-byte-timeout",
        "[method]request-options.set-between-bytes-timeout"
    ]) {
        b.ExportFunc(methodName,
            b.DefType(P3Func([("self", P3ValType.Idx(borrowRo)), ("duration", P3ValType.Idx(optU64))],
                Some(P3ValType.Idx(roSetRes)))))
    }
    b.ExportFunc("[method]response.get-status-code",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowResp))], Some(P3_PRIM_U16))))
    b.ExportFunc("[method]response.get-headers",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowResp))], Some(P3ValType.Idx(ownFields)))))
    b.ExportFunc("[static]response.consume-body",
        b.DefType(P3Func([("this", P3ValType.Idx(ownResp)), ("res", P3ValType.Idx(ioFut))],
            Some(P3ValType.Idx(consumeTuple)))))
    return b.Finish()
}

func BuildWasiHttpClientInstanceType(outerReqType: Int64, outerRespType: Int64, outerErrType: Int64): WasmWriter {
    let b = P3InstanceTypeBuilder()
    let r1 = b.AliasOuterType(outerReqType)
    let r2 = b.AliasOuterType(outerRespType)
    let e1 = b.AliasOuterType(outerErrType)
    let reqT = b.ExportTypeEq("request", r1)
    let respT = b.ExportTypeEq("response", r2)
    let errT = b.ExportTypeEq("error-code", e1)
    let ownReq = b.DefType(P3Own(reqT))
    let ownResp = b.DefType(P3Own(respT))
    let sendRes = b.DefType(P3Result(Some(P3ValType.Idx(ownResp)), Some(P3ValType.Idx(errT))))
    b.ExportFunc("send",
        b.DefType(P3Func([("request", P3ValType.Idx(ownReq))], Some(P3ValType.Idx(sendRes)), isAsync: true)))
    return b.Finish()
}
