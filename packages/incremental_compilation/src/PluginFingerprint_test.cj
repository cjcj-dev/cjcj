package cjcj::incremental_compilation

import cjcj::option.GlobalOptions
import std.collection.HashMap
import std.env.getTempDirectory
import std.fs.{Directory, File, removeIfExists}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class PluginFingerprintTest {
    @TestCase
    func sha256Vectors(): Unit {
        let empty = PluginSha256()
        @Expect(empty.finish(), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        let abc = PluginSha256()
        abc.write("a".toArray())
        abc.write("bc".toArray())
        @Expect(abc.finish(), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let padded = PluginSha256()
        padded.write("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".toArray())
        @Expect(padded.finish(), "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
    }

    @TestCase
    func cacheKeyTracksOrderedBinariesAndCanonicalOptions(): Unit {
        let dir = Directory.createTemp(getTempDirectory()).toString()
        try {
            let a = dir + "/a.wasm"
            let b = dir + "/b.so"
            File.writeTo(a, [0, 1])
            File.writeTo(b, [2, 3])
            let opts = GlobalOptions()
            @Expect(PluginFingerprint(opts), "")
            opts.pluginPaths.add(all: [a, b])
            opts.pluginOptions["id"] = HashMap<String, String>([("x", "2"), ("z", "1")])
            let key = PluginFingerprint(opts)
            let other = GlobalOptions(opts)
            other.pluginOptions["id"] = HashMap<String, String>([("z", "1"), ("x", "2")])
            @Expect(PluginFingerprint(other), key)
            other.pluginOptions["id"]["x"] = "3"
            @Expect(PluginFingerprint(other) != key)
            other.pluginPaths.clear()
            other.pluginPaths.add(all: [b, a])
            other.pluginOptions["id"]["x"] = "2"
            @Expect(PluginFingerprint(other) != key)
            File.writeTo(b, [2, 4])
            @Expect(PluginFingerprint(opts) != key)
            opts.pluginFingerprint = key
            @Expect(GlobalOptions(opts).ToSerialized().contains("plugins-sha256=" + key))
        } finally {
            let _ = removeIfExists(dir, recursive: true)
        }
    }

    @TestCase
    func optionsWithDelimiterCharactersDoNotCollide(): Unit {
        let a = GlobalOptions()
        a.pluginOptions["p"] = HashMap<String, String>([("a=b", "c")])
        let b = GlobalOptions()
        b.pluginOptions["p"] = HashMap<String, String>([("a", "b=c")])
        let c = GlobalOptions()
        c.pluginOptions["p:a"] = HashMap<String, String>([("b", "c")])
        let d = GlobalOptions()
        d.pluginOptions["p"] = HashMap<String, String>([("a:b", "c")])

        @Expect(PluginFingerprint(a) != PluginFingerprint(b), true)
        @Expect(PluginFingerprint(c) != PluginFingerprint(d), true)
    }
}
