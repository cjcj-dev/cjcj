package cjcj::driver

import std.env.getTempDirectory
import std.fs.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class WasmJsProviderPackagerTest {
    @TestCase
    func ReusesMatchingProviderDestination(): Unit {
        let root = Directory.createTemp(getTempDirectory())
        try {
            let source = root.join("host.mjs")
            let dest = root.join("providers")
            let bytes = "export const value = 7;\n".toArray()
            File.writeTo(source, bytes)
            let api = WasmJsExportRecord.Parse(wasmJsHeader + "\n")
            let pkg = WasmJsAssetPackage("demo", root.toString(), assets: ["host.mjs"])
            WasmJsProviderPackager.stage(api, [pkg], dest)
            WasmJsProviderPackager.stage(api, [pkg], dest)
            @Expect(File.readFrom(dest.join("demo").join("host.mjs")), bytes)
        } finally { remove(root, recursive: true) }
    }
}
