package cjcj::codegen

import std.fs.Directory as FSDirectory
import std.fs.{File, removeIfExists}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class BitcodeExportableSymbolsTest {
    @TestCase
    func CollectsOnlyDefinedNonLocalNonHiddenGlobalsAndFunctions(): Unit {
        let ir = """
source_filename = "0-lib2.sub"
target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

@ext_decl_gv = external global i64
@priv_gv = private global i64 1
@int_gv = internal global i64 2
@hidden_weak_gv = weak_odr hidden global i64 3
@export_pkg_info = global i64 4
@export_weak_gv = weak_odr global i64 5
@llvm.used = appending global [1 x ptr] [ptr @_CGP8lib2_subiiHv], section "llvm.metadata"

declare void @ext_decl_fn()

define available_externally void @avail_ext_fn() {
  ret void
}

define internal void @_CGP8lib2_subfiHv() {
  ret void
}

define private void @priv_helper() {
  ret void
}

define linkonce_odr hidden void @hidden_odr_fn() {
  ret void
}

define protected void @_CN8lib2_sub4protHv() {
  ret void
}

define void @_CGP8lib2_subiiHv() {
  ret void
}

define void @_CN8lib2_sub3fooHv() {
  ret void
}

define void @"\\01_CN8lib2_sub7escapedHv"() {
  ret void
}
"""
        let root = FSDirectory.createTemp(".").toString()
        try (context = LLVMContextHandle.Create()) {
            let buf = LLVMMemoryBufferHandle.CreateFromStringCopy(ir, name: "0-lib2.sub.ll").getOrThrow()
            let parsed = LLVMParseIRModule(context, buf, name: "0-lib2.sub")
            buf.close()
            @Expect(parsed.message, "")
            @Assert(parsed.ok, true)
            try (module = parsed.module) {
                let expected = [
                    "_CGP8lib2_subiiHv",
                    "_CN8lib2_sub3fooHv",
                    "_CN8lib2_sub4protHv",
                    "_CN8lib2_sub7escapedHv",
                    "export_pkg_info",
                    "export_weak_gv"
                ]
                @Expect(CollectModuleExportableSymbols(module), expected)

                let bcPath = root + "/lib2_sub.bc"
                @Assert(LLVMWriteBitcodeToFileChecked(module, bcPath).ok, true)
                let (opened, message, sourceName, symbols) = ReadBitcodeExportableSymbols(bcPath)
                @Assert(opened, true)
                @Expect(message, "")
                @Expect(sourceName, Some("0-lib2.sub"))
                @Expect(symbols, expected)
            }

            let (missingOk, missingMsg, missingSrc, missingSyms) = ReadBitcodeExportableSymbols(root + "/missing.bc")
            @Expect(missingOk, false)
            @Expect(missingMsg.isEmpty(), false)
            @Expect(missingSrc.isNone(), true)
            @Expect(missingSyms.isEmpty(), true)

            let corruptPath = root + "/corrupt.bc"
            File.writeTo(corruptPath, "not-a-bitcode-file".toArray())
            let (corruptOk, corruptMsg, corruptSrc, corruptSyms) = ReadBitcodeExportableSymbols(corruptPath)
            @Expect(corruptOk, true)
            @Expect(corruptMsg, "")
            @Expect(corruptSrc.isNone(), true)
            @Expect(corruptSyms.isEmpty(), true)
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }
}
