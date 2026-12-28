package cjcj::frontend

import std.collection.*
import std.convert.*

// The plugin protocol uses only integral JSON numbers. Reject malformed
// responses, duplicate keys, excess nesting and mismatched field types.
enum PluginJson {
    | Obj(HashMap<String, PluginJson>)
    | Items(ArrayList<PluginJson>)
    | Text(String)
    | Number(Int64)
    | Flag(Bool)
    | Null

    func field(key: String): Option<PluginJson> {
        match (this) {
            case Obj(fields) => fields.get(key)
            case _ => throw IllegalArgumentException("expected JSON object")
        }
    }

    func required(key: String): PluginJson {
        field(key) ?? throw IllegalArgumentException("missing field " + key)
    }

    func stringValue(): String {
        match (this) {
            case Text(s) => s
            case _ => throw IllegalArgumentException("expected JSON string")
        }
    }

    func numberValue(): Int64 {
        match (this) {
            case Number(n) => n
            case _ => throw IllegalArgumentException("expected JSON integer")
        }
    }

    func boolValue(): Bool {
        match (this) {
            case Flag(v) => v
            case _ => throw IllegalArgumentException("expected JSON boolean")
        }
    }

    func list(key: String): ArrayList<PluginJson> {
        match (field(key)) {
            case Some(Items(items)) => items
            case None => ArrayList<PluginJson>()
            case _ => throw IllegalArgumentException("expected array for " + key)
        }
    }
}

class PluginJsonReader {
    private let data: Array<UInt8>
    private var pos = 0i64
    private var nodes = 0i64

    init(data: Array<UInt8>) { this.data = data }

    func parse(): PluginJson {
        let result = value(0)
        spaces()
        check(pos == data.size)
        return result
    }

    private func check(ok: Bool): Unit {
        if (!ok) { throw IllegalArgumentException("invalid plugin JSON at byte ${pos}") }
    }

    private func spaces(): Unit {
        while (pos < data.size && (data[pos] == 32 || data[pos] == 9 || data[pos] == 10 || data[pos] == 13)) { pos++ }
    }

    private func take(c: UInt8): Bool {
        if (pos >= data.size || data[pos] != c) { return false }
        pos++
        return true
    }

    private func value(depth: Int64): PluginJson {
        spaces()
        nodes++
        check(pos < data.size && depth <= 32 && nodes <= 500000)
        if (take(b'{')) {
            let fields = HashMap<String, PluginJson>()
            spaces()
            if (!take(b'}')) {
                while (true) {
                    spaces()
                    let key = readString()
                    spaces()
                    check(!fields.contains(key) && take(b':'))
                    fields[key] = value(depth + 1)
                    spaces()
                    if (take(b'}')) { break }
                    check(take(b','))
                }
            }
            return PluginJson.Obj(fields)
        }
        if (take(b'[')) {
            let items = ArrayList<PluginJson>()
            spaces()
            if (!take(b']')) {
                while (true) {
                    items.add(value(depth + 1))
                    spaces()
                    if (take(b']')) { break }
                    check(take(b','))
                }
            }
            return PluginJson.Items(items)
        }
        if (data[pos] == b'"') { return PluginJson.Text(readString()) }
        let first = pos
        while (pos < data.size && ((data[pos] >= b'a' && data[pos] <= b'z') ||
            (data[pos] >= b'0' && data[pos] <= b'9') || data[pos] == b'-')) { pos++ }
        check(pos > first)
        let token = String.fromUtf8(data[first..pos])
        return match (token) {
            case "true" => PluginJson.Flag(true)
            case "false" => PluginJson.Flag(false)
            case "null" => PluginJson.Null
            case _ =>
                let n = Int64.parse(token)
                check(n.toString() == token || token == "-0")
                PluginJson.Number(n)
        }
    }

    private func hex4(): UInt32 {
        var n = 0u32
        for (_ in 0..4) {
            check(pos < data.size)
            let ch = data[pos]
            pos++
            n = n * 16 + if (ch >= 48 && ch <= 57) { UInt32(ch - 48) }
                else if (ch >= 65 && ch <= 70) { UInt32(ch - 55) }
                else if (ch >= 97 && ch <= 102) { UInt32(ch - 87) }
                else { throw IllegalArgumentException("invalid Unicode escape") }
        }
        return n
    }

    private func readString(): String {
        check(take(34))
        let out = StringBuilder()
        while (true) {
            let start = pos
            while (pos < data.size && data[pos] >= 32 && data[pos] != 34 && data[pos] != 92) { pos++ }
            out.append(String.fromUtf8(data[start..pos]))
            if (take(34)) { return out.toString() }
            check(take(92) && pos < data.size)
            let c = data[pos]
            pos++
            match (c) {
                case 34 | 47 | 92 => out.append(Rune(UInt32(c)))
                case b'b' => out.append(r'\b')
                case b'f' => out.append(r'\f')
                case b'n' => out.append(r'\n')
                case b'r' => out.append(r'\r')
                case b't' => out.append(r'\t')
                case b'u' =>
                    var n = hex4()
                    if (n >= 0xd800 && n <= 0xdbff) {
                        check(take(92) && take(b'u'))
                        let low = hex4()
                        check(low >= 0xdc00 && low <= 0xdfff)
                        n = 0x10000 + (n - 0xd800) * 1024 + (low - 0xdc00)
                    }
                    check(n < 0xd800 || n > 0xdfff)
                    out.append(Rune(n))
                case _ => throw IllegalArgumentException("invalid JSON escape")
            }
        }
        throw IllegalArgumentException("unterminated JSON string")
    }
}

func PluginQuote(s: String): String {
    let out = StringBuilder()
    out.append(r'"')
    let hex = "0123456789abcdef"
    for (r in s.runes()) {
        let code = Int64(UInt32(r))
        if (code < 32) {
            out.append("\\u00")
            out.append(Rune(UInt32(hex[code / 16])))
            out.append(Rune(UInt32(hex[code % 16])))
        } else {
            if (code == 34 || code == 92) { out.append(Rune(92)) }
            out.append(r)
        }
    }
    out.append(r'"')
    return out.toString()
}
