package cjcj::incremental_compilation

import cjcj::option.GlobalOptions
import cjcj::utils.FileUtil
import std.collection.ArrayList
import std.sort.sort

// Length delimit every field, including the number of paths. CLI order
// breaks priority ties, while option insertion order has no significance.
public func PluginFingerprint(options: GlobalOptions): String {
    if (options.pluginPaths.isEmpty() && options.pluginOptions.isEmpty()) { return "" }
    let hash = PluginSha256()
    hash.field("cjcj-plugin-v1/${options.pluginPaths.size}".toArray())
    for (path in options.pluginPaths) {
        let (ok, data, reason) = FileUtil.ReadBinaryFileToBuffer(path)
        if (!ok) { throw IllegalArgumentException("${path}: ${reason}") }
        hash.field(path.toArray())
        hash.field(data)
    }
    let entries = ArrayList<(String, String, String)>()
    for ((id, optionsById) in options.pluginOptions) {
        for ((key, value) in optionsById) { entries.add((id, key, value)) }
    }
    sort(entries, by: { a: (String, String, String), b: (String, String, String) =>
        if (a[0] < b[0]) { return Ordering.LT }
        if (a[0] > b[0]) { return Ordering.GT }
        if (a[1] < b[1]) { return Ordering.LT }
        if (a[1] > b[1]) { return Ordering.GT }
        if (a[2] < b[2]) { return Ordering.LT }
        if (a[2] > b[2]) { return Ordering.GT }
        return Ordering.EQ
    })
    for ((id, key, value) in entries) {
        hash.field(id.toArray())
        hash.field(key.toArray())
        hash.field(value.toArray())
    }
    return hash.finish()
}

// The bootstrap standard library provides Digest but no concrete SHA-256.
// FIPS 180-4, sections 5.1.1 and 6.2. Retain only one partial block.
class PluginSha256 {
    private let state: Array<UInt32> = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
    private static let constants: Array<UInt32> = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2]
    private let block = Array<UInt8>(64, repeat: 0)
    private let words = Array<UInt32>(64, repeat: 0)
    private var count = 0i64

    func field(bytes: Array<UInt8>): Unit {
        writeLength(bytes.size)
        write(bytes)
    }

    private func writeLength(n: Int64): Unit {
        write(Array<UInt8>(8, { i => UInt8((n >> ((7 - i) * 8)) & 255) }))
    }

    func write(bytes: Array<UInt8>): Unit {
        var i = 0i64
        while (i < bytes.size) {
            let start = count % 64
            let n = min(64 - start, bytes.size - i)
            bytes[i..i + n].copyTo(block[start..start + n])
            i += n
            count += n
            if (count % 64 == 0) { compress() }
        }
    }

    func finish(): String {
        let bits = count * 8
        write([0x80])
        write(Array<UInt8>((120 - count % 64) % 64, repeat: 0))
        writeLength(bits)
        let hex = "0123456789abcdef"
        return String.fromUtf8(Array<UInt8>(64, { i =>
            hex[Int64((state[i / 8] >> ((7 - i % 8) * 4)) & 15)]
        }))
    }

    private func rotate(x: UInt32, n: UInt32): UInt32 { (x >> n) | (x << (32 - n)) }

    @OverflowWrapping
    private func compress(): Unit {
        let w = words
        for (i in 0..16) {
            let j = i * 4
            w[i] = (UInt32(block[j]) << 24) | (UInt32(block[j + 1]) << 16) |
                (UInt32(block[j + 2]) << 8) | UInt32(block[j + 3])
        }
        for (i in 16..64) {
            let x = w[i - 15]
            let y = w[i - 2]
            w[i] = w[i - 16] + (rotate(x, 7) ^ rotate(x, 18) ^ (x >> 3)) +
                w[i - 7] + (rotate(y, 17) ^ rotate(y, 19) ^ (y >> 10))
        }
        var (a, b, c, d) = (state[0], state[1], state[2], state[3])
        var (e, f, g, h) = (state[4], state[5], state[6], state[7])
        for (i in 0..64) {
            let t = h + (rotate(e, 6) ^ rotate(e, 11) ^ rotate(e, 25)) +
                ((e & f) ^ ((!e) & g)) + constants[i] + w[i]
            let u = (rotate(a, 2) ^ rotate(a, 13) ^ rotate(a, 22)) + ((a & b) ^ (a & c) ^ (b & c))
            h = g
            g = f
            f = e
            e = d + t
            d = c
            c = b
            b = a
            a = t + u
        }
        let round = [a, b, c, d, e, f, g, h]
        for (i in 0..8) { state[i] += round[i] }
    }
}
