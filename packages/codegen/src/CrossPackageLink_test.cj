package cjcj::codegen

import cjcj::option.GlobalOptions
import std.env.getVariable
import std.fs.{Directory, File, removeIfExists}
import std.process.executeWithOutput
import std.unittest.*
import std.unittest.testmacro.*

@When[os == "Linux"]
@Test
class CrossPackageLinkTest {
    private func Run(tool: String, args: Array<String>): Unit {
        let (rc, out, err) = executeWithOutput(tool, args)
        if (rc != 0) { throw Exception(tool + ": " + String.fromUtf8(out) + String.fromUtf8(err)) }
    }

    @TestCase
    func sharedLibraryLinksWithOnlyDirectDependency(): Unit {
        let sdk = getVariable("CANGJIE_HOME").getOrThrow()
        let cjc = getVariable("CJCJ_CUTOVER_TEST_CJC") ?? sdk + "/bin/cjc"
        let target = GlobalOptions().GetCangjieLibHostPathName()
        let lib = sdk + "/lib/" + target
        let dir = Directory.createTemp(".").toString()
        try {
            File.writeTo(dir + "/pkgC.cj", """
                package pkgC
                public class Builder {
                    private var count: Int64 = 0
                    public func reset(): Unit { count = 0 }
                }
                """.toArray())
            File.writeTo(dir + "/pkgB.cj", """
                package pkgB
                import pkgC.Builder
                let builder = Builder()
                public func serialize(): Unit { builder.reset() }
                """.toArray())
            File.writeTo(dir + "/pkgA.cj", """
                package pkgA
                import pkgB.serialize
                public func run(): Unit { serialize() }
                """.toArray())
            // Keep reset out of line so importing serialize would require both the method and its type info.
            Run(cjc, ["-O0", "--output-type=dylib", dir + "/pkgC.cj", "-o", dir + "/libpkgC.so"])
            Run(cjc, ["-O2", "--output-type=dylib", dir + "/pkgB.cj", "--import-path=" + dir,
                "-L", dir, "-lpkgC", "-o", dir + "/libpkgB.so"])
            for (inlineFlags in [Array<String>(), ["--fno-chir-function-inlining"]]) {
                Run(cjc, ["-O2", "--output-type=staticlib", dir + "/pkgA.cj", "--import-path=" + dir,
                    "-o", dir + "/libpkgA.a"].concat(inlineFlags))
                Run("cc", ["-shared", "-Wl,--no-undefined", "-Wl,-T," + lib + "/cjld.shared.lds",
                    lib + "/cjstart.o", "-Wl,--whole-archive", dir + "/libpkgA.a", "-Wl,--no-whole-archive",
                    "-L", dir, "-lpkgB", "-L", sdk + "/runtime/lib/" + target, "-lcangjie-std-core",
                    "-lcangjie-runtime", "-o", dir + "/libpkgA.so"])
            }
        } finally {
            let _ = removeIfExists(dir, recursive: true)
        }
    }
}
